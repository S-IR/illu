package syscalls
import "../shared"

RingSq :: struct {
	phys, entrySize, depth, doorbell, tokenOffset: u64,
}

RingCq :: struct {
	phys, entrySize, depth, doorbell, tokenOffset: u64,
	phaseOffset, phaseBit, statusOffset:           u64,
}

RingDesc :: struct {
	sq:            RingSq,
	cq:            RingCq,
	rulesPtr:      u64,
	rulesCount:    u64,
	memory:        u64,
	memorySize:    u64,
}

RingPin :: struct {
	phys, bytes: u64,
}
RING_SLOT_BYTES :: 16
RING_DEPTH_MAX :: 1 << 16

RingLayout :: struct {
	slots, pins, freeTokens, rules, bytes: u64,
}
ring_layout :: proc "contextless" (depth, rulesCount, pinsPerEntry: u64) -> (rl: RingLayout) {
	assert_contextless(depth <= RING_DEPTH_MAX && pinsPerEntry <= rulesCount)
	rl.slots = shared.PAGE_SIZE
	rl.pins = rl.slots + depth * RING_SLOT_BYTES
	rl.rules = rl.pins + depth * pinsPerEntry * size_of(RingPin)
	rl.freeTokens = rl.rules + rulesCount * size_of(ContractRule)
	rl.bytes = (rl.freeTokens + depth * size_of(u16) + shared.PAGE_SIZE - 1) &~ (shared.PAGE_SIZE - 1)
	return rl
}
rules_pin_count :: proc "contextless" (rules: []ContractRule) -> (count: u64) {
	for rule in rules do if rule.op == .Pin do count += 1
	return count
}

RingReapEntry :: struct {
	status: u16,
	done:   bool,
}
#assert(size_of(RingReapEntry) == 4)

when !KERNEL_BUILD {
	syscall_ring_create_userspace :: proc "contextless" (
		desc: ^RingDesc,
		tables: []u64,
	) -> (
		handle: int,
		err: shared.Error,
	) {
		rawErr, rawHandle := syscall_ring_create(
			u64(uintptr(desc)),
			u64(uintptr(raw_data(tables))),
			u64(len(tables)),
		)
		return rawHandle, shared.Error(rawErr)
	}

	syscall_ring_submit_userspace :: proc "contextless" (
		handle: int,
		entries: []$T,
		tokensOut: []u16,
	) -> (
		accepted: u64,
		err: shared.Error,
	) {
		assert_contextless(len(tokensOut) >= len(entries))
		rawErr, rawAccepted := syscall_ring_submit(
			handle,
			u64(uintptr(raw_data(entries))),
			u64(len(entries)),
			u64(uintptr(raw_data(tokensOut))),
		)
		return rawAccepted, shared.Error(rawErr)
	}

	syscall_ring_reap_userspace :: proc "contextless" (
		handle: int,
		tokens: []u16,
		out: []RingReapEntry,
	) -> (
		finished: u64,
		err: shared.Error,
	) {
		assert_contextless(len(out) >= len(tokens))
		rawErr, rawFinished := syscall_ring_reap(
			handle,
			u64(uintptr(raw_data(tokens))),
			u64(len(tokens)),
			u64(uintptr(raw_data(out))),
		)
		return rawFinished, shared.Error(rawErr)
	}

	syscall_ring_wait_userspace :: proc "contextless" (
		handle: int,
		deadline: u64,
	) -> shared.Error {
		return shared.Error(syscall_ring_wait(handle, deadline))
	}

	syscall_ring_destroy_userspace :: proc "contextless" (handle: int) -> shared.Error {
		return shared.Error(syscall_ring_destroy(handle))
	}
}
