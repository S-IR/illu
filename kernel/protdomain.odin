package kernel
import ah "../asm_helpers"
import "../lib/shared"
import "../lib/spinlock"
import "../lib/syscalls"
import "../lib/userschedule"
import "base:intrinsics"
import "core:mem"
import "pmm"
import "print"
DOMAIN_MAGIC :: u64(0x4E49_414D_4F44_4B49)

ProtectionDomain :: struct {
	using object: KernelObject,
	magic:        u64,
	pml4:         u64,
	lock:         spinlock.RWLock,
	grantCpus:    []u64,
	mem:          PhysRange,
	weightFree:   u64,
	tlbGen:       u64,
	id:           u64,
	nextDead:     ^ProtectionDomain,
}
#assert(offset_of(ProtectionDomain, object) == 0)

DomainLayout :: struct {
	bitsOffset, objectPages: u64,
}

domain_layout :: proc(cpuCount: int) -> DomainLayout {
	assert(cpuCount > 0)
	l: DomainLayout
	l.bitsOffset = u64(mem.align_forward_int(size_of(ProtectionDomain), align_of(u64)))
	bitsEnd := l.bitsOffset + u64((cpuCount + 63) / 64) * size_of(u64)
	l.objectPages = pmm.pages_needed(bitsEnd)
	return l
}

domain_pages :: proc(cpuCount: int) -> u64 {
	return domain_layout(cpuCount).objectPages + 1 + pmm.kernel_image_table_pages()
}

cpu_bit_get :: proc "contextless" (bits: []u64, idx: int) -> bool {
	return bits[idx / 64] & (u64(1) << u64(idx % 64)) != 0
}

cpu_bit_put :: proc "contextless" (bits: []u64, idx: int, value: bool) -> (old: bool) {
	old = cpu_bit_get(bits, idx)
	mask := u64(1) << u64(idx % 64)
	bits[idx / 64] = bits[idx / 64] | mask if value else bits[idx / 64] & ~mask
	return old
}

protdomain_resolve_target :: proc(
	handle: int,
	caller: ^ProtectionDomain,
) -> (
	target: ^ProtectionDomain,
	pinned: bool,
	err: shared.Error,
) {
	assert(caller != nil)
	if handle == max(int) do return caller, false, .None
	if handle < 0 do return nil, false, .InvalidHandle

	domain_read_lock(caller)
	phys, ok := object_find_NO_LOCK(caller, u64(handle), .Domain)
	if !ok do return nil, false, .InvalidHandle
	target = (^ProtectionDomain)(object_at(phys))
	if !domain_live_NO_LOCK(target) do return nil, false, .InvalidHandle
	object_ref(phys, 1)
	return target, true, .None
}

domain_unpin :: proc(target: ^ProtectionDomain) {
	dead: ^ProtectionDomain
	object_unref(target.mem.phys, 1, &dead)
	dead_domains_free(&dead)
}

domain_live_NO_LOCK :: proc "contextless" (d: ^ProtectionDomain) -> bool {
	return intrinsics.atomic_load(&d.magic) == DOMAIN_MAGIC
}

protdomain_build :: proc(memPhys, memSize, entries: u64) -> ^ProtectionDomain {
	assert(memPhys % shared.PAGE_SIZE == 0)
	assert(entries >= OBJECT_ALIVE_ENTRY)
	assert(memSize == CpuInfos.domainPages * shared.PAGE_SIZE)
	cpuCount := len(kernelState.cpus)
	layout := domain_layout(cpuCount)
	pml4 := memPhys + layout.objectPages * shared.PAGE_SIZE
	tables := pmm.TablePages{next = pml4 + shared.PAGE_SIZE, end = memPhys + memSize}
	pmm.map_kernel_image(&kernelState.pmm, pml4, &tables)
	assert(tables.next == tables.end)
	pmm.pml4_share_kernel_half(pml4, entryRegionOnly = cpuMeltdownVulnerable)

	base := uintptr(pmm.phys_to_ptr(memPhys))
	pd := (^ProtectionDomain)(rawptr(base))
	pd^ = {
		object     = {kind = .Domain, entries = entries},
		pml4       = pml4,
		grantCpus  = ([^]u64)(rawptr(base + uintptr(layout.bitsOffset)))[:(cpuCount + 63) / 64],
		mem        = {memPhys, memSize},
		weightFree = userschedule.SCHED_WEIGHT_TOTAL,
		tlbGen     = tlb_gen_next(),
		id         = tlb_gen_next(),
	}
	intrinsics.atomic_store(&pd.magic, DOMAIN_MAGIC)
	return pd
}

protdomain_destroy :: proc(handle: int, caller: ^ProtectionDomain) -> shared.Error {
	pd, pinned := protdomain_resolve_target(handle, caller) or_return
	dead: ^ProtectionDomain
	defer {
		dead_domains_free(&dead)
		if pinned do domain_unpin(pd)
	}
	if pd == caller do return .NoPermission
	if !domain_kill(pd) do return .InvalidHandle
	dead_push(&dead, pd)
	return .None
}

protdomain_teardown :: proc(pd: ^ProtectionDomain, dead: ^^ProtectionDomain) {
	assert(pd != nil)
	assert(pd.pml4 != 0)
	assert(pd.mem.size > 0)
	assert(intrinsics.atomic_load(&pd.magic) == 0)
	grant_kill_all(pd)
	ring_domain_orphan(pd)
	domain_memory_release(pd, dead)
	object_unref(pd.mem.phys, OBJECT_ALIVE_ENTRY, dead)
}

domain_guards :: proc "contextless" (d: ^ProtectionDomain) -> [2][]byte {
	return {mem.ptr_to_bytes(d), mem.slice_to_bytes(d.grantCpus)}
}

@(deferred_out = domain_read_unlock)
domain_read_lock :: proc "contextless" (d: ^ProtectionDomain) -> (^ProtectionDomain, [2][]byte) {
	guards := domain_guards(d)
	spinlock.rw_read_lock(&d.lock, guards[:])
	return d, guards
}

domain_read_unlock :: proc "contextless" (d: ^ProtectionDomain, g: [2][]byte) {
	guards := g
	spinlock.rw_read_unlock(&d.lock, guards[:])
}

@(deferred_out = domain_write_unlock)
domain_write_lock :: proc "contextless" (d: ^ProtectionDomain) -> (^ProtectionDomain, [2][]byte) {
	guards := domain_guards(d)
	spinlock.rw_write_lock(&d.lock, guards[:])
	return d, guards
}

domain_write_unlock :: proc "contextless" (d: ^ProtectionDomain, g: [2][]byte) {
	guards := g
	spinlock.rw_write_unlock(&d.lock, guards[:])
}

domains_write_lock :: proc "contextless" (a, b: ^ProtectionDomain) {
	if a == b {
		aGuards := domain_guards(a)
		spinlock.rw_write_lock(&a.lock, aGuards[:])
		return
	}
	first, second := a, b
	if uintptr(a) > uintptr(b) do first, second = b, a
	firstGuards := domain_guards(first)
	secondGuards := domain_guards(second)
	spinlock.rw_write_lock(&first.lock, firstGuards[:])
	spinlock.rw_write_lock(&second.lock, secondGuards[:])
}

domains_write_unlock :: proc "contextless" (a, b: ^ProtectionDomain) {
	if a == b {
		aGuards := domain_guards(a)
		spinlock.rw_write_unlock(&a.lock, aGuards[:])
		return
	}
	first, second := a, b
	if uintptr(a) > uintptr(b) do first, second = b, a
	firstGuards := domain_guards(first)
	secondGuards := domain_guards(second)
	spinlock.rw_write_unlock(&second.lock, secondGuards[:])
	spinlock.rw_write_unlock(&first.lock, firstGuards[:])
}

tlb_gen_next :: proc "contextless" () -> u64 {
	return intrinsics.atomic_add(&kernelState.tlbGenCounter, 1) + 1
}

domain_tlb_invalidate :: proc "contextless" (domain: ^ProtectionDomain) -> u64 {
	gen := tlb_gen_next()
	intrinsics.atomic_store(&domain.tlbGen, gen)
	return gen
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
	if cpuMeltdownVulnerable {
		intrinsics.atomic_store(&cpu.tlbAckGen, gen)
		return
	}
	ah.write_cr3(domain_cr3(cpu, domain))
}

domain_cr3 :: proc "contextless" (cpu: ^CpuState, domain: ^ProtectionDomain) -> u64 {
	gen := intrinsics.atomic_load(&domain.tlbGen)
	intrinsics.atomic_store(&cpu.tlbAckGen, gen)
	if !cpuHasPCID do return domain.pml4
	idx, found := pcid_slot_find(cpu, domain.id)
	slot := &cpu.pcidSlots[idx]
	cpu.pcidClock += 1
	slot.lastUse = cpu.pcidClock
	cr3 := domain.pml4 | u64(FIRST_USER_PCID + u32(idx))
	if found && slot.seenGen == gen do return cr3 | PCID_NOFLUSH_BIT
	slot.domainId = domain.id
	slot.seenGen = gen
	return cr3
}


KERNEL_PCID :: u32(1)
FIRST_USER_PCID :: KERNEL_PCID + 1
PCID_SLOTS :: 8
#assert(FIRST_USER_PCID + PCID_SLOTS <= 4096)

PcidSlot :: struct {
	domainId, seenGen, lastUse: u64,
}

pcid_slot_find :: proc "contextless" (cpu: ^CpuState, domainId: u64) -> (idx: int, found: bool) {
	print.kassert(domainId != 0)
	for slot, i in cpu.pcidSlots {
		if slot.domainId == domainId do return i, true
		if slot.lastUse < cpu.pcidSlots[idx].lastUse do idx = i
	}
	return idx, false
}

PCID_NOFLUSH_BIT :: u64(1) << 63

@(export, link_name = "kernel_cr3_value")
kernelCr3Value: u64

kernel_switch_cr3 :: proc "contextless" () {
	print.kassert(kernelCr3Value != 0)
	ah.write_cr3(kernelCr3Value)
}
syscall_prot_domain_create :: proc(authority, memPhys, memSize: u64) -> (info: u64, err: shared.Error) {
	caller := gs_read_cpustate().currentGrant.domain
	assert(caller != nil)
	if authority % shared.PAGE_SIZE != 0 do return 0, .NoPermission
	if memSize != CpuInfos.domainPages * shared.PAGE_SIZE do return 0, .InvalidSize
	if ranges_overlap({authority, shared.PAGE_SIZE}, {memPhys, memSize}) do return 0, .InvalidRegion

	domain_write_lock(caller)
	authoritySlot, slotInfo, slotErr := authority_slot_NO_LOCK(caller, authority)
	if slotErr != .None do return slotInfo, slotErr
	kernel_take_check_NO_LOCK(caller, memPhys, memSize) or_return

	zero_phys(memPhys, memSize)
	kernel_give_NO_LOCK(caller, memPhys, memSize)
	protdomain_build(memPhys, memSize, OBJECT_ALIVE_ENTRY + 1)
	authoritySlot^ = pmm.entry_with_object(memPhys)
	return 0, .None
}

authority_slot_NO_LOCK :: proc "contextless" (
	caller: ^ProtectionDomain,
	page: u64,
) -> (
	slot: ^u64,
	info: u64,
	err: shared.Error,
) {
	if _, ok := user_range_end(page, shared.PAGE_SIZE); !ok do return nil, 0, .NoPermission
	leaf, found := pmm.leaf_find(caller.pml4, page)
	if !found || !leaf_holds(leaf, {.Write}) do return nil, 0, .NoPermission
	if .Present in pmm.entry_flags(leaf.slot^) do return nil, 0, .AddressInUse
	if leaf.level > 0 do return nil, missing_table_info(page, leaf.level - 1), .NoTable
	return leaf.slot, 0, .None
}

syscall_prot_domain_edit :: proc(
	handle: int,
	regionsPtr, count, opRaw: u64,
) -> (
	info: u64,
	err: shared.Error,
) {
	caller := gs_read_cpustate().currentGrant.domain
	assert(caller != nil)

	if opRaw > u64(max(syscalls.MemRegionOp)) do return 0, .InvalidOp
	op := syscalls.MemRegionOp(opRaw)

	if count == 0 || count > syscalls.MAX_REGIONS_PER_CALL do return 0, .InvalidRegionCount
	regionsBuf: [syscalls.MAX_REGIONS_PER_CALL]syscalls.MemRegion
	regions := regionsBuf[:count]
	if !user_copy_in(caller, regions, regionsPtr) do return 0, .InvalidRegionCount

	released: [syscalls.MAX_REGIONS_PER_CALL]ReleasedRange
	releasedCount := 0
	tlbGen: u64
	target, pinned := protdomain_resolve_target(handle, caller) or_return
	defer {
		if tlbGen != 0 do tlb_shootdown(target, tlbGen)
		dead: ^ProtectionDomain
		released_free(released[:releasedCount], &dead)
		dead_domains_free(&dead)
		if pinned do domain_unpin(target)
	}

	domains_write_lock(caller, target)
	defer domains_write_unlock(caller, target)
	if !domain_live_NO_LOCK(target) do return 0, .InvalidHandle

	switch op {
	case .Share:
		return edit_share_NO_LOCK(caller, target, regions)
	case .Claim:
		return edit_claim_NO_LOCK(target, regions)
	case .LinkTable:
		return edit_link_NO_LOCK(caller, target, regions)
	case .Delete:
		releasedCount, tlbGen = edit_delete_NO_LOCK(target, regions, released[:]) or_return
	}
	return 0, .None
}

syscall_prot_domain_destroy :: proc(handle: int) -> (err: shared.Error) {
	caller := gs_read_cpustate().currentGrant.domain
	assert(caller != nil)
	return protdomain_destroy(handle, caller)
}
