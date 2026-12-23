package prove

order_before :: proc(s: ^Solver, a, b: u32) -> bool {
	if s.columns[a] != s.columns[b] do return s.columns[a] > s.columns[b]
	return s.activity[a] > s.activity[b]
}
order_add :: proc(s: ^Solver, bit: u32) {
	assert(s.orderAt[bit] == NOT_IN_ORDER)
	append(&s.order, bit)
	order_rise(s, len(s.order) - 1)
}
order_rise :: proc(s: ^Solver, from: int) {
	at := from
	bit := s.order[at]
	for at > 0 {
		parent := (at - 1) / 2
		if !order_before(s, bit, s.order[parent]) do break
		order_put(s, at, s.order[parent])
		at = parent
	}
	order_put(s, at, bit)
}
order_sink :: proc(s: ^Solver, from: int) {
	at := from
	bit := s.order[at]
	for {
		child := 2 * at + 1
		if child >= len(s.order) do break
		if child + 1 < len(s.order) && order_before(s, s.order[child + 1], s.order[child]) do child += 1
		if !order_before(s, s.order[child], bit) do break
		order_put(s, at, s.order[child])
		at = child
	}
	order_put(s, at, bit)
}
order_put :: proc(s: ^Solver, at: int, bit: u32) {
	s.order[at] = bit
	s.orderAt[bit] = at
}
order_next_unknown :: proc(s: ^Solver) -> (bit: u32, ok: bool) {
	for len(s.order) > 0 {
		bit = s.order[0]
		s.orderAt[bit] = NOT_IN_ORDER
		last := pop(&s.order)
		if last != bit {
			s.order[0] = last
			order_sink(s, 0)
		}
		if lit_value(s, {bit = bit}) == .Unknown do return bit, true
	}
	return 0, false
}
order_bump :: proc(s: ^Solver, bit: u32) {
	s.activity[bit] += s.bump
	if s.orderAt[bit] != NOT_IN_ORDER do order_rise(s, s.orderAt[bit])
}
order_rescale :: proc(s: ^Solver) {
	s.bump *= 1e-100
	for &activity in s.activity do activity *= 1e-100
}
