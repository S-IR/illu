package prove
import "core:slice"
Value :: enum byte {
	Unknown,
	False,
	True,
}
Solver :: struct {
	cnf:      Cnf,
	values:   []Value,
	trail:    [dynamic]Lit,
	reasons:  []u32,
	levels:   []u32,
	blamed:   []bool,
	activity: []f64,
	bump:     f64,
	guesses:  [dynamic]int,
}
NO_LINE :: max(u32)

solver_make :: proc(c: Cnf) -> (s: Solver) {
	s.cnf = c
	s.values = make([]Value, c.varCount)
	s.activity = make([]f64, c.varCount)
	s.bump = 1
	s.reasons = make([]u32, c.varCount)
	s.levels = make([]u32, c.varCount)
	s.blamed = make([]bool, c.varCount)

	return s
}
lit_value :: proc(s: ^Solver, lit: Lit) -> Value {
	value := s.values[lit.bit]
	if value == .Unknown || !lit.negated do return value
	return .False if value == .True else .True
}
lit_set :: proc(s: ^Solver, lit: Lit, reason: u32) {
	assert(s.values[lit.bit] == .Unknown)
	s.values[lit.bit] = .False if lit.negated else .True

	s.reasons[lit.bit] = reason
	s.levels[lit.bit] = u32(len(s.guesses))

	append(&s.trail, lit)
}
solver_propagate :: proc(s: ^Solver) -> (broken: u32) {
	changed := true
	for changed {
		changed = false
		start: u32 = 0
		for end, lineIdx in s.cnf.ends {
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
			if unknownCount == 0 do return u32(lineIdx)
			if unknownCount == 1 {
				lit_set(s, lastUnknown, u32(lineIdx))
				changed = true
			}
		}
	}
	return NO_LINE
}

solver_undo :: proc(s: ^Solver, level: u32) {
	assert(level < u32(len(s.guesses)))
	at := s.guesses[level]
	for lit in s.trail[at:] do s.values[lit.bit] = .Unknown
	resize(&s.trail, int(at))
	resize(&s.guesses, int(level))
}

solver_solve :: proc(s: ^Solver) -> (found: bool) {
	learned: [dynamic]Lit
	for {
		broken := solver_propagate(s)
		if broken == NO_LINE {
			best: int = -1
			for value, i in s.values {
				if value != .Unknown do continue
				if best == -1 || s.activity[i] > s.activity[best] do best = i
			}
			if best == -1 do return true

			append(&s.guesses, len(s.trail))
			lit_set(s, {bit = u32(best), negated = true}, NO_LINE)
		} else {
			if len(s.guesses) == 0 do return false

			solver_learn(s, broken, &learned)
			s.bump /= .95
			if s.bump > 1e100 {
				s.bump *= 1e-100
				for &a in s.activity do a *= 1e-100
			}
			maxLevel: u32 = 0
			for lit in learned[1:] {
				maxLevel = max(maxLevel, s.levels[lit.bit])
			}
			solver_undo(s, maxLevel)
			cnf_add(&s.cnf, ..learned[:])

			lit_set(s, learned[0], u32(len(s.cnf.ends) - 1))
		}
	}
}
solver_line :: proc(s: ^Solver, idx: u32) -> []Lit {
	start := s.cnf.ends[idx - 1] if idx > 0 else 0
	return s.cnf.lits[start:s.cnf.ends[idx]]
}
solver_blame :: proc(s: ^Solver, idx: u32, learned: ^[dynamic]Lit) -> (added: int) {
	assert(idx != NO_LINE)
	for lit in solver_line(s, idx) {
		if lit_value(s, lit) == .True do continue
		if s.blamed[lit.bit] do continue
		if s.levels[lit.bit] == 0 do continue
		s.blamed[lit.bit] = true
		s.activity[lit.bit] += s.bump
		if s.levels[lit.bit] == u32(len(s.guesses)) {
			added += 1
		} else {
			append(learned, lit)
		}
	}
	return added
}
solver_learn :: proc(s: ^Solver, broken: u32, learned: ^[dynamic]Lit) {
	clear(learned)
	append(learned, {})

	open := solver_blame(s, broken, learned)


	#reverse for lit in s.trail {
		if !s.blamed[lit.bit] do continue
		s.blamed[lit.bit] = false
		open -= 1
		if open == 0 {
			learned[0] = lit_not(lit)
			break
		}
		open += solver_blame(s, s.reasons[lit.bit], learned)
	}
	assert(open == 0)
	for lit in learned[1:] {
		s.blamed[lit.bit] = false
	}
}
