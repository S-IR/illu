# claude memory (terse)

## RESET (2026-12-05): main reset to f3f5a79 (user: Claude's rewrite 47ccaea onward ruined the codebase, not simple). Everything after it (pmm refs steps 2-4, page-table-perms rewrite, uncommitted 12-05 work) saved on branch `broken-rewrite` (e93fd08). Notes below describe that branch, NOT main. Lesson: first rule = as simple as possible; no `using` inheritance, magic u64s, raw-ptr slices, casts by kind, duplicated wrappers.

## NOW (2026-12-05, uncommitted): kernel stripped, uncompiling on purpose. Decided: refs design, stateful contracts (B) replace kernel rings, no kernel heap after boot. Roadmap todo.md. Holes: `odin check kernel -target:freestanding_amd64_sysv -no-entry-point -define:KERNEL_BUILD=true -define:TEST_NO_MELTDOWN=false -max-error-count:1000`.

## RESUME HERE (2026-12-05) - disk line: per-command memory for ring commands

Goal (user): finish ifs, secure for many programs at once, perf really really important.

Code state (builds `odin build . -debug`, NOT booted; boot before these changes ok: nvme + rings create + ifs mount + ifs_test, ifs still on adam's RAW queue):
- Contracts (kernel/contracts.odin, lib/syscalls/contracts.odin, contracts.md): jumps any direction + step budget set by author (ContractDesc.steps, RingDesc.steps, Ring.steps, ContractRules.steps; 0 invalid; out = deny). Ops: ListR/W (a = src reg caller page-addr array, b = count reg, imm = dst reg in slot list; HasPerm + Pin each page; regs advance; n 0 no-op), Ld64 (caller qword, held R .Mapped RAM), StList (qword inside slot list), ListBase. Copy op deleted. Kernel knows NO list format (user: nvme logic in kernel in any sense = bad).
- lib/nvme/contract.odin: io_rules >2-page branch = loop walking caller's native PRP chain into slot list (ListR/W runs, Ld64 src link (must be page aligned), StList dst link). IO_RULES 96, LIST_LOOP_RULES 48. contract_rules(..., maxTransfer) -> (c, steps). ring_desc(info, authority, authorityPages, rules, steps): pinsPerEntry = 1 + maxTransfer/PAGE, listPages from maxTransfer. Python mirror sim of loop logic ok (all offsets, 2..1600 + 65536 entries); emitted rule bytes untested.
- PRP spec facts (NVMe 2.0c 4.1.1, checked): PRP2 list ptr qword aligned, may have offset; list entries offset 0; last entry of a list page = link only if more list pages needed; next list page page aligned. MPS 0 = 4KB (adam never sets CC.MPS). NLB 16 bit 0-based; MDTS 0 = no limit (device.maxTransfer = min(MDTS, 65536*lbaSize), lib/nvme/init.odin:119).

OPEN PROBLEM (discussing now, start over on design):
- Per-slot worst-case reserve (pins + list pages in ring memory) REJECTED by user: ring too dense; MDTS 0 drive = ~1MB pins + 516KB list per slot x depth x rings.
- User requirement: if a command needs memory, the PROGRAM gives it memory (per command). That must NOT serialize anything (per-cpu rings stay parallel).
- Facts found: ring_submit takes caller domain READ lock then ring lock (kernel/ring.odin:195,205). Page-table edits take domain write lock (would serialize a program's submits across cpus). Flipping an unmapped leaf entry by CAS under the read lock is a HOLE: all held checks (contract HasPerm/Pin/ListR entries on unmapped pages, ContractMemoryAccess plain path kernel/contracts.odin:123-149) assume held state is stable under the read lock. Trace: ring A checks+pins page X, ring B flips X to scratch and writes its list there, device writes disk data into X, B's device reads attacker data as PRP list.
- Rejected/failed proposals this session: kernel parsing links (nvme logic), flat caller array (breaks "allow everything nvme allows"), imm chain period, unroll (6500 rules), per-slot reserve, per-command flip under read lock (hole), write lock per command (serializes). "Give scratch reserve once" was proposed, user did not accept.
- Pending after this: nvme client lib on rings (diskhelpers ring variant, per-cpu ring = cpu_current_index), adam runs ifs_test through a ring, second program with one file's disk pages (out-of-file write denied). Phase 2 (ask user): multi-writer disk allocation + reuse hole (decided 15) + disk pin visibility; ifs extents page aligned for per-file grants; device access handout.

Session lessons (user very angry 2026-12-05): never claim something unchecked ("no nvme left", "breaks nothing", "1 page covers it" were false); never decide logic yourself, ask; no walls of text, important caveats FIRST and short; check proposals against CLAUDE.md + root mds BEFORE sending; audit concurrency (read-lock assumptions) before proposing lock changes; no made-up limits; "you do it" = do it.

## Exposed kernel state (user 2026-12-06)

- All kernel state readable by every program, written only by the kernel.
- Lives at its phys address (identity, SASOS). REFS_ADDR / CPU_INFO_ADDR slot-255 aliases are WRONG (not real RAM); remove them.
- One contiguous phys run, 2MB-aligned, whole 2MB chunks. Kernel builds its PT pages once; every domain's PD entries point at those same PT pages.
- Pointers inside exposed state = phys addresses. kernelState moves out of kernel .data into the run. CpuState goes in the run too (kernel also maps those pages into the entry region).
- DONE 2026-12-06: CpuState split. Private CpuEntry {cpu, kernelStackTop, userSyscallRsp, userCr3, syscallScratch} (gs base, asm offsets 0-32, entry region, kernelState.cpuEntries, cpu_entry(cpu)). Plain kernel globals moved into KernelState. Not moved yet: asm-exported (kernel_cr3_value, kernel_cpu_needs_verw, kernel_cpu_has_smap, kernel_xsave_mask, kernel_has_xsavec, kernel_init_xsave, kernelPML4), idt/GIDTDescriptor, gKernelCtx (code pointers), pmm package globals.
- Run layout (2026-12-09, user said "go do it"): KernelState, cpus, cpu infos, refs LAST (refs size only known in mem_init). Every part starts RUN_PART_ALIGN (64) aligned (kernel-state.odin). kernelBytes computed in kernel_main.
- Globals (user 2026-12-09): all go into KernelState (proofs, one replicable state). asm reaches them via ONE exported root symbol pointing to the run (fields at #assert'd offsets). pmm globals -> PMM struct: DONE 2026-12-09 (kernelPML4, kernelImg, kernelGlobalFlag, pages1GB, entryRegionNext, directMapBase). phys_to_ptr/ptr_to_phys/phys_to_slice/slot_available/unmap_page take p; kernel package passes &kernelState.pmm. Left: asm 6, idt, gKernelCtx.
- print.kassert -> assert/assert_contextless: DONE 2026-12-09.
- Notes marked "decided" elsewhere in this file are not reliably the user's. Check against CLAUDE.md before citing.

## Address space (user 2026-12-09)
- SASOS: every pointer = phys, kernel included. Direct map (KERNEL_DIRECT_MAP, directMapBase, phys_to_ptr) is WRONG; came from commit 45cec6a (2026-09-28 "Kernel audit: high-half direct map"). Restore the pre-45cec6a design (a4e5083): kernelPML4 identity-maps all RAM; non-meltdown domains = all RAM identity U=0 + own pages U=1 (old pml4_deep_copy removeUserBit), kernel runs on domain cr3 (needed: grant_wake_locked etc touch other domains' memory). Meltdown: domain gets kernel entry only, cr3 switch. SMAP off, WP off (run is U=1 RO, kernel writes it). Not started.

## Work rules (user)

- Asserts (user 2026-12-06): `assert_contextless` in contextless procs, plain `assert` otherwise. No message text. Not print.kassert.
- print.kensure ALWAYS has a message (user 2026-12-09): it is a production crash.
- Never invent limits or design and present them as fact. Facts: cite file:line or spec. Proposals: label them, the user decides.
- Context = files in the working tree only. Read git history only when the user asks.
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
- Words: "grant" = CPU time slices ONLY. Memory: share / give / delete.
- User 2026-12-05: "why you aking up random max limits again even though i said dont do that?" (Claude had added RING_LIST_ENTRIES_MAX 512 by skipping PRP list chains.)
- Refactor split (user 2026-12-03): Claude does the tedious no-new-logic work (remove code, move things, create types, tidy). Stops at fn bodies with new logic: explains step by step where + what, user writes them.

## Toolchain

- Odin dev-2026-12:4c5b00e43 (master, built 2026-12-03). `.debug_gdb_scripts` COFF bug fixed upstream (PR #8705, commit 7481548960). `odin run . -debug` builds.

## Kernel facts (current code = f3f5a79; resource-table parts go away, see design below)

- Mutable kernel state = `kernelState: KernelState` (kernel/kernel-state.odin): pmm, heap, protDomainPool, pcidAllocator, tlbGenCounter, ringPool, cpus. Boot-only globals (cpuid flags, idt, gdts, kernelPML4, directMapBase, entryRegionNext) stay loose.
- pmm is pure: every proc takes `p: ^PMM`. lib/alloc holds no globals: `Heap{freeList, lock, pmm}` via `heap_allocator(&heap)`. Owners: kernelState.heap, adam `adamHeap`, ntdll_immitator `processHeap`.
- All syscall errors = shared.Error (SYSCALL range 0x400). DebugPrint prints label + value.
- Locks take `guards: [][]u8`, same g for lock and unlock. @(deferred_out) helpers: domain_read/write_lock, domain_guards (kernel/protdomain.odin), ring_pool_read/write_lock, ring_lock (kernel/ring.odin, guards [4] incl. pins).
- Unmapped resources today: no .Present = never mapped, logical == phys, .Write = W. Kernel adds .User only to .Present.
- Perm checks today (kernel/protdomain-resources.odin): user_copy_in/out(_NO_LOCK), user_mapped_range_accessible_NO_LOCK (needs .Present), user_range_accessible_NO_LOCK (any owned, rejects contracted), user_range_covered_NO_LOCK, resource_range_pin_NO_LOCK. HasPermR/W = user_range_accessible_NO_LOCK (contracted rejected, else DMA bypasses that contract).
- ContractMemoryAccess with no contract = plain kernel copy (R = held, W = .Write).
- syscall_wait_on(addr, oldValue, deadline) kernel/grant.odin:487: futex-like, needs R on 8-aligned u64. No mwait (KVM) -> sleep_target polls.
- grant.saveArea / sleeper.saveArea hold PHYS addr typed as ^UserSaveArea: always phys_to_ptr before deref. Proposed (undecided): type to u64/distinct phys.
- Shootdown (protdomain.odin:215) = full cr3 reload + IPI to cpus running the domain. Needed only when removing perms from MAPPED pages; unmapped / adding perms need none.
- Contracts: kernel/contracts.odin. Design in contracts.md.
- CPU info: CPU_INFO_ADDR lib/userschedule/userschedule.odin:54, mapped by cpu_info_map kernel/cpu.odin:203.

## PAGE TABLES ARE THE PERMISSIONS (decided 2026-12-02/03, NOW)

Why: same fact stored 3x today (resource rows, page tables, MemoryUnderlay). CPU needs only page tables. Most refactor complexity (supply, seqlock, TableFull, sorted insert/remove, SoA ABI, S2/S7) = keeping copies in sync.

Decided (user):
1. Domain's page table IS its perm record. "D holds X with W" = D's table has an entry at X with W. ProtectionDomain stays as thin wrapper (pml4, lock, grantCpus, authorityPtr, pcid, tlbGen).
2. Held but unmapped (authority, disk window, contracted SQ mem) = NON-PRESENT entry. CPU ignores bits 1-63 when P=0: held marker, W, etc. there. Must support held entries at large levels (adam holds all fake space). Encoding: open.
3. pmm: `refs[page]: u32` replaces bitmap AND MemoryUnderlay + kernel/mempool.odin. free <=> refs == 0. Buddy stays (merge check uses refs). Kernel-owned pages (image, refs array, trampoline, table pages) refs = 1. +1 per PTE pointing at page, +1 per pin, +1 per CpuGrant save area (replaces saveAreaUnderlay). 0 -> buddy. Fake memory (authority, disk, MMIO) has no refs. 1GB share = 262144 increments: accepted, measure later.
4. refs array READ-ONLY visible to all programs, next to CPU info. Fixed size at boot, never grows. Open: per-domain large-page mapping vs one shared subtree.
5. CPU info + refs region cannot be shared or deleted by programs.
6. RAM pin visibility = read refs: adam re-gives X only when refs[X] == 1.
7. Kernel deals in pages only.
8. Finer granularity = fake pages + offset math in contracts (existing ops Imm/Add/Sub/Shl/Shr/And/HasPermR/HasPermW, lib/syscalls/contracts.odin). E.g. disk: addr = diskBase + ((lba >> 3) << 12); HasPermW(addr).
9. Contracts stay (nvme can send any LBA). Contracted entry = non-present, its 51 address bits hold the ContractRules phys (non-present = identity, so address bits are free). Rules stay on kernel heap; no index table. Pin = refs[page]++.
10. Ring authority + domain authority: bytes -> pages in fake space. Ring cap = count of authority pages held.
11. Boot computes highest real address (memory map + PCI BARs, rounded up). Fake space = [that, 2^47). Start published in boot info; adam gets all fake space and divides it. Real above 2^47 = can't be held (hw assumption).
12. Table pages from kernel buddy. No userland pool. ensure_table (kernel/pmm/paging.odin) returns OOM error, no panic.
13. RAM alloc = mmap only (buddy picks). No userland placement. Revisit only if a device needs placement.
14. Disk alloc != RAM interface. Disk free space = fs knowledge (adam / fs lib); kernel only checks perms on fake pages.
15. MUST-FIX at disk step: no "nobody else holds these blocks" check for disk (fake pages have no refs). A deletes file shared with B -> blocks reused by C -> B reads C. Per-block refs too big. os-design.md pool + Transfer has same hole.
16. DMA / contract checks need identity (logical == phys). No translate op.
17. Delete covers whole entries only (no splitting) -> never needs memory, never fails; else .InvalidRegion.
18. Share batches all-or-nothing: validate pass counts missing table pages and takes them all from buddy into a local list (fail = nothing changed); apply pass only uses that list.
19. Delete frees emptied table pages: after delete scan the table's 512 entries, all 0 -> free it, clear parent entry. Repeat upward.
20. Logical mappings (opt-in, own risk; SASOS default) = self-share with dst != src. Rule A: non-present entries only at their own address (share dst == src). Rule B: perm walker counts a present entry only if its phys == its address. Syscalls take identity addresses; logical users translate in userland wrappers.
21. CPU time grants (kernel/grant.odin) stay. Only change: saveAreaUnderlay -> refs.
22. RAM quotas: parked (no clean model yet).
23. Proof: invariants I1 only touch held memory, I2 syscall never gives more than caller held, I3 freed memory touched by nobody, I4 used memory always owned, I5 no lock held after syscall. refs == PTEs + pins + save areas + kernel-owned = helper. Proof PARKED. Habits now: indexes not pointers in new kernel structs, zero unused slots, no new kernel heap allocs, all mutable state reachable from kernelState, limits as named constants tests can shrink.

Unconfirmed (Claude's proposal, ask user):
- Share API (ProtDomainEdit): Share {src (addr in caller's table), dst (addr in target), size, pageSize, flags}, Delete {dst, size}. Memory named by address, not phys. resourceFlags (Volatile, InterruptSource) -> PTE software bits. Occupied dst slot = error (no overlap checks).

Open (design with user, one at a time):
- PTE software bit encoding, present + non-present (held, W, contract ptr, Volatile, InterruptSource, large held entries, leaf marker at non-leaf levels).
- Disk pin visibility (fake pages have no refs). Old plan: pin records in 5th ring_create range.
- Disk free space + must-fix reuse hole (15).
- Later: cpu.grants / cpu.sleepers are growing kernel heap arrays; requeue OOM panics (grant_switch_out, grant_wake_locked).

Goes away: lib/syscalls/resource-table.odin, resource table code in kernel/protdomain-resources.odin (SoA view, insert/remove, seqlock, supply, TableFull), prot_domain_supply (nr 14) + 5-arg prot_domain_create, MemoryUnderlay + kernel/mempool.odin, pmm bitmap, region_mappable/resource_map/overlap checks, proof rules S2/S7, detached tables list on heap.

Proposed order (user to confirm):
0. Odin build (DONE 2026-12-03).
1. Starting point (DONE 2026-12-03): working tree restored to f3f5a79 (all but claude-memory.md), staged, not committed. Builds. Warning: protdomain-resources.odin:74 deprecated `.(runtime.Type_Info_Struct)` (dies with the resource table, step 7).
2. pmm: refs replace bitmap (buddy stays). Mechanical part DONE 2026-12-03 (PMM.refs []u32, REFS_NOT_RAM :: max(u32) for non-RAM inside totalPages, kset/kclear/bitmap_* gone, tests renamed). User TODOs (grep TODO kernel/pmm/pmm.odin): refs_fill, refs_all, is_used bodies + mem_init good-RAM -> 1 loop. Builds; boot/tests broken until done.
3. refs replace MemoryUnderlay (mmap, share, delete, pins, ring slot free, save area, domain destroy). Step 2 DONE (tests + boot ok 2026-12-03). Step 3 mechanical DONE 2026-12-03: mempool.odin gone, PhysRange{phys,size} (memory-resource.odin), Ring.ranges [4]PhysRange, pins []PhysRange (1 Pin op = 1 slot), CpuGrant.saveAreaUnderlay gone (grant_save_area_release), adam_track_pages take: bool (pci device list = take, rest consume alloc's 1), buddy_free_range extracted from pfree. Decided: alloc's 1 = first holder's; take = lock-free atomic +1 (caller already holds a ref); release under pmm lock (refs 0 + on free list together, else forged FreeBlock header in user data); release leaves last ref at 1 and buddy_free_range sets 0. mmap releases alignment gaps. refs_take/refs_release DONE (Claude wrote on request, shared refs_page_span). .Pin case + mmap gaps DONE (user). Boot + ring nvme test ok 2026-12-03. Step 3 DONE. Type_Info_Struct warning fixed (^ variant).
4. refs read-only next to CPU info. Decided A 2026-12-04: PML4 slot 255 = kernel-built shared region (CPU info + refs), .User read-only NX, built once in kernelPML4, every domain copies PML4[255]. 4KB pages, no 2MB alignment (user: keep small). Fake space ends at SHARED_REGION_BASE 0x7F80_0000_0000 (amends 11).
   - Mechanical DONE 2026-12-04 (builds): userschedule SHARED_REGION_BASE / REFS_ADDR (= base) / CPU_INFO_ADDR; pmm.SHARED_PML4_INDEX = 255; pml4_share_kernel_half copies slot 255 always; pml4_destroy skips 255; USER_ADDR_END = SHARED_REGION_BASE (all user range checks reject slot 255, cpu-info overlap check gone); cpu_info_map -> shared_region_map() on kernelPML4, called once at end of cpus_init.
   - refs mapping loop in shared_region_map + CpuInfoPage.refsCount (filled in cpus_init) DONE (user). Boot + ring nvme test ok 2026-12-04. Step 4 DONE. Not yet proven: no program reads REFS_ADDR yet.
5. (old resume point, done) 2026-12-04: page-table-permissions refactor CODE DONE (see FINAL DESIGN below), builds, NOT BOOTED. Next: user boots .zed/debug.sh, fix what breaks, then disk line (step 10). Ring/memory runtime tests (adam/ringtest*.odin, firstpe/ringtest.odin) + kernel_model_test DELETED 2026-12-04 (user: rewrite tests from scratch later). PCID_SLOTS=8 (user: does not care). kernel package has 0 tests. Staged protdomain-resources.odin may have lost user's staged version (Claude overwrote index from f3f5a79).
   OLD: PTE encoding + one walker "does D hold R with W" (present + non-present, all levels, rule B).
   - DECIDED 2026-12-04 (user ok P1-P7): P1 held marker = U bit (2) at all levels; present also needs phys == addr (rule B); non-present = always leaf of its level. P2 non-present reuses hw positions W(1) PWT/PCD(3,4) NX(63); map = set P + addr = identity. P3 contracted = non-present, U=1, W=0, bits 12-62 = rulesPhys >> 3 (nonzero); 0 = plain held. P4 drop Volatile: not-RAM = idx >= len(refs) or REFS_NOT_RAM; user_copy refuses not-RAM. P5 drop InterruptSource (no reader). P6 ContractRules += base, size, entryCount; access checks pages of dst and dst+len-1 point at same rules. P7 contracted entries not shareable onward.
   - Split rule needed (adam's 512GB entry). User: kernel does it. Proposed (unconfirmed): explicit Split {addr, level} op in edit batch, 1 table page, children copy parent flags, present parent -> shootdown, delete stays infallible.
   - DECIDED 2026-12-04: zero kernel allocs after adam init. Page tables = (A) kernel builds them from pages the domain DONATES (per-domain stack, Donate/Reclaim ops, out of pages = .NeedPages). Rejected (B) userland-built registered tables (page type system, hooks: more complexity). Reverses decided 12. Kernel objects (domain, ring, contract, grant lists) same route: open.
   - Accepted (user 2026-12-04): RAM handed out by userland, buddy + mmap leave kernel. free = refs==0 (visible at REFS_ADDR). Claim {addr, pages}: CAS refs 0->1 per page (any fail -> undo, .Taken), budget held+pages <= limit (.OverBudget), kernel zeroes, writes held entry (tables from donated stack, .NeedPages). Release = Delete (refs 0 = free). Budget per domain {limit, held}; child limit carved from parent at create, returned at destroy; adam limit = all RAM. lib scans refs from per-cpu cursor, claims big chunks, buddy code moves to lib. Per-2MB free counts only if measured slow.
   - WORK MODE (user 2026-12-04): "do the whole refactor", Claude writes ALL code (not piece by piece), clean + simple + standards. Sub-page ranges are GONE (fine grain = contract math, decided 8).
   - FINAL DESIGN (user answers 2026-12-04, overrides A/pile/Fund above):
     * Kernel NEVER allocates after adam init. No kernel heap (lib/alloc out of kernel). Boot = page bump allocator. gKernelCtx allocator = panic after boot.
     * NO MAX ANYTHING (user 2026-12-04, angry: never accepted pools). No fixed pools. Domain/ring live in taken memory; handle = ptr to it. Valid iff caller's leaf at ptr is present + KernelObject bit (PTE bit 9, only Take sets it; userland can never write such a page) + magic (DOMAIN_MAGIC/RING_MAGIC). Handle must be page-aligned on a view with ObjectHead (PTE bit 10, Take sets it on the object's first page only; else rule imm / grant entry values in other object pages could forge magic). NO GLOBAL OBJECT LOCK (user 2026-12-04): resolve pins head page (refs_take under caller read lock; pin = invisible view), lock object, recheck magic; kill = object lock + magic 0 (idempotent). DELETE WINDOW = DELETE OBJECT (user 2026-12-04): object pages refs = 1 kernel + views; releasing a head view with old refs 2 = last view -> domain: magic 0 + LOCAL dead list (pd.nextDead, passed down), freed iteratively (dead_domains_free) after locks; object_view_release kills while still holding its ref (CAS loop) so the page cannot be freed/reused mid-check; ring: torn down, or zombie list (kernelState.zombieRings) if I/O in flight, reaped in grant_loop. Zero happens at Claim, not free. Take leaves caller a present RO KernelObject view = the handle; Share may pass views onward RO (bit kept). Lib frees the view after destroy (ring destroy returns memBytes). Rings in list (ringsHead) + zombie list, both under small kernelState.ringsLock (create/teardown/orphan/reap only). Lock order: domain -> ringsLock -> ring -> cpu. RUN QUEUE = per-cpu ARRAY (user: no linked lists): sleepers packed at front, ready sorted by virtualTime at back (binary search + memmove). Boot: 1 page per cpu. Full -> grant_spawn returns .GrantQueueFull + growBytes (2x); lib claims pages, syscall GrantQueueGrow (14) GIVES them (kernel_give: caller entry cleared, refs 1 moves to kernel, no view), kernel copies + releases old. Lib retries spawn. cpu.grantTotal counts current+queued, must fit. PCID per-cpu recycled: 8 slots LRU, domain.id unique (PCID_SLOTS is a cache, not a domain limit).
     * Buddy + mmap deleted. RAM: free = refs==0. Claim op (CAS 0->1, kernel zeroes). No budget (left out for now).
     * ONE mechanism "Take": program claims pages like any alloc (4KB, non-present, W, refs==1), hands to kernel: caller entry -> present read-only NX (caller keeps RO view), kernel refs++, kernel zeroes. Used for: domain create mem (domain struct page + pml4 + kernel image tables, count published in CpuInfoPage), page tables (LinkTable), ring bookkeeping mem, contract rules mem. Object dies -> kernel refs--; provider deletes its RO entry to free.
     * Program PLACES tables: edit op LinkTable {phys=page, logical=addr, size=2MB(PT)/1GB(PD)/512GB(PDPT)}. Share/Claim/Contract never allocate: missing table -> .NoTable, r1 = addr | table level. Lib loops: claim page, LinkTable, retry. No UnlinkTable, no Split, no prune (tables freed at domain destroy).
     * Edit ops: Share (old Add), Delete, Claim, LinkTable. Delete = whole entries, released phys runs <= 64 per call.
     * Ring authority = pages (authoritySize in pages, cap = pages held W). Domain authority = 1 page held W. Adam gets [fakeStart, USER_ADDR_END) non-present W; fakeStart = roundup(max(4GB, mem map end, BAR ends), 1GB), published in CpuInfoPage. Adam bump-allocates fake pages.
     * CODE DONE 2026-12-04 (builds: odin run . -debug, odin test kernel/pmm, odin test kernel). NOT booted yet. Files: kernel/memory.odin (walker checks, take, edit ops, destroy walk), kernel/pmm/entries.odin (encoding, leaf_find, slot_find), protdomain/contracts/ring/grant/adam/cpu rewritten, memory-resource + protdomain-resources + pml4_helpers deleted. lib/syscalls/memory.odin (mem_alloc/free, table_link), lib/alloc userland-only (page free needs oldSize > 0), adam fake_pages_alloc (gs.nextFakeAddr).
     * BOOTED 2026-12-04: throwaway adam/memtest.odin (DELETED after, user) passed; adam_start now dumps log before alive_loop. Covered: alloc/free refs, claim AddressInUse/Taken, domain create/share/LinkTable/delete/destroy refs, wait_on, cross-cpu grant spawn + wake + exit. nvme init + ifs mount + ifs_test ok. Bugs fixed: mem_alloc_userspace pass-2 break hit pass 1 when from == 0 (cpu0 always OOM); edit_share/edit_claim `or_return` dropped NoTable info (lib linked table at addr 0).
     * NO VIEWS / NO HANDLE PAGES (user 2026-12-05, supersedes KernelObject/ObjectHead bits + "Take leaves RO view"): kernel objects (ring, domain, contract) start with KernelObject{kind, entries}. A non-present entry's address bits hold the object ptr (entry_with_object / entry_object). Ring = named by its authority pages, domain = its 1 authority page: ring_create / prot_domain_create turn the caller's plain held W 4KB entries into ptr entries; handle = authority address. entries = ptr entries + temporary pins + 1 alive (OBJECT_ALIVE_ENTRY, dropped at teardown end). object_unref: 1 left = kill, 0 = free memory. Take = kernel_give (caller entry cleared, no view). Ptr entries are not plain held memory (leaf_holds false); share copies ring/domain ptr entries (4KB, no W/Present), contract entries not shareable. LinkTable onto a non-present held big entry splits it (children copy it); create returns .NoTable for big entries, lib loops. Ring destroy needs all authority pages (cap == authorityPages), .Busy if in flight. pe_run takes an explicit authority page. Code done 2026-12-05, builds, NOT booted.
     * Known open: kernel package has no tests left (pcid_race_test deleted with the pcid allocator). (b) FIXED: wait_on/ring_wait pin the 8-byte wait addr (refs_take) until wake/kill. (c) firstpe auth access now expects .NotRam (fake page).
     OLD STEPS (superseded by FINAL DESIGN):
     6. Every perm check -> walker: user_copy_in/out, user_range_accessible, user_mapped_range_accessible, user_range_covered, contract HasPerm, ring authority, protdomain_resolve_target, grant_spawn save area, wait_on.
7. Share/delete by entries, new MemRegion API. Delete resource table.
8. Authority bytes -> fake pages. Boot fake space start, adam gets all.
9. ensure_table returns error.
10. Disk line: pin visibility + reuse hole, disk window, PRP lists, nvme lib on rings, sharing.

DROPPED 2026-12-02: "kernel objects in caller-supplied memory" / resource table refactor (supply, seqlock, SoA table ABI, TableFull). Code half-done at HEAD 63b6b64.

## Ring (kernel/ring.odin, lib/syscalls/ring.odin)

Purpose: ONE ring SHARED by mutually untrusted programs; kernel mediation makes it safe. Adam makes queue pairs + rings.
- create: depths 2..65536, sq.entrySize <= 64, fields fit, doorbells %4, authoritySize 1..depth-1, cq.phys/entrySize %8, ranges disjoint, pinsPerEntry any (depth*ppe overflow checked). Caller W on authority + 4 ranges. cqPhase starts 1.
- Lock order: ringPool -> caller domain -> ring. Handle = pool index; resolve checks W on authority. Cap = COUNT of authority bytes caller covers with W (-> pages, decided 10).
- Slots: token = index into slots{owner, state, status, pinCount} + free-token stack. pins []^MemoryUnderlay (-> page refs): slot t owns [t*ppe, (t+1)*ppe).
- submit: per entry copy in, contract, stamp token, write SQ; one fence + doorbell.
- reap(handle, tokens, out): drain, per token RingReapEntry{status, done}.
- ring_wait(handle, deadline) nr 13: drain; own Done slot or waitAddr 0 -> .None; else unlock all, sleep like wait_on. Clients get only authority, no CQ access. Passed debug 2026-11-01 (sleep path not proven hit).
- destroy: pool WRITE lock, drain, inFlight > 0 -> .Busy.
- ring_domain_orphan(pd): frees Done, owner = nil on InFlight.

## Pins (done 2026-11-02, untested on qemu; underlay -> refs in new design)

- Pin pins the MEMORY, not the domain's permission. Contract op .Pin a=phys b=size: HasPerm check, then one ref per covered page into the token's pins. No room -> deny. contract_run_NO_LOCK defer releases pins[:used] on deny. ContractMemoryAccess passes nil (Pin always denies).
- ring_slot_free_NO_LOCK releases the slot's pins. No owner/domain lock needed.
- ring destroy: inFlight > 0 -> .Busy; Done slots freed by destroy itself.
- nvme contract (lib/nvme/contract.odin): built with emit + jumps_land_here, named regs, deny = falling off the end. Read/write paths: HasPerm, Pin, Accept.
- Cost: revoke not instant for in-flight IO. RAM: adam waits for refs[X] == 1 before re-giving (decided 6). Disk: open.

## nvme on rings (done)

- Adam: nvme_rings_create (adam/nvme-rings.odin): ring per cpu, authority back to back (ring i at i*(depth-1)), unmapped {.Write}. NvmeRings.v[i] = cpu i (zeroed if queues exhausted). nvme_rings_grant(rings, child, slots) gives W on authority only. drivers.odin failure path cleans up. contract in lib/nvme/contract.odin (lo/hi + 1 block + no PRP2 today), ring_desc(..., pinsPerEntry) (adam passes 1).
- Throwaway tests (user decides later): adam/ringtest.odin, adam/ringtest-nvme.odin + firstpe/ringtest.odin. firstpe builds only in debug.

## Disk window

- Contract embeds nothing: drop lo/hi, HasPerm on disk fake page (decided 8 math; adam gives). Allow everything nvme allows (any nlb, PRP1 offset, PRP2, lists). No ad-hoc limits.

## Plan / morale

- Goal after disk: os with net, gpu, keyboard, mouse, disk, screen. Proof PARKED (proof-design.md).
- Morale: user burned out (no pixel yet). Quick win: GOP framebuffer already in boot info (uefi/uefi-main.odin:187), framebuffer = plain mem perms.
- User style lessons 2026-11-19: simplest readable typed code; no rawptr/u64 stand-ins, no casts at use sites, no reflection/runtime type_info, no invented abstractions. Re-check past decisions before proposing workarounds.

## Future: networking

- rx devices need ring completion rules: Load from packet buffer, key = PORT_BASE+proto<<16+port, Deliver(key). Not built until networking.
- rx zero copy = page flip with UNMAPPED pool (no shootdown).
- tx header src-port check has same TOCTOU as PRP lists -> mediated region.

## Open (undecided)

- How programs get device access: see os-design.md Undecided.
- ifs forged-slot problem at boot scan.
- Perf: submit's O(depth) `owned` scan -> per-owner count (measure first).
