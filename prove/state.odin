package prove
import zydis "zydis-odin"

Reg :: enum {
	Rax,
	Rcx,
	Rdx,
	Rbx,
	Rsp,
	Rbp,
	Rsi,
	Rdi,
	R8,
	R9,
	R10,
	R11,
	R12,
	R13,
	R14,
	R15,
}

State :: struct {
	rip:  u64,
	regs: [Reg]NodeIdx,
	cf:   NodeIdx,
}

state_make :: proc(t: ^Table, entry: u64) -> (s: State) {
	s.rip = entry
	for &register, i in s.regs {
		register = table_add_var(t, u64(i), 64)
	}
	s.cf = table_add_var(t, len(Reg), 1)
	return s
}
reg_merge :: proc(t: ^Table, old, value: NodeIdx, low: u32) -> NodeIdx {
	assert(old != 0 && value != 0)
	nOld := t.nodes[old]
	assert(nOld.width == 64)
	nValue := t.nodes[value]

	assert(nValue.width == 8 || nValue.width == 16 || nValue.width == 32 || nValue.width == 64)
	assert(low == 0 || (low == 8 && nValue.width == 8))

	if nValue.width >= 32 do return table_add_zext(t, value, 64)
	merged := value
	if low > 0 {
		merged = table_add_concat(t, merged, table_add_extract(t, old, 0, low))

	}
	end := low + nValue.width
	return table_add_concat(t, table_add_extract(t, old, end, nOld.width - end), merged)
}
reg_locate :: proc(r: zydis.ZydisRegister) -> (reg: Reg, low, width: u32) {
	full := zydis.ZydisRegisterGetLargestEnclosing(.LONG_64, r)
	assert(zydis.ZydisRegisterGetClass(full) == zydis.ZydisRegisterClass.GPR64)
	reg = Reg(zydis.ZydisRegisterGetId(full))
	#partial switch r {
	case .AH, .CH, .DH, .BH:
		low = 8
	case:
		low = 0

	}
	width = u32(zydis.ZydisRegisterGetWidth(.LONG_64, r))
	return reg, low, width

}
