package prove

eval :: proc(t: ^Table, vars: []u64) -> (values: []u64) {
	values = make([]u64, len(t.nodes))
	for idx in 1 ..< len(t.nodes) {
		node := t.nodes[idx]

		assert(int(node.a) < idx && int(node.b) < idx)
		a := values[node.a]
		b := values[node.b]
		value: u64
		switch node.op {
		case .None:
			unreachable()
		case .Var:
			value = vars[node.value]
		case .Const:
			value = node.value
		case .Ult:
			value = 1 if a < b else 0
		case .Eq:
			value = 1 if a == b else 0
		case .Zext:
			value = a
		case .Extract:
			value = a >> node.value & width_mask(node.width)
		case .Concat:
			value = a << t.nodes[node.b].width | b
		}
		assert(value <= width_mask(node.width))
		values[idx] = value
	}
	return values
}
