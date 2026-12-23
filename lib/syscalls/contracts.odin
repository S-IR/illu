package syscalls
import "../shared"

CONTRACT_ACCESS_MAX :: 64
ContractOp :: enum u8 {
	Load8,
	Load16,
	Load32,
	Load64,
	Store64,
	Imm,
	Add,
	Sub,
	Shl,
	Shr,
	And,
	Jeq,
	Jne,
	Jlt,
	Jge,
	Accept,
	HasPermR,
	HasPermW,
	Pin,
}

ContractRule :: struct {
	imm:  u64,
	op:   ContractOp,
	a, b: u8,
}
#assert(size_of(ContractRule) == 16)

ContractAccessDir :: enum u64 {
	Read,
	Write,
}

when !KERNEL_BUILD {
	syscall_contract_memory_access_userspace :: proc "contextless" (
		dst: u64,
		buf: []byte,
		dir: ContractAccessDir,
	) -> (
		err: shared.Error,
	) {
		return shared.Error(
			syscall_contract_memory_access(
				dst,
				u64(uintptr(raw_data(buf))),
				u64(len(buf)),
				u64(dir),
			),
		)
	}
}
