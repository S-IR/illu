package sample

import "base:intrinsics"

@(export)
is_less_than_100 :: proc(x: u64) -> bool {
	return x < 100
}

@(export)
ranges_overlap :: proc "contextless" (aPhys, aSize, bPhys, bSize: u64) -> bool {
	return aPhys < bPhys + bSize && bPhys < aPhys + aSize
}

@(export)
has_range :: proc "contextless" (length, offset, size: u64) -> bool {
	return offset <= length && size <= length - offset
}

@(export)
align_up :: proc "contextless" (value, alignment: u64) -> u64 {
	return (value + alignment - 1) & ~(alignment - 1)
}

@(export)
clamp_100 :: proc "contextless" (x: u64) -> u64 {
	if x > 100 do return 100
	return x
}

@(export)
add_or_trap :: proc "contextless" (a, b: u64) -> u64 {
	sum, overflowed := intrinsics.overflow_add(a, b)
	if overflowed do intrinsics.trap()
	return sum
}

Range :: struct {
	start, size: u64,
}

@(export)
range_grow :: proc "contextless" (r: ^Range, bytes: u64) -> bool {
	if bytes > max(u64) - r.size do return false
	r.size += bytes
	return true
}

@(export)
range_grow_twice :: proc "contextless" (r: ^Range, bytes: u64) -> bool {
	return #force_no_inline range_grow(r, bytes) && #force_no_inline range_grow(r, bytes)
}

@(export)
find_byte :: proc "contextless" (data: [^]byte, count: u64, wanted: byte) -> u64 {
	for i in 0 ..< count {
		if data[i] == wanted do return i
	}
	return count
}

main :: proc() {}
