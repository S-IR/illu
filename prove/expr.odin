package prove

Op :: enum u32 {
	None,
	Var,
	Const,
	Ult,
	Eq,
	Zext,
	Extract,
	Concat,
}
NodeIdx :: distinct u32
Node :: struct {
	value: u64,
	a, b:  NodeIdx,
	op:    Op,
	width: u32, // 1..64 bits
}
#assert(size_of(Node) == 24)

Table :: struct {
	nodes: [dynamic]Node,
	index: map[Node]NodeIdx,
}
table_make :: proc() -> (t: Table) {
	t.nodes = make([dynamic]Node)
	t.index = make(map[Node]NodeIdx)
	append(&t.nodes, {})
	return t
}
table_add :: proc(t: ^Table, n: Node) -> NodeIdx {
	assert(len(t.nodes) > 0)
	assert(len(t.nodes) < int(max(u32)))
	assert(n.op != .None)
	assert(n.width >= 1 && n.width <= 64)

	if n in t.index do return t.index[n]
	e := NodeIdx(len(t.nodes))
	append(&t.nodes, n)
	t.index[n] = e
	return e
}

width_mask :: proc(width: u32) -> u64 {
	if width == 64 do return max(u64)
	return 1 << width - 1
}

table_add_var :: proc(t: ^Table, id: u64, width: u32) -> NodeIdx {
	return table_add(t, {op = .Var, width = width, value = id})
}
table_add_const :: proc(t: ^Table, value: u64, width: u32) -> NodeIdx {
	return table_add(t, {op = .Const, width = width, value = value & width_mask(width)})
}
table_add_ult :: proc(t: ^Table, a, b: NodeIdx) -> NodeIdx {
	assert(a != 0 && b != 0)
	na := t.nodes[a]
	nb := t.nodes[b]
	assert(na.width == nb.width)

	if na.op == .Const && nb.op == .Const do return table_add_const(t, 1 if na.value < nb.value else 0, 1)
	if a == b do return table_add_const(t, 0, 1)
	return table_add(t, {op = .Ult, width = 1, a = a, b = b})
}
table_add_eq :: proc(t: ^Table, a, b: NodeIdx) -> NodeIdx {
	assert(a != 0 && b != 0)
	na := t.nodes[a]
	nb := t.nodes[b]
	assert(na.width == nb.width)

	if a == b do return table_add_const(t, 1, 1)
	if na.op == .Const && nb.op == .Const do return table_add_const(t, 0, 1)
	return table_add(t, {op = .Eq, width = 1, a = min(a, b), b = max(a, b)})
}
table_add_zext :: proc(t: ^Table, a: NodeIdx, width: u32) -> NodeIdx {
	assert(a != 0)
	na := t.nodes[a]
	assert(width >= na.width)
	if width == na.width do return a

	if na.op == .Const do return table_add_const(t, na.value, width)
	return table_add(t, {op = .Zext, width = width, a = a})

}

table_add_extract :: proc(t: ^Table, a: NodeIdx, low, width: u32) -> NodeIdx {
	assert(a != 0)
	na := t.nodes[a]

	assert(low < na.width)
	assert(width <= na.width - low)

	if width == na.width do return a
	if na.op == .Const do return table_add_const(t, (na.value >> low), width)
	if na.op == .Concat {
		split := t.nodes[na.b].width
		if low + width <= split do return table_add_extract(t, na.b, low, width)
		if low >= split do return table_add_extract(t, na.a, low - split, width)

	}
	return table_add(t, {op = .Extract, a = a, value = u64(low), width = width})
}
table_add_concat :: proc(t: ^Table, high, low: NodeIdx) -> NodeIdx {
	assert(high != 0 && low != 0)
	nHigh := t.nodes[high]
	nLow := t.nodes[low]

	width := nHigh.width + nLow.width
	assert(width <= 64)

	if nHigh.op == .Const && nLow.op == .Const do return table_add_const(t, nHigh.value << nLow.width | nLow.value, width)
	return table_add(t, {op = .Concat, a = high, b = low, width = width})

}
