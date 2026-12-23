package prove

import "core:math/bits"
import "core:slice"

Term :: struct {
	node:  NodeIdx,
	times: u64,
}
Linear :: struct {
	terms: [dynamic]Term,
	added: u64,
	width: u16,
}

linear_make :: proc(width: u16) -> Linear {
	return {width = width, terms = make([dynamic]Term, 0, 8, context.temp_allocator)}
}
linear_add :: proc(t: ^Table, l: ^Linear, idx: NodeIdx, times: u64) {
	node := t.nodes[idx]
	assert(node.width == l.width)
	#partial switch node.op {
	case .Const:
		l.added += node.value * times
		return
	case .Add:
		linear_add(t, l, node.a, times)
		linear_add(t, l, node.b, times)
		return
	case .Sub:
		linear_add(t, l, node.a, times)
		linear_add(t, l, node.b, -times)
		return
	case .Concat:
		if inner, shift, ok := node_shifted_left(t, idx); ok {
			linear_add(t, l, inner, times << shift)
			return
		}
	}
	for &term in l.terms {
		if term.node != idx do continue
		term.times += times
		return
	}
	append(&l.terms, Term{idx, times})
}
node_shifted_left :: proc(t: ^Table, idx: NodeIdx) -> (inner: NodeIdx, shift: u16, ok: bool) {
	node := t.nodes[idx]
	if node.op != .Concat || !node_is(t, node.b, 0) do return 0, 0, false
	high := t.nodes[node.a]
	if high.op != .Extract || high.value != 0 || t.nodes[high.a].width != node.width do return 0, 0, false
	return high.a, t.nodes[node.b].width, true
}
linear_tidy :: proc(l: ^Linear) {
	mask := width_mask(l.width)
	l.added &= mask
	kept := 0
	for term in l.terms {
		if term.times & mask == 0 do continue
		l.terms[kept] = {term.node, term.times & mask}
		kept += 1
	}
	resize(&l.terms, kept)
	slice.sort_by_key(l.terms[:], proc(term: Term) -> NodeIdx {return term.node})
}
linear_is_negative :: proc(l: Linear, times: u64) -> bool {
	return times >> (l.width - 1) & 1 == 1
}
linear_negate :: proc(l: ^Linear) {
	mask := width_mask(l.width)
	l.added = -l.added & mask
	for &term in l.terms do term.times = -term.times & mask
}

linear_build :: proc(t: ^Table, l: Linear) -> NodeIdx {
	added := table_add_const(t, l.added, l.width)
	if len(l.terms) == 0 do return added
	sum, isNegative := linear_build_terms(t, l)
	if isNegative do return table_add(t, {op = .Sub, width = l.width, a = added, b = sum})
	if l.added == 0 do return sum
	return table_add(t, {op = .Add, width = l.width, a = sum, b = added})
}
linear_build_terms :: proc(t: ^Table, l: Linear) -> (sum: NodeIdx, isNegative: bool) {
	assert(len(l.terms) > 0)
	for term in l.terms {
		partIsNegative := linear_is_negative(l, term.times)
		times := (-term.times if partIsNegative else term.times) & width_mask(l.width)
		for ; times != 0; times &= times - 1 {
			part := table_add_shift_left(t, term.node, u16(bits.count_trailing_zeros(times)))
			if sum == 0 {
				sum, isNegative = part, partIsNegative
			} else if isNegative == partIsNegative {
				sum = table_add(t, {op = .Add, width = l.width, a = sum, b = part})
			} else {
				sum, isNegative = linear_subtract(t, sum, part, isNegative)
			}
		}
	}
	return sum, isNegative
}
linear_subtract :: proc(t: ^Table, sum, part: NodeIdx, sumIsNegative: bool) -> (difference: NodeIdx, isNegative: bool) {
	width := nodes_width(t, sum, part)
	sumFirst := Node{op = .Sub, width = width, a = sum, b = part}
	partFirst := Node{op = .Sub, width = width, a = part, b = sum}
	if sumFirst in t.index do return table_add(t, sumFirst), sumIsNegative
	if partFirst in t.index do return table_add(t, partFirst), !sumIsNegative
	return table_add(t, partFirst if sumIsNegative else sumFirst), false
}
linear_difference :: proc(t: ^Table, a, b: NodeIdx) -> (l: Linear) {
	l = linear_make(nodes_width(t, a, b))
	linear_add(t, &l, a, 1)
	linear_add(t, &l, b, max(u64))
	linear_tidy(&l)
	return l
}
linear_split_signs :: proc(t: ^Table, l: Linear) -> (positive, negative: NodeIdx) {
	plus, minus := linear_make(l.width), linear_make(l.width)
	for term in l.terms {
		if linear_is_negative(l, term.times) {
			append(&minus.terms, Term{term.node, -term.times & width_mask(l.width)})
		} else {
			append(&plus.terms, term)
		}
	}
	return linear_build(t, plus), linear_build(t, minus)
}

table_add_add :: proc(t: ^Table, a, b: NodeIdx) -> NodeIdx {
	l := linear_make(nodes_width(t, a, b))
	linear_add(t, &l, a, 1)
	linear_add(t, &l, b, 1)
	linear_tidy(&l)
	return linear_build(t, l)
}
table_add_sub :: proc(t: ^Table, a, b: NodeIdx) -> NodeIdx {
	return linear_build(t, linear_difference(t, a, b))
}
table_add_shift_left :: proc(t: ^Table, a: NodeIdx, shift: u16) -> NodeIdx {
	if shift == 0 do return a
	width := t.nodes[a].width
	assert(shift < width)
	return table_add_concat(t, table_add_extract(t, a, 0, width - shift), table_add_const(t, 0, shift))
}
