# claude memory (terse)

## Work rules (user)

- Never invent limits or design and present them as fact. Facts: cite file:line or spec. Proposals: label them, the user decides.
- Context = files in the working tree only. Read git history only when the user asks.
- Don't flip-flop. Pick one recommendation and keep it unless the user changes it. Don't cave to pushback without reasoning; don't change answer to the same question.
- Never recommend least-work-now options that cost perf or break design long term. Never offer "accept the hole / fix later" options: no bugs left in.
- Default: step-by-step pseudocode, user writes code. Write files only when explicitly asked. No comments in code.
- Keep answers SHORT (user begs, does not read long msgs). No jargon without explaining. Explain with concrete trace tables.
- Check plan lines against the design's purpose before building on them.
- APIs are batched + async by default, never block. Sync helpers only as wrappers over the async API.
- err is always the LAST return value. Exception: syscall_dispatch / raw foreign decls keep err first (rax).
- Error returned = other outputs garbage. Exceptions allowed when they make sense.
- Never boot qemu. The user runs `.zed/debug.sh` / `.zed/prod.sh`. Build with `odin run . -debug` at most.
- _NO_LOCK fns take no locks at all; the syscall takes every lock up front. Never nest domain read locks (writer bit between = deadlock).
- To debug: get data first (prints), then hunt the bug.
- Build: `odin run . -debug` (also rebuilds firstpe.exe). Tests: `odin test kernel/pmm -debug`, `odin test kernel -debug -define:KERNEL_BUILD=true`.

## Kernel facts

- Mutable kernel state = `kernelState: KernelState` (kernel/kernel-state.odin): pmm, heap, protDomainPool, pcidAllocator, tlbGenCounter, ringPool, cpus. Boot-only globals (cpuid flags, idt, gdts, kernelPML4, directMapBase, entryRegionNext) stay loose.
- pmm is pure: every proc takes `p: ^PMM`. lib/alloc holds no globals: `Heap{freeList, lock, pmm}` via `heap_allocator(&heap)`. Owners: kernelState.heap, adam `adamHeap`, ntdll_immitator `processHeap`.
- All syscall errors = shared.Error (SYSCALL range 0x400). DebugPrint prints label + value.
- Locks take `guards: [][]u8`, same g for lock and unlock. @(deferred_out) helpers: domain_read/write_lock, domain_guards (kernel/protdomain.odin), ring_pool_read/write_lock, ring_lock (kernel/ring.odin, guards [4] incl. pins).
- MemoryResource: #soa (bench lib/soabench). Rules in `contract: ^ContractRules{r, w}`.
- Unmapped resources: no .Present = never mapped, any size, logical == phys, .Write = W. Kernel adds .User only to .Present.
- kernel/protdomain-resources.odin: user_copy_in/out(_NO_LOCK); user_mapped_range_accessible_NO_LOCK (needs .Present); user_range_accessible_NO_LOCK (any owned, rejects contracted); user_range_covered_NO_LOCK; resource_range_pin_NO_LOCK(domain, phys, size, pins) -> (used, ok) takes underlay refs.
- HasPermR/W = user_range_accessible_NO_LOCK (any owned mem; contracted rejected, else DMA bypasses that contract).
- ContractMemoryAccess with no contract = plain kernel copy (R = resource exists, W = .Write).
- syscall_wait_on(addr, oldValue, deadline) kernel/grant.odin:487: futex-like, needs R on 8-aligned u64. No mwait (KVM) -> sleep_target polls.
- grant.saveArea / sleeper.saveArea hold PHYS addr typed as ^UserSaveArea: always phys_to_ptr before deref. Proposed (undecided): type to u64/distinct phys.
- Shootdown (protdomain.odin:215) = full cr3 reload + IPI to cpus running the domain. Needed only when removing perms from MAPPED pages; unmapped resources / adding perms need none.
- Contracts: kernel/contracts.odin. Design in contracts.md.

## Ring (kernel/ring.odin, lib/syscalls/ring.odin)

Purpose: ONE ring SHARED by mutually untrusted programs; kernel mediation makes it safe. Adam makes queue pairs + rings.
- create: depths 2..65536, sq.entrySize <= 64, fields fit, doorbells %4, authoritySize 1..depth-1, cq.phys/entrySize %8, ranges disjoint, pinsPerEntry any (depth*ppe overflow checked). Caller W on authority + 4 ranges. cqPhase starts 1.
- Lock order: ringPool -> caller domain -> ring. Handle = pool index; resolve checks W on authority. Cap = COUNT of authority bytes caller covers with W.
- Slots: token = index into slots{owner, state, status, pinCount} + free-token stack. pins []^MemoryUnderlay: slot t owns [t*ppe, (t+1)*ppe).
- submit: per entry copy in, contract, stamp token, write SQ; one fence + doorbell.
- reap(handle, tokens, out): drain, per token RingReapEntry{status, done}.
- ring_wait(handle, deadline) nr 13: drain; own Done slot or waitAddr 0 -> .None; else unlock all, sleep like wait_on. Clients get only authority, no CQ access. Passed debug 2026-11-01 (sleep path not proven hit).
- destroy: pool WRITE lock, drain, inFlight > 0 -> .Busy.
- ring_domain_orphan(pd): frees Done, owner = nil on InFlight.

## nvme on rings (done)

- Adam: nvme_rings_create (adam/nvme-rings.odin): ring per cpu, authority back to back (ring i at i*(depth-1)), unmapped {.Write}. NvmeRings.v[i] = cpu i (zeroed if queues exhausted). nvme_rings_grant(rings, child, slots) gives W on authority only. drivers.odin failure path cleans up. contract in lib/nvme/contract.odin (lo/hi + 1 block + no PRP2 today), ring_desc(..., pinsPerEntry) (adam passes 1).
- Throwaway tests (user decides later): adam/ringtest.odin, adam/ringtest-nvme.odin + firstpe/ringtest.odin. firstpe builds only in debug.

## Plan (user 2026-11-01)

Order: pins (done) -> pin visibility -> disk window -> PRP lists (option 2) -> step 2 (lib/nvme + diskhelpers through rings; public queue_io/wait via rings, raw SQ path adam-only, adam's own IO via ring too). Rough guess 6-9 sessions. Then goal: os with net, gpu, keyboard, mouse, disk, screen. Proof PARKED (proof-design.md).
- User's disk finish line (2026-11-02): pin visibility -> nvme lib on rings -> per-program disk perms (disk window) -> simple sharing/parallelism between processes (e.g. shared path map) -> disk done for a while. PRP lists fit between disk window and nvme lib.
- Morale: user burned out (no pixel yet). Quick win available: GOP framebuffer already in boot info (uefi/uefi-main.odin:187), framebuffer = plain mem perms.

### Pins (done 2026-11-02, untested on qemu)

- Pin = MemoryUnderlay ref (pins the MEMORY, not the domain's permission). Old design (pinCount on resources, Delete .Busy, zombie list) dropped: it dragged domain lifetime into IO.
- Contract op .Pin a=phys b=size: user_range_accessible_NO_LOCK, then resource_range_pin_NO_LOCK (kernel/protdomain-resources.odin) takes one underlay ref per covered resource into the token's pins. No room -> deny. contract_run_NO_LOCK defer releases pins[:used] on deny. ContractMemoryAccess passes nil (Pin always denies).
- ring.mutable.pins: []^MemoryUnderlay, token t owns [t*ppe, (t+1)*ppe). slot.pinCount = used. Submit peeks token before contract, pops after accept.
- ring_slot_free_NO_LOCK releases the slot's underlays. No owner/domain lock needed, so orphan + domain death need nothing special.
- ring destroy: inFlight > 0 -> .Busy; Done slots freed (released) by destroy itself.
- nvme contract (lib/nvme/contract.odin): built with emit + jumps_land_here, named regs, deny = falling off the end. Read/write paths: HasPerm, Pin, Accept.
- Cost: revoke is not instant for in-flight IO (device still writes X after adam removes A's W). Adam must see X unpinned before regranting X (RAM or disk blocks). Safe without it: delete X + alloc fresh (pmm gets X back only after pins drop).

### Kernel objects in caller-supplied memory (decided 2026-11-19, NOW)

- Rule (user): want a kernel object -> you provide its memory (seL4 "untyped/retype" style). Visibility of kernel state = R perm on that memory. No global shared growing structs (user hates them).
- After supply nobody holds W; supplier keeps R; kernel writes via direct map (resource = contiguous phys).
- Costs accepted: layout = ABI (readers via syscall lib + version header), flat index-linked structures only, seqlock for readers, every add can fail "full" -> owner supplies more, backing memory tied to object (underlay ref), kernel pointers/secrets never in visible columns.
- Order (user): FIRST domain resource table refactor. Ring pins LATER: 5th ring_create range for pin records {phys, size}, creator R, underlay ptr private. range_in_io syscall DROPPED (readers scan records).
- Scope (user): all 3: resource table, ProtectionDomain struct, page tables. Design together, code in steps with build+boot between: 1 resource table, 2 domain struct, 3 page tables.
- Adam = the one exception: kernel supplies adam's memory from pmm at boot.
- Full table (option a): grant/add fails .TableFull; B's creator (the supplier) supplies more. Grantor does not pay.
- Supply more (option a, move): op supply(B, biggerRange) copies rows into the bigger range, old range back to supplier. Table stays one flat sorted array (binary search kept). Domain struct holds the table's current address; readers re-read it.
- Reader consistency (option a, seqlock): header seq, kernel bumps odd before edit / even after (writers already serialized by domain write lock); reader reads seq, copies, rereads, retries if odd or changed. Table stays sorted with shifting inserts.
- Private columns (option c): whole table range R to supplier, kernel ptrs included. OK because no KASLR (direct map fixed 0xFFFF_8000_0000_0000, ptr = phys + const) and phys already shows sharing. User rule: no needless pointers or heap allocs in kernel structs going forward; keep only ptrs/allocs actually needed.
- API (decided): prot_domain_create(authorityPtr, regionsPtr, count, tablePhys, tableSize); new syscall prot_domain_supply(handle, kind, phys, size), kind enum {ResourceTable, later PageTablePool}, needs W on target authority.
- Table layout: header {version u32, capacity u32, count u64, seq u64} (lib/syscalls/resource-table.odin), then SoA columns in MemoryResource field order. MemoryResource, MemoryResourceFlag(s), MemoryUnderlay, MemorySlotBackend live in lib/syscalls/resource-table.odin, ContractRules in lib/syscalls/contracts.odin (typed ptrs exposed per Q6 c); kernel keeps aliases. MemoryResource #packed, big->small, 50 bytes. Column start = size_of(header) + capacity * offset_of(MemoryResource, field). Kernel builds #soa view (len = count) from those.
- Runtime capacity kept (user 2026-11-19). AoS rejected: lib/soabench run 2026-11-19, SoA binary search ~2x faster (16 rows 49 vs 27 ns, 1024 rows 135 vs 54 ns). Fixed #soa[N] cast rejected (no growth). domain_resources = one transmute of a typed column view into #soa[]MemoryResource, the only unsafe spot.
- Scaffolding done 2026-11-19 (Claude, user asked): types, signatures, syscall plumbing (ProtDomainSupply nr 14, create takes 5 args, asm stubs move rcx->r10), TableFull error, lib/syscalls/resource-table.odin, all `.resources` sites -> domain_resources(d). Logic left as `// TODO` (grep TODO): build passes, boot will NOT work until TODOs done. Work them together with user, ONE AT A TIME (explain one, stop, wait for 'next'). Order: 1 layout fns (DONE) -> 2 domain_resources/resource_table_bytes (DONE, Claude wrote on request: typed SoaView + generic set_column(&view.field, start, capacity, offset_of) + one transmute) -> 3 insert/remove (DONE) -> 4 capacity checks (DONE 2026-12-02) -> 5 supply -> 6 create -> 7 adam boot -> 8 supply syscall -> 9 pe-load. Build passes 2026-11-19; boot still broken until 7.
- Session 2026-12-02 (resume here):
  - Done: resource_insert, resource_remove (user wrote; named-return shadow fixed via `idx: int` then `idx, found = ...`), resource_table_room(domain) -> u64 = capacity - count, capacity checks in validation pass (edit .Add: room < len(regions); mmap: room < len(regions), pmm freed by existing defer; contract: room == 0) all -> .TableFull. Done TODOs removed. Stale meltdown comment deleted (phys_to_ptr = phys + directMapBase, kernel half; users cannot map >= 1<<47).
  - Verified: `odin check kernel -define:KERNEL_BUILD=true -target:freestanding_amd64_sysv -no-entry-point -vet-shadowing` passes.
  - NEW BLOCKER: Odin now dev-2026-12:709b1cf51 (LLVM fixed), but `odin run . -debug` fails building uefi (win64 COFF target): LLVM Error `.pushsection ".debug_gdb_scripts", "MS", %progbits, 1` unknown flag + .popsection error, then odin core dump. New Odin emits gdb-scripts section that COFF rejects with -debug. Not user code. Options for user: older Odin tag, or report upstream / check for flag to disable.
  - NEXT: step 5 resource_supply_NO_LOCK (protdomain-resources.odin, TODO): find exact row in caller for phys; row must equal one whole underlay (underlay range == row range), underlay refs == 1, .Write, not contracted; drop .Write (remap + shootdown if .Present); increment underlay; return it. Then 6 create (protdomain.odin:335 + release tableUnderlay at :136), 7 adam boot (adam.odin:33), 8 supply syscall (protdomain.odin:~492), 9 pe-load (lib/pe/pe-load.odin:92).
  - Proposed cleanup (user not decided): file is 337 loc; add odinfmt.json character_width ~140 (multi-line signatures ~60 loc), merge user_mapped_range_accessible_NO_LOCK + user_range_accessible_NO_LOCK into one walker with Access :: enum {Mapped, Owned}, move USER_ADDR_END/page_size_usable/mem_region_valid to protdomain.odin, drop resource_overlaps comment.
- User style lessons 2026-11-19: give the simplest readable typed code; no rawptr/u64 stand-ins, no casts at use sites, no reflection/runtime type_info, no invented abstractions (wide/narrow etc). Re-check past decisions (e.g. Q6 c: kernel types exposed in lib) before proposing workarounds.
- Supply/lifetime (decided): supply requires S holds T alone (T = one whole underlay, refs == 1, S's row W, not contracted; pinned -> refused by refs). S's row drops .Write, keeps R (shootdown if mapped). Object holds its own underlay ref. Nobody holds W -> nobody can grant W -> T = kernel memory userland paid for and reads. Object destroyed / table moved: object drops ref, S's R row stays (stale) until S deletes it; W never given back, no ptr to S. S dies first: object's ref keeps T alive.

### Pin visibility (decided 2026-11-19, superseded by section above for storage)

- Root mistake found: "visible without syscalls" forced a global user-visible growing table (shared PML4 entry, kernel write alias, wait_on change). Regrant after revoke is rare and revoke is already a syscall, so a syscall costs nothing. Dropped: shared region, CpuInfo move, alias, wait_on change, record allocator.
- Ring pin entry stores exact pinned range clipped to its resource {phys, size} + underlay (underlay range is whole allocation: false "busy", disk window = always busy).
- Syscall `range_in_io(phys, size) -> (bool, err)`: caller must hold the range (user_range_accessible). Per ring: lock, scan InFlight slots' pins for overlap, unlock. One ring at a time is enough: after revoke no new pin on X can start.
- Caller waits by re-asking in its own loop.

### Disk window

- Contract embeds nothing: drop lo/hi, HasPerm on diskAddr = DISK_BASE | diskId<<44 | lba<<bs (adam grants). Allow everything nvme allows (any nlb, PRP1 offset, PRP2, lists). No ad-hoc limits.

### PRP lists (option 2, decided)

- Problem: PRP list in caller-writable mem = TOCTOU (rewrite after check -> DMA anywhere). No kernel buffers (user).
- Option 2: list region (userland mem, caller has no plain W), lists written via ContractMemoryAccess whose rules HasPerm each entry. Same mediation as SQ. No fixed region size. Rules must allow chains.
- Open: how a program gets region (convert own mem / adam grants), trusted rules for region (program-written rules could Accept all), ring contract proving PRP2 in caller's region (new op?), CONTRACT_ACCESS_MAX 64 raise vs batch, block region writes to in-flight lists (else new entries unpinned).

## Future: networking

- rx devices (ethernet/wifi rx, xhci event ring) need ring completion rules: Load from packet buffer, key = PORT_BASE+proto<<16+port, Deliver(key). Not built until networking.
- rx zero copy = page flip with UNMAPPED pool (no shootdown).
- tx header src-port check has same TOCTOU as PRP lists -> mediated region.

## Open (undecided)

- How programs get device access: see os-design.md Undecided.
- ifs forged-slot problem at boot scan.
- Perf: submit's O(depth) `owned` scan -> per-owner count (measure first).
