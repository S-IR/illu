package prove

Op :: enum u16 {
	None,
	Var,
	Const,
	Load,
	Add,
	Sub,
	Carry,
	And,
	Xor,
	Choose,
	Ult,
	Eq,
	Zext,
	Extract,
	Concat,
}
NodeIdx :: distinct u32
Node :: struct {
	value:   u64,
	a, b, c: NodeIdx,
	op:      Op,
	width:   u16,
}
#assert(size_of(Node) == 24)

Uses :: distinct bit_set[0 ..< 64;u64]
USES_MEMORY :: 63
USES_PARAMS :: Uses{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}
#assert(len(Reg) == 16)

Table :: struct {
	nodes:       [dynamic]Node,
	uses:        [dynamic]Uses,
	newestVar:   [dynamic]u64,
	index:       map[Node]NodeIdx,
}
table_make :: proc() -> (t: Table) {
	append(&t.nodes, Node{})
	append(&t.uses, Uses{})
	append(&t.newestVar, 0)
	return t
}
table_add :: proc(t: ^Table, n: Node) -> NodeIdx {
	assert(len(t.nodes) > 0)
	assert(len(t.nodes) < int(max(u32)))
	assert(n.op != .None)
	assert(n.width >= 1 && n.width <= 64)
	assert(int(max(n.a, n.b, n.c)) < len(t.nodes))

	if known, ok := t.index[n]; ok do return known
	idx := NodeIdx(len(t.nodes))
	append(&t.nodes, n)
	append(&t.uses, node_uses(t, n))
	append(&t.newestVar, n.value if n.op == .Var else max(t.newestVar[n.a], t.newestVar[n.b], t.newestVar[n.c]))
	t.index[n] = idx
	return idx
}

node_uses :: proc(t: ^Table, n: Node) -> (uses: Uses) {
	uses = t.uses[n.a] + t.uses[n.b] + t.uses[n.c]
	if n.op == .Var do uses += {int(n.value % USES_MEMORY)}
	if n.op == .Load do uses += {USES_MEMORY}
	return uses
}
width_mask :: proc(width: u16) -> u64 {
	assert(width >= 1 && width <= 64)
	return max(u64) >> (64 - width)
}
node_const :: proc(t: ^Table, idx: NodeIdx) -> (value: u64, ok: bool) {
	node := t.nodes[idx]
	return node.value, node.op == .Const
}
node_reversed_less :: proc(t: ^Table, idx: NodeIdx) -> NodeIdx {
	node := t.nodes[idx]
	if node.op != .Ult do return 0
	return table_add_ult(t, node.b, node.a)
}
node_is :: proc(t: ^Table, idx: NodeIdx, value: u64) -> bool {
	known, ok := node_const(t, idx)
	return ok && known == value
}
node_split_offset :: proc(t: ^Table, idx: NodeIdx) -> (base: NodeIdx, offset: u64) {
	node := t.nodes[idx]
	if node.op != .Add do return idx, 0
	added, ok := node_const(t, node.b)
	if !ok do return idx, 0
	return node.a, added
}
node_narrow :: proc(t: ^Table, idx: NodeIdx, width: u16) -> (narrow: NodeIdx, ok: bool) {
	node := t.nodes[idx]
	if node.op == .Zext && t.nodes[node.a].width == width do return node.a, true
	if node.op == .Const && node.value <= width_mask(width) do return table_add_const(t, node.value, width), true
	return 0, false
}
nodes_narrow :: proc(t: ^Table, a, b: NodeIdx) -> (narrowA, narrowB: NodeIdx, ok: bool) {
	wide := t.nodes[a] if t.nodes[a].op == .Zext else t.nodes[b]
	if wide.op != .Zext do return 0, 0, false
	width := t.nodes[wide.a].width
	narrowA = node_narrow(t, a, width) or_return
	narrowB = node_narrow(t, b, width) or_return
	return narrowA, narrowB, true
}
nodes_width :: proc(t: ^Table, a, b: NodeIdx) -> u16 {
	assert(a != 0 && b != 0)
	assert(t.nodes[a].width == t.nodes[b].width)
	return t.nodes[a].width
}
nodes_sort :: proc(t: ^Table, a, b: NodeIdx) -> (NodeIdx, NodeIdx) {
	if t.nodes[a].op == .Const do return b, a
	if t.nodes[b].op == .Const do return a, b
	return min(a, b), max(a, b)
}

table_add_var :: proc(t: ^Table, id: u64, width: u16) -> NodeIdx {
	return table_add(t, {op = .Var, width = width, value = id})
}
table_add_const :: proc(t: ^Table, value: u64, width: u16) -> NodeIdx {
	return table_add(t, {op = .Const, width = width, value = value & width_mask(width)})
}
table_add_bool :: proc(t: ^Table, value: bool) -> NodeIdx {
	return table_add_const(t, u64(value), 1)
}
table_add_load :: proc(t: ^Table, addr: NodeIdx) -> NodeIdx {
	assert(t.nodes[addr].width == 64)
	return table_add(t, {op = .Load, width = 8, a = addr})
}

table_add_carry :: proc(t: ^Table, x, y: NodeIdx) -> NodeIdx {
	width := nodes_width(t, x, y)
	a, b := nodes_sort(t, x, y)
	if added, ok := node_const(t, b); ok {
		if added == 0 do return table_add_bool(t, false)
		return table_add_not(t, table_add_ult(t, a, table_add_const(t, -added, width)))
	}
	return table_add(t, {op = .Carry, width = 1, a = a, b = b})
}
table_add_and :: proc(t: ^Table, x, y: NodeIdx) -> NodeIdx {
	width := nodes_width(t, x, y)
	a, b := nodes_sort(t, x, y)
	if a == b do return a
	if mask, ok := node_const(t, b); ok {
		if mask == 0 do return b
		if mask == width_mask(width) do return a
		if known, bothOk := node_const(t, a); bothOk do return table_add_const(t, known & mask, width)
	}
	if width == 1 {
		if table_add_not(t, a) == b do return table_add_bool(t, false)
		if greater, ok := nodes_greater(t, a, b); ok do return greater
		if greater, ok := nodes_greater(t, b, a); ok do return greater
	}
	if narrowA, narrowB, ok := nodes_narrow(t, a, b); ok {
		return table_add_zext(t, table_add_and(t, narrowA, narrowB), width)
	}
	return table_add(t, {op = .And, width = width, a = a, b = b})
}
nodes_greater :: proc(t: ^Table, notLess, notEqual: NodeIdx) -> (greater: NodeIdx, ok: bool) {
	lessIdx := table_add_not(t, notLess)
	less := t.nodes[lessIdx]
	if less.op != .Ult do return 0, false
	if table_add_eq(t, less.a, less.b) != table_add_not(t, notEqual) do return 0, false
	return table_add_ult(t, less.b, less.a), true
}
table_add_xor :: proc(t: ^Table, x, y: NodeIdx) -> NodeIdx {
	width := nodes_width(t, x, y)
	a, b := nodes_sort(t, x, y)
	if a == b do return table_add_const(t, 0, width)
	if flips, ok := node_const(t, b); ok {
		if flips == 0 do return a
		if known, bothOk := node_const(t, a); bothOk do return table_add_const(t, known ~ flips, width)
		inner := t.nodes[a]
		if inner.op == .Xor {
			if innerFlips, innerOk := node_const(t, inner.b); innerOk {
				return table_add_xor(t, inner.a, table_add_const(t, innerFlips ~ flips, width))
			}
		}
	}
	if narrowA, narrowB, ok := nodes_narrow(t, a, b); ok {
		return table_add_zext(t, table_add_xor(t, narrowA, narrowB), width)
	}
	return table_add(t, {op = .Xor, width = width, a = a, b = b})
}
table_add_not :: proc(t: ^Table, a: NodeIdx) -> NodeIdx {
	width := t.nodes[a].width
	return table_add_xor(t, a, table_add_const(t, max(u64), width))
}
table_add_or :: proc(t: ^Table, a, b: NodeIdx) -> NodeIdx {
	if narrowA, narrowB, ok := nodes_narrow(t, a, b); ok {
		return table_add_zext(t, table_add_or(t, narrowA, narrowB), nodes_width(t, a, b))
	}
	return table_add_not(t, table_add_and(t, table_add_not(t, a), table_add_not(t, b)))
}
table_add_choose :: proc(t: ^Table, cond, yes, no: NodeIdx) -> NodeIdx {
	width := nodes_width(t, yes, no)
	assert(t.nodes[cond].width == 1)
	if yes == no do return yes
	if known, ok := node_const(t, cond); ok do return yes if known == 1 else no
	if width == 1 {
		return table_add_or(t, table_add_and(t, cond, yes), table_add_and(t, table_add_not(t, cond), no))
	}
	if narrowYes, narrowNo, ok := nodes_narrow(t, yes, no); ok {
		return table_add_zext(t, table_add_choose(t, cond, narrowYes, narrowNo), width)
	}
	return table_add(t, {op = .Choose, width = width, a = yes, b = no, c = cond})
}
table_add_ult :: proc(t: ^Table, a, b: NodeIdx) -> NodeIdx {
	width := nodes_width(t, a, b)
	if a == b || node_is(t, b, 0) || node_is(t, a, width_mask(width)) do return table_add_bool(t, false)
	na, nb := t.nodes[a], t.nodes[b]
	if na.op == .Const && nb.op == .Const do return table_add_bool(t, na.value < nb.value)
	if node_is(t, a, 0) do return table_add_not(t, table_add_eq(t, b, a))
	if node_is(t, b, 1) do return table_add_eq(t, a, table_add_const(t, 0, width))
	if na.op == .Add && (na.a == b || na.b == b) do return table_add_carry(t, na.a, na.b)
	return table_add(t, {op = .Ult, width = 1, a = a, b = b})
}
table_add_eq :: proc(t: ^Table, x, y: NodeIdx) -> NodeIdx {
	width := nodes_width(t, x, y)
	a, b := nodes_sort(t, x, y)
	if a == b do return table_add_bool(t, true)
	if wanted, ok := node_const(t, b); ok {
		if width == 1 do return a if wanted == 1 else table_add_not(t, a)
		na := t.nodes[a]
		if na.op == .Zext && wanted > width_mask(t.nodes[na.a].width) do return table_add_bool(t, false)
	}
	if narrowA, narrowB, ok := nodes_narrow(t, a, b); ok do return table_add_eq(t, narrowA, narrowB)

	l := linear_difference(t, a, b)
	if len(l.terms) == 0 do return table_add_bool(t, l.added == 0)
	if linear_is_negative(l, l.terms[0].times) do linear_negate(&l)
	left, right := linear_split_signs(t, l)
	if l.added != 0 {
		sum, isNegative := linear_build_terms(t, l)
		left, right = sum, table_add_const(t, l.added if isNegative else -l.added, width)
	}
	left, right = nodes_sort(t, left, right)
	return table_add(t, {op = .Eq, width = 1, a = left, b = right})
}
table_add_zext :: proc(t: ^Table, a: NodeIdx, width: u16) -> NodeIdx {
	assert(a != 0)
	na := t.nodes[a]
	assert(width >= na.width)
	if width == na.width do return a
	if na.op == .Const do return table_add_const(t, na.value, width)
	if na.op == .Zext do return table_add_zext(t, na.a, width)
	return table_add(t, {op = .Zext, width = width, a = a})
}
table_add_sext :: proc(t: ^Table, a: NodeIdx, width: u16) -> NodeIdx {
	narrow := t.nodes[a].width
	assert(width >= narrow)
	if width == narrow do return a
	filled := width - narrow
	sign := table_add_extract(t, a, narrow - 1, 1)
	fill := table_add_choose(t, sign, table_add_const(t, max(u64), filled), table_add_const(t, 0, filled))
	return table_add_concat(t, fill, a)
}
table_add_extract :: proc(t: ^Table, a: NodeIdx, low, width: u16) -> NodeIdx {
	assert(a != 0)
	na := t.nodes[a]
	assert(low < na.width)
	assert(width >= 1 && width <= na.width - low)

	if width == na.width do return a
	#partial switch na.op {
	case .Const:
		return table_add_const(t, na.value >> low, width)
	case .Extract:
		return table_add_extract(t, na.a, low + u16(na.value), width)
	case .Concat:
		split := t.nodes[na.b].width
		if low + width <= split do return table_add_extract(t, na.b, low, width)
		if low >= split do return table_add_extract(t, na.a, low - split, width)
	case .Zext:
		inner := t.nodes[na.a].width
		if low >= inner do return table_add_const(t, 0, width)
		if low + width <= inner do return table_add_extract(t, na.a, low, width)
		return table_add_zext(t, table_add_extract(t, na.a, low, inner - low), width)
	}
	return table_add(t, {op = .Extract, a = a, value = u64(low), width = width})
}
table_add_concat :: proc(t: ^Table, high, low: NodeIdx) -> NodeIdx {
	assert(high != 0 && low != 0)
	nHigh, nLow := t.nodes[high], t.nodes[low]
	width := nHigh.width + nLow.width
	assert(width <= 64)

	if nHigh.op == .Const && nHigh.value == 0 do return table_add_zext(t, low, width)
	if nHigh.op == .Const && nLow.op == .Const {
		return table_add_const(t, nHigh.value << nLow.width | nLow.value, width)
	}
	if nHigh.op == .Extract && nLow.op == .Extract && nHigh.a == nLow.a && nHigh.value == nLow.value + u64(nLow.width) {
		return table_add_extract(t, nLow.a, u16(nLow.value), width)
	}
	return table_add(t, {op = .Concat, a = high, b = low, width = width})
}

Swap :: struct {
	from, to: NodeIdx,
}
table_swap :: proc(t: ^Table, root: NodeIdx, swaps: []Swap) -> NodeIdx {
	swapped := make(map[NodeIdx]NodeIdx, context.temp_allocator)
	swapped[0] = 0
	for swap in swaps {
		assert(t.nodes[swap.from].width == t.nodes[swap.to].width)
		swapped[swap.from] = swap.to
	}
	return table_swap_node(t, root, &swapped)
}
table_swap_node :: proc(t: ^Table, idx: NodeIdx, swapped: ^map[NodeIdx]NodeIdx) -> (out: NodeIdx) {
	if known, ok := swapped[idx]; ok do return known
	node := t.nodes[idx]
	a := table_swap_node(t, node.a, swapped)
	b := table_swap_node(t, node.b, swapped)
	c := table_swap_node(t, node.c, swapped)
	out = table_add_load(t, a) if node.op == .Load else table_add_like(t, node, a, b, c)
	assert(t.nodes[out].width == node.width)
	swapped[idx] = out
	return out
}
table_add_like :: proc(t: ^Table, node: Node, a, b, c: NodeIdx) -> NodeIdx {
	switch node.op {
	case .None, .Load:
		unreachable()
	case .Var:
		return table_add_var(t, node.value, node.width)
	case .Const:
		return table_add_const(t, node.value, node.width)
	case .Add:
		return table_add_add(t, a, b)
	case .Sub:
		return table_add_sub(t, a, b)
	case .Carry:
		return table_add_carry(t, a, b)
	case .And:
		return table_add_and(t, a, b)
	case .Xor:
		return table_add_xor(t, a, b)
	case .Choose:
		return table_add_choose(t, c, a, b)
	case .Ult:
		return table_add_ult(t, a, b)
	case .Eq:
		return table_add_eq(t, a, b)
	case .Zext:
		return table_add_zext(t, a, node.width)
	case .Extract:
		return table_add_extract(t, a, u16(node.value), node.width)
	case .Concat:
		return table_add_concat(t, a, b)
	}
	unreachable()
}
