package elf

import "../shared"
import "core:bytes"
import "core:mem"
import "core:slice"
find_fn :: proc(file: []byte, name: string) -> (code: []byte, addr: u64, err: shared.Error) {

	hdr, ok := slice.to_type(file, ElfHdr)
	if !ok do return nil, 0, .ElfTooSmallFile

	if !is_valid_elf(hdr.eIdent) do return nil, 0, .ElfNotValid
	if !is_64bit(hdr.eIdent) do return nil, 0, .ElfNot64Bit
	if hdr.eIdent[ElfIdentIndex.DATA] != 1 do return nil, 0, .ElfNotLittleEndian
	if hdr.machine != .X86_64 do return nil, 0, .ElfWrongMachine
	if hdr.shentsize != size_of(ElfShdr) do return nil, 0, .ElfNotValid

	if !shared.assert(hdr.shoff <= u64(len(file)) && u64(hdr.shnum) * size_of(ElfShdr) <= u64(len(file)) - hdr.shoff) do return nil, 0, .ElfNotValid

	shdrs := slice.reinterpret([]ElfShdr, file[hdr.shoff:][:int(hdr.shnum) * size_of(ElfShdr)])
	symTab: ElfShdr
	found: bool
	for s in shdrs {
		if s.type != SHT_SYMTAB do continue
		if found do return nil, 0, .ElfNotValid

		found = true
		symTab = s
	}
	if !found do return nil, 0, .ElfNotValid

	if !shared.assert(symTab.offset <= u64(len(file)) && symTab.size <= u64(len(file)) - symTab.offset) do return nil, 0, .ElfNotValid
	if !shared.assert(symTab.entSize == size_of(ElfSym) && symTab.size % size_of(ElfSym) == 0) do return nil, 0, .ElfNotValid
	syms := slice.reinterpret([]ElfSym, file[symTab.offset:][:symTab.size])

	if !shared.assert(u64(symTab.link) < u64(hdr.shnum)) do return nil, 0, .ElfNotValid
	strTab := shdrs[symTab.link]
	if !shared.assert(strTab.type == SHT_STRTAB) do return nil, 0, .ElfNotValid

	if !shared.assert(strTab.offset <= u64(len(file)) && strTab.size <= u64(len(file)) - strTab.offset) do return nil, 0, .ElfNotValid

	strs := file[strTab.offset:][:strTab.size]
	for sym in syms {
		if !shared.assert(u64(sym.name) < strTab.size) do return nil, 0, .ElfNotValid
		s := strs[sym.name:]
		zeroIdx := bytes.index_byte(s, 0)
		if zeroIdx == -1 do return nil, 0, .ElfNotValid
		if string(s[:zeroIdx]) == name && sym.info & 0xf == STT_FUNC {
			if !shared.assert(SHN_UNDEF < sym.shndx) do return nil, 0, .ElfNotValid
			if !shared.assert(sym.shndx < SHN_LORESERVE) do return nil, 0, .ElfNotValid
			if !shared.assert(sym.shndx < hdr.shnum) do return nil, 0, .ElfNotValid

			sec := shdrs[sym.shndx]
			if !shared.assert(sec.type != SHT_NOBITS) do return nil, 0, .ElfNotValid
			if !shared.assert(sec.offset <= u64(len(file)) && sec.size <= u64(len(file)) - sec.offset) do return nil, 0, .ElfNotValid


			off := sym.value
			if hdr.type != .Rel {
				if !shared.assert(sym.value >= sec.addr) do return nil, 0, .ElfNotValid
				off = sym.value - sec.addr
			}

			if !shared.assert(off <= sec.size && sym.size <= sec.size - off) do return nil, 0, .ElfNotValid
			code = file[sec.offset + off:][:sym.size]
			addr = sym.value
			return
		}
	}

	return nil, 0, .ElfDidNotFindFn
}
