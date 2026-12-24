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
RING_MAGIC :: u64(0x5249_4E47_4C49_5645)
RING_DEAD_MAGIC :: u64(0x5249_4E47_4445_4144)
#assert(RING_MAGIC & PTE_NEVER_SET_BITS != 0 && RING_DEAD_MAGIC & PTE_NEVER_SET_BITS != 0)
#assert(size_of(Ring) <= shared.PAGE_SIZE)
#assert(size_of(RingSlot) == syscalls.RING_SLOT_BYTES)

RingSlotState :: enum u8 {
	Free,
	InFlight,
	Done,
}

RingSlot :: struct {
	owner:  ^ProtectionDomain,
	state:  RingSlotState,
	status: u16,
}

Ring :: struct {
	magic:         u64,
	lock:          spinlock.Spinlock,
	memorySize:    u64,
	pinsPerEntry:  u64,
	sq:            syscalls.RingSq,
	cq:            syscalls.RingCq,
	rules:         []syscalls.ContractRule,
	queues:        [4]syscalls.RingPin,
	mutable:       struct {
		users:      u64,
		sqTail:     u64,
		cqHead:     u64,
		cqPhase:    u8,
		inFlight:   u64,
		slots:      []RingSlot,
		pins:       []syscalls.RingPin,
		freeTokens: []u16,
		freeCount:  u64,
	},
}

syscall_ring_create :: proc(
	descPtr, tablesPtr, tablesCount: u64,
) -> (
	handle: int,
	err: shared.Error,
) {
	caller := gs_read_cpustate().currentGrant.domain
	assert(caller != nil)

	if tablesCount > syscalls.MAX_TABLES_PER_CALL do return 0, .InvalidSize
	tablesBuf: [syscalls.MAX_TABLES_PER_CALL]u64 = ---
	tables := tablesBuf[:tablesCount]

	spinlock.rw_write_lock(&caller.lock)
	defer spinlock.rw_write_unlock(&caller.lock)

	rd: syscalls.RingDesc
	if !user_copy_in_NO_LOCK(caller, mem.ptr_to_bytes(&rd), descPtr) do return 0, .InvalidAddress
	if tablesCount > 0 && !user_copy_in_NO_LOCK(caller, tables, tablesPtr) do return 0, .InvalidAddress

	if rd.sq.depth < 2 || rd.sq.depth > syscalls.RING_DEPTH_MAX do return 0, .InvalidRing
	if rd.cq.depth < 2 || rd.cq.depth > 1 << 16 do return 0, .InvalidRing
	if rd.sq.entrySize == 0 || rd.sq.entrySize > syscalls.CONTRACT_ACCESS_MAX do return 0, .InvalidRing
	if rd.cq.entrySize == 0 do return 0, .InvalidRing
	if !field_fits(rd.sq.tokenOffset, 2, rd.sq.entrySize) do return 0, .InvalidRing
	if !field_fits(rd.cq.tokenOffset, 2, rd.cq.entrySize) do return 0, .InvalidRing
	if !field_fits(rd.cq.statusOffset, 2, rd.cq.entrySize) do return 0, .InvalidRing
	if !field_fits(rd.cq.phaseOffset, 1, rd.cq.entrySize) do return 0, .InvalidRing
	if rd.cq.phaseBit >= 8 do return 0, .InvalidRing
	if rd.sq.doorbell % 4 != 0 || rd.cq.doorbell % 4 != 0 do return 0, .InvalidRing
	if rd.cq.phys % 8 != 0 || rd.cq.entrySize % 8 != 0 do return 0, .InvalidRing

	sqBytes, sqOverflow := intrinsics.overflow_mul(rd.sq.depth, rd.sq.entrySize)
	cqBytes, cqOverflow := intrinsics.overflow_mul(rd.cq.depth, rd.cq.entrySize)
	if sqOverflow || cqOverflow do return 0, .InvalidRing

	queues: [4]syscalls.RingPin
	{
		Range :: struct {
			phys, size: u64,
		}
		ranges := [4]Range {
			{rd.sq.phys, sqBytes},
			{rd.cq.phys, cqBytes},
			{rd.sq.doorbell, 4},
			{rd.cq.doorbell, 4},
		}

		for r, i in ranges {
			if !user_range_accessible_NO_LOCK(caller, r.phys, r.size, false) do return 0, .NotOwned
			if !user_range_accessible_NO_LOCK(caller, r.phys, r.size, true) do return 0, .NoPermission
			start := pmm.addr_round_down_to_page(r.phys)
			queues[i] = {start, pmm.addr_round_up_to_page(r.phys + r.size) - start}
		}
		for a, i in ranges do for b in ranges[i + 1:] {
			if a.phys < b.phys + b.size && b.phys < a.phys + a.size do return 0, .InvalidRing
		}
	}

	if rd.memory % shared.PAGE_SIZE != 0 || rd.memorySize % shared.PAGE_SIZE != 0 do return 0, .InvalidRing
	if rd.memorySize == 0 || rd.memory >= USER_ADDR_END || rd.memorySize > USER_ADDR_END - rd.memory do return 0, .InvalidRing
	if rd.rulesCount == 0 || rd.rulesCount > rd.memorySize / size_of(syscalls.ContractRule) do return 0, .InvalidRules
	unpinned := syscalls.ring_layout(rd.sq.depth, rd.rulesCount, 0)
	if unpinned.bytes > rd.memorySize do return 0, .InvalidSize

	if !pmm.refs_claim(&kernelState.pmm, rd.memory, rd.memorySize) do return 0, .Busy
	defer if err != .None do pmm.refs_remove(&kernelState.pmm, rd.memory, rd.memorySize)
	mem.zero(rawptr(uintptr(rd.memory)), int(rd.memorySize))

	rulesEnd := rd.memory + rd.memorySize
	rules := ([^]syscalls.ContractRule)(uintptr(rulesEnd - rd.rulesCount * size_of(syscalls.ContractRule)))[:rd.rulesCount]
	if !user_copy_in_NO_LOCK(caller, rules, rd.rulesPtr) do return 0, .InvalidAddress
	if !contract_validate(rules, true) do return 0, .InvalidRules
	pinsPerEntry := syscalls.rules_pin_count(rules)
	layout := syscalls.ring_layout(rd.sq.depth, rd.rulesCount, pinsPerEntry)
	if layout.bytes > rd.memorySize do return 0, .InvalidSize
	mem.copy(rawptr(uintptr(rd.memory + layout.rules)), raw_data(rules), len(rules) * size_of(syscalls.ContractRule))
	mem.zero(rawptr(uintptr(rd.memory + layout.freeTokens)), int(rd.memorySize - layout.freeTokens))

	if !handle_map_NO_LOCK(caller, rd.memory, tables) do return 0, .NoTablePage

	ring := (^Ring)(uintptr(rd.memory))
	ring.memorySize = rd.memorySize
	ring.pinsPerEntry = pinsPerEntry
	ring.sq = rd.sq
	ring.cq = rd.cq
	ring.queues = queues
	ring.rules = ([^]syscalls.ContractRule)(uintptr(rd.memory + layout.rules))[:rd.rulesCount]
	ring.mutable.slots = ([^]RingSlot)(uintptr(rd.memory + layout.slots))[:rd.sq.depth]
	ring.mutable.pins = ([^]syscalls.RingPin)(uintptr(rd.memory + layout.pins))[:rd.sq.depth * pinsPerEntry]
	ring.mutable.freeTokens = ([^]u16)(uintptr(rd.memory + layout.freeTokens))[:rd.sq.depth]
	for &token, i in ring.mutable.freeTokens do token = u16(i)
	ring.mutable.freeCount = rd.sq.depth
	ring.mutable.cqPhase = 1
	ring.mutable.users = 1
	for queue in queues do pmm.refs_add(&kernelState.pmm, queue.phys, queue.bytes)
	ring.magic = RING_MAGIC
	return int(rd.memory), .None
}

ring_resolve_NO_LOCK :: proc(handle: int, caller: ^ProtectionDomain) -> (ring: ^Ring, err: shared.Error) {
	addr := transmute(u64)handle
	if !kernel_object_at_NO_LOCK(caller, addr) do return nil, .InvalidHandle
	ring = (^Ring)(uintptr(addr))
	if intrinsics.atomic_load(&ring.magic) != RING_MAGIC do return nil, .InvalidHandle
	return ring, .None
}

region_is_ring_NO_LOCK :: proc(domain: ^ProtectionDomain, r: syscalls.MemRegion) -> bool {
	if r.phys != r.logical || r.size != shared.PAGE_SIZE || r.pageSize != ._4KB do return false
	if !kernel_object_at_NO_LOCK(domain, r.phys) do return false
	magic := intrinsics.atomic_load(&(^Ring)(uintptr(r.phys)).magic)
	return magic == RING_MAGIC || magic == RING_DEAD_MAGIC
}

ring_free_NO_LOCK :: proc(ring: ^Ring) {
	assert(ring.magic == RING_MAGIC)
	assert(ring.mutable.inFlight == 0)
	assert(ring.mutable.freeCount == ring.sq.depth)
	intrinsics.atomic_store(&ring.magic, RING_DEAD_MAGIC)
	for queue in ring.queues do pmm.refs_remove(&kernelState.pmm, queue.phys, queue.bytes)
	pmm.refs_remove(&kernelState.pmm, u64(uintptr(ring)), ring.memorySize)
}

ring_orphan :: proc(ring: ^Ring, pd: ^ProtectionDomain) {
	spinlock.lock(&ring.lock)
	defer spinlock.unlock(&ring.lock)
	if ring.magic != RING_MAGIC do return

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
	assert(ring.mutable.users > 0)
	ring.mutable.users -= 1
	if ring.mutable.users > 0 do return
	ring_cq_drain_NO_LOCK(ring)
	if ring.mutable.inFlight == 0 do ring_free_NO_LOCK(ring)
}

ring_domain_orphan :: proc(pd: ^ProtectionDomain) {
	assert(pd != nil)
	at: u64
	for {
		logical, leaf := pmm.leaf_next(pd.pml4, at) or_break
		at = logical + leaf.bytes
		if .User in leaf.flags || leaf.bytes != shared.PAGE_SIZE do continue
		r := identity_region(logical, logical + shared.PAGE_SIZE, KERNEL_DATA_FLAGS)
		if region_is_ring_NO_LOCK(pd, r) do ring_orphan((^Ring)(uintptr(logical)), pd)
	}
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

	spinlock.rw_read_lock(&caller.lock)
	defer spinlock.rw_read_unlock(&caller.lock)

	ring := ring_resolve_NO_LOCK(handle, caller) or_return
	if n > ring.sq.depth do return 0, .InvalidSize

	total, overflow := intrinsics.overflow_mul(n, ring.sq.entrySize)
	_, wrap := intrinsics.overflow_add(entriesPtr, total)
	if overflow || wrap do return 0, .InvalidAddress
	if !user_range_accessible_NO_LOCK(caller, tokensOutPtr, n * size_of(u16), true) do return 0, .InvalidAddress

	spinlock.lock(&ring.lock)
	defer spinlock.unlock(&ring.lock)
	if ring.magic != RING_MAGIC do return 0, .InvalidHandle

	entryErr: shared.Error
	for i in 0 ..< n {
		if ring.mutable.inFlight == ring.sq.depth - 1 || ring.mutable.freeCount == 0 {
			entryErr = .RingFull; break
		}
		slotBuf: [syscalls.CONTRACT_ACCESS_MAX]byte
		slot := slotBuf[:ring.sq.entrySize]
		if !user_copy_in_NO_LOCK(caller, slot, entriesPtr + i * ring.sq.entrySize) {
			entryErr = .InvalidAddress; break
		}
		token := ring.mutable.freeTokens[ring.mutable.freeCount - 1]

		pins := ring.mutable.pins[u64(token) * ring.pinsPerEntry:][:ring.pinsPerEntry]
		ok := contract_run_NO_LOCK(ring.rules, slot, 0, caller, pins)
		if !ok {
			for &pin in pins do pin = {}
			entryErr = .Denied; break
		}

		for pin in pins do if pin.bytes > 0 do pmm.refs_add(&kernelState.pmm, pin.phys, pin.bytes)
		ring.mutable.freeCount -= 1
		assert(ring.mutable.slots[token].state == .Free)
		assert(ring.mutable.slots[token].owner == nil)
		ok = endian.put_u16(slot[ring.sq.tokenOffset:], .Little, token)
		assert(ok)

		tail := ring.mutable.sqTail
		mem.copy(
			rawptr(uintptr(ring.sq.phys + tail * ring.sq.entrySize)),
			raw_data(slot),
			int(ring.sq.entrySize),
		)

		tokenOut := [1]u16{token}
		ok = user_copy_out_NO_LOCK(caller, tokensOutPtr + i * size_of(u16), tokenOut[:])
		assert(ok)

		ring.mutable.slots[token] = {
			owner = caller,
			state = .InFlight,
		}
		ring.mutable.inFlight += 1
		ring.mutable.sqTail = (tail + 1) % ring.sq.depth
		accepted += 1
	}
	ring_assert_counters_NO_LOCK(ring)
	if accepted == 0 {
		assert(entryErr != .None)
		return 0, entryErr
	}
	intrinsics.atomic_thread_fence(.Release)
	intrinsics.volatile_store((^u32)(uintptr(ring.sq.doorbell)), u32(ring.mutable.sqTail))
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

	spinlock.rw_read_lock(&caller.lock)
	defer spinlock.rw_read_unlock(&caller.lock)

	ring := ring_resolve_NO_LOCK(handle, caller) or_return
	if n > ring.sq.depth do return 0, .InvalidSize
	if !user_range_accessible_NO_LOCK(caller, tokensPtr, n * size_of(u16), false) do return 0, .InvalidAddress
	if !user_range_accessible_NO_LOCK(caller, outPtr, n * size_of(syscalls.RingReapEntry), true) do return 0, .InvalidAddress

	spinlock.lock(&ring.lock)
	defer spinlock.unlock(&ring.lock)
	if ring.magic != RING_MAGIC do return 0, .InvalidHandle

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
	ring.mutable.slots[token] = {}
	ring.mutable.freeTokens[ring.mutable.freeCount] = token
	ring.mutable.freeCount += 1
}

syscall_ring_wait :: proc(handle: int, deadline: u64) -> (err: shared.Error) {
	cpu := gs_read_cpustate()
	caller := cpu.currentGrant.domain
	assert(caller != nil)
	waitAddr, waitOld: u64
	{
		spinlock.rw_read_lock(&caller.lock)
		defer spinlock.rw_read_unlock(&caller.lock)
		ring := ring_resolve_NO_LOCK(handle, caller) or_return
		spinlock.lock(&ring.lock)
		defer spinlock.unlock(&ring.lock)
		if ring.magic != RING_MAGIC do return .InvalidHandle
		waitAddr, waitOld = ring_cq_drain_NO_LOCK(ring)

		for slot in ring.mutable.slots {
			if slot.owner == caller && slot.state == .Done do return .None
		}

	}
	if waitAddr == 0 do return .None
	assert(waitAddr % 8 == 0)
	if intrinsics.atomic_load((^u64)(uintptr(waitAddr))) != waitOld do return .None
	if ah.rdtsc_asm() >= deadline do return .Timeout
	return grant_sleep(cpu, {addr = waitAddr, oldValue = waitOld, deadline = deadline})
}

syscall_ring_destroy :: proc(handle: int) -> (err: shared.Error) {
	caller := gs_read_cpustate().currentGrant.domain
	assert(caller != nil)

	ring: ^Ring
	tlbGen: u64
	{
		spinlock.rw_write_lock(&caller.lock)
		defer spinlock.rw_write_unlock(&caller.lock)

		ring = ring_resolve_NO_LOCK(handle, caller) or_return
		spinlock.lock(&ring.lock)
		defer spinlock.unlock(&ring.lock)
		if ring.magic != RING_MAGIC do return .InvalidHandle
		ring_cq_drain_NO_LOCK(ring)

		if ring.mutable.inFlight > 0 do return .Busy

		for slot, token in ring.mutable.slots {
			if slot.state == .Done do ring_slot_free_NO_LOCK(ring, u16(token))
		}
		ring_free_NO_LOCK(ring)
		tlbGen = handle_unmap_NO_LOCK(caller, u64(uintptr(ring)))
	}
	tlb_shootdown(caller, tlbGen)
	pmm.refs_remove(&kernelState.pmm, u64(uintptr(ring)), shared.PAGE_SIZE)
	return .None
}

ring_cq_drain_NO_LOCK :: proc(ring: ^Ring) -> (waitAddr, waitOld: u64) {
	consumed: u64

	for consumed < ring.cq.depth {
		wordAddr :=
			ring.cq.phys + ring.mutable.cqHead * ring.cq.entrySize + (ring.cq.phaseOffset &~ 7)
		word := intrinsics.volatile_load((^u64)(uintptr(wordAddr)))
		phase := u8(word >> ((ring.cq.phaseOffset & 7) * 8 + ring.cq.phaseBit)) & 1
		if phase != ring.mutable.cqPhase {
			waitAddr, waitOld = wordAddr, word; break
		}
		intrinsics.atomic_thread_fence(.Acquire)

		cqe := ([^]byte)(uintptr(ring.cq.phys + ring.mutable.cqHead * ring.cq.entrySize))[:ring.cq.entrySize]

		token, ok := endian.get_u16(cqe[ring.cq.tokenOffset:], .Little); assert(ok)
		status: u16
		status, ok = endian.get_u16(cqe[ring.cq.statusOffset:], .Little); assert(ok)

		if u64(token) < ring.sq.depth && ring.mutable.slots[token].state == .InFlight {
			assert(ring.mutable.inFlight > 0)
			ring.mutable.inFlight -= 1
			for &pin in ring.mutable.pins[u64(token) * ring.pinsPerEntry:][:ring.pinsPerEntry] {
				if pin.bytes > 0 do pmm.refs_remove(&kernelState.pmm, pin.phys, pin.bytes)
				pin = {}
			}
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
			(^u32)(uintptr(ring.cq.doorbell)),
			u32(ring.mutable.cqHead),
		)
	}
	ring_assert_counters_NO_LOCK(ring)
	return waitAddr, waitOld
}
