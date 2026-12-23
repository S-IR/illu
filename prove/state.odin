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
@(rodata)
PARAM_REGS := [?]Reg{.Rsp, .Rdi, .Rsi, .Rdx, .Rcx, .R8, .R9}

Flag :: enum {
	Carry,
	Zero,
	Sign,
	Overflow,
}
UNDEFINED :: NodeIdx(0)

Loop :: struct {
	head:  u64,
	depth: int,
}
MAX_LOOPS :: 16

FactIdx :: distinct u32
Fact :: struct {
	previous: FactIdx,
	cond:     NodeIdx,
	all:      NodeIdx,
}

State :: struct {
	rip:         u64,
	regs:        [Reg]NodeIdx,
	flags:       [Flag]NodeIdx,
	memory:      StoreIdx,
	lostBelowRsp: StoreIdx,
	facts:       FactIdx,
	depth:       int,
	loops:       [dynamic; MAX_LOOPS]Loop,
	trips:       int,
	loopsRun:    u64,
	call:        int,
	isInShipped: bool,
}

EXIT_ADDR :: max(u64)

state_make :: proc(t: ^Table, m: ^Memory, entry: u64, regs: [Reg]NodeIdx) -> (s: State) {
	s.rip = entry
	s.regs = regs
	s.memory = memory_store(t, m, 0, regs[.Rsp], table_add_const(t, EXIT_ADDR, 64))
	return s
}

reg_var :: proc(t: ^Table, loop: u64, reg: Reg) -> NodeIdx {
	return table_add_var(t, loop * len(Reg) + u64(reg), 64)
}
reg_var_loop :: proc(id: u64) -> (loop: u64) {
	return id / len(Reg)
}
reg_merge :: proc(t: ^Table, old, value: NodeIdx, low: u16) -> NodeIdx {
	assert(old != 0 && value != 0)
	assert(t.nodes[old].width == 64)
	width := t.nodes[value].width
	assert(width == 8 || width == 16 || width == 32 || width == 64)
	assert(low == 0 || (low == 8 && width == 8))

	if width >= 32 do return table_add_zext(t, value, 64)
	merged := value
	if low > 0 do merged = table_add_concat(t, merged, table_add_extract(t, old, 0, low))
	end := low + width
	return table_add_concat(t, table_add_extract(t, old, end, 64 - end), merged)
}
reg_locate :: proc(r: zydis.ZydisRegister) -> (reg: Reg, low, width: u16, ok: bool) {
	full := zydis.ZydisRegisterGetLargestEnclosing(.LONG_64, r)
	if zydis.ZydisRegisterGetClass(full) != .GPR64 do return
	reg = Reg(zydis.ZydisRegisterGetId(full))
	#partial switch r {
	case .AH, .CH, .DH, .BH:
		low = 8
	}
	width = u16(zydis.ZydisRegisterGetWidth(.LONG_64, r))
	return reg, low, width, true
}
