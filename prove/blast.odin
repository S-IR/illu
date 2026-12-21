package prove

blast :: proc(c: ^Cnf, t: ^Table, goal: NodeIdx) -> (bits: [][]Lit) {
	assert(goal != 0)

	needed := make([]bool, len(t.nodes))
	needed[goal] = true
	for idx := goal; idx >= 1; idx -= 1 {
		node := t.nodes[idx]
		if needed[idx] {
			needed[node.a] = true
			needed[node.b] = true
		}
	}
	bits = make([][]Lit, len(t.nodes))
	for idx in 1 ..= goal {
		if !needed[idx] do continue
		node := t.nodes[idx]
		a := bits[node.a]
		b := bits[node.b]

		if node.op == .Extract {
			bits[idx] = a[node.value:][:node.width]
			continue
		}
		out := make([]Lit, node.width)
		switch node.op {
		case .None, .Extract:
			unreachable()
		case .Var:
			for &lit in out do lit = cnf_var(c)
		case .Const:
			for &lit, i in out do lit = {
				negated = node.value >> uint(i) & 1 == 1,
			}
		case .Ult:
			out[0] = cnf_ult(c, a, b)
		case .Eq:
			out[0] = cnf_eq(c, a, b)
		case .Zext:
			copy(out, a)
		case .Concat:
			copy(out, b)
			copy(out[len(b):], a)
		}
		bits[idx] = out
	}
	return bits
}
