package syscalls
import "../lmem"
import "../shared"
import "../userschedule"

ram_find :: proc "contextless" (refs: []u32, from, pages, alignPages: u64) -> (page: u64, found: bool) {
	assert_contextless(pages > 0 && alignPages > 0)
	start := (from + alignPages - 1) / alignPages * alignPages
	for start + pages <= u64(len(refs)) {
		busy, isBusy := last_busy(refs[start:start + pages])
		if !isBusy do return start, true
		next := start + u64(busy) + 1
		start = (next + alignPages - 1) / alignPages * alignPages
	}
	return 0, false
}

@(private)
last_busy :: proc "contextless" (refs: []u32) -> (idx: int, busy: bool) {
	#reverse for r, i in refs do if r != 0 do return i, true
	return 0, false
}

regions_layout :: proc "contextless" (regions: []MMapRegion) -> (bytes, alignBytes: u64) {
	assert_contextless(len(regions) > 0)
	last := len(regions) - 1
	bytes = descriptor_offset(regions, last) + regions[last].count * lmem.page_bytes(regions[last].pageSize)
	alignBytes = shared.PAGE_SIZE
	for r in regions do alignBytes = max(alignBytes, lmem.page_bytes(r.pageSize))
	return bytes, alignBytes
}

when !ODIN_TEST && !KERNEL_BUILD {
	ram_refs :: proc "contextless" () -> []u32 {
		info := (^userschedule.CpuInfoPage)(uintptr(userschedule.CPU_INFO_ADDR))
		refs := ([^]u32)(uintptr(userschedule.REFS_ADDR))
		return refs[:info.refsCount]
	}

	mem_alloc_userspace :: proc "contextless" (regions: []MMapRegion) -> (addr: rawptr, err: shared.Error) {
		if len(regions) == 0 || len(regions) > MAX_REGIONS_PER_CALL do return nil, .InvalidSize
		for r in regions do if r.count == 0 do return nil, .InvalidSize
		bytes, alignBytes := regions_layout(regions)
		pages := bytes / shared.PAGE_SIZE
		alignPages := alignBytes / shared.PAGE_SIZE

		refs := ram_refs()
		info := (^userschedule.CpuInfoPage)(uintptr(userschedule.CPU_INFO_ADDR))
		from := u64(len(refs)) / u64(info.cpuCount) * u64(cpu_current_index())

		claims: [MAX_REGIONS_PER_CALL]MemRegion
		for start, pass in ([2]u64{from, 0}) {
			if pass == 1 && from == 0 do break
			at := start
			for {
				page, found := ram_find(refs, at, pages, alignPages)
				if !found || (pass == 1 && page >= from) do break
				base := page * shared.PAGE_SIZE
				for r, i in regions {
					regionBase := base + descriptor_offset(regions, i)
					claims[i] = {
						phys     = regionBase,
						logical  = regionBase,
						size     = r.count * lmem.page_bytes(r.pageSize),
						pageSize = r.pageSize,
						flags    = r.flags,
					}
				}
				claimErr := syscall_prot_domain_edit_userspace(max(int), claims[:len(regions)], .Claim)
				if claimErr == .None do return rawptr(uintptr(base)), .None
				if claimErr != .Taken do return nil, claimErr
				at = page + alignPages
			}
		}
		return nil, .OutOfMemory
	}

	mem_free_userspace :: proc "contextless" (addr, size: u64) -> shared.Error {
		regions := [1]MemRegion{{logical = addr, size = size}}
		return syscall_prot_domain_edit_userspace(max(int), regions[:], .Delete)
	}

	kernel_pages_alloc_userspace :: proc "contextless" (pages: u64) -> (addr: u64, err: shared.Error) {
		regions := [1]MMapRegion{{pageSize = ._4KB, count = pages, flags = {.Write}}}
		ptr := mem_alloc_userspace(regions[:]) or_return
		return u64(uintptr(ptr)), .None
	}

	table_link_userspace :: proc "contextless" (handle: int, addr: u64, level: int) -> shared.Error {
		page := kernel_pages_alloc_userspace(1) or_return
		regions := [1]MemRegion{{phys = page, logical = addr, size = table_covers(level)}}
		err := syscall_prot_domain_edit_userspace(handle, regions[:], .LinkTable)
		if err != .None {
			freeErr := mem_free_userspace(page, shared.PAGE_SIZE)
			assert_contextless(freeErr == .None)
		}
		return err
	}
}
