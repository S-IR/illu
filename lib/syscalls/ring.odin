package syscalls
import "../shared"
import "base:intrinsics"

RING_HEADER_BYTES :: 512
RING_SLOT_BYTES :: 16
RING_PIN_BYTES :: 16

RingSq :: struct {
	phys, entrySize, depth, doorbell, tokenOffset: u64,
}

RingCq :: struct {
	phys, entrySize, depth, doorbell, tokenOffset: u64,
	phaseOffset, phaseBit, statusOffset:           u64,
}

RingDesc :: struct {
	authority:      u64,
	sq:             RingSq,
	cq:             RingCq,
	authorityPages: u64,
	rulesPtr:       u64,
	rulesCount:     u64,
	steps:          u64,
	pinsPerEntry:   u64,
	listPages:      u64,
	memPtr:         u64,
	memSize:        u64,
}

RingMemLayout :: struct {
	slots, tokens, pins, rules, lists, bytes: u64,
}

ring_mem_layout :: proc "contextless" (
	depth, pinsPerEntry, rulesCount, listPages: u64,
) -> (
	l: RingMemLayout,
	ok: bool,
) {
	slotBytes, slotOverflow := intrinsics.overflow_mul(depth, RING_SLOT_BYTES)
	pinCount, pinCountOverflow := intrinsics.overflow_mul(depth, pinsPerEntry)
	pinBytes, pinOverflow := intrinsics.overflow_mul(pinCount, RING_PIN_BYTES)
	ruleBytes, ruleOverflow := intrinsics.overflow_mul(rulesCount, size_of(ContractRule))
	tokenBytes, tokenOverflow := intrinsics.overflow_mul(depth, size_of(u16))
	listPageCount, listPageCountOverflow := intrinsics.overflow_mul(depth, listPages)
	listBytes, listOverflow := intrinsics.overflow_mul(listPageCount, shared.PAGE_SIZE)
	if slotOverflow || pinCountOverflow || pinOverflow || ruleOverflow || tokenOverflow || listPageCountOverflow || listOverflow do return {}, false

	l.slots = RING_HEADER_BYTES
	tokensEnd: u64
	rulesEnd: u64
	addOverflow: [6]bool
	l.tokens, addOverflow[0] = intrinsics.overflow_add(l.slots, slotBytes)
	tokensEnd, addOverflow[1] = intrinsics.overflow_add(l.tokens, tokenBytes + RING_PIN_BYTES - 1)
	l.pins = tokensEnd / RING_PIN_BYTES * RING_PIN_BYTES
	l.rules, addOverflow[2] = intrinsics.overflow_add(l.pins, pinBytes)
	rulesEnd, addOverflow[3] = intrinsics.overflow_add(l.rules, ruleBytes)
	l.lists, addOverflow[4] = intrinsics.overflow_add(rulesEnd, shared.PAGE_SIZE - 1)
	l.lists = l.lists / shared.PAGE_SIZE * shared.PAGE_SIZE
	l.bytes, addOverflow[5] = intrinsics.overflow_add(l.lists, listBytes)
	for o in addOverflow do if o do return {}, false
	assert_contextless(l.bytes % shared.PAGE_SIZE == 0)
	return l, true
}

RingReapEntry :: struct {
	status: u16,
	done:   bool,
}
#assert(size_of(RingReapEntry) == 4)

when !ODIN_TEST && !KERNEL_BUILD {
	syscall_ring_create_userspace :: proc "contextless" (
		desc: ^RingDesc,
	) -> (
		handle: int,
		err: shared.Error,
	) {
		layout, ok := ring_mem_layout(desc.sq.depth, desc.pinsPerEntry, desc.rulesCount, desc.listPages)
		if !ok do return 0, .InvalidRing
		mem := kernel_pages_alloc_userspace(layout.bytes / shared.PAGE_SIZE) or_return
		desc.memPtr = mem
		desc.memSize = layout.bytes
		for {
			rawErr, rawInfo := syscall_ring_create(u64(uintptr(desc)))
			err = shared.Error(rawErr)
			if err == .None do return int(desc.authority), .None
			if err == .NoTable {
				addr, level := missing_table_decode(rawInfo)
				err = table_link_userspace(max(int), addr, level)
				if err == .None do continue
			}
			freeErr := mem_free_userspace(mem, layout.bytes)
			assert_contextless(freeErr == .None)
			return -1, err
		}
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
