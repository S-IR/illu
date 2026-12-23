package prove

import "core:slice"

Value :: enum byte {
	Unknown,
	False,
	True,
}
Answer :: enum {
	GaveUp,
	None,
	Found,
}
Line :: struct {
	start, count: u32,
	spread:       u32,
	learned:      bool,
}
Watch :: struct {
	line:  u32,
	other: Lit,
}
Solver :: struct {
	lits:         [dynamic]Lit,
	lines:        [dynamic]Line,
	learnedCount: int,
	learnedLimit: int,
	watches:      [dynamic][dynamic]Watch,
	values:       [dynamic]Value,
	trail:        [dynamic]Lit,
	propagated:   int,
	guesses:      [dynamic]int,
	reasons:      [dynamic]u32,
	levels:       [dynamic]u32,
	blamed:       [dynamic]bool,
	lastValues:   [dynamic]bool,
	activity:     [dynamic]f64,
	bump:         f64,
	order:        [dynamic]u32,
	orderAt:      [dynamic]int,
	columns:      [dynamic]byte,
	relevant:     [dynamic]u32,
	isRelevant:   [dynamic]bool,
	learned:      [dynamic]Lit,
	blamedLits:   [dynamic]Lit,
	countedAt:    [dynamic]u32,
	counts:       u32,
	work:         int,
	contradicts:  bool,
}
NO_LINE :: max(u32)
NOT_IN_ORDER :: -1
WORK_LIMIT :: 200_000_000
RESTART_UNIT :: 32

solver_make :: proc() -> (s: Solver) {
	s.bump = 1
	s.learnedLimit = 4000
	return s
}
solver_grow :: proc(s: ^Solver, c: ^Cnf) {
	varCount := c.varCount
	first := u32(len(s.levels))
	assert(varCount >= first)
	resize(&s.watches, int(varCount) * 2)
	resize(&s.values, int(varCount) * 2)
	resize(&s.reasons, int(varCount))
	resize(&s.levels, int(varCount))
	resize(&s.blamed, int(varCount))
	resize(&s.lastValues, int(varCount))
	resize(&s.activity, int(varCount))
	resize(&s.orderAt, int(varCount))
	resize(&s.countedAt, int(varCount) + 1)
	resize(&s.isRelevant, int(varCount))
	append(&s.columns, ..c.columns[first:])
	for bit in first ..< varCount do s.orderAt[bit] = NOT_IN_ORDER
}
solver_take_lines :: proc(s: ^Solver, c: ^Cnf) {
	solver_undo(s, 0)
	solver_grow(s, c)
	start: u32 = 0
	for end in c.ends {
		solver_add_given(s, c.lits[start:end])
		start = end
	}
	clear(&c.lits)
	clear(&c.ends)
}
solver_add_given :: proc(s: ^Solver, line: []Lit) {
	assert(len(s.guesses) == 0)
	open := make([dynamic]Lit, 0, len(line), context.temp_allocator)
	for lit in line {
		switch lit_value(s, lit) {
		case .True:
			return
		case .Unknown:
			append(&open, lit)
		case .False:
		}
	}
	switch len(open) {
	case 0:
		s.contradicts = true
	case 1:
		lit_set(s, open[0], NO_LINE)
	case:
		solver_add_line(s, open[:], 0, false)
	}
}
solver_add_line :: proc(s: ^Solver, lits: []Lit, spread: u32, learned: bool) -> (idx: u32) {
	assert(len(lits) >= 2)
	assert(len(s.lits) + len(lits) <= int(max(u32)))
	idx = u32(len(s.lines))
	append(&s.lines, Line{u32(len(s.lits)), u32(len(lits)), spread, learned})
	append(&s.lits, ..lits)
	append(&s.watches[lit_index(lits[0])], Watch{idx, lits[1]})
	append(&s.watches[lit_index(lits[1])], Watch{idx, lits[0]})
	if learned do s.learnedCount += 1
	return idx
}
solver_line :: proc(s: ^Solver, idx: u32) -> []Lit {
	line := s.lines[idx]
	return s.lits[line.start:][:line.count]
}

lit_value :: proc(s: ^Solver, lit: Lit) -> Value {
	return s.values[lit_index(lit)]
}
lit_set :: proc(s: ^Solver, lit: Lit, reason: u32) {
	assert(lit_value(s, lit) == .Unknown)
	s.values[lit_index(lit)] = .True
	s.values[lit_index(lit_not(lit))] = .False
	s.reasons[lit.bit] = reason
	s.levels[lit.bit] = u32(len(s.guesses))
	append(&s.trail, lit)
}

solver_propagate :: proc(s: ^Solver) -> (broken: u32) {
	for s.propagated < len(s.trail) {
		falsified := lit_not(s.trail[s.propagated])
		s.propagated += 1
		broken = solver_visit_watches(s, falsified)
		if broken != NO_LINE do return broken
	}
	return NO_LINE
}
solver_visit_watches :: proc(s: ^Solver, falsified: Lit) -> (broken: u32) {
	watches := &s.watches[lit_index(falsified)]
	s.work += 1 + len(watches)
	broken = NO_LINE
	kept := 0
	for watch, i in watches {
		if broken != NO_LINE {
			kept += copy(watches[kept:], watches[i:])
			break
		}
		if lit_value(s, watch.other) == .True {
			watches[kept] = watch
			kept += 1
			continue
		}
		line := solver_line(s, watch.line)
		if line[0] == falsified do line[0], line[1] = line[1], line[0]
		assert(line[1] == falsified)

		first := lit_value(s, line[0])
		if first != .True && solver_move_watch(s, line, watch.line) do continue

		watches[kept] = {watch.line, line[0]}
		kept += 1
		if first == .False do broken = watch.line
		if first == .Unknown do lit_set(s, line[0], watch.line)
	}
	resize(watches, kept)
	return broken
}
solver_move_watch :: proc(s: ^Solver, line: []Lit, idx: u32) -> (moved: bool) {
	for &lit in line[2:] {
		if lit_value(s, lit) == .False do continue
		line[1], lit = lit, line[1]
		append(&s.watches[lit_index(line[1])], Watch{idx, line[0]})
		return true
	}
	return false
}

solver_guess :: proc(s: ^Solver, lit: Lit) {
	append(&s.guesses, len(s.trail))
	lit_set(s, lit, NO_LINE)
}
solver_undo :: proc(s: ^Solver, level: int) {
	if level >= len(s.guesses) do return
	at := s.guesses[level]
	#reverse for lit in s.trail[at:] {
		s.values[lit_index(lit)] = .Unknown
		s.values[lit_index(lit_not(lit))] = .Unknown
		s.lastValues[lit.bit] = !lit.negated
		if s.isRelevant[lit.bit] && s.orderAt[lit.bit] == NOT_IN_ORDER do order_add(s, lit.bit)
	}
	resize(&s.trail, at)
	resize(&s.guesses, level)
	s.propagated = at
}

solver_mark_relevant :: proc(s: ^Solver, c: ^Cnf, goal: Lit) {
	assert(len(s.guesses) == 0)
	for bit in s.relevant do s.isRelevant[bit] = false
	for bit in s.order do s.orderAt[bit] = NOT_IN_ORDER
	clear(&s.relevant)
	clear(&s.order)

	append(&s.relevant, goal.bit)
	s.isRelevant[goal.bit] = true
	for i := 0; i < len(s.relevant); i += 1 {
		order_add(s, s.relevant[i])
		for input in cnf_inputs(c, s.relevant[i]) {
			if s.isRelevant[input.bit] do continue
			s.isRelevant[input.bit] = true
			append(&s.relevant, input.bit)
		}
	}
	s.work += len(s.relevant)
}
solver_solve :: proc(s: ^Solver, c: ^Cnf, goal: Lit) -> Answer {
	solver_take_lines(s, c)
	solver_mark_relevant(s, c, goal)
	restarts, sinceRestart: int
	for !solver_is_spent(s) {
		if s.contradicts do return .None
		broken := solver_propagate(s)
		if broken != NO_LINE {
			if len(s.guesses) == 0 {
				s.contradicts = true
				return .None
			}
			solver_learn(s, broken)
			solver_use_learned(s)
			sinceRestart += 1
			continue
		}
		if sinceRestart >= RESTART_UNIT * luby(restarts) {
			restarts += 1
			sinceRestart = 0
			solver_undo(s, 0)
			if s.learnedCount > s.learnedLimit do solver_forget(s)
		}
		if len(s.guesses) == 0 {
			if lit_value(s, goal) == .False do return .None
			if lit_value(s, goal) == .Unknown {
				solver_guess(s, goal)
				continue
			}
		}
		bit, ok := order_next_unknown(s)
		if !ok do return .Found
		solver_guess(s, {bit = bit, negated = !s.lastValues[bit]})
	}
	return .GaveUp
}
solver_is_spent :: proc(s: ^Solver) -> bool {
	return s.work > WORK_LIMIT
}
luby :: proc(restarts: int) -> int {
	size, turn, at := 1, 0, restarts
	for size < at + 1 {
		turn += 1
		size = 2 * size + 1
	}
	for size - 1 != at {
		size = (size - 1) >> 1
		turn -= 1
		at %= size
	}
	return 1 << uint(turn)
}

solver_blame :: proc(s: ^Solver, idx: u32, implied: Lit) -> (added: int) {
	assert(idx != NO_LINE)
	for lit in solver_line(s, idx) {
		if lit == implied || s.blamed[lit.bit] || s.levels[lit.bit] == 0 do continue
		s.blamed[lit.bit] = true
		order_bump(s, lit.bit)
		if int(s.levels[lit.bit]) == len(s.guesses) {
			added += 1
		} else {
			append(&s.learned, lit)
		}
	}
	return added
}
solver_learn :: proc(s: ^Solver, broken: u32) {
	clear(&s.learned)
	append(&s.learned, Lit{})

	open := solver_blame(s, broken, LIT_FALSE)
	#reverse for lit in s.trail {
		if !s.blamed[lit.bit] do continue
		s.blamed[lit.bit] = false
		open -= 1
		if open == 0 {
			s.learned[0] = lit_not(lit)
			break
		}
		open += solver_blame(s, s.reasons[lit.bit], lit)
	}
	assert(open == 0)
	solver_shorten_learned(s)
	s.bump /= .95
	if s.bump > 1e100 do order_rescale(s)
}
solver_shorten_learned :: proc(s: ^Solver) {
	clear(&s.blamedLits)
	append(&s.blamedLits, ..s.learned[1:])
	kept := 1
	for lit in s.blamedLits {
		if solver_follows_from_blamed(s, lit) do continue
		s.learned[kept] = lit
		kept += 1
	}
	resize(&s.learned, kept)
	for lit in s.blamedLits do s.blamed[lit.bit] = false
}
solver_follows_from_blamed :: proc(s: ^Solver, lit: Lit) -> bool {
	reason := s.reasons[lit.bit]
	if reason == NO_LINE do return false
	for other in solver_line(s, reason) {
		if other.bit == lit.bit || s.levels[other.bit] == 0 do continue
		if !s.blamed[other.bit] do return false
	}
	return true
}
solver_use_learned :: proc(s: ^Solver) {
	if len(s.learned) == 1 {
		solver_undo(s, 0)
		lit_set(s, s.learned[0], NO_LINE)
		return
	}
	deepest := 1
	for lit, i in s.learned {
		if i > 0 && s.levels[lit.bit] > s.levels[s.learned[deepest].bit] do deepest = i
	}
	slice.swap(s.learned[:], 1, deepest)
	spread := solver_spread(s, s.learned[:])
	solver_undo(s, int(s.levels[s.learned[1].bit]))
	lit_set(s, s.learned[0], solver_add_line(s, s.learned[:], spread, true))
}
solver_spread :: proc(s: ^Solver, line: []Lit) -> (spread: u32) {
	s.counts += 1
	for lit in line {
		level := s.levels[lit.bit]
		if s.countedAt[level] == s.counts do continue
		s.countedAt[level] = s.counts
		spread += 1
	}
	return spread
}

solver_forget :: proc(s: ^Solver) {
	assert(len(s.guesses) == 0)
	spreads := make([dynamic]u32, 0, s.learnedCount, context.temp_allocator)
	for line in s.lines do if line.learned do append(&spreads, line.spread)
	slice.sort(spreads[:])
	keepSpread := max(2, spreads[len(spreads) / 2])

	oldLits, oldLines := s.lits, s.lines
	s.lits = make([dynamic]Lit, 0, len(oldLits))
	s.lines = make([dynamic]Line, 0, len(oldLines))
	s.learnedCount = 0
	for &watches in s.watches do clear(&watches)
	for line in oldLines {
		if line.learned && line.spread > keepSpread do continue
		lits := oldLits[line.start:][:line.count]
		if solver_already_holds(s, lits) do continue
		solver_add_line(s, lits, line.spread, line.learned)
	}
	delete(oldLits)
	delete(oldLines)
	s.propagated = 0
	s.learnedLimit += s.learnedLimit / 10
}
solver_already_holds :: proc(s: ^Solver, line: []Lit) -> bool {
	for lit in line do if lit_value(s, lit) == .True do return true
	return false
}
