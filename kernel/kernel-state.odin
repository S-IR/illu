package kernel
import "pmm"
KernelState :: struct {
	pmm:           pmm.PMM,
	pcidAllocator: PcidAllocator,
	tlbGenCounter: u64,
	cpus:          []CpuState,
}

kernelState := KernelState {
	pcidAllocator = {next = 2},
}
