package pmm
import "../../lib/elf"
import "../../lib/lmem"
import "../../lib/shared"
import "../../uefi"
import "../print"
import "base:intrinsics"
import "core:mem"
import "core:slice"
PMM :: struct #all_or_none {
	refs:         []u32,
	totalPages:   u64,
	physEnd:      u64,
	bootNextPage: u64,
	bootDone:     bool,
}
TRAMPOLINE_PHYS :: u64(0x8000)
REFS_NOT_RAM :: max(u32)

men_init :: proc(
	p: ^PMM,
	memoryMap: [^]uefi.EFI_MEMORY_DESCRIPTOR,
	memoryMapSize: u64,
	memoryMapDescSize: u64,
	kernelImg: elf.ElfImage,
	adamImg: elf.ElfImage,
	reserved: [][]byte,
	globalKernel: bool,
	has1GBPages: bool,
) {

	assert(memoryMapDescSize != 0, "mem_init: zero descriptor size")
	assert(memoryMapSize >= memoryMapDescSize, "mem_init: memory map smaller than one descriptor")

	entryCount := memoryMapSize / memoryMapDescSize

	totalPages: u64 = 0
	physEnd: u64 = 0
	haveConventional := false
	trampolineUsable := false
	for i in 0 ..< entryCount {
		desc := mmap_desc(memoryMap, memoryMapDescSize, i)
		end := desc.PhysicalStart + desc.NumberOfPages * shared.PAGE_SIZE
		physEnd = max(physEnd, end)
		if desc.Type == .ConventionalMemory do haveConventional = true
		if TRAMPOLINE_PHYS >= desc.PhysicalStart && TRAMPOLINE_PHYS < end {
			#partial switch desc.Type {
			case .ConventionalMemory,
			     .BootServicesCode,
			     .BootServicesData,
			     .LoaderCode,
			     .LoaderData:
				trampolineUsable = true
			}
		}
		if !is_good_ram(desc.Type) do continue
		if end / shared.PAGE_SIZE > totalPages do totalPages = end / shared.PAGE_SIZE
	}
	print.kensure(haveConventional && totalPages != 0, "no conventional memory found")
	print.kensure(trampolineUsable, "pmm: trampoline page is not free ram")

	refsAddr: u64 = 0
	refsDesc: ^uefi.EFI_MEMORY_DESCRIPTOR
	refsPagesNeeded := pages_needed(totalPages * size_of(u32))

	for i in u64(0) ..< entryCount {
		desc := mmap_desc(memoryMap, memoryMapDescSize, i)
		if desc.Type != .ConventionalMemory do continue
		TOP_OF_MEM_USED_BY_LEGACY_SYSTEMS :: u64(0x100000)
		if desc.PhysicalStart < TOP_OF_MEM_USED_BY_LEGACY_SYSTEMS do continue
		if desc.NumberOfPages >= refsPagesNeeded {

			refsAddr = desc.PhysicalStart
			refsDesc = desc
			break
		}
	}
	print.kensure(refsDesc != nil, "no region large enough for pmm refs")
	assert(refsAddr % shared.PAGE_SIZE == 0, "pmm refs not page-aligned")

	p.refs = mem.slice_ptr(cast(^u32)uintptr(refsAddr), int(totalPages))
	p.totalPages = totalPages
	p.physEnd = physEnd
	slice.fill(p.refs, REFS_NOT_RAM)

	for i in u64(0) ..< entryCount {
		desc := mmap_desc(memoryMap, memoryMapDescSize, i)
		if !is_good_ram(desc.Type) do continue
		pageStart := desc.PhysicalStart / shared.PAGE_SIZE
		refs_fill(p, pageStart, pageStart + desc.NumberOfPages, 1)
	}

	refsPageStart := refsAddr / shared.PAGE_SIZE
	refs_fill(p, refsPageStart + refsPagesNeeded, refsPageStart + refsDesc.NumberOfPages, 0)
	for i in u64(0) ..< entryCount {
		desc := mmap_desc(memoryMap, memoryMapDescSize, i)

		isConventional := desc.Type == .ConventionalMemory
		isReclaimable := desc.Type == .LoaderCode || desc.Type == .LoaderData
		if !isConventional && !isReclaimable do continue
		if isConventional && desc.PhysicalStart == refsAddr do continue

		pageStart := desc.PhysicalStart / shared.PAGE_SIZE
		refs_fill(p, max(pageStart, 1), pageStart + desc.NumberOfPages, 0)
	}


	for img in ([]elf.ElfImage{kernelImg, adamImg}) {
		refs_fill(p, img.base / shared.PAGE_SIZE, pages_needed(img.end), 1)
	}
	refs_fill(p, TRAMPOLINE_PHYS / shared.PAGE_SIZE, TRAMPOLINE_PHYS / shared.PAGE_SIZE + 1, 1)

	mmapBase := u64(uintptr(rawptr(memoryMap)))
	mmapStart := mmapBase / shared.PAGE_SIZE
	mmapEnd := pages_needed(mmapBase + memoryMapSize)
	refs_fill(p, mmapStart, mmapEnd, 1)

	for r in reserved {
		base := u64(uintptr(raw_data(r)))
		refs_fill(p, base / shared.PAGE_SIZE, pages_needed(base + u64(len(r))), 1)
	}

	paging_init(
		p,
		kernelImg,
		memoryMap,
		memoryMapSize,
		memoryMapDescSize,
		globalKernel,
		has1GBPages,
	)
	refs_fill(p, mmapStart, mmapEnd, 0)

	print.serial_writeln("pmm: loaded")

}

refs_take :: proc "contextless" (p: ^PMM, phys, size: u64) {
	first, end := refs_page_span(p, phys, size)
	for page in first ..< end {
		if intrinsics.atomic_load(&p.refs[page]) == REFS_NOT_RAM do continue
		old := intrinsics.atomic_add(&p.refs[page], 1)
		print.kassert(old >= 1 && old < REFS_NOT_RAM - 1, "refs_take: page not held or saturated")
	}
}

refs_release :: proc "contextless" (p: ^PMM, phys, size: u64) {
	first, end := refs_page_span(p, phys, size)
	for page in first ..< end {
		if intrinsics.atomic_load(&p.refs[page]) == REFS_NOT_RAM do continue
		old := intrinsics.atomic_sub(&p.refs[page], 1)
		print.kassert(old >= 1, "refs_release: page not held")
	}
}

refs_release_page :: proc "contextless" (p: ^PMM, phys: u64) -> (old: u32) {
	page := phys / shared.PAGE_SIZE
	print.kassert(phys % shared.PAGE_SIZE == 0 && page < p.totalPages)
	old = intrinsics.atomic_sub(&p.refs[page], 1)
	print.kassert(old >= 1 && old != REFS_NOT_RAM, "refs_release_page: page not held")
	return old
}

refs_page_swap :: proc "contextless" (p: ^PMM, phys: u64, old, new: u32) -> (swapped: bool) {
	page := phys / shared.PAGE_SIZE
	print.kassert(phys % shared.PAGE_SIZE == 0 && page < p.totalPages)
	print.kassert(old >= 1 && old != REFS_NOT_RAM && new == old - 1)
	_, swapped = intrinsics.atomic_compare_exchange_strong(&p.refs[page], old, new)
	return swapped
}

refs_claim :: proc "contextless" (p: ^PMM, phys, size: u64) -> (claimed: bool) {
	print.kassert(range_is_ram(p, phys, size), "refs_claim: range is not ram")
	first, end := refs_page_span(p, phys, size)
	for page in first ..< end {
		if _, ok := intrinsics.atomic_compare_exchange_strong(&p.refs[page], 0, 1); ok do continue
		for taken in first ..< page do intrinsics.atomic_store(&p.refs[taken], 0)
		return false
	}
	return true
}

refs_load :: proc "contextless" (p: ^PMM, phys: u64) -> u32 {
	page := phys / shared.PAGE_SIZE
	if page >= p.totalPages do return REFS_NOT_RAM
	return intrinsics.atomic_load(&p.refs[page])
}

range_is_ram :: proc "contextless" (p: ^PMM, phys, size: u64) -> bool {
	if size == 0 do return false
	last, overflow := intrinsics.overflow_add(phys, size - 1)
	if overflow || last / shared.PAGE_SIZE >= p.totalPages do return false
	for page in phys / shared.PAGE_SIZE ..= last / shared.PAGE_SIZE {
		if intrinsics.atomic_load(&p.refs[page]) == REFS_NOT_RAM do return false
	}
	return true
}

@(private)
refs_page_span :: proc "contextless" (p: ^PMM, phys, size: u64) -> (first, end: u64) {
	print.kassert(size > 0, "refs: empty range")
	last, overflow := intrinsics.overflow_add(phys, size)
	print.kassert(!overflow, "refs: range overflows")
	return min(phys / shared.PAGE_SIZE, p.totalPages), min(pages_needed(last), p.totalPages)
}

refs_fill :: proc "contextless" (p: ^PMM, start, end: u64, value: u32) {
	assert_contextless(start <= end && end <= p.totalPages)
	for &r in p.refs[start:end] do r = value
}

boot_alloc :: proc(p: ^PMM, bytes: u64, limitPhys := max(u64)) -> u64 {
	print.kensure(!p.bootDone, "boot_alloc: kernel allocates only while booting")
	print.kassert(bytes > 0, "boot_alloc: zero-size allocation")
	pages := pages_needed(bytes)
	limitPage := min(limitPhys / shared.PAGE_SIZE, p.totalPages)
	start := p.bootNextPage
	for start + pages <= limitPage {
		busy, isBusy := last_used(p.refs[start:start + pages])
		if isBusy {
			start += u64(busy) + 1
			continue
		}
		refs_fill(p, start, start + pages, 1)
		p.bootNextPage = start + pages
		mem.zero(phys_to_ptr(start * shared.PAGE_SIZE), int(pages * shared.PAGE_SIZE))
		return start * shared.PAGE_SIZE
	}
	return 0
}

@(private)
last_used :: proc "contextless" (refs: []u32) -> (idx: int, used: bool) {
	#reverse for r, i in refs do if r != 0 do return i, true
	return 0, false
}

pages_needed :: proc "contextless" (bytes: u64) -> u64 {
	return (bytes + shared.PAGE_SIZE - 1) / shared.PAGE_SIZE
}
addr_round_up_to_page :: proc "contextless" (addr: u64) -> u64 {
	return (addr + shared.PAGE_SIZE - 1) & ~u64(shared.PAGE_SIZE - 1)
}
addr_round_down_to_page :: proc "contextless" (addr: u64) -> u64 {
	return addr & ~u64(shared.PAGE_SIZE - 1)
}
is_good_ram :: #force_inline proc "contextless" (t: uefi.EFI_MEMORY_TYPE) -> bool {
	return(
		t != .ReservedMemoryType &&
		t != .MemoryMappedIO &&
		t != .MemoryMappedIOPortSpace &&
		t != .UnusableMemory \
	)
}

mmap_desc :: #force_inline proc(
	memoryMap: [^]uefi.EFI_MEMORY_DESCRIPTOR,
	memoryMapDescSize: u64,
	i: u64,
) -> ^uefi.EFI_MEMORY_DESCRIPTOR {
	return (^uefi.EFI_MEMORY_DESCRIPTOR)(
		uintptr(rawptr(memoryMap)) + uintptr(i * memoryMapDescSize),
	)
}
map_kernel_mmio :: proc(p: ^PMM, phys, size: u64, pageSize: lmem.PageSize) {
	LIMIT :: KERNEL_ENTRY_REGION - KERNEL_DIRECT_MAP
	print.kensure(size <= LIMIT && phys <= LIMIT - size)
	pageBytes := lmem.page_bytes(pageSize)
	for offset: u64 = 0; offset < size; offset += pageBytes {
		map_page(
			p,
			kernelPML4,
			phys + offset,
			KERNEL_DIRECT_MAP + phys + offset,
			pageSize,
			lmem.PageFlags{.Present, .Write, .NX, .PCD, .PWT} + kernelGlobalFlag,
			nil,
		)
	}
}
