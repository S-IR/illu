package nvme
import "../shared"
import "../syscalls"
import "base:intrinsics"
import "core:math"
NVME_PHASE_OFFSET :: offset_of(Completion, status) + 2

FLAGS_OFFSET :: 1
CID_OFFSET :: 2
MPTR_OFFSET :: 16

PRELUDE_RULES :: 16
IO_RULES :: 96
LIST_LOOP_RULES :: 48
FLUSH_RULES :: 3
CONTRACT_RULES :: PRELUDE_RULES + 2 * IO_RULES + FLUSH_RULES
LIST_PAGE_ENTRIES :: shared.PAGE_SIZE / 8 - 1

@(private)
ZERO :: 7
@(private)
TMP :: 2
@(private)
CMP :: 3
@(private)
ADDR :: 4
@(private)
SIZE :: 5
@(private)
OPCODE :: 6
@(private)
SRC :: ADDR
@(private)
ENTRIES :: SIZE
@(private)
DST :: OPCODE
@(private)
ROOM :: 0
@(private)
RUN :: 1

ContractRules :: [dynamic; CONTRACT_RULES]syscalls.ContractRule

@(private)
emit :: proc(c: ^ContractRules, rule: syscalls.ContractRule) -> (at: int) {
	appended := append(c, rule)
	assert(appended == 1)
	return len(c) - 1
}

@(private)
jumps_land_here :: proc(c: ^ContractRules, jumps: ..int) {
	for j in jumps {
		assert(j < len(c))
		assert(c[j].op == .Jeq || c[j].op == .Jne || c[j].op == .Jlt || c[j].op == .Jge)
		assert(c[j].imm == 0)
		c[j].imm = u64(len(c))
	}
}

contract_rules :: proc(
	nsid, lbaSize: u32,
	diskBase, blockCount, maxTransfer: u64,
) -> (
	c: ContractRules,
	steps: u64,
) {
	assert(nsid != 0)
	assert(math.is_power_of_two(int(lbaSize)))
	assert(lbaSize >= 512 && lbaSize <= 4096)
	assert(diskBase % shared.PAGE_SIZE == 0)
	assert(blockCount > 0)
	assert(maxTransfer >= shared.PAGE_SIZE && maxTransfer % shared.PAGE_SIZE == 0)
	diskBytes, mulOverflown := intrinsics.overflow_mul(u64(lbaSize), blockCount)
	assert(!mulOverflown)
	diskEnd, addOverflown := intrinsics.overflow_add(diskBase, diskBytes)
	assert(!addOverflown)
	disk := DiskWindow {
		base  = diskBase,
		end   = diskEnd,
		shift = u64(intrinsics.count_trailing_zeros(lbaSize)),
	}

	emit(&c, {op = .Imm, a = ZERO, imm = 0})

	emit(&c, {op = .Load8, a = TMP, imm = FLAGS_OFFSET})
	flagsSet := emit(&c, {op = .Jne, a = TMP, b = ZERO})

	emit(&c, {op = .Load32, a = TMP, imm = u64(offset_of(Command, namespaceId))})
	emit(&c, {op = .Imm, a = CMP, imm = u64(nsid)})
	wrongNamespace := emit(&c, {op = .Jne, a = TMP, b = CMP})

	emit(&c, {op = .Load64, a = TMP, imm = MPTR_OFFSET})
	metadataSet := emit(&c, {op = .Jne, a = TMP, b = ZERO})

	emit(&c, {op = .Load8, a = OPCODE, imm = 0})
	emit(&c, {op = .Imm, a = CMP, imm = u64(IoOpcode.Flush)})
	isFlush := emit(&c, {op = .Jeq, a = OPCODE, b = CMP})
	emit(&c, {op = .Imm, a = CMP, imm = u64(IoOpcode.Read)})
	isRead := emit(&c, {op = .Jeq, a = OPCODE, b = CMP})
	emit(&c, {op = .Imm, a = CMP, imm = u64(IoOpcode.Write)})
	isWrite := emit(&c, {op = .Jeq, a = OPCODE, b = CMP})
	unknownOpcode := emit(&c, {op = .Jeq, a = ZERO, b = ZERO})

	assert(len(c) == PRELUDE_RULES)
	jumps_land_here(&c, isRead)
	readDenies := io_rules(&c, disk, .HasPermR, .HasPermW)

	jumps_land_here(&c, isWrite)
	writeDenies := io_rules(&c, disk, .HasPermW, .HasPermR)

	jumps_land_here(&c, isFlush)
	emit(&c, {op = .Load64, a = TMP, imm = u64(offset_of(Command, dataAddr))})
	flushWithData := emit(&c, {op = .Jne, a = TMP, b = ZERO})
	emit(&c, {op = .Accept})

	jumps_land_here(&c, flagsSet, wrongNamespace, metadataSet, unknownOpcode, flushWithData)
	jumps_land_here(&c, ..readDenies[:])
	jumps_land_here(&c, ..writeDenies[:])
	assert(len(c) == CONTRACT_RULES)
	links := list_entries_max(maxTransfer) / LIST_PAGE_ENTRIES + 1
	passes := 2 * links + 1
	return c, CONTRACT_RULES + passes * LIST_LOOP_RULES
}

list_entries_max :: proc "contextless" (maxTransfer: u64) -> u64 {
	return maxTransfer / shared.PAGE_SIZE
}

@(private)
DiskWindow :: struct {
	base, end, shift: u64,
}

@(private)
io_rules :: proc(
	c: ^ContractRules,
	disk: DiskWindow,
	diskPerm, ramPerm: syscalls.ContractOp,
) -> (
	denies: [4]int,
) {
	assert(diskPerm == .HasPermR || diskPerm == .HasPermW)
	assert(ramPerm == .HasPermR || ramPerm == .HasPermW)
	assert(diskPerm != ramPerm)
	listOp: syscalls.ContractOp = .ListW if ramPerm == .HasPermW else .ListR
	assert(disk.base < disk.end)
	assert(disk.shift >= 9 && disk.shift <= 12)
	start := len(c)
	defer assert(len(c) - start == IO_RULES)

	emit(c, {op = .Load16, a = SIZE, imm = u64(offset_of(Command, args) + offset_of(IoArgs, blockCountMinus1))})
	emit(c, {op = .Imm, a = CMP, imm = 1})
	emit(c, {op = .Add, a = SIZE, b = CMP})
	emit(c, {op = .Imm, a = CMP, imm = disk.shift})
	emit(c, {op = .Shl, a = SIZE, b = CMP})

	emit(c, {op = .Load64, a = ADDR, imm = u64(offset_of(Command, args) + offset_of(IoArgs, startBlock))})
	emit(c, {op = .Shl, a = ADDR, b = CMP})
	emit(c, {op = .Imm, a = TMP, imm = disk.base})
	emit(c, {op = .Add, a = ADDR, b = TMP})

	emit(c, {op = .Imm, a = TMP, imm = 0})
	emit(c, {op = .Add, a = TMP, b = ADDR})
	emit(c, {op = .Add, a = TMP, b = SIZE})
	emit(c, {op = .Imm, a = CMP, imm = disk.end})
	denies[0] = emit(c, {op = .Jlt, a = CMP, b = TMP})
	emit(c, {op = diskPerm, a = ADDR, b = SIZE})

	emit(c, {op = .Load64, a = ADDR, imm = u64(offset_of(Command, dataAddr))})
	emit(c, {op = .Imm, a = TMP, imm = shared.PAGE_SIZE - 1})
	emit(c, {op = .And, a = TMP, b = ADDR})
	emit(c, {op = .Imm, a = CMP, imm = shared.PAGE_SIZE})
	emit(c, {op = .Sub, a = CMP, b = TMP})
	twoPages := emit(c, {op = .Jlt, a = CMP, b = SIZE})

	emit(c, {op = ramPerm, a = ADDR, b = SIZE})
	emit(c, {op = .Pin, a = ADDR, b = SIZE})
	emit(c, {op = .Accept})

	jumps_land_here(c, twoPages)
	emit(c, {op = ramPerm, a = ADDR, b = CMP})
	emit(c, {op = .Pin, a = ADDR, b = CMP})
	emit(c, {op = .Sub, a = SIZE, b = CMP})
	emit(c, {op = .Imm, a = CMP, imm = shared.PAGE_SIZE})
	isList := emit(c, {op = .Jlt, a = CMP, b = SIZE})

	emit(c, {op = .Load64, a = ADDR, imm = u64(offset_of(Command, dataAddr2))})
	emit(c, {op = .Imm, a = TMP, imm = shared.PAGE_SIZE - 1})
	emit(c, {op = .And, a = TMP, b = ADDR})
	denies[1] = emit(c, {op = .Jne, a = TMP, b = ZERO})
	emit(c, {op = ramPerm, a = ADDR, b = SIZE})
	emit(c, {op = .Pin, a = ADDR, b = SIZE})
	emit(c, {op = .Accept})

	jumps_land_here(c, isList)
	emit(c, {op = .Load64, a = SRC, imm = u64(offset_of(Command, dataAddr2))})
	emit(c, {op = .Imm, a = TMP, imm = 7})
	emit(c, {op = .And, a = TMP, b = SRC})
	denies[2] = emit(c, {op = .Jne, a = TMP, b = ZERO})
	emit(c, {op = .Imm, a = TMP, imm = shared.PAGE_SIZE - 1})
	emit(c, {op = .Add, a = ENTRIES, b = TMP})
	emit(c, {op = .Imm, a = TMP, imm = u64(intrinsics.count_trailing_zeros(shared.PAGE_SIZE))})
	emit(c, {op = .Shr, a = ENTRIES, b = TMP})
	emit(c, {op = .ListBase, a = DST})
	emit(c, {op = .Store64, a = DST, imm = u64(offset_of(Command, dataAddr2))})

	loop := len(c)
	page_offset(c, ROOM, SRC)
	slots_before_link(c, RUN, ROOM)
	page_offset(c, CMP, DST)
	slots_before_link(c, ROOM, CMP)
	runFits := emit(c, {op = .Jlt, a = RUN, b = ROOM})
	emit(c, {op = .Imm, a = RUN, imm = 0})
	emit(c, {op = .Add, a = RUN, b = ROOM})
	jumps_land_here(c, runFits)

	emit(c, {op = .Imm, a = TMP, imm = 1})
	emit(c, {op = .Add, a = TMP, b = RUN})
	isLastRun := emit(c, {op = .Jge, a = TMP, b = ENTRIES})
	emit(c, {op = listOp, a = SRC, b = RUN, imm = DST})
	emit(c, {op = .Sub, a = ENTRIES, b = RUN})

	page_offset(c, ROOM, SRC)
	emit(c, {op = .Imm, a = TMP, imm = shared.PAGE_SIZE - 8})
	srcNotAtLink := emit(c, {op = .Jne, a = ROOM, b = TMP})
	emit(c, {op = .Ld64, a = SRC, b = SRC})
	emit(c, {op = .Imm, a = TMP, imm = shared.PAGE_SIZE - 1})
	emit(c, {op = .And, a = TMP, b = SRC})
	denies[3] = emit(c, {op = .Jne, a = TMP, b = ZERO})
	jumps_land_here(c, srcNotAtLink)

	page_offset(c, ROOM, DST)
	emit(c, {op = .Imm, a = TMP, imm = shared.PAGE_SIZE - 8})
	emit(c, {op = .Jne, a = ROOM, b = TMP, imm = u64(loop)})
	emit(c, {op = .Imm, a = TMP, imm = 8})
	emit(c, {op = .Imm, a = ROOM, imm = 0})
	emit(c, {op = .Add, a = ROOM, b = DST})
	emit(c, {op = .Add, a = ROOM, b = TMP})
	emit(c, {op = .StList, a = ROOM, b = DST})
	emit(c, {op = .Imm, a = DST, imm = 0})
	emit(c, {op = .Add, a = DST, b = ROOM})
	emit(c, {op = .Jeq, a = ZERO, b = ZERO, imm = u64(loop)})
	assert(len(c) - loop == LIST_LOOP_RULES)

	jumps_land_here(c, isLastRun)
	emit(c, {op = listOp, a = SRC, b = ENTRIES, imm = DST})
	emit(c, {op = .Accept})
	return denies
}

@(private)
page_offset :: proc(c: ^ContractRules, dst, addr: u8) {
	assert(dst != TMP && addr != TMP && dst != addr)
	emit(c, {op = .Imm, a = TMP, imm = shared.PAGE_SIZE - 1})
	emit(c, {op = .Imm, a = dst, imm = 0})
	emit(c, {op = .Add, a = dst, b = addr})
	emit(c, {op = .And, a = dst, b = TMP})
}

@(private)
slots_before_link :: proc(c: ^ContractRules, dst, offset: u8) {
	assert(dst != TMP && offset != TMP && dst != offset)
	emit(c, {op = .Imm, a = dst, imm = shared.PAGE_SIZE - 8})
	emit(c, {op = .Sub, a = dst, b = offset})
	emit(c, {op = .Imm, a = TMP, imm = 3})
	emit(c, {op = .Shr, a = dst, b = TMP})
}

ring_desc :: proc(
	info: QueueInfo,
	authority: u64,
	authorityPages: u64,
	rules: []syscalls.ContractRule,
	steps: u64,
) -> syscalls.RingDesc {
	assert(authority != 0 && authority % shared.PAGE_SIZE == 0)
	assert(authorityPages >= 1 && authorityPages < u64(info.depth))
	assert(len(rules) > 0)
	assert(steps >= u64(len(rules)))
	cq := u64(uintptr(info.cq))
	entries := list_entries_max(info.maxTransfer)
	assert(entries >= 1)
	listPages := (entries + LIST_PAGE_ENTRIES - 1) / LIST_PAGE_ENTRIES if entries >= 2 else 0

	return {
		authority = authority,
		sq = {
			phys = u64(uintptr(info.sq)),
			entrySize = size_of(Command),
			depth = u64(info.depth),
			doorbell = u64(uintptr(info.sqDoorbell)),
			tokenOffset = CID_OFFSET,
		},
		cq = {
			phys = cq,
			entrySize = size_of(Completion),
			depth = u64(info.depth),
			doorbell = u64(uintptr(info.cqDoorbell)),
			tokenOffset = u64(offset_of(Completion, status)),
			phaseOffset = u64(NVME_PHASE_OFFSET),
			phaseBit = 0,
			statusOffset = u64(NVME_PHASE_OFFSET),
		},
		authorityPages = authorityPages,
		rulesPtr = u64(uintptr(raw_data(rules))),
		rulesCount = u64(len(rules)),
		steps = steps,
		pinsPerEntry = 1 + entries,
		listPages = listPages,
	}
}
