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
	switchCr3 :=
		!kernelState.cpuMeltdownVulnerable && syscall_touches_foreign_memory(syscalls.Syscall(nr))
	if switchCr3 do kernel_switch_cr3()
	defer if switchCr3 do ah.write_cr3(domain_cr3(cpu, cpu.currentGrant.domain))
	defer if kernelState.cpuMeltdownVulnerable do cpu_entry(cpu).userCr3 = domain_cr3(cpu, cpu.currentGrant.domain)
	defer if intrinsics.atomic_load(&cpu.currentGrant.weight) == 0 do grant_exit()

	switch syscalls.Syscall(nr) {
	case .ProtDomainCreate:
		handle, err := syscall_prot_domain_create(a1, a2)
		return u64(err), transmute(u64)handle
	case .ProtDomainEdit:
		return u64(syscall_prot_domain_edit(transmute(int)a1, a2, a3, a4, a5, a6)), 0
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
