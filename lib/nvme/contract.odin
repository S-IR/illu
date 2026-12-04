package nvme
import "../shared"
import "../syscalls"
import "core:math"
NVME_PHASE_OFFSET :: offset_of(Completion, status) + 2

FLAGS_OFFSET :: 1
CID_OFFSET :: 2
MPTR_OFFSET :: 16

CONTRACT_RULES_MAX :: 64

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

ContractRules :: struct {
	rules: [CONTRACT_RULES_MAX]syscalls.ContractRule,
	count: int,
}

@(private)
emit :: proc(c: ^ContractRules, rule: syscalls.ContractRule) -> (at: int) {
	assert(c.count < len(c.rules))
	c.rules[c.count] = rule
	c.count += 1
	return c.count - 1
}

@(private)
jumps_land_here :: proc(c: ^ContractRules, jumps: ..int) {
	for j in jumps {
		assert(j < c.count)
		assert(c.rules[j].op == .Jeq || c.rules[j].op == .Jne || c.rules[j].op == .Jlt || c.rules[j].op == .Jge)
		assert(c.rules[j].imm == 0)
		c.rules[j].imm = u64(c.count)
	}
}

contract_rules :: proc(nsid, lbaSize: u32, lo, hi: u64) -> (c: ContractRules) {
	assert(nsid != 0)
	assert(math.is_power_of_two(int(lbaSize)))
	assert(lbaSize >= 512 && lbaSize <= 4096)
	assert(lo < hi)

	emit(&c, {op = .Imm, a = ZERO, imm = 0})

	emit(&c, {op = .Load8, a = TMP, imm = FLAGS_OFFSET})
	flagsSet := emit(&c, {op = .Jne, a = TMP, b = ZERO})

	emit(&c, {op = .Load32, a = TMP, imm = u64(offset_of(Command, namespaceId))})
	emit(&c, {op = .Imm, a = CMP, imm = u64(nsid)})
	wrongNamespace := emit(&c, {op = .Jne, a = TMP, b = CMP})

	emit(&c, {op = .Load64, a = TMP, imm = MPTR_OFFSET})
	metadataSet := emit(&c, {op = .Jne, a = TMP, b = ZERO})

	emit(&c, {op = .Load64, a = TMP, imm = u64(offset_of(Command, dataAddr2))})
	prp2Set := emit(&c, {op = .Jne, a = TMP, b = ZERO})

	emit(&c, {op = .Load64, a = ADDR, imm = u64(offset_of(Command, dataAddr))})
	emit(&c, {op = .Load8, a = OPCODE, imm = 0})
	emit(&c, {op = .Imm, a = CMP, imm = u64(IoOpcode.Flush)})
	isFlush := emit(&c, {op = .Jeq, a = OPCODE, b = CMP})

	emit(&c, {op = .Load16, a = TMP, imm = u64(offset_of(Command, args) + offset_of(IoArgs, blockCountMinus1))})
	multiBlock := emit(&c, {op = .Jne, a = TMP, b = ZERO})

	emit(&c, {op = .Load64, a = TMP, imm = u64(offset_of(Command, args) + offset_of(IoArgs, startBlock))})
	emit(&c, {op = .Imm, a = CMP, imm = lo})
	belowLo := emit(&c, {op = .Jlt, a = TMP, b = CMP})
	emit(&c, {op = .Imm, a = CMP, imm = hi})
	aboveHi := emit(&c, {op = .Jge, a = TMP, b = CMP})

	emit(&c, {op = .Imm, a = CMP, imm = shared.PAGE_SIZE - 1})
	emit(&c, {op = .And, a = CMP, b = ADDR})
	unaligned := emit(&c, {op = .Jne, a = CMP, b = ZERO})

	emit(&c, {op = .Imm, a = SIZE, imm = u64(lbaSize)})
	emit(&c, {op = .Imm, a = CMP, imm = u64(IoOpcode.Read)})
	isRead := emit(&c, {op = .Jeq, a = OPCODE, b = CMP})
	emit(&c, {op = .Imm, a = CMP, imm = u64(IoOpcode.Write)})
	isWrite := emit(&c, {op = .Jeq, a = OPCODE, b = CMP})
	unknownOpcode := emit(&c, {op = .Jeq, a = ZERO, b = ZERO})

	jumps_land_here(&c, isRead)
	emit(&c, {op = .HasPermW, a = ADDR, b = SIZE})
	emit(&c, {op = .Pin, a = ADDR, b = SIZE})
	emit(&c, {op = .Accept})

	jumps_land_here(&c, isWrite)
	emit(&c, {op = .HasPermR, a = ADDR, b = SIZE})
	emit(&c, {op = .Pin, a = ADDR, b = SIZE})
	emit(&c, {op = .Accept})

	jumps_land_here(&c, isFlush)
	flushWithData := emit(&c, {op = .Jne, a = ADDR, b = ZERO})
	emit(&c, {op = .Accept})

	jumps_land_here(
		&c,
		flagsSet,
		wrongNamespace,
		metadataSet,
		prp2Set,
		multiBlock,
		belowLo,
		aboveHi,
		unaligned,
		unknownOpcode,
		flushWithData,
	)
	return c
}
ring_desc :: proc(
	info: QueueInfo,
	authority: u64,
	authorityPages: u64,
	rules: []syscalls.ContractRule,
	pinsPerEntry: u64,
) -> syscalls.RingDesc {
	assert(authority != 0 && authority % shared.PAGE_SIZE == 0)
	assert(authorityPages >= 1 && authorityPages < u64(info.depth))
	assert(len(rules) > 0)
	cq := u64(uintptr(info.cq))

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
		pinsPerEntry = pinsPerEntry,
	}
}
