package kernel
import "../lib/spinlock"
import "../lib/userschedule"
import "core:mem"
import "pmm"
KernelState :: struct {
	pmm:                   pmm.PMM,
	pcidAllocator:         PcidAllocator,
	tlbGenCounter:         u64,
	cpus:                  []CpuState,
	cpuEntries:            []CpuEntry,
	gdts:                  []GDT,
	gdtBeforeSched:        GDT,
	cpuInfos:              ^userschedule.CpuInfoPage,
	cpuInfosPhys:          u64,
	apReady:               u32,
	tscTicksPerMs:         u64,
	cpuMeltdownVulnerable: bool,
	cpuHasPCID:            bool,
	cpuHasSSBD:            bool,
	serialPrintLock:       spinlock.Spinlock,
}

RUN_PART_ALIGN :: 64
#assert(align_of(KernelState) <= RUN_PART_ALIGN)
#assert(align_of(CpuState) <= RUN_PART_ALIGN)
#assert(align_of(userschedule.CpuInfoPage) <= RUN_PART_ALIGN)
#assert(align_of(u32) <= RUN_PART_ALIGN)

kernelState: ^KernelState
RunLayout :: struct {
	cpusOffset, cpuInfosOffset, kernelBytes: int,
}
run_layout :: proc(cpuCount: int) -> (rl: RunLayout) {
	off := mem.align_forward_int(size_of(KernelState), RUN_PART_ALIGN)
	rl.cpusOffset = off
	off += mem.align_forward_int(cpuCount * size_of(CpuState), RUN_PART_ALIGN)

	rl.cpuInfosOffset = off
	off += mem.align_forward_int(cpu_infos_bytes(cpuCount), RUN_PART_ALIGN)

	rl.kernelBytes = off
	return rl
}
