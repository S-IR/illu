package prove

Spec :: struct {
	fn:   string,
	goal: proc(t: ^Table, start, end: State) -> NodeIdx,
}

prove_less_than_100 :: proc() -> Spec {
	return {fn = "is_less_than_100", goal = prove_less_than_100_goal}
}
prove_less_than_100_goal :: proc(t: ^Table, start, end: State) -> NodeIdx {
	x := start.regs[.Rdi]
	al := table_add_extract(t, end.regs[.Rax], 0, 8)
	expected := table_add_zext(t, table_add_ult(t, x, table_add_const(t, 100, 64)), 8)
	return table_add_eq(t, al, expected)
}
