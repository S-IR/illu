package syscalls
import "../lmem"
import "../shared"
import "../userschedule"
import "base:intrinsics"
import "core:mem"
MemRegion :: struct #packed {
	phys, logical, size: u64,
	pageSize:            lmem.PageSize,
	flags:               lmem.PageFlags,
}
ILLU_SYSCALL_BIT :: u64(1) << 63
MAX_REGIONS_PER_CALL :: 64
MAX_TABLES_PER_CALL :: 256
CLAIM_FLAGS :: lmem.PageFlags{.Present, .User, .Write, .NX}
DEBUG_PRINT_MAX :: 256
SchedulerEnterReason :: enum u64 {
	Start,
	Fault,
	Resume,
}


Syscall :: enum u64 {
	ProtDomainCreate = ILLU_SYSCALL_BIT,
	ProtDomainEdit,
	ProtDomainDestroy,
	GrantSpawn,
	GrantEdit,
	WaitOn,
	ContractMemoryAccess,
	RingCreate,
	RingSubmit,
	RingReap,
	RingDestroy,
	RingWait,
	DebugPrint = ILLU_SYSCALL_BIT + 1000,
}

MemRegionOp :: enum u8 {
	Add,
	Delete,
	Claim,
}
KERNEL_BUILD :: #config(KERNEL_BUILD, false)

when !KERNEL_BUILD {
	@(default_calling_convention = "sysv")
	foreign _ {
		syscall_prot_domain_create :: proc(regionsPtr, count, pagesPtr, pagesCount: u64) -> (err: u64, handle: int) ---
		syscall_prot_domain_edit :: proc(handle: int, regionsPtr, count, op, tablesPtr, tablesCount: u64) -> (err: u64) ---
		syscall_prot_domain_destroy :: proc(handle: int) -> (err: u64) ---
		syscall_grant_spawn :: proc(handle: int, cpu: u64, saveArea: u64, weight: u64, entry: u64) -> (err: u64) ---
		syscall_grant_edit :: proc(handle: int, cpu: u64, weight: u64) -> (err: u64) ---
		syscall_wait_on :: proc(addr, oldValue, deadline: u64) -> (err: u64) ---
		cpu_current_index :: proc() -> u32 ---
		user_resume :: proc() ---
		syscall_contract_memory_access :: proc(dst, buf, len, dir: u64) -> (err: u64) ---
		syscall_ring_create :: proc(descPtr, tablesPtr, tablesCount: u64) -> (err: u64, handle: int) ---
		syscall_ring_submit :: proc(handle: int, entriesPtr, n, tokensOutPtr: u64) -> (err: u64, accepted: u64) ---
		syscall_ring_reap :: proc(handle: int, tokensPtr, n, outPtr: u64) -> (err: u64, finished: u64) ---
		syscall_ring_destroy :: proc(handle: int) -> (err: u64) ---
		syscall_ring_wait :: proc(handle: int, deadline: u64) -> (err: u64) ---
	}

	syscall_grant_spawn_userspace :: proc "contextless" (
		handle: int,
		cpu: u32,
		saveArea: ^userschedule.UserSaveArea,
		weight: u64,
		entry: u64,
	) -> shared.Error {
		return shared.Error(
			syscall_grant_spawn(handle, u64(cpu), u64(uintptr(saveArea)), weight, entry),
		)
	}

	syscall_grant_edit_userspace :: proc "contextless" (
		handle: int,
		cpu: u32,
		weight: u64,
	) -> shared.Error {
		return shared.Error(syscall_grant_edit(handle, u64(cpu), weight))
	}

	syscall_wait_on_userspace :: proc "contextless" (
		addr: ^u64,
		oldValue, deadline: u64,
	) -> shared.Error {
		assert_contextless(uintptr(addr) % 8 == 0)
		return shared.Error(syscall_wait_on(u64(uintptr(addr)), oldValue, deadline))
	}

	grant_exit :: proc "contextless" () -> ! {
		syscall_grant_edit(max(int), u64(cpu_current_index()), 0)
		intrinsics.trap()
	}

	@(default_calling_convention = "sysv")
	foreign _ {
		syscall_debug_print :: proc(labelPtr: rawptr, labelLen: u64, value: u64) ---
	}

	syscall_debug_print_userspace :: proc "contextless" (label: string, value: u64 = 0) {
		syscall_debug_print(raw_data(label), u64(len(label)), value)
	}

	syscall_prot_domain_create_userspace :: proc "contextless" (
		regions: []MemRegion,
		pages: []u64,
	) -> (
		handle: int,
		err: shared.Error,
	) {
		rawErr, rawHandle := syscall_prot_domain_create(
			u64(uintptr(raw_data(regions))),
			u64(len(regions)),
			u64(uintptr(raw_data(pages))),
			u64(len(pages)),
		)
		return rawHandle, shared.Error(rawErr)
	}

	syscall_prot_domain_edit_userspace :: proc "contextless" (
		handle: int,
		regions: []MemRegion,
		op: MemRegionOp,
		tables: []u64 = nil,
	) -> (
		err: shared.Error,
	) {
		return shared.Error(
			syscall_prot_domain_edit(
				handle,
				u64(uintptr(raw_data(regions))),
				u64(len(regions)),
				u64(op),
				u64(uintptr(raw_data(tables))),
				u64(len(tables)),
			),
		)
	}

	syscall_prot_domain_destroy_userspace :: proc "contextless" (
		handle: int,
	) -> (
		err: shared.Error,
	) {
		return shared.Error(syscall_prot_domain_destroy(handle))
	}

}
