package prove

import "core:fmt"
import "core:sync"
import zydis "zydis-odin"

KEPT_REGS :: bit_set[Reg]{.Rbx, .Rbp, .R12, .R13, .R14, .R15}

Theorem :: struct {
	table:         Table,
	needs:         NodeIdx,
	promises:      [dynamic]NodeIdx,
	storesNothing: bool,
}
ShippedCall :: struct {
	outside, inside: [Reg]NodeIdx,
	memory:          StoreIdx,
	facts:           FactIdx,
	depth:           int,
}
ShippedFn :: struct {
	calls:          [dynamic]ShippedCall,
	needs:          NodeIdx,
	promises:       [dynamic]NodeIdx,
	stores:         bool,
	blockedBecause: string,
}

harness_target :: proc(decoder: ^zydis.ZydisDecoder, harness: ^Image, code: []byte, addr: u64) -> (target: string, callsAssume: bool) {
	several: bool
	for at := 0; at < len(code); {
		ins: Instruction
		status := zydis.ZydisDecoderDecodeFull(decoder, raw_data(code[at:]), zydis.ZyanUSize(len(code[at:])), &ins.info, &ins.ops)
		if status & ZYAN_STATUS_ERROR_BIT != 0 do return "", callsAssume
		at += int(ins.length)
		if ins.mnemonic != .CALL && ins.mnemonic != .JMP || ins.ops[0].type != .IMMEDIATE do continue
		fn, ok := image_fn_at(harness^, addr + u64(at) + ins.ops[0].imm.value.u)
		if !ok do continue
		if fn.name == "assume::stack_is_private" do callsAssume = true
		if fn_belongs_to_harness(fn.name) || fn.name == target do continue
		several ||= target != ""
		target = fn.name
	}
	return "" if several else target, callsAssume
}

shipped_enter :: proc(p: ^Prover, s: ^State) -> Outcome {
	t := &p.table
	call := ShippedCall{s.regs, s.regs, s.memory, s.facts, s.depth}
	if s.call != 0 do p.target.blockedBecause = "it is called more than once"
	if p.isCareful {
		s.loopsRun += 1
		for &value, reg in s.regs {
			if reg == .Rsp || reg not_in KEPT_REGS && value == p.inputs[reg] do continue
			value = reg_var(t, s.loopsRun, reg)
		}
		s.flags = {}
		call.inside = s.regs
	}
	append(&p.target.calls, call)
	s.call = len(p.target.calls) - 1
	s.isInShipped = true
	return .Safe
}
shipped_leave :: proc(p: ^Prover, s: ^State) -> Outcome {
	t := &p.table
	call := p.target.calls[s.call]
	s.isInShipped = false
	if !p.isCareful do return .Safe

	for reg in KEPT_REGS {
		if s.regs[reg] != call.inside[reg] do return unknown(p, fmt.aprintf("it may change %v", reg))
		s.regs[reg] = call.outside[reg]
	}
	if s.regs[.Rsp] != table_add_add(t, call.outside[.Rsp], table_add_const(t, 8, 64)) do return unknown(p, "it may change Rsp")

	beforeCall := p.memory.stores[call.memory].previous
	for at := s.memory; at != call.memory && at != beforeCall; at = p.memory.stores[at].previous {
		p.target.stores = true
		if !store_is_below(p, p.memory.stores[at], call.outside[.Rsp]) do p.target.blockedBecause = "it writes memory"
	}
	uses := t.uses[s.regs[.Rax]] + t.uses[s.regs[.Rdx]]
	for at := s.facts; at != call.facts; at = p.facts[at].previous do uses += t.uses[p.facts[at].cond]
	if int(Reg.Rsp) in uses do p.target.blockedBecause = "its result may depend on the stack address, assume.stack_is_private() rules that out"
	return .Safe
}
store_is_below :: proc(p: ^Prover, store: Store, rsp: NodeIdx) -> bool {
	distance, ok := node_const(&p.table, table_add_sub(&p.table, rsp, store.addr))
	return ok && distance >= u64(p.table.nodes[store.value].width / 8) && distance < STACK_LIMIT
}
STACK_LIMIT :: 1 << 20

theorem_make :: proc(p: ^Prover) -> (theorem: Theorem, ok: bool) {
	if p.target.name == "" do p.target.blockedBecause = "it calls several shipped fns"
	if p.target.blockedBecause != "" do return {}, false
	p.target.needs = table_add_bool(&p.table, false)
	if prove_in_mode(p, .Stating) != .Safe {
		p.target.blockedBecause = p.message
		return {}, false
	}
	seen := make(map[NodeIdx]bool)
	defer delete(seen)
	if !theorem_can_say(p, p.target.needs, &seen) do return {}, false
	for promise in p.target.promises do if !theorem_can_say(p, promise, &seen) do return {}, false
	return Theorem{p.table, p.target.needs, p.target.promises, !p.target.stores}, true
}
theorem_can_say :: proc(p: ^Prover, idx: NodeIdx, seen: ^map[NodeIdx]bool) -> bool {
	if idx == 0 || idx in seen do return true
	seen[idx] = true
	node := p.table.nodes[idx]
	if node.op == .Var {
		reg := Reg(node.value % len(Reg))
		isInput := reg_var_loop(node.value) == 0 && reg not_in KEPT_REGS && reg != .Rsp
		isResult := reg_var_loop(node.value) == 1 && (reg == .Rax || reg == .Rdx)
		if !isInput && !isResult {
			p.target.blockedBecause = fmt.aprintf("the harness talks about %v, which is not an input or a result", reg)
			return false
		}
	}
	return theorem_can_say(p, node.a, seen) && theorem_can_say(p, node.b, seen) && theorem_can_say(p, node.c, seen)
}
state_call :: proc(p: ^Prover, s: ^State) -> (ok: bool) {
	for at := s.memory; at != 0; at = p.memory.stores[at].previous {
		if !addr_is_on_stack(p, p.memory.stores[at].addr) {
			p.target.blockedBecause = "the harness writes memory"
			return false
		}
	}
	if s.loopsRun != 0 {
		p.target.blockedBecause = "it is called more than once"
		return false
	}
	p.target.needs = table_add_or(&p.table, p.target.needs, p.facts[s.facts].all)
	s.loopsRun = 1
	regs_forget(p, s)
	return step_return(p, s)
}
state_promise :: proc(p: ^Prover, facts: FactIdx, cond: NodeIdx) {
	append(&p.target.promises, table_add_or(&p.table, table_add_not(&p.table, p.facts[facts].all), cond))
}
regs_forget :: proc(p: ^Prover, s: ^State) {
	for &value, reg in s.regs do if reg not_in KEPT_REGS && reg != .Rsp do value = reg_var(&p.table, s.loopsRun, reg)
	s.flags = {}
}

theorem_use :: proc(p: ^Prover, s: State, name: string) -> (after: State, used: bool) {
	if !p.isReusing || p.mode != .Proving || name == p.target.name do return s, false
	after = s
	after.loopsRun += 1
	regs_forget(p, &after)
	for &report in p.run.reports {
		if report.target != name || &report == p.report || !report_require(p, &report) do continue
		theorem := report.theorem.? or_continue
		if !theorem.storesNothing && !p.stackIsPrivate do continue

		known := make(map[NodeIdx]NodeIdx)
		defer delete(known)
		for value, reg in s.regs do known[theorem_var(&theorem, 0, reg)] = value
		for reg in ([]Reg{.Rax, .Rdx}) do known[theorem_var(&theorem, 1, reg)] = after.regs[reg]
		known[0] = 0
		if !always_holds(p, s.facts, theorem_node(p, s, &theorem.table, theorem.needs, &known)) do continue
		for promise in theorem.promises {
			after.facts = facts_add(p, after.facts, theorem_node(p, s, &theorem.table, promise, &known))
		}
		p.reused[report.name] = true
		used = true
	}
	if !used do return s, false

	pushed := p.memory.stores[s.memory]
	if !step_return(p, &after) do return s, false
	if p.stackIsPrivate && pushed.addr == s.regs[.Rsp] {
		after.memory = pushed.previous
		after.lostBelowRsp = StoreIdx(len(p.memory.stores) - 1)
	}
	return after, true
}
theorem_var :: proc(theorem: ^Theorem, loop: u64, reg: Reg) -> NodeIdx {
	return theorem.table.index[Node{op = .Var, width = 64, value = loop * len(Reg) + u64(reg)}]
}
theorem_node :: proc(p: ^Prover, s: State, from: ^Table, idx: NodeIdx, known: ^map[NodeIdx]NodeIdx) -> (out: NodeIdx) {
	if value, ok := known[idx]; ok do return value
	node := from.nodes[idx]
	assert(node.op != .Var)
	a := theorem_node(p, s, from, node.a, known)
	b := theorem_node(p, s, from, node.b, known)
	c := theorem_node(p, s, from, node.c, known)
	out = memory_load(p, s, a, 8) if node.op == .Load else table_add_like(&p.table, node, a, b, c)
	assert(p.table.nodes[out].width == node.width)
	known[idx] = out
	return out
}

report_require :: proc(p: ^Prover, other: ^Report) -> (isProven: bool) {
	run := p.run
	sync.lock(&run.lock)
	defer sync.unlock(&run.lock)
	if other.progress != .Done {
		for at := other; at != nil; at = at.waitsFor do if at == p.report do return false
		p.report.waitsFor = other
		if other.progress == .Waiting {
			other.progress = .Running
			sync.unlock(&run.lock)
			report_fill(run, other)
			sync.lock(&run.lock)
		}
		for other.progress != .Done do sync.wait(&run.someDone, &run.lock)
		p.report.waitsFor = nil
	}
	return other.verdict == .Proven
}
