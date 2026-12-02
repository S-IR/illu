package kernel
import "../lib/lmem"
import "../lib/shared"
import "../lib/spinlock"
import "../lib/syscalls"
import "../lib/userschedule"
import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "pmm"
user_copy_in_NO_LOCK :: proc "contextless" (
	domain: ^ProtectionDomain,
	dst: []$T,
	src: u64,
) -> bool {
	bytes := u64(len(dst) * size_of(T))
	if !user_mapped_range_accessible_NO_LOCK(domain, src, bytes, false) do return false
	mem.copy(raw_data(dst), pmm.phys_to_ptr(src), int(bytes))
	return true
}
user_copy_in :: proc "contextless" (domain: ^ProtectionDomain, dst: []$T, src: u64) -> bool {
	domain_read_lock(domain)
	return user_copy_in_NO_LOCK(domain, dst, src)
}
user_copy_out_NO_LOCK :: proc "contextless" (
	domain: ^ProtectionDomain,
	dst: u64,
	src: []$T,
) -> bool {
	bytes := u64(len(src) * size_of(T))
	if !user_mapped_range_accessible_NO_LOCK(domain, dst, bytes, true) do return false
	mem.copy(pmm.phys_to_ptr(dst), raw_data(src), int(bytes))
	return true
}

user_copy_out :: proc "contextless" (domain: ^ProtectionDomain, dst: u64, src: []$T) -> bool {
	domain_read_lock(domain)
	return user_copy_out_NO_LOCK(domain, dst, src)
}
USER_ADDR_END :: u64(1) << 47

page_size_usable :: proc "contextless" (size: lmem.PageSize) -> bool {
	switch size {
	case ._4KB, ._2MB:
		return true
	case ._1GB:
		return pmm.pages1GB
	}
	return false
}

mem_region_valid :: proc "contextless" (r: syscalls.MemRegion) -> bool {
	if r.size == 0 do return false
	if .PS in r.flags || .Global in r.flags do return false
	_, physOverflow := intrinsics.overflow_add(r.phys, r.size)
	if physOverflow do return false

	if .Present not_in r.flags do return .User not_in r.flags && r.logical == r.phys

	if !page_size_usable(r.pageSize) do return false
	logicalEnd, logicalOverflow := intrinsics.overflow_add(r.logical, r.size)
	if logicalOverflow || logicalEnd > USER_ADDR_END do return false
	pageBytes := lmem.page_bytes(r.pageSize)
	if r.phys % pageBytes != 0 || r.logical % pageBytes != 0 || r.size % pageBytes != 0 do return false
	cpuInfoBytes := cpu_infos_bytes(int(CpuInfos.cpuCount))
	return !resource_ranges_overlap(r.logical, r.size, userschedule.CPU_INFO_ADDR, cpuInfoBytes)
}
domain_resources :: proc "contextless" (domain: ^ProtectionDomain) -> #soa[]MemoryResource {
	header := resource_table_header(domain)
	return resource_slots(header)[:header.count]
}
resource_slots :: proc "contextless" (
	header: ^syscalls.ResourceTableHeader,
) -> #soa[]MemoryResource {
	start := uintptr(header) + size_of(syscalls.ResourceTableHeader)
	capacity := uintptr(header.capacity)
	set_column :: #force_inline proc "contextless" (
		column: ^[^]$T,
		start, capacity, fieldOffset: uintptr,
	) {
		column^ = ([^]T)(start + capacity * fieldOffset)
	}

	SoaView :: struct {
		phys:          [^]u64,
		logical:       [^]u64,
		size:          [^]u64,
		flags:         [^]lmem.PageFlags,
		contract:      [^]^ContractRules,
		underlay:      [^]^MemoryUnderlay,
		pageSize:      [^]lmem.PageSize,
		resourceFlags: [^]MemoryResourceFlags,
		len:           int,
	}
	#assert(size_of(SoaView) == size_of(#soa[]MemoryResource))

	view := SoaView {
		len = int(header.capacity),
	}
	set_column(&view.phys, start, capacity, offset_of(MemoryResource, phys))
	set_column(&view.logical, start, capacity, offset_of(MemoryResource, logical))
	set_column(&view.size, start, capacity, offset_of(MemoryResource, size))
	set_column(&view.flags, start, capacity, offset_of(MemoryResource, flags))
	set_column(&view.contract, start, capacity, offset_of(MemoryResource, contract))
	set_column(&view.underlay, start, capacity, offset_of(MemoryResource, underlay))
	set_column(&view.pageSize, start, capacity, offset_of(MemoryResource, pageSize))
	set_column(&view.resourceFlags, start, capacity, offset_of(MemoryResource, resourceFlags))
	return transmute(#soa[]MemoryResource)view
}

resource_table_bytes :: proc "contextless" (domain: ^ProtectionDomain) -> []byte {
	header := resource_table_header(domain)
	bytes :=
		size_of(syscalls.ResourceTableHeader) + u64(header.capacity) * syscalls.RESOURCE_ROW_BYTES
	return ([^]byte)(header)[:bytes]
}
resource_table_header :: proc "contextless" (
	domain: ^ProtectionDomain,
) -> ^syscalls.ResourceTableHeader {
	assert_contextless(domain.tablePhys != 0)
	header := (^syscalls.ResourceTableHeader)(pmm.phys_to_ptr(domain.tablePhys))
	assert_contextless(header.version == syscalls.RESOURCE_TABLE_VERSION)
	assert_contextless(header.count <= u64(header.capacity))
	return header
}
resource_table_room :: proc "contextless" (domain: ^ProtectionDomain) -> u64 {
	header := resource_table_header(domain)
	return u64(header.capacity) - header.count

}
resource_upper_bound :: proc "contextless" (resources: #soa[]MemoryResource, phys: u64) -> int {
	low, high := 0, len(resources)
	for low < high {
		mid := (low + high) / 2
		if resources.phys[mid] <= phys {
			low = mid + 1
		} else {
			high = mid
		}
	}
	return low
}


resource_find_exact :: proc "contextless" (
	resources: #soa[]MemoryResource,
	phys: u64,
) -> (
	idx: int,
	found: bool,
) {
	idx = resource_upper_bound(resources, phys) - 1
	if idx < 0 || resources.phys[idx] != phys do return -1, false
	return idx, true
}

resource_find_containing :: proc "contextless" (
	resources: #soa[]MemoryResource,
	phys: u64,
) -> (
	idx: int,
	found: bool,
) {
	idx = resource_upper_bound(resources, phys) - 1
	if idx < 0 || phys - resources.phys[idx] >= resources.size[idx] do return -1, false
	return idx, true
}

user_mapped_range_accessible_NO_LOCK :: proc "contextless" (
	domain: ^ProtectionDomain,
	phys, size: u64,
	write: bool,
) -> bool {
	if size == 0 || phys + size < phys do return false
	end := phys + size
	covered := phys
	resources := domain_resources(domain)
	idx := resource_upper_bound(resources, phys) - 1
	for covered < end {
		if idx < 0 || idx >= len(resources) do return false
		resource := resources[idx]
		if covered < resource.phys || covered >= resource.phys + resource.size do return false
		if .Present not_in resource.flags || .Volatile in resource.resourceFlags do return false
		if write && .Write not_in resource.flags do return false
		covered = resource.phys + resource.size
		idx += 1
	}
	return true
}
user_range_accessible_NO_LOCK :: proc "contextless" (
	domain: ^ProtectionDomain,
	phys, size: u64,
	write: bool,
) -> bool {
	if size == 0 || phys + size < phys do return false
	end := phys + size
	covered := phys
	resources := domain_resources(domain)
	idx := resource_upper_bound(resources, phys) - 1
	for covered < end {
		if idx < 0 || idx >= len(resources) do return false
		resource := resources[idx]
		if covered < resource.phys || covered >= resource.phys + resource.size do return false
		if resource_contracted(resource) do return false
		if write && .Write not_in resource.flags do return false
		covered = resource.phys + resource.size
		idx += 1
	}
	return true
}
user_range_covered_NO_LOCK :: proc "contextless" (
	domain: ^ProtectionDomain,
	phys, size: u64,
	write: bool,
) -> (
	covered: u64,
) {
	if size == 0 || phys + size < phys do return 0
	end := phys + size
	resources := domain_resources(domain)
	for idx := max(resource_upper_bound(resources, phys) - 1, 0);
	    idx < len(resources) && resources[idx].phys < end;
	    idx += 1 {
		resource := resources[idx]
		if resource_contracted(resource) do continue
		if write && .Write not_in resource.flags do continue
		lo := max(phys, resource.phys)
		hi := min(end, resource.phys + resource.size)
		if hi > lo do covered += hi - lo
	}
	return covered
}
resource_ranges_overlap :: proc "contextless" (aPhys, aSize, bPhys, bSize: u64) -> bool {
	return aPhys < bPhys + bSize && bPhys < aPhys + aSize
}

// Whether [phys, phys+size) would collide with anything already tracked.
// Shared by resource_insert and by callers that need to check without
// mutating anything.
resource_overlaps :: proc "contextless" (
	resources: #soa[]MemoryResource,
	phys, size: u64,
) -> bool {
	idx := resource_upper_bound(resources, phys)
	if idx > 0 && resource_ranges_overlap(phys, size, resources.phys[idx - 1], resources.size[idx - 1]) do return true
	if idx < len(resources) && resource_ranges_overlap(phys, size, resources.phys[idx], resources.size[idx]) do return true
	return false
}

resource_insert :: proc(
	domain: ^ProtectionDomain,
	resource: MemoryResource,
) -> (
	idx: int,
	err: shared.Error,
) {
	header := resource_table_header(domain)
	slots := resource_slots(header)
	resources := slots[:header.count]
	if resource.size == 0 do return -1, .InvalidRegion
	if resource.phys + resource.size < resource.phys do return -1, .InvalidRegion
	if resource_overlaps(resources, resource.phys, resource.size) do return -1, .InvalidRegion
	idx = resource_upper_bound(resources, resource.phys)
	if header.count == u64(header.capacity) do return -1, .TableFull
	assert(idx >= 0 && idx <= int(header.count))

	{
		resource_table_write_begin(header)
		defer resource_table_write_end(header)
		for i := int(header.count); i > idx; i -= 1 {
			slots[i] = slots[i - 1]
		}
		slots[idx] = resource
		header.count += 1
	}
	assert(idx == 0 || slots.phys[idx - 1] < resource.phys)
	assert(idx == int(header.count) - 1 || resource.phys < slots.phys[idx + 1])

	return idx, .None
}

resource_remove :: proc(
	domain: ^ProtectionDomain,
	phys: u64,
) -> (
	removed: MemoryResource,
	found: bool,
) {

	header := resource_table_header(domain)
	slots := resource_slots(header)
	idx: int
	idx, found = resource_find_exact(slots[:header.count], phys)
	if !found do return {}, false
	removed = slots[idx]

	{
		resource_table_write_begin(header)
		defer resource_table_write_end(header)

		for i in idx ..< int(header.count) - 1 {
			slots[i] = slots[i + 1]
		}
		header.count -= 1

	}
	assert(idx == int(header.count) || slots.phys[idx] > removed.phys)
	return removed, true
}

resource_supply_NO_LOCK :: proc(
	caller: ^ProtectionDomain,
	phys, size: u64,
) -> (
	underlay: ^MemoryUnderlay,
	err: shared.Error,
) {
	// TODO: exact row == one whole underlay, refs == 1, .Write, not contracted. drop .Write (remap + shootdown if .Present). increment underlay
	return
}

resource_range_pin_NO_LOCK :: proc(
	domain: ^ProtectionDomain,
	phys, size: u64,
	pins: []^MemoryUnderlay,
) -> (
	used: int,
	ok: bool,
) {
	assert(size > 0 && phys + size > phys)
	resources := domain_resources(domain)
	first := resource_upper_bound(resources, phys) - 1
	assert(first >= 0)
	assert(resources.phys[first] <= phys)
	end := phys + size
	last := first
	for last < len(resources) && resources.phys[last] < end do last += 1
	if last - first > len(pins) do return 0, false
	for idx in first ..< last {
		underlay := resources.underlay[idx]
		memory_underlay_increment(underlay)
		pins[idx - first] = underlay
	}
	return last - first, true
}
resource_table_write_begin :: proc "contextless" (header: ^syscalls.ResourceTableHeader) {
	old := intrinsics.atomic_add(&header.seq, 1)
	assert_contextless(old % 2 == 0)
}
resource_table_write_end :: proc "contextless" (header: ^syscalls.ResourceTableHeader) {
	old := intrinsics.atomic_add(&header.seq, 1)
	assert_contextless(old % 2 == 1)
}
