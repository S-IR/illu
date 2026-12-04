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
PT_SHIFT_PT :: u64(12)
PT_INDEX_MASK :: u64(0x1FF)
PT_ENTRIES :: 512
LEVEL_PML4 :: 3
ENTRY_ADDR_MASK :: u64(0x000F_FFFF_FFFF_F000)
CR4_PGE :: u64(1) << 7

@(export, link_name = "kernelPML4")
kernelPML4: u64

kernelImgGlobal: elf.ElfImage
kernelGlobalFlag: lmem.PageFlags
pages1GB: bool
entryRegionNext: u64 = KERNEL_ENTRY_REGION

when ODIN_TEST {
	@(thread_local)
	directMapBase: u64
} else {
	directMapBase: u64
}

phys_to_ptr :: #force_inline proc "contextless" (phys: u64) -> rawptr {
	return rawptr(uintptr(phys + directMapBase))
}

ptr_to_phys :: #force_inline proc "contextless" (p: rawptr) -> u64 {
	addr := u64(uintptr(p))
	print.kassert(addr >= directMapBase)
	return addr - directMapBase
}

phys_to_slice :: proc "contextless" (s: []$T) -> []T {
	return ([^]T)(phys_to_ptr(u64(uintptr(raw_data(s)))))[:len(s)]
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
	kernelImgGlobal = kernelImg
	kernelGlobalFlag = {.Global} if globalKernel else {}
	pages1GB = has1GBPages
	print.kensure(p.totalPages * shared.PAGE_SIZE <= KERNEL_ENTRY_REGION - KERNEL_DIRECT_MAP, "paging_init: ram larger than the direct map")

	enable_nxe()
	kernelPML4 = boot_alloc(p, shared.PAGE_SIZE, u64(4) * u64(mem.Gigabyte))
	print.kensure(kernelPML4 != 0, "paging_init: no page below 4 GiB for kernel PML4")

	pml4 := ([^]u64)(phys_to_ptr(kernelPML4))
	for i in KERNEL_HALF_FIRST_PML4_INDEX ..< PT_ENTRIES {
		table := boot_alloc(p, shared.PAGE_SIZE)
		print.kensure(table != 0, "paging_init: out of memory for kernel half")
		pml4[i] = table | transmute(u64)lmem.PageFlags{.Present, .Write}
	}

	directFlags := lmem.PageFlags{.Present, .Write, .NX} + kernelGlobalFlag
	for i in u64(0) ..< memoryMapSize / memoryMapDescSize {
		desc := mmap_desc(memoryMap, memoryMapDescSize, i)
		if !is_good_ram(desc.Type) do continue
		end := desc.PhysicalStart + desc.NumberOfPages * shared.PAGE_SIZE
		print.kassert(end / shared.PAGE_SIZE <= p.totalPages)
		for phys := desc.PhysicalStart; phys < end; {
			size := largest_page_fitting(phys, end)
			map_page(p, kernelPML4, phys, KERNEL_DIRECT_MAP + phys, size, directFlags, nil)
			phys += lmem.page_bytes(size)
		}
	}

	map_kernel_image(p, kernelPML4, nil)
	map_page(p, kernelPML4, TRAMPOLINE_PHYS, TRAMPOLINE_PHYS, ._4KB, {.Present, .Write}, nil)

	ah.write_cr3(kernelPML4)
	cr4 := ah.read_cr4()
	ah.write_cr4(cr4 & ~CR4_PGE)
	ah.write_cr4(cr4 | CR4_PGE)

	directMapBase = KERNEL_DIRECT_MAP
	p.refs = phys_to_slice(p.refs)
}

largest_page_fitting :: proc "contextless" (addr, end: u64) -> lmem.PageSize {
	for size in ([]lmem.PageSize{._1GB, ._2MB}) {
		if size == ._1GB && !pages1GB do continue
		bytes := lmem.page_bytes(size)
		if addr % bytes == 0 && end - addr >= bytes do return size
	}
	return ._4KB
}

map_kernel_image :: proc(p: ^PMM, dstPML4: u64, tables: ^TablePages) {
	for seg in kernelImgGlobal.segments {
		flags := lmem.PageFlags{.Present, .NX} + kernelGlobalFlag
		if .W in seg.perms do flags += {.Write}
		if .X in seg.perms do flags -= {.NX}
		for page := addr_round_down_to_page(seg.base); page < seg.end; page += shared.PAGE_SIZE {
			map_page(p, dstPML4, page, page, ._4KB, flags, tables)
		}
	}
}

kernel_image_table_pages :: proc "contextless" () -> (count: u64) {
	last := [LEVEL_PML4]u64{max(u64), max(u64), max(u64)}
	prevEnd: u64
	for seg in kernelImgGlobal.segments {
		print.kassert(seg.base >= prevEnd, "kernel image segments not ascending")
		prevEnd = seg.end
		for page := addr_round_down_to_page(seg.base); page < seg.end; page += shared.PAGE_SIZE {
			for &block, tableLevel in last {
				if page >> level_shift(tableLevel + 1) == block do continue
				block = page >> level_shift(tableLevel + 1)
				count += 1
			}
		}
	}
	return count
}

pml4_share_kernel_half :: proc "contextless" (dstPML4: u64, entryRegionOnly: bool) {
	src := ([^]u64)(phys_to_ptr(kernelPML4))
	dst := ([^]u64)(phys_to_ptr(dstPML4))
	dst[SHARED_PML4_INDEX] = src[SHARED_PML4_INDEX]
	if entryRegionOnly {
		dst[ENTRY_REGION_PML4_INDEX] = src[ENTRY_REGION_PML4_INDEX]
		return
	}
	copy(dst[KERNEL_HALF_FIRST_PML4_INDEX:PT_ENTRIES], src[KERNEL_HALF_FIRST_PML4_INDEX:PT_ENTRIES])
}

entry_region_alloc :: proc(p: ^PMM, bytes: u64, guard: bool) -> u64 {
	print.kassert(bytes > 0 && bytes % shared.PAGE_SIZE == 0)
	if guard do entryRegionNext += shared.PAGE_SIZE
	start := entryRegionNext
	entryRegionNext += bytes
	print.kensure(entryRegionNext <= KERNEL_ENTRY_REGION_END, "entry_region_alloc: region exhausted")
	for offset := u64(0); offset < bytes; offset += shared.PAGE_SIZE {
		phys := boot_alloc(p, shared.PAGE_SIZE)
		print.kensure(phys != 0, "entry_region_alloc: out of memory")
		map_page(p, kernelPML4, phys, start + offset, ._4KB, {.Present, .Write, .NX} + kernelGlobalFlag, nil)
	}
	return start
}

level_shift :: #force_inline proc "contextless" (level: int) -> u64 {
	print.kassert(level >= 0 && level <= LEVEL_PML4)
	return PT_SHIFT_PT + 9 * u64(level)
}

level_bytes :: #force_inline proc "contextless" (level: int) -> u64 {
	return u64(1) << level_shift(level)
}

level_index :: #force_inline proc "contextless" (addr: u64, level: int) -> u64 {
	return (addr >> level_shift(level)) & PT_INDEX_MASK
}

page_size_level :: proc "contextless" (size: lmem.PageSize) -> int {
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

TablePages :: struct {
	next, end: u64,
}

@(private)
table_page_take :: proc(p: ^PMM, tables: ^TablePages) -> u64 {
	if tables == nil {
		page := boot_alloc(p, shared.PAGE_SIZE)
		print.kensure(page != 0, "table_page_take: out of boot memory")
		return page
	}
	print.kensure(tables.next < tables.end, "table_page_take: table pages exhausted")
	page := tables.next
	tables.next += shared.PAGE_SIZE
	return page
}

map_page :: proc(
	p: ^PMM,
	pml4Phys: u64,
	phys, logical: u64,
	size: lmem.PageSize,
	flags: lmem.PageFlags,
	tables: ^TablePages,
) {
	level := page_size_level(size)
	print.kassert(phys % level_bytes(level) == 0 && logical % level_bytes(level) == 0)
	print.kassert(.PS not_in flags && .Present in flags)
	print.kassert(size != ._1GB || pages1GB)
	print.kassert(logical < KERNEL_DIRECT_MAP || .User not_in flags)
	map_entry(p, pml4Phys, logical, level, entry_present(phys, level, flags), tables)
}

map_entry :: proc(p: ^PMM, pml4Phys, logical: u64, level: int, entry: u64, tables: ^TablePages) {
	print.kassert(entry != 0)
	lowerHalf := logical < KERNEL_DIRECT_MAP
	table := ([^]u64)(phys_to_ptr(pml4Phys))
	for tableLevel := LEVEL_PML4; tableLevel > level; tableLevel -= 1 {
		slot := &table[level_index(logical, tableLevel)]
		if slot^ == 0 do slot^ = table_entry(table_page_take(p, tables), lowerHalf)
		print.kassert(!entry_is_leaf(slot^, tableLevel), "map_entry: slot covered by a larger entry")
		table = ([^]u64)(phys_to_ptr(entry_phys(slot^)))
	}
	slot := &table[level_index(logical, level)]
	print.kassert(slot^ == 0, "map_entry: slot already used")
	slot^ = entry
}

table_entry :: proc "contextless" (tablePhys: u64, user: bool) -> u64 {
	print.kassert(tablePhys != 0 && tablePhys % shared.PAGE_SIZE == 0)
	flags := lmem.PageFlags{.Present, .Write}
	if user do flags += {.User}
	return tablePhys | transmute(u64)flags
}

enable_nxe :: proc() {
	EFER_MSR :: u32(0xC0000080)
	val := ah.rdmsr_asm(EFER_MSR)
	ah.wrmsr_asm(EFER_MSR, val | (1 << 11))
}
