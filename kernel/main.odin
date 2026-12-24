package kernel

import ah "../asm_helpers"
import "../lib/shared"
import "../lib/userschedule"
import "../uefi"
import "base:runtime"
import "core:mem"
import "pmm"
import "print"

#assert(offset_of(uefi.KernelParams, stacks) == 0)
#assert(offset_of(userschedule.CpuStack, kernel) + userschedule.KERNEL_STACK_PER_CPU_SIZE == 0x5000)

@(export)
kernel_main :: proc "sysv" (bootParams: ^uefi.KernelParams) {
	context = runtime.default_context()
	context.assertion_failure_proc = print.kassert_failure_handler
	context.random_generator = {}
	params := bootParams^

	print.serial_init_asm()
	print.serial_writeln("illu kernel alive!")
	meltdown := cpuid_meltdown_vulnerable()


	cpuCount := len(params.apicIds)
	{
		print.kensure(
			cpuCount > 0 && cpuCount <= int(max(u32)),
			"kernel_main: firmware cpu count is zero or above u32",
		)
		print.kensure(len(params.stacks) == cpuCount, "kernel_main: loader stack count is not cpu count")
		assert(u64(uintptr(raw_data(params.stacks))) % shared.PAGE_SIZE == 0)
		layout := run_layout(cpuCount)

		bootPMM: pmm.PMM
		pmm.mem_init(
			&bootPMM,
			memoryMap = params.memoryMap,
			memoryMapSize = params.memoryMapSize,
			memoryMapDescSize = params.memoryMapDescSize,
			kernelImg = params.kernelImg,
			adamImg = params.adamImg,
			reserved = {
				mem.slice_to_bytes(params.apicIds),
				mem.slice_to_bytes(params.pciDevices),
				mem.slice_to_bytes(params.stacks),
			},
			kernelBytes = u64(layout.kernelBytes),
		)

		kernelState = (^KernelState)(uintptr(bootPMM.runPhys))
		kernelState.pmm = bootPMM
		cpusPhys := bootPMM.runPhys + u64(layout.cpusOffset)
		cpuEntriesPhys := bootPMM.runPhys + u64(layout.cpuEntriesOffset)
		gdtsPhys := bootPMM.runPhys + u64(layout.gdtsOffset)
		pcidSeenGensPhys := bootPMM.runPhys + u64(layout.pcidSeenGensOffset)
		cpuInfosPhys := bootPMM.runPhys + u64(layout.cpuInfosOffset)
		assert(cpusPhys % RUN_PART_ALIGN == 0)
		assert(cpuEntriesPhys % RUN_PART_ALIGN == 0)
		assert(gdtsPhys % RUN_PART_ALIGN == 0)
		assert(pcidSeenGensPhys % RUN_PART_ALIGN == 0)
		assert(cpuInfosPhys % (2 * mem.Megabyte) == 0)
		kernelState.cpus = ([^]CpuState)(uintptr(cpusPhys))[:cpuCount]
		kernelState.cpuEntries = ([^]CpuEntry)(uintptr(cpuEntriesPhys))[:cpuCount]
		kernelState.gdts = ([^]GDT)(uintptr(gdtsPhys))[:cpuCount]
		pcidSeenGens := ([^]u64)(uintptr(pcidSeenGensPhys))[:cpuCount * int(PCID_MAX)]
		for &cpu, i in kernelState.cpus do cpu.pcidSeenGen = pcidSeenGens[i * int(PCID_MAX):][:PCID_MAX]
		kernelState.cpuInfos = (^userschedule.CpuInfoPage)(uintptr(cpuInfosPhys))
		kernelState.pcidAllocator.next = 2
		kernelState.cpuMeltdownVulnerable = meltdown
		kernelState.stacks = params.stacks

	}

	cpuid_init_speculation_mitigations()
	cpuid_init_pcid()
	cpuid_init_xsave()

	pmm.paging_init(
		&kernelState.pmm,
		params.kernelImg,
		params.memoryMap,
		params.memoryMapSize,
		params.memoryMapDescSize,
		stacks = kernelState.stacks,
		has1GBPages = cpuid_has_1gb_pages(),
	)

	lapic_enable_x2apic()
	cpus_init(params.apicIds)
	gdt_tss_load(&kernelState.gdts[0])
	idt_init()
	pmm.firmware_reclaim(
		&kernelState.pmm,
		params.memoryMap,
		params.memoryMapSize,
		params.memoryMapDescSize,
		dead = mem.slice_to_bytes(params.apicIds),
	)
	lapic_init()

	gKernelCtx = context
	cpus_start()
	adam_init(params.adamImg, params.pciDevices)

	grant_loop()
}
