package prove
import "core:slice"
Value :: enum byte {
	Unknown,
	False,
	True,
}
Solver :: struct {
	cnf:    Cnf,
	values: []Value,
	trail:  [dynamic]Lit,
}
solver_make :: proc(c: Cnf) -> (s: Solver) {
	s.cnf = c
	s.values = make([]Value, c.varCount)
	return s
}
lit_value :: proc(s: ^Solver, lit: Lit) -> Value {
	value := s.values[lit.bit]
	if value == .Unknown || !lit.negated do return value
	return .False if value == .True else .True
}
lit_set :: proc(s: ^Solver, lit: Lit) {
	assert(s.values[lit.bit] == .Unknown)
	s.values[lit.bit] = .False if lit.negated else .True
	append(&s.trail, lit)
}
solver_propagate :: proc(s: ^Solver) -> (ok: bool) {
	changed := true
	for changed {
		changed = false
		start: u32 = 0
		for end in s.cnf.ends {
			line := s.cnf.lits[start:end]
			start = end
			holds := false
			unknownCount := 0
			lastUnknown: Lit
			for lit in line {
				switch lit_value(s, lit) {
				case .True:
					holds = true
				case .Unknown:
					unknownCount += 1
					lastUnknown = lit
				case .False:
				}
			}
			if holds do continue
			if unknownCount == 0 do return false
			if unknownCount == 1 {
				lit_set(s, lastUnknown)
				changed = true
			}
		}
	}
	return true
}

solver_undo :: proc(s: ^Solver, at: int) -> (guessed: Lit) {
	assert(at < len(s.trail))
	guessed = s.trail[at]
	for lit in s.trail[at:] do s.values[lit.bit] = .Unknown
	resize(&s.trail, at)
	return guessed
}

solver_solve :: proc(s: ^Solver) -> (found: bool) {
	guesses: [dynamic]int
	for {
		if solver_propagate(s) {
			bit, stuck := slice.linear_search(s.values, Value.Unknown)
			if !stuck do return true

			append(&guesses, len(s.trail))
			lit_set(s, {bit = u32(bit), negated = true})
		} else {
			if len(guesses) == 0 do return false

			guessed := solver_undo(s, pop(&guesses))
			lit_set(s, lit_not(guessed))
		}
	}
}
