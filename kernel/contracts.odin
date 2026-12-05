package kernel
import "../lib/shared"
import "../lib/syscalls"
import "base:intrinsics"
import "core:encoding/endian"
import "core:mem"
import "pmm"
import "print"

ContractRules :: struct {
	using object: KernelObject,
	r, w:         []syscalls.ContractRule,
	steps:        u64,
	base, size:   u64,
	mem:          PhysRange,
}
#assert(offset_of(ContractRules, object) == 0)
#assert(size_of(ContractRules) <= syscalls.CONTRACT_HEADER_BYTES)
#assert(syscalls.CONTRACT_HEADER_BYTES % align_of(syscalls.ContractRule) == 0)

syscall_contract_create :: proc(
	handle: int,
	phys, size, descPtr: u64,
) -> (
	info: u64,
	err: shared.Error,
) {
	caller := gs_read_cpustate().currentGrant.domain
	assert(caller != nil)

	if phys % shared.PAGE_SIZE != 0 || size % shared.PAGE_SIZE != 0 do return 0, .InvalidRegion
	if _, ok := user_range_end(phys, size); !ok do return 0, .InvalidRegion

	desc: [1]syscalls.ContractDesc
	if !user_copy_in(caller, desc[:], descPtr) do return 0, .InvalidAddress
	d := desc[0]
	if d.rCount == 0 && d.wCount == 0 do return 0, .InvalidRules
	if d.steps == 0 do return 0, .InvalidRules
	memSize, sizeOk := syscalls.contract_mem_bytes(d.rCount, d.wCount)
	if !sizeOk || memSize != d.memSize do return 0, .InvalidRules
	if ranges_overlap({phys, size}, {d.memPtr, memSize}) do return 0, .InvalidRegion

	target, pinned := protdomain_resolve_target(handle, caller) or_return
	defer if pinned do domain_unpin(target)
	domains_write_lock(caller, target)
	defer domains_write_unlock(caller, target)
	if !domain_live_NO_LOCK(target) do return 0, .InvalidHandle

	need := HoldNeeds{.Ram}
	if d.wCount > 0 do need += {.Write}
	if !range_held_NO_LOCK(caller, phys, size, need) do return 0, .NotOwned
	if slotsInfo, slotsErr := slots_free_NO_LOCK(target, phys, size, 0); slotsErr != .None do return slotsInfo, slotsErr
	kernel_take_check_NO_LOCK(caller, d.memPtr, memSize) or_return

	zero_phys(d.memPtr, memSize)
	rules := (^ContractRules)(pmm.phys_to_ptr(d.memPtr))
	all := ([^]syscalls.ContractRule)(
		pmm.phys_to_ptr(d.memPtr + syscalls.CONTRACT_HEADER_BYTES),
	)[:d.rCount +
	d.wCount]
	r, w := all[:d.rCount], all[d.rCount:]
	if !rules_copy_in_NO_LOCK(caller, r, d.rPtr) || !rules_copy_in_NO_LOCK(caller, w, d.wPtr) do return 0, .InvalidAddress
	if !contract_validate(r, false) || !contract_validate(w, true) do return 0, .InvalidRules

	kernel_give_NO_LOCK(caller, d.memPtr, memSize)
	rules^ = {
		object = {kind = .Contract, entries = size / shared.PAGE_SIZE},
		r      = r,
		w      = w,
		steps  = d.steps,
		base   = phys,
		size   = size,
		mem    = {d.memPtr, memSize},
	}
	for page := phys; page < phys + size; page += shared.PAGE_SIZE {
		slot, _, state := pmm.slot_find(target.pml4, page, 0)
		assert(state == .Free)
		slot^ = pmm.entry_with_object(d.memPtr)
	}
	pmm.refs_take(&kernelState.pmm, phys, size)
	return 0, .None
}

rules_copy_in_NO_LOCK :: proc "contextless" (
	domain: ^ProtectionDomain,
	dst: []syscalls.ContractRule,
	src: u64,
) -> bool {
	return len(dst) == 0 || user_copy_in_NO_LOCK(domain, dst, src)
}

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
	if dir == .Write && !user_copy_in(caller, slot, buf) do return .InvalidAddress
	{
		domain_read_lock(caller)

		end, inRange := user_range_end(dst, bufLen)
		if !inRange do return .NotOwned
		leaf, found := pmm.leaf_find(caller.pml4, dst)
		if !found do return .NotOwned
		if object := pmm.entry_object(leaf.slot^); object != 0 {
			if object_at(object).kind != .Contract do return .NotOwned
			last, lastFound := pmm.leaf_find(caller.pml4, end - 1)
			if !lastFound || pmm.entry_object(last.slot^) != object do return .OutOfBounds
			rules := (^ContractRules)(object_at(object))
			ruleset := rules.w if dir == .Write else rules.r
			if len(ruleset) == 0 do return .Denied
			if _, ok := contract_run_NO_LOCK(ruleset, rules.steps, slot, dst - rules.base, caller, nil, {}); !ok do return .Denied
		} else {
			if !leaf_holds(leaf, {}) do return .NotOwned
			if !range_held_NO_LOCK(caller, dst, bufLen, {}) do return .OutOfBounds
			if !pmm.range_is_ram(&kernelState.pmm, dst, bufLen) do return .NotRam
			if dir == .Write && !range_held_NO_LOCK(caller, dst, bufLen, {.Write}) do return .Denied
		}

		ptr := pmm.phys_to_ptr(dst)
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
	if dir == .Read && !user_copy_out(caller, buf, slot) do return .InvalidAddress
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
			if rule.imm > u64(len(rules)) do return false
		case .Accept:
			if rule.a != 0 || rule.b != 0 || rule.imm != 0 do return false
		case .HasPermR, .HasPermW:
			if rule.a >= 8 || rule.b >= 8 || rule.imm != 0 do return false
		case .ListR, .ListW:
			if !isWrite do return false
			if rule.a >= 8 || rule.b >= 8 || rule.imm >= 8 do return false
		case .Ld64, .StList:
			if !isWrite do return false
			if rule.a >= 8 || rule.b >= 8 || rule.imm != 0 do return false
		case .ListBase:
			if !isWrite do return false
			if rule.a >= 8 || rule.b != 0 || rule.imm != 0 do return false
		case .Pin:
			if rule.a >= 8 || rule.b >= 8 do return false
			if rule.imm != 0 do return false
		case:
			return false
		}
	}
	return true
}

contract_run_NO_LOCK :: proc(
	rules: []syscalls.ContractRule,
	steps: u64,
	slot: []u8,
	dstOffset: u64,
	domain: ^ProtectionDomain,
	pins: []PhysRange,
	list: PhysRange,
) -> (
	used: u32,
	ok: bool,
) {
	assert(len(slot) <= syscalls.CONTRACT_ACCESS_MAX)
	defer if !ok do for pin in pins[:used] do pmm.refs_release(&kernelState.pmm, pin.phys, pin.size)
	r: [8]u64
	r[0] = dstOffset
	r[1] = u64(len(slot))

	stepsLeft := steps
	for pc := 0; pc < len(rules); {
		if stepsLeft == 0 do return used, false
		stepsLeft -= 1
		rule := rules[pc]
		assert(rule.a < 8 && rule.b < 8)
		next := pc + 1
		switch rule.op {
		case .Load8:
			if rule.imm + 1 > u64(len(slot)) do return used, false
			r[rule.a] = u64(slot[rule.imm])
		case .Load16:
			if rule.imm + 2 > u64(len(slot)) do return used, false
			v, got := endian.get_u16(slot[rule.imm:], .Little)
			assert(got)
			r[rule.a] = u64(v)
		case .Load32:
			if rule.imm + 4 > u64(len(slot)) do return used, false
			v, got := endian.get_u32(slot[rule.imm:], .Little)
			assert(got)
			r[rule.a] = u64(v)
		case .Load64:
			if rule.imm + 8 > u64(len(slot)) do return used, false
			v, got := endian.get_u64(slot[rule.imm:], .Little)
			assert(got)
			r[rule.a] = v
		case .Store64:
			if rule.imm + 8 > u64(len(slot)) do return used, false
			got := endian.put_u64(slot[rule.imm:], .Little, r[rule.a])
			assert(got)
		case .Imm:
			r[rule.a] = rule.imm
		case .Add:
			overflown: bool
			r[rule.a], overflown = intrinsics.overflow_add(r[rule.a], r[rule.b])
			if overflown do return used, false
		case .Sub:
			if r[rule.b] > r[rule.a] do return used, false
			r[rule.a] -= r[rule.b]
		case .Shl:
			if r[rule.b] >= 64 || (r[rule.a] << r[rule.b]) >> r[rule.b] != r[rule.a] do return used, false
			r[rule.a] <<= r[rule.b]
		case .Shr:
			if r[rule.b] >= 64 do return used, false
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
		case .Pin:
			if !range_held_NO_LOCK(domain, r[rule.a], r[rule.b], {}) do return used, false
			if used >= u32(len(pins)) do return used, false
			a := r[rule.a]
			b := r[rule.b]
			pmm.refs_take(&kernelState.pmm, a, b)
			pins[used] = {a, b}
			used += 1
		case .HasPermR, .HasPermW:
			need := HoldNeeds{.Write} if rule.op == .HasPermW else {}
			if !range_held_NO_LOCK(domain, r[rule.a], r[rule.b], need) do return used, false
		case .Accept:
			return used, true
		case .ListR, .ListW:
			n := r[rule.b]
			if n > 0 {
				assert(rule.imm < 8)
				src := r[rule.a]
				dst := r[rule.imm]
				if src % 8 != 0 || dst % 8 != 0 || n > list.size / 8 do return used, false
				if !range_contains(list, dst) || list.size - (dst - list.phys) < n * 8 do return used, false
				if !range_held_NO_LOCK(domain, src, n * 8, {.Mapped, .Ram}) do return used, false
				need := HoldNeeds{.Write} if rule.op == .ListW else {}
				for i in 0 ..< n {
					e := intrinsics.volatile_load((^u64)(pmm.phys_to_ptr(src + i * 8)))
					if e % shared.PAGE_SIZE != 0 do return used, false
					if !range_held_NO_LOCK(domain, e, shared.PAGE_SIZE, need) do return used, false
					if used >= u32(len(pins)) do return used, false
					pmm.refs_take(&kernelState.pmm, e, shared.PAGE_SIZE)
					pins[used] = {e, shared.PAGE_SIZE}
					used += 1
					intrinsics.volatile_store((^u64)(pmm.phys_to_ptr(dst + i * 8)), e)
				}
				r[rule.a] = src + n * 8
				r[rule.imm] = dst + n * 8
			}
		case .Ld64:
			addr := r[rule.b]
			if addr % 8 != 0 || !range_held_NO_LOCK(domain, addr, 8, {.Mapped, .Ram}) do return used, false
			r[rule.a] = intrinsics.volatile_load((^u64)(pmm.phys_to_ptr(addr)))
		case .StList:
			addr := r[rule.b]
			if addr % 8 != 0 || !range_contains(list, addr) do return used, false
			intrinsics.volatile_store((^u64)(pmm.phys_to_ptr(addr)), r[rule.a])
		case .ListBase:
			if list.size == 0 do return used, false
			r[rule.a] = list.phys
		case:
			unreachable()
		}
		pc = next
	}
	return used, false
}
