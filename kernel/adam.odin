package kernel
import "../lib/elf"
import "../lib/lmem"
import "../lib/pci"
import "../lib/shared"
import "../lib/syscalls"
import "../lib/userschedule"
import "core:mem"
import "pmm"
import "print"

ADAM_STACK_SIZE :: mem.Megabyte
MMIO_FLAGS :: lmem.PageFlags{.Present, .User, .Write, .PWT, .PCD, .NX}
USER_DATA_FLAGS :: lmem.PageFlags{.Present, .User, .Write, .NX}
FAKE_ALIGN :: u64(mem.Gigabyte)

adam_init :: proc(adamImg: elf.ElfImage, pciesPhys: []pci.Device) {
	assert(adamImg.end > adamImg.base)
	print.serial_writeln("adam: starting init")
	pcies := pmm.phys_to_slice(pciesPhys)

	authority: u64
	for seg in adamImg.segments {
		if .W in seg.perms do authority = pmm.addr_round_down_to_page(seg.base)
	}
	print.kensure(authority != 0, "adam_init: adam has no writable page for authority")

	fakeStart := fake_start(kernelState.pmm.physEnd, pcies)
	print.kensure(fakeStart < USER_ADDR_END, "adam_init: no room for fake space")
	kernelState.fakeStart = fakeStart
	CpuInfos.fakeStart = fakeStart
	CpuInfos.domainPages = domain_pages(len(kernelState.cpus))

	domainBytes := CpuInfos.domainPages * shared.PAGE_SIZE
	domainMem := pmm.boot_alloc(&kernelState.pmm, domainBytes)
	print.kensure(domainMem != 0, "adam_init: domain memory alloc failed")
	pd := protdomain_build(domainMem, domainBytes, authority)

	for seg in adamImg.segments {
		flags := lmem.PageFlags{.Present, .User, .NX}
		if .X in seg.perms do flags -= {.NX}
		if .W in seg.perms do flags += {.Write}
		adam_map_pages(pd, pmm.addr_round_down_to_page(seg.base), pmm.addr_round_up_to_page(seg.end), ._4KB, flags)
	}

	for device in pcies {
		configPage := pmm.addr_round_down_to_page(device.configBase)
		adam_map_pages(pd, configPage, configPage + shared.PAGE_SIZE, ._4KB, MMIO_FLAGS)
		pmm.map_kernel_mmio(&kernelState.pmm, configPage, shared.PAGE_SIZE, ._4KB)
	}

	devicesStart := u64(uintptr(raw_data(pciesPhys)))
	devicesEnd := devicesStart + u64(len(pcies)) * size_of(pci.Device)
	adam_map_pages(
		pd,
		pmm.addr_round_down_to_page(devicesStart),
		pmm.addr_round_up_to_page(devicesEnd),
		._4KB,
		USER_DATA_FLAGS,
	)

	stackPhys := pmm.boot_alloc(&kernelState.pmm, ADAM_STACK_SIZE + shared.PAGE_SIZE)
	print.kensure(stackPhys != 0, "adam_init: stack alloc failed")
	usableStart := stackPhys + shared.PAGE_SIZE
	pmm.map_entry(&kernelState.pmm, pd.pml4, stackPhys, 0, pmm.entry_held({.Write, .NX}), nil)
	adam_map_pages(pd, usableStart, usableStart + ADAM_STACK_SIZE, ._4KB, USER_DATA_FLAGS)
	stackTop := usableStart + ADAM_STACK_SIZE - 8
	assert(stackTop % 16 == 8)

	for device in pcies {
		for bar in device.bars {
			if !bar.isMemory || bar.size == 0 do continue
			assert(bar.addr != 0)
			barStart := pmm.addr_round_down_to_page(bar.addr)
			barEnd := pmm.addr_round_up_to_page(bar.addr + bar.size)
			assert(barEnd <= fakeStart)
			pageSize := bar_page_size(barStart, barEnd)
			adam_map_pages(pd, barStart, barEnd, pageSize, MMIO_FLAGS)
			pmm.map_kernel_mmio(&kernelState.pmm, barStart, barEnd - barStart, pageSize)
		}
	}

	for at := fakeStart; at < USER_ADDR_END; {
		level := pmm.LEVEL_PML4 if at % pmm.level_bytes(pmm.LEVEL_PML4) == 0 else 2
		pmm.map_entry(&kernelState.pmm, pd.pml4, at, level, pmm.entry_held({.Write}), nil)
		at += pmm.level_bytes(level)
	}

	#assert(size_of(userschedule.UserSaveArea) <= shared.PAGE_SIZE)
	saveAreaPhys := pmm.boot_alloc(&kernelState.pmm, shared.PAGE_SIZE)
	print.kensure(saveAreaPhys != 0, "adam_init: save area alloc failed")
	adam_map_pages(pd, saveAreaPhys, saveAreaPhys + shared.PAGE_SIZE, ._4KB, USER_DATA_FLAGS)

	area := (^userschedule.UserSaveArea)(pmm.phys_to_ptr(saveAreaPhys))
	userschedule.save_area_init(area, adamImg.entry, stackTop)
	area.rdi = u64(syscalls.SchedulerEnterReason.Start)
	area.rsi = u64(uintptr(raw_data(pciesPhys)))
	area.rdx = u64(len(pciesPhys))
	area.rcx = saveAreaPhys

	kernelState.pmm.bootDone = true

	userArea := (^userschedule.UserSaveArea)(uintptr(saveAreaPhys))
	_, grantErr := grant_spawn(pd, &kernelState.cpus[0], userArea, adamImg.entry, userschedule.SCHED_WEIGHT_TOTAL)
	print.kensure(grantErr == .None, "adam_init: failed to spawn initial grant")
}

fake_start :: proc "contextless" (physEnd: u64, pcies: []pci.Device) -> u64 {
	end := max(u64(4) * u64(mem.Gigabyte), physEnd)
	for device in pcies {
		for bar in device.bars {
			if bar.isMemory && bar.size > 0 do end = max(end, bar.addr + bar.size)
		}
	}
	return (end + FAKE_ALIGN - 1) & ~(FAKE_ALIGN - 1)
}

bar_page_size :: proc "contextless" (start, end: u64) -> lmem.PageSize {
	for size in ([]lmem.PageSize{._1GB, ._2MB}) {
		bytes := lmem.page_bytes(size)
		if page_size_usable(size) && start % bytes == 0 && (end - start) % bytes == 0 do return size
	}
	return ._4KB
}

adam_map_pages :: proc(pd: ^ProtectionDomain, start, end: u64, size: lmem.PageSize, flags: lmem.PageFlags) {
	bytes := lmem.page_bytes(size)
	assert(start % bytes == 0 && end % bytes == 0 && start <= end)
	for page := start; page < end; page += bytes {
		pmm.map_page(&kernelState.pmm, pd.pml4, page, page, size, flags, nil)
	}
}
