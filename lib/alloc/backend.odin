package alloc

import "../lmem"
import "../shared"
import "../syscalls"

backend_alloc_pages :: proc(count: u64) -> u64 {
	if count == 0 || count > max(u64) / shared.PAGE_SIZE do return 0
	regions := [1]syscalls.MMapRegion{{pageSize = lmem.PageSize._4KB, count = count, flags = {.Present, .Write, .NX}}}
	addr, err := syscalls.mem_alloc_userspace(regions[:])
	if err != .None do return 0
	assert(addr != nil)
	return u64(uintptr(addr))
}

backend_free_pages :: proc(addr, count: u64) {
	assert(addr != 0 && count > 0)
	err := syscalls.mem_free_userspace(addr, count * shared.PAGE_SIZE)
	assert(err == .None)
}
