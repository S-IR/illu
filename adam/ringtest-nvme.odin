// THROWAWAY: ring test, kept for reference until the user decides.
package adam
import "../lib/alloc"
import "../lib/diskhelpers"
import "../lib/pe"
import "../lib/shared"
import "../lib/syscalls"
import "../lib/userschedule"
import "base:intrinsics"
import "gs"

FIRSTPE_BYTES := #load("../firstpe/firstpe.exe", []byte)
NTDLL_IMMITATOR_BYTES := #load("../diskimg/ntdll_immitator.dll", []byte)
FIRSTPE_WEIGHT :: u64(200_000)
RING_TEST_WAIT_CYCLES :: u64(20_000_000_000)
RING_TEST_WINDOW_FROM_END :: u64(1024)

NVME_STATUS_MASK :: u16(0x7FF)

RingTestParams :: struct {
	ready, done:                                      u64,
	handle, otherHandle:                              int,
	nsid, lbaSize:                                    u32,
	allowedLba, deniedLba:                            u64,
	ownBuf, foreignBuf:                               u64,
	cq:                                               u64,
	writeErr, readErr, deniedReadErr, deniedWriteErr: shared.Error,
	foreignErr, otherErr:                             shared.Error,
	cqWriteErr, cqReadErr:                            shared.Error,
	writeStatus, readStatus:                          u16,
	readMatch:                                        bool,
}
#assert(size_of(RingTestParams) == 152)

ring_nvme_test :: proc(disk: ^diskhelpers.Disk) {
	nvmeDisk, isNvme := &disk.driver.(diskhelpers.NvmeDisk)
	assert(isNvme)
	dev := &nvmeDisk.dev
	rings := &nvmeDisk.rings
	assert(disk.blockCount > RING_TEST_WINDOW_FROM_END)

	infos := userschedule.cpu_infos(cpuInfos)
	assert(len(rings.v) == len(infos))
	ringCount: u64
	for r in rings.v do if r != {} do ringCount += 1
	syscalls.syscall_debug_print_userspace("ring nvme cpus", u64(len(infos)))
	syscalls.syscall_debug_print_userspace("ring nvme rings", ringCount)

	selfCpu := syscalls.cpu_current_index()
	cpu := selfCpu
	for &cpuInfo, idx in infos {
		if u32(idx) != selfCpu && intrinsics.atomic_load(&cpuInfo.online) {
			cpu = u32(idx)
			break
		}
	}
	assert(cpu != selfCpu)
	ring := rings.v[cpu]
	other := rings.v[selfCpu]
	assert(ring != {} && other != {})
	assert(ring.handle != other.handle)

	ownBuf, ownErr := alloc.pages_claim(cpuInfos, 1, {.Present, .Write}, u64(uintptr(&adamHeap)))
	assert(ownErr == .None)
	foreignBuf, foreignErr := alloc.pages_claim(cpuInfos, 1, {.Present, .Write}, ownBuf)
	assert(foreignErr == .None)

	_, ntdllOk := pe.register(cpuInfos, &gs.peRegistry, "ntdll.dll", NTDLL_IMMITATOR_BYTES)
	assert(ntdllOk)
	firstpe, loadOk := pe.load(cpuInfos, FIRSTPE_BYTES)
	assert(loadOk)
	paramsRva, paramsFound := firstpe.image.exports[pe.pe_name_hash("ringTestParams")]
	assert(paramsFound)
	p := (^RingTestParams)(uintptr(firstpe.base + u64(paramsRva)))

	p^ = {
		handle      = ring.handle,
		otherHandle = other.handle,
		nsid        = dev.nsid,
		lbaSize     = dev.lbaSize,
		allowedLba  = disk.blockCount - RING_TEST_WINDOW_FROM_END,
		deniedLba   = disk.blockCount,
		ownBuf      = ownBuf,
		foreignBuf  = foreignBuf,
		cq          = u64(uintptr(ring.info.cq)),
	}

	child, runErr := pe.pe_run(cpuInfos, &gs.peRegistry, &firstpe, firstpe.image.entryRva, cpu, FIRSTPE_WEIGHT)
	syscalls.syscall_debug_print_userspace("ring nvme pe_run err", u64(runErr))
	assert(runErr == .None)

	shareErr := nvme_ring_share(ring, child)
	assert(shareErr == .None)
	bufGrant := [1]syscalls.MemRegion {
		{
			phys = ownBuf,
			logical = ownBuf,
			size = shared.PAGE_SIZE,
			pageSize = ._4KB,
			flags = {.Present, .Write, .NX},
		},
	}
	editErr := alloc.domain_edit(cpuInfos, child, bufGrant[:], .Add, ownBuf)
	assert(editErr == .None)
	intrinsics.atomic_store(&p.ready, 1)

	deadline := u64(intrinsics.read_cycle_counter()) + RING_TEST_WAIT_CYCLES
	for intrinsics.atomic_load(&p.done) == 0 {
		if syscalls.syscall_wait_on_userspace(&p.done, 0, deadline) == .Timeout do break
	}
	syscalls.syscall_debug_print_userspace("ring nvme done", p.done)
	syscalls.syscall_debug_print_userspace("ring nvme writeErr", u64(p.writeErr))
	syscalls.syscall_debug_print_userspace("ring nvme writeStatus", u64(p.writeStatus))
	syscalls.syscall_debug_print_userspace("ring nvme readErr", u64(p.readErr))
	syscalls.syscall_debug_print_userspace("ring nvme readStatus", u64(p.readStatus))
	syscalls.syscall_debug_print_userspace("ring nvme readMatch", u64(p.readMatch))
	syscalls.syscall_debug_print_userspace("ring nvme deniedReadErr", u64(p.deniedReadErr))
	syscalls.syscall_debug_print_userspace("ring nvme deniedWriteErr", u64(p.deniedWriteErr))
	syscalls.syscall_debug_print_userspace("ring nvme foreignErr", u64(p.foreignErr))
	syscalls.syscall_debug_print_userspace("ring nvme otherErr", u64(p.otherErr))
	syscalls.syscall_debug_print_userspace("ring nvme cqReadErr", u64(p.cqReadErr))
	syscalls.syscall_debug_print_userspace("ring nvme cqWriteErr", u64(p.cqWriteErr))

	assert(p.done == 1)
	assert(p.writeErr == .None && (p.writeStatus >> 1) & NVME_STATUS_MASK == 0)
	assert(p.readErr == .None && (p.readStatus >> 1) & NVME_STATUS_MASK == 0 && p.readMatch)
	assert(p.deniedReadErr == .Denied && p.deniedWriteErr == .Denied && p.foreignErr == .Denied)
	assert(p.otherErr == .InvalidHandle)
	assert(p.cqReadErr == .NotOwned && p.cqWriteErr == .NotOwned)

	for syscalls.syscall_grant_edit_userspace(child, cpu, FIRSTPE_WEIGHT) == .None do intrinsics.cpu_relax()
	assert(syscalls.syscall_prot_domain_destroy_userspace(child) == .None)

	assert(alloc.pages_release(ownBuf, 1) == .None)
	assert(alloc.pages_release(foreignBuf, 1) == .None)
	syscalls.syscall_debug_print_userspace("ring nvme test ok")
}
