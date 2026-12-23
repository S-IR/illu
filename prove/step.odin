package prove

import "core:math/bits"
import zydis "zydis-odin"

Event :: enum {
	Unsupported,
	Next,
	Jump,
	Fork,
	Trap,
}
Step :: struct {
	event:  Event,
	next:   State,
	cond:   NodeIdx,
	target: u64,
}
Operand :: zydis.ZydisDecodedOperand
Instruction :: struct {
	using info: zydis.ZydisDecodedInstruction,
	ops:        [zydis.ZYDIS_MAX_OPERAND_COUNT]Operand,
}

operand_addr :: proc(p: ^Prover, s: State, op: Operand) -> (addr: NodeIdx, ok: bool) {
	t := &p.table
	assert(op.type == .MEMORY)
	#partial switch op.mem.segment {
	case .DS, .SS, .ES, .CS:
	case:
		return 0, false
	}
	addr = table_add_const(t, u64(op.mem.disp.value), 64)
	if op.mem.base == .RIP {
		global := global_in_shipped(p, u64(op.mem.disp.value) + s.rip) or_return
		addr = table_add_const(t, global, 64)
	} else if op.mem.base != .NONE {
		reg, _, width := reg_locate(op.mem.base) or_return
		if width != 64 do return 0, false
		addr = table_add_add(t, s.regs[reg], addr)
	}
	if op.mem.index != .NONE {
		reg, _, width := reg_locate(op.mem.index) or_return
		if width != 64 do return 0, false
		assert(bits.is_power_of_two(op.mem.scale))
		shift := u16(bits.count_trailing_zeros(op.mem.scale))
		addr = table_add_add(t, addr, table_add_shift_left(t, s.regs[reg], shift))
	}
	return addr, true
}
operand_can_access :: proc(p: ^Prover, addr: NodeIdx, width: u16, isWrite: bool) -> bool {
	known, ok := node_const(&p.table, addr)
	return !ok || p.mode == .Replaying || global_can_access(p, known, u64(width / 8), isWrite)
}
operand_read :: proc(p: ^Prover, s: State, op: Operand, width: u16) -> (value: NodeIdx, ok: bool) {
	#partial switch op.type {
	case .REGISTER:
		reg, low, regWidth := reg_locate(op.reg.value) or_return
		assert(regWidth == width)
		return table_add_extract(&p.table, s.regs[reg], low, width), true
	case .IMMEDIATE:
		return table_add_const(&p.table, op.imm.value.u, width), true
	case .MEMORY:
		addr := operand_addr(p, s, op) or_return
		if width > 64 || !operand_can_access(p, addr, width, false) do return 0, false
		return memory_load(p, s, addr, width), true
	}
	return 0, false
}
operand_write :: proc(p: ^Prover, s: ^State, op: Operand, value: NodeIdx) -> (ok: bool) {
	#partial switch op.type {
	case .REGISTER:
		reg, low, width := reg_locate(op.reg.value) or_return
		assert(width == p.table.nodes[value].width)
		s.regs[reg] = reg_merge(&p.table, s.regs[reg], value, low)
		return true
	case .MEMORY:
		addr := operand_addr(p, s^, op) or_return
		if !operand_can_access(p, addr, p.table.nodes[value].width, true) do return false
		s.memory = memory_store(&p.table, &p.memory, s.memory, addr, value)
		return true
	}
	return false
}
stack_push :: proc(p: ^Prover, s: ^State, value: NodeIdx) {
	assert(p.table.nodes[value].width == 64)
	s.regs[.Rsp] = table_add_sub(&p.table, s.regs[.Rsp], table_add_const(&p.table, 8, 64))
	s.memory = memory_store(&p.table, &p.memory, s.memory, s.regs[.Rsp], value)
}
stack_pop :: proc(p: ^Prover, s: ^State) -> (value: NodeIdx) {
	value = memory_load(p, s^, s.regs[.Rsp], 64)
	s.regs[.Rsp] = table_add_add(&p.table, s.regs[.Rsp], table_add_const(&p.table, 8, 64))
	return value
}

flags_result :: proc(t: ^Table, s: ^State, result: NodeIdx) {
	width := t.nodes[result].width
	s.flags[.Zero] = table_add_eq(t, result, table_add_const(t, 0, width))
	s.flags[.Sign] = table_add_extract(t, result, width - 1, 1)
}
flags_logic :: proc(t: ^Table, s: ^State, result: NodeIdx) {
	flags_result(t, s, result)
	s.flags[.Carry] = table_add_bool(t, false)
	s.flags[.Overflow] = table_add_bool(t, false)
}
flags_add :: proc(t: ^Table, s: ^State, a, b, result, carry: NodeIdx) {
	flags_result(t, s, result)
	s.flags[.Carry] = carry
	bothFlipped := table_add_and(t, table_add_xor(t, a, result), table_add_xor(t, b, result))
	s.flags[.Overflow] = table_add_extract(t, bothFlipped, t.nodes[result].width - 1, 1)
}
flags_sub :: proc(t: ^Table, s: ^State, a, b, result, borrow: NodeIdx) {
	flags_result(t, s, result)
	s.flags[.Carry] = borrow
	flipped := table_add_and(t, table_add_xor(t, a, b), table_add_xor(t, a, result))
	s.flags[.Overflow] = table_add_extract(t, flipped, t.nodes[result].width - 1, 1)
}

condition_read :: proc(t: ^Table, s: State, opcode: byte) -> (cond: NodeIdx, ok: bool) {
	carry, zero, sign, overflow := s.flags[.Carry], s.flags[.Zero], s.flags[.Sign], s.flags[.Overflow]
	switch opcode & 0xf >> 1 {
	case 0:
		cond = overflow
	case 1:
		cond = carry
	case 2:
		cond = zero
	case 3:
		if carry == UNDEFINED || zero == UNDEFINED do return 0, false
		cond = table_add_or(t, carry, zero)
	case 4:
		cond = sign
	case 5:
		return 0, false
	case 6, 7:
		if sign == UNDEFINED || overflow == UNDEFINED do return 0, false
		cond = table_add_xor(t, sign, overflow)
		if opcode & 0xf >> 1 == 7 {
			if zero == UNDEFINED do return 0, false
			cond = table_add_or(t, cond, zero)
		}
	}
	if cond == UNDEFINED do return 0, false
	if opcode & 1 == 1 do cond = table_add_not(t, cond)
	return cond, true
}
jump_target :: proc(p: ^Prover, s: State, op: Operand) -> (target: u64, ok: bool) {
	if op.type == .IMMEDIATE {
		if op.imm.is_relative == 0 do return 0, false
		return s.rip + op.imm.value.u, true
	}
	return node_const(&p.table, operand_read(p, s, op, 64) or_return)
}

step :: proc(p: ^Prover, s: State, ins: Instruction) -> (result: Step) {
	result.next = s
	result.next.rip += u64(ins.length)
	ok: bool
	#partial switch ins.meta.category {
	case .COND_BR:
		ok = step_fork(p, &result, ins)
	case .SETCC, .CMOV:
		ok = step_condition(p, &result.next, ins)
		result.event = .Next
	case:
		#partial switch ins.mnemonic {
		case .JMP, .CALL, .RET:
			ok = step_jump(p, &result.next, ins)
			result.event = .Jump
		case .UD2:
			ok = true
			result.event = .Trap
		case:
			ok = step_plain(p, &result.next, ins)
			result.event = .Next
		}
	}
	if !ok do result.event = .Unsupported
	return result
}
step_fork :: proc(p: ^Prover, result: ^Step, ins: Instruction) -> (ok: bool) {
	if ins.opcode & 0xf0 != 0x70 && ins.opcode & 0xf0 != 0x80 do return false
	result.event = .Fork
	result.cond = condition_read(&p.table, result.next, ins.opcode) or_return
	result.target = jump_target(p, result.next, ins.ops[0]) or_return
	return true
}
step_condition :: proc(p: ^Prover, s: ^State, ins: Instruction) -> (ok: bool) {
	t := &p.table
	cond := condition_read(t, s^, ins.opcode) or_return
	if ins.meta.category == .SETCC do return operand_write(p, s, ins.ops[0], table_add_zext(t, cond, 8))
	width := ins.ops[0].size
	old := operand_read(p, s^, ins.ops[0], width) or_return
	new := operand_read(p, s^, ins.ops[1], width) or_return
	return operand_write(p, s, ins.ops[0], table_add_choose(t, cond, new, old))
}
step_jump :: proc(p: ^Prover, s: ^State, ins: Instruction) -> (ok: bool) {
	#partial switch ins.mnemonic {
	case .JMP:
		s.rip = jump_target(p, s^, ins.ops[0]) or_return
	case .CALL:
		target := jump_target(p, s^, ins.ops[0]) or_return
		stack_push(p, s, table_add_const(&p.table, s.rip, 64))
		s.rip = target
		s.depth += 1
	case .RET:
		if ins.operand_count_visible != 0 do return false
		return step_return(p, s)
	}
	return true
}
step_return :: proc(p: ^Prover, s: ^State) -> (ok: bool) {
	s.rip = node_const(&p.table, stack_pop(p, s)) or_return
	for len(s.loops) > 0 && s.loops[len(s.loops) - 1].depth == s.depth do pop(&s.loops)
	s.depth -= 1
	return true
}
step_plain :: proc(p: ^Prover, s: ^State, ins: Instruction) -> (ok: bool) {
	t := &p.table
	width := ins.ops[0].size
	#partial switch ins.mnemonic {
	case .NOP, .PAUSE:
		return true
	case .MOV:
		return operand_write(p, s, ins.ops[0], operand_read(p, s^, ins.ops[1], width) or_return)
	case .MOVZX:
		narrow := operand_read(p, s^, ins.ops[1], ins.ops[1].size) or_return
		return operand_write(p, s, ins.ops[0], table_add_zext(t, narrow, width))
	case .MOVSX, .MOVSXD:
		narrow := operand_read(p, s^, ins.ops[1], ins.ops[1].size) or_return
		return operand_write(p, s, ins.ops[0], table_add_sext(t, narrow, width))
	case .LEA:
		addr := operand_addr(p, s^, ins.ops[1]) or_return
		return operand_write(p, s, ins.ops[0], table_add_extract(t, addr, 0, width))
	case .PUSH:
		if width != 64 do return false
		stack_push(p, s, operand_read(p, s^, ins.ops[0], 64) or_return)
		return true
	case .POP:
		if width != 64 do return false
		return operand_write(p, s, ins.ops[0], stack_pop(p, s))
	case .ADD, .ADC, .SUB, .SBB, .CMP, .AND, .TEST, .XOR:
		a := operand_read(p, s^, ins.ops[0], width) or_return
		b := operand_read(p, s^, ins.ops[1], width) or_return
		result := step_arithmetic(t, s, ins.mnemonic, a, b) or_return
		if ins.mnemonic == .CMP || ins.mnemonic == .TEST do return true
		return operand_write(p, s, ins.ops[0], result)
	case .OR:
		a := operand_read(p, s^, ins.ops[0], width) or_return
		b := operand_read(p, s^, ins.ops[1], width) or_return
		result := table_add_or(t, a, b)
		flags_logic(t, s, result)
		return operand_write(p, s, ins.ops[0], result)
	case .INC, .DEC:
		carry := s.flags[.Carry]
		a := operand_read(p, s^, ins.ops[0], width) or_return
		result := step_arithmetic(t, s, .ADD if ins.mnemonic == .INC else .SUB, a, table_add_const(t, 1, width)) or_return
		s.flags[.Carry] = carry
		return operand_write(p, s, ins.ops[0], result)
	case .NEG:
		a := operand_read(p, s^, ins.ops[0], width) or_return
		result := step_arithmetic(t, s, .SUB, table_add_const(t, 0, width), a) or_return
		return operand_write(p, s, ins.ops[0], result)
	case .NOT:
		return operand_write(p, s, ins.ops[0], table_add_not(t, operand_read(p, s^, ins.ops[0], width) or_return))
	case .SHL, .SHR, .SAR:
		return step_shift(p, s, ins)
	case .SHLD, .SHRD:
		return step_shift_double(p, s, ins)
	case .BT:
		return step_bit_test(p, s, ins)
	}
	return false
}
step_arithmetic :: proc(t: ^Table, s: ^State, kind: zydis.ZydisMnemonic, a, b: NodeIdx) -> (result: NodeIdx, ok: bool) {
	width := t.nodes[a].width
	#partial switch kind {
	case .ADD:
		result = table_add_add(t, a, b)
		flags_add(t, s, a, b, result, table_add_carry(t, a, b))
	case .ADC:
		if s.flags[.Carry] == UNDEFINED do return 0, false
		sum := table_add_add(t, a, b)
		carryIn := table_add_zext(t, s.flags[.Carry], width)
		result = table_add_add(t, sum, carryIn)
		carry := table_add_or(t, table_add_carry(t, a, b), table_add_carry(t, sum, carryIn))
		flags_add(t, s, a, b, result, carry)
	case .SUB, .CMP:
		result = table_add_sub(t, a, b)
		flags_sub(t, s, a, b, result, table_add_ult(t, a, b))
		s.flags[.Zero] = table_add_eq(t, a, b)
	case .SBB:
		if s.flags[.Carry] == UNDEFINED do return 0, false
		difference := table_add_sub(t, a, b)
		borrowIn := table_add_zext(t, s.flags[.Carry], width)
		result = table_add_sub(t, difference, borrowIn)
		borrow := table_add_or(t, table_add_ult(t, a, b), table_add_ult(t, difference, borrowIn))
		flags_sub(t, s, a, b, result, borrow)
	case .AND, .TEST:
		result = table_add_and(t, a, b)
		flags_logic(t, s, result)
	case .XOR:
		result = table_add_xor(t, a, b)
		flags_logic(t, s, result)
	case:
		return 0, false
	}
	return result, true
}

shift_constant :: proc(t: ^Table, kind: zydis.ZydisMnemonic, a: NodeIdx, count: u16) -> NodeIdx {
	width := t.nodes[a].width
	if count == 0 do return a
	#partial switch kind {
	case .SHL:
		return table_add_shift_left(t, a, count) if count < width else table_add_const(t, 0, width)
	case .SHR:
		return table_add_zext(t, table_add_extract(t, a, count, width - count), width) if count < width else table_add_const(t, 0, width)
	case .SAR:
		kept := min(count, width - 1)
		return table_add_sext(t, table_add_extract(t, a, kept, width - kept), width)
	}
	unreachable()
}
step_shift :: proc(p: ^Prover, s: ^State, ins: Instruction) -> (ok: bool) {
	t := &p.table
	width := ins.ops[0].size
	countBits := u16(6 if width == 64 else 5)
	a := operand_read(p, s^, ins.ops[0], width) or_return
	counts := operand_read(p, s^, ins.ops[1], 8) or_return
	countNode := table_add_extract(t, counts, 0, countBits)

	if known, isKnown := node_const(t, countNode); isKnown {
		count := u16(known)
		result := shift_constant(t, ins.mnemonic, a, count)
		if count >= width {
			s.flags = {}
		} else if count > 0 {
			flags_result(t, s, result)
			s.flags[.Carry] = table_add_extract(t, a, width - count if ins.mnemonic == .SHL else count - 1, 1)
			s.flags[.Overflow] = UNDEFINED
		}
		return operand_write(p, s, ins.ops[0], result)
	}
	result := a
	for i in 0 ..< countBits {
		isSet := table_add_extract(t, countNode, i, 1)
		result = table_add_choose(t, isSet, shift_constant(t, ins.mnemonic, result, 1 << i), result)
	}
	s.flags = {}
	return operand_write(p, s, ins.ops[0], result)
}
step_shift_double :: proc(p: ^Prover, s: ^State, ins: Instruction) -> (ok: bool) {
	t := &p.table
	width := ins.ops[0].size
	if ins.ops[2].type != .IMMEDIATE do return false
	count := u16(ins.ops[2].imm.value.u) & (63 if width == 64 else 31)
	if count == 0 || count >= width do return false
	high := operand_read(p, s^, ins.ops[0], width) or_return
	low := operand_read(p, s^, ins.ops[1], width) or_return
	if ins.mnemonic == .SHRD {
		high, low = low, high
		count = width - count
	}
	s.flags = {}
	result := table_add_concat(t, table_add_extract(t, high, 0, width - count), table_add_extract(t, low, width - count, count))
	return operand_write(p, s, ins.ops[0], result)
}
step_bit_test :: proc(p: ^Prover, s: ^State, ins: Instruction) -> (ok: bool) {
	t := &p.table
	width := ins.ops[0].size
	if ins.ops[0].type != .REGISTER && ins.ops[1].type != .IMMEDIATE do return false
	a := operand_read(p, s^, ins.ops[0], width) or_return
	wanted := operand_read(p, s^, ins.ops[1], ins.ops[1].size) or_return
	indexBits := u16(bits.count_trailing_zeros(width))
	index := table_add_extract(t, wanted, 0, indexBits)
	for i in 0 ..< indexBits {
		a = table_add_choose(t, table_add_extract(t, index, i, 1), shift_constant(t, .SHR, a, 1 << i), a)
	}
	s.flags[.Carry] = table_add_extract(t, a, 0, 1)
	s.flags[.Sign] = UNDEFINED
	s.flags[.Overflow] = UNDEFINED
	return true
}
