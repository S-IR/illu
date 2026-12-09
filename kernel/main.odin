package kernel

import ah "../asm_helpers"
import "../uefi"
import "base:runtime"
import "core:mem"
import "pmm"
import "print"


@(export)
kernel_main :: proc "sysv" (bootParams: ^uefi.KernelParams) {
	context = runtime.default_context()
	context.assertion_failure_proc = print.kassert_failure_handler
	context.random_generator = {}
	params := bootParams^

	print.serial_init_asm()
	print.serial_writeln("illu kernel alive!")
	meltdown := cpuid_meltdown_vulnerable()


	{
		cpuCount := len(params.apicIds)
		print.kensure(
			cpuCount > 0 && cpuCount <= int(max(u32)),
			"kernel_main: firmware cpu count is zero or above u32",
		)
		layout := run_layout(cpuCount)

		bootPMM: pmm.PMM
		pmm.mem_init(
			&bootPMM,
			memoryMap = params.memoryMap,
			memoryMapSize = params.memoryMapSize,
			memoryMapDescSize = params.memoryMapDescSize,
			kernelImg = params.kernelImg,
			adamImg = params.adamImg,
			reserved = {mem.slice_to_bytes(params.apicIds), mem.slice_to_bytes(params.pciDevices)},
			globalKernel = !meltdown,
			kernelBytes = u64(layout.kernelBytes),
			has1GBPages = cpuid_has_1gb_pages(),
		)

		kernelState = (^KernelState)(pmm.phys_to_ptr(&bootPMM, bootPMM.runPhys))
		kernelState.pmm = bootPMM
		kernelState.pcidAllocator.next = 2
		kernelState.cpuMeltdownVulnerable = meltdown
	}


	cpuid_init_speculation_mitigations()
	cpuid_init_pcid()
	cpuid_init_xsave()

	gdt_tss_fill(&kernelState.gdtBeforeSched)
	gdt_tss_load(&kernelState.gdtBeforeSched)

	idt_init()
	lapic_init()


	gKernelCtx = context

	cpus_init(pmm.phys_to_slice(&kernelState.pmm, params.apicIds))
	adam_init(params.adamImg, params.pciDevices)

	grant_loop()
}
