package kernel
import ah "../asm_helpers"
import "../lib/shared"
import "../lib/spinlock"
import "../lib/syscalls"
import "../lib/userschedule"
import "base:intrinsics"
import "core:encoding/endian"
import "core:mem"
import "pmm"
RingSlotState :: enum u8 {
	Free,
	InFlight,
	Done,
}

RingSlot :: struct {
	owner:    ^ProtectionDomain,
	state:    RingSlotState,
	status:   u16,
	pinCount: u32,
}

RING_MAGIC :: u64(0x474E_4952_4B49_4C4C)

Ring :: struct {
	using object:   KernelObject,
	magic:          u64,
	next, prev:     ^Ring,
	nextZombie:     ^Ring,
	lock:           spinlock.Spinlock,
	authority:      u64,
	sq:             syscalls.RingSq,
	cq:             syscalls.RingCq,
	authorityPages: u64,
	pinsPerEntry:   u64,
	listPages:      u64,
	lists:          u64,
	rules:          []syscalls.ContractRule,
	steps:          u64,
	ranges:         [4]PhysRange,
	mem:            PhysRange,
	mutable:        struct {
		sqTail:     u64,
		cqHead:     u64,
		cqPhase:    u8,
		inFlight:   u64,
		slots:      []RingSlot,
		freeTokens: []u16,
		freeCount:  u64,
		pins:       []PhysRange,
	},
}
#assert(offset_of(Ring, object) == 0)
#assert(size_of(Ring) <= syscalls.RING_HEADER_BYTES)
#assert(size_of(RingSlot) == syscalls.RING_SLOT_BYTES)
#assert(size_of(PhysRange) == syscalls.RING_PIN_BYTES)
#assert(align_of(Ring) <= syscalls.RING_PIN_BYTES && align_of(RingSlot) <= syscalls.RING_PIN_BYTES)

ring_guards :: proc "contextless" (r: ^Ring) -> [4][]byte {
	return {
		mem.ptr_to_bytes(&r.mutable),
		mem.slice_to_bytes(r.mutable.slots),
		mem.slice_to_bytes(r.mutable.freeTokens),
		mem.slice_to_bytes(r.mutable.pins),
	}
}

@(deferred_out = ring_unlock)
ring_lock :: proc "contextless" (r: ^Ring) -> (^Ring, [4][]byte) {
	guards := ring_guards(r)
	spinlock.lock(&r.lock, guards[:])
	return r, guards
}

ring_unlock :: proc "contextless" (r: ^Ring, g: [4][]byte) {
	guards := g
	spinlock.unlock(&r.lock, guards[:])
}


syscall_ring_create :: proc(descPtr: u64) -> (info: u64, err: shared.Error) {
	caller := gs_read_cpustate().currentGrant.domain
	assert(caller != nil)

	rd: syscalls.RingDesc
	if !user_copy_in(caller, mem.ptr_to_bytes(&rd), descPtr) do return 0, .InvalidAddress

	if rd.sq.depth < 2 || rd.sq.depth > 1 << 16 do return 0, .InvalidRing
	if rd.cq.depth < 2 || rd.cq.depth > 1 << 16 do return 0, .InvalidRing
	if rd.sq.entrySize == 0 || rd.sq.entrySize > syscalls.CONTRACT_ACCESS_MAX do return 0, .InvalidRing
	if rd.cq.entrySize == 0 do return 0, .InvalidRing
	if !field_fits(rd.sq.tokenOffset, 2, rd.sq.entrySize) do return 0, .InvalidRing
	if !field_fits(rd.cq.tokenOffset, 2, rd.cq.entrySize) do return 0, .InvalidRing
	if !field_fits(rd.cq.statusOffset, 2, rd.cq.entrySize) do return 0, .InvalidRing
	if !field_fits(rd.cq.phaseOffset, 1, rd.cq.entrySize) do return 0, .InvalidRing
	if rd.cq.phaseBit >= 8 do return 0, .InvalidRing
	if rd.sq.doorbell % 4 != 0 || rd.cq.doorbell % 4 != 0 do return 0, .InvalidRing
	if rd.authorityPages == 0 || rd.authorityPages > rd.sq.depth - 1 do return 0, .InvalidRing
	if rd.authority % shared.PAGE_SIZE != 0 do return 0, .InvalidRing
	if _, ok := user_range_end(rd.authority, rd.authorityPages * shared.PAGE_SIZE); !ok do return 0, .InvalidRing
	if rd.cq.phys % 8 != 0 || rd.cq.entrySize % 8 != 0 do return 0, .InvalidRing
	if rd.rulesCount == 0 || rd.steps == 0 do return 0, .InvalidRules

	sqBytes, sqOverflow := intrinsics.overflow_mul(rd.sq.depth, rd.sq.entrySize)
	cqBytes, cqOverflow := intrinsics.overflow_mul(rd.cq.depth, rd.cq.entrySize)
	if sqOverflow || cqOverflow do return 0, .InvalidRing
	layout, layoutOk := syscalls.ring_mem_layout(rd.sq.depth, rd.pinsPerEntry, rd.rulesCount, rd.listPages)
	if !layoutOk || layout.bytes != rd.memSize do return 0, .InvalidRing

	ranges := [4]PhysRange {
		{rd.sq.phys, sqBytes},
		{rd.cq.phys, cqBytes},
		{rd.sq.doorbell, 4},
		{rd.cq.doorbell, 4},
	}
	for a, i in ranges do for b in ranges[i + 1:] {
		if ranges_overlap(a, b) do return 0, .InvalidRing
	}
	for r in ranges do if ranges_overlap(r, {rd.memPtr, rd.memSize}) do return 0, .InvalidRing
	authority := PhysRange{rd.authority, rd.authorityPages * shared.PAGE_SIZE}
	for r in ranges do if ranges_overlap(r, authority) do return 0, .InvalidRing
	if ranges_overlap(authority, {rd.memPtr, rd.memSize}) do return 0, .InvalidRing

	domain_write_lock(caller)

	for page := authority.phys; page < authority.phys + authority.size; page += shared.PAGE_SIZE {
		if _, slotInfo, slotErr := authority_slot_NO_LOCK(caller, page); slotErr != .None do return slotInfo, slotErr
	}
	for r, i in ranges {
		need := HoldNeeds{.Write, .Ram} if i < 2 else {.Write}
		if !range_held_NO_LOCK(caller, r.phys, r.size, need) do return 0, .NotOwned
		if i >= 2 && r.phys >= kernelState.fakeStart do return 0, .InvalidRing
	}
	kernel_take_check_NO_LOCK(caller, rd.memPtr, rd.memSize) or_return

	zero_phys(rd.memPtr, rd.memSize)
	base := uintptr(pmm.phys_to_ptr(rd.memPtr))
	rules := ([^]syscalls.ContractRule)(rawptr(base + uintptr(layout.rules)))[:rd.rulesCount]
	if !rules_copy_in_NO_LOCK(caller, rules, rd.rulesPtr) do return 0, .InvalidAddress
	if !contract_validate(rules, true) do return 0, .InvalidRules
	kernel_give_NO_LOCK(caller, rd.memPtr, rd.memSize)
	for r in ranges do pmm.refs_take(&kernelState.pmm, r.phys, r.size)

	ring := (^Ring)(rawptr(base))
	freeTokens := ([^]u16)(rawptr(base + uintptr(layout.tokens)))[:rd.sq.depth]
	for &token, i in freeTokens do token = u16(i)
	ring^ = {
		object = {kind = .Ring, entries = rd.authorityPages + OBJECT_ALIVE_ENTRY},
		authority = rd.authority,
		sq = rd.sq,
		cq = rd.cq,
		authorityPages = rd.authorityPages,
		pinsPerEntry = rd.pinsPerEntry,
		listPages = rd.listPages,
		lists = rd.memPtr + layout.lists,
		rules = rules,
		steps = rd.steps,
		ranges = ranges,
		mem = {rd.memPtr, rd.memSize},
	}
	ring.mutable.slots = ([^]RingSlot)(rawptr(base + uintptr(layout.slots)))[:rd.sq.depth]
	ring.mutable.freeTokens = freeTokens
	ring.mutable.pins = ([^]PhysRange)(rawptr(base + uintptr(layout.pins)))[:rd.sq.depth * rd.pinsPerEntry]
	ring.mutable.freeCount = rd.sq.depth
	ring.mutable.cqPhase = 1
	for page := authority.phys; page < authority.phys + authority.size; page += shared.PAGE_SIZE {
		slot, _, slotErr := authority_slot_NO_LOCK(caller, page)
		assert(slotErr == .None)
		slot^ = pmm.entry_with_object(rd.memPtr)
	}

	intrinsics.atomic_store(&ring.magic, RING_MAGIC)
	rings_lock()
	ring.next = kernelState.ringsHead
	if ring.next != nil do ring.next.prev = ring
	kernelState.ringsHead = ring
	return 0, .None
}
field_fits :: proc(offset, width, size: u64) -> bool {
	return size >= width && offset <= size - width
}
syscall_ring_submit :: proc(
	handle: int,
	entriesPtr, n, tokensOutPtr: u64,
) -> (
	accepted: u64,
	err: shared.Error,
) {
	caller := gs_read_cpustate().currentGrant.domain
	assert(caller != nil)

	if n == 0 do return 0, .InvalidSize

	domain_read_lock(caller)

	ring, cap := ring_resolve_NO_LOCK(handle, caller) or_return
	if n > ring.sq.depth do return 0, .InvalidSize

	total, overflow := intrinsics.overflow_mul(n, ring.sq.entrySize)
	_, wrap := intrinsics.overflow_add(entriesPtr, total)
	if overflow || wrap do return 0, .InvalidAddress
	if !range_held_NO_LOCK(caller, tokensOutPtr, n * size_of(u16), {.Write, .Mapped, .Ram}) do return 0, .InvalidAddress

	ring_lock(ring)
	if !ring_live_NO_LOCK(ring) do return 0, .InvalidHandle

	owned: u64
	for slot in ring.mutable.slots do if slot.owner == caller do owned += 1

	entryErr: shared.Error
	for i in 0 ..< n {
		if ring.mutable.inFlight == ring.sq.depth - 1 ||
		   ring.mutable.freeCount == 0 ||
		   owned >= cap {
			entryErr = .RingFull; break
		}
		slotBuf: [syscalls.CONTRACT_ACCESS_MAX]byte
		slot := slotBuf[:ring.sq.entrySize]
		if !user_copy_in_NO_LOCK(caller, slot, entriesPtr + i * ring.sq.entrySize) {
			entryErr = .InvalidAddress; break
		}
		token := ring.mutable.freeTokens[ring.mutable.freeCount - 1]
		ppe := ring.pinsPerEntry
		listBytes := ring.listPages * shared.PAGE_SIZE
		list := PhysRange{ring.lists + u64(token) * listBytes, listBytes}

		used, ok := contract_run_NO_LOCK(
			ring.rules,
			ring.steps,
			slot,
			0,
			caller,
			ring.mutable.pins[u64(token) * ppe:][:ppe],
			list,
		)
		if !ok {
			entryErr = .Denied; break
		}

		ring.mutable.freeCount -= 1
		assert(ring.mutable.slots[token].state == .Free)
		assert(ring.mutable.slots[token].owner == nil)
		ok = endian.put_u16(slot[ring.sq.tokenOffset:], .Little, token)
		assert(ok)

		tail := ring.mutable.sqTail
		mem.copy(
			pmm.phys_to_ptr(ring.sq.phys + tail * ring.sq.entrySize),
			raw_data(slot),
			int(ring.sq.entrySize),
		)

		tokenOut := [1]u16{token}
		ok = user_copy_out_NO_LOCK(caller, tokensOutPtr + i * size_of(u16), tokenOut[:])
		assert(ok)


		ring.mutable.slots[token] = {
			owner    = caller,
			state    = .InFlight,
			pinCount = used,
		}
		ring.mutable.inFlight += 1
		ring.mutable.sqTail = (tail + 1) % ring.sq.depth
		owned += 1
		accepted += 1
	}
	ring_assert_counters_NO_LOCK(ring)
	if accepted == 0 {
		assert(entryErr != .None)
		return 0, entryErr
	}
	intrinsics.atomic_thread_fence(.Release)
	intrinsics.volatile_store((^u32)(pmm.phys_to_ptr(ring.sq.doorbell)), u32(ring.mutable.sqTail))
	return accepted, .None
}

syscall_ring_reap :: proc(
	handle: int,
	tokensPtr, n, outPtr: u64,
) -> (
	finished: u64,
	err: shared.Error,
) {
	caller := gs_read_cpustate().currentGrant.domain
	assert(caller != nil)

	if n == 0 do return 0, .InvalidSize

	domain_read_lock(caller)

	ring, _ := ring_resolve_NO_LOCK(handle, caller) or_return
	if n > ring.sq.depth do return 0, .InvalidSize
	if !range_held_NO_LOCK(caller, tokensPtr, n * size_of(u16), {.Mapped, .Ram}) do return 0, .InvalidAddress
	if !range_held_NO_LOCK(caller, outPtr, n * size_of(syscalls.RingReapEntry), {.Write, .Mapped, .Ram}) do return 0, .InvalidAddress

	ring_lock(ring)
	if !ring_live_NO_LOCK(ring) do return 0, .InvalidHandle

	ring_cq_drain_NO_LOCK(ring)

	for i in 0 ..< n {
		token: [1]u16
		ok := user_copy_in_NO_LOCK(caller, token[:], tokensPtr + i * size_of(u16))
		assert(ok)

		entry: [1]syscalls.RingReapEntry
		if u64(token[0]) < ring.sq.depth {
			slot := ring.mutable.slots[token[0]]
			if slot.owner == caller && slot.state == .Done {
				entry[0] = {
					status = slot.status,
					done   = true,
				}
				ring_slot_free_NO_LOCK(ring, token[0])
				finished += 1
			}
		}
		ok = user_copy_out_NO_LOCK(caller, outPtr + i * size_of(syscalls.RingReapEntry), entry[:])
		assert(ok)
	}
	return finished, .None
}

ring_assert_counters_NO_LOCK :: proc(ring: ^Ring) {
	assert(ring.mutable.inFlight < ring.sq.depth)
	assert(ring.mutable.inFlight + ring.mutable.freeCount <= ring.sq.depth)
	assert(ring.mutable.sqTail < ring.sq.depth)
	assert(ring.mutable.cqHead < ring.cq.depth)
	assert(ring.mutable.cqPhase <= 1)
}

ring_slot_free_NO_LOCK :: proc(ring: ^Ring, token: u16) {
	assert(u64(token) < ring.sq.depth)
	assert(ring.mutable.slots[token].state != .Free)
	assert(ring.mutable.freeCount < ring.sq.depth)
	pinCount := ring.mutable.slots[token].pinCount
	for pin in ring.mutable.pins[u64(token) * ring.pinsPerEntry:][:pinCount] do pmm.refs_release(&kernelState.pmm, pin.phys, pin.size)
	ring.mutable.slots[token] = {}
	ring.mutable.freeTokens[ring.mutable.freeCount] = token
	ring.mutable.freeCount += 1
}

ring_domain_orphan :: proc(pd: ^ProtectionDomain) {
	assert(pd != nil)
	rings_lock()

	for ring := kernelState.ringsHead; ring != nil; ring = ring.next {
		ring_lock(ring)

		for &slot, token in ring.mutable.slots {
			if slot.owner != pd do continue
			switch slot.state {
			case .Done:
				ring_slot_free_NO_LOCK(ring, u16(token))
			case .InFlight:
				slot.owner = nil
			case .Free:
				unreachable()
			}
		}
	}
}
syscall_ring_wait :: proc(handle: int, deadline: u64) -> (err: shared.Error) {
	cpu := gs_read_cpustate()
	grant := &cpu.currentGrant
	caller := grant.domain
	assert(caller != nil)
	assert(grant.saveArea != nil)
	waitAddr, waitOld: u64
	{
		domain_read_lock(caller)
		ring, _ := ring_resolve_NO_LOCK(handle, caller) or_return
		ring_lock(ring)
		if !ring_live_NO_LOCK(ring) do return .InvalidHandle
		waitAddr, waitOld = ring_cq_drain_NO_LOCK(ring)

		for slot in ring.mutable.slots {
			if slot.owner == caller && slot.state == .Done do return .None
		}
		if waitAddr == 0 do return .None
		pmm.refs_take(&kernelState.pmm, waitAddr, size_of(u64))
	}
	assert(waitAddr % 8 == 0)
	saveArea := (^userschedule.UserSaveArea)(pmm.phys_to_ptr(u64(uintptr(grant.saveArea))))
	early: Maybe(shared.Error)
	switch {
	case intrinsics.atomic_load((^u64)(pmm.phys_to_ptr(waitAddr))) != waitOld:
		early = .None
	case ah.rdtsc_asm() >= deadline:
		early = .Timeout
	case saveArea.control.restoring:
		early = .InvalidSaveArea
	}
	if earlyErr, ok := early.?; ok {
		wait_pin_release(waitAddr)
		return earlyErr
	}
	syscall_save_area_store(cpu, saveArea)
	grant_switch_out(cpu, WaitTarget{addr = waitAddr, oldValue = waitOld, deadline = deadline})
}


syscall_ring_destroy :: proc(handle: int) -> (err: shared.Error) {
	caller := gs_read_cpustate().currentGrant.domain
	assert(caller != nil)

	domain_read_lock(caller)
	ring, cap := ring_resolve_NO_LOCK(handle, caller) or_return
	if cap != ring.authorityPages do return .NoPermission
	{
		ring_lock(ring)
		if !ring_live_NO_LOCK(ring) do return .InvalidHandle
		ring_cq_drain_NO_LOCK(ring)
		if ring.mutable.inFlight > 0 do return .Busy
		intrinsics.atomic_store(&ring.magic, 0)
	}
	ring_teardown(ring)
	return .None
}

ring_live_NO_LOCK :: proc "contextless" (ring: ^Ring) -> bool {
	return intrinsics.atomic_load(&ring.magic) == RING_MAGIC
}

ring_kill :: proc(ring: ^Ring) {
	inFlight: u64
	{
		ring_lock(ring)
		if !ring_live_NO_LOCK(ring) do return
		intrinsics.atomic_store(&ring.magic, 0)
		ring_cq_drain_NO_LOCK(ring)
		inFlight = ring.mutable.inFlight
	}
	if inFlight == 0 {
		ring_teardown(ring)
		return
	}
	rings_lock()
	assert(ring.nextZombie == nil)
	ring.nextZombie = kernelState.zombieRings
	intrinsics.atomic_store(&kernelState.zombieRings, ring)
}

rings_zombie_reap :: proc() {
	if intrinsics.atomic_load(&kernelState.zombieRings) == nil do return
	done: ^Ring
	{
		rings_lock()
		link := &kernelState.zombieRings
		for link^ != nil {
			ring := link^
			inFlight: u64
			{
				ring_lock(ring)
				assert(!ring_live_NO_LOCK(ring))
				ring_cq_drain_NO_LOCK(ring)
				inFlight = ring.mutable.inFlight
			}
			if inFlight > 0 {
				link = &ring.nextZombie
				continue
			}
			intrinsics.atomic_store(link, ring.nextZombie)
			ring.nextZombie = done
			done = ring
		}
	}
	for done != nil {
		ring := done
		done = ring.nextZombie
		ring.nextZombie = nil
		ring_teardown(ring)
	}
}

ring_teardown :: proc(ring: ^Ring) {
	assert(!ring_live_NO_LOCK(ring))
	assert(ring.nextZombie == nil)
	{
		rings_lock()
		if ring.prev != nil do ring.prev.next = ring.next
		if ring.next != nil do ring.next.prev = ring.prev
		if kernelState.ringsHead == ring do kernelState.ringsHead = ring.next
		ring.next, ring.prev = nil, nil
	}
	{
		ring_lock(ring)
		assert(ring.mutable.inFlight == 0)
		for slot, token in ring.mutable.slots {
			if slot.state == .Done do ring_slot_free_NO_LOCK(ring, u16(token))
		}
		assert(ring.mutable.freeCount == ring.sq.depth)
	}
	for r in ring.ranges do pmm.refs_release(&kernelState.pmm, r.phys, r.size)
	dead: ^ProtectionDomain
	object_unref(ring.mem.phys, OBJECT_ALIVE_ENTRY, &dead)
	assert(dead == nil)
}

ring_resolve_NO_LOCK :: proc(
	handle: int,
	caller: ^ProtectionDomain,
) -> (
	ring: ^Ring,
	cap: u64,
	err: shared.Error,
) {
	assert(caller != nil)
	if handle < 0 do return nil, 0, .InvalidHandle
	phys, ok := object_find_NO_LOCK(caller, u64(handle), .Ring)
	if !ok do return nil, 0, .InvalidHandle
	ring = (^Ring)(object_at(phys))
	cap = object_entries_NO_LOCK(caller, ring.authority, ring.authorityPages, phys)
	assert(cap > 0)
	return ring, cap, .None
}
ring_cq_drain_NO_LOCK :: proc(ring: ^Ring) -> (waitAddr, waitOld: u64) {
	consumed: u64

	for consumed < ring.cq.depth {
		wordAddr :=
			ring.cq.phys + ring.mutable.cqHead * ring.cq.entrySize + (ring.cq.phaseOffset &~ 7)
		word := intrinsics.volatile_load((^u64)(pmm.phys_to_ptr(wordAddr)))
		phase := u8(word >> ((ring.cq.phaseOffset & 7) * 8 + ring.cq.phaseBit)) & 1
		if phase != ring.mutable.cqPhase {
			waitAddr, waitOld = wordAddr, word; break
		}
		intrinsics.atomic_thread_fence(.Acquire)

		cqe := ([^]u8)(
			pmm.phys_to_ptr(ring.cq.phys + ring.mutable.cqHead * ring.cq.entrySize),
		)[:ring.cq.entrySize]

		token, ok := endian.get_u16(cqe[ring.cq.tokenOffset:], .Little); assert(ok)
		status: u16
		status, ok = endian.get_u16(cqe[ring.cq.statusOffset:], .Little); assert(ok)

		if u64(token) < ring.sq.depth && ring.mutable.slots[token].state == .InFlight {
			assert(ring.mutable.inFlight > 0)
			ring.mutable.inFlight -= 1
			if ring.mutable.slots[token].owner == nil {
				ring_slot_free_NO_LOCK(ring, token)
			} else {
				ring.mutable.slots[token].state = .Done
				ring.mutable.slots[token].status = status
			}
		}
		ring.mutable.cqHead += 1
		if ring.mutable.cqHead == ring.cq.depth {
			ring.mutable.cqHead = 0
			ring.mutable.cqPhase ~= 1
		}
		consumed += 1
	}
	if consumed > 0 {
		intrinsics.atomic_thread_fence(.Release)
		intrinsics.volatile_store(
			(^u32)(pmm.phys_to_ptr(ring.cq.doorbell)),
			u32(ring.mutable.cqHead),
		)
	}
	ring_assert_counters_NO_LOCK(ring)
	return waitAddr, waitOld
}
