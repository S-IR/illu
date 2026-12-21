package prove

import elf "../lib/elf"
import "core:fmt"
import "core:os"
import zydis "zydis-odin"

ZYAN_STATUS_ERROR_BIT :: 0x80000000
Verdict :: enum {
	Unknown,
	Proven,
	Fail,
}
main :: proc() {
	if len(os.args) != 2 do panic("usage: prove <executable>")
	exePath := os.args[1]

	file, readErr := os.read_entire_file(exePath, context.allocator)
	if readErr != nil do panic(os.error_string(readErr))

	decoder: zydis.ZydisDecoder
	initStatus := zydis.ZydisDecoderInit(&decoder, .LONG_64, ._64)
	if initStatus & ZYAN_STATUS_ERROR_BIT != 0 do panic(fmt.tprintf("ZydisDecoderInit: %x", initStatus))

	specs := [?]proc() -> Spec{prove_less_than_100}
	for make_spec in specs {
		spec := make_spec()
		code, addr, findErr := elf.find_fn(file, spec.fn)
		if findErr != .None do panic(fmt.tprintf("find_fn %s: %v", spec.fn, findErr))
		fmt.println(spec.fn)
		fmt.println(spec_check(&decoder, spec, code, addr))

	}

}

spec_check :: proc(decoder: ^zydis.ZydisDecoder, spec: Spec, code: []byte, addr: u64) -> Verdict {
	t := table_make()
	start := state_make(&t, addr)
	end := start
	result := StepResult.Continue
	at: u64
	for result == .Continue {
		at = end.rip
		off := int(end.rip - addr)

		ins: zydis.ZydisDecodedInstruction
		ops: [zydis.ZYDIS_MAX_OPERAND_COUNT]zydis.ZydisDecodedOperand
		rest := len(code) - off
		status := zydis.ZydisDecoderDecodeFull(
			decoder,
			&code[off],
			zydis.ZyanUSize(rest),
			&ins,
			&ops,
		)
		if status & ZYAN_STATUS_ERROR_BIT != 0 do panic(fmt.tprintf("decode at %x: %x", addr + u64(off), status))

		end, result = step(&t, end, ins, ops[:])
	}
	if result == .Unknown do return .Unknown

	goal := spec.goal(&t, start, end)
	assert(t.nodes[goal].width == 1)

	c := cnf_make()
	bits := blast(&c, &t, goal)
	cnf_add(&c, lit_not(bits[goal][0]))

	s := solver_make(c)
	if !solver_solve(&s) do return .Proven

	vars: [len(Reg) + 1]u64
	for node, idx in t.nodes {
		if node.op != .Var do continue
		for lit, i in bits[idx] {

			if lit_value(&s, lit) == .True {
				vars[node.value] |= 1 << uint(i)
			}
		}
	}
	values := eval(&t, vars[:])
	assert(values[goal] == 0)

	fmt.printfln("wrong at ret %x", at)
	for node, idx in t.nodes {
		if node.op == .Var && bits[idx] != nil do fmt.printfln("  in  %v = %d", Reg(node.value), vars[node.value])
	}
	fmt.printfln("  out Rax = %d", values[end.regs[.Rax]])
	return .Fail

}
