package kernel
import "../lib/elf"
import "../lib/lmem"
import "../lib/pci"
import "../lib/shared"
import "../lib/syscalls"
import "../lib/userschedule"
import "base:intrinsics"
import "core:mem"
import "core:slice"
import "pmm"
import "print"

ADAM_STACK_SIZE :: mem.Megabyte
MMIO_FLAGS :: lmem.PageFlags{.Present, .User, .Write, .PWT, .PCD, .NX}
USER_DATA_FLAGS :: lmem.PageFlags{.Present, .User, .Write, .NX}


adam_init :: proc(adamImg: elf.ElfImage, pciesPhys: []pci.Device) {
	assert(adamImg.end > adamImg.base)
	print.serial_writeln("adam: starting init")

	writablePtrByAdam: ^byte = nil
	for seg in adamImg.segments {
		if .W in seg.perms do writablePtrByAdam = (^byte)(uintptr(seg.base))
	}
	print.kensure(
		writablePtrByAdam != nil,
		"adam_init: cannot find 1 single writable byte by adam",
	)

	BARS_PER_DEVICE :: len(pci.Device{}.bars)
	ADAM_OWN_REGIONS :: 3
	regionsMax := len(adamImg.segments) + len(pciesPhys) * (1 + BARS_PER_DEVICE) + ADAM_OWN_REGIONS
	regionsStorage := adam_boot_slice(syscalls.MemRegion, regionsMax)
	regions := slice.into_dynamic(regionsStorage)

	for seg in adamImg.segments {
		start, end := pmm.addr_round_down_to_page(seg.base), pmm.addr_round_up_to_page(seg.end)
		adam_region_add(&regions, identity_region(start, end, pmm.segment_flags(seg) + {.User}))
	}

	for device in pciesPhys {
		configPage := pmm.addr_round_down_to_page(device.configBase)
		adam_region_add(&regions, identity_region(configPage, configPage + shared.PAGE_SIZE, MMIO_FLAGS))
		pmm.map_kernel_mmio(&kernelState.pmm, configPage, shared.PAGE_SIZE, ._4KB)

		for bar in device.bars {
			if !bar.isMemory || bar.size == 0 do continue
			assert(bar.addr != 0)
			barStart := pmm.addr_round_down_to_page(bar.addr)
			barEnd := pmm.addr_round_up_to_page(bar.addr + bar.size)
			pageSize := lmem.PageSize._4KB
			for size in ([]lmem.PageSize{._1GB, ._2MB}) {
				bytes := lmem.page_bytes(size)
				if page_size_usable(size) && barStart % bytes == 0 && (barEnd - barStart) % bytes == 0 {
					pageSize = size
					break
				}
			}
			adam_region_add(&regions, identity_region(barStart, barEnd, MMIO_FLAGS, pageSize))
			pmm.map_kernel_mmio(&kernelState.pmm, barStart, barEnd - barStart, pageSize)
		}
	}

	devicesStart := u64(uintptr(raw_data(pciesPhys)))
	devicesEnd := devicesStart + u64(len(pciesPhys)) * size_of(pci.Device)
	adam_region_add(
		&regions,
		identity_region(
			pmm.addr_round_down_to_page(devicesStart),
			pmm.addr_round_up_to_page(devicesEnd),
			USER_DATA_FLAGS,
		),
	)

	stackPhys := pmm.boot_alloc(&kernelState.pmm, ADAM_STACK_SIZE + shared.PAGE_SIZE)
	print.kensure(stackPhys != 0, "adam_init: stack alloc failed")
	usableStart := stackPhys + shared.PAGE_SIZE
	stackEnd := usableStart + ADAM_STACK_SIZE
	adam_region_add(&regions, identity_region(usableStart, stackEnd, USER_DATA_FLAGS))
	stackTop := stackEnd - 8
	assert(stackTop % 16 == 8)

	#assert(size_of(userschedule.UserSaveArea) <= shared.PAGE_SIZE)
	saveAreaPhys := pmm.boot_alloc(&kernelState.pmm, shared.PAGE_SIZE)
	print.kensure(saveAreaPhys != 0, "adam_init: save area alloc failed")
	adam_region_add(&regions, identity_region(saveAreaPhys, saveAreaPhys + shared.PAGE_SIZE, USER_DATA_FLAGS))

	needed := protdomain_pages_needed(regions[:])
	pageCount := needed + needed / (pmm.PT_ENTRIES / 2) + CONTIGUOUS_TABLES_MAX
	pagesPhys := pmm.boot_alloc(&kernelState.pmm, pageCount * shared.PAGE_SIZE)
	print.kensure(pagesPhys != 0, "adam_init: domain pages alloc failed")
	pages := adam_boot_slice(u64, int(pageCount))
	for &page, i in pages do page = pagesPhys + u64(i) * shared.PAGE_SIZE
	pd, unused := protdomain_new(pages, writablePtrByAdam, regions[:])

	if len(unused) > 0 do pmm.free_pages(&kernelState.pmm, unused[0], u64(len(unused)) * shared.PAGE_SIZE)
	adam_boot_slice_free(pages)
	adam_boot_slice_free(regionsStorage)

	area := (^userschedule.UserSaveArea)(uintptr(saveAreaPhys))
	userschedule.save_area_init(area, adamImg.entry, stackTop)
	area.rdi = u64(syscalls.SchedulerEnterReason.Start)
	area.rsi = u64(uintptr(raw_data(pciesPhys)))
	area.rdx = u64(len(pciesPhys))
	area.rcx = saveAreaPhys

	grantErr := grant_spawn(pd, &kernelState.cpus[0], area, adamImg.entry, userschedule.SCHED_WEIGHT_TOTAL)
	print.kensure(grantErr == .None, "adam_init: failed to spawn initial grant")

}

adam_region_add :: proc(regions: ^[dynamic]syscalls.MemRegion, r: syscalls.MemRegion) {
	added := append(regions, r)
	assert(added == 1)
}

CONTIGUOUS_TABLES_MAX :: 8
adam_boot_slice :: proc($T: typeid, count: int) -> []T {
	assert(count > 0)
	phys := pmm.boot_alloc(&kernelState.pmm, pmm.addr_round_up_to_page(u64(count * size_of(T))))
	print.kensure(phys != 0, "adam_boot_slice: alloc failed")
	return ([^]T)(uintptr(phys))[:count]
}
adam_boot_slice_free :: proc(s: []$T) {
	bytes := pmm.addr_round_up_to_page(u64(len(s) * size_of(T)))
	pmm.free_pages(&kernelState.pmm, u64(uintptr(raw_data(s))), bytes)
}
