package kernel
import ah "../asm_helpers"
import "../lib/lmem"
import "../lib/shared"
import "../lib/spinlock"
import "../lib/syscalls"
import "../lib/userschedule"
import "base:intrinsics"
import "core:mem"
import "pmm"
import "print"
PROTDOMAIN_MAGIC :: u64(0x5052_4F54_444F_4D21)
PTE_NEVER_SET_BITS :: u64(0x7FF) << 52
#assert(PROTDOMAIN_MAGIC & PTE_NEVER_SET_BITS != 0)
ProtectionDomain :: struct {
	magic:      u64,
	pml4:       u64,
	lock:       spinlock.RWLock,
	weightFree: u64,
	tlbGen:     u64,
	pcid:       u32,
}

identity_region :: proc "contextless" (
	start, end: u64,
	flags: lmem.PageFlags,
	pageSize := lmem.PageSize._4KB,
) -> syscalls.MemRegion {
	assert_contextless(start < end)
	return {phys = start, logical = start, size = end - start, pageSize = pageSize, flags = flags}
}

KERNEL_DATA_FLAGS :: lmem.PageFlags{.Present, .Write, .NX}
kernel_region_at :: proc(index: int) -> (r: syscalls.MemRegion, ok: bool) {
	index := index
	p := &kernelState.pmm
	if index < len(p.kernelImg.segments) {
		seg := p.kernelImg.segments[index]
		start, end := pmm.addr_round_down_to_page(seg.base), pmm.addr_round_up_to_page(seg.end)
		return identity_region(start, end, pmm.segment_flags(seg)), true
	}
	index -= len(p.kernelImg.segments)
	if index == 0 do return identity_region(p.runPhys, p.runPhys + p.runBytes, KERNEL_DATA_FLAGS, ._2MB), true
	index -= 1
	if index >= 2 * len(kernelState.stacks) do return {}, false
	stack := &kernelState.stacks[index / 2]
	part := stack.kernel[:] if index % 2 == 0 else stack.ist[:]
	start := u64(uintptr(raw_data(part)))
	return identity_region(start, start + u64(len(part)), KERNEL_DATA_FLAGS), true
}

kernel_memory_contains :: proc(addr: u64) -> bool {
	p := &kernelState.pmm
	stacksStart := u64(uintptr(raw_data(kernelState.stacks)))
	stacksEnd := stacksStart + u64(len(kernelState.stacks)) * size_of(userschedule.CpuStack)
	inImage :=
		addr >= pmm.addr_round_down_to_page(p.kernelImg.base) &&
		addr < pmm.addr_round_up_to_page(p.kernelImg.end)
	inRun := addr >= p.runPhys && addr < p.runPhys + p.runBytes
	return inImage || inRun || (addr >= stacksStart && addr < stacksEnd)
}

PROTDOMAIN_FIXED_PAGES :: 2
protdomain_pages_needed :: proc(regions: []syscalls.MemRegion) -> (needed: u64) {
	needed = PROTDOMAIN_FIXED_PAGES
	for i := 0;; i += 1 {
		r := kernel_region_at(i) or_break
		needed += region_tables_needed(0, r)
	}
	for r in regions do needed += region_tables_needed(0, r)
	return needed
}
protdomain_pages_enough :: proc(pages: []u64, regions: []syscalls.MemRegion) -> bool {
	return tables_enough(0, protdomain_pages_needed(regions), pages)
}

protdomain_new :: proc(
	pages: []u64,
	regions: []syscalls.MemRegion,
) -> (
	pd: ^ProtectionDomain,
	unused: []u64,
) {
	#assert(size_of(ProtectionDomain) <= shared.PAGE_SIZE)
	assert(protdomain_pages_enough(pages, regions))
	for page in pages do assert(page != 0 && page % shared.PAGE_SIZE == 0)

	pml4 := pages[1]
	mem.zero(rawptr(uintptr(pml4)), shared.PAGE_SIZE)
	pmm.pml4_share_infos(&kernelState.pmm, pml4)
	unused = pages[PROTDOMAIN_FIXED_PAGES:]
	for i := 0;; i += 1 {
		r := kernel_region_at(i) or_break
		err := region_map(pml4, r, &unused)
		assert(err == .None)
	}
	for r in regions {
		err := region_map(pml4, r, &unused)
		assert(err == .None)
	}
	tables_map_own(pml4, pages, &unused)

	pd = (^ProtectionDomain)(uintptr(pages[0]))
	pd^ = {
		magic      = PROTDOMAIN_MAGIC,
		pml4       = pml4,
		weightFree = userschedule.SCHED_WEIGHT_TOTAL,
	}
	if kernelState.cpuHasPCID {
		pcidGuards := [][]byte{mem.ptr_to_bytes(&kernelState.pcidAllocator)}
		spinlock.lock(&kernelState.pcidAllocator.lock, pcidGuards)
		defer spinlock.unlock(&kernelState.pcidAllocator.lock, pcidGuards)
		if kernelState.pcidAllocator.next < PCID_MAX {
			pd.pcid = kernelState.pcidAllocator.next
			kernelState.pcidAllocator.next += 1
		}
	}
	pd.tlbGen = intrinsics.atomic_add(&kernelState.tlbGenCounter, 1) + 1
	return pd, unused
}

protdomain_resolve_target_NO_LOCK :: proc(
	handle: int,
	caller: ^ProtectionDomain,
) -> (
	target: ^ProtectionDomain,
	err: shared.Error,
) {
	assert(caller != nil)
	if handle == max(int) do return caller, .None

	addr := transmute(u64)handle
	if addr >= USER_ADDR_END || addr % shared.PAGE_SIZE != 0 do return nil, .InvalidHandle
	leaf, found := pmm.leaf_find(caller.pml4, addr)
	if !found || .User in leaf.flags || leaf.bytes != shared.PAGE_SIZE || leaf.phys != addr do return nil, .InvalidHandle
	if kernel_memory_contains(addr) do return nil, .InvalidHandle
	target = (^ProtectionDomain)(uintptr(addr))
	if target.magic != PROTDOMAIN_MAGIC do return nil, .InvalidHandle
	return target, .None
}

protdomain_free :: proc(pd: ^ProtectionDomain) {
	assert(pd != nil)
	assert(pd.magic == PROTDOMAIN_MAGIC)
	assert(pd.pml4 != 0)
	grant_kill_all(pd)
	pd.magic = 0
	pmm.pml4_destroy(&kernelState.pmm, pd.pml4)
	pmm.refs_remove(&kernelState.pmm, u64(uintptr(pd)), shared.PAGE_SIZE)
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
syscall_prot_domain_create :: proc(regionsPtr, count: u64) -> (handle: int, err: shared.Error) {
	callerDomain := gs_read_cpustate().currentGrant.domain
	assert(callerDomain != nil)

	if count == 0 || count > syscalls.MAX_REGIONS_PER_CALL do return 0, .InvalidRegionCount
	regionsBuf: [syscalls.MAX_REGIONS_PER_CALL]syscalls.MemRegion
	regions := regionsBuf[:count]

	callerGuards := [][]byte{mem.ptr_to_bytes(callerDomain)}
	spinlock.rw_write_lock(&callerDomain.lock, callerGuards)
	defer spinlock.rw_write_unlock(&callerDomain.lock, callerGuards)
	if !user_copy_in_NO_LOCK(callerDomain, regions, regionsPtr) do return 0, .InvalidRegionCount

	for &r in regions {
		if .Present in r.flags do r.flags += {.User}
	}
	for r, i in regions {
		if !mem_region_valid(r) do return 0, .InvalidRegion
		for other in regions[i + 1:] {
			if ranges_overlap(r.phys, r.size, other.phys, other.size) do return 0, .InvalidRegion
			if ranges_overlap(r.logical, r.size, other.logical, other.size) do return 0, .InvalidRegion
		}
		for k := 0;; k += 1 {
			kernelRegion := kernel_region_at(k) or_break
			if ranges_overlap(r.logical, r.size, kernelRegion.logical, kernelRegion.size) do return 0, .InvalidRegion
		}
		if !region_grantable_NO_LOCK(callerDomain, r) do return 0, .NotOwned
	}

	pages := protdomain_pages_from_caller(callerDomain, regions) or_return
	pd, _ := protdomain_new(pages, regions)
	return int(uintptr(pd)), .None
}


syscall_prot_domain_edit :: proc(
	handle: int,
	regionsPtr, count, opRaw, tablesPtr, tablesCount: u64,
) -> (
	err: shared.Error,
) {
	callerDomain := gs_read_cpustate().currentGrant.domain
	assert(callerDomain != nil)

	if opRaw > u64(max(syscalls.MemRegionOp)) do return .InvalidOp
	op := syscalls.MemRegionOp(opRaw)

	if count == 0 || count > syscalls.MAX_REGIONS_PER_CALL do return .InvalidRegionCount
	if tablesCount > syscalls.MAX_TABLES_PER_CALL do return .InvalidRegionCount
	regionsBuf: [syscalls.MAX_REGIONS_PER_CALL]syscalls.MemRegion
	regions := regionsBuf[:count]
	tablesBuf: [syscalls.MAX_TABLES_PER_CALL]u64 = ---
	tables := tablesBuf[:tablesCount]
	{
		callerDomainGuards := [][]byte{mem.ptr_to_bytes(callerDomain)}
		spinlock.rw_read_lock(&callerDomain.lock, callerDomainGuards)
		defer spinlock.rw_read_unlock(&callerDomain.lock, callerDomainGuards)
		if !user_copy_in_NO_LOCK(callerDomain, regions, regionsPtr) do return .InvalidRegionCount
		if tablesCount > 0 && !user_copy_in_NO_LOCK(callerDomain, tables, tablesPtr) do return .InvalidRegionCount
	}
	for &r in regions {
		if .Present in r.flags do r.flags += {.User}
	}

	target: ^ProtectionDomain
	tlbGen: u64
	defer if tlbGen != 0 {
		tlb_shootdown(target, tlbGen)
		regions_release(regions)
	}
	target = protdomain_resolve_target_NO_LOCK(handle, callerDomain) or_return

	domains_write_lock(callerDomain, target)
	defer domains_write_unlock(callerDomain, target)

	tablesNeeded: u64
	for r, i in regions {
		for j in i + 1 ..< len(regions) {
			other := regions[j]
			if ranges_overlap(r.phys, r.size, other.phys, other.size) do return .InvalidRegion
			if ranges_overlap(r.logical, r.size, other.logical, other.size) do return .InvalidRegion
		}

		switch op {
		case .Add, .Claim:
			if !mem_region_valid(r) do return .InvalidRegion
			if !region_mappable(target.pml4, r) do return .InvalidRegion
			if op == .Claim && !(r.flags <= syscalls.CLAIM_FLAGS) do return .InvalidRegion
			if op == .Add && !region_grantable_NO_LOCK(callerDomain, r) do return .NotOwned
			tablesNeeded += region_tables_needed(target.pml4, r)
		case .Delete:
			if !mem_region_range_valid(r) do return .InvalidRegion
			if !region_mapped(target.pml4, r) do return .NotFound
		}
	}

	if !tables_usable(target.pml4, regions, tables) do return .NoTablePage
	if !tables_enough(target.pml4, tablesNeeded, tables) do return .NoTablePage

	if op == .Claim && !regions_claim(regions) do return .Busy
	defer if op == .Claim do regions_release(regions)
	if !tables_claim(tables) do return .NoTablePage
	unusedTables := tables
	defer tables_release(unusedTables)

	for r in regions {
		switch op {
		case .Add, .Claim:
			if op == .Claim do mem.zero(rawptr(uintptr(r.phys)), int(r.size))
			mapErr := region_map(target.pml4, r, &unusedTables)
			assert(mapErr == .None)
		case .Delete:
			region_unmap(target.pml4, r)
		}
	}
	tables_map_own(target.pml4, tables, &unusedTables)
	if op == .Delete {
		tlbGen = intrinsics.atomic_add(&kernelState.tlbGenCounter, 1) + 1
		intrinsics.atomic_store(&target.tlbGen, tlbGen)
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
