package kernel
import "../lib/shared"
import "../lib/spinlock"
import "../lib/syscalls"
import "base:intrinsics"
import "core:encoding/endian"
import "core:mem"
import "pmm"

syscall_contract_memory_access :: proc(dst, buf, bufLen, dirRaw: u64) -> (err: shared.Error) {
	caller := gs_read_cpustate().currentGrant.domain
	assert(caller != nil)

	if dirRaw > u64(max(syscalls.ContractAccessDir)) do return .InvalidDir
	dir := syscalls.ContractAccessDir(dirRaw)

	if bufLen == 0 || bufLen > syscalls.CONTRACT_ACCESS_MAX do return .InvalidSize
	if (bufLen == 4 || bufLen == 8) && dst % bufLen != 0 do return .InvalidAddress

	slotBuf: [syscalls.CONTRACT_ACCESS_MAX]byte
	#assert(size_of(slotBuf) < 2 * mem.Kilobyte)
	slot := slotBuf[:bufLen]
	spinlock.rw_read_lock(&caller.lock)
	defer spinlock.rw_read_unlock(&caller.lock)
	if dir == .Write && !user_copy_in_NO_LOCK(caller, slot, buf) do return .InvalidAddress
	if dir == .Read && !user_range_accessible_NO_LOCK(caller, buf, bufLen, true) do return .InvalidAddress
	{
		if !user_range_accessible_NO_LOCK(caller, dst, 1, false) do return .NotOwned
		if !user_range_accessible_NO_LOCK(caller, dst, bufLen, false) do return .OutOfBounds
		if dir == .Write && !user_range_accessible_NO_LOCK(caller, dst, bufLen, true) do return .Denied

		ptr := rawptr(uintptr(dst))
		switch dir {
		case .Write:
			switch bufLen {
			case 4:
				v, ok := endian.get_u32(slot, .Little)
				assert(ok)
				intrinsics.volatile_store((^u32)(ptr), v)
			case 8:
				v, ok := endian.get_u64(slot, .Little)
				assert(ok)
				intrinsics.volatile_store((^u64)(ptr), v)
			case:
				mem.copy(ptr, raw_data(slot), int(bufLen))
			}
		case .Read:
			switch bufLen {
			case 4:
				ok := endian.put_u32(slot, .Little, intrinsics.volatile_load((^u32)(ptr)))
				assert(ok)
			case 8:
				ok := endian.put_u64(slot, .Little, intrinsics.volatile_load((^u64)(ptr)))
				assert(ok)
			case:
				mem.copy(raw_data(slot), ptr, int(bufLen))
			}
		}

	}
	if dir == .Read {
		copied := user_copy_out_NO_LOCK(caller, buf, slot)
		assert(copied)
	}
	return .None
}

contract_validate :: proc(rules: []syscalls.ContractRule, isWrite: bool) -> bool {
	for rule, pc in rules {
		switch rule.op {
		case .Add, .Sub, .Shl, .Shr, .And:
			if rule.a >= 8 || rule.b >= 8 || rule.imm != 0 do return false
		case .Imm:
			if rule.a >= 8 || rule.b != 0 do return false
		case .Load8, .Load16, .Load32, .Load64, .Store64:
			if !isWrite do return false
			if rule.a >= 8 || rule.b != 0 do return false
			if rule.imm >= syscalls.CONTRACT_ACCESS_MAX do return false
		case .Jeq, .Jne, .Jlt, .Jge:
			if rule.a >= 8 || rule.b >= 8 do return false
			if rule.imm <= u64(pc) || rule.imm > u64(len(rules)) do return false
		case .Accept:
			if rule.a != 0 || rule.b != 0 || rule.imm != 0 do return false
		case .HasPermR, .HasPermW, .Pin:
			if rule.a >= 8 || rule.b >= 8 || rule.imm != 0 do return false
		case:
			return false
		}
	}
	return true
}

contract_run_NO_LOCK :: proc(
	rules: []syscalls.ContractRule,
	slot: []byte,
	dstOffset: u64,
	domain: ^ProtectionDomain,
	pins: []syscalls.RingPin,
) -> (
	ok: bool,
) {
	assert(len(slot) <= syscalls.CONTRACT_ACCESS_MAX)
	r: [8]u64
	r[0] = dstOffset
	r[1] = u64(len(slot))
	pinned := 0

	for pc := 0; pc < len(rules); {
		rule := rules[pc]
		assert(rule.a < 8 && rule.b < 8)
		next := pc + 1
		switch rule.op {
		case .Load8:
			if rule.imm + 1 > u64(len(slot)) do return false
			r[rule.a] = u64(slot[rule.imm])
		case .Load16:
			if rule.imm + 2 > u64(len(slot)) do return false
			v, got := endian.get_u16(slot[rule.imm:], .Little)
			assert(got)
			r[rule.a] = u64(v)
		case .Load32:
			if rule.imm + 4 > u64(len(slot)) do return false
			v, got := endian.get_u32(slot[rule.imm:], .Little)
			assert(got)
			r[rule.a] = u64(v)
		case .Load64:
			if rule.imm + 8 > u64(len(slot)) do return false
			v, got := endian.get_u64(slot[rule.imm:], .Little)
			assert(got)
			r[rule.a] = v
		case .Store64:
			if rule.imm + 8 > u64(len(slot)) do return false
			got := endian.put_u64(slot[rule.imm:], .Little, r[rule.a])
			assert(got)
		case .Imm:
			r[rule.a] = rule.imm
		case .Add:
			overflown: bool
			r[rule.a], overflown = intrinsics.overflow_add(r[rule.a], r[rule.b])
			if overflown do return false
		case .Sub:
			if r[rule.b] > r[rule.a] do return false
			r[rule.a] -= r[rule.b]
		case .Shl:
			if r[rule.b] >= 64 || (r[rule.a] << r[rule.b]) >> r[rule.b] != r[rule.a] do return false
			r[rule.a] <<= r[rule.b]
		case .Shr:
			if r[rule.b] >= 64 do return false
			r[rule.a] >>= r[rule.b]
		case .And:
			r[rule.a] &= r[rule.b]
		case .Jeq:
			if r[rule.a] == r[rule.b] do next = int(rule.imm)
		case .Jne:
			if r[rule.a] != r[rule.b] do next = int(rule.imm)
		case .Jlt:
			if r[rule.a] < r[rule.b] do next = int(rule.imm)
		case .Jge:
			if r[rule.a] >= r[rule.b] do next = int(rule.imm)
		case .HasPermR, .HasPermW:
			if !user_range_accessible_NO_LOCK(domain, r[rule.a], r[rule.b], rule.op == .HasPermW) do return false
		case .Accept:
			return true
		case .Pin:
			if !user_range_accessible_NO_LOCK(domain, r[rule.a], r[rule.b], false) do return false
			start := pmm.addr_round_down_to_page(r[rule.a])
			end := pmm.addr_round_up_to_page(r[rule.a] + r[rule.b])
			pins[pinned] = {start, end - start}
			pinned += 1
		case:
			unreachable()
		}
		assert(next > pc)
		pc = next
	}
	return false
}
