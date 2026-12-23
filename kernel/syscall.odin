package kernel
import ah "../asm_helpers"
import "../lib/lmem"
import "../lib/shared"
import "../lib/spinlock"
import "../lib/syscalls"
import "base:intrinsics"
import "core:mem"
import "pmm"

import "print"


@(export)
syscall_return_noncanonical :: proc "c" () -> ! {
	context = gKernelCtx
	assert(gs_read_cpustate().currentGrant.domain != nil)
	print.serial_writeln("syscall: non-canonical return rip, grant dropped")
	grant_exit()
}

syscall_mmap :: proc(regionsPtr: u64, regionsCount: u64) -> (phys: u64, err: shared.Error) {
	domain := gs_read_cpustate().currentGrant.domain
	assert(domain != nil)
	if regionsCount == 0 || regionsCount > syscalls.MAX_REGIONS_PER_CALL do return 0, .InvalidSize
	regionsBuf: [syscalls.MAX_REGIONS_PER_CALL]syscalls.MMapRegion
	regions := regionsBuf[:regionsCount]
	{
		domainGuards := [][]byte{mem.ptr_to_bytes(domain)}
		spinlock.rw_read_lock(&domain.lock, domainGuards)
		defer spinlock.rw_read_unlock(&domain.lock, domainGuards)
		if !user_copy_in_NO_LOCK(domain, regions, regionsPtr) do return 0, .InvalidSize
	}

	offsetsBuf: [syscalls.MAX_REGIONS_PER_CALL]u64
	totalBytes: u64
	for r, i in regions {
		if r.count == 0 do return 0, .InvalidSize
		if !page_size_usable(r.pageSize) do return 0, .InvalidPageSize
		pageBytes := lmem.page_bytes(r.pageSize)
		rBytes, mulOverflow := intrinsics.overflow_mul(r.count, pageBytes)
		start := (totalBytes + pageBytes - 1) & ~(pageBytes - 1)
		end, addOverflow := intrinsics.overflow_add(start, rBytes)
		if mulOverflow || addOverflow || end > USER_ADDR_END do return 0, .InvalidSize
		offsetsBuf[i] = start
		totalBytes = end
	}

	allocatedPhys := mmap_memory_from_caller(domain, totalBytes) or_return

	domainGuards := [][]byte{mem.ptr_to_bytes(domain)}
	spinlock.rw_write_lock(&domain.lock, domainGuards)
	defer spinlock.rw_write_unlock(&domain.lock, domainGuards)

	for r, i in regions {
		regionPhys := allocatedPhys + offsetsBuf[i]
		assert(regionPhys % lmem.page_bytes(r.pageSize) == 0)
		region := syscalls.MemRegion {
			phys     = regionPhys,
			logical  = regionPhys,
			size     = r.count * lmem.page_bytes(r.pageSize),
			pageSize = r.pageSize,
		}
		if .Present not_in r.flags do continue
		if !region_mappable(domain.pml4, region) do return 0, .AddressInUse
		if region_tables_needed(domain.pml4, region) > 0 do return 0, .NoTablePage
	}

	tables: []u64
	for r, i in regions {
		regionPhys := allocatedPhys + offsetsBuf[i]
		flags := r.flags & {.Present, .Write, .NX, .PWT, .PCD}
		if .Present in flags do flags += {.User}
		region := syscalls.MemRegion {
			phys     = regionPhys,
			logical  = regionPhys,
			size     = r.count * lmem.page_bytes(r.pageSize),
			pageSize = r.pageSize,
			flags    = flags,
		}
		if .Present not_in flags do continue
		mapErr := region_map(domain.pml4, region, &tables)
		assert(mapErr == .None)
	}
	return allocatedPhys, .None
}

syscall_touches_foreign_memory :: proc "contextless" (nr: syscalls.Syscall) -> bool {
	#partial switch nr {
	case .RingSubmit, .RingReap, .RingWait, .RingDestroy, .ContractMemoryAccess:
		return true
	case .ProtDomainCreate, .ProtDomainEdit, .ProtDomainDestroy, .GrantSpawn:
		return true
	}
	return false
}

@(export)
syscall_dispatch :: proc "sysv" (nr, a1, a2, a3, a4, a5, a6: u64) -> (err: u64, r1: u64) {
	context = gKernelCtx
	cpu := gs_read_cpustate()
	assert(cpu.currentGrant.domain != nil)
	switchCr3 := !kernelState.cpuMeltdownVulnerable && syscall_touches_foreign_memory(syscalls.Syscall(nr))
	if switchCr3 do kernel_switch_cr3()
	defer if switchCr3 do ah.write_cr3(domain_cr3(cpu, cpu.currentGrant.domain))
	defer if kernelState.cpuMeltdownVulnerable do cpu_entry(cpu).userCr3 = domain_cr3(cpu, cpu.currentGrant.domain)
	defer if intrinsics.atomic_load(&cpu.currentGrant.weight) == 0 do grant_exit()

	switch syscalls.Syscall(nr) {
	case .MMap:
		addr, mmapErr := syscall_mmap(a1, a2)
		return u64(mmapErr), addr
	case .ProtDomainCreate:
		handle, err := syscall_prot_domain_create((^byte)(uintptr(a1)), a2, a3)
		return u64(err), transmute(u64)handle
	case .ProtDomainEdit:
		return u64(syscall_prot_domain_edit(transmute(int)a1, a2, a3, a4)), 0
	case .ProtDomainDestroy:
		return u64(syscall_prot_domain_destroy(transmute(int)a1)), 0

	case .GrantSpawn:
		return u64(syscall_grant_spawn(transmute(int)a1, a2, a3, a4, a5)), 0
	case .GrantEdit:
		return u64(syscall_grant_edit(transmute(int)a1, a2, a3)), 0

	case .WaitOn:
		return u64(syscall_wait_on(a1, a2, a3)), 0

	case .ContractCreate:
		return u64(syscall_contract_create(transmute(int)a1, a2, a3, a4)), 0
	case .ContractMemoryAccess:
		return u64(syscall_contract_memory_access(a1, a2, a3, a4)), 0

	case .RingCreate:
		handle, err := syscall_ring_create(a1)
		return u64(err), transmute(u64)handle
	case .RingSubmit:
		accepted, err := syscall_ring_submit(transmute(int)a1, a2, a3, a4)
		return u64(err), accepted
	case .RingReap:
		finished, err := syscall_ring_reap(transmute(int)a1, a2, a3, a4)
		return u64(err), finished
	case .RingDestroy:
		return u64(syscall_ring_destroy(transmute(int)a1)), 0
	case .RingWait:
		return u64(syscall_ring_wait(transmute(int)a1, a2)), 0

	case .DebugPrint:
		domain := cpu.currentGrant.domain
		domainGuards := [][]byte{mem.ptr_to_bytes(domain)}
		spinlock.rw_read_lock(&domain.lock, domainGuards)
		defer spinlock.rw_read_unlock(&domain.lock, domainGuards)
		labelLen := min(a2, syscalls.DEBUG_PRINT_MAX)
		if !user_range_accessible_NO_LOCK(domain, a1, labelLen, false) do return max(u64), max(u64)

		label := string(([^]byte)(uintptr(a1))[:labelLen])
		spinlock.lock(&kernelState.serialPrintLock, nil)
		defer spinlock.unlock(&kernelState.serialPrintLock, nil)
		print.serial_write("dbg: ")
		print.serial_write(label)
		print.serial_write(" ")
		print.serial_write_hex(a3)
		print.serial_writeln("")
	}
	return max(u64), max(u64)
}
