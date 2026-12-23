package prove

import "core:fmt"

TABLE_LIMIT :: 256

image_of :: proc(p: ^Prover, addr: u64) -> ^Image {
	return p.harness if addr >= HARNESS_BASE else p.shipped
}
global_in_shipped :: proc(p: ^Prover, addr: u64) -> (shippedAddr: u64, ok: bool) {
	if addr < HARNESS_BASE do return addr, true
	object, isNamed := image_object_at(p.harness^, addr)
	if !isNamed do return addr, true
	if object.name not_in p.shipped.objectNamed && fn_belongs_to_harness(object.name) do return addr, true
	shipped, isShipped := image_object_named(p.shipped^, object.name)
	if !isShipped || shipped.size != object.size {
		p.refused = fmt.aprintf("%s is not the same variable in %s", object.name, p.shipped.path)
		return 0, false
	}
	return shipped.addr + (addr - object.addr), true
}
global_can_access :: proc(p: ^Prover, addr: u64, size: u64, isWrite: bool) -> bool {
	section := image_section_at(image_of(p, addr)^, addr, size) or_return
	return !isWrite || section.flags & SECTION_WRITABLE != 0
}

constant_read :: proc(p: ^Prover, addr: u64, width: u16) -> (value: NodeIdx, ok: bool) {
	data := image_read_constant(image_of(p, addr)^, addr, u64(width / 8)) or_return
	number: u64
	for b, i in data do number |= u64(b) << (8 * uint(i))
	return table_add_const(&p.table, number, width), true
}
constant_table_read :: proc(p: ^Prover, facts: FactIdx, addr: NodeIdx, width: u16) -> (value: NodeIdx, ok: bool) {
	t := &p.table
	l := linear_make(64)
	linear_add(t, &l, addr, 1)
	linear_tidy(&l)
	start := l.added
	if len(l.terms) == 0 do return 0, false
	constant_read(p, start, width) or_return

	times: u64
	for term in l.terms do times |= term.times
	step := times & -times
	l.added = 0
	distance := linear_build(t, l)
	count := u64(1)
	for !always_holds(p, facts, table_add_ult(t, distance, table_add_const(t, count * step, 64))) {
		count *= 2
		if count > TABLE_LIMIT do return 0, false
	}
	value = constant_read(p, start, width) or_return
	for i in 1 ..< count {
		at := table_add_const(t, i * step, 64)
		if !can_happen(p, facts, table_add_eq(t, distance, at)) do continue
		entry := constant_read(p, start + i * step, width) or_return
		value = table_add_choose(t, table_add_eq(t, distance, at), entry, value)
	}
	return value, true
}
