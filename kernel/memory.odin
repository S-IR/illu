package kernel
import ah "../asm_helpers"
import "../lib/lmem"
import "../lib/shared"
import "../lib/syscalls"
import "../lib/userschedule"
import "base:intrinsics"
import "core:mem"
import "pmm"
import "print"

USER_ADDR_END :: userschedule.SHARED_REGION_BASE
#assert(USER_ADDR_END == u64(pmm.SHARED_PML4_INDEX) << pmm.PT_SHIFT_PML4)
SHARE_FLAGS :: lmem.PageFlags{.Present, .Write, .NX, .PWT, .PCD}
CLAIM_FLAGS :: lmem.PageFlags{.Present, .Write, .NX}
CACHE_FLAGS :: lmem.PageFlags{.PWT, .PCD}

PhysRange :: struct {
	phys, size: u64,
}

HoldNeed :: enum {
	Write,
	Mapped,
	Ram,
}
HoldNeeds :: bit_set[HoldNeed]

user_range_end :: proc "contextless" (addr, size: u64) -> (end: u64, ok: bool) {
	if size == 0 do return 0, false
	overflow: bool
	end, overflow = intrinsics.overflow_add(addr, size)
	return end, !overflow && end <= USER_ADDR_END
}

ranges_overlap :: proc "contextless" (a, b: PhysRange) -> bool {
	return a.phys < b.phys + b.size && b.phys < a.phys + a.size
}

range_contains :: proc "contextless" (r: PhysRange, addr: u64) -> bool {
	return addr >= r.phys && addr - r.phys < r.size
}

page_size_usable :: proc "contextless" (size: lmem.PageSize) -> bool {
	switch size {
	case ._4KB, ._2MB:
		return true
	case ._1GB:
		return pmm.pages1GB
	}
	return false
}

leaf_holds :: proc "contextless" (leaf: pmm.Leaf, need: HoldNeeds) -> bool {
	entry := leaf.slot^
	flags := pmm.entry_flags(entry)
	if .User not_in flags do return false
	if .Present in flags {
		if pmm.entry_phys(entry) != leaf.base do return false
	} else if pmm.entry_object(entry) != 0 {
		return false
	}
	if .Write in need && .Write not_in flags do return false
	if .Mapped in need && .Present not_in flags do return false
	return true
}

range_held_NO_LOCK :: proc "contextless" (
	domain: ^ProtectionDomain,
	addr, size: u64,
	need: HoldNeeds,
) -> bool {
	end, ok := user_range_end(addr, size)
	if !ok do return false
	for at := addr; at < end; {
		leaf, found := pmm.leaf_find(domain.pml4, at)
		if !found || !leaf_holds(leaf, need) do return false
		at = leaf.base + pmm.leaf_bytes(leaf)
	}
	return .Ram not_in need || pmm.range_is_ram(&kernelState.pmm, addr, size)
}

user_copy_in_NO_LOCK :: proc "contextless" (domain: ^ProtectionDomain, dst: []$T, src: u64) -> bool {
	bytes := u64(len(dst) * size_of(T))
	if !range_held_NO_LOCK(domain, src, bytes, {.Mapped, .Ram}) do return false
	mem.copy(raw_data(dst), pmm.phys_to_ptr(src), int(bytes))
	return true
}

user_copy_in :: proc "contextless" (domain: ^ProtectionDomain, dst: []$T, src: u64) -> bool {
	domain_read_lock(domain)
	return user_copy_in_NO_LOCK(domain, dst, src)
}

user_copy_out_NO_LOCK :: proc "contextless" (domain: ^ProtectionDomain, dst: u64, src: []$T) -> bool {
	bytes := u64(len(src) * size_of(T))
	if !range_held_NO_LOCK(domain, dst, bytes, {.Write, .Mapped, .Ram}) do return false
	mem.copy(pmm.phys_to_ptr(dst), raw_data(src), int(bytes))
	return true
}

user_copy_out :: proc "contextless" (domain: ^ProtectionDomain, dst: u64, src: []$T) -> bool {
	domain_read_lock(domain)
	return user_copy_out_NO_LOCK(domain, dst, src)
}

zero_phys :: proc "contextless" (phys, size: u64) {
	NON_TEMPORAL_ZERO_MIN :: 256 * mem.Kilobyte
	if size >= NON_TEMPORAL_ZERO_MIN {
		ah.zero_nontemporal(pmm.phys_to_ptr(phys), size)
		return
	}
	mem.zero(pmm.phys_to_ptr(phys), int(size))
}

kernel_take_check_NO_LOCK :: proc "contextless" (caller: ^ProtectionDomain, phys, size: u64) -> shared.Error {
	if phys % shared.PAGE_SIZE != 0 || size % shared.PAGE_SIZE != 0 do return .InvalidRegion
	end, ok := user_range_end(phys, size)
	if !ok do return .InvalidRegion
	if !pmm.range_is_ram(&kernelState.pmm, phys, size) do return .NotRam
	for page := phys; page < end; page += shared.PAGE_SIZE {
		leaf, found := pmm.leaf_find(caller.pml4, page)
		if !found || leaf.level != 0 || !leaf_holds(leaf, {.Write}) do return .NotOwned
		if .Present in pmm.entry_flags(leaf.slot^) do return .AddressInUse
		if pmm.refs_load(&kernelState.pmm, page) != 1 do return .Busy
	}
	return .None
}

kernel_give_NO_LOCK :: proc "contextless" (caller: ^ProtectionDomain, phys, size: u64) {
	print.kassert(kernel_take_check_NO_LOCK(caller, phys, size) == .None)
	for page := phys; page < phys + size; page += shared.PAGE_SIZE {
		leaf, found := pmm.leaf_find(caller.pml4, page)
		print.kassert(found && leaf.level == 0)
		leaf.slot^ = 0
	}
}

kernel_release :: proc "contextless" (r: PhysRange) {
	pmm.refs_release(&kernelState.pmm, r.phys, r.size)
}

missing_table_info :: proc "contextless" (addr: u64, tableLevel: int) -> u64 {
	covers := syscalls.table_covers(tableLevel)
	return syscalls.missing_table_encode(addr & ~(covers - 1), tableLevel)
}

slots_free_NO_LOCK :: proc "contextless" (
	domain: ^ProtectionDomain,
	addr, size: u64,
	level: int,
) -> (
	info: u64,
	err: shared.Error,
) {
	bytes := pmm.level_bytes(level)
	for at := addr; at < addr + size; at += bytes {
		_, missing, state := pmm.slot_find(domain.pml4, at, level)
		switch state {
		case .Free:
		case .Occupied:
			return 0, .AddressInUse
		case .NoTable:
			return missing_table_info(at, missing), .NoTable
		}
	}
	return 0, .None
}

entries_write_NO_LOCK :: proc "contextless" (domain, source: ^ProtectionDomain, r: syscalls.MemRegion) {
	level := pmm.page_size_level(r.pageSize)
	bytes := pmm.level_bytes(level)
	print.kassert(r.flags <= SHARE_FLAGS)
	for offset := u64(0); offset < r.size; offset += bytes {
		slot, _, state := pmm.slot_find(domain.pml4, r.logical + offset, level)
		print.kassert(state == .Free)
		if .Present in r.flags {
			slot^ = pmm.entry_present(r.phys + offset, level, r.flags + {.User})
			continue
		}
		slot^ = pmm.entry_held(r.flags)
		if source == nil do continue
		sourceLeaf, found := pmm.leaf_find(source.pml4, r.phys + offset)
		print.kassert(found)
		if object := pmm.entry_object(sourceLeaf.slot^); object != 0 {
			print.kassert(level == 0 && sourceLeaf.level == 0)
			slot^ = sourceLeaf.slot^
			object_ref(object, 1)
		}
	}
}

regions_disjoint :: proc "contextless" (regions: []syscalls.MemRegion, op: syscalls.MemRegionOp) -> bool {
	for a, i in regions do for b in regions[i + 1:] {
		if ranges_overlap({a.logical, a.size}, {b.logical, b.size}) do return false
		if op == .LinkTable && a.phys == b.phys do return false
	}
	return true
}

pages_region_valid :: proc "contextless" (r: syscalls.MemRegion) -> bool {
	if !page_size_usable(r.pageSize) do return false
	bytes := lmem.page_bytes(r.pageSize)
	if r.size == 0 || r.size % bytes != 0 || r.phys % bytes != 0 || r.logical % bytes != 0 do return false
	_, physOk := user_range_end(r.phys, r.size)
	_, logicalOk := user_range_end(r.logical, r.size)
	return physOk && logicalOk
}

share_region_valid :: proc "contextless" (r: syscalls.MemRegion) -> bool {
	if !pages_region_valid(r) || r.flags - SHARE_FLAGS != {} do return false
	if .Present not_in r.flags do return r.logical == r.phys
	return r.phys + r.size <= kernelState.fakeStart
}

share_source_held_NO_LOCK :: proc "contextless" (caller: ^ProtectionDomain, r: syscalls.MemRegion) -> bool {
	end := r.phys + r.size
	for at := r.phys; at < end; {
		leaf, found := pmm.leaf_find(caller.pml4, at)
		if !found do return false
		if object := pmm.entry_object(leaf.slot^); object != 0 {
			if object_at(object).kind == .Contract do return false
			if .Present in r.flags || .Write in r.flags || r.pageSize != ._4KB do return false
			at += shared.PAGE_SIZE
			continue
		}
		if !leaf_holds(leaf, {}) do return false
		flags := pmm.entry_flags(leaf.slot^)
		if .Write in r.flags && .Write not_in flags do return false
		if .NX in flags && .NX not_in r.flags do return false
		if flags & CACHE_FLAGS != r.flags & CACHE_FLAGS do return false
		at = leaf.base + pmm.leaf_bytes(leaf)
	}
	return true
}

edit_share_NO_LOCK :: proc "contextless" (
	caller, target: ^ProtectionDomain,
	regions: []syscalls.MemRegion,
) -> (
	info: u64,
	err: shared.Error,
) {
	for r in regions do if !share_region_valid(r) do return 0, .InvalidRegion
	if !regions_disjoint(regions, .Share) do return 0, .InvalidRegion
	for r in regions {
		if !share_source_held_NO_LOCK(caller, r) do return 0, .NotOwned
		info, err = slots_free_NO_LOCK(target, r.logical, r.size, pmm.page_size_level(r.pageSize))
		if err != .None do return info, err
	}
	for r in regions {
		entries_write_NO_LOCK(target, caller, r)
		pmm.refs_take(&kernelState.pmm, r.phys, r.size)
	}
	return 0, .None
}

claim_region_valid :: proc "contextless" (r: syscalls.MemRegion) -> bool {
	if !pages_region_valid(r) || r.flags - CLAIM_FLAGS != {} || r.logical != r.phys do return false
	return pmm.range_is_ram(&kernelState.pmm, r.phys, r.size)
}

edit_claim_NO_LOCK :: proc "contextless" (
	target: ^ProtectionDomain,
	regions: []syscalls.MemRegion,
) -> (
	info: u64,
	err: shared.Error,
) {
	for r in regions do if !claim_region_valid(r) do return 0, .InvalidRegion
	if !regions_disjoint(regions, .Claim) do return 0, .InvalidRegion
	for r in regions {
		info, err = slots_free_NO_LOCK(target, r.logical, r.size, pmm.page_size_level(r.pageSize))
		if err != .None do return info, err
	}
	for r, i in regions {
		if pmm.refs_claim(&kernelState.pmm, r.phys, r.size) do continue
		for taken in regions[:i] do pmm.refs_release(&kernelState.pmm, taken.phys, taken.size)
		return 0, .Taken
	}
	for r in regions {
		zero_phys(r.phys, r.size)
		entries_write_NO_LOCK(target, nil, r)
	}
	return 0, .None
}

link_region_level :: proc "contextless" (r: syscalls.MemRegion) -> (tableLevel: int, ok: bool) {
	if r.pageSize != ._4KB || r.flags != {} || r.phys % shared.PAGE_SIZE != 0 do return 0, false
	if _, inRange := user_range_end(r.logical, r.size); !inRange do return 0, false
	for level in 0 ..= syscalls.TABLE_LEVEL_MAX {
		if r.size == syscalls.table_covers(level) && r.logical % r.size == 0 do return level, true
	}
	return 0, false
}

edit_link_NO_LOCK :: proc "contextless" (
	caller, target: ^ProtectionDomain,
	regions: []syscalls.MemRegion,
) -> (
	info: u64,
	err: shared.Error,
) {
	for r in regions do if _, ok := link_region_level(r); !ok do return 0, .InvalidRegion
	if !regions_disjoint(regions, .LinkTable) do return 0, .InvalidRegion
	for r in regions {
		tableLevel, _ := link_region_level(r)
		slot, missing, state := pmm.slot_find(target.pml4, r.logical, tableLevel + 1)
		switch state {
		case .Free:
		case .Occupied:
			if slot == nil || !entry_splittable(slot^) do return 0, .AddressInUse
		case .NoTable:
			return missing_table_info(r.logical, missing), .NoTable
		}
		kernel_take_check_NO_LOCK(caller, r.phys, shared.PAGE_SIZE) or_return
	}
	for r in regions {
		tableLevel, _ := link_region_level(r)
		slot, _, state := pmm.slot_find(target.pml4, r.logical, tableLevel + 1)
		print.kassert(state == .Free || (state == .Occupied && entry_splittable(slot^)))
		kernel_give_NO_LOCK(caller, r.phys, shared.PAGE_SIZE)
		children := ([^]u64)(pmm.phys_to_ptr(r.phys))[:pmm.PT_ENTRIES]
		for &child in children do child = slot^
		slot^ = pmm.table_entry(r.phys, true)
	}
	return 0, .None
}

entry_splittable :: proc "contextless" (entry: u64) -> bool {
	flags := pmm.entry_flags(entry)
	return entry != 0 && .Present not_in flags && .User in flags && pmm.entry_object(entry) == 0
}

ReleasedRange :: struct {
	phys, size:          u64,
	object, objectCount: u64,
}

released_append :: proc "contextless" (released: []ReleasedRange, count: int, r: ReleasedRange) -> (newCount: int, ok: bool) {
	print.kassert((r.object == 0) == (r.objectCount == 0))
	if count > 0 {
		last := &released[count - 1]
		if last.object == r.object && last.phys + last.size == r.phys {
			last.size += r.size
			last.objectCount += r.objectCount
			return count, true
		}
	}
	if count == len(released) do return count, false
	released[count] = r
	return count + 1, true
}

released_free :: proc(released: []ReleasedRange, dead: ^^ProtectionDomain) {
	for r in released {
		pmm.refs_release(&kernelState.pmm, r.phys, r.size)
		if r.object != 0 do object_unref(r.object, r.objectCount, dead)
	}
}

edit_delete_NO_LOCK :: proc "contextless" (
	target: ^ProtectionDomain,
	regions: []syscalls.MemRegion,
	released: []ReleasedRange,
) -> (
	releasedCount: int,
	tlbGen: u64,
	err: shared.Error,
) {
	for r in regions {
		if r.logical % shared.PAGE_SIZE != 0 || r.size % shared.PAGE_SIZE != 0 do return 0, 0, .InvalidRegion
		if _, ok := user_range_end(r.logical, r.size); !ok do return 0, 0, .InvalidRegion
	}
	if !regions_disjoint(regions, .Delete) do return 0, 0, .InvalidRegion

	count := 0
	for r in regions {
		end := r.logical + r.size
		for at := r.logical; at < end; {
			leaf, found := pmm.leaf_find(target.pml4, at)
			if !found do return 0, 0, .NotFound
			flags := pmm.entry_flags(leaf.slot^)
			bytes := pmm.leaf_bytes(leaf)
			if leaf.base != at || at + bytes > end || .User not_in flags do return 0, 0, .InvalidRegion
			phys := pmm.entry_phys(leaf.slot^) if .Present in flags else leaf.base
			object := pmm.entry_object(leaf.slot^)
			ok: bool
			count, ok = released_append(released, count, {phys, bytes, object, 1 if object != 0 else 0})
			if !ok do return 0, 0, .InvalidRegion
			at += bytes
		}
	}

	mapped := false
	for r in regions {
		end := r.logical + r.size
		for at := r.logical; at < end; {
			leaf, found := pmm.leaf_find(target.pml4, at)
			print.kassert(found)
			if .Present in pmm.entry_flags(leaf.slot^) do mapped = true
			leaf.slot^ = 0
			at += pmm.leaf_bytes(leaf)
		}
	}
	if mapped do tlbGen = domain_tlb_invalidate(target)
	return count, tlbGen, .None
}

domain_memory_release :: proc(domain: ^ProtectionDomain, dead: ^^ProtectionDomain) {
	pml4 := ([^]u64)(pmm.phys_to_ptr(domain.pml4))
	for entry, idx in pml4[:pmm.SHARED_PML4_INDEX] {
		entry_release(domain, entry, pmm.LEVEL_PML4, u64(idx) << pmm.PT_SHIFT_PML4, dead)
	}
}

@(private = "file")
entry_release :: proc(domain: ^ProtectionDomain, entry: u64, level: int, base: u64, dead: ^^ProtectionDomain) {
	if entry == 0 do return
	flags := pmm.entry_flags(entry)
	if pmm.entry_is_leaf(entry, level) {
		if .User not_in flags do return
		bytes := pmm.level_bytes(level)
		if .Present in flags {
			pmm.refs_release(&kernelState.pmm, pmm.entry_phys(entry), bytes)
			return
		}
		pmm.refs_release(&kernelState.pmm, base, bytes)
		if object := pmm.entry_object(entry); object != 0 do object_unref(object, 1, dead)
		return
	}
	table := ([^]u64)(pmm.phys_to_ptr(pmm.entry_phys(entry)))
	for child, idx in table[:pmm.PT_ENTRIES] {
		entry_release(domain, child, level - 1, base + u64(idx) * pmm.level_bytes(level - 1), dead)
	}
	tablePhys := pmm.entry_phys(entry)
	if !range_contains(domain.mem, tablePhys) do pmm.refs_release(&kernelState.pmm, tablePhys, shared.PAGE_SIZE)
}
