package pe
import "../spinlock"
import "../userschedule"
import "core:mem"

Bytecode :: struct {
	base:  u64,
	image: PeImage,
}

Registry :: struct {
	data: map[string]Bytecode,
	lock: spinlock.Spinlock,
}

load :: proc(infos: ^userschedule.CpuInfoPage, data: []byte) -> (bc: Bytecode, ok: bool) {
	image, sections, parseErr := parse_pe(data)
	if parseErr != .None do return {}, false

	base, mapOk := pe_load_into_memory(infos, &image, sections[:], data)
	if !mapOk do return {}, false

	return Bytecode{base = base, image = image}, true
}

store :: proc(registry: ^Registry, name: string, bc: Bytecode) {
	spinlock.lock(&registry.lock)
	registry.data[name] = bc
	spinlock.unlock(&registry.lock)
}

get :: proc(registry: ^Registry, name: string) -> (bc: Bytecode, found: bool) {
	spinlock.lock(&registry.lock)
	bc, found = registry.data[name]
	spinlock.unlock(&registry.lock)
	return
}

register :: proc(
	infos: ^userschedule.CpuInfoPage,
	registry: ^Registry,
	name: string,
	data: []byte,
) -> (
	bc: Bytecode,
	ok: bool,
) {
	bc = load(infos, data) or_return
	store(registry, name, bc)
	return bc, true
}

