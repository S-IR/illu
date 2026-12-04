package adam
import "../lib/diskhelpers"
import "../lib/nvme"
import "../lib/shared"
import "../lib/syscalls"
import "../lib/userschedule"
import "base:intrinsics"
import "core:mem"
import "core:slice"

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
	cpus := userschedule.cpu_infos(
		(^userschedule.CpuInfoPage)(uintptr(userschedule.CPU_INFO_ADDR)),
	)
	n := len(cpus)
	assert(n >= 1)

	authorityPages := u64(dev.queueDepth) - 1
	rings.authority = fake_pages_alloc(u64(n) * authorityPages)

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
		authority := ring_authority(rings, i, authorityPages)
		desc := nvme.ring_desc(info, authority, authorityPages, rules.rules[:rules.count], 1)
		handle, cErr := syscalls.syscall_ring_create_userspace(&desc)
		if cErr != .None {
			dErr := nvme.queue_pair_destroy(dev, info)
			assert(dErr == .None)
			return rings, cErr
		}
		rings.v[i] = diskhelpers.NvmeRing{handle, info}
	}
	return rings, .None
}
nvme_rings_grant :: proc(rings: diskhelpers.NvmeRings, child: int, slots: []u64) -> shared.Error {
	assert(len(slots) == len(rings.v))
	buf: [syscalls.MAX_REGIONS_PER_CALL]syscalls.MemRegion
	count: int
	for slot, i in slots {
		if slot == 0 do continue
		ring := rings.v[i]
		assert(ring != {})
		authorityPages := u64(ring.info.depth - 1)
		assert(slot <= authorityPages)
		if count + 2 > len(buf) {
			syscalls.syscall_prot_domain_edit_userspace(child, buf[:count], .Share) or_return
			count = 0
		}
		authority := ring_authority(rings, i, authorityPages)
		buf[count] = {
			phys     = authority,
			logical  = authority,
			size     = slot * shared.PAGE_SIZE,
			pageSize = ._4KB,
			flags    = {.Write},
		}
		buf[count + 1] = {
			phys     = u64(ring.handle),
			logical  = u64(ring.handle),
			size     = shared.PAGE_SIZE,
			pageSize = ._4KB,
			flags    = {.Present, .NX, .KernelObject, .ObjectHead},
		}
		count += 2

	}
	if count > 0 do syscalls.syscall_prot_domain_edit_userspace(child, buf[:count], .Share) or_return
	return .None
}

ring_authority :: proc "contextless" (rings: diskhelpers.NvmeRings, ring: int, authorityPages: u64) -> u64 {
	assert_contextless(rings.authority != 0)
	return rings.authority + u64(ring) * authorityPages * shared.PAGE_SIZE
}
