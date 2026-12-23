# next

Read this first after a restart. Written 2026-12-23. Delete lines when they are done.

## Do this first: make page table walks provable

Work directly in this repo, not in a copy (user, 2026-12-23). Prover code may be changed without asking.

`user_range_accessible_NO_LOCK` and `region_grantable_NO_LOCK` give Unknown, "too much work", after about 20 s. Every permission check on user memory goes through that walk, so nothing about authority can be proven before this works.

Measured:
- The time goes into single solver questions, not into the number of paths. In `user_range_accessible_NO_LOCK`, the question at the first present-bit test (+5a) costs 80 to 200 million work, and `WORK_LIMIT` is 200 million for a whole attempt.
- Tried and removed, no help: a small work budget for each "can this branch happen" question, and skipping load pairs whose addresses can never be equal.

Ideas, not verified:
- `blast_load` splits every 8 byte read into 8 byte loads and compares each with every earlier load, with 64 bit addresses. Treating an aligned 8 byte read as one thing should shrink this a lot. Measure the number of loads and pairs first.
- The loop guesser only makes "every earlier trip" facts when the counter goes up by 1 (`loop_counts_up`). These loops step by the leaf size, so a claim about every page in the range also needs a new kind of guess.
- `leaf_find` is inlined in the shipped kernel, so it cannot be proven alone and reused.

Done when these harnesses, added to `prove/kernel-proofs/proofs.odin`, are Proven and the last one is Fail:

```
prove_user_range(domain, addr, size, write)
	if accessible do assert(size != 0 && addr + size > addr && addr < USER_ADDR_END)
prove_user_range_pages(domain, addr, size, write, at)
	if accessible and at is in [addr, addr + size)
		the leaf for at is present, .User, identity mapped, and .Write if write
prove_grantable_never_stops(owner, r)
	if !region_is_valid(r) do return
	region_grantable_NO_LOCK(owner, r)
prove_grantable_never_stops_FALSE(owner, r)
	region_grantable_NO_LOCK(owner, r)
```

All of them start with `assume.stack_is_private()`.

How to run: `prove/README.md`. Use `diskimg/kernel.elf` after a release build (`odin run .`). `prove/build-dir/kernel.elf` is older than the 2026-12-23 bug fixes, do not use it.

After every prover change run the samples, the reuse tests and the cpu check (scratch files, at the end). No `_FALSE` harness may ever be Proven.

Do not prove these yet, the refactor below changes them: MMap, ProtDomainCreate, ProtDomainEdit, `protdomain_new`, everything in ring.odin and contracts.odin. The page table walk fns above are not touched by it.

## After that, in this order (proposal, the user decides)

1. Out-of-bounds: every access must be inside memory the fn may touch.
2. Loops that write memory, then reuse of proofs of fns that write memory.
3. mul, atomics, then SSE.
4. Shared memory rules for many cpus (`kernel-things-to-prove.md` section 15, a proposal, not decided).

The goal is a kernel without bugs, not proven fns. Measure progress by the lines of `kernel-things-to-prove.md` that are proven. So far: `mem_region_valid` and `mem_region_range_valid` equal their spec.

`kernel-things-to-prove.md`, "Broken today", lists the known kernel bugs that are left, all found by reading only.

## State

- The kernel compiles, debug and release. Nothing is committed: the kernel changes and the prover rewrite are both only in the working tree.
- Copies of this tree were built and booted in qemu with 4 cpus: debug with the Meltdown path forced on, debug with it off, and release. All reach adam, and adam stops on purpose at its first mmap: `adam/ringtest.odin(38:2) runtime assertion: mmapErr == .None`.
- Checked in those boots with a throwaway test in adam: handles, grants on two cpus, wait_on, edit add and delete, plain contract access, and creating, running and destroying a domain on pages handed to the stub.
- Not tested: rings, contract rules, mmap, real hardware, more than one program at a time.
- The prover handles shifts, globals, and reuse of Proven harnesses (`prove/theorem.odin`, rules in `prove/README.md`). No kernel caller has reused a proof yet.

## What changed in the kernel

- The removed fields stayed removed: `grantCpus`, the resource table, the domain and ring pools, the kernel heap.
- Grants live in fixed arrays in `CpuState` (4096 grants and 4096 sleepers, `CpuState` is 491,648 bytes). A full cpu returns `.CpuFull`.
- Permission checks walk the caller's page tables. A user address only counts if logical == physical.
- Kernel cr3 only in the syscalls that touch other domains' or device memory (`syscall_touches_foreign_memory`).
- Handle = pointer to the domain + magic. The page must be present with U=0 in the caller's tables (`protdomain_resolve_target_NO_LOCK`).
- `protdomain_new` is the one build fn for adam and the create syscall. It gets a list of pages (domain object, pml4, then table pages), allocates nothing and has only asserts. `protdomain_pages_needed` and `protdomain_pages_enough` count first.
- `gdts`, `cpuEntries` and `pcidSeenGen` moved into the run, so mapping the run into a domain covers them.

## Kernel refactor: decided, not written

The design is in todo.md, "Decided (2026-12-23)". The user has not said who writes it: ask, and until then do not write it into the kernel files (CLAUDE.md: the user writes by hand from small steps).

1. Programs can read `refs`: `refs_share` next to `cpu_infos_share` in `kernel/cpu.odin` maps the refs array at `REFS_ADDR` with Present, User, NX and no Write. The array starts page aligned.
2. Map and unmap count in `refs`.
3. Edit op `Claim` replaces the MMap syscall. Adam gets past its first mmap.
4. Page tables and domains from given free pages.
5. Rings and contracts from given free pages. Contract rules get `Mul` and `Div`.

Until then the fns in `kernel/undecided.odin` refuse on purpose: no mmap (adam stops there), no new domains, no rings, no contracts.

Do not forget in the refactor:
- Create: `protdomain_pages_from_caller` must check `protdomain_pages_enough` and that the pages do not overlap each other or the regions, take the pages away from the caller, and give back the unused ones. The new domain's object must be mapped U=0 in the caller, or its handle is refused.
- Edit and mmap cannot be given table pages yet, so they return `.NoTablePage` when one is missing. Given table pages must also be mapped U=0 in the target.
- A target domain can be destroyed by another cpu between the handle check and taking its lock.
- No contract can exist yet, so contract access only does the plain permission check. The rules must run again once contracts have a home.
- Pcids are not reused. Once they run out, new domains get pcid 0.
- Regions without `.Present` are refused.
- `mem_free_userspace` passes only an address and size 0, so the kernel refuses it.
- Destroying a domain must deal with its rings again.
- Programs no longer get the page refs mapped at `REFS_ADDR`.

## Scratch files (in /tmp, a reboot deletes them)

In `/tmp/claude-1000/s/075821341307/scratchpad`:
- `rt.bin` and `rtp.bin`: the shift, global and reuse tests. Sources in `tree/rt` and `tree/rt-proofs`. Run `prove/build-dir/prove rt.bin rtp.bin`: 25 Proven, and 13 Fail that are all named `_FALSE`.
- `cpurefresh.sh` (exits 1 when the build is clean), then `native/one.sh <seed>`: random instructions compared with the real cpu. It prints `ok`.
- `prove-before/`: the prover before shifts, globals and reuse.

In `/tmp/claude-1000/s/358569583117/scratchpad`:
- `kern.py <kernel.elf>`: counts what blocks each own fn. It does not know about shifts and globals yet.
- `loopfuzz`, `sat`, `rules`, `rup`: older prover checkers with their own copy of the prover sources.

In `/tmp/claude-1000/s/622739543015/scratchpad/q`:
- `build.sh` + `boot.sh`: qemu tests for the fixed kernel bugs (I/O ports, FS base, save area, stale TLB, long sleeper, spurious interrupt, write protect, DebugPrint, contract access). `build.sh` puts test hooks into the repo, builds, and takes them out again, so run builds one at a time. Boots can run in parallel.
