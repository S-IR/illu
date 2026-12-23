package sample_proofs

import "../sample"

in_range :: proc(point, start, size: u64) -> bool {
	return point >= start && point - start < size
}

STACK_BYTES :: 8192

is_on_stack :: proc(data: rawptr, size: u64) -> bool {
	here: byte
	stack := u64(uintptr(&here)) - STACK_BYTES / 2
	start := u64(uintptr(data))
	return start - stack < STACK_BYTES || stack - start < size
}

@(export)
prove_is_less_than_100 :: proc(x: u64) {
	assert(sample.is_less_than_100(x) == (x < 100))
}

@(export)
prove_ranges_overlap :: proc(aPhys, aSize, bPhys, bSize, point: u64) {
	if aSize == 0 || aSize > max(u64) - aPhys do return
	if bSize == 0 || bSize > max(u64) - bPhys do return

	overlap := sample.ranges_overlap(aPhys, aSize, bPhys, bSize)
	if in_range(point, aPhys, aSize) && in_range(point, bPhys, bSize) do assert(overlap)
	if overlap {
		first := max(aPhys, bPhys)
		assert(in_range(first, aPhys, aSize) && in_range(first, bPhys, bSize))
	}
}

@(export)
prove_has_range :: proc(length, offset, size: u64) {
	assert(sample.has_range(length, offset, size) == (u128(offset) + u128(size) <= u128(length)))
}

@(export)
prove_align_up :: proc(value, alignment: u64) {
	if alignment == 0 || alignment & (alignment - 1) != 0 do return
	if value > max(u64) - (alignment - 1) do return

	aligned := sample.align_up(value, alignment)
	assert(aligned >= value)
	assert(aligned - value < alignment)
	assert(aligned & (alignment - 1) == 0)
}

@(export)
prove_clamp_100 :: proc(x: u64) {
	assert(sample.clamp_100(x) == min(x, 100))
}

@(export)
prove_add_or_trap :: proc(a, b: u64) {
	if b > max(u64) - a do return
	assert(sample.add_or_trap(a, b) == a + b)
}

@(export)
prove_range_grow :: proc(start, size, bytes: u64) {
	r := sample.Range{start, size}
	grew := sample.range_grow(&r, bytes)
	assert(grew == (bytes <= max(u64) - size))
	assert(r.start == start)
	assert(r.size == (size + bytes if grew else size))
}

@(export)
prove_range_grow_twice :: proc(start, size, bytes: u64) {
	r := sample.Range{start, size}
	grew := sample.range_grow_twice(&r, bytes)
	assert(grew == (u128(size) + 2 * u128(bytes) <= u128(max(u64))))
	assert(r.start == start)
	if grew do assert(r.size == size + 2 * bytes)
}

@(export)
prove_find_byte :: proc(data: [^]byte, count: u64, wanted: byte, earlier: u64) {
	if is_on_stack(data, count) do return

	found := sample.find_byte(data, count, wanted)
	assert(found <= count)
	if found < count do assert(data[found] == wanted)
	if earlier < found do assert(data[earlier] != wanted)
}

main :: proc() {}
