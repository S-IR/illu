package prove
import "core:fmt"
import zydis "zydis-odin"


operand_read :: proc(
	t: ^Table,
	s: State,
	op: zydis.ZydisDecodedOperand,
	width: u32,
) -> (
	value: NodeIdx,
	ok: bool,
) {
	#partial switch op.type {
	case .REGISTER:
		reg, low, regWidth := reg_locate(op.reg.value)
		assert(regWidth == width)
		return table_add_extract(t, s.regs[reg], low, width), true
	case .IMMEDIATE:
		return table_add_const(t, op.imm.value.u, width), true
	case:
		return 0, false
	}
}

StepResult :: enum {
	Continue,
	Return,
	Unknown,
}

step :: proc(
	t: ^Table,
	s: State,
	ins: zydis.ZydisDecodedInstruction,
	ops: []zydis.ZydisDecodedOperand,
) -> (
	next: State,
	result: StepResult,
) {
	next = s
	next.rip += u64(ins.length)

	#partial switch ins.mnemonic {
	case .CMP:
		width := u32(ops[0].size)
		a, okA := operand_read(t, s, ops[0], width)
		b, okB := operand_read(t, s, ops[1], width)
		if !okA || !okB do return s, .Unknown
		next.cf = table_add_ult(t, a, b)
		return next, .Continue
	case .SETB:
		if ops[0].type != .REGISTER do return s, .Unknown
		reg, low, _ := reg_locate(ops[0].reg.value)
		next.regs[reg] = reg_merge(t, s.regs[reg], table_add_zext(t, s.cf, 8), low)
		return next, .Continue
	case .RET:
		return next, .Return
	case:
		fmt.printfln("we are missing this mnemonic %v ", ins.mnemonic)
		return s, .Unknown
	}
}
