package kernel

import ah "../asm_helpers"
import "../lib/shared"
import "../lib/spinlock"
import "../lib/userschedule"
import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:slice"
import "pmm"
import "print"


IA32_TSC_AUX :: u32(0xC0000103)
IA32_FS_BASE :: u32(0xC0000100)
IA32_GS_BASE :: u32(0xC0000101)
IA32_KERNEL_GS_BASE :: u32(0xC0000102)
X2APIC_MSR_APIC_ID :: u32(0x802)

CpuEntry :: struct #align (64) {
	cpu:            ^CpuState,
	kernelStackTop: u64,
	userSyscallRsp: u64,
	userCr3:        u64,
	syscallScratch: u64,
}
#assert(offset_of(CpuEntry, cpu) == 0)
#assert(offset_of(CpuEntry, kernelStackTop) == 8)
#assert(offset_of(CpuEntry, userSyscallRsp) == 16)
#assert(offset_of(CpuEntry, userCr3) == 24)
#assert(offset_of(CpuEntry, syscallScratch) == 32)
#assert(size_of(CpuEntry) == 64)

CpuState :: struct #align (64) {
	lock:             spinlock.Spinlock,
	currentGrant:     CpuGrant,
	floorVirtualTime: u64,
	tlbAckGen:        u64,
	pcidSeenGen:      []u64,
	sliceArmed:       bool,
	grants:           [dynamic; MAX_GRANTS_PER_CPU]CpuGrant,
	sleepers:         [dynamic; MAX_GRANTS_PER_CPU]SleepingGrant,
}
#assert(align_of(CpuState) == 64)
#assert(size_of(CpuState) % 64 == 0)

gKernelCtx: runtime.Context

XsaveInitArea :: struct #align (64) {
	bytes: [576]byte,
}

@(export, link_name = "kernel_init_xsave")
initXsave: XsaveInitArea

cpus_init :: proc(apicIds: []u32) {
	print.kensure(cpuid_has_rdtscp(), "cpus_init: rdtscp unsupported")
	print.kensure(cpuid_has_fsgsbase(), "cpus_init: fsgsbase unsupported")
	(^u32)(&initXsave.bytes[userschedule.XSAVE_MXCSR_OFFSET])^ = userschedule.MXCSR_DEFAULT

	bspId := u32(ah.rdmsr_asm(X2APIC_MSR_APIC_ID))
	bspIdx, bspFound := slice.linear_search(apicIds, bspId)
	print.kensure(bspFound, "cpus_init: bsp apic id missing from firmware list")
	slice.swap(apicIds, 0, bspIdx)
	cpuCount := len(apicIds)

	assert(len(kernelState.cpus) == cpuCount)
	assert(len(kernelState.gdts) == cpuCount)
	assert(len(kernelState.cpuEntries) == cpuCount)

	assert(kernelState.cpuInfos != nil)
	kernelState.cpuInfos.cpuCount = u32(cpuCount)
	kernelState.cpuInfos.refsCount = kernelState.pmm.totalPages
	cpu_infos_share()
	refs_share()

	for &cpu, idx in kernelState.cpus {
		cpu_init(&cpu, apicIds[idx])
	}
}

cpus_start :: proc() {
	print.kensure(
		kernelState.tscTicksPerMs != 0,
		"cpus_start: lapic_init must calibrate the tsc first",
	)
	kernelState.cpuInfos.tscTicksPerMs = kernelState.tscTicksPerMs

	kernelCr3Value =
		kernelState.pmm.kernelPML4 |
		(u64(KERNEL_PCID) | PCID_NOFLUSH_BIT if kernelState.cpuHasPCID else 0)

	cpu_setup(&kernelState.cpus[0])
	for &cpu in kernelState.cpus[1:] {
		install_trampoline(
			rawptr(uintptr(pmm.TRAMPOLINE_PHYS)),
			kernelState.pmm.kernelPML4,
			cpu_entry(&cpu).kernelStackTop,
			u64(uintptr(rawptr(ap_init))),
			u64(uintptr(&cpu)),
		)
		intrinsics.atomic_store(&kernelState.apReady, 0)
		send_init_sipi(cpu_info(&cpu).apicId, pmm.TRAMPOLINE_PHYS)
		for intrinsics.atomic_load(&kernelState.apReady) == 0 do intrinsics.cpu_relax()
	}
}

cpu_init :: proc(cpu: ^CpuState, apicId: u32) {
	idx := cpu_index(cpu)
	entry := cpu_entry(cpu)
	entry.cpu = cpu

	s := &kernelState.stacks[idx]

	entry.kernelStackTop = u64(uintptr(&s.kernel)) + size_of(s.kernel)
	assert(entry.kernelStackTop % 16 == 0)
	cpu_info(cpu).apicId = apicId

	gdt := &kernelState.gdts[idx]
	gdt_tss_fill(gdt)
	gdt.tss.rsp[0] = entry.kernelStackTop
	gdt.tss.ist[0] = u64(uintptr(&s.ist)) + size_of(s.ist)
	assert(gdt.tss.ist[0] % 16 == 0)

}

cpu_setup :: proc(cpu: ^CpuState) {
	ah.lidt_asm(&GIDTDescriptor)
	cpuid_enable_pcid()
	cpuid_enable_fsgsbase()
	cpu_enable_kernel_protections()
	cpu_enable_xsave()
	cpu_enable_ssbd()
	ah.gs_write_base(u64(uintptr(cpu_entry(cpu))))
	ah.wrmsr_asm(IA32_TSC_AUX, u64(cpu_index(cpu)))
	cpu_syscall_init()
	lapic_enable_percpu()
	info := cpu_info(cpu)
	idle_states_init(info)
	intrinsics.atomic_store(&info.online, true)
}

ap_init :: proc "c" (cpu: ^CpuState) -> ! {
	context = gKernelCtx
	gdt_tss_load(&kernelState.gdts[cpu_index(cpu)])
	cpu_setup(cpu)
	intrinsics.atomic_store(&kernelState.apReady, 1)
	grant_loop()
}

cpu_index :: proc "contextless" (cpu: ^CpuState) -> int {
	return int((uintptr(cpu) - uintptr(raw_data(kernelState.cpus))) / size_of(CpuState))
}

cpu_entry :: proc "contextless" (cpu: ^CpuState) -> ^CpuEntry {
	return &kernelState.cpuEntries[cpu_index(cpu)]
}

cpu_info :: proc "contextless" (cpu: ^CpuState) -> ^userschedule.CpuInfo {
	return &userschedule.cpu_infos(kernelState.cpuInfos)[cpu_index(cpu)]
}

idle_states_init :: proc(info: ^userschedule.CpuInfo) {
	MONITOR_FEATURE_BIT :: 3
	MWAIT_EXTENSIONS_BIT :: 0

	features: ah.CPUIDResult
	ah.cpuid_asm(.FEATURE_INFO, 0, &features)
	if (features.ecx >> MONITOR_FEATURE_BIT) & 1 == 0 do return

	maxLeaf: ah.CPUIDResult
	ah.cpuid_asm(.VENDOR_STRING, 0, &maxLeaf)
	if maxLeaf.eax < u32(ah.CPUIDLeaf.MONITOR_MWAIT) do return

	mwait: ah.CPUIDResult
	ah.cpuid_asm(.MONITOR_MWAIT, 0, &mwait)
	if (mwait.ecx >> MWAIT_EXTENSIONS_BIT) & 1 == 0 do return

	for cState in u32(1) ..= userschedule.MAX_IDLE_STATES {
		substates := (mwait.edx >> (cState * 4)) & 0xF
		if substates == 0 do continue
		assert(info.idleCount < userschedule.MAX_IDLE_STATES)
		info.mwaitHints[info.idleCount] = (cState - 1) << 4
		info.idleCount += 1
	}
}

cpu_syscall_init :: proc() {
	IA32_EFER :: u32(0xC0000080)
	IA32_STAR :: u32(0xC0000081)
	IA32_LSTAR :: u32(0xC0000082)
	IA32_FMASK :: u32(0xC0000084)
	EFER_SCE :: u64(1 << 0)
	RFLAGS_KERNEL_CLEARED :: u64(0x47700)
	ah.wrmsr_asm(IA32_EFER, ah.rdmsr_asm(IA32_EFER) | EFER_SCE)
	ah.wrmsr_asm(IA32_STAR, (u64(ah.USER_CS32) << 48) | (u64(ah.KERNEL_CS) << 32))
	entry := kernelState.cpuMeltdownVulnerable ? ah.syscall_entry_meltdown_safe : ah.syscall_entry
	ah.wrmsr_asm(IA32_LSTAR, u64(uintptr(rawptr(entry))))
	ah.wrmsr_asm(IA32_FMASK, RFLAGS_KERNEL_CLEARED)
	ah.wrmsr_asm(IA32_KERNEL_GS_BASE, ah.rdmsr_asm(IA32_GS_BASE))
}

cpu_infos_bytes :: proc "contextless" (count: int) -> int {
	return size_of(userschedule.CpuInfoPage) + size_of(userschedule.CpuInfo) * count
}

cpu_infos_share :: proc() {
	infosPhys := u64(uintptr(kernelState.cpuInfos))
	assert(infosPhys % shared.PAGE_SIZE == 0)
	bytes := u64(cpu_infos_bytes(len(kernelState.cpus)))
	user_share_readonly(infosPhys, userschedule.CPU_INFO_ADDR, bytes)
}

refs_share :: proc() {
	refs := mem.slice_to_bytes(kernelState.pmm.refs)
	refsPhys := u64(uintptr(raw_data(refs)))
	assert(refsPhys % shared.PAGE_SIZE == 0)
	assert(u64(len(refs)) <= userschedule.CPU_INFO_ADDR - userschedule.REFS_ADDR)
	user_share_readonly(refsPhys, userschedule.REFS_ADDR, u64(len(refs)))
}

user_share_readonly :: proc(phys, logical, bytes: u64) {
	for offset := u64(0); offset < bytes; offset += shared.PAGE_SIZE {
		pmm.boot_map_page(
			&kernelState.pmm,
			kernelState.pmm.kernelPML4,
			phys + offset,
			logical + offset,
			._4KB,
			{.Present, .User, .NX},
		)
	}
}
