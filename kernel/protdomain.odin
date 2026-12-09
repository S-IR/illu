package kernel
import ah "../asm_helpers"
import "../lib/lmem"
import "../lib/shared"
import "../lib/spinlock"
import "../lib/syscalls"
import "../lib/userschedule"
import "base:intrinsics"
import "core:container/bit_array"
import "core:mem"
import "pmm"
import "print"
ProtectionDomain :: struct {
	pml4:         u64,
	lock:         spinlock.RWLock,
	authorityPtr: ^byte,
	weightFree:   u64,
	tlbGen:       u64,
	pcid:         u32,
}

protdomain_new :: proc(authorityPtr: ^byte) -> (pd: ^ProtectionDomain, err: mem.Allocator_Error) {
	assert(len(kernelState.cpus) > 0)
	assert(authorityPtr != nil)

	newPD.authorityPtr = authorityPtr

	newPD.pml4 = pmm.alloc_zeroed(&kernelState.pmm, shared.PAGE_SIZE)
	if newPD.pml4 == 0 do return nil, .Out_Of_Memory
	defer if err != nil do pmm.pml4_destroy(&kernelState.pmm, newPD.pml4)

	newPD.weightFree = userschedule.SCHED_WEIGHT_TOTAL

	pmm.map_kernel_image(&kernelState.pmm, newPD.pml4)
	pmm.pml4_share_kernel_half(&kernelState.pmm, newPD.pml4, entryRegionOnly = kernelState.cpuMeltdownVulnerable)
	if kernelState.cpuHasPCID {
		pcidGuards := [][]byte{mem.ptr_to_bytes(&kernelState.pcidAllocator)}
		spinlock.lock(&kernelState.pcidAllocator.lock, pcidGuards)
		defer spinlock.unlock(&kernelState.pcidAllocator.lock, pcidGuards)
		if kernelState.pcidAllocator.next < PCID_MAX {
			newPD.pcid = kernelState.pcidAllocator.next
			kernelState.pcidAllocator.next += 1
		}
	}
	newPD.tlbGen = intrinsics.atomic_add(&kernelState.tlbGenCounter, 1) + 1
	return newPD, nil
}

protdomain_free :: proc(pd: ^ProtectionDomain) {
	assert(pd != nil)
	assert(pd.pml4 != 0)
	grant_kill_all(pd)
	ring_domain_orphan(pd)
	pmm.pml4_destroy(&kernelState.pmm, pd.pml4)
	if pd.pcid != 0 do pcid_free(pd.pcid)
}

domains_write_lock :: proc "contextless" (a, b: ^ProtectionDomain) {
	if a == b {
		aGuards := [][]byte{mem.ptr_to_bytes(a)}
		spinlock.rw_write_lock(&a.lock, aGuards)
		return
	}
	first, second := a, b
	if uintptr(a) > uintptr(b) do first, second = b, a
	firstGuards := [][]byte{mem.ptr_to_bytes(first)}
	secondGuards := [][]byte{mem.ptr_to_bytes(second)}
	spinlock.rw_write_lock(&first.lock, firstGuards)
	spinlock.rw_write_lock(&second.lock, secondGuards)
}

domains_write_unlock :: proc "contextless" (a, b: ^ProtectionDomain) {
	if a == b {
		aGuards := [][]byte{mem.ptr_to_bytes(a)}
		spinlock.rw_write_unlock(&a.lock, aGuards)
		return
	}
	first, second := a, b
	if uintptr(a) > uintptr(b) do first, second = b, a
	firstGuards := [][]byte{mem.ptr_to_bytes(first)}
	secondGuards := [][]byte{mem.ptr_to_bytes(second)}
	spinlock.rw_write_unlock(&second.lock, secondGuards)
	spinlock.rw_write_unlock(&first.lock, firstGuards)
}

tlb_shootdown :: proc(domain: ^ProtectionDomain, gen: u64) {
	assert(gen != 0)
	self := gs_read_cpustate()
	tlb_sync(self)
	for &cpu in kernelState.cpus {
		if &cpu != self && cpu_tlb_stale(&cpu, domain, gen) do send_ipi(cpu_info(&cpu).apicId, VECTOR_APIC_IPI)
	}
	for &cpu in kernelState.cpus {
		if &cpu == self do continue
		for cpu_tlb_stale(&cpu, domain, gen) {
			tlb_sync(self)
			grant_leave_if_killed(self)
			intrinsics.cpu_relax()
		}
	}
}

cpu_tlb_stale :: #force_inline proc "contextless" (
	cpu: ^CpuState,
	domain: ^ProtectionDomain,
	gen: u64,
) -> bool {
	return(
		intrinsics.atomic_load(&cpu.currentGrant.domain) == domain &&
		intrinsics.atomic_load(&cpu.tlbAckGen) < gen \
	)
}

tlb_sync :: proc "contextless" (cpu: ^CpuState) {
	domain := cpu.currentGrant.domain
	if domain == nil do return
	gen := intrinsics.atomic_load(&domain.tlbGen)
	if intrinsics.atomic_load(&cpu.tlbAckGen) >= gen do return
	if kernelState.cpuMeltdownVulnerable {
		intrinsics.atomic_store(&cpu.tlbAckGen, gen)
		return
	}
	ah.write_cr3(domain_cr3(cpu, domain))
}

domain_cr3 :: proc "contextless" (cpu: ^CpuState, domain: ^ProtectionDomain) -> u64 {
	gen := intrinsics.atomic_load(&domain.tlbGen)
	intrinsics.atomic_store(&cpu.tlbAckGen, gen)
	if !kernelState.cpuHasPCID || domain.pcid == 0 do return domain.pml4
	cr3 := domain.pml4 | u64(domain.pcid)
	if cpu.pcidSeenGen[domain.pcid] == gen do return cr3 | PCID_NOFLUSH_BIT
	cpu.pcidSeenGen[domain.pcid] = gen
	return cr3
}


KERNEL_PCID :: u32(1)
PCID_MAX :: u32(4096)

PcidAllocator :: struct {
	lock: spinlock.Spinlock,
	next: u32,
}


PCID_NOFLUSH_BIT :: u64(1) << 63

@(export, link_name = "kernel_cr3_value")
kernelCr3Value: u64

kernel_switch_cr3 :: proc "contextless" () {
	assert_contextless(kernelCr3Value != 0)
	ah.write_cr3(kernelCr3Value)
}
syscall_prot_domain_create :: proc(
	authorityPtr: ^byte,
	regionsPtr, count: u64,
) -> (
	handle: int,
	err: shared.Error,
) {
	callerDomain := gs_read_cpustate().currentGrant.domain
	assert(callerDomain != nil)
	if authorityPtr == nil do return 0, .NoPermission

	if count == 0 || count > syscalls.MAX_REGIONS_PER_CALL do return 0, .InvalidRegionCount
	regionsBuf: [syscalls.MAX_REGIONS_PER_CALL]syscalls.MemRegion
	regions := regionsBuf[:count]
	{
		callerDomainGuards := [][]byte{mem.ptr_to_bytes(callerDomain)}
		spinlock.rw_read_lock(&callerDomain.lock, callerDomainGuards)
		defer spinlock.rw_read_unlock(&callerDomain.lock, callerDomainGuards)
		if !user_copy_in_NO_LOCK(callerDomain, regions, regionsPtr) do return 0, .InvalidRegionCount
		if !user_range_accessible_NO_LOCK(callerDomain, u64(uintptr(authorityPtr)), 1, true) do return 0, .NoPermission
	}

	for &r in regions {
		if .Present in r.flags do r.flags += {.User}
	}

	pd, allocErr := protdomain_new(authorityPtr)
	if allocErr != nil do return 0, .OutOfMemory
	defer if err != .None do protdomain_free(pd)

	{
		domains_write_lock(callerDomain, pd)
		defer domains_write_unlock(callerDomain, pd)

		for r, i in regions {
			if !mem_region_valid(r) do return 0, .InvalidRegion
			if .Present in r.flags {
				if !region_mappable(pd.pml4, r) do return 0, .InvalidRegion
			}
			for other in regions[i + 1:] {
				if ranges_overlap(r.phys, r.size, other.phys, other.size) do return 0, .InvalidRegion
				if .Present in r.flags && .Present in other.flags {
					if ranges_overlap(r.logical, r.size, other.logical, other.size) do return 0, .InvalidRegion
				}
			}
			if !owned do return 0, .NotOwned
			if r.phys + r.size > owner.phys + owner.size do return 0, .NotOwned
			if !region_flags_grantable(r.flags, owner.flags) do return 0, .NotOwned
		}

		for r in regions {
			if .Present in r.flags do region_map(pd.pml4, r)
		}
	}

	return pdIdx, .None
}


syscall_prot_domain_edit :: proc(
	handle: int,
	regionsPtr, count, opRaw: u64,
) -> (
	err: shared.Error,
) {
	callerDomain := gs_read_cpustate().currentGrant.domain
	assert(callerDomain != nil)

	if opRaw != u64(syscalls.MemRegionOp.Add) && opRaw != u64(syscalls.MemRegionOp.Delete) {
		return .InvalidOp
	}
	op := syscalls.MemRegionOp(opRaw)

	if count == 0 || count > syscalls.MAX_REGIONS_PER_CALL do return .InvalidRegionCount
	regionsBuf: [syscalls.MAX_REGIONS_PER_CALL]syscalls.MemRegion
	regions := regionsBuf[:count]
	{
		callerDomainGuards := [][]byte{mem.ptr_to_bytes(callerDomain)}
		spinlock.rw_read_lock(&callerDomain.lock, callerDomainGuards)
		defer spinlock.rw_read_unlock(&callerDomain.lock, callerDomainGuards)
		if !user_copy_in_NO_LOCK(callerDomain, regions, regionsPtr) do return .InvalidRegionCount
	}
	for &r in regions {
		if .Present in r.flags do r.flags += {.User}
	}

	target: ^ProtectionDomain
	tlbGen: u64
	defer if tlbGen != 0 do tlb_shootdown(target, tlbGen)

	target = protdomain_resolve_target_NO_LOCK(handle, callerDomain) or_return

	domains_write_lock(callerDomain, target)
	defer domains_write_unlock(callerDomain, target)

	for r, i in regions {
		for j in i + 1 ..< len(regions) {
			other := regions[j]
			if r.phys == other.phys do return .InvalidRegion
			if op == .Add {
				if ranges_overlap(r.phys, r.size, other.phys, other.size) do return .InvalidRegion
				if .Present in r.flags && .Present in other.flags {
					if ranges_overlap(r.logical, r.size, other.logical, other.size) do return .InvalidRegion
				}
			}

		}

		switch op {
		case .Add:
			if !mem_region_valid(r) do return .InvalidRegion
			if .Present in r.flags {
				if !region_mappable(target.pml4, r) do return .InvalidRegion
			}
			if !owned do return .NotOwned
			if r.phys + r.size > owner.phys + owner.size do return .NotOwned
			if !region_flags_grantable(r.flags, owner.flags) do return .NotOwned
		case .Delete:
			if !found do return .NotFound
		}
	}

	for r in regions {
		switch op {
		case .Add:
			if .Present in r.flags do region_map(target.pml4, r)
		case .Delete:
			if .Present not_in removed.flags do continue
			pageBytes := lmem.page_bytes(removed.pageSize)
			for offset := u64(0); offset < removed.size; offset += pageBytes {
				unmapped := pmm.unmap_page(&kernelState.pmm, target.pml4, removed.logical + offset, removed.pageSize)
				assert(unmapped)
			}
			if tlbGen == 0 {
				tlbGen = intrinsics.atomic_add(&kernelState.tlbGenCounter, 1) + 1
				intrinsics.atomic_store(&target.tlbGen, tlbGen)
			}
		}
	}

	return .None
}


syscall_prot_domain_destroy :: proc(handle: int) -> (err: shared.Error) {
	caller := gs_read_cpustate().currentGrant.domain
	assert(caller != nil)
	pd := protdomain_resolve_target_NO_LOCK(handle, caller) or_return
	if pd == caller do return .NoPermission
	protdomain_free(pd)
	return .None
}
