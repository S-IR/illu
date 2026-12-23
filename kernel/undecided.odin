package kernel
import "../lib/shared"
import "../lib/syscalls"

protdomain_pages_from_caller :: proc(
	caller: ^ProtectionDomain,
	regions: []syscalls.MemRegion,
) -> (
	pages: []u64,
	err: shared.Error,
) {
	return nil, .OutOfMemory
}

mmap_memory_from_caller :: proc(caller: ^ProtectionDomain, bytes: u64) -> (phys: u64, err: shared.Error) {
	return 0, .OutOfMemory
}
RingMemory :: struct {
	handle:     int,
	ring:       ^Ring,
	slots:      []RingSlot,
	freeTokens: []u16,
	rules:      []syscalls.ContractRule,
}
ring_memory_from_caller :: proc(caller: ^ProtectionDomain, rd: syscalls.RingDesc) -> (memory: RingMemory, err: shared.Error) {
	return {}, .OutOfMemory
}
ring_resolve_NO_LOCK :: proc(handle: int, caller: ^ProtectionDomain) -> (ring: ^Ring, cap: u64, err: shared.Error) {
	return nil, 0, .InvalidHandle
}

syscall_contract_create :: proc(handle: int, phys, size, descPtr: u64) -> shared.Error {
	return .OutOfMemory
}
