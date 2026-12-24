package kernel
import ah "../asm_helpers"
import "../lib/lmem"
import "../lib/shared"
import "../lib/spinlock"
import "../lib/syscalls"
import "../lib/userschedule"
import "base:intrinsics"
import "core:mem"
import "core:slice"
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
SHARED_INFO_FLAGS :: lmem.PageFlags{.Present, .User, .NX}
kernel_region_at :: proc(index: int) -> (r: syscalls.MemRegion, ok: bool) {
	index := index
	p := &kernelState.pmm
	if index < len(p.kernelImg.segments) {
		seg := p.kernelImg.segments[index]
		start, end := pmm.addr_round_down_to_page(seg.base), pmm.addr_round_up_to_page(seg.end)
		return identity_region(start, end, pmm.segment_flags(seg)), true
	}
	index -= len(p.kernelImg.segments)
	infosPhys := u64(uintptr(kernelState.cpuInfos))
	if index == 0 do return identity_region(p.runPhys, infosPhys, KERNEL_DATA_FLAGS, ._2MB), true
	if index == 1 do return identity_region(infosPhys, p.runPhys + p.runBytes, SHARED_INFO_FLAGS, ._2MB), true
	index -= 2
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
	previous := pmm.NO_PREVIOUS_PAGE
	for i := 0;; i += 1 {
		r := kernel_region_at(i) or_break
		needed += region_tables_needed(0, r, previous)
		previous = r.logical + r.size - 1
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
		spinlock.lock(&kernelState.pcidAllocator.lock)
		defer spinlock.unlock(&kernelState.pcidAllocator.lock)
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
	if addr == u64(uintptr(caller)) || !kernel_object_at_NO_LOCK(caller, addr) do return nil, .InvalidHandle
	target = (^ProtectionDomain)(uintptr(addr))
	if target.magic != PROTDOMAIN_MAGIC do return nil, .InvalidHandle
	return target, .None
}

protdomain_free :: proc(pd: ^ProtectionDomain) {
	assert(pd != nil)
	assert(pd.magic == 0)
	assert(pd.pml4 != 0)
	grant_kill_all(pd)
	ring_domain_orphan(pd)
	pmm.pml4_destroy(&kernelState.pmm, pd.pml4)
	pmm.refs_remove(&kernelState.pmm, u64(uintptr(pd)), shared.PAGE_SIZE)
}

domains_write_lock :: proc(
	caller: ^ProtectionDomain,
	handle: int,
) -> (
	target: ^ProtectionDomain,
	err: shared.Error,
) {
	spinlock.rw_write_lock(&caller.lock)
	defer if err != .None do spinlock.rw_write_unlock(&caller.lock)
	target = protdomain_resolve_target_NO_LOCK(handle, caller) or_return
	if target == caller do return target, .None
	spinlock.rw_write_lock(&target.lock)
	return target, .None
}

domains_write_unlock :: proc "contextless" (caller, target: ^ProtectionDomain) {
	if target != caller {
		spinlock.rw_write_unlock(&target.lock)
	}
	spinlock.rw_write_unlock(&caller.lock)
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
	onKernelPML4 := ah.read_cr3() & pmm.ENTRY_ADDR_MASK == kernelState.pmm.kernelPML4
	if onKernelPML4 {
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
HANDLE_TABLES_MAX :: 8
syscall_prot_domain_create :: proc(
	regionsPtr, count, pagesPtr, pagesCount: u64,
) -> (
	handle: int,
	err: shared.Error,
) {
	callerDomain := gs_read_cpustate().currentGrant.domain
	assert(callerDomain != nil)

	if count == 0 || count > syscalls.MAX_REGIONS_PER_CALL do return 0, .InvalidRegionCount
	regionsBuf: [syscalls.MAX_REGIONS_PER_CALL]syscalls.MemRegion
	regions := regionsBuf[:count]
	if pagesCount > syscalls.MAX_TABLES_PER_CALL do return 0, .InvalidRegionCount
	if pagesCount <= PROTDOMAIN_FIXED_PAGES + HANDLE_TABLES_MAX do return 0, .InvalidSize
	pagesBuf: [syscalls.MAX_TABLES_PER_CALL]u64 = ---
	pages := pagesBuf[:pagesCount]

	spinlock.rw_write_lock(&callerDomain.lock)
	defer spinlock.rw_write_unlock(&callerDomain.lock)
	if !user_copy_in_NO_LOCK(callerDomain, regions, regionsPtr) do return 0, .InvalidRegionCount
	if !user_copy_in_NO_LOCK(callerDomain, pages, pagesPtr) do return 0, .InvalidRegionCount

	for &r in regions {
		if .Present in r.flags do r.flags += {.User}
	}
	for r, i in regions {
		if !mem_region_valid(r) do return 0, .InvalidRegion
		for other in regions[i + 1:] {
			if ranges_overlap(r.phys, r.size, other.phys, other.size) do return 0, .InvalidRegion
			if ranges_overlap(r.logical, r.size, other.logical, other.size) do return 0, .InvalidRegion
		}
		if region_overlaps_kernel(r) do return 0, .InvalidRegion
		if !region_grantable_NO_LOCK(callerDomain, r) do return 0, .NotOwned
	}

	domainPages, handleTables := slice.split_at(pages, len(pages) - HANDLE_TABLES_MAX)
	if !tables_usable(0, regions, domainPages) do return 0, .NoTablePage
	if !protdomain_pages_enough(domainPages, regions) do return 0, .InvalidSize
	if !tables_claim(domainPages) do return 0, .NoTablePage
	if !handle_map_NO_LOCK(callerDomain, domainPages[0], handleTables) {
		tables_release(domainPages)
		return 0, .NoTablePage
	}
	pd, unused := protdomain_new(domainPages, regions)
	tables_release(unused)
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
		spinlock.rw_read_lock(&callerDomain.lock)
		defer spinlock.rw_read_unlock(&callerDomain.lock)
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
	target = domains_write_lock(callerDomain, handle) or_return
	defer domains_write_unlock(callerDomain, target)

	tablesNeeded: u64
	for &r, i in regions {
		for j in i + 1 ..< len(regions) {
			other := regions[j]
			if ranges_overlap(r.phys, r.size, other.phys, other.size) do return .InvalidRegion
			if ranges_overlap(r.logical, r.size, other.logical, other.size) do return .InvalidRegion
		}

		switch op {
		case .Add, .Claim:
			isRing := op == .Add && region_is_ring_NO_LOCK(callerDomain, r)
			if isRing do r.flags = KERNEL_DATA_FLAGS
			if !mem_region_valid(r) do return .InvalidRegion
			if !region_mappable(target.pml4, r) do return .InvalidRegion
			if op == .Claim && !(r.flags <= syscalls.CLAIM_FLAGS) do return .InvalidRegion
			if op == .Add && !isRing && !region_grantable_NO_LOCK(callerDomain, r) do return .NotOwned
			tablesNeeded += region_tables_needed(target.pml4, r)
		case .Delete:
			if !mem_region_range_valid(r) do return .InvalidRegion
			if region_overlaps_kernel(r) do return .InvalidRegion
			if !region_is_ring_NO_LOCK(target, r) && !region_mapped(target.pml4, r) do return .NotFound
		}
	}

	if !tables_usable(target.pml4, regions, tables) do return .NoTablePage
	if !tables_enough(target.pml4, tablesNeeded, tables) do return .NoTablePage if len(tables) == 0 else .InvalidSize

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
			if op == .Add && region_is_ring_NO_LOCK(target, r) {
				ring := (^Ring)(uintptr(r.phys))
				spinlock.lock(&ring.lock)
				if ring.magic == RING_MAGIC do ring.mutable.users += 1
				spinlock.unlock(&ring.lock)
			}
		case .Delete:
			if region_is_ring_NO_LOCK(target, r) do ring_orphan((^Ring)(uintptr(r.phys)), target)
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
	if handle == max(int) do return .NoPermission

	pd: ^ProtectionDomain
	tlbGen: u64
	{
		spinlock.rw_write_lock(&caller.lock)
		defer spinlock.rw_write_unlock(&caller.lock)
		pd = protdomain_resolve_target_NO_LOCK(handle, caller) or_return
		pd.magic = 0
		tlbGen = handle_unmap_NO_LOCK(caller, u64(uintptr(pd)))
	}
	protdomain_free(pd)
	tlb_shootdown(caller, tlbGen)
	pmm.refs_remove(&kernelState.pmm, u64(uintptr(pd)), shared.PAGE_SIZE)
	return .None
}
