package kernel_proofs
import kernel "../../kernel"
import "../../lib/lmem"
import "../../lib/syscalls"
import "../assume"

range_is_valid :: proc(r: syscalls.MemRegion) -> bool {
	bytes: u64
	switch r.pageSize {
	case ._4KB: bytes = 1 << 12
	case ._2MB: bytes = 1 << 21
	case ._1GB:
		if !kernel.kernelState.pmm.pages1GB do return false
		bytes = 1 << 30
	case: return false
	}
	if r.size == 0 || r.phys + r.size < r.phys || r.logical + r.size < r.logical do return false
	if r.logical + r.size > kernel.USER_ADDR_END do return false
	return (r.phys | r.logical | r.size) & (bytes - 1) == 0
}
region_is_valid :: proc(r: syscalls.MemRegion) -> bool {
	return .Present in r.flags && .PS not_in r.flags && .Global not_in r.flags && range_is_valid(r)
}

@(export)
prove_mem_region_range_valid :: proc(r: syscalls.MemRegion) {
	assume.stack_is_private()
	assert(kernel.mem_region_range_valid(r) == range_is_valid(r))
}

@(export)
prove_mem_region_valid :: proc(r: syscalls.MemRegion) {
	assume.stack_is_private()
	assert(kernel.mem_region_valid(r) == region_is_valid(r))
}

main :: proc() {}
