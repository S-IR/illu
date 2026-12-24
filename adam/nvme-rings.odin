package adam
import "../lib/alloc"
import "../lib/diskhelpers"
import "../lib/nvme"
import "../lib/shared"
import "../lib/syscalls"
import "../lib/userschedule"
import "base:intrinsics"
import "core:mem"

nvme_rings_destroy :: proc(dev: ^nvme.Device, rings: ^diskhelpers.NvmeRings) -> shared.Error {
	for &r in rings.v {
		if r == {} do continue
		syscalls.syscall_ring_destroy_userspace(r.handle) or_return
		nvme.queue_pair_destroy(dev, r.info) or_return
		r = {}
	}

	delete(rings.v)
	rings^ = {}
	return .None

}

nvme_rings_create :: proc(
	dev: ^nvme.Device,
	blockCount: u64,
) -> (
	rings: diskhelpers.NvmeRings,
	err: shared.Error,
) {
	n := len(userschedule.cpu_infos(cpuInfos))
	assert(n >= 1)

	defer if err != .None {
		dErr := nvme_rings_destroy(dev, &rings)
		assert(dErr == .None)
	}
	aErr: mem.Allocator_Error
	rings.v, aErr = make([]diskhelpers.NvmeRing, n)
	if aErr != .None do return rings, .OutOfMemory

	rules := nvme.contract_rules(dev.nsid, dev.lbaSize, 0, blockCount)

	for i in 0 ..< n {
		info, qErr := nvme.queue_pair_create(dev, NVME_MSIX_ROW)
		if qErr == .NvmeIoQueuesExhausted && i > 0 do break
		if qErr != .None do return rings, qErr
		desc := nvme.ring_desc(info, rules.rules[:rules.count])
		handle, cErr := alloc.ring_create(cpuInfos, desc, u64(uintptr(info.sq)))
		if cErr != .None {
			dErr := nvme.queue_pair_destroy(dev, info)
			assert(dErr == .None)
			return rings, cErr
		}
		rings.v[i] = diskhelpers.NvmeRing{handle, info}
	}
	return rings, .None
}
nvme_ring_share :: proc(ring: diskhelpers.NvmeRing, child: int) -> shared.Error {
	assert(ring != {})
	page := u64(ring.handle)
	region := [1]syscalls.MemRegion {
		{phys = page, logical = page, size = shared.PAGE_SIZE, pageSize = ._4KB, flags = {.Present}},
	}
	return alloc.domain_edit(cpuInfos, child, region[:], .Add, page)
}
