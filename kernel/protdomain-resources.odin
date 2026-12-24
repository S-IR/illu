package kernel
import "../lib/lmem"
import "../lib/shared"
import "../lib/syscalls"
import "../lib/userschedule"
import "base:intrinsics"
import "core:mem"
import "pmm"
import "print"
user_copy_in_NO_LOCK :: proc "contextless" (
	domain: ^ProtectionDomain,
	dst: []$T,
	src: u64,
) -> bool {
	bytes := u64(len(dst) * size_of(T))
	if !user_range_accessible_NO_LOCK(domain, src, bytes, false) do return false
	mem.copy(raw_data(dst), rawptr(uintptr(src)), int(bytes))
	return true
}
user_copy_out_NO_LOCK :: proc "contextless" (
	domain: ^ProtectionDomain,
	dst: u64,
	src: []$T,
) -> bool {
	bytes := u64(len(src) * size_of(T))
	if !user_range_accessible_NO_LOCK(domain, dst, bytes, true) do return false
	mem.copy(rawptr(uintptr(dst)), raw_data(src), int(bytes))
	return true
}

user_leaf_at_NO_LOCK :: proc "contextless" (
	domain: ^ProtectionDomain,
	addr: u64,
) -> (
	leaf: pmm.Leaf,
	ok: bool,
) {
	if addr >= USER_ADDR_END do return {}, false
	leaf = pmm.leaf_find(domain.pml4, addr) or_return
	return leaf, .User in leaf.flags && leaf.phys == addr & ~(leaf.bytes - 1)
}
user_range_accessible_NO_LOCK :: proc "contextless" (
	domain: ^ProtectionDomain,
	addr, size: u64,
	write: bool,
) -> bool {
	end, overflow := intrinsics.overflow_add(addr, size)
	if size == 0 || overflow do return false
	for at := addr; at < end; {
		leaf := user_leaf_at_NO_LOCK(domain, at) or_return
		if write && .Write not_in leaf.flags do return false
		at = leaf.phys + leaf.bytes
	}
	return true
}
region_grantable_NO_LOCK :: proc "contextless" (
	owner: ^ProtectionDomain,
	r: syscalls.MemRegion,
) -> bool {
	assert_contextless(mem_region_valid(r))
	for at := r.phys; at < r.phys + r.size; {
		leaf := user_leaf_at_NO_LOCK(owner, at) or_return
		if !region_flags_grantable(r.flags, leaf.flags) do return false
		at = leaf.phys + leaf.bytes
	}
	return true
}

USER_ADDR_END :: pmm.ADDRESSABLE_END

page_size_usable :: proc "contextless" (size: lmem.PageSize) -> bool {
	switch size {
	case ._4KB, ._2MB:
		return true
	case ._1GB:
		return kernelState.pmm.pages1GB
	}
	return false
}

mem_region_valid :: proc "contextless" (r: syscalls.MemRegion) -> bool {
	if .Present not_in r.flags || .PS in r.flags || .Global in r.flags do return false
	return mem_region_range_valid(r)
}
mem_region_range_valid :: proc "contextless" (r: syscalls.MemRegion) -> bool {
	if r.size == 0 do return false
	_, physOverflow := intrinsics.overflow_add(r.phys, r.size)
	if physOverflow do return false

	if !page_size_usable(r.pageSize) do return false
	logicalEnd, logicalOverflow := intrinsics.overflow_add(r.logical, r.size)
	if logicalOverflow || logicalEnd > USER_ADDR_END do return false
	pageBytes := lmem.page_bytes(r.pageSize)
	return r.phys % pageBytes == 0 && r.logical % pageBytes == 0 && r.size % pageBytes == 0
}

ranges_overlap :: proc "contextless" (aPhys, aSize, bPhys, bSize: u64) -> bool {
	return aPhys < bPhys + bSize && bPhys < aPhys + aSize
}

region_overlaps_kernel :: proc(r: syscalls.MemRegion) -> bool {
	for i := 0;; i += 1 {
		kernelRegion := kernel_region_at(i) or_break
		if ranges_overlap(r.logical, r.size, kernelRegion.logical, kernelRegion.size) do return true
	}
	return false
}

region_mappable :: proc "contextless" (pml4: u64, r: syscalls.MemRegion) -> bool {
	pageBytes := lmem.page_bytes(r.pageSize)
	for offset := u64(0); offset < r.size; offset += pageBytes {
		if !pmm.slot_available(pml4, r.logical + offset, r.pageSize) do return false
	}
	return true
}

region_tables_needed :: proc "contextless" (
	pml4: u64,
	r: syscalls.MemRegion,
	previousPage := pmm.NO_PREVIOUS_PAGE,
) -> (
	needed: u64,
) {
	pageBytes := lmem.page_bytes(r.pageSize)
	previous := previousPage
	for logical := r.logical; logical < r.logical + r.size; logical += pageBytes {
		needed += pmm.page_tables_needed(pml4, logical, previous, r.pageSize)
		previous = logical
	}
	return needed
}

region_mapped :: proc "contextless" (pml4: u64, r: syscalls.MemRegion) -> bool {
	pageBytes := lmem.page_bytes(r.pageSize)
	for offset := u64(0); offset < r.size; offset += pageBytes {
		leaf := pmm.leaf_find(pml4, r.logical + offset) or_return
		if .User not_in leaf.flags || leaf.bytes != pageBytes || leaf.phys != r.phys + offset do return false
	}
	return true
}

regions_claim :: proc(regions: []syscalls.MemRegion) -> bool {
	for r, i in regions {
		if pmm.refs_claim(&kernelState.pmm, r.phys, r.size) do continue
		regions_release(regions[:i])
		return false
	}
	return true
}

regions_release :: proc(regions: []syscalls.MemRegion) {
	for r in regions do pmm.refs_remove(&kernelState.pmm, r.phys, r.size)
}

tables_usable :: proc "contextless" (pml4: u64, regions: []syscalls.MemRegion, tables: []u64) -> bool {
	for table in tables {
		if table % shared.PAGE_SIZE != 0 || table >= USER_ADDR_END do return false
		if pml4 != 0 && !pmm.slot_available(pml4, table, ._4KB) do return false
		for r in regions do if ranges_overlap(r.logical, r.size, table, shared.PAGE_SIZE) do return false
	}
	return true
}

tables_enough :: proc "contextless" (pml4, neededByRegions: u64, tables: []u64) -> bool {
	needed := neededByRegions
	previous := pmm.NO_PREVIOUS_PAGE
	for i := u64(0); i < needed; i += 1 {
		if i >= u64(len(tables)) do return false
		needed += pmm.page_tables_needed(pml4, tables[i], previous, ._4KB)
		previous = tables[i]
	}
	return true
}

tables_claim :: proc(tables: []u64) -> bool {
	for table, i in tables {
		if pmm.refs_claim(&kernelState.pmm, table, shared.PAGE_SIZE) do continue
		tables_release(tables[:i])
		return false
	}
	return true
}

tables_release :: proc(tables: []u64) {
	for table in tables do pmm.refs_remove(&kernelState.pmm, table, shared.PAGE_SIZE)
}

handle_map_NO_LOCK :: proc(caller: ^ProtectionDomain, page: u64, tables: []u64) -> bool {
	r := [1]syscalls.MemRegion{identity_region(page, page + shared.PAGE_SIZE, KERNEL_DATA_FLAGS)}
	if !region_mappable(caller.pml4, r[0]) do return false
	if !tables_usable(caller.pml4, r[:], tables) do return false
	if !tables_enough(caller.pml4, region_tables_needed(caller.pml4, r[0]), tables) do return false
	if !tables_claim(tables) do return false
	unused := tables
	err := region_map(caller.pml4, r[0], &unused)
	assert(err == .None)
	tables_map_own(caller.pml4, tables, &unused)
	tables_release(unused)
	return true
}

handle_unmap_NO_LOCK :: proc(caller: ^ProtectionDomain, page: u64) -> (tlbGen: u64) {
	unmapped := pmm.unmap_page(caller.pml4, page, ._4KB)
	assert(unmapped)
	tlbGen = intrinsics.atomic_add(&kernelState.tlbGenCounter, 1) + 1
	intrinsics.atomic_store(&caller.tlbGen, tlbGen)
	return tlbGen
}

kernel_object_at_NO_LOCK :: proc(domain: ^ProtectionDomain, addr: u64) -> bool {
	if addr >= USER_ADDR_END || addr % shared.PAGE_SIZE != 0 do return false
	leaf, found := pmm.leaf_find(domain.pml4, addr)
	if !found || .User in leaf.flags || leaf.bytes != shared.PAGE_SIZE || leaf.phys != addr do return false
	return !kernel_memory_contains(addr)
}

tables_map_own :: proc(pml4: u64, tables: []u64, unused: ^[]u64) {
	for i := 0; i < len(tables) - len(unused^); i += 1 {
		own := identity_region(tables[i], tables[i] + shared.PAGE_SIZE, KERNEL_DATA_FLAGS)
		err := region_map(pml4, own, unused)
		assert(err == .None)
	}
}

region_unmap :: proc(pml4: u64, r: syscalls.MemRegion) {
	pageBytes := lmem.page_bytes(r.pageSize)
	for offset := u64(0); offset < r.size; offset += pageBytes {
		unmapped := pmm.unmap_page(pml4, r.logical + offset, r.pageSize)
		assert(unmapped)
	}
}

region_map :: proc(pml4: u64, r: syscalls.MemRegion, tables: ^[]u64) -> shared.Error {
	pageBytes := lmem.page_bytes(r.pageSize)
	for offset := u64(0); offset < r.size; offset += pageBytes {
		err := pmm.map_page(
			&kernelState.pmm,
			pml4,
			r.phys + offset,
			r.logical + offset,
			r.pageSize,
			r.flags,
			tables,
		)
		if err != .None do return err
		pmm.refs_add(&kernelState.pmm, r.phys + offset, pageBytes)
	}
	return .None
}


region_flags_grantable :: proc "contextless" (want, have: lmem.PageFlags) -> bool {
	cacheBits :: lmem.PageFlags{.PWT, .PCD}
	if want & cacheBits != have & cacheBits do return false
	if .NX in have && .NX not_in want do return false
	return want - {.NX} <= have - {.NX}
}
