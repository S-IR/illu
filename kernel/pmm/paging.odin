package pmm
import ah "../../asm_helpers"
import "../../lib/elf"
import "../../lib/lmem"
import "../../lib/shared"
import "../../uefi"
import "../print"
import "core:mem"

KERNEL_DIRECT_MAP :: u64(0xFFFF_8000_0000_0000)
KERNEL_ENTRY_REGION :: u64(0xFFFF_C000_0000_0000)
KERNEL_ENTRY_REGION_END :: KERNEL_ENTRY_REGION + (u64(1) << PT_SHIFT_PML4)
KERNEL_HALF_FIRST_PML4_INDEX :: 256
SHARED_PML4_INDEX :: KERNEL_HALF_FIRST_PML4_INDEX - 1
ENTRY_REGION_PML4_INDEX :: (KERNEL_ENTRY_REGION >> PT_SHIFT_PML4) & PT_INDEX_MASK
#assert(ENTRY_REGION_PML4_INDEX == 384)
#assert((KERNEL_DIRECT_MAP >> PT_SHIFT_PML4) & PT_INDEX_MASK == KERNEL_HALF_FIRST_PML4_INDEX)

PT_SHIFT_PML4 :: u64(39)
PT_SHIFT_PDPT :: u64(30)
PT_SHIFT_PD :: u64(21)
PT_SHIFT_PT :: u64(12)
PT_INDEX_MASK :: u64(0x1FF)
PT_ENTRIES :: 512
ENTRY_ADDR_MASK :: u64(0x000F_FFFF_FFFF_F000)
CR4_PGE :: u64(1) << 7

phys_to_ptr :: #force_inline proc "contextless" (p: ^PMM, phys: u64) -> rawptr {
	return rawptr(uintptr(phys + p.directMapBase))
}

ptr_to_phys :: #force_inline proc "contextless" (p: ^PMM, ptr: rawptr) -> u64 {
	addr := u64(uintptr(ptr))
	assert_contextless(addr >= p.directMapBase)
	return addr - p.directMapBase
}

phys_to_slice :: proc "contextless" (p: ^PMM, s: []$T) -> []T {
	return ([^]T)(phys_to_ptr(p, u64(uintptr(raw_data(s)))))[:len(s)]
}

paging_init :: proc(
	p: ^PMM,
	kernelImg: elf.ElfImage,
	memoryMap: [^]uefi.EFI_MEMORY_DESCRIPTOR,
	memoryMapSize: u64,
	memoryMapDescSize: u64,
	globalKernel: bool,
	has1GBPages: bool,
) {
	p.kernelImg = kernelImg
	p.kernelGlobalFlag = {.Global} if globalKernel else {}
	p.pages1GB = has1GBPages
	p.entryRegionNext = KERNEL_ENTRY_REGION

	enable_nxe()
	p.kernelPML4 = boot_alloc(p, limitPhys = u64(4) * u64(mem.Gigabyte))
	print.kensure(p.kernelPML4 != 0, "paging_init: no page below 4 GiB for kernel PML4")

	pml4 := ([^]u64)(phys_to_ptr(p, p.kernelPML4))
	for i in KERNEL_HALF_FIRST_PML4_INDEX ..< PT_ENTRIES {
		table := boot_alloc(p)
		print.kensure(table != 0, "paging_init: out of memory for kernel half")
		pml4[i] = table | transmute(u64)lmem.PageFlags{.Present, .Write}
	}

	directFlags := lmem.PageFlags{.Present, .Write, .NX} + p.kernelGlobalFlag
	for i in u64(0) ..< memoryMapSize / memoryMapDescSize {
		desc := mmap_desc(memoryMap, memoryMapDescSize, i)
		if !is_good_ram(desc.Type) do continue
		end := desc.PhysicalStart + desc.NumberOfPages * shared.PAGE_SIZE
		assert(end / shared.PAGE_SIZE <= p.totalPages)
		for phys := desc.PhysicalStart; phys < end; {
			size := largest_page_fitting(p, phys, end)
			map_page(
				p,
				p.kernelPML4,
				phys,
				KERNEL_DIRECT_MAP + phys,
				size,
				directFlags,
				bootstrap = true,
			)
			phys += lmem.page_bytes(size)
		}
	}

	map_kernel_image(p, p.kernelPML4, bootstrap = true)
	map_page(
		p,
		p.kernelPML4,
		TRAMPOLINE_PHYS,
		TRAMPOLINE_PHYS,
		._4KB,
		{.Present, .Write},
		bootstrap = true,
	)

	ah.write_cr3(p.kernelPML4)
	cr4 := ah.read_cr4()
	ah.write_cr4(cr4 & ~CR4_PGE)
	ah.write_cr4(cr4 | CR4_PGE)

	p.directMapBase = KERNEL_DIRECT_MAP
	p.refs = phys_to_slice(p, p.refs)
}

largest_page_fitting :: proc "contextless" (p: ^PMM, addr, end: u64) -> lmem.PageSize {
	for size in ([]lmem.PageSize{._1GB, ._2MB}) {
		if size == ._1GB && !p.pages1GB do continue
		bytes := lmem.page_bytes(size)
		if addr % bytes == 0 && end - addr >= bytes do return size
	}
	return ._4KB
}

map_kernel_image :: proc(p: ^PMM, dstPML4: u64, bootstrap := false) {
	for seg in p.kernelImg.segments {
		flags := lmem.PageFlags{.Present, .NX} + p.kernelGlobalFlag
		if .W in seg.perms do flags += {.Write}
		if .X in seg.perms do flags -= {.NX}
		for page := addr_round_down_to_page(seg.base); page < seg.end; page += shared.PAGE_SIZE {
			print.kensure(
				slot_available(p, dstPML4, page, ._4KB),
				"map_kernel_image: two segments share a page",
			)
			map_page(p, dstPML4, page, page, ._4KB, flags, bootstrap)
		}
	}
}

pml4_share_kernel_half :: proc "contextless" (p: ^PMM, dstPML4: u64, entryRegionOnly: bool) {
	src := ([^]u64)(phys_to_ptr(p, p.kernelPML4))
	dst := ([^]u64)(phys_to_ptr(p, dstPML4))
	dst[SHARED_PML4_INDEX] = src[SHARED_PML4_INDEX]
	if entryRegionOnly {
		dst[ENTRY_REGION_PML4_INDEX] = src[ENTRY_REGION_PML4_INDEX]
		return
	}
	copy(
		dst[KERNEL_HALF_FIRST_PML4_INDEX:PT_ENTRIES],
		src[KERNEL_HALF_FIRST_PML4_INDEX:PT_ENTRIES],
	)
}

entry_region_alloc :: proc(p: ^PMM, bytes: u64, guard: bool) -> u64 {
	assert(bytes > 0 && bytes % shared.PAGE_SIZE == 0)
	if guard do p.entryRegionNext += shared.PAGE_SIZE
	start := p.entryRegionNext
	p.entryRegionNext += bytes
	print.kensure(
		p.entryRegionNext <= KERNEL_ENTRY_REGION_END,
		"entry_region_alloc: region exhausted",
	)
	for offset := u64(0); offset < bytes; offset += shared.PAGE_SIZE {
		phys := boot_alloc(p)
		print.kensure(phys != 0, "entry_region_alloc: out of memory")
		map_page(
			p,
			p.kernelPML4,
			phys,
			start + offset,
			._4KB,
			{.Present, .Write, .NX} + p.kernelGlobalFlag,
			bootstrap = true,
		)
	}
	return start
}

leaf_shift :: #force_inline proc "contextless" (size: lmem.PageSize) -> u64 {
	switch size {
	case ._4KB:
		return PT_SHIFT_PT
	case ._2MB:
		return PT_SHIFT_PD
	case ._1GB:
		return PT_SHIFT_PDPT
	}
	unreachable()
}

map_page :: proc "contextless" (
	p: ^PMM,
	pml4Phys: u64,
	phys, logical: u64,
	size: lmem.PageSize,
	flags: lmem.PageFlags,
	bootstrap := false,
) {
	pageBytes := lmem.page_bytes(size)
	assert_contextless(phys % pageBytes == 0 && logical % pageBytes == 0)
	assert_contextless(.PS not_in flags)
	assert_contextless(size != ._1GB || p.pages1GB)
	lowerHalf := logical < KERNEL_DIRECT_MAP
	assert_contextless(lowerHalf || .User not_in flags)

	table := ([^]u64)(phys_to_ptr(p, pml4Phys))
	leafShift := leaf_shift(size)
	for shift := PT_SHIFT_PML4; shift > leafShift; shift -= 9 {
		table = ensure_table(
			p,
			table,
			(logical >> shift) & PT_INDEX_MASK,
			lowerHalf,
			lowerHalf || .Write in flags,
			bootstrap,
		)
	}
	idx := (logical >> leafShift) & PT_INDEX_MASK
	assert_contextless(.Present not_in transmute(lmem.PageFlags)table[idx])
	leafFlags := flags + {.Present}
	if size != ._4KB do leafFlags += {.PS}
	table[idx] = phys | transmute(u64)leafFlags
}

unmap_page :: proc "contextless" (p: ^PMM, pml4Phys, logical: u64, size: lmem.PageSize) -> bool {
	table := ([^]u64)(phys_to_ptr(p, pml4Phys))
	leafShift := leaf_shift(size)
	for shift := PT_SHIFT_PML4; shift > leafShift; shift -= 9 {
		entry := table[(logical >> shift) & PT_INDEX_MASK]
		flags := transmute(lmem.PageFlags)entry
		if .Present not_in flags || .PS in flags do return false
		table = ([^]u64)(phys_to_ptr(p, entry & ENTRY_ADDR_MASK))
	}
	idx := (logical >> leafShift) & PT_INDEX_MASK
	leaf := transmute(lmem.PageFlags)table[idx]
	if .Present not_in leaf do return false
	assert_contextless((.PS in leaf) == (size != ._4KB))
	table[idx] = 0
	return true
}

slot_available :: proc "contextless" (p: ^PMM, pml4Phys, logical: u64, size: lmem.PageSize) -> bool {
	slot := slot_entry(p, pml4Phys, logical, size)
	if slot == nil do return true
	flags := transmute(lmem.PageFlags)slot^
	if .Present not_in flags do return true
	if .PS in flags || size == ._4KB do return false
	return table_empty(p, slot^, table_level(size))
}

@(private)
slot_entry :: proc "contextless" (p: ^PMM, pml4Phys, logical: u64, size: lmem.PageSize) -> ^u64 {
	table := ([^]u64)(phys_to_ptr(p, pml4Phys))
	leafShift := leaf_shift(size)
	for shift := PT_SHIFT_PML4; shift > leafShift; shift -= 9 {
		entry := table[(logical >> shift) & PT_INDEX_MASK]
		flags := transmute(lmem.PageFlags)entry
		if .Present not_in flags do return nil
		if .PS in flags do return &table[(logical >> shift) & PT_INDEX_MASK]
		table = ([^]u64)(phys_to_ptr(p, entry & ENTRY_ADDR_MASK))
	}
	return &table[(logical >> leafShift) & PT_INDEX_MASK]
}

@(private)
table_level :: proc "contextless" (size: lmem.PageSize) -> int {
	switch size {
	case ._4KB:
		return 0
	case ._2MB:
		return 1
	case ._1GB:
		return 2
	}
	unreachable()
}

@(private)
table_empty :: proc "contextless" (p: ^PMM, entry: u64, level: int) -> bool {
	assert_contextless(level >= 1)
	table := ([^]u64)(phys_to_ptr(p, entry & ENTRY_ADDR_MASK))
	for child in table[:PT_ENTRIES] {
		flags := transmute(lmem.PageFlags)child
		if .Present not_in flags do continue
		if level == 1 || .PS in flags || !table_empty(p, child, level - 1) do return false
	}
	return true
}

ensure_table :: #force_inline proc "contextless" (
	p: ^PMM,
	parent: [^]u64,
	index: u64,
	user, write, bootstrap: bool,
) -> [^]u64 {
	assert_contextless(.PS not_in transmute(lmem.PageFlags)parent[index])
	if .Present not_in transmute(lmem.PageFlags)parent[index] {
		page := boot_alloc(p) if bootstrap else alloc_zeroed(p, shared.PAGE_SIZE)
		if page == 0 do panic_contextless("ensure_table: out of page-table memory")
		parent[index] = page | transmute(u64)lmem.PageFlags{.Present, .Write}
	}
	if user do parent[index] |= transmute(u64)lmem.PageFlags{.User}
	if write do parent[index] |= transmute(u64)lmem.PageFlags{.Write}
	return ([^]u64)(phys_to_ptr(p, parent[index] & ENTRY_ADDR_MASK))
}

boot_alloc :: proc "contextless" (
	p: ^PMM,
	bytes: u64 = shared.PAGE_SIZE,
	limitPhys := max(u64),
) -> u64 {
	assert_contextless(bytes != 0)
	assert_contextless(bytes % shared.PAGE_SIZE == 0)
	n := bytes / shared.PAGE_SIZE

	limitPage := min(limitPhys / shared.PAGE_SIZE, p.totalPages)
	runStart: u64 = p.bootAllocNextPage
	for i in p.bootAllocNextPage ..< limitPage {
		if p.refs[i] != 0 {
			runStart = i + 1
			continue
		}
		if i + 1 - runStart == n {
			refs_fill(p, runStart, runStart + n, 1)
			p.bootAllocNextPage = runStart + n
			assert_contextless(runStart != 0)
			phys := runStart * shared.PAGE_SIZE
			mem.zero(phys_to_ptr(p, phys), int(bytes))
			return phys
		}
	}
	return 0
}

enable_nxe :: proc() {
	EFER_MSR :: u32(0xC0000080)
	val := ah.rdmsr_asm(EFER_MSR)
	ah.wrmsr_asm(EFER_MSR, val | (1 << 11))
}
