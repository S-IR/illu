package ntdi

import "../../alloc"
import "../../syscalls"
import "../../userschedule"
import _ "../../win64rt"
import "base:intrinsics"
import "base:runtime"

@(export)
ExitProcess :: proc "c" (exitCode: u32) {
	syscalls.syscall_debug_print_userspace("ExitProcess", u64(exitCode))
	syscalls.grant_exit()
}

@(export)
GetStdHandle :: proc "c" (stdHandle: i32) -> rawptr {
	return rawptr(uintptr(1)) // sentinel "stdout" pseudo-handle
}

@(export)
WriteFile :: proc "c" (
	handle: rawptr,
	buffer: rawptr,
	bytesToWrite: u32,
	bytesWritten: ^u32,
	overlapped: rawptr,
) -> i32 {
	syscalls.syscall_debug_print_userspace("WriteFile", u64(uintptr(buffer)))
	if bytesWritten != nil do bytesWritten^ = bytesToWrite
	return 1 // TRUE
}
@(export)
GetProcessHeap :: proc "c" () -> rawptr {
	return rawptr(uintptr(1))
}

processHeap: alloc.Heap

foreign _ {
	gs_read_u64 :: proc "c" (offset: u64) -> u64 ---
}
TEB_PEB_OFFSET :: 0x60

HeapAllocHeader :: struct #align (64) {
	totalSize: int,
}

@(export)
HeapAlloc :: proc "c" (heap: rawptr, flags: u32, size: uint) -> rawptr {
	context = runtime.default_context()
	if size > uint(max(int)) - size_of(HeapAllocHeader) do return nil
	totalSize := int(size) + size_of(HeapAllocHeader)
	peb := gs_read_u64(TEB_PEB_OFFSET)
	infos := (^^userschedule.CpuInfoPage)(uintptr(peb + userschedule.PEB_SHARED_MEMORY_OFFSET))^
	intrinsics.atomic_store(&processHeap.infos, infos)
	p, err := alloc.heap_alloc(&processHeap, totalSize, align_of(HeapAllocHeader), true)
	if err != {} do return nil
	header := (^HeapAllocHeader)(p)
	header.totalSize = totalSize
	return rawptr(uintptr(p) + size_of(HeapAllocHeader))
}

@(export)
HeapFree :: proc "c" (heap: rawptr, flags: u32, mem: rawptr) -> i32 {
	context = runtime.default_context()
	if mem == nil do return 1
	header := (^HeapAllocHeader)(uintptr(mem) - size_of(HeapAllocHeader))
	alloc.heap_free(&processHeap, header, header.totalSize)
	return 1
}

@(export)
RtlMoveMemory :: proc "c" (dst: rawptr, src: rawptr, n: uint) {
	d := ([^]byte)(dst)
	s := ([^]byte)(src)
	if uintptr(dst) < uintptr(src) {
		for i in 0 ..< n do d[i] = s[i]
	} else {
		for i := n; i > 0; i -= 1 do d[i - 1] = s[i - 1]
	}
}

@(export)
RtlCopyMemory :: proc "c" (dst: rawptr, src: rawptr, n: uint) {
	RtlMoveMemory(dst, src, n)
}

@(export)
RtlZeroMemory :: proc "c" (dst: rawptr, n: uint) {
	d := ([^]byte)(dst)
	for i in 0 ..< n do d[i] = 0
}

@(export)
RtlAllocateHeap :: proc "c" (heap: rawptr, flags: u32, size: uint) -> rawptr {
	return HeapAlloc(heap, flags, size)
}

@(export)
RtlFreeHeap :: proc "c" (heap: rawptr, flags: u32, mem: rawptr) -> i32 {
	return HeapFree(heap, flags, mem)
}

@(export)
RtlExitUserProcess :: proc "c" (exitCode: u32) {
	syscalls.grant_exit()
}

@(export)
strlen :: proc "c" (s: cstring) -> uint {
	return uint(len(s))
}

@(export)
strcpy :: proc "c" (dst: cstring, src: cstring) -> cstring {
	n := uint(len(src)) + 1
	RtlMoveMemory(rawptr(dst), rawptr(src), n)
	return dst
}

@(export)
strcmp :: proc "c" (a: cstring, b: cstring) -> i32 {
	sa, sb := string(a), string(b)
	if sa < sb do return -1
	if sa > sb do return 1
	return 0
}

@(export)
unimplemented_stub :: proc "c" () {
	syscalls.grant_exit()
}
