package kernel

import ah "../asm_helpers"
import "../lib/shared"
import "../lib/spinlock"
import "../lib/syscalls"
import "../lib/userschedule"
import "base:intrinsics"
import "core:mem"
import "pmm"
import "print"

GRANT_SLICE_MS :: 5
GRANT_VIRTUAL_TIME_SPAN :: u64(1) << 62
SLEEPER_POLLS_PER_MS :: 10

#assert(userschedule.SCHED_WEIGHT_TOTAL <= u64(1) << 20)
#assert(size_of(userschedule.UserSaveArea) <= shared.PAGE_SIZE)
#assert(u64(syscalls.SchedulerEnterReason.Fault) == 1)
#assert(u64(syscalls.SchedulerEnterReason.Resume) == 2)

IdleLevel :: distinct u8

CpuGrant :: struct {
	saveArea:    ^userschedule.UserSaveArea,
	entry:       u64,
	weight:      u64,
	domain:      ^ProtectionDomain,
	virtualTime: u64,
	idleLevel:   IdleLevel,
}

WaitTarget :: struct {
	addr, oldValue, deadline: u64,
}

GrantEntry :: struct {
	using grant: CpuGrant,
	using wait:  WaitTarget,
}

GrantPlace :: enum u8 {
	None,
	Current,
	Ready,
	Sleeping,
}

grant_ready :: proc "contextless" (cpu: ^CpuState) -> []GrantEntry {
	return cpu.queue[len(cpu.queue) - cpu.readyCount:]
}

grant_sleepers :: proc "contextless" (cpu: ^CpuState) -> []GrantEntry {
	return cpu.queue[:cpu.sleepCount]
}

grant_queue_has_room :: proc "contextless" (cpu: ^CpuState) -> bool {
	return cpu.readyCount + cpu.sleepCount < len(cpu.queue)
}

grant_ready_remove :: proc "contextless" (cpu: ^CpuState, idx: int) {
	ready := grant_ready(cpu)
	print.kassert(idx >= 0 && idx < len(ready))
	copy(ready[1:idx + 1], ready[:idx])
	cpu.readyCount -= 1
}

grant_sleep_push :: proc "contextless" (cpu: ^CpuState, entry: GrantEntry) {
	print.kassert(grant_queue_has_room(cpu))
	cpu.queue[cpu.sleepCount] = entry
	cpu.sleepCount += 1
}

grant_sleep_remove :: proc "contextless" (cpu: ^CpuState, idx: int) {
	print.kassert(idx >= 0 && idx < cpu.sleepCount)
	cpu.queue[idx] = cpu.queue[cpu.sleepCount - 1]
	cpu.sleepCount -= 1
}

grant_queue_grow_bytes :: proc "contextless" (cpu: ^CpuState) -> u64 {
	return 2 * cpu.queueMem.size
}

grant_queue_view :: proc "contextless" (r: PhysRange) -> []GrantEntry {
	print.kassert(r.phys % shared.PAGE_SIZE == 0 && r.size % shared.PAGE_SIZE == 0 && r.size > 0)
	return ([^]GrantEntry)(pmm.phys_to_ptr(r.phys))[:r.size / size_of(GrantEntry)]
}

syscall_grant_queue_grow :: proc(cpuIdx, memPhys, memSize: u64) -> shared.Error {
	caller := gs_read_cpustate().currentGrant.domain
	assert(caller != nil)
	if cpuIdx >= u64(len(kernelState.cpus)) do return .InvalidCpu
	cpu := &kernelState.cpus[cpuIdx]

	old: PhysRange
	{
		domain_write_lock(caller)
		kernel_take_check_NO_LOCK(caller, memPhys, memSize) or_return

		cpuGuards := [][]byte{mem.ptr_to_bytes(cpu)}
		spinlock.lock(&cpu.lock, cpuGuards)
		defer spinlock.unlock(&cpu.lock, cpuGuards)

		if memSize <= cpu.queueMem.size do return .InvalidSize
		kernel_give_NO_LOCK(caller, memPhys, memSize)
		next := grant_queue_view({memPhys, memSize})
		assert(len(next) > len(cpu.queue))
		copy(next[:cpu.sleepCount], grant_sleepers(cpu))
		copy(next[len(next) - cpu.readyCount:], grant_ready(cpu))
		old = cpu.queueMem
		cpu.queueMem = {memPhys, memSize}
		cpu.queue = next
	}
	kernel_release(old)
	return .None
}

SyscallFrame :: struct {
	r15, r14, r13, r12, rbp, rbx, rflags, rip: u64,
}
#assert(size_of(SyscallFrame) == 64)

when !ODIN_TEST {
	@(default_calling_convention = "c")
	foreign _ {
		gs_read_cpustate :: proc() -> ^CpuState ---
		run_resume :: proc(targetCr3: u64, entry: u64, area: ^userschedule.UserSaveArea, reason: syscalls.SchedulerEnterReason) -> ! ---
		run_abort :: proc() -> ! ---
		user_save_area_store :: proc(area: ^userschedule.UserSaveArea, frame: ^InterruptFrame) ---
		save_area_xsave :: proc(area: ^userschedule.UserSaveArea) ---
		cpu_cli :: proc() ---
		cpu_monitor :: proc(address: rawptr) ---
		cpu_mwait :: proc(hint: u32) ---
		cpu_halt :: proc() ---
	}
} else {
	@(thread_local)
	testCpu: ^CpuState

	gs_read_cpustate :: proc "contextless" () -> ^CpuState {return testCpu}
	run_resume :: proc "contextless" (
		targetCr3: u64,
		entry: u64,
		area: ^userschedule.UserSaveArea,
		reason: syscalls.SchedulerEnterReason,
	) -> ! {for {}}
	run_abort :: proc "contextless" () -> ! {for {}}
	user_save_area_store :: proc "contextless" (
		area: ^userschedule.UserSaveArea,
		frame: ^InterruptFrame,
	) {}
	save_area_xsave :: proc "contextless" (area: ^userschedule.UserSaveArea) {}
	cpu_cli :: proc "contextless" () {}
	cpu_monitor :: proc "contextless" (address: rawptr) {}
	cpu_mwait :: proc "contextless" (hint: u32) {}
	cpu_halt :: proc "contextless" () {}
}

grant_charge :: proc "contextless" (weight: u64) -> u64 {
	return tscTicksPerMs * GRANT_SLICE_MS * userschedule.SCHED_WEIGHT_TOTAL / weight
}

cpu_kick :: proc "contextless" (cpu: ^CpuState) {
	if cpu != gs_read_cpustate() {
		send_ipi(cpu_info(cpu).apicId, VECTOR_APIC_IPI)
		return
	}
	if cpu.currentGrant.domain != nil && !cpu.sliceArmed do grant_arm_slice(cpu)
}

grant_arm_slice :: proc "contextless" (cpu: ^CpuState) {
	lapic_set_deadline(tscTicksPerMs * GRANT_SLICE_MS)
	cpu.sliceArmed = true
}

grant_arm_slice_if_contended :: proc "contextless" (cpu: ^CpuState) {
	if cpu.sliceArmed || cpu.currentGrant.domain == nil do return
	cpuGuards := [][]byte{mem.ptr_to_bytes(cpu)}
	spinlock.lock(&cpu.lock, cpuGuards)
	waiting := cpu.readyCount > 0
	spinlock.unlock(&cpu.lock, cpuGuards)
	if waiting do grant_arm_slice(cpu)
}

grant_enqueue :: proc(cpu: ^CpuState, grant: CpuGrant) {
	assert(grant.domain != nil)
	assert(grant.saveArea != nil)
	assert(grant.entry != 0 && grant.entry < USER_ADDR_END)
	assert(grant.weight > 0 && grant.weight <= userschedule.SCHED_WEIGHT_TOTAL)
	assert(grant.virtualTime - cpu.floorVirtualTime < GRANT_VIRTUAL_TIME_SPAN)
	assert(grant_queue_has_room(cpu))
	old := grant_ready(cpu)
	low, high := 0, len(old)
	for low < high {
		mid := low + (high - low) / 2
		if i64(grant.virtualTime - old[mid].virtualTime) >= 0 {
			low = mid + 1
		} else {
			high = mid
		}
	}
	cpu.readyCount += 1
	ready := grant_ready(cpu)
	copy(ready[:low], ready[1:low + 1])
	ready[low] = {grant = grant}
}

grant_find_locked :: proc(cpu: ^CpuState, domain: ^ProtectionDomain) -> (place: GrantPlace, idx: int) {
	if cpu.currentGrant.domain == domain && cpu.currentGrant.weight > 0 do return .Current, 0
	for e, i in grant_ready(cpu) do if e.domain == domain do return .Ready, i
	for e, i in grant_sleepers(cpu) do if e.domain == domain do return .Sleeping, i
	return .None, 0
}

grant_at :: proc(cpu: ^CpuState, place: GrantPlace, idx: int) -> ^CpuGrant {
	switch place {
	case .Current:
		return &cpu.currentGrant
	case .Ready:
		return &grant_ready(cpu)[idx].grant
	case .Sleeping:
		return &grant_sleepers(cpu)[idx].grant
	case .None:
	}
	unreachable()
}

wait_pin_release :: proc "contextless" (addr: u64) {
	pmm.refs_release(&kernelState.pmm, addr, size_of(u64))
}

grant_save_area_release :: proc "contextless" (saveArea: ^userschedule.UserSaveArea) {
	pmm.refs_release(&kernelState.pmm, u64(uintptr(saveArea)), size_of(userschedule.UserSaveArea))
}

grant_kill_locked :: proc(cpu: ^CpuState, domain: ^ProtectionDomain) {
	place, idx := grant_find_locked(cpu, domain)
	assert(place != .None)
	killed := grant_at(cpu, place, idx)^
	assert(killed.weight > 0)

	switch place {
	case .Current:
		intrinsics.atomic_store(&cpu.currentGrant.weight, 0)
		cpu_kick(cpu)
	case .Sleeping:
		wait_pin_release(grant_sleepers(cpu)[idx].addr)
		grant_sleep_remove(cpu, idx)
		grant_save_area_release(killed.saveArea)
	case .Ready:
		grant_ready_remove(cpu, idx)
		grant_save_area_release(killed.saveArea)
	case .None:
		unreachable()
	}
	assert(cpu.grantTotal > 0)
	cpu.grantTotal -= 1

	domain.weightFree += killed.weight
	assert(domain.weightFree <= userschedule.SCHED_WEIGHT_TOTAL)
	wasSet := cpu_bit_put(domain.grantCpus, cpu_index(cpu), false)
	assert(wasSet)

	info := cpu_info(cpu)
	assert(info.grantedWeight >= killed.weight)
	intrinsics.atomic_store(&info.grantedWeight, info.grantedWeight - killed.weight)
}

grant_spawn :: proc(
	domain: ^ProtectionDomain,
	cpu: ^CpuState,
	saveArea: ^userschedule.UserSaveArea,
	entry: u64,
	weight: u64,
) -> (
	growBytes: u64,
	err: shared.Error,
) {
	assert(domain != nil)
	assert(cpu != nil)

	if saveArea == nil || uintptr(saveArea) % align_of(userschedule.UserSaveArea) != 0 do return 0, .InvalidSaveArea
	if entry == 0 || entry >= USER_ADDR_END do return 0, .InvalidEntry

	domain_write_lock(domain)

	if !domain_live_NO_LOCK(domain) do return 0, .InvalidHandle
	if cpu_bit_get(domain.grantCpus, cpu_index(cpu)) do return 0, .AlreadyOnCpu
	if weight == 0 || weight > domain.weightFree do return 0, .InsufficientWeight
	saveAreaAddr := u64(uintptr(saveArea))
	if !range_held_NO_LOCK(domain, saveAreaAddr, size_of(userschedule.UserSaveArea), {.Write, .Mapped, .Ram}) do return 0, .InvalidSaveArea

	info := cpu_info(cpu)
	if !intrinsics.atomic_load(&info.online) do return 0, .InvalidCpu

	{
		cpuGuards := [][]byte{mem.ptr_to_bytes(cpu)}
		spinlock.lock(&cpu.lock, cpuGuards)
		defer spinlock.unlock(&cpu.lock, cpuGuards)

		if cpu.grantTotal >= len(cpu.queue) do return grant_queue_grow_bytes(cpu), .GrantQueueFull
		cpu.grantTotal += 1
		grant := CpuGrant {
			saveArea    = saveArea,
			entry       = entry,
			weight      = weight,
			domain      = domain,
			virtualTime = cpu.floorVirtualTime + grant_charge(weight),
			idleLevel   = IdleLevel(max(info.idleCount, 1) - 1),
		}
		grant_enqueue(cpu, grant)
		intrinsics.atomic_store(&info.grantedWeight, info.grantedWeight + weight)
	}

	pmm.refs_take(&kernelState.pmm, saveAreaAddr, size_of(userschedule.UserSaveArea))
	domain.weightFree -= weight
	wasSet := cpu_bit_put(domain.grantCpus, cpu_index(cpu), true)
	assert(!wasSet)
	cpu_kick(cpu)
	return 0, .None
}

grant_edit :: proc(domain: ^ProtectionDomain, cpu: ^CpuState, weight: u64) -> shared.Error {
	assert(domain != nil)
	assert(cpu != nil)

	domain_write_lock(domain)

	if !domain_live_NO_LOCK(domain) do return .InvalidHandle
	if !cpu_bit_get(domain.grantCpus, cpu_index(cpu)) do return .NotOnCpu

	cpuGuards := [][]byte{mem.ptr_to_bytes(cpu)}
	spinlock.lock(&cpu.lock, cpuGuards)
	defer spinlock.unlock(&cpu.lock, cpuGuards)

	if weight == 0 {
		grant_kill_locked(cpu, domain)
		return .None
	}

	place, idx := grant_find_locked(cpu, domain)
	assert(place != .None)
	grant := grant_at(cpu, place, idx)
	assert(grant.weight + domain.weightFree <= userschedule.SCHED_WEIGHT_TOTAL)
	if weight > grant.weight + domain.weightFree do return .InsufficientWeight

	domain.weightFree = domain.weightFree + grant.weight - weight
	info := cpu_info(cpu)
	intrinsics.atomic_store(&info.grantedWeight, info.grantedWeight + weight - grant.weight)
	intrinsics.atomic_store(&grant.weight, weight)
	return .None
}

grant_kill_all :: proc(domain: ^ProtectionDomain) {
	assert(domain != nil)
	{
		domain_write_lock(domain)

		for &cpu in kernelState.cpus {
			if !cpu_bit_get(domain.grantCpus, cpu_index(&cpu)) do continue
			cpuGuards := [][]byte{mem.ptr_to_bytes(&cpu)}
			spinlock.lock(&cpu.lock, cpuGuards)
			grant_kill_locked(&cpu, domain)
			spinlock.unlock(&cpu.lock, cpuGuards)
		}
		assert(domain.weightFree == userschedule.SCHED_WEIGHT_TOTAL)
		domain.weightFree = 0
	}

	self := gs_read_cpustate()
	for &cpu in kernelState.cpus {
		for intrinsics.atomic_load(&cpu.currentGrant.domain) == domain {
			grant_leave_if_killed(self)
			intrinsics.cpu_relax()
		}
	}
}

grant_leave_if_killed :: proc(cpu: ^CpuState) {
	if cpu.currentGrant.domain == nil || intrinsics.atomic_load(&cpu.currentGrant.weight) != 0 do return
	kernel_switch_cr3()
	grant_drop_current(cpu)
}

grant_drop_current :: proc(cpu: ^CpuState) {
	cpuGuards := [][]byte{mem.ptr_to_bytes(cpu)}
	spinlock.lock(&cpu.lock, cpuGuards)
	dropped := cpu.currentGrant
	cpu.currentGrant = {}
	spinlock.unlock(&cpu.lock, cpuGuards)
	assert(dropped.weight == 0)
	if dropped.saveArea != nil do grant_save_area_release(dropped.saveArea)
}

@(export)
grant_loop :: proc "c" () -> ! {
	context = gKernelCtx
	cpu := gs_read_cpustate()
	assert(cpu.currentGrant.domain == nil)
	info := cpu_info(cpu)

	for {
		cpu_cli()
		rings_zombie_reap()
		if next, contended, ok := grant_pop(cpu); ok do grant_run(cpu, next, contended)
		cpu_sleep(cpu)
	}
}

grant_pop :: proc(cpu: ^CpuState) -> (next: CpuGrant, contended, ok: bool) {
	cpuGuards := [][]byte{mem.ptr_to_bytes(cpu)}
	spinlock.lock(&cpu.lock, cpuGuards)
	defer spinlock.unlock(&cpu.lock, cpuGuards)
	grant_wake_locked(cpu)
	if cpu.readyCount == 0 do return {}, false, false
	next = grant_ready(cpu)[0].grant
	cpu.readyCount -= 1
	assert(next.weight > 0)
	assert(next.virtualTime - cpu.floorVirtualTime < GRANT_VIRTUAL_TIME_SPAN)
	cpu.floorVirtualTime = next.virtualTime
	cpu.currentGrant = next
	return next, cpu.readyCount > 0 || cpu.sleepCount > 0, true
}

grant_run :: proc(cpu: ^CpuState, next: CpuGrant, contended: bool) -> ! {
	intrinsics.atomic_thread_fence(.Seq_Cst)
	if contended {
		grant_arm_slice(cpu)
	} else {
		lapic_disable_deadline()
		cpu.sliceArmed = false
	}
	run_resume(domain_cr3(cpu, next.domain), next.entry, next.saveArea, .Resume)
}

cpu_sleep :: proc(cpu: ^CpuState) {
	info := cpu_info(cpu)
	watched, watchedOld, deadline, idleLevel := sleep_target(cpu)
	cpu.sliceArmed = false
	if deadline == max(u64) {
		lapic_disable_deadline()
	} else {
		lapic_set_deadline_at(deadline)
	}
	if info.idleCount == 0 {
		cpu_halt()
		return
	}
	cpu_monitor(watched)
	if intrinsics.atomic_load(watched) != watchedOld do return
	assert(u8(idleLevel) < info.idleCount)
	cpu_mwait(info.mwaitHints[idleLevel])
}

sleep_target :: proc(
	cpu: ^CpuState,
) -> (
	watched: ^u64,
	watchedOld, deadline: u64,
	idleLevel: IdleLevel,
) {
	info := cpu_info(cpu)
	cpuGuards := [][]byte{mem.ptr_to_bytes(cpu)}
	spinlock.lock(&cpu.lock, cpuGuards)
	defer spinlock.unlock(&cpu.lock, cpuGuards)
	watched = &info.grantedWeight
	watchedOld = intrinsics.atomic_load(watched)
	deadline = max(u64)
	idleLevel = IdleLevel(max(info.idleCount, 1) - 1)
	sleepers := grant_sleepers(cpu)
	for sleeper in sleepers {
		deadline = min(deadline, sleeper.deadline)
		idleLevel = min(idleLevel, sleeper.idleLevel)
	}
	if len(sleepers) > 0 {
		watched = (^u64)(pmm.phys_to_ptr(sleepers[0].addr))
		watchedOld = sleepers[0].oldValue
	}
	if len(sleepers) > 1 || (len(sleepers) > 0 && info.idleCount == 0) do deadline = min(deadline, ah.rdtsc_asm() + tscTicksPerMs / SLEEPER_POLLS_PER_MS)
	return
}

grant_wake_locked :: proc(cpu: ^CpuState) {
	now := ah.rdtsc_asm()
	for idx := cpu.sleepCount - 1; idx >= 0; idx -= 1 {
		sleeper := grant_sleepers(cpu)[idx]
		changed :=
			intrinsics.atomic_load((^u64)(pmm.phys_to_ptr(sleeper.addr))) != sleeper.oldValue
		if !changed && now < sleeper.deadline do continue
		saveArea := (^userschedule.UserSaveArea)(pmm.phys_to_ptr(u64(uintptr(sleeper.saveArea))))
		result := shared.Error.None if changed else shared.Error.Timeout
		saveArea.rax = u64(result)
		grant := sleeper.grant
		if i64(grant.virtualTime - cpu.floorVirtualTime) < 0 do grant.virtualTime = cpu.floorVirtualTime
		grant_sleep_remove(cpu, idx)
		wait_pin_release(sleeper.addr)
		grant_enqueue(cpu, grant)
	}
}

grant_preempt :: proc(cpu: ^CpuState, frame: ^InterruptFrame) -> ! {
	grant := &cpu.currentGrant
	assert(grant.domain != nil)
	assert(grant.saveArea != nil)
	if intrinsics.atomic_load(&grant.weight) != 0 {
		saveArea := (^userschedule.UserSaveArea)(pmm.phys_to_ptr(u64(uintptr(grant.saveArea))))
		user_save_area_store(saveArea, frame)
	}
	grant_switch_out(cpu, nil)
}
grant_fault :: proc(cpu: ^CpuState, frame: ^InterruptFrame) -> ! {
	grant := &cpu.currentGrant
	assert(grant.domain != nil)
	assert(grant.saveArea != nil)
	saveArea := (^userschedule.UserSaveArea)(pmm.phys_to_ptr(u64(uintptr(grant.saveArea))))
	if intrinsics.atomic_load(&grant.weight) == 0 || saveArea.control.restoring {
		grant_exit()
	}
	user_save_area_store(saveArea, frame)
	saveArea.faultVector = frame.interruptNumber
	saveArea.faultError = frame.error_code
	saveArea.faultAddress = ah.read_cr2()
	run_resume(domain_cr3(cpu, grant.domain), grant.entry, grant.saveArea, .Fault)
}
grant_switch_out :: proc(cpu: ^CpuState, wait: Maybe(WaitTarget)) -> ! {
	kernel_switch_cr3()
	released: ^userschedule.UserSaveArea
	releasedPin: u64
	{
		cpuGuards := [][]byte{mem.ptr_to_bytes(cpu)}
		spinlock.lock(&cpu.lock, cpuGuards)
		defer spinlock.unlock(&cpu.lock, cpuGuards)
		grant := cpu.currentGrant
		killed := grant.weight == 0
		switch {
		case killed:
			released = grant.saveArea
			if wait != nil do releasedPin = wait.?.addr
		case wait != nil:
			grant.virtualTime += grant_charge(grant.weight)
			grant_sleep_push(cpu, {grant = grant, wait = wait.?})
		case:
			grant.virtualTime += grant_charge(grant.weight)
			grant_enqueue(cpu, grant)
		}
		cpu.currentGrant = {}
	}
	if releasedPin != 0 do wait_pin_release(releasedPin)
	if released != nil do grant_save_area_release(released)
	run_abort()
}

syscall_wait_on :: proc(addr, oldValue, deadline: u64) -> shared.Error {
	cpu := gs_read_cpustate()
	grant := &cpu.currentGrant
	domain := grant.domain
	assert(domain != nil)
	assert(grant.saveArea != nil)

	if addr % 8 != 0 do return .InvalidAddress
	{
		domain_read_lock(domain)
		if !range_held_NO_LOCK(domain, addr, size_of(u64), {.Mapped, .Ram}) do return .InvalidAddress
		pmm.refs_take(&kernelState.pmm, addr, size_of(u64))
	}
	saveArea := (^userschedule.UserSaveArea)(pmm.phys_to_ptr(u64(uintptr(grant.saveArea))))
	early: Maybe(shared.Error)
	switch {
	case intrinsics.atomic_load((^u64)(pmm.phys_to_ptr(addr))) != oldValue:
		early = .None
	case ah.rdtsc_asm() >= deadline:
		early = .Timeout
	case saveArea.control.restoring:
		early = .InvalidSaveArea
	}
	if earlyErr, ok := early.?; ok {
		wait_pin_release(addr)
		return earlyErr
	}
	syscall_save_area_store(cpu, saveArea)
	grant_switch_out(cpu, WaitTarget{addr = addr, oldValue = oldValue, deadline = deadline})
}

syscall_save_area_store :: proc(cpu: ^CpuState, saveArea: ^userschedule.UserSaveArea) {
	assert(!saveArea.control.restoring)
	frame := (^SyscallFrame)(uintptr(cpu.kernelStackTop) - size_of(SyscallFrame))
	saveArea.rbx = frame.rbx
	saveArea.rbp = frame.rbp
	saveArea.r12 = frame.r12
	saveArea.r13 = frame.r13
	saveArea.r14 = frame.r14
	saveArea.r15 = frame.r15
	saveArea.rip = frame.rip
	saveArea.rflags = frame.rflags
	saveArea.rsp = cpu.userSyscallRsp
	saveArea.gsBase = ah.rdmsr_asm(IA32_KERNEL_GS_BASE)
	save_area_xsave(saveArea)
	saveArea.control.restoring = true
}

grant_exit :: proc() -> ! {
	kernel_switch_cr3()
	cpu := gs_read_cpustate()
	domain := cpu.currentGrant.domain
	if domain != nil && intrinsics.atomic_load(&cpu.currentGrant.weight) != 0 {
		domain_write_lock(domain)
		cpuGuards := [][]byte{mem.ptr_to_bytes(cpu)}
		spinlock.lock(&cpu.lock, cpuGuards)
		if cpu.currentGrant.weight != 0 do grant_kill_locked(cpu, domain)
		spinlock.unlock(&cpu.lock, cpuGuards)
	}
	grant_drop_current(cpu)
	run_abort()
}

syscall_grant_spawn :: proc(handle: int, cpuIdx, saveAreaPtr, weight, entry: u64) -> (growBytes: u64, err: shared.Error) {
	caller := gs_read_cpustate().currentGrant.domain
	assert(caller != nil)
	if cpuIdx >= u64(len(kernelState.cpus)) do return 0, .InvalidCpu
	target, pinned, targetErr := protdomain_resolve_target(handle, caller)
	if targetErr != .None do return 0, targetErr
	defer if pinned do domain_unpin(target)
	saveArea := (^userschedule.UserSaveArea)(uintptr(saveAreaPtr))
	return grant_spawn(target, &kernelState.cpus[cpuIdx], saveArea, entry, weight)
}

syscall_grant_edit :: proc(handle: int, cpuIdx, weight: u64) -> shared.Error {
	caller := gs_read_cpustate().currentGrant.domain
	assert(caller != nil)
	if cpuIdx >= u64(len(kernelState.cpus)) do return .InvalidCpu
	target, pinned := protdomain_resolve_target(handle, caller) or_return
	defer if pinned do domain_unpin(target)
	return grant_edit(target, &kernelState.cpus[cpuIdx], weight)
}
