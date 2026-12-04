package pe
import "../shared"
import "../syscalls"
import "../userschedule"
import "core:mem"
PE_STACK_SIZE :: u64(16 * mem.Kilobyte)
#assert(PE_STACK_SIZE % shared.PAGE_SIZE == 0)
WIN64_SHADOW_SPACE :: u64(32)
RETURN_ADDRESS_SIZE :: u64(8)
#assert((WIN64_SHADOW_SPACE + RETURN_ADDRESS_SIZE) % 16 == 8)
pe_load_into_memory :: proc(
	image: ^PeImage,
	sections: []PeSection,
	data: []u8,
) -> (
	actualBase: u64,
	ok: bool,
) {
	imageBytes, alignOk := align_up(u64(image.sizeOfImage), shared.PAGE_SIZE)
	if !alignOk do return 0, false
	imagePages := imageBytes / shared.PAGE_SIZE

	mmapRegions := [1]syscalls.MMapRegion{{pageSize = ._4KB, count = imagePages, flags = {.Present, .Write}}}
	base, allocErr := syscalls.mem_alloc_userspace(mmapRegions[:])
	if allocErr != .None do return 0, false
	defer if !ok {
		freeErr := syscalls.mem_free_userspace(u64(uintptr(base)), imageBytes)
		assert(freeErr == .None)
	}

	actualBase = u64(uintptr(base))
	delta := actualBase - image.imageBase

	for &region in image.regions {
		region.logical += delta
		region.phys = region.logical
	}

	for section in sections {
		if section.rawSize == 0 do continue
		if !has_range(data, u64(section.rawOffset), u64(section.rawSize)) do return 0, false
		sectionOffset := align_down(u64(section.virtualAddress), shared.PAGE_SIZE)
		dst := rawptr(uintptr(actualBase) + uintptr(sectionOffset))
		mem.copy(dst, &data[section.rawOffset], int(section.rawSize))
	}
	apply_relocations(image, base, delta)

	return actualBase, true
}

apply_relocations :: proc "contextless" (image: ^PeImage, base: rawptr, delta: u64) {
	if delta == 0 do return
	baseAddr := uintptr(base)
	for rva in image.relocations {
		ptr := (^u64)(rawptr(baseAddr + uintptr(rva)))
		ptr^ += delta
	}
}

PeRunError :: enum {
	None,
	NoEntryPoint,
	DomainCreateFailed,
	StackAllocFailed,
	StackGrantFailed,
	ImportNotFound,
	ImportGrantFailed,
	ExportNotFound,
	SpawnFailed,
	ResumeEntryNotFound,
}

pe_run :: proc(
	bc: ^Bytecode,
	entryRva: u32,
	cpu: u32,
	weight: u64,
) -> (
	handle: int = -1,
	err: PeRunError,
) {
	if entryRva == 0 do return handle, .NoEntryPoint

	authority: u64
	for region in bc.image.regions {
		if .Write in region.flags {
			authority = region.logical
			break
		}
	}
	if authority == 0 do return handle, .DomainCreateFailed
	assert(authority % shared.PAGE_SIZE == 0)

	createErr: shared.Error
	handle, createErr = syscalls.syscall_prot_domain_create_userspace(authority)
	if createErr != .None do return -1, .DomainCreateFailed
	defer if err != .None do syscalls.syscall_prot_domain_destroy_userspace(handle)
	if syscalls.syscall_prot_domain_edit_userspace(handle, bc.image.regions[:], .Share) != .None do return handle, .DomainCreateFailed

	ntdll, ntdllFound := get("ntdll.dll")
	if !ntdllFound do return handle, .ResumeEntryNotFound
	resumeRva, resumeFound := ntdll.image.exports[pe_name_hash("user_resume")]
	if !resumeFound do return handle, .ResumeEntryNotFound
	resumeEntry := ntdll.base + u64(resumeRva)

	parentCopies := make([dynamic]syscalls.MemRegion, context.temp_allocator)
	defer for copy in parentCopies {
		freeErr := syscalls.mem_free_userspace(copy.logical, copy.size)
		assert(freeErr == .None)
	}

	mmapRegions := [4]syscalls.MMapRegion {
		{pageSize = ._4KB, count = 1, flags = {.Present}},
		{pageSize = ._4KB, count = PE_STACK_SIZE / shared.PAGE_SIZE, flags = {.Present, .Write, .NX}},
		{pageSize = ._4KB, count = 1, flags = {.Present, .Write, .NX}},
		{pageSize = ._4KB, count = 1, flags = {.Present, .Write, .NX}},
	}
	base, allocErr := syscalls.mem_alloc_userspace(mmapRegions[:])
	if allocErr != .None do return handle, .StackAllocFailed
	baseBytes, _ := syscalls.regions_layout(mmapRegions[:])
	append(&parentCopies, syscalls.MemRegion{logical = u64(uintptr(base)), size = baseBytes})

	guardAddr := u64(uintptr(base))
	stackAddr := guardAddr + syscalls.descriptor_offset(mmapRegions[:], 1)
	tebLogical := guardAddr + syscalls.descriptor_offset(mmapRegions[:], 2)
	pebLogical := tebLogical + shared.PAGE_SIZE / 2

	(^u64)(rawptr(uintptr(tebLogical + 0x30)))^ = tebLogical
	(^u64)(rawptr(uintptr(tebLogical + 0x60)))^ = pebLogical
	(^u64)(rawptr(uintptr(pebLogical + 0x10)))^ = bc.base
	saveAreaAddr := guardAddr + syscalls.descriptor_offset(mmapRegions[:], 3)
	memRegions := [len(mmapRegions) - 1]syscalls.MemRegion {
		{
			phys = stackAddr,
			logical = stackAddr,
			size = PE_STACK_SIZE,
			pageSize = ._4KB,
			flags = {.Present, .Write, .NX},
		},
		{
			phys = tebLogical,
			logical = tebLogical,
			size = shared.PAGE_SIZE,
			pageSize = ._4KB,
			flags = {.Present, .Write, .NX},
		},
		{
			phys = saveAreaAddr,
			logical = saveAreaAddr,
			size = shared.PAGE_SIZE,
			pageSize = ._4KB,
			flags = {.Present, .Write, .NX},
		},
	}
	editErr := syscalls.syscall_prot_domain_edit_userspace(handle, memRegions[:], .Share)
	if editErr != .None do return handle, .StackGrantFailed


	for imp in bc.image.imports {
		dep, found := get(imp.dll)
		if !found do return handle, .ImportNotFound


		grantRegions := make(
			[dynamic]syscalls.MemRegion,
			0,
			len(dep.image.regions),
			context.temp_allocator,
		)
		privateRegions := make(
			[dynamic]syscalls.MMapRegion,
			0,
			len(dep.image.regions),
			context.temp_allocator,
		)

		for region in dep.image.regions {
			if .Write not_in region.flags {
				append(&grantRegions, region)
				continue
			}
			append(
				&privateRegions,
				syscalls.MMapRegion {
					pageSize = region.pageSize,
					count = region.size / shared.PAGE_SIZE,
					flags = region.flags,
				},
			)
		}

		if len(privateRegions) > 0 {
			privBase, privErr := syscalls.mem_alloc_userspace(privateRegions[:])
			if privErr != .None do return handle, .ImportGrantFailed
			privBytes, _ := syscalls.regions_layout(privateRegions[:])
			append(&parentCopies, syscalls.MemRegion{logical = u64(uintptr(privBase)), size = privBytes})

			idx := 0
			for region in dep.image.regions {
				if .Write not_in region.flags do continue
				offset := syscalls.descriptor_offset(privateRegions[:], idx)
				dst := rawptr(uintptr(privBase) + uintptr(offset))
				mem.copy(dst, rawptr(uintptr(region.logical)), int(region.size))

				grantRegion := region
				grantRegion.phys = u64(uintptr(dst))
				append(&grantRegions, grantRegion)
				idx += 1
			}
		}
		importEditErr := syscalls.syscall_prot_domain_edit_userspace(handle, grantRegions[:], .Share)
		if importEditErr != .None do return handle, .ImportGrantFailed


		for entry in imp.entries {
			rva, exportFound := dep.image.exports[entry.nameHash]
			if !exportFound do return handle, .ExportNotFound
			slot := (^u64)(rawptr(uintptr(bc.base) + uintptr(entry.thunkRva)))
			slot^ = dep.base + u64(rva)
		}
	}


	area := (^userschedule.UserSaveArea)(uintptr(saveAreaAddr))
	entryRsp := stackAddr + PE_STACK_SIZE - WIN64_SHADOW_SPACE - RETURN_ADDRESS_SIZE
	userschedule.save_area_init(area, bc.base + u64(entryRva), entryRsp)
	area.gsBase = tebLogical
	if syscalls.syscall_grant_spawn_userspace(handle, cpu, area, weight, resumeEntry) != .None do return handle, .SpawnFailed

	return handle, .None
}
