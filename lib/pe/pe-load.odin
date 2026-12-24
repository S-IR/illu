package pe
import "../alloc"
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
	infos: ^userschedule.CpuInfoPage,
	image: ^PeImage,
	sections: []PeSection,
	data: []byte,
) -> (
	actualBase: u64,
	ok: bool,
) {
	imageBytes, alignOk := align_up(u64(image.sizeOfImage), shared.PAGE_SIZE)
	if !alignOk do return 0, false
	imagePages := imageBytes / shared.PAGE_SIZE

	base, claimErr := alloc.pages_claim(infos, imagePages, {.Present, .Write}, u64(uintptr(raw_data(data))))
	if claimErr != .None do return 0, false
	defer if !ok {
		releaseErr := alloc.pages_release(base, imagePages)
		assert(releaseErr == .None)
	}

	actualBase = base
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
	apply_relocations(image, rawptr(uintptr(base)), delta)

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

ParentCopy :: struct {
	phys, pages: u64,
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
	infos: ^userschedule.CpuInfoPage,
	registry: ^Registry,
	bc: ^Bytecode,
	entryRva: u32,
	cpu: u32,
	weight: u64,
) -> (
	handle: int = -1,
	err: PeRunError,
) {
	if entryRva == 0 do return handle, .NoEntryPoint

	createErr: shared.Error
	handle, createErr = alloc.domain_create(infos, bc.image.regions[:], bc.base)
	if createErr != .None do return -1, .DomainCreateFailed
	defer if err != .None do syscalls.syscall_prot_domain_destroy_userspace(handle)

	ntdll, ntdllFound := get(registry, "ntdll.dll")
	if !ntdllFound do return handle, .ResumeEntryNotFound
	resumeRva, resumeFound := ntdll.image.exports[pe_name_hash("user_resume")]
	if !resumeFound do return handle, .ResumeEntryNotFound
	resumeEntry := ntdll.base + u64(resumeRva)

	parentCopies := make([dynamic]ParentCopy, context.temp_allocator)
	defer for parentCopy in parentCopies {
		releaseErr := alloc.pages_release(parentCopy.phys, parentCopy.pages)
		assert(releaseErr == .None)
	}

	GUARD_PAGES :: 1
	TEB_PAGES :: 1
	SAVE_AREA_PAGES :: 1
	THREAD_PAGES :: GUARD_PAGES + PE_STACK_SIZE / shared.PAGE_SIZE + TEB_PAGES + SAVE_AREA_PAGES
	guardAddr, claimErr := alloc.pages_claim(infos, THREAD_PAGES, {.Present, .Write, .NX}, bc.base)
	if claimErr != .None do return handle, .StackAllocFailed
	append(&parentCopies, ParentCopy{guardAddr, THREAD_PAGES})

	stackAddr := guardAddr + GUARD_PAGES * shared.PAGE_SIZE
	tebLogical := stackAddr + PE_STACK_SIZE
	pebLogical := tebLogical + shared.PAGE_SIZE / 2

	(^u64)(rawptr(uintptr(tebLogical + 0x30)))^ = tebLogical
	(^u64)(rawptr(uintptr(tebLogical + 0x60)))^ = pebLogical
	(^u64)(rawptr(uintptr(pebLogical + 0x10)))^ = bc.base
	(^u64)(rawptr(uintptr(pebLogical + userschedule.PEB_SHARED_MEMORY_OFFSET)))^ = u64(uintptr(infos))
	saveAreaAddr := tebLogical + TEB_PAGES * shared.PAGE_SIZE
	memRegions := [?]syscalls.MemRegion {
		{
			phys = stackAddr,
			logical = stackAddr,
			size = PE_STACK_SIZE,
			pageSize = ._4KB,
			flags = {.Present, .User, .Write, .NX},
		},
		{
			phys = tebLogical,
			logical = tebLogical,
			size = shared.PAGE_SIZE,
			pageSize = ._4KB,
			flags = {.Present, .User, .Write, .NX},
		},
		{
			phys = saveAreaAddr,
			logical = saveAreaAddr,
			size = shared.PAGE_SIZE,
			pageSize = ._4KB,
			flags = {.Present, .User, .Write, .NX},
		},
	}
	editErr := alloc.domain_edit(infos, handle, memRegions[:], .Add, bc.base)
	if editErr != .None do return handle, .StackGrantFailed


	for imp in bc.image.imports {
		dep, found := get(registry, imp.dll)
		if !found do return handle, .ImportNotFound


		grantRegions := make(
			[dynamic]syscalls.MemRegion,
			0,
			len(dep.image.regions),
			context.temp_allocator,
		)

		for region in dep.image.regions {
			if .Write not_in region.flags {
				append(&grantRegions, region)
				continue
			}
			pages := region.size / shared.PAGE_SIZE
			copyPhys, copyErr := alloc.pages_claim(infos, pages, region.flags, region.phys)
			if copyErr != .None do return handle, .ImportGrantFailed
			append(&parentCopies, ParentCopy{copyPhys, pages})
			mem.copy(rawptr(uintptr(copyPhys)), rawptr(uintptr(region.logical)), int(region.size))

			grantRegion := region
			grantRegion.phys = copyPhys
			append(&grantRegions, grantRegion)
		}
		importEditErr := alloc.domain_edit(infos, handle, grantRegions[:], .Add, bc.base)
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
