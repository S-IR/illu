package syscalls
import "../shared"

CONTRACT_ACCESS_MAX :: 64
CONTRACT_HEADER_BYTES :: 128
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
	ListR,
	ListW,
	Pin,
	Ld64,
	StList,
	ListBase,
}

ContractRule :: struct {
	imm:  u64,
	op:   ContractOp,
	a, b: u8,
}
#assert(size_of(ContractRule) == 16)

ContractDesc :: struct {
	rPtr, rCount, wPtr, wCount: u64,
	steps:                      u64,
	memPtr, memSize:            u64,
}
ContractAccessDir :: enum u64 {
	Read,
	Write,
}

contract_mem_bytes :: proc "contextless" (rCount, wCount: u64) -> (bytes: u64, ok: bool) {
	if rCount > max(u64) - wCount do return 0, false
	rules := rCount + wCount
	if rules > (max(u64) - CONTRACT_HEADER_BYTES - shared.PAGE_SIZE) / size_of(ContractRule) do return 0, false
	end := CONTRACT_HEADER_BYTES + rules * size_of(ContractRule)
	return (end + shared.PAGE_SIZE - 1) / shared.PAGE_SIZE * shared.PAGE_SIZE, true
}

when !ODIN_TEST {
	when !KERNEL_BUILD {
		syscall_contract_create_userspace :: proc "contextless" (
			handle: int,
			phys, size: u64,
			rRules, wRules: []ContractRule,
			steps: u64,
		) -> (
			err: shared.Error,
		) {
			memSize, sizeOk := contract_mem_bytes(u64(len(rRules)), u64(len(wRules)))
			if !sizeOk do return .InvalidRules
			mem := kernel_pages_alloc_userspace(memSize / shared.PAGE_SIZE) or_return
			defer if err != .None {
				freeErr := mem_free_userspace(mem, memSize)
				assert_contextless(freeErr == .None)
			}
			desc := ContractDesc {
				rPtr    = u64(uintptr(raw_data(rRules))),
				rCount  = u64(len(rRules)),
				wPtr    = u64(uintptr(raw_data(wRules))),
				wCount  = u64(len(wRules)),
				steps   = steps,
				memPtr  = mem,
				memSize = memSize,
			}
			for {
				rawErr, info := syscall_contract_create(transmute(u64)handle, phys, size, u64(uintptr(&desc)))
				err = shared.Error(rawErr)
				if err != .NoTable do return err
				addr, level := missing_table_decode(info)
				err = table_link_userspace(handle, addr, level)
				if err != .None do return err
			}
		}

		syscall_contract_memory_access_userspace :: proc "contextless" (
			dst: u64,
			buf: []u8,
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
}
