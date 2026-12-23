package prove

import "core:slice"

Lit :: bit_field u32 {
	negated: bool | 1,
	bit:     u32  | 31,
}
#assert(size_of(Lit) == 4)
LIT_FALSE :: Lit{}
LIT_TRUE :: Lit {
	negated = true,
}

GateKind :: enum u32 {
	And,
	Xor,
	Majority,
	Choose,
}
Gate :: struct {
	kind:    GateKind,
	a, b, c: Lit,
}
#assert(size_of(Gate) == 16)

Cnf :: struct {
	varCount:  u32,
	lits:      [dynamic]Lit,
	ends:      [dynamic]u32,
	gates:     map[Gate]Lit,
	column:    byte,
	columns:   [dynamic]byte,
	inputs:    [dynamic]Lit,
	inputEnds: [dynamic]u32,
}

lit_not :: proc(a: Lit) -> Lit {
	return {negated = !a.negated, bit = a.bit}
}
lit_index :: proc(a: Lit) -> u32 {
	return transmute(u32)a
}
lit_flip :: proc(a: Lit, flip: bool) -> Lit {
	return {negated = a.negated != flip, bit = a.bit}
}
lit_const :: proc(value: bool) -> Lit {
	return {negated = value}
}
lit_sort :: proc(a, b: Lit) -> (low, high: Lit) {
	if lit_index(a) < lit_index(b) do return a, b
	return b, a
}

cnf_make :: proc() -> (c: Cnf) {
	cnf_var(&c)
	cnf_add(&c, LIT_TRUE)
	return c
}
cnf_var :: proc(c: ^Cnf, inputs: ..Lit) -> (lit: Lit) {
	assert(c.varCount < 1 << 31 - 1)
	lit = Lit {
		bit = c.varCount,
	}
	c.varCount += 1
	append(&c.columns, c.column)
	append(&c.inputs, ..inputs)
	append(&c.inputEnds, u32(len(c.inputs)))
	return lit
}
cnf_inputs :: proc(c: ^Cnf, bit: u32) -> []Lit {
	start := c.inputEnds[bit - 1] if bit > 0 else 0
	return c.inputs[start:c.inputEnds[bit]]
}
cnf_add :: proc(c: ^Cnf, line: ..Lit) {
	assert(len(line) > 0)
	for lit in line do assert(lit.bit < c.varCount)
	append(&c.lits, ..line)
	assert(len(c.lits) <= int(max(u32)))
	append(&c.ends, u32(len(c.lits)))
}
cnf_gate :: proc(c: ^Cnf, gate: Gate) -> (out: Lit, isNew: bool) {
	if known, ok := c.gates[gate]; ok do return known, false
	out = cnf_var(c, gate.a, gate.b, gate.c)
	c.gates[gate] = out
	return out, true
}

cnf_and :: proc(c: ^Cnf, a, b: Lit) -> Lit {
	if a == LIT_FALSE || b == LIT_FALSE || a == lit_not(b) do return LIT_FALSE
	if a == LIT_TRUE || a == b do return b
	if b == LIT_TRUE do return a

	low, high := lit_sort(a, b)
	out, isNew := cnf_gate(c, {kind = .And, a = low, b = high})
	if !isNew do return out
	cnf_add(c, lit_not(out), a)
	cnf_add(c, lit_not(out), b)
	cnf_add(c, out, lit_not(a), lit_not(b))
	return out
}
cnf_or :: proc(c: ^Cnf, a, b: Lit) -> Lit {
	return lit_not(cnf_and(c, lit_not(a), lit_not(b)))
}
cnf_and_all :: proc(c: ^Cnf, lits: []Lit) -> Lit {
	assert(len(lits) > 0)
	inputs := slice.clone(lits, context.temp_allocator)
	slice.sort_by_key(inputs, lit_index)
	inputs = slice.unique(inputs)
	if inputs[0] == LIT_FALSE do return LIT_FALSE
	if inputs[0] == LIT_TRUE do inputs = inputs[1:]
	if len(inputs) == 0 do return LIT_TRUE
	for lit, i in inputs[1:] do if lit == lit_not(inputs[i]) do return LIT_FALSE
	if len(inputs) == 1 do return inputs[0]
	if len(inputs) == 2 do return cnf_and(c, inputs[0], inputs[1])

	out := cnf_var(c, ..inputs)
	for &lit in inputs {
		cnf_add(c, lit_not(out), lit)
		lit = lit_not(lit)
	}
	append(&c.lits, out)
	cnf_add(c, ..inputs)
	return out
}
cnf_xor :: proc(c: ^Cnf, a, b: Lit) -> Lit {
	flip := a.negated != b.negated
	low, high := lit_sort({bit = a.bit}, {bit = b.bit})
	if low == high do return lit_const(flip)
	if low == LIT_FALSE do return lit_flip(high, flip)

	out, isNew := cnf_gate(c, {kind = .Xor, a = low, b = high})
	if isNew {
		cnf_add(c, lit_not(out), low, high)
		cnf_add(c, lit_not(out), lit_not(low), lit_not(high))
		cnf_add(c, out, lit_not(low), high)
		cnf_add(c, out, low, lit_not(high))
	}
	return lit_flip(out, flip)
}
cnf_xor3 :: proc(c: ^Cnf, a, b, d: Lit) -> Lit {
	flip := a.negated != b.negated != d.negated
	inputs := [3]Lit{{bit = a.bit}, {bit = b.bit}, {bit = d.bit}}
	slice.sort_by_key(inputs[:], lit_index)
	x, y, z := inputs[0], inputs[1], inputs[2]
	if x == y do return lit_flip(z, flip)
	if y == z do return lit_flip(x, flip)
	if x == LIT_FALSE do return lit_flip(cnf_xor(c, y, z), flip)

	out, isNew := cnf_gate(c, {kind = .Xor, a = x, b = y, c = z})
	if isNew {
		for pattern in u32(0) ..< 8 {
			fx, fy, fz := pattern & 1 != 0, pattern & 2 != 0, pattern & 4 != 0
			odd := fx != fy != fz
			cnf_add(c, lit_flip(x, fx), lit_flip(y, fy), lit_flip(z, fz), lit_flip(out, !odd))
		}
	}
	return lit_flip(out, flip)
}
cnf_majority :: proc(c: ^Cnf, a, b, d: Lit) -> Lit {
	inputs := [3]Lit{a, b, d}
	slice.sort_by_key(inputs[:], lit_index)
	x, y, z := inputs[0], inputs[1], inputs[2]
	if x == y do return x
	if y == z do return y
	if x == lit_not(y) do return z
	if y == lit_not(z) do return x
	if x == LIT_FALSE do return cnf_and(c, y, z)
	if x == LIT_TRUE do return cnf_or(c, y, z)

	flip := x.negated
	x, y, z = lit_flip(x, flip), lit_flip(y, flip), lit_flip(z, flip)
	out, isNew := cnf_gate(c, {kind = .Majority, a = x, b = y, c = z})
	if isNew {
		for pair in ([3][2]Lit{{x, y}, {x, z}, {y, z}}) {
			cnf_add(c, lit_not(out), pair[0], pair[1])
			cnf_add(c, out, lit_not(pair[0]), lit_not(pair[1]))
		}
	}
	return lit_flip(out, flip)
}
cnf_full_add :: proc(c: ^Cnf, a, b, carryIn: Lit) -> (sum, carry: Lit) {
	sum = cnf_xor3(c, a, b, carryIn)
	carry = cnf_majority(c, a, b, carryIn)
	for lit in ([5]Lit{a, b, carryIn, sum, carry}) do if lit.bit == 0 do return sum, carry
	for lit in ([3]Lit{a, b, carryIn}) {
		cnf_add(c, lit_not(carry), lit_not(sum), lit)
		cnf_add(c, carry, sum, lit_not(lit))
	}
	return sum, carry
}
cnf_choose :: proc(c: ^Cnf, cond, yes, no: Lit) -> Lit {
	if cond == LIT_TRUE || yes == no do return yes
	if cond == LIT_FALSE do return no
	if yes == lit_not(no) do return cnf_xor(c, cond, no)
	if yes == LIT_TRUE || yes == cond do return cnf_or(c, cond, no)
	if yes == LIT_FALSE || yes == lit_not(cond) do return cnf_and(c, lit_not(cond), no)
	if no == LIT_TRUE || no == lit_not(cond) do return cnf_or(c, lit_not(cond), yes)
	if no == LIT_FALSE || no == cond do return cnf_and(c, cond, yes)

	pick, x, y := cond, yes, no
	if pick.negated do pick, x, y = lit_not(cond), no, yes
	flip := y.negated
	x, y = lit_flip(x, flip), lit_flip(y, flip)
	out, isNew := cnf_gate(c, {kind = .Choose, a = pick, b = x, c = y})
	if isNew {
		cnf_add(c, lit_not(pick), lit_not(x), out)
		cnf_add(c, lit_not(pick), x, lit_not(out))
		cnf_add(c, pick, lit_not(y), out)
		cnf_add(c, pick, y, lit_not(out))
		cnf_add(c, lit_not(x), lit_not(y), out)
		cnf_add(c, x, y, lit_not(out))
	}
	return lit_flip(out, flip)
}
