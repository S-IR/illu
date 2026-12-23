package prove

import "core:fmt"
import "core:slice"
import zydis "zydis-odin"

ZYAN_STATUS_ERROR_BIT :: 0x80000000
STEP_LIMIT :: 1_000_000
UNROLL_LIMITS :: [?]int{1, 2, 4, 8, 16}
NO_LOOP :: -1
MAX_DEPTH :: 64

Mode :: enum {
	Proving,
	Unrolling,
	Stating,
	Replaying,
}
Outcome :: enum {
	Safe,
	Fails,
	Unknown,
	Restart,
}
Prover :: struct {
	table:         Table,
	memory:        Memory,
	decoder:       ^zydis.ZydisDecoder,
	shipped:       ^Image,
	harness:       ^Image,
	entry:         u64,
	run:           ^Run,
	report:        ^Report,
	target:        struct {
		name:       string,
		using info: ShippedFn,
	},
	stackIsPrivate: bool,
	isReusing:     bool,
	isCareful:     bool,
	reused:        map[string]bool,
	blaster:       Blaster,
	solver:        Solver,
	inputs:        [Reg]NodeIdx,
	facts:         [dynamic]Fact,
	answers:       map[NodeIdx]Answer,
	loopHeads:     [dynamic]u64,
	trackedInputs: [dynamic]NodeIdx,
	mode:          Mode,
	steps:         int,
	tripLimit:     int,
	wasCutShort:   bool,
	ranShipped:    bool,
	message:       string,
	refused:       string,
}

prover_make :: proc(run: ^Run, report: ^Report, isReusing, isCareful: bool) -> (p: Prover) {
	p.run = run
	p.report = report
	p.decoder = &run.decoder
	p.shipped = &run.shipped
	p.harness = &run.harness
	p.entry = report.entry
	p.target.name = report.target
	p.stackIsPrivate = report.stackIsPrivate
	p.isReusing = isReusing
	p.isCareful = isCareful
	append(&p.target.calls, ShippedCall{})
	p.table = table_make()
	p.memory = memory_make()
	p.blaster = blaster_make()
	p.solver = solver_make()
	append(&p.facts, Fact{all = table_add_bool(&p.table, true)})
	for reg in PARAM_REGS do p.inputs[reg] = reg_var(&p.table, 0, reg)
	for &input, reg in p.inputs do input = reg_var(&p.table, 0, reg)
	return p
}

facts_add :: proc(p: ^Prover, facts: FactIdx, cond: NodeIdx) -> FactIdx {
	append(&p.facts, Fact{facts, cond, table_add_and(&p.table, p.facts[facts].all, cond)})
	return FactIdx(len(p.facts) - 1)
}
facts_decide :: proc(p: ^Prover, facts: FactIdx, cond: NodeIdx) -> Value {
	t := &p.table
	if known, ok := node_const(t, cond); ok do return .True if known == 1 else .False
	opposite := table_add_not(t, cond)
	impliesTrue, impliesFalse := node_reversed_less(t, opposite), node_reversed_less(t, cond)
	for at := facts; at != 0; at = p.facts[at].previous {
		fact := p.facts[at].cond
		if fact == cond || fact == impliesTrue do return .True
		if fact == opposite || fact == impliesFalse do return .False
	}
	return .Unknown
}
find_input :: proc(p: ^Prover, claim: NodeIdx) -> Answer {
	if known, ok := p.answers[claim]; ok do return known
	answer := solve(p, claim)
	p.answers[claim] = answer
	return answer
}
solve :: proc(p: ^Prover, claim: NodeIdx) -> Answer {
	assert(p.mode != .Replaying)
	if node_is(&p.table, claim, 0) do return .None
	goal := blast(&p.blaster, &p.table, claim)[0]
	answer := solver_solve(&p.solver, &p.blaster.cnf, goal)
	assert(!p.solver.contradicts)
	free_all(context.temp_allocator)
	return answer
}
can_happen :: proc(p: ^Prover, facts: FactIdx, cond: NodeIdx) -> bool {
	uses := p.table.uses[cond]
	everything := ~Uses{}
	for allowed in ([4]Uses{uses, uses + USES_PARAMS, uses + (everything - {USES_MEMORY}), everything}) {
		claim := cond
		for at := facts; at != 0; at = p.facts[at].previous {
			if p.table.uses[p.facts[at].cond] <= allowed do claim = table_add_and(&p.table, claim, p.facts[at].cond)
		}
		if find_input(p, claim) == .None do return false
	}
	return true
}
always_holds :: proc(p: ^Prover, facts: FactIdx, claim: NodeIdx) -> bool {
	return !can_happen(p, facts, table_add_not(&p.table, claim))
}

place_name :: proc(p: ^Prover, addr: u64) -> string {
	fn, ok := image_fn_at(image_of(p, addr)^, addr)
	if !ok do return fmt.aprintf("%x", addr)
	return fmt.aprintf("%s+%x", fn.name, addr - fn.addr)
}
fetch :: proc(p: ^Prover, addr: u64) -> (ins: Instruction, ok: bool) {
	fn := image_fn_at(image_of(p, addr)^, addr) or_return
	code := fn.code[addr - fn.addr:]
	status := zydis.ZydisDecoderDecodeFull(p.decoder, raw_data(code), zydis.ZyanUSize(len(code)), &ins.info, &ins.ops)
	return ins, status & ZYAN_STATUS_ERROR_BIT == 0
}

Search :: struct {
	todo:  [dynamic]State,
	loop:  int,
	depth: int,
	backs: [dynamic]State,
}
explore :: proc(p: ^Prover, start: State, loop: int) -> (outcome: Outcome, backs: [dynamic]State) {
	search := Search {
		loop  = loop,
		depth = start.depth,
	}
	defer delete(search.todo)
	append(&search.todo, start)
	for len(search.todo) > 0 {
		s := pop(&search.todo)
		p.steps += 1
		if p.steps > STEP_LIMIT || solver_is_spent(&p.solver) do return unknown(p, "too much work"), search.backs
		outcome = explore_step(p, &search, s)
		if outcome != .Safe do return outcome, search.backs
	}
	return .Safe, search.backs
}
unknown :: proc(p: ^Prover, message: string) -> Outcome {
	p.message = message
	return .Unknown
}
explore_step :: proc(p: ^Prover, search: ^Search, s: State) -> Outcome {
	free_all(context.temp_allocator)
	ins, ok := fetch(p, s.rip)
	if !ok do return unknown(p, fmt.aprintf("no code at %s", place_name(p, s.rip)))

	result := step(p, s, ins)
	switch result.event {
	case .Unsupported:
		if p.refused != "" do return unknown(p, p.refused)
		if ins.mnemonic == .RET do return unknown(p, fmt.aprintf("the return address may be overwritten at %s", place_name(p, s.rip)))
		return unknown(p, fmt.aprintf("cannot run %s at %s", zydis.ZydisMnemonicGetString(ins.mnemonic), place_name(p, s.rip)))
	case .Next:
		return arrive(p, search, s.rip, result.next)
	case .Jump:
		if result.next.depth > MAX_DEPTH do return unknown(p, fmt.aprintf("calls are nested too deep at %s", place_name(p, s.rip)))
		return arrive_by_jump(p, search, s.rip, result.next)
	case .Trap:
		if search.loop != NO_LOOP do return .Safe
		if p.mode == .Stating {
			state_promise(p, s.facts, table_add_bool(&p.table, false))
			return .Safe
		}
		return report_failure(p, s, fmt.aprintf("trap at %s", place_name(p, s.rip)))
	case .Fork:
		taken := result.next
		taken.rip = result.target
		yes, no := split_on(p, s.facts, result.cond)
		if facts, possible := yes.?; possible {
			taken.facts = facts
			arrive(p, search, s.rip, taken) or_return
		}
		if facts, possible := no.?; possible {
			result.next.facts = facts
			arrive(p, search, s.rip, result.next) or_return
		}
	}
	return .Safe
}
split_on :: proc(p: ^Prover, facts: FactIdx, cond: NodeIdx) -> (yes, no: Maybe(FactIdx)) {
	switch facts_decide(p, facts, cond) {
	case .True:
		return facts, nil
	case .False:
		return nil, facts
	case .Unknown:
	}
	opposite := table_add_not(&p.table, cond)
	if !can_happen(p, facts, cond) do return nil, facts_add(p, facts, opposite)
	if !can_happen(p, facts, opposite) do return facts_add(p, facts, cond), nil
	return facts_add(p, facts, cond), facts_add(p, facts, opposite)
}

arrive_by_jump :: proc(p: ^Prover, search: ^Search, from: u64, jumped: State) -> Outcome {
	s := jumped
	if s.isInShipped && s.depth < p.target.calls[s.call].depth do shipped_leave(p, &s) or_return
	if s.rip == EXIT_ADDR {
		assert(s.depth == -1)
		return .Safe
	}
	fn, ok := image_fn_at(image_of(p, s.rip)^, s.rip)
	if !ok do return unknown(p, fmt.aprintf("%s jumps to %x, which is not code", place_name(p, from), s.rip))
	if s.rip != fn.addr do return arrive(p, search, from, s)
	if fn.name == "runtime::assert" do return arrive_at_assert(p, search, from, s)
	if fn_belongs_to_harness(fn.name) && s.rip >= HARNESS_BASE do return arrive(p, search, from, s)
	if s.rip < HARNESS_BASE {
		if after, used := theorem_use(p, s, fn.name); used do return arrive_by_jump(p, search, from, after)
		return arrive(p, search, from, s)
	}

	shippedFn, isShipped := image_fn_named(p.shipped^, fn.name)
	if !isShipped do return unknown(p, fmt.aprintf("%s is not in %s", fn.name, p.shipped.path))
	p.ranShipped = true
	next := s
	next.rip = shippedFn.addr
	if p.mode == .Stating {
		if !state_call(p, &next) do return unknown(p, p.target.blockedBecause)
		return arrive_by_jump(p, search, from, next)
	}
	if p.mode == .Replaying do return arrive(p, search, from, next)
	if after, used := theorem_use(p, next, fn.name); used do return arrive_by_jump(p, search, from, after)
	shipped_enter(p, &next) or_return
	return arrive(p, search, from, next)
}
arrive_at_assert :: proc(p: ^Prover, search: ^Search, from: u64, s: State) -> Outcome {
	condition := table_add_extract(&p.table, s.regs[.Rdi], 0, 8)
	isBroken := table_add_eq(&p.table, condition, table_add_const(&p.table, 0, 8))
	if p.mode == .Stating do state_promise(p, s.facts, table_add_not(&p.table, isBroken))
	yes, no := split_on(p, s.facts, isBroken)
	if facts, possible := yes.?; possible && search.loop == NO_LOOP && p.mode != .Stating {
		broken := s
		broken.facts = facts
		report_failure(p, broken, fmt.aprintf("assert(%s) in %s", assert_text(p, s), place_name(p, from))) or_return
	}
	if facts, possible := no.?; possible {
		after := s
		after.facts = facts
		if !step_return(p, &after) do return unknown(p, fmt.aprintf("return address of assert in %s is not known", place_name(p, from)))
		return arrive_by_jump(p, search, from, after)
	}
	return .Safe
}
assert_text :: proc(p: ^Prover, s: State) -> string {
	addr, addrOk := node_const(&p.table, s.regs[.Rsi])
	size, sizeOk := node_const(&p.table, s.regs[.Rdx])
	if !addrOk || !sizeOk do return "?"
	text, ok := image_read_constant(image_of(p, addr)^, addr, size)
	return string(text) if ok else "?"
}

arrive :: proc(p: ^Prover, search: ^Search, from: u64, s: State) -> Outcome {
	if search.loop != NO_LOOP && s.depth < search.depth do return .Safe
	next := s
	switch p.mode {
	case .Replaying:
	case .Stating:
		if is_backward_jump(p, from, s.rip) do return unknown(p, "the harness has a loop")
	case .Unrolling:
		if is_backward_jump(p, from, s.rip) do next.trips += 1
		if next.trips > p.tripLimit {
			p.wasCutShort = true
			return .Safe
		}
	case .Proving:
		if !slice.contains(p.loopHeads[:], s.rip) {
			if !is_backward_jump(p, from, s.rip) do break
			append(&p.loopHeads, s.rip)
			return .Restart
		}
		for loop, i in next.loops {
			if loop != {s.rip, s.depth} do continue
			if i == search.loop do append(&search.backs, s)
			return .Safe
		}
		next = loop_any_trip(p, s) or_return
	}
	append(&search.todo, next)
	return .Safe
}
is_backward_jump :: proc(p: ^Prover, from, to: u64) -> bool {
	if to > from do return false
	fromFn, fromOk := image_fn_at(image_of(p, from)^, from)
	toFn, toOk := image_fn_at(image_of(p, to)^, to)
	if !fromOk || !toOk do return false
	if fromFn.addr == toFn.addr do return true
	if to != toFn.addr || (from < HARNESS_BASE) != (to < HARNESS_BASE) do return false
	ins := fetch(p, from) or_else Instruction{}
	return ins.mnemonic != .CALL && ins.mnemonic != .RET
}

report_failure :: proc(p: ^Prover, s: State, what: string) -> Outcome {
	if p.mode == .Replaying {
		p.message = what
		return .Fails
	}
	if s.loopsRun > 0 {
		if len(p.loopHeads) > 0 && track_inputs_of(p, s.facts) do return .Restart
		return unknown(p, fmt.aprintf("cannot prove %s for every loop trip", what))
	}
	if solve(p, p.facts[s.facts].all) != .Found do return unknown(p, fmt.aprintf("solver gave up on %s", what))
	report, isReal := replay(p, what, p.facts[s.facts].all)
	if !isReal do return unknown(p, fmt.aprintf("%s needs a pointer into the constants of the executable or into the stack", what))
	p.message = report
	return .Fails
}
track_inputs_of :: proc(p: ^Prover, facts: FactIdx) -> (didAdd: bool) {
	for reg in PARAM_REGS[1:] {
		input := p.inputs[reg]
		if slice.contains(p.trackedInputs[:], input) || !(p.table.uses[input] <= p.table.uses[p.facts[facts].all]) do continue
		append(&p.trackedInputs, input)
		didAdd = true
	}
	return didAdd
}
