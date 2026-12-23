package prove

import "core:slice"

Blaster :: struct {
	cnf:   Cnf,
	bits:  [dynamic][]Lit,
	loads: [dynamic]NodeIdx,
}

blaster_make :: proc() -> (b: Blaster) {
	b.cnf = cnf_make()
	return b
}
blast :: proc(b: ^Blaster, t: ^Table, goal: NodeIdx) -> []Lit {
	assert(goal != 0)
	todo := make([dynamic]NodeIdx, context.temp_allocator)
	append(&todo, goal)
	for len(todo) > 0 {
		resize(&b.bits, len(t.nodes))
		idx := todo[len(todo) - 1]
		waiting := len(todo)
		node := t.nodes[idx]
		for input in ([3]NodeIdx{node.a, node.b, node.c}) {
			if input != 0 && b.bits[input] == nil do append(&todo, input)
		}
		if len(todo) > waiting do continue
		pop(&todo)
		if b.bits[idx] != nil do continue
		out: []Lit
		if node.op == .Load {
			out = blast_load(b, t, idx)
		} else {
			out = blast_node(&b.cnf, node, b.bits[node.a], b.bits[node.b], b.bits[node.c])
		}
		b.bits[idx] = out
	}
	assert(len(b.bits[goal]) == int(t.nodes[goal].width))
	return b.bits[goal]
}
blast_node :: proc(cnf: ^Cnf, node: Node, a, b, c: []Lit) -> (out: []Lit) {
	if node.op == .Extract do return a[node.value:][:node.width]
	out = make([]Lit, node.width)
	switch node.op {
	case .None, .Extract, .Load:
		unreachable()
	case .Var:
		for &lit, i in out {
			cnf.column = byte(i)
			lit = cnf_var(cnf)
		}
	case .Const:
		for &lit, i in out do lit = lit_const(node.value >> uint(i) & 1 == 1)
	case .Add:
		blast_add(cnf, a, b, LIT_FALSE, out)
	case .Sub:
		blast_add(cnf, a, blast_not(b), LIT_TRUE, out)
	case .Carry:
		out[0] = blast_carry(cnf, a, b, LIT_FALSE)
	case .Ult:
		out[0] = lit_not(blast_carry(cnf, a, blast_not(b), LIT_TRUE))
	case .And:
		for &lit, i in out {
			cnf.column = byte(i)
			lit = cnf_and(cnf, a[i], b[i])
		}
	case .Xor:
		for &lit, i in out {
			cnf.column = byte(i)
			lit = cnf_xor(cnf, a[i], b[i])
		}
	case .Choose:
		for &lit, i in out {
			cnf.column = byte(i)
			lit = cnf_choose(cnf, c[0], a[i], b[i])
		}
	case .Eq:
		out[0] = blast_eq(cnf, a, b)
	case .Zext:
		copy(out, a)
	case .Concat:
		copy(out, b)
		copy(out[len(b):], a)
	}
	return out
}
blast_not :: proc(a: []Lit) -> (out: []Lit) {
	out = slice.clone(a, context.temp_allocator)
	for &lit in out do lit = lit_not(lit)
	return out
}
blast_add :: proc(cnf: ^Cnf, a, b: []Lit, carryIn: Lit, out: []Lit) {
	assert(len(a) == len(b) && len(a) == len(out))
	carry := carryIn
	for &lit, i in out {
		cnf.column = byte(i)
		if i + 1 < len(out) {
			lit, carry = cnf_full_add(cnf, a[i], b[i], carry)
		} else {
			lit = cnf_xor3(cnf, a[i], b[i], carry)
		}
	}
}
blast_carry :: proc(cnf: ^Cnf, a, b: []Lit, carryIn: Lit) -> (carry: Lit) {
	assert(len(a) == len(b))
	carry = carryIn
	for i in 0 ..< len(a) {
		cnf.column = byte(i)
		carry = cnf_majority(cnf, a[i], b[i], carry)
	}
	return carry
}
blast_eq :: proc(cnf: ^Cnf, a, b: []Lit) -> Lit {
	assert(len(a) == len(b))
	same := make([]Lit, len(a), context.temp_allocator)
	for &lit, i in same {
		cnf.column = byte(i)
		lit = lit_not(cnf_xor(cnf, a[i], b[i]))
	}
	return cnf_and_all(cnf, same)
}
blast_load :: proc(b: ^Blaster, t: ^Table, idx: NodeIdx) -> (out: []Lit) {
	SameAddr :: struct {
		load: NodeIdx,
		same: Lit,
	}
	matches := make([dynamic]SameAddr, context.temp_allocator)
	needed := make([dynamic]Lit, context.temp_allocator)
	append(&needed, ..blast(b, t, t.nodes[idx].a))
	for other in b.loads {
		sameAddr := table_add_eq(t, t.nodes[idx].a, t.nodes[other].a)
		if node_is(t, sameAddr, 0) do continue
		same := blast(b, t, sameAddr)[0]
		append(&matches, SameAddr{other, same})
		append(&needed, same)
		append(&needed, ..b.bits[other])
	}
	append(&b.loads, idx)

	out = make([]Lit, 8)
	for &lit, i in out {
		b.cnf.column = byte(i)
		lit = cnf_var(&b.cnf, ..needed[:])
		for match in matches {
			otherLit := b.bits[match.load][i]
			cnf_add(&b.cnf, lit_not(match.same), lit, lit_not(otherLit))
			cnf_add(&b.cnf, lit_not(match.same), lit_not(lit), otherLit)
		}
	}
	return out
}
