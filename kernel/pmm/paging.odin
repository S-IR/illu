package pmm
import ah "../../asm_helpers"
import "../../lib/elf"
import "../../lib/lmem"
import "../../lib/shared"
import "../../lib/userschedule"
import "../../uefi"
import "../print"
import "core:mem"

KERNEL_HALF_FIRST_PML4_INDEX :: 256
SHARED_PML4_INDEX :: KERNEL_HALF_FIRST_PML4_INDEX - 1

PT_SHIFT_PML4 :: u64(39)
PT_SHIFT_PDPT :: u64(30)
PT_SHIFT_PD :: u64(21)
PT_SHIFT_PT :: u64(12)
PT_INDEX_MASK :: u64(0x1FF)
PT_ENTRIES :: 512
ENTRY_ADDR_MASK :: u64(0x000F_FFFF_FFFF_F000)
ADDRESSABLE_END :: u64(1) << (PT_SHIFT_PML4 + 8)
CR4_PGE :: u64(1) << 7

paging_init :: proc(
	p: ^PMM,
	kernelImg: elf.ElfImage,
	memoryMap: [^]uefi.EFI_MEMORY_DESCRIPTOR,
	memoryMapSize: u64,
	memoryMapDescSize: u64,
	stacks: []userschedule.CpuStack,
	has1GBPages: bool,
) {
	holeStart := u64(uintptr(raw_data(stacks)))
	holeEnd := holeStart + u64(len(stacks) * size_of(userschedule.CpuStack))
	assert(holeStart < holeEnd)
	assert(holeStart % shared.PAGE_SIZE == 0)
	assert(holeEnd % shared.PAGE_SIZE == 0)

	p.kernelImg = kernelImg
	p.pages1GB = has1GBPages

	enable_nxe()
	p.kernelPML4 = boot_alloc(p, limitPhys = u64(4) * u64(mem.Gigabyte))
	print.kensure(p.kernelPML4 != 0, "paging_init: no page below 4 GiB for kernel PML4")

	map_kernel_image(p, p.kernelPML4)
	boot_map_page(p, p.kernelPML4, TRAMPOLINE_PHYS, TRAMPOLINE_PHYS, ._4KB, {.Present, .Write})
	entryCount := memoryMapSize / memoryMapDescSize
	for i in 0 ..< entryCount {
		desc := mmap_desc(memoryMap, memoryMapDescSize, i)
		if !is_good_ram(desc.Type) do continue
		assert(desc.PhysicalStart % shared.PAGE_SIZE == 0)
		addr := desc.PhysicalStart
		end := desc.PhysicalStart + desc.NumberOfPages * shared.PAGE_SIZE
		assert(end / shared.PAGE_SIZE <= p.totalPages)
		for addr < end {
			if holeStart <= addr && addr < holeEnd {
				addr = holeEnd
				continue
			}
			fillEnd := holeStart if addr < holeStart && holeStart < end else end

			size := largest_page_fitting(p, p.kernelPML4, addr, fillEnd)
			if size != ._4KB || slot_available(p.kernelPML4, addr, ._4KB) {
				boot_map_page(p, p.kernelPML4, addr, addr, size, {.Present, .Write, .NX})
			}
			addr += lmem.page_bytes(size)
		}
	}
	for &s in stacks {
		for region in ([][]byte{s.kernel[:], s.ist[:]}) {
			start := u64(uintptr(raw_data(region)))
			for page := start; page < start + u64(len(region)); page += shared.PAGE_SIZE {
				boot_map_page(p, p.kernelPML4, page, page, ._4KB, {.Present, .Write, .NX})
			}
		}
	}
	ah.write_cr3(p.kernelPML4)
	ah.write_cr4(ah.read_cr4() & ~CR4_PGE)
}

largest_page_fitting :: proc "contextless" (p: ^PMM, pml4: u64, addr, end: u64) -> lmem.PageSize {
	for size in ([]lmem.PageSize{._1GB, ._2MB}) {
		if size == ._1GB && !p.pages1GB do continue
		bytes := lmem.page_bytes(size)
		if addr % bytes == 0 && end - addr >= bytes && slot_available(pml4, addr, size) do return size
	}
	return ._4KB
}

segment_flags :: proc "contextless" (seg: elf.ElfSegment) -> lmem.PageFlags {
	flags := lmem.PageFlags{.Present, .NX}
	if .W in seg.perms do flags += {.Write}
	if .X in seg.perms do flags -= {.NX}
	return flags
}

map_kernel_image :: proc(p: ^PMM, dstPML4: u64) {
	for seg in p.kernelImg.segments {
		flags := segment_flags(seg)
		for page := addr_round_down_to_page(seg.base); page < seg.end; page += shared.PAGE_SIZE {
			print.kensure(
				slot_available(dstPML4, page, ._4KB),
				"map_kernel_image: two segments share a page",
			)
			boot_map_page(p, dstPML4, page, page, ._4KB, flags)
		}
	}
}

pml4_share_infos :: proc "contextless" (p: ^PMM, dstPML4: u64) {
	src := ([^]u64)(uintptr(p.kernelPML4))
	dst := ([^]u64)(uintptr(dstPML4))
	assert_contextless(.Present in transmute(lmem.PageFlags)src[SHARED_PML4_INDEX])
	dst[SHARED_PML4_INDEX] = src[SHARED_PML4_INDEX]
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
	tables: ^[]u64,
) -> shared.Error {
	pageBytes := lmem.page_bytes(size)
	assert_contextless(phys % pageBytes == 0 && logical % pageBytes == 0)
	assert_contextless(.PS not_in flags)
	assert_contextless(size != ._1GB || p.pages1GB)
	assert_contextless(logical < ADDRESSABLE_END)

	table := ([^]u64)(uintptr(pml4Phys))
	leafShift := leaf_shift(size)
	for shift := PT_SHIFT_PML4; shift > leafShift; shift -= 9 {
		next, err := ensure_table(table, (logical >> shift) & PT_INDEX_MASK, tables)
		if err != .None do return err
		table = next
	}
	idx := (logical >> leafShift) & PT_INDEX_MASK
	assert_contextless(.Present not_in transmute(lmem.PageFlags)table[idx])
	leafFlags := flags + {.Present}
	if size != ._4KB do leafFlags += {.PS}
	table[idx] = phys | transmute(u64)leafFlags
	return .None
}

boot_map_page :: proc(
	p: ^PMM,
	pml4Phys: u64,
	phys, logical: u64,
	size: lmem.PageSize,
	flags: lmem.PageFlags,
) {
	MAX_MISSING_TABLES :: 3
	storage: [1]u64
	tables: []u64
	for _ in 0 ..= MAX_MISSING_TABLES {
		err := map_page(p, pml4Phys, phys, logical, size, flags, &tables)
		assert(len(tables) == 0)
		if err == .None do return
		assert(err == .NoTablePage)
		storage[0] = boot_alloc(p)
		print.kensure(storage[0] != 0, "boot_map_page: out of page-table memory")
		tables = storage[:]
	}
	unreachable()
}

unmap_page :: proc "contextless" (pml4Phys, logical: u64, size: lmem.PageSize) -> bool {
	table := ([^]u64)(uintptr(pml4Phys))
	leafShift := leaf_shift(size)
	for shift := PT_SHIFT_PML4; shift > leafShift; shift -= 9 {
		entry := table[(logical >> shift) & PT_INDEX_MASK]
		flags := transmute(lmem.PageFlags)entry
		if .Present not_in flags || .PS in flags do return false
		table = ([^]u64)(uintptr(entry & ENTRY_ADDR_MASK))
	}
	idx := (logical >> leafShift) & PT_INDEX_MASK
	leaf := transmute(lmem.PageFlags)table[idx]
	if .Present not_in leaf do return false
	assert_contextless((.PS in leaf) == (size != ._4KB))
	table[idx] = 0
	return true
}

slot_available :: proc "contextless" (pml4Phys, logical: u64, size: lmem.PageSize) -> bool {
	slot := slot_entry(pml4Phys, logical, size)
	return slot == nil || .Present not_in transmute(lmem.PageFlags)slot^
}

NO_PREVIOUS_PAGE :: max(u64)
page_tables_needed :: proc "contextless" (
	pml4Phys, logical, previous: u64,
	size: lmem.PageSize,
) -> (
	needed: u64,
) {
	assert_contextless(logical < ADDRESSABLE_END)
	table := ([^]u64)(uintptr(pml4Phys))
	present := pml4Phys != 0
	leafShift := leaf_shift(size)
	for shift := PT_SHIFT_PML4; shift > leafShift; shift -= 9 {
		if present {
			entry := table[(logical >> shift) & PT_INDEX_MASK]
			flags := transmute(lmem.PageFlags)entry
			assert_contextless(.PS not_in flags)
			present = .Present in flags
			table = ([^]u64)(uintptr(entry & ENTRY_ADDR_MASK))
		}
		if !present && logical >> shift != previous >> shift do needed += 1
	}
	return needed
}

ALL_FLAGS :: lmem.PageFlags{.Present, .Write, .User, .PWT, .PCD, .PS, .Global, .NX}
Leaf :: struct {
	phys, bytes: u64,
	flags:       lmem.PageFlags,
}
leaf_find :: proc "contextless" (pml4Phys, logical: u64) -> (leaf: Leaf, found: bool) {
	assert_contextless(logical < ADDRESSABLE_END)
	table := ([^]u64)(uintptr(pml4Phys))
	for shift := PT_SHIFT_PML4; shift >= PT_SHIFT_PT; shift -= 9 {
		entry := table[(logical >> shift) & PT_INDEX_MASK]
		flags := transmute(lmem.PageFlags)entry
		if .Present not_in flags do return {}, false
		if .PS in flags || shift == PT_SHIFT_PT {
			bytes := u64(1) << shift
			return {entry & ENTRY_ADDR_MASK & ~(bytes - 1), bytes, flags & ALL_FLAGS}, true
		}
		table = ([^]u64)(uintptr(entry & ENTRY_ADDR_MASK))
	}
	unreachable()
}

@(private)
slot_entry :: proc "contextless" (pml4Phys, logical: u64, size: lmem.PageSize) -> ^u64 {
	table := ([^]u64)(uintptr(pml4Phys))
	leafShift := leaf_shift(size)
	for shift := PT_SHIFT_PML4; shift > leafShift; shift -= 9 {
		entry := table[(logical >> shift) & PT_INDEX_MASK]
		flags := transmute(lmem.PageFlags)entry
		if .Present not_in flags do return nil
		if .PS in flags do return &table[(logical >> shift) & PT_INDEX_MASK]
		table = ([^]u64)(uintptr(entry & ENTRY_ADDR_MASK))
	}
	return &table[(logical >> leafShift) & PT_INDEX_MASK]
}

ensure_table :: #force_inline proc "contextless" (
	parent: [^]u64,
	index: u64,
	tables: ^[]u64,
) -> ([^]u64, shared.Error) {
	assert_contextless(index < PT_ENTRIES)
	assert_contextless(.PS not_in transmute(lmem.PageFlags)parent[index])
	if .Present not_in transmute(lmem.PageFlags)parent[index] {
		if len(tables^) == 0 do return nil, .NoTablePage
		page := tables[0]
		tables^ = tables[1:]
		assert_contextless(page != 0 && page % shared.PAGE_SIZE == 0)
		mem.zero(rawptr(uintptr(page)), shared.PAGE_SIZE)
		parent[index] = page | transmute(u64)lmem.PageFlags{.Present, .Write, .User}
	}
	return ([^]u64)(uintptr(parent[index] & ENTRY_ADDR_MASK)), .None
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
			mem.zero(rawptr(uintptr(phys)), int(bytes))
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
