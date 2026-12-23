package prove

import "core:fmt"
import "core:slice"
import "core:strings"

solved_value :: proc(p: ^Prover, idx: NodeIdx) -> (value: u64) {
	if int(idx) >= len(p.blaster.bits) do return 0
	for lit, i in p.blaster.bits[idx] {
		if lit_value(&p.solver, lit) == .True do value |= 1 << uint(i)
	}
	return value
}

replay :: proc(p: ^Prover, expected: string, broken: NodeIdx) -> (report: string, isReal: bool) {
	regs: [Reg]NodeIdx
	for &value, reg in regs do value = table_add_const(&p.table, solved_value(p, p.inputs[reg]), 64)
	stackIsSymbolic := p.stackIsPrivate && int(Reg.Rsp) not_in p.table.uses[broken]
	if stackIsSymbolic do regs[.Rsp] = p.inputs[.Rsp]
	for load in p.blaster.loads {
		if !p.solver.isRelevant[p.blaster.bits[load][0].bit] do continue
		addr, value := solved_value(p, p.table.nodes[load].a), solved_value(p, load)
		if constant, isConstant := constant_read(p, addr, 8); isConstant && !node_is(&p.table, constant, value) do return "", false
		p.memory.known[addr] = byte(value)
	}

	mode, steps := p.mode, p.steps
	p.mode = .Replaying
	outcome, _ := explore(p, state_make(&p.table, &p.memory, p.entry, regs), NO_LOOP)
	p.mode, p.steps = mode, steps
	if p.stackIsPrivate && !stackIsSymbolic && outcome != .Fails do return "", false
	fmt.assertf(outcome == .Fails && p.message == expected, "replay of %s gave %v %s", expected, outcome, p.message)
	return replay_text(p, regs, expected), true
}
replay_text :: proc(p: ^Prover, regs: [Reg]NodeIdx, what: string) -> string {
	text := strings.builder_make()
	fmt.sbprintf(&text, "%s\n", what)
	for reg in PARAM_REGS {
		idx := int(p.inputs[reg])
		if idx >= len(p.blaster.bits) || p.blaster.bits[idx] == nil do continue
		if reg == .Rsp && p.stackIsPrivate do continue
		value := p.table.nodes[regs[reg]].value
		fmt.sbprintf(&text, "    %v = %d (%x)\n", reg, value, value)
	}
	slice.sort(p.memory.reads[:])
	for addr in slice.unique(p.memory.reads[:]) {
		if _, isConstant := constant_read(p, addr, 8); isConstant do continue
		object := image_object_at(image_of(p, addr)^, addr) or_else Object{}
		if object.size == 0 {
			fmt.sbprintf(&text, "    byte at %x = %d\n", addr, p.memory.known[addr])
		} else {
			fmt.sbprintf(&text, "    byte at %s+%x = %d\n", object.name, addr - object.addr, p.memory.known[addr])
		}
	}
	return strings.to_string(text)
}
