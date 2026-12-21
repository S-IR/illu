package prove

Lit :: bit_field u32 {
	negated: bool | 1,
	bit:     u32  | 31,
}
#assert(size_of(Lit) == 4)
LIT_FALSE :: Lit{}
LIT_TRUE :: Lit {
	negated = true,
}

Cnf :: struct {
	varCount: u32,
	lits:     [dynamic]Lit,
	ends:     [dynamic]u32,
}

lit_not :: proc(a: Lit) -> Lit {
	return {negated = !a.negated, bit = a.bit}
}
cnf_var :: proc(c: ^Cnf) -> (lit: Lit) {
	assert(c.varCount < 1 << 31)
	lit = Lit {
		bit = c.varCount,
	}
	c.varCount += 1
	return lit
}
cnf_add :: proc(c: ^Cnf, line: ..Lit) {
	assert(len(line) > 0)

	for lit in line do assert(lit.bit < c.varCount)
	append(&c.lits, ..line)
	assert(len(c.lits) <= int(max(u32)))
	append(&c.ends, u32(len(c.lits)))
}
cnf_make :: proc() -> (c: Cnf) {
	c.varCount = 1
	cnf_add(&c, LIT_TRUE)
	return c
}
cnf_and :: proc(c: ^Cnf, a, b: Lit) -> Lit {
	if a == LIT_FALSE || b == LIT_FALSE || a == lit_not(b) do return LIT_FALSE
	if a == LIT_TRUE || a == b do return b
	if b == LIT_TRUE do return a

	out := cnf_var(c)
	cnf_add(c, lit_not(out), a)
	cnf_add(c, lit_not(out), b)
	cnf_add(c, out, lit_not(a), lit_not(b))
	return out
}
cnf_or :: proc(c: ^Cnf, a, b: Lit) -> Lit {
	return lit_not(cnf_and(c, lit_not(a), lit_not(b)))
}
cnf_same :: proc(c: ^Cnf, a, b: Lit) -> Lit {
	return cnf_or(c, cnf_and(c, a, b), cnf_and(c, lit_not(a), lit_not(b)))
}
cnf_ult :: proc(c: ^Cnf, a, b: []Lit) -> Lit {
	assert(len(a) > 0 && len(a) == len(b))
	less := LIT_FALSE
	for i in 0 ..< len(a) {
		wins := cnf_and(c, lit_not(a[i]), b[i])
		keeps := cnf_and(c, cnf_same(c, a[i], b[i]), less)
		less = cnf_or(c, wins, keeps)
	}
	return less
}
cnf_eq :: proc(c: ^Cnf, a, b: []Lit) -> Lit {
	assert(len(a) > 0 && len(a) == len(b))
	equal := LIT_TRUE
	for i in 0 ..< len(a) {
		equal = cnf_and(c, equal, cnf_same(c, a[i], b[i]))
	}
	return equal
}
