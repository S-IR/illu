package pmm
import ah "../../asm_helpers"
import "../../lib/elf"
import "../../lib/lmem"
import "../../lib/shared"
import "../../lib/spinlock"
import "../../uefi"
import "../print"
import "core:mem"
import "core:slice"
PMM :: struct #all_or_none {
	refs:               []u32,
	totalPages:         u64,
	earlyAllocNextPage: u64,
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
	haveConventional := false
	trampolineUsable := false
	for i in 0 ..< entryCount {
		desc := mmap_desc(memoryMap, memoryMapDescSize, i)
		end := desc.PhysicalStart + desc.NumberOfPages * shared.PAGE_SIZE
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

	paging_init(p, kernelImg, memoryMap, memoryMapSize, memoryMapDescSize, globalKernel, has1GBPages)
	refs_fill(p, mmapStart, mmapEnd, 0)

	print.serial_writeln("pmm: loaded")

}

refs_fill :: proc "contextless" (p: ^PMM, start, end: u64, value: u32) {
	print.kassert(start <= end && end <= p.totalPages, "refs_fill: range beyond refs")
	for &r in p.refs[start:end] do r = value
}

pages_needed :: proc "contextless" (bytes: u64) -> u64 {
	return (bytes + shared.PAGE_SIZE - 1) / shared.PAGE_SIZE
}
addr_round_up_to_page :: proc(addr: u64) -> u64 {
	return (addr + shared.PAGE_SIZE - 1) & ~u64(shared.PAGE_SIZE - 1)
}
addr_round_down_to_page :: proc(addr: u64) -> u64 {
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
		print.kassert(slot_available(kernelPML4, KERNEL_DIRECT_MAP + phys + offset, pageSize))
		map_page(
			p,
			kernelPML4,
			phys + offset,
			KERNEL_DIRECT_MAP + phys + offset,
			pageSize,
			lmem.PageFlags{.Present, .Write, .NX, .PCD, .PWT} + kernelGlobalFlag,
			bootstrap = true,
		)
	}
}
