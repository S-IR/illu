# claude memory (terse)

## State
- main = f3f5a79 + reset commit 79cf662 + 5651739. Old rewrite (Claude, judged a mess) kept on branch `broken-rewrite`, not main.
- Kernel uncompiling on purpose while being rebuilt. Roadmap: "Roadmap" section below. Check holes: `odin check kernel -target:freestanding_amd64_sysv -no-entry-point -define:KERNEL_BUILD=true -define:TEST_NO_MELTDOWN=false -max-error-count:1000`.
- Goal: finish ifs, secure for many programs at once, perf really important.

## Address space (SASOS)
- Every pointer = phys, kernel included. Direct map deleted (KERNEL_DIRECT_MAP, directMapBase, phys_to_ptr/ptr_to_phys/phys_to_slice, DIRECT_MAP_LIMIT). Call sites now plain casts of phys. unmap_page/slot_available/slot_entry/table_empty take no p.
- Design (as before commit 45cec6a, see a4e5083): kernelPML4 identity-maps all RAM. Non-meltdown domain = all RAM identity U=0 + own pages U=1, kernel runs on domain cr3 (grant_wake_locked etc touch other domains' memory). Meltdown: domain gets kernel entry only, cr3 switch.
- SMAP off (deleted). WP off: still TODO (clear CR0_WP in cpu_enable_kernel_protections). Run is U=1 RO, kernel writes it.
- User to write (logic): identity map of all RAM in paging_init (skip kernel image + trampoline pages), clear CR0_WP, map_page `lowerHalf` check, kernel-half table loop + pml4_share_kernel_half, map_kernel_mmio addr + bound, mem_init RAM-desc bound (was DIRECT_MAP_LIMIT).
- Entry region + kernel half DELETED (code), rewrite list in "Roadmap" NEXT SESSION.

## Exposed kernel state (the run)
- All kernel state readable by every program, written only by the kernel. One contiguous phys run, 2MB-aligned, identity, U=1 RO. Kernel builds its PT pages once; every domain links them.
- Layout: KernelState, cpus, cpu infos, refs last. Each part RUN_PART_ALIGN (64). run_layout(cpuCount) in kernel-state.odin. mem_init finds it (p.runPhys, p.runBytes), refs at runPhys + kernelBytes.
- kernelState: ^KernelState, set in kernel_main after mem_init (bootPMM local copied in, never used after).
- Pointers inside the run = phys.
- All globals go into KernelState (proofs). asm reaches them via ONE exported root symbol pointing to the run. Left: asm 5 (kernel_cr3_value, kernel_cpu_needs_verw, kernel_xsave_mask, kernel_has_xsavec, kernel_init_xsave), idt/GIDTDescriptor, gKernelCtx. pmm globals already in PMM.
- REFS_ADDR / CPU_INFO_ADDR / SHARED_REGION_BASE / slot 255 / shared_region_map are WRONG; remove.
- Boot inputs bounded by kensure (cpuCount <= u32, RAM descs) so later casts are safe.

## Design decisions kept from broken-rewrite (reuse)
- Page tables ARE the permissions. Held-but-unmapped = non-present entry.
- refs[page]: u32 replaces bitmap/underlays; free <=> refs == 0; read-only visible to programs.
- No kernel allocation after boot. Kernel objects + page tables from program-given pages.
- Contracts (stateful, B) replace kernel rings logic. Kernel knows NO nvme/list format.
- Open disk problem: per-command memory (PRP lists) must come from the program, must not serialize per-cpu rings. Per-slot worst-case reserve rejected. Flipping entries under the domain read lock = hole.

## Work rules (user)
- Asserts: `assert_contextless` in contextless procs, plain `assert` otherwise. No message text.
- print.kensure ALWAYS has a message: it is a production crash.
- Never invent limits or design and present them as fact. Facts: cite file:line or spec. Proposals: label them, user decides.
- Never claim something unchecked. Check proposals against CLAUDE.md + root mds before sending. Audit concurrency before proposing lock changes.
- Never recommend least-work-now options that cost perf or break design. No "fix later" options.
- Default: step-by-step pseudocode, user writes code. Write files only when asked. "you do it" = do it. No comments in code.
- Keep answers SHORT, caveats first. Explain jargon. Concrete trace tables.
- Context = working tree only. Git history only when the user asks.
- APIs batched + async, never block. err is the LAST return value (except syscall_dispatch / raw foreign decls).
- _NO_LOCK fns take no locks. Never nest domain read locks.
- Never boot qemu: user runs `.zed/debug.sh` / `.zed/prod.sh`. Build: `odin run . -debug`.
- Words: "grant" = CPU time slices ONLY. Memory: share / give / delete.
- Code style: simplest readable typed code, no rawptr/u64 stand-ins, no casts at use sites, no reflection, no invented abstractions, no `using` inheritance.
- Refactor split: Claude does tedious no-new-logic work (delete, move, types). User writes new logic.

## Toolchain
- Odin dev-2026-12:4c5b00e43. `odin run . -debug` builds.

## Next (2026-12-16), boot step 1 progress
- DONE: paging_init identity-maps all good RAM into kernelPML4 ({.Present,.Write,.NX}, no Global), image + trampoline mapped first, loop skips taken slots. ADDRESSABLE_END :: u64(1) << (PT_SHIFT_PML4 + 8) in paging.odin; map_page asserts logical < it. ensure_table: new tables {.Present,.Write,.User}, no user/write params.
- [DECIDE] guard pages (cpu stacks): boot_alloc stacks + guards before identity fill and skip them (Claude rec), or fill then unmap (needs big-page split).
- map_kernel_mmio (pmm.odin:188): logical = phys, bound by ADDRESSABLE_END, drop kernelGlobalFlag.
- mem_init RAM desc kensure (pmm.odin:62): ADDRESSABLE_END replaces DIRECT_MAP_LIMIT.
- cpuid.odin:160: clear CR0_WP.
- USER_ADDR_END (protdomain-resources.odin:30) must become pmm.ADDRESSABLE_END when SHARED_REGION_BASE is removed.
- Audit of f3f5a79..working tree unfinished: read through pml4_helpers; pmm.odin, print, protdomain*, ring, syscall, trampoline, lib/* unread. Found (certain, unfixed, user decides): cpu_infos_bytes int -> casts cpu.odin:82,218; pmm.odin:86 cast chain; asserts with message pmm.odin:37,38 pml4_helpers.odin:14 idt.odin:64; run_layout cpusOffset/cpuInfosOffset unused; kernelState.cpuInfosPhys == cpuInfos (redundant); adam.odin:70 guard page mapped flags {} = present + executable; `illu` binary untracked (git rm --cached, not committed).
- Snapshot of tree before 2026-12-16 fixes: git stash entry "snapshot before claude fixes 2026-12-16".

## Roadmap (was todo.md)
### 1. boot
- exposed run (claude-memory.md "Exposed kernel state"):
  - kernel_main: kernelBytes computed (DONE); pass to mem_init (param type int vs u64 mismatch)
  - mem_init: runBytes = round_up(kernelBytes + refsBytes, 2MB); refs scan (pmm.odin:63) finds 2MB-aligned spot of runBytes
  - mem_init: zero refs tail of last refs page
  - layout: KernelState, cpus, cpu infos, refs (each RUN_PART_ALIGN); kernelState becomes pointer to run start
  - pointers inside run = phys (refs, cpus, cpuInfos)
  - after paging_init: build runBytes / 2MB PT pages, identity, {.Present, .User, .NX}
  - meltdown domains: map the run U=0 too (idt.odin:155 reads kernelState.cpuMeltdownVulnerable under user cr3)
- NEXT SESSION (kernel won't compile until done): entry region + kernel half DELETED (KERNEL_ENTRY_REGION, entry_region_alloc, entryRegionNext, kernel-half table loop, pml4_share_kernel_half). Rewrite:
  - cpu.odin:71,75,79 (gdts, cpus, cpuEntries) and :118,:132 (kernel + IST stacks): boot_alloc phys; stacks get an extra guard page left unmapped everywhere
  - protdomain.odin:35: domain create links kernel memory (non-meltdown: all RAM U=0; meltdown: entry pages + run only)
  - paging_init: identity map all RAM (skip kernel image, trampoline, guard pages); map_page lowerHalf check; map_kernel_mmio; mem_init RAM bound; clear CR0_WP
  - domain create: link run PT pages into domain PD entries
  - remove REFS_ADDR, CPU_INFO_ADDR, SHARED_REGION_BASE, slot 255 copy (paging.odin:148), shared_region_map
- globals into KernelState: asm 5 via one root symbol to run (kernel_cr3_value, kernel_cpu_needs_verw, kernel_xsave_mask, kernel_has_xsavec, kernel_init_xsave), idt/GIDTDescriptor, gKernelCtx
- refs_take / refs_release
- [DECIDE] PTE encoding: held unmapped, contracted
- perm checks walking pml4
- [DECIDE] kernel objects in program pages, handle format
- page tables after boot from program pages
- [DECIDE] big page over empty table
- claim syscall replaces mmap, userland allocator scans refs
- prot_domain create/edit/destroy on pml4 + refs
- [DECIDE] grants: grantCpus, run queue storage
- [DECIDE] pcid recycle
- unmap adam stack guard page
- boot test

### 2. contracts (B)
- [DECIDE] ops: state ld/st, pin/unpin, doorbell, cq read
- contract object in program pages
- contract_create, contract_memory_access
- submit/reap via rules, delete ring.odin
- [DECIDE] who reaps after domain death
- per-command memory (PRP lists)
- lib/syscalls, lib/nvme, adam tests on new api
- prove interpreter + pins
- update contracts.md, os-design.md

### 3. fs
- nvme lib over contracts, per-cpu queue
- ifs_test through it
- disk perms = fake pages, extents page aligned
- [DECIDE] disk reuse: sparse per-range counts
- [DECIDE] multi-writer disk alloc
- 2nd program, out-of-file write denied
- ntdll file calls -> ifs
