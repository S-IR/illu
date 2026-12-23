package prove

import "core:fmt"
import "core:slice"

Changing :: [Reg]NodeIdx

loop_any_trip :: proc(p: ^Prover, s: State) -> (head: State, outcome: Outcome) {
	head = s
	if len(s.loops) == cap(s.loops) do return head, unknown(p, "loops are nested too deep")
	append(&head.loops, Loop{s.rip, s.depth})
	head.loopsRun += 1

	changing: Changing
	backs: [dynamic]State
	for isStable := false; !isStable; {
		backs = explore_loop(p, head) or_return
		isStable = true
		for back in backs {
			if back.memory != head.memory do return head, unknown(p, fmt.aprintf("loop at %s writes memory", place_name(p, s.rip)))
			if loop_forget_changed(p, &head, back, &changing) do isStable = false
		}
	}
	if len(backs) == 0 {
		head.loopsRun = s.loopsRun
		return head, .Safe
	}

	loop_keep_true(p, s, &head, changing, backs[:], loop_limits(p, s, head, changing, backs[:]))
	backs = explore_loop(p, head) or_return
	loop_keep_true(p, s, &head, changing, backs[:], loop_earlier_trips(p, s, head, changing, backs[:]))
	return head, .Safe
}
explore_loop :: proc(p: ^Prover, head: State) -> (backs: [dynamic]State, outcome: Outcome) {
	outcome, backs = explore(p, head, len(head.loops) - 1)
	return backs, outcome
}
loop_forget_changed :: proc(p: ^Prover, head: ^State, back: State, changing: ^Changing) -> (didForget: bool) {
	for &value, reg in head.regs {
		if back.regs[reg] == value || changing[reg] != 0 do continue
		value = reg_var(&p.table, head.loopsRun, reg)
		changing[reg] = value
		didForget = true
	}
	for &value, flag in head.flags {
		if back.flags[flag] == value || value == UNDEFINED do continue
		value = UNDEFINED
		didForget = true
	}
	return didForget
}

loop_limits :: proc(p: ^Prover, s, head: State, changing: Changing, backs: []State) -> (candidates: [dynamic]NodeIdx) {
	t := &p.table
	conds := loop_conds(p, head, backs)
	for current, reg in changing {
		if current == 0 do continue
		candidate_add(&candidates, table_add_not(t, table_add_ult(t, current, s.regs[reg])))
		for cond in conds do loop_limits_from(t, current, cond, &candidates)
	}
	return candidates
}
loop_limits_from :: proc(t: ^Table, current, cond: NodeIdx, candidates: ^[dynamic]NodeIdx) {
	compare := t.nodes[cond]
	if compare.op == .Xor do compare = t.nodes[compare.a]
	if compare.op != .Eq && compare.op != .Ult do return
	if t.nodes[compare.a].width != 64 do return

	l := linear_difference(t, compare.a, compare.b)
	for &term in l.terms {
		if term.node != current do continue
		if term.times == 1 do linear_negate(&l)
		if term.times != max(u64) do return
		term.times = 0
		linear_tidy(&l)
		if len(l.terms) > 0 do l.added = 0
		limit := linear_build(t, l)
		candidate_add(candidates, table_add_ult(t, current, limit))
		candidate_add(candidates, table_add_not(t, table_add_ult(t, limit, current)))
		candidate_add(candidates, table_add_not(t, table_add_ult(t, current, limit)))
		return
	}
}
loop_earlier_trips :: proc(p: ^Prover, s, head: State, changing: Changing, backs: []State) -> (candidates: [dynamic]NodeIdx) {
	conds := loop_conds(p, head, backs)
	uses: Uses
	for cond in conds do uses += p.table.uses[cond]
	for current, reg in changing {
		if current == 0 || !loop_counts_up(&p.table, current, reg, backs) do continue
		for input in p.trackedInputs {
			if p.table.uses[input] <= uses do continue
			for cond in conds do loop_earlier_trip(&p.table, current, s.regs[reg], input, cond, &candidates)
		}
	}
	return candidates
}
loop_conds :: proc(p: ^Prover, head: State, backs: []State) -> (conds: [dynamic]NodeIdx) {
	for back in backs {
		for at := back.facts; at != head.facts; at = p.facts[at].previous {
			loop_conds_inside(p, head, back, p.facts[at].cond, &conds)
		}
	}
	return conds
}
loop_conds_inside :: proc(p: ^Prover, head, back: State, cond: NodeIdx, conds: ^[dynamic]NodeIdx) {
	t := &p.table
	node := t.nodes[cond]
	if node.width != 1 || node.op == .Const do return
	if reg_var_loop(t.newestVar[cond]) <= head.loopsRun {
		opposite := table_add_not(t, cond)
		if always_holds(p, back.facts, cond) do candidate_add(conds, cond)
		else if always_holds(p, back.facts, opposite) do candidate_add(conds, opposite)
		return
	}
	for part in ([]NodeIdx{node.a, node.b, node.c}) do loop_conds_inside(p, head, back, part, conds)
}
loop_counts_up :: proc(t: ^Table, current: NodeIdx, reg: Reg, backs: []State) -> bool {
	for back in backs {
		base, added := node_split_offset(t, back.regs[reg])
		if base != current || added != 1 do return false
	}
	return true
}
loop_earlier_trip :: proc(t: ^Table, current, first, earlier, cond: NodeIdx, candidates: ^[dynamic]NodeIdx) {
	condEarlier := table_swap(t, cond, {{current, earlier}})
	if condEarlier == cond do return
	isEarlier := table_add_and(t, table_add_not(t, table_add_ult(t, earlier, first)), table_add_ult(t, earlier, current))
	candidate_add(candidates, table_add_or(t, table_add_not(t, isEarlier), condEarlier))
}
candidate_add :: proc(candidates: ^[dynamic]NodeIdx, candidate: NodeIdx) {
	if !slice.contains(candidates[:], candidate) do append(candidates, candidate)
}

loop_keep_true :: proc(p: ^Prover, s: State, head: ^State, changing: Changing, backs: []State, guesses: [dynamic]NodeIdx) {
	candidates := guesses
	loop_drop_unless(p, s.facts, changing, s, &candidates)
	for didDrop := true; didDrop; {
		didDrop = false
		for back in backs {
			assumed := loop_add_facts(p, back.facts, candidates[:])
			if loop_drop_unless(p, assumed, changing, back, &candidates) do didDrop = true
		}
	}
	for candidate in candidates do if !always_holds(p, head.facts, candidate) do head.facts = facts_add(p, head.facts, candidate)
}
loop_add_facts :: proc(p: ^Prover, facts: FactIdx, candidates: []NodeIdx) -> (all: FactIdx) {
	all = facts
	for candidate in candidates do all = facts_add(p, all, candidate)
	return all
}
loop_drop_unless :: proc(p: ^Prover, facts: FactIdx, changing: Changing, at: State, candidates: ^[dynamic]NodeIdx) -> (didDrop: bool) {
	for i := len(candidates) - 1; i >= 0; i -= 1 {
		if always_holds(p, facts, loop_claim_at(p, candidates[i], changing, at)) do continue
		ordered_remove(candidates, i)
		didDrop = true
	}
	return didDrop
}
loop_claim_at :: proc(p: ^Prover, candidate: NodeIdx, changing: Changing, at: State) -> NodeIdx {
	swaps: [dynamic; len(Reg)]Swap
	for current, reg in changing do if current != 0 do append(&swaps, Swap{current, at.regs[reg]})
	return table_swap(&p.table, candidate, swaps[:])
}
