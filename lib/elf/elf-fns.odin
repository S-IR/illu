package elf

import "../shared"
import "core:bytes"
import "core:slice"

Fn :: struct {
	name: string,
	addr: u64,
	code: []byte,
}

read_sections :: proc(file: []byte) -> (shdrs: []ElfShdr, err: shared.Error) {
	hdr, ok := slice.to_type(file, ElfHdr)
	if !ok do return nil, .ElfTooSmallFile

	if !is_valid_elf(hdr.eIdent) do return nil, .ElfNotValid
	if !is_64bit(hdr.eIdent) do return nil, .ElfNot64Bit
	if hdr.eIdent[ElfIdentIndex.DATA] != 1 do return nil, .ElfNotLittleEndian
	if hdr.machine != .X86_64 do return nil, .ElfWrongMachine
	if hdr.type != .Exec && hdr.type != .Dyn do return nil, .ElfNotValid
	if hdr.shentsize != size_of(ElfShdr) do return nil, .ElfNotValid

	if !shared.assert(hdr.shoff <= u64(len(file)) && u64(hdr.shnum) * size_of(ElfShdr) <= u64(len(file)) - hdr.shoff) do return nil, .ElfNotValid
	shdrs = slice.reinterpret([]ElfShdr, file[hdr.shoff:][:int(hdr.shnum) * size_of(ElfShdr)])

	for s in shdrs {
		if s.type == SHT_NOBITS do continue
		if !shared.assert(s.offset <= u64(len(file)) && s.size <= u64(len(file)) - s.offset) do return nil, .ElfNotValid
	}
	return shdrs, .None
}

read_addr :: proc(file: []byte, shdrs: []ElfShdr, addr, size: u64) -> (data: []byte, ok: bool) {
	for s in shdrs {
		if s.type == SHT_NOBITS || s.addr == 0 || addr < s.addr do continue
		off := addr - s.addr
		if off <= s.size && size <= s.size - off do return file[s.offset + off:][:size], true
	}
	return nil, false
}

read_fns :: proc(file: []byte, shdrs: []ElfShdr) -> (fns: [dynamic]Fn, err: shared.Error) {
	symTab: ElfShdr
	found: bool
	for s in shdrs {
		if s.type != SHT_SYMTAB do continue
		if found do return nil, .ElfNotValid
		found = true
		symTab = s
	}
	if !found do return nil, .ElfNotValid
	if !shared.assert(symTab.entSize == size_of(ElfSym) && symTab.size % size_of(ElfSym) == 0) do return nil, .ElfNotValid
	syms := slice.reinterpret([]ElfSym, file[symTab.offset:][:symTab.size])

	if !shared.assert(int(symTab.link) < len(shdrs)) do return nil, .ElfNotValid
	strTab := shdrs[symTab.link]
	if !shared.assert(strTab.type == SHT_STRTAB) do return nil, .ElfNotValid
	strs := file[strTab.offset:][:strTab.size]

	for sym in syms {
		if sym.info & 0xf != STT_FUNC || sym.shndx == SHN_UNDEF || sym.size == 0 do continue
		if !shared.assert(sym.shndx < SHN_LORESERVE && int(sym.shndx) < len(shdrs)) do return nil, .ElfNotValid
		sec := shdrs[sym.shndx]
		if !shared.assert(sec.type != SHT_NOBITS && sym.value >= sec.addr) do return nil, .ElfNotValid
		off := sym.value - sec.addr
		if !shared.assert(off <= sec.size && sym.size <= sec.size - off) do return nil, .ElfNotValid

		if !shared.assert(u64(sym.name) < strTab.size) do return nil, .ElfNotValid
		name := strs[sym.name:]
		zeroIdx := bytes.index_byte(name, 0)
		if zeroIdx == -1 do return nil, .ElfNotValid
		append(&fns, Fn{string(name[:zeroIdx]), sym.value, file[sec.offset + off:][:sym.size]})
	}
	return fns, .None
}
