package syscalls
import "../lmem"

RESOURCE_TABLE_VERSION :: u32(1)

SupplyKind :: enum u64 {
	ResourceTable,
}

ResourceTableHeader :: struct {
	version:  u32,
	capacity: u32,
	count:    u64,
	seq:      u64,
}
#assert(size_of(ResourceTableHeader) == 24)

MemorySlotBackend :: enum u32 {
	AllocatedRAM,
	ExternalPhysical,
	DeviceMMIO,
}

MemoryUnderlay :: struct {
	phys, size: u64,
	refs:       u32,
	backend:    MemorySlotBackend,
}

MemoryResourceFlag :: enum {
	Volatile,
	InterruptSource,
}

MemoryResourceFlags :: bit_set[MemoryResourceFlag;u8]

MemoryResource :: struct {
	phys:          u64,
	logical:       u64,
	size:          u64,
	flags:         lmem.PageFlags,
	contract:      ^ContractRules,
	underlay:      ^MemoryUnderlay,
	pageSize:      lmem.PageSize,
	resourceFlags: MemoryResourceFlags,
}
RESOURCE_ROW_BYTES :: u64(offset_of(MemoryResource, resourceFlags) + size_of(MemoryResourceFlags))
#assert(RESOURCE_ROW_BYTES == 50)

resource_table_capacity :: proc "contextless" (size: u64) -> (capacity: u64) {
	if size < size_of(ResourceTableHeader) do return 0
	return (size - size_of(ResourceTableHeader)) / RESOURCE_ROW_BYTES
}
