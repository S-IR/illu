package prove

import elf "../lib/elf"
import "core:bytes"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

SHIPPED_BASE :: 1 << 40
HARNESS_BASE :: 1 << 41
SEVERAL :: -1
SECTION_WRITABLE :: 1
SECTION_LOADED :: 2
SYMBOL_OBJECT :: 1

Object :: struct {
	name:       string,
	addr, size: u64,
}
Image :: struct {
	path:         string,
	file:         []byte,
	shdrs:        []elf.ElfShdr,
	base:         u64,
	fns:          []elf.Fn,
	fnNamed:      map[string]int,
	objects:      []Object,
	objectNamed:  map[string]int,
}

image_load :: proc(path: string, base: u64) -> (image: Image) {
	image.path = path
	readErr: os.Error
	image.file, readErr = os.read_entire_file(path, context.allocator)
	if readErr != nil do panic(fmt.tprintf("read %s: %s", path, os.error_string(readErr)))

	shdrs, shdrsErr := elf.read_sections(image.file)
	if shdrsErr != .None do panic(fmt.tprintf("read %s: %v", path, shdrsErr))
	image.shdrs = shdrs
	hdr, hdrOk := slice.to_type(image.file, elf.ElfHdr)
	assert(hdrOk)
	image.base = base if hdr.type == .Dyn else 0
	if base == HARNESS_BASE && hdr.type != .Dyn do panic(fmt.tprintf("%s: build the harness position independent", path))

	fns, fnsErr := elf.read_fns(image.file, shdrs)
	if fnsErr != .None do panic(fmt.tprintf("read fns of %s: %v", path, fnsErr))
	for &fn in fns do fn.addr += image.base
	slice.sort_by_key(fns[:], proc(fn: elf.Fn) -> u64 {return fn.addr})
	image.fns = fns[:]
	for fn, i in image.fns do image.fnNamed[fn.name] = SEVERAL if fn.name in image.fnNamed else i

	image.objects = image_read_objects(image)
	for object, i in image.objects do image.objectNamed[object.name] = SEVERAL if object.name in image.objectNamed else i
	return image
}
image_read_objects :: proc(image: Image) -> []Object {
	objects: [dynamic]Object
	for symTab in image.shdrs {
		if symTab.type != elf.SHT_SYMTAB do continue
		strTab := image.shdrs[symTab.link]
		strs := image.file[strTab.offset:][:strTab.size]
		for sym in slice.reinterpret([]elf.ElfSym, image.file[symTab.offset:][:symTab.size]) {
			if sym.info & 0xf != SYMBOL_OBJECT || sym.shndx == elf.SHN_UNDEF || sym.size == 0 do continue
			name := strs[sym.name:]
			append(&objects, Object{string(name[:bytes.index_byte(name, 0)]), sym.value + image.base, sym.size})
		}
	}
	slice.sort_by_key(objects[:], proc(object: Object) -> u64 {return object.addr})
	return objects[:]
}
image_fn_at :: proc(image: Image, addr: u64) -> (fn: elf.Fn, ok: bool) {
	after, _ := slice.binary_search_by(image.fns, addr, proc(fn: elf.Fn, addr: u64) -> slice.Ordering {
		return .Less if fn.addr <= addr else .Greater
	})
	if after == 0 do return {}, false
	fn = image.fns[after - 1]
	return fn, addr - fn.addr < u64(len(fn.code))
}
image_fn_named :: proc(image: Image, name: string) -> (fn: elf.Fn, ok: bool) {
	i := image.fnNamed[name] or_return
	if i == SEVERAL do return {}, false
	return image.fns[i], true
}
image_object_at :: proc(image: Image, addr: u64) -> (object: Object, ok: bool) {
	after, _ := slice.binary_search_by(image.objects, addr, proc(object: Object, addr: u64) -> slice.Ordering {
		return .Less if object.addr <= addr else .Greater
	})
	if after == 0 do return {}, false
	object = image.objects[after - 1]
	return object, addr - object.addr < object.size
}
image_object_named :: proc(image: Image, name: string) -> (object: Object, ok: bool) {
	i := image.objectNamed[name] or_return
	if i == SEVERAL do return {}, false
	return image.objects[i], true
}
image_section_at :: proc(image: Image, addr, size: u64) -> (section: elf.ElfShdr, ok: bool) {
	if addr < image.base do return {}, false
	at := addr - image.base
	for s in image.shdrs {
		if s.flags & SECTION_LOADED == 0 || at < s.addr do continue
		if at - s.addr <= s.size && size <= s.size - (at - s.addr) do return s, true
	}
	return {}, false
}
image_read_constant :: proc(image: Image, addr, size: u64) -> (data: []byte, ok: bool) {
	section := image_section_at(image, addr, size) or_return
	if section.flags & SECTION_WRITABLE != 0 || section.type == elf.SHT_NOBITS do return nil, false
	return image.file[section.offset + (addr - image.base - section.addr):][:size], true
}
fn_belongs_to_harness :: proc(name: string) -> bool {
	return(
		strings.has_prefix(name, "prove_") ||
		strings.contains(name, "_proofs::") ||
		strings.has_prefix(name, "runtime::") ||
		strings.has_prefix(name, "assume::") \
	)
}
