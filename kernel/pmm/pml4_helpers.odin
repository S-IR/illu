package pmm

import "../../lib/lmem"
import "../../lib/shared"

pml4_destroy :: proc(p: ^PMM, pml4Phys: u64) {
	assert(pml4Phys != 0)
	assert(pml4Phys % shared.PAGE_SIZE == 0)
	assert(pml4Phys != p.kernelPML4)

	pml4 := ([^]u64)(uintptr(pml4Phys))
	for entry in pml4[:SHARED_PML4_INDEX] {
		if .Present not_in transmute(lmem.PageFlags)entry do continue
		assert(.PS not_in transmute(lmem.PageFlags)entry, "pml4_destroy: invalid PML4 large page")
		destroy_table(p, entry, 3)
	}
	refs_remove(p, pml4Phys, shared.PAGE_SIZE)
}

@(private)
destroy_table :: proc(p: ^PMM, entry: u64, level: int) {
	assert(level >= 1 && level <= 3)
	tablePhys := entry & ENTRY_ADDR_MASK
	assert(tablePhys != 0)
	leafBytes := u64(shared.PAGE_SIZE) << (9 * u64(level - 1))
	table := ([^]u64)(uintptr(tablePhys))
	for child in table[:PT_ENTRIES] {
		flags := transmute(lmem.PageFlags)child
		if .Present not_in flags do continue
		if level == 1 || .PS in flags {
			refs_remove(p, child & ENTRY_ADDR_MASK & ~(leafBytes - 1), leafBytes)
		} else {
			destroy_table(p, child, level - 1)
		}
	}
	refs_remove(p, tablePhys, shared.PAGE_SIZE)
}
