package alloc

import "../lmem"
import "../shared"
import "../syscalls"
import "../userschedule"
import "base:intrinsics"
import "core:mem"

SELF :: max(int)
TABLES_FOR_OWN_MAPPING_MAX :: 6
#assert(syscalls.MAX_TABLES_PER_CALL * shared.PAGE_SIZE <= 2 * mem.Megabyte)

PageSearch :: struct {
	count, at, end, wrapEnd: u64,
}

page_search :: proc(refs: []u32, count, near: u64) -> PageSearch {
	assert(count > 0)
	total := u64(len(refs))
	if count > total do return {}
	start := min(near / shared.PAGE_SIZE, total)
	return {count = count, at = start, end = total, wrapEnd = min(start + count - 1, total)}
}

page_search_next :: proc(refs: []u32, search: ^PageSearch) -> (phys: u64, found: bool) {
	for {
		run: u64
		for search.at < search.end {
			free := intrinsics.atomic_load_explicit(&refs[search.at], .Relaxed) == 0
			search.at += 1
			run = run + 1 if free else 0
			if run < search.count do continue
			first := search.at - search.count
			search.at = first + 1
			return first * shared.PAGE_SIZE, true
		}
		if search.wrapEnd == 0 do return 0, false
		search.at, search.end, search.wrapEnd = 0, search.wrapEnd, 0
	}
}

tables_max :: proc(regions: []syscalls.MemRegion) -> (count: u64) {
	PML4_ENTRY_BYTES :: u64(1) << 39
	TABLE_ENTRIES :: 512
	count = TABLES_FOR_OWN_MAPPING_MAX
	for r in regions {
		for span := lmem.page_bytes(r.pageSize) * TABLE_ENTRIES; span <= PML4_ENTRY_BYTES; span *= TABLE_ENTRIES {
			count += r.size / span + 2
		}
	}
	return count
}

domain_edit :: proc(
	infos: ^userschedule.CpuInfoPage,
	handle: int,
	regions: []syscalls.MemRegion,
	op: syscalls.MemRegionOp,
	near: u64,
) -> shared.Error {
	err := syscalls.syscall_prot_domain_edit_userspace(handle, regions, op)
	if err != .NoTablePage do return err

	count := min(tables_max(regions), syscalls.MAX_TABLES_PER_CALL)
	tablesBuf: [syscalls.MAX_TABLES_PER_CALL]u64 = ---
	tables := tablesBuf[:count]

	search := page_search(infos.refs, count, near)
	for first in page_search_next(infos.refs, &search) {
		for &table, i in tables do table = first + u64(i) * shared.PAGE_SIZE
		err = syscalls.syscall_prot_domain_edit_userspace(handle, regions, op, tables)
		if err != .NoTablePage do return err
	}
	return .NoTablePage
}

domain_create :: proc(
	infos: ^userschedule.CpuInfoPage,
	regions: []syscalls.MemRegion,
	near: u64,
) -> (
	handle: int,
	err: shared.Error,
) {
	pages: [syscalls.MAX_TABLES_PER_CALL]u64 = ---
	search := page_search(infos.refs, len(pages), near)
	for first in page_search_next(infos.refs, &search) {
		for &page, i in pages do page = first + u64(i) * shared.PAGE_SIZE
		handle, err = syscalls.syscall_prot_domain_create_userspace(regions, pages[:])
		if err != .NoTablePage do return handle, err
	}
	return 0, .NoTablePage
}

ring_create :: proc(
	infos: ^userschedule.CpuInfoPage,
	desc: syscalls.RingDesc,
	near: u64,
) -> (
	handle: int,
	err: shared.Error,
) {
	rules := ([^]syscalls.ContractRule)(uintptr(desc.rulesPtr))[:desc.rulesCount]
	if desc.sq.depth > syscalls.RING_DEPTH_MAX do return 0, .InvalidRing
	layout := syscalls.ring_layout(desc.sq.depth, desc.rulesCount, syscalls.rules_pin_count(rules))
	tables: [TABLES_FOR_OWN_MAPPING_MAX]u64
	withMemory := desc
	withMemory.memorySize = layout.bytes

	search := page_search(infos.refs, layout.bytes / shared.PAGE_SIZE + len(tables), near)
	for first in page_search_next(infos.refs, &search) {
		withMemory.memory = first
		for &table, i in tables do table = first + layout.bytes + u64(i) * shared.PAGE_SIZE
		handle, err = syscalls.syscall_ring_create_userspace(&withMemory, tables[:])
		if err != .NoTablePage && err != .Busy do return handle, err
	}
	return 0, .OutOfMemory
}

CLAIM_BYTES_PER_CALL :: u64(64 * mem.Megabyte)
pages_claim :: proc(
	infos: ^userschedule.CpuInfoPage,
	count: u64,
	flags: lmem.PageFlags,
	near: u64,
) -> (
	phys: u64,
	err: shared.Error,
) {
	assert(.Present in flags)
	assert(flags <= syscalls.CLAIM_FLAGS)
	if count == 0 do return 0, .InvalidSize

	search := page_search(infos.refs, count, near)
	for first in page_search_next(infos.refs, &search) {
		end := first + count * shared.PAGE_SIZE
		at := first
		for at < end {
			region := [1]syscalls.MemRegion {
				{
					phys = at,
					logical = at,
					size = min(CLAIM_BYTES_PER_CALL, end - at),
					pageSize = ._4KB,
					flags = flags,
				},
			}
			err = domain_edit(infos, SELF, region[:], .Claim, end)
			if err != .None do break
			at += region[0].size
		}
		if at == end do return first, .None
		if at > first {
			releaseErr := pages_release(first, (at - first) / shared.PAGE_SIZE)
			assert(releaseErr == .None)
		}
		if err != .Busy && err != .InvalidRegion do return 0, err
	}
	return 0, .OutOfMemory
}

pages_release :: proc(phys, count: u64) -> shared.Error {
	assert(phys != 0 && phys % shared.PAGE_SIZE == 0)
	assert(count > 0)
	region := [1]syscalls.MemRegion {
		{phys = phys, logical = phys, size = count * shared.PAGE_SIZE, pageSize = ._4KB},
	}
	return syscalls.syscall_prot_domain_edit_userspace(SELF, region[:], .Delete)
}
