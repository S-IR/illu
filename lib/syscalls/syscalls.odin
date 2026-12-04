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
MMapRegion :: struct #packed {
	pageSize: lmem.PageSize,
	count:    u64,
	flags:    lmem.PageFlags,
}
ILLU_SYSCALL_BIT :: u64(1) << 63
MAX_REGIONS_PER_CALL :: 64
SchedulerEnterReason :: enum u64 {
	Start,
	Fault,
	Resume,
}


Syscall :: enum u64 {
	ProtDomainCreate = ILLU_SYSCALL_BIT + 1,
	ProtDomainEdit,
	ProtDomainDestroy,
	GrantSpawn,
	GrantEdit,
	WaitOn,
	ContractCreate,
	ContractMemoryAccess,
	RingCreate,
	RingSubmit,
	RingReap,
	RingDestroy,
	RingWait,
	GrantQueueGrow,
	DebugPrint = ILLU_SYSCALL_BIT + 1000,
}

MemRegionOp :: enum u8 {
	Share,
	Delete,
	Claim,
	LinkTable,
}

TABLE_LEVEL_MAX :: 2

table_covers :: proc "contextless" (level: int) -> u64 {
	assert_contextless(level >= 0 && level <= TABLE_LEVEL_MAX)
	return u64(1) << (21 + 9 * u64(level))
}

missing_table_encode :: proc "contextless" (addr: u64, level: int) -> u64 {
	assert_contextless(addr % table_covers(level) == 0)
	return addr | u64(level)
}

missing_table_decode :: proc "contextless" (info: u64) -> (addr: u64, level: int) {
	level = int(info & 3)
	assert_contextless(level <= TABLE_LEVEL_MAX)
	return info &~ 3, level
}
KERNEL_BUILD :: #config(KERNEL_BUILD, false)

when !ODIN_TEST {
	when !KERNEL_BUILD {
		@(default_calling_convention = "sysv")
		foreign _ {
			syscall_prot_domain_create :: proc(authority, memPtr, memSize: u64) -> (err: u64, handle: int) ---
			syscall_prot_domain_edit :: proc(handle: int, regionsPtr, count, op: u64) -> (err: u64, info: u64) ---
			syscall_prot_domain_destroy :: proc(handle: int) -> (err: u64) ---
			syscall_grant_spawn :: proc(handle: int, cpu: u64, saveArea: u64, weight: u64, entry: u64) -> (err: u64, growBytes: u64) ---
			syscall_grant_queue_grow :: proc(cpu: u64, memPtr: u64, memSize: u64) -> (err: u64) ---
			syscall_grant_edit :: proc(handle: int, cpu: u64, weight: u64) -> (err: u64) ---
			syscall_wait_on :: proc(addr, oldValue, deadline: u64) -> (err: u64) ---
			cpu_current_index :: proc() -> u32 ---
			user_resume :: proc() ---
			syscall_contract_create :: proc(handle, phys, size, descPtr: u64) -> (err: u64, info: u64) ---
			syscall_contract_memory_access :: proc(dst, buf, len, dir: u64) -> (err: u64) ---
			syscall_ring_create :: proc(descPtr: u64) -> (err: u64, handle: int) ---
			syscall_ring_submit :: proc(handle: int, entriesPtr, n, tokensOutPtr: u64) -> (err: u64, accepted: u64) ---
			syscall_ring_reap :: proc(handle: int, tokensPtr, n, outPtr: u64) -> (err: u64, finished: u64) ---
			syscall_ring_destroy :: proc(handle: int) -> (err: u64, memBytes: u64) ---
			syscall_ring_wait :: proc(handle: int, deadline: u64) -> (err: u64) ---
		}

		syscall_grant_spawn_userspace :: proc "contextless" (
			handle: int,
			cpu: u32,
			saveArea: ^userschedule.UserSaveArea,
			weight: u64,
			entry: u64,
		) -> shared.Error {
			for {
				rawErr, growBytes := syscall_grant_spawn(handle, u64(cpu), u64(uintptr(saveArea)), weight, entry)
				if shared.Error(rawErr) != .GrantQueueFull do return shared.Error(rawErr)
				grant_queue_grow_userspace(cpu, growBytes) or_return
			}
		}

		grant_queue_grow_userspace :: proc "contextless" (cpu: u32, bytes: u64) -> shared.Error {
			assert_contextless(bytes > 0 && bytes % shared.PAGE_SIZE == 0)
			mem := kernel_pages_alloc_userspace(bytes / shared.PAGE_SIZE) or_return
			err := shared.Error(syscall_grant_queue_grow(u64(cpu), mem, bytes))
			if err == .None do return .None
			freeErr := mem_free_userspace(mem, bytes)
			assert_contextless(freeErr == .None)
			if err == .InvalidSize do return .None
			return err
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
			authority: u64,
		) -> (
			handle: int,
			err: shared.Error,
		) {
			info := (^userschedule.CpuInfoPage)(uintptr(userschedule.CPU_INFO_ADDR))
			bytes := info.domainPages * shared.PAGE_SIZE
			mem := kernel_pages_alloc_userspace(info.domainPages) or_return
			rawErr, rawHandle := syscall_prot_domain_create(authority, mem, bytes)
			if shared.Error(rawErr) != .None {
				freeErr := mem_free_userspace(mem, bytes)
				assert_contextless(freeErr == .None)
			}
			return rawHandle, shared.Error(rawErr)
		}

		prot_domain_edit_once_userspace :: proc "contextless" (
			handle: int,
			regions: []MemRegion,
			op: MemRegionOp,
		) -> (
			info: u64,
			err: shared.Error,
		) {
			rawErr, rawInfo := syscall_prot_domain_edit(
				handle,
				u64(uintptr(raw_data(regions))),
				u64(len(regions)),
				u64(op),
			)
			return rawInfo, shared.Error(rawErr)
		}

		syscall_prot_domain_edit_userspace :: proc "contextless" (
			handle: int,
			regions: []MemRegion,
			op: MemRegionOp,
		) -> shared.Error {
			for {
				info, err := prot_domain_edit_once_userspace(handle, regions, op)
				if err != .NoTable do return err
				addr, level := missing_table_decode(info)
				table_link_userspace(handle, addr, level) or_return
			}
		}

		syscall_prot_domain_destroy_userspace :: proc "contextless" (
			handle: int,
		) -> (
			err: shared.Error,
		) {
			destroyErr := shared.Error(syscall_prot_domain_destroy(handle))
			if destroyErr != .None do return destroyErr
			info := (^userschedule.CpuInfoPage)(uintptr(userschedule.CPU_INFO_ADDR))
			viewErr := mem_free_userspace(u64(handle), info.domainPages * shared.PAGE_SIZE)
			assert_contextless(viewErr == .None)
			return .None
		}

	}
} else {
	syscall_wait_on_userspace :: proc "contextless" (
		addr: ^u64,
		oldValue, deadline: u64,
	) -> shared.Error {
		return .None
	}
}

descriptor_offset :: proc "contextless" (regions: []MMapRegion, index: int) -> u64 {
	offset: u64 = 0
	for r, i in regions[:index + 1] {
		pageBytes := lmem.page_bytes(r.pageSize)
		offset = (offset + pageBytes - 1) & ~(pageBytes - 1)
		if i < index do offset += r.count * pageBytes
	}
	return offset
}
