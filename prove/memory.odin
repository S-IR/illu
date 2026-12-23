package prove

StoreIdx :: distinct u32
Store :: struct {
	previous: StoreIdx,
	addr:     NodeIdx,
	value:    NodeIdx,
}
Memory :: struct {
	stores: [dynamic]Store,
	known:  map[u64]byte,
	reads:  [dynamic]u64,
	lostReads: u64,
}

memory_make :: proc() -> (m: Memory) {
	append(&m.stores, Store{})
	return m
}
memory_store :: proc(t: ^Table, m: ^Memory, at: StoreIdx, addr, value: NodeIdx) -> StoreIdx {
	assert(t.nodes[addr].width == 64)
	assert(t.nodes[value].width % 8 == 0)
	append(&m.stores, Store{at, addr, value})
	return StoreIdx(len(m.stores) - 1)
}

Neighbour :: struct {
	base:    NodeIdx,
	isApart: bool,
}
Neighbours :: [dynamic; 8]Neighbour

memory_load :: proc(p: ^Prover, s: State, addr: NodeIdx, width: u16) -> (value: NodeIdx) {
	assert(width % 8 == 0)
	t := &p.table
	size := u64(width / 8)
	if known, ok := node_const(t, addr); ok && p.mode != .Replaying {
		if constant, isConstant := constant_read(p, known, width); isConstant do return constant
	} else if constant, isTable := constant_table_read(p, s.facts, addr, width); isTable {
		return constant
	}
	neighbours: Neighbours
	at := s.memory
	for at != 0 {
		store := p.memory.stores[at]
		storeSize := u64(t.nodes[store.value].width / 8)
		if distance, ok := node_const(t, table_add_sub(t, addr, store.addr)); ok {
			if distance < storeSize || -distance < size {
				if s.isInShipped && at <= p.target.calls[s.call].memory && addr != p.target.calls[s.call].outside[.Rsp] {
					p.target.blockedBecause = "it reads the stack of its caller"
				}
				if distance == 0 && storeSize == size && !memory_is_lost(p, s, addr, at) do return store.value
				break
			}
		} else if !memory_is_apart(p, s.facts, at, addr, size, &neighbours) {
			break
		}
		at = store.previous
	}
	if memory_is_lost(p, s, addr, at) {
		p.memory.lostReads += 1
		return table_add_extract(t, reg_var(t, LOST_READS + p.memory.lostReads, .Rax), 0, width)
	}
	value = memory_load_byte(p, s.facts, at, addr, &neighbours)
	for i in 1 ..< size {
		next := table_add_add(t, addr, table_add_const(t, i, 64))
		value = table_add_concat(t, memory_load_byte(p, s.facts, at, next, &neighbours), value)
	}
	return value
}
memory_load_byte :: proc(p: ^Prover, facts: FactIdx, at: StoreIdx, addr: NodeIdx, neighbours: ^Neighbours) -> (value: NodeIdx) {
	t := &p.table
	if at == 0 {
		if p.mode != .Replaying do return table_add_load(t, addr)
		concrete, ok := node_const(t, addr)
		if !ok {
			assert(addr_is_on_stack(p, addr))
			return table_add_const(t, solved_value(p, table_add_load(t, addr)), 8)
		}
		append(&p.memory.reads, concrete)
		if concrete not_in p.memory.known {
			if constant, isConstant := constant_read(p, concrete, 8); isConstant do return constant
		}
		return table_add_const(t, u64(p.memory.known[concrete]), 8)
	}
	store := p.memory.stores[at]
	size := t.nodes[store.value].width / 8
	distance := table_add_sub(t, addr, store.addr)
	if known, ok := node_const(t, distance); ok {
		if known < u64(size) do return table_add_extract(t, store.value, u16(known) * 8, 8)
		return memory_load_byte(p, facts, store.previous, addr, neighbours)
	}
	isApart := memory_is_apart(p, facts, at, addr, 8, neighbours)
	value = memory_load_byte(p, facts, store.previous, addr, neighbours)
	if isApart do return value
	for i in 0 ..< size {
		isHit := table_add_eq(t, distance, table_add_const(t, u64(i), 64))
		value = table_add_choose(t, isHit, table_add_extract(t, store.value, i * 8, 8), value)
	}
	return value
}
memory_is_apart :: proc(p: ^Prover, facts: FactIdx, from: StoreIdx, addr: NodeIdx, size: u64, neighbours: ^Neighbours) -> (isApart: bool) {
	t := &p.table
	if stack_keeps_apart(p, p.memory.stores[from].addr, addr) do return true
	base, first := node_split_offset(t, p.memory.stores[from].addr)
	for neighbour in neighbours do if neighbour.base == base do return neighbour.isApart

	low, high: i64
	for at := from; at != 0; at = p.memory.stores[at].previous {
		store := p.memory.stores[at]
		storeBase, offset := node_split_offset(t, store.addr)
		if storeBase != base do continue
		low = min(low, i64(offset - first))
		high = max(high, i64(offset - first) + i64(t.nodes[store.value].width / 8))
	}
	assert(low > min(i64) / 4 && high < max(i64) / 4)
	reach := size - 1
	fromLowest := table_add_sub(t, addr, table_add_add(t, base, table_add_const(t, first + u64(low) - reach, 64)))
	touches := table_add_ult(t, fromLowest, table_add_const(t, u64(high - low) + reach, 64))
	isApart = !can_happen(p, facts, touches)
	if len(neighbours) < cap(neighbours) do append(neighbours, Neighbour{base, isApart})
	return isApart
}

LOST_READS :: 1 << 40
memory_is_lost :: proc(p: ^Prover, s: State, addr: NodeIdx, at: StoreIdx) -> bool {
	t := &p.table
	if s.lostBelowRsp == 0 || at > s.lostBelowRsp || !addr_is_on_stack(p, addr) do return false
	distance := table_add_sub(t, addr, s.regs[.Rsp])
	return !always_holds(p, s.facts, table_add_ult(t, distance, table_add_const(t, STACK_LIMIT, 64)))
}
stack_keeps_apart :: proc(p: ^Prover, a, b: NodeIdx) -> bool {
	if !p.stackIsPrivate && p.mode != .Stating do return false
	return addr_is_on_stack(p, a) && addr_is_elsewhere(p, b) || addr_is_on_stack(p, b) && addr_is_elsewhere(p, a)
}
addr_is_on_stack :: proc(p: ^Prover, addr: NodeIdx) -> bool {
	l := linear_make(64)
	linear_add(&p.table, &l, addr, 1)
	linear_tidy(&l)
	for term in l.terms do if term.node == p.inputs[.Rsp] do return term.times == 1
	return false
}
addr_is_elsewhere :: proc(p: ^Prover, addr: NodeIdx) -> bool {
	return int(Reg.Rsp) not_in p.table.uses[addr]
}
