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
	owner:  ^ProtectionDomain,
	state:  RingSlotState,
	status: u16,
}

Ring :: struct {
	lock:          spinlock.Spinlock,
	authorityPtr:  ^byte,
	sq:            syscalls.RingSq,
	cq:            syscalls.RingCq,
	authoritySize: u64,
	rules:         []syscalls.ContractRule,
	mutable:       struct {
		sqTail:     u64,
		cqHead:     u64,
		cqPhase:    u8,
		inFlight:   u64,
		slots:      []RingSlot,
		freeTokens: []u16,
		freeCount:  u64,
	},
}

syscall_ring_create :: proc(descPtr: u64) -> (handle: int, err: shared.Error) {
	caller := gs_read_cpustate().currentGrant.domain
	assert(caller != nil)

	callerGuards := [][]byte{mem.ptr_to_bytes(caller)}
	spinlock.rw_read_lock(&caller.lock, callerGuards)
	defer spinlock.rw_read_unlock(&caller.lock, callerGuards)

	rd: syscalls.RingDesc
	if !user_copy_in_NO_LOCK(caller, mem.ptr_to_bytes(&rd), descPtr) do return 0, .InvalidAddress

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
	if rd.authoritySize == 0 || rd.authoritySize > rd.sq.depth - 1 do return 0, .InvalidRing
	if rd.cq.phys % 8 != 0 || rd.cq.entrySize % 8 != 0 do return 0, .InvalidRing

	sqBytes, sqOverflow := intrinsics.overflow_mul(rd.sq.depth, rd.sq.entrySize)
	cqBytes, cqOverflow := intrinsics.overflow_mul(rd.cq.depth, rd.cq.entrySize)
	if sqOverflow || cqOverflow do return 0, .InvalidRing

	{
		if !user_range_accessible_NO_LOCK(caller, rd.authorityPtr, rd.authoritySize, true) do return 0, .NoPermission


		Range :: struct {
			phys, size: u64,
		}
		ranges := [4]Range {
			{rd.sq.phys, sqBytes},
			{rd.cq.phys, cqBytes},
			{rd.sq.doorbell, 4},
			{rd.cq.doorbell, 4},
		}

		for r in ranges {
			if !user_range_accessible_NO_LOCK(caller, r.phys, r.size, false) do return 0, .NotOwned
			if !user_range_accessible_NO_LOCK(caller, r.phys, r.size, true) do return 0, .NoPermission
		}
		for a, i in ranges do for b in ranges[i + 1:] {
			if a.phys < b.phys + b.size && b.phys < a.phys + a.size do return 0, .InvalidRing
		}
	}

	memory := ring_memory_from_caller(caller, rd) or_return
	assert(u64(len(memory.slots)) == rd.sq.depth && u64(len(memory.freeTokens)) == rd.sq.depth)
	for &token, i in memory.freeTokens do token = u16(i)

	ring := memory.ring
	ring.authorityPtr = (^byte)(uintptr(rd.authorityPtr))
	ring.sq = rd.sq
	ring.cq = rd.cq
	ring.authoritySize = rd.authoritySize
	ring.rules = memory.rules
	ring.mutable.slots = memory.slots
	ring.mutable.freeTokens = memory.freeTokens
	ring.mutable.freeCount = rd.sq.depth
	ring.mutable.cqPhase = 1
	return memory.handle, .None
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

	callerGuards := [][]byte{mem.ptr_to_bytes(caller)}
	spinlock.rw_read_lock(&caller.lock, callerGuards)
	defer spinlock.rw_read_unlock(&caller.lock, callerGuards)

	ring, cap := ring_resolve_NO_LOCK(handle, caller) or_return
	if n > ring.sq.depth do return 0, .InvalidSize

	total, overflow := intrinsics.overflow_mul(n, ring.sq.entrySize)
	_, wrap := intrinsics.overflow_add(entriesPtr, total)
	if overflow || wrap do return 0, .InvalidAddress
	if !user_range_accessible_NO_LOCK(caller, tokensOutPtr, n * size_of(u16), true) do return 0, .InvalidAddress

	ringGuards := [][]byte {
		mem.ptr_to_bytes(&ring.mutable),
		mem.slice_to_bytes(ring.mutable.slots),
		mem.slice_to_bytes(ring.mutable.freeTokens),
	}
	spinlock.lock(&ring.lock, ringGuards)
	defer spinlock.unlock(&ring.lock, ringGuards)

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

		ok := contract_run_NO_LOCK(ring.rules, slot, 0, caller)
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
		owned += 1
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

	callerGuards := [][]byte{mem.ptr_to_bytes(caller)}
	spinlock.rw_read_lock(&caller.lock, callerGuards)
	defer spinlock.rw_read_unlock(&caller.lock, callerGuards)

	ring, _ := ring_resolve_NO_LOCK(handle, caller) or_return
	if n > ring.sq.depth do return 0, .InvalidSize
	if !user_range_accessible_NO_LOCK(caller, tokensPtr, n * size_of(u16), false) do return 0, .InvalidAddress
	if !user_range_accessible_NO_LOCK(caller, outPtr, n * size_of(syscalls.RingReapEntry), true) do return 0, .InvalidAddress

	ringGuards := [][]byte {
		mem.ptr_to_bytes(&ring.mutable),
		mem.slice_to_bytes(ring.mutable.slots),
		mem.slice_to_bytes(ring.mutable.freeTokens),
	}
	spinlock.lock(&ring.lock, ringGuards)
	defer spinlock.unlock(&ring.lock, ringGuards)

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
		callerGuards := [][]byte{mem.ptr_to_bytes(caller)}
		spinlock.rw_read_lock(&caller.lock, callerGuards)
		defer spinlock.rw_read_unlock(&caller.lock, callerGuards)
		ring, _ := ring_resolve_NO_LOCK(handle, caller) or_return
		ringGuards := [][]byte {
			mem.ptr_to_bytes(&ring.mutable),
			mem.slice_to_bytes(ring.mutable.slots),
			mem.slice_to_bytes(ring.mutable.freeTokens),
		}
		spinlock.lock(&ring.lock, ringGuards)
		defer spinlock.unlock(&ring.lock, ringGuards)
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

	callerGuards := [][]byte{mem.ptr_to_bytes(caller)}
	spinlock.rw_read_lock(&caller.lock, callerGuards)
	defer spinlock.rw_read_unlock(&caller.lock, callerGuards)

	ring, _ := ring_resolve_NO_LOCK(handle, caller) or_return
	ringGuards := [][]byte {
		mem.ptr_to_bytes(&ring.mutable),
		mem.slice_to_bytes(ring.mutable.slots),
		mem.slice_to_bytes(ring.mutable.freeTokens),
	}
	spinlock.lock(&ring.lock, ringGuards)
	defer spinlock.unlock(&ring.lock, ringGuards)
	ring_cq_drain_NO_LOCK(ring)

	if ring.mutable.inFlight > 0 do return .Busy

	for slot, token in ring.mutable.slots {
		if slot.state == .Done do ring_slot_free_NO_LOCK(ring, u16(token))
	}
	assert(ring.mutable.freeCount == ring.sq.depth)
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

		cqe := ([^]u8)(uintptr(ring.cq.phys + ring.mutable.cqHead * ring.cq.entrySize))[:ring.cq.entrySize]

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
			(^u32)(uintptr(ring.cq.doorbell)),
			u32(ring.mutable.cqHead),
		)
	}
	ring_assert_counters_NO_LOCK(ring)
	return waitAddr, waitOld
}
