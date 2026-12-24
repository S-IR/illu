package kernel
import "../lib/shared"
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
	cpuInfos:              ^userschedule.CpuInfoPage,
	apReady:               u32,
	tscTicksPerMs:         u64,
	stacks:                []userschedule.CpuStack,
	cpuMeltdownVulnerable: bool,
	cpuHasPCID:            bool,
	cpuHasSSBD:            bool,
	serialPrintLock:       spinlock.Spinlock,
}

RUN_PART_ALIGN :: 64
#assert(align_of(KernelState) <= RUN_PART_ALIGN)
#assert(align_of(CpuState) <= RUN_PART_ALIGN)
#assert(align_of(userschedule.CpuInfoPage) <= RUN_PART_ALIGN)
#assert(align_of(CpuEntry) <= RUN_PART_ALIGN)
#assert(align_of(GDT) <= RUN_PART_ALIGN)
#assert(align_of(u32) <= RUN_PART_ALIGN)

kernelState: ^KernelState
RunLayout :: struct {
	cpusOffset, cpuEntriesOffset, gdtsOffset, pcidSeenGensOffset, cpuInfosOffset, kernelBytes: int,
}
run_layout :: proc(cpuCount: int) -> (rl: RunLayout) {
	off := mem.align_forward_int(size_of(KernelState), RUN_PART_ALIGN)
	rl.cpusOffset = off
	off += mem.align_forward_int(cpuCount * size_of(CpuState), RUN_PART_ALIGN)

	rl.cpuEntriesOffset = off
	off += mem.align_forward_int(cpuCount * size_of(CpuEntry), RUN_PART_ALIGN)

	rl.gdtsOffset = off
	off += mem.align_forward_int(cpuCount * size_of(GDT), RUN_PART_ALIGN)

	rl.pcidSeenGensOffset = off
	off += cpuCount * int(PCID_MAX) * size_of(u64)

	off = mem.align_forward_int(off, 2 * mem.Megabyte)
	rl.cpuInfosOffset = off
	off += mem.align_forward_int(cpu_infos_bytes(cpuCount), shared.PAGE_SIZE)

	rl.kernelBytes = off
	return rl
}
