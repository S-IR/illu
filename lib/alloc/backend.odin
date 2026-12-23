package alloc

import "../lmem"
import "../shared"
import "../syscalls"
import "../userschedule"
import "base:intrinsics"

SELF :: max(int)
TABLES_FOR_OWN_MAPPING_MAX :: 6
#assert(syscalls.MAX_TABLES_PER_CALL * shared.PAGE_SIZE <= 2 * 1024 * 1024)

PageSearch :: struct {
	count, at, end, wrapEnd: u64,
}

page_search :: proc(count, near: u64) -> PageSearch {
	assert(count > 0)
	total := u64(len(userschedule.shared_refs()))
	if count > total do return {}
	start := min(near / shared.PAGE_SIZE, total)
	return {count = count, at = start, end = total, wrapEnd = min(start + count - 1, total)}
}

page_search_next :: proc(search: ^PageSearch) -> (phys: u64, found: bool) {
	refs := userschedule.shared_refs()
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
	handle: int,
	regions: []syscalls.MemRegion,
	op: syscalls.MemRegionOp,
	near: u64,
) -> shared.Error {
	err := syscalls.syscall_prot_domain_edit_userspace(handle, regions, op)
	if err != .NoTablePage do return err

	count := tables_max(regions)
	if count > syscalls.MAX_TABLES_PER_CALL do return .InvalidSize
	tablesBuf: [syscalls.MAX_TABLES_PER_CALL]u64 = ---
	tables := tablesBuf[:count]

	search := page_search(count, near)
	for first in page_search_next(&search) {
		for &table, i in tables do table = first + u64(i) * shared.PAGE_SIZE
		err = syscalls.syscall_prot_domain_edit_userspace(handle, regions, op, tables)
		if err != .NoTablePage do return err
	}
	return .NoTablePage
}

pages_claim :: proc(count: u64, flags: lmem.PageFlags, near: u64) -> (phys: u64, err: shared.Error) {
	assert(.Present in flags)
	assert(flags <= syscalls.CLAIM_FLAGS)
	if count == 0 do return 0, .InvalidSize

	search := page_search(count, near)
	for first in page_search_next(&search) {
		size := count * shared.PAGE_SIZE
		region := [1]syscalls.MemRegion {
			{phys = first, logical = first, size = size, pageSize = ._4KB, flags = flags},
		}
		err = domain_edit(SELF, region[:], .Claim, first + size)
		if err == .None do return first, .None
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
