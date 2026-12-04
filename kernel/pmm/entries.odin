package pmm
import "../../lib/lmem"
import "../print"

HELD_FLAGS :: lmem.PageFlags{.Write, .PWT, .PCD, .NX}
CONTRACT_RULES_MASK :: u64(0x7FFF_FFFF_FFFF_F000)
CONTRACT_RULES_SHIFT :: 9
CONTRACT_RULES_ALIGN :: 8
#assert(CONTRACT_RULES_MASK >> 63 == 0 && CONTRACT_RULES_MASK & 0xFFF == 0)

entry_phys :: #force_inline proc "contextless" (entry: u64) -> u64 {
	return entry & ENTRY_ADDR_MASK
}

entry_flags :: #force_inline proc "contextless" (entry: u64) -> lmem.PageFlags {
	return transmute(lmem.PageFlags)entry
}

entry_is_leaf :: proc "contextless" (entry: u64, level: int) -> bool {
	flags := entry_flags(entry)
	if .Present not_in flags do return entry != 0
	return level == 0 || .PS in flags
}

entry_rules :: proc "contextless" (entry: u64) -> u64 {
	if .Present in entry_flags(entry) do return 0
	return (entry & CONTRACT_RULES_MASK) >> CONTRACT_RULES_SHIFT
}

entry_present :: proc "contextless" (phys: u64, level: int, flags: lmem.PageFlags) -> u64 {
	print.kassert(phys & ~ENTRY_ADDR_MASK == 0 && phys % level_bytes(level) == 0)
	print.kassert(.Present in flags && .PS not_in flags)
	leafFlags := flags
	if level > 0 do leafFlags += {.PS}
	return phys | transmute(u64)leafFlags
}

entry_held :: proc "contextless" (flags: lmem.PageFlags) -> u64 {
	print.kassert(flags <= HELD_FLAGS)
	return transmute(u64)(flags + {.User})
}

entry_contracted :: proc "contextless" (rulesPhys: u64) -> u64 {
	print.kassert(rulesPhys != 0 && rulesPhys % CONTRACT_RULES_ALIGN == 0)
	print.kassert(rulesPhys << CONTRACT_RULES_SHIFT >> CONTRACT_RULES_SHIFT == rulesPhys)
	encoded := rulesPhys << CONTRACT_RULES_SHIFT
	print.kassert(encoded & ~CONTRACT_RULES_MASK == 0)
	return encoded | transmute(u64)lmem.PageFlags{.User}
}

Leaf :: struct {
	slot:  ^u64,
	level: int,
	base:  u64,
}

leaf_bytes :: #force_inline proc "contextless" (leaf: Leaf) -> u64 {
	return level_bytes(leaf.level)
}

leaf_find :: proc "contextless" (pml4Phys, addr: u64) -> (leaf: Leaf, found: bool) {
	print.kassert(addr < u64(SHARED_PML4_INDEX) << PT_SHIFT_PML4)
	table := ([^]u64)(phys_to_ptr(pml4Phys))
	for level := LEVEL_PML4; level >= 0; level -= 1 {
		slot := &table[level_index(addr, level)]
		if slot^ == 0 do return {}, false
		if entry_is_leaf(slot^, level) {
			return {slot = slot, level = level, base = addr & ~(level_bytes(level) - 1)}, true
		}
		table = ([^]u64)(phys_to_ptr(entry_phys(slot^)))
	}
	unreachable()
}

SlotState :: enum {
	Free,
	Occupied,
	NoTable,
}

slot_find :: proc "contextless" (
	pml4Phys, addr: u64,
	level: int,
) -> (
	slot: ^u64,
	missingTable: int,
	state: SlotState,
) {
	print.kassert(level >= 0 && level <= LEVEL_PML4)
	print.kassert(addr % level_bytes(level) == 0)
	print.kassert(addr < u64(SHARED_PML4_INDEX) << PT_SHIFT_PML4)
	table := ([^]u64)(phys_to_ptr(pml4Phys))
	for tableLevel := LEVEL_PML4; tableLevel > level; tableLevel -= 1 {
		entry := table[level_index(addr, tableLevel)]
		if entry == 0 do return nil, tableLevel - 1, .NoTable
		if entry_is_leaf(entry, tableLevel) do return nil, 0, .Occupied
		table = ([^]u64)(phys_to_ptr(entry_phys(entry)))
	}
	slot = &table[level_index(addr, level)]
	if slot^ != 0 do return slot, 0, .Occupied
	return slot, 0, .Free
}
