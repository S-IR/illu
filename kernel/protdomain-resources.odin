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
	if !user_mapped_range_accessible_NO_LOCK(domain, src, bytes, false) do return false
	mem.copy(raw_data(dst), rawptr(uintptr(src)), int(bytes))
	return true
}
user_copy_out_NO_LOCK :: proc "contextless" (
	domain: ^ProtectionDomain,
	dst: u64,
	src: []$T,
) -> bool {
	bytes := u64(len(src) * size_of(T))
	if !user_mapped_range_accessible_NO_LOCK(domain, dst, bytes, true) do return false
	mem.copy(rawptr(uintptr(dst)), raw_data(src), int(bytes))
	return true
}

USER_ADDR_END :: userschedule.SHARED_REGION_BASE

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
	if r.size == 0 do return false
	if .PS in r.flags || .Global in r.flags do return false
	_, physOverflow := intrinsics.overflow_add(r.phys, r.size)
	if physOverflow do return false

	if .Present not_in r.flags do return .User not_in r.flags && r.logical == r.phys

	if !page_size_usable(r.pageSize) do return false
	logicalEnd, logicalOverflow := intrinsics.overflow_add(r.logical, r.size)
	if logicalOverflow || logicalEnd > USER_ADDR_END do return false
	pageBytes := lmem.page_bytes(r.pageSize)
	return r.phys % pageBytes == 0 && r.logical % pageBytes == 0 && r.size % pageBytes == 0
}

ranges_overlap :: proc "contextless" (aPhys, aSize, bPhys, bSize: u64) -> bool {
	return aPhys < bPhys + bSize && bPhys < aPhys + aSize
}

region_mappable :: proc "contextless" (pml4: u64, r: syscalls.MemRegion) -> bool {
	pageBytes := lmem.page_bytes(r.pageSize)
	for offset := u64(0); offset < r.size; offset += pageBytes {
		if !pmm.slot_available(pml4, r.logical + offset, r.pageSize) do return false
	}
	return true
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
	}
	return .None
}


region_flags_grantable :: proc "contextless" (want, have: lmem.PageFlags) -> bool {
	cacheBits :: lmem.PageFlags{.PWT, .PCD}
	if want & cacheBits != have & cacheBits do return false
	if .NX in have && .NX not_in want do return false
	return want - {.NX} <= have - {.NX}
}
