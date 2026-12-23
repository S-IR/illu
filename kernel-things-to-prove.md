# kernel things to prove

Written 2026-12-23 from the code in the working tree. A line is done when the prover says Proven for it on the shipped `kernel.elf`.

Tags:
- **[BROKEN]**: false today. See "Broken today" at the end.
- **[OPEN]**: waits for a design decision (todo.md, kernel/undecided.odin).
- **[HW]**: true only if the hardware does what the manual says.

## 0. What this list can and cannot promise

- If every line is proven, the remaining bugs can only be in: the list itself (a line missing or worded wrong), the hardware, the firmware, the loader, or the prover.
- Section 1 is the safety net for a missing line. It holds for every instruction, so it does not depend on somebody remembering a case.
- Trusted, not proven here: CPU and chipset, UEFI memory map and ACPI tables, `uefi/` (loader), lld, the prover and Zydis. The Odin compiler is not trusted: we prove its output.
- Code in `kernel.elf` that no kernel entry point reaches (`efi_main`, `acpi::*`, `pci::*`) is not covered. Prove that it is unreachable.
- Entry points to start from: `kernel_start_setup`, `trampoline_start`, `ap_init`, `syscall_entry`, `syscall_entry_meltdown_safe`, `irq0..irq245`, `isr0..isr31`, `run_abort`.

## 1. Rules for every kernel instruction

Checked on every path from every entry point. No harness per fn.

### Memory
- Every read and write stays inside one of: this cpu's stack, the kernel image, the run, the object the pointer was made for, or memory that just passed a permission check.
- Every array and slice access is in bounds, also where the compiler removed the check: `cpus`, `cpuEntries`, `gdts`, `stacks`, `cpuInfos.cpus`, `pcidSeenGen`, `idt`, `exceptionNames`, `mwaitHints`, `grants`, `sleepers`, `refs`, `kernelImg.segments`, `regionsBuf`, `offsetsBuf`, `slotBuf`, ring slots, ring free tokens, contract rules, contract registers.
- No nil dereference. No address with bits 47..63 that differ from bit 47 (that is #GP, not #PF).
- No read of memory that was never written: stack buffers (`regionsBuf`, `slotBuf`, `offsetsBuf`), padding, freshly given pages.
- No write to `.text` or `.rodata`. No write to a constant after boot (`kernelCr3Value`, `xsaveMask`, `cpuNeedsVerw`, `cpuHasXsavec`, `gKernelCtx`, `idt`, `kernelState` pointer).
- No use of memory after it was given back: domain object, pml4, table pages, ring memory, contract rules.
- No pointer to a fn's own stack frame lives longer than the frame.
- `movaps` and other aligned instructions get aligned addresses. `rsp` is 16-byte aligned at every call.
- An atomic access never crosses a cache line. `u64` atomics are 8-byte aligned.
- Overlapping `mem.copy` ranges never happen, or `memmove` is used.

### Arithmetic and control flow
- No `assert`, `kensure`, `unreachable`, bounds check or `ud2` can be reached from ring 3 input.
- No unsigned wrap that the code does not check for, in every `+ - *` on sizes, addresses, counts, ticks and weights.
- No division by 0 (`grant_charge` weight, `% ring.sq.depth`, `memoryMapDescSize`, `calibrationMs`).
- No shift by the operand width or more, except where the code checks it (contract `Shl`, `Shr`).
- No narrowing cast that loses bits (`u16(limit)`, `u32(cpuCount)`, `u32(sqTail)`, `u8(trampolinePhys >> 12)`, `int(bytes)`, `u64 -> int` handles).
- Every indirect jump or call goes to a known fn. The only indirect ones are the assert handler in `context`, the IDT stubs, LSTAR and the trampoline.
- `ret` always returns to the address its `call` pushed. rbx, rbp, r12-r15 and rsp come back unchanged from every call, the asm fns included.
- The assert handler in `gKernelCtx` never returns.
- Every fn typed `-> !` never returns.

### Kernel stack
- The deepest path per entry point fits in 16 KB (`KERNEL_STACK_PER_CPU_SIZE`), and in 8 KB for IST entries.
- No recursion except `destroy_table`, which is at most 3 deep.
- An overflow hits a guard page in every page table the kernel can be running on, never other data.

### CPU state while in the kernel
- Interrupts are off everywhere except the `sti; hlt` and `sti; mwait` windows, and no lock is held in those windows.
- DF = 0, AC = 0, TF = 0, NT = 0, IOPL = 0.
- GS base points at this cpu's `CpuEntry` in every kernel instruction after the entry `swapgs`.
- No x87 or SSE instruction that can raise #MF or #XM (the kernel runs with the user's MXCSR).
- No AVX instruction in the kernel (only xmm state is saved with `fxsave` on interrupts).
- Privileged instructions (`mov cr*`, `wrmsr`, `lgdt`, `lidt`, `ltr`, `xsetbv`, `in`, `out`, `invlpg`, `swapgs`, `iretq`, `sysretq`, `hlt`) exist only in the known asm fns.

## 2. The one theorem that matters

Everything else in this list exists to make this true.

- **Authority**: a domain can read or write a byte only if a chain of grants from adam gives it that right now. In detail, for every domain D and every physical byte B:
  - ring 3 code of D reads B only if D's tables map B with `.Present` and `.User`.
  - ring 3 code of D writes B only if the leaf also has `.Write`.
  - ring 3 code of D runs B as code only if the leaf has no `.NX`.
  - the kernel reads or writes B on behalf of D only if D could do it itself at that moment. **[BROKEN]** (watched address)
- **No forging**: a syscall by D adds rights to a target only if D holds those rights at that moment.
- **Revoke is final**: when Delete returns, no cpu can use the removed mapping, not even through a stale TLB.
- **Kernel memory is private**: no ring 3 code can read or write the kernel image, the run, kernel stacks, domain objects or page tables.
- **Isolation**: what D does changes nothing another domain can observe, except through memory both map, `CpuInfo.grantedWeight`, scheduling time, and the return values of syscalls on handles D was given.
- **Availability**: no sequence of ring 3 instructions or syscalls halts, reboots or hangs the kernel.

## 3. Invariants of the kernel's data

True whenever the lock that guards the data is free. Every syscall, interrupt and boot step must keep them.

### Page tables of a domain
- The pml4 and every table below it is a page that the kernel owns: not mapped `.User` anywhere, not free, not part of any other domain.
- The tables form a tree: no table page is reachable twice, no cycles, depth exactly 4.
- Every present non-leaf entry has exactly `.Present .Write .User`, no `.NX`, no `.PS`, no `.Global`. So the leaf alone decides the rights, which is what `leaf_find` assumes.
- Every entry is either 0 or a valid present entry. A non-present entry holds no address bits (L1TF).
- Every leaf has address bits aligned to its size, bits 12.. up to the physical address width only, no reserved bits set.
- Every leaf has `.Global` clear.
- Every `.User` leaf is below `USER_ADDR_END`, or is one of the shared cpu info pages.
- Slot 255 (`SHARED_PML4_INDEX`) is the same entry in every domain and equals the kernel pml4's. Under it only the cpu info pages are mapped, read only and `.NX`.
- Slots 256..511 are 0.
- The kernel image, the run and all kernel stacks are mapped U=0 at logical = physical in every domain. Stack guard pages are not mapped.
- The domain's own object, pml4 and table pages are mapped U=0 in the domain itself.
- No physical page that is a table, a domain object or kernel memory is mapped `.User` in any domain, at any logical address. **[OPEN]** (todo.md 1: the given pages must leave the caller)
- A 1 GB leaf exists only if the cpu has 1 GB pages.
- The same physical page is never mapped with two different cache types (PWT, PCD). Today `syscall_mmap` lets the caller pick PWT and PCD while the kernel maps the same ram write-back. **[OPEN]** (I am not certain this can hurt us on our hardware. The Intel manual says to avoid it.)

### Kernel page table
- Maps every page that any domain can map, at logical = physical, so a kernel access on kernel cr3 never faults.
- Kernel `.text` is not writable, everything else is `.NX`. The trampoline page is the only exception.
- Is never changed after `adam_init` (no lock guards it).

### ProtectionDomain
- `magic == PROTDOMAIN_MAGIC` exactly while the domain is alive.
- `pml4` is page aligned, not 0, below the physical limit, bits 0..11 clear.
- `weightFree` + the weights of all its grants on all cpus == `SCHED_WEIGHT_TOTAL`.
- At most one grant per cpu.
- `tlbGen` is never 0, only grows, and no two domains ever get the same gen.
- `pcid` is 0, or unique for the whole uptime. Never 1 (`KERNEL_PCID`), below 4096.
- `authorityPtr`: today it is stored and checked, and nothing uses it later. Prove what it is for, or remove it. **[OPEN]**

### CpuState
- `grants` is sorted so that the last one has the lowest virtual time.
- Every queued and sleeping grant has: a live domain, `weight` in 1..`SCHED_WEIGHT_TOTAL`, a 64-byte aligned save area, an entry in 1..`USER_ADDR_END`-1.
- `virtualTime - floorVirtualTime < GRANT_VIRTUAL_TIME_SPAN` for every queued grant.
- `floorVirtualTime` never goes back.
- `len(grants) + len(sleepers) + running <= MAX_GRANTS_PER_CPU`, so `inject_at` and `append` never fail.
- `cpuInfo.grantedWeight` == sum of the weights on this cpu.
- `currentGrant.domain == nil` exactly when the cpu runs no domain, and then cr3 is the kernel's.
- `currentGrant.weight == 0` with a domain set means killed, and only the cpu itself clears the domain.
- `sliceArmed` is true exactly when a TSC deadline is set for this slice. If others wait, it is armed or an IPI is on its way.
- `cpu_index(cpu)` is right for every `CpuState` pointer in use.
- `cpuEntries[i].cpu == &cpus[i]`, `kernelStackTop` is the top of stack i, 16-byte aligned.

### Memory accounting (pmm)
- `refs[page]` is `REFS_NOT_RAM` for everything that is not ram, 0 only for pages nobody uses.
- `boot_alloc` returns pages that were 0 in `refs`, are ram, are zeroed, and are not in: kernel image, adam image, run, trampoline, loader data still in use, memory map still in use, firmware runtime memory, page 0.
- `bootAllocNextPage` never skips over or goes back into used pages.
- After adam runs nothing calls `boot_alloc` (it has no lock).
- `free_pages` is only called for pages the kernel owns, once per page.

### Run layout
- `cpus`, `cpuEntries`, `gdts`, `pcidSeenGen`, `cpuInfos` and `refs` do not overlap, are aligned, and fit in `runBytes`, for every cpu count from 1 to the maximum.
- `cpuInfos` sits on its own pages, so mapping it to ring 3 shows nothing else. The bytes after the last `CpuInfo` are 0.
- No multiplication in `run_layout` wraps for any cpu count that `kernel_main` lets through.

### Descriptor tables
- GDT: selectors are 0x08 kernel code, 0x10 kernel data, 0x20 user data, 0x28 user code 64, 0x30 TSS, with the right DPL and type bits.
- TSS: `rsp[0]` and `ist[0]` point at this cpu's stacks. `iomapBase` is at or past the TSS limit, so ring 3 has no I/O ports.
- IDT: every vector the hardware can deliver has a present gate with the right handler, selector 0x08, DPL 0, interrupt type.
- NMI, #DF and #MC use IST 1. No other vector does.

## 4. Permission checks

- `leaf_find(pml4, a)` returns exactly what the cpu's page walk would give for `a`: found, physical base, size, rights. For every table content that keeps the invariants. **[HW]**
- `user_leaf_at_NO_LOCK` returns ok only for a `.User` leaf with logical == physical, below `USER_ADDR_END`.
- `user_range_accessible_NO_LOCK(d, a, n, w)` is true exactly when `n > 0`, `a + n` does not wrap, and every byte of `[a, a+n)` is present, `.User`, identity mapped, and `.Write` if `w`.
- `mem_region_range_valid`: true exactly when size > 0, no wrap in physical or logical, logical end <= `USER_ADDR_END`, the page size is usable, and all three values are page-size aligned.
- `mem_region_valid`: the above, and `.Present` set, `.PS` and `.Global` clear. An unknown `pageSize` byte from ring 3 is refused.
- `ranges_overlap` is right for all ranges that do not wrap, and is never called with ranges that wrap.
- `region_flags_grantable(want, have)`: true only if want gives no right that have lacks: no write from read-only, no execute from `.NX`, same cache bits.
- Flag bits that `lmem.PageFlags` does not name (5, 6, 9..62, so also the address bits) can never get from a syscall argument into a page table entry.
- `region_grantable_NO_LOCK`: every byte of the region is held by the owner, identity mapped, with flags that allow the wanted ones.
- `region_mappable`: true only if no page of the region is mapped and no table would be replaced by a big page.
- `region_mapped`: true only if every page is a `.User` leaf of exactly this size and physical address. So Delete can never remove a kernel mapping.
- `kernel_memory_contains` covers the whole image, run and all stacks, guard pages included.
- `protdomain_resolve_target_NO_LOCK`: success means the handle is the caller itself, or a live domain object that somebody deliberately gave to the caller. A value the attacker wrote anywhere can never pass. **[OPEN]** (todo.md 2)

## 5. Page table changes

- `map_page` sets exactly one leaf, to `phys | flags | .Present` (+ `.PS`), and changes no other translation. On `.NoTablePage` no translation changed.
- `ensure_table` zeroes the new page before the entry that points to it can be seen by another cpu.
- `unmap_page` clears exactly one leaf and changes no other translation.
- `region_map` maps all pages of the region or, if tables are missing, the caller never sees a half-mapped region. (Today the callers count tables first and assert.)
- `page_tables_needed` and `region_tables_needed` count at least as many tables as `region_map` then uses, for every set of regions in one call.
- `protdomain_pages_enough` true implies `protdomain_new` never runs out of pages, including the tables needed to map its own tables.
- `protdomain_new`: the result has all invariants of section 3, contains the regions and nothing else that is `.User`, and `unused` is exactly the pages it did not take.
- Given pages do not overlap each other, the regions, or anything the kernel uses. **[OPEN]**
- `pml4_destroy` frees every table page once, frees no leaf, does not follow slot 255, and does not touch kernel memory.
- After `protdomain_free` no cpu has this pml4 in cr3 and no cpu's tables, grants, sleepers or rings point at the domain.

## 6. TLB

- When a Delete returns, no cpu holds a translation for any removed page, with or without PCID, with or without the Meltdown path.
- The gen is published after the last page table entry of the call is cleared.
- `domain_cr3`: the no-flush bit is set only if this cpu already flushed this pcid at this gen or later.
- `tlbAckGen >= gen` on a cpu implies the cpu's TLB has nothing older than gen for the running domain.
- A cpu that starts running the domain during a shootdown either is seen by the shootdown or loads the new gen. (Store `currentGrant`, fence, load `tlbGen` against store `tlbGen`, load `currentGrant`.)
- A cpu on the kernel cr3 never accesses memory through a stale domain translation. `KERNEL_PCID` is used by nothing else.
- Global pages are never used, so a cr3 write flushes everything it must. CR4.PGE stays 0.
- After a freed table page is reused, no cpu's paging-structure cache still points into it.
- `kernelCr3Value` with the no-flush bit is right only because the kernel table never changes after boot. Prove that it does not.

## 7. Syscalls

For all of them:
- Every argument value is safe, all 2^64 of them, in every register. Unknown numbers return an error and change nothing.
- On error nothing changed, except where the line below says otherwise.
- User memory is read once per value. Another cpu can change it at any time, so a second read may differ.
- User memory is touched only after a check, and the check still holds at the moment of the access (same lock held, or same page tables).
- Returned registers hold only the result. No kernel or foreign value.
- cr3 on return is the caller's. The kernel cr3 is used only in the syscalls in `syscall_touches_foreign_memory`, and every syscall that touches foreign memory is in that list.
- A killed caller never returns to ring 3.

Per syscall:
- `MMap`: the caller gets exactly the pages it asked for, zeroed, owned by nobody else, aligned per region, at non-overlapping offsets. Only `.Write .NX .PWT .PCD` come from the caller. **[OPEN]** (where the memory comes from)
- `ProtDomainCreate`: the new domain holds a subset of the caller's rights. Regions do not overlap each other in physical or logical, nor the kernel's own mappings, nor the domain's own pages. The handle works for the caller and for nobody else.
- `ProtDomainEdit` Add: the target gains exactly the regions, all of them held by the caller at that moment.
- `ProtDomainEdit` Delete: exactly the regions disappear, and the TLB lines of section 6 hold.
- `ProtDomainEdit`: caller and target may be the same domain. Regions of one call are checked against each other.
- `ProtDomainDestroy`: refused for the caller itself. Two cpus destroying the same domain free it once. **[OPEN]** (handle check happens before the lock)
- `GrantSpawn`: needs a handle, weight in 1..`weightFree`, a cpu that is online, an aligned save area the target can write, an entry below `USER_ADDR_END`, no second grant on that cpu.
- `GrantEdit`: weights stay balanced for raise, lower and 0. Weight 0 removes the grant in all three places it can be (running, queued, asleep).
- `WaitOn`: returns None if the value changed or after any sleep, Timeout if the deadline has passed at the call, and never sleeps forever if the value changed before or while going to sleep.
- `ContractMemoryAccess`: one access of exactly `len` bytes for 4 and 8, only inside memory the caller holds with the right direction. The user buffer is checked before a read that has side effects on the device.
- `DebugPrint`: prints only memory the caller can read, at most `DEBUG_PRINT_MAX` bytes.

## 8. Entering and leaving the kernel (asm)

- `syscall_entry`: no user value is used as a stack pointer or a kernel pointer before `swapgs` and the stack switch.
- The frame layout of `syscall_entry` equals `SyscallFrame`, the interrupt frame equals `InterruptFrame`, the save area offsets in `user_resume.inc` equal `UserSaveArea`.
- Arguments arrive in the right order in `syscall_dispatch` (a6 on the stack included).
- `swapgs` runs exactly once per ring change, on every path, including `syscall_noncanonical_trampoline`, `grant_exit`, `grant_switch_out`, `grant_fault` and `run_abort`.
- `sysretq` runs only with rcx below 2^47, ring 3 selectors, and IF set the way ring 3 left it.
- On return to ring 3 every register is either the result, the caller's own saved value, or 0. That covers rdi, rsi, r8-r10, xmm0-15 and the upper halves of ymm and zmm, x87, MXCSR, FS base, GS base, debug registers.
- An interrupt gives ring 3 back every register unchanged.
- `user_save_area_store` and `syscall_save_area_store` followed by the user resume code give back the exact same state: all 16 registers, rip, rflags, GS base, FS base, the enabled xsave parts.
- The save area write stays inside `size_of(UserSaveArea)` for every `xsaveMask` a user can store in it, and never faults.
- Bytes that ring 3 wrote into the xsave area can never make a kernel instruction fault.
- `run_resume`: everything it touches after the cr3 write is mapped in the domain's table (image, stack, GDT, TSS, IDT).
- `run_resume` clears all registers except rdi and rsi, and resets x87, SSE, AVX and AVX-512 state.
- `run_abort` starts `grant_loop` on an empty stack with the right alignment.
- An NMI or #MC in the middle of any entry or exit path (wrong GS, wrong cr3, user rsp) halts cleanly or returns correctly, never continues with wrong state.
- A second NMI or #MC while the first handler runs does not corrupt a frame that is still used (both use IST 1).
- An exception in ring 3 always ends in the domain's own fault entry or in the end of its grant.
- An exception in the kernel always halts. It never returns to ring 3.

## 9. Grants and scheduling

- `grant_enqueue` keeps the order for every input and every virtual time distance that can happen.
- `grant_pop` takes the grant with the lowest virtual time.
- `grant_charge` never wraps and never gives 0: `tscTicksPerMs * 5 * 1_000_000 / weight`.
- Fairness: over a long time each runnable grant gets time in proportion to its weight. The bound on how far off it can be has a number.
- A sleeper that wakes does not get a bonus for the time it slept, and is not punished for more than one slice.
- `grant_wake_locked`: a sleeper wakes if its value changed or its deadline passed. It looks at every sleeper once.
- `grant_wake_locked` reads the watched address only if the domain still has the right to it. **[BROKEN]**
- `cpu_sleep`: no lost wakeup. A grant, a kill or a change that comes between the check and `mwait`/`hlt` still wakes the cpu.
- With more than one sleeper, or without `mwait`, a changed value is seen within 1 / `SLEEPER_POLLS_PER_MS` ms.
- `mwaitHints[idleLevel]`: the index is always below `idleCount`.
- A contended cpu always has its slice timer armed when it enters ring 3.
- `tscTicksPerMs` is within a stated error of the real rate.
- `grant_kill_all` ends, and afterwards no cpu runs, queues or sleeps the domain.
- A killed grant leaves ring 3 within one interrupt.

## 10. Rings and contracts

All waits for the ring and contract memory decisions **[OPEN]**. The rules themselves:

- `contract_validate` true implies `contract_run_NO_LOCK` never asserts, never reads or writes outside the slot copy and the 8 registers, and stops after at most `len(rules)` steps.
- Every invalid op byte, register index, jump target and unused field is refused.
- `Add`, `Sub`, `Shl`, `Shr` refuse exactly when the result does not fit.
- `HasPermR/W` answers for the submitter, not for the contract's author.
- The bytes the rules checked are the bytes the device gets (checked on the kernel's copy, copied once).
- Reaching the end without `Accept` refuses. An empty rule list refuses.
- Ring create: every field combination that passes keeps all later accesses inside the checked ranges: `depth * entrySize`, `tokenOffset + 2`, `phaseOffset`, `statusOffset + 2`, `phaseBit`.
- The kernel still has the right to the queues and doorbells at every use, not only at create. (Same kind of bug as the save area.)
- `inFlight + freeCount + done slots == depth` always. Each token is in exactly one place.
- A token given out is not given out again before the device finished it.
- The tail never overtakes the head. The doorbell value is always `sqTail`.
- A completion for a token that is not in flight is ignored.
- A domain can reap only its own tokens. A token of a dead domain is freed at completion.
- Every access to `ring.mutable` holds `ring.lock`.
- One domain cannot use all slots (cap per domain).
- Memory a device may still write to is not given to anybody else until the device is done (pins). **[OPEN]**
- Each concrete contract (nvme first) lets through only: allowed opcodes, disk blocks and ram the submitter holds, no metadata pointer, no fused commands.

## 11. Many cpus at once

### Who may touch what
Every shared byte has exactly one of these rules, and every access in the machine code is checked against it. That is what "no data races" means here.
- **One cpu only**: its stack, its `CpuEntry`, its GDT and TSS, `pcidSeenGen`, `sliceArmed`.
- **Never changes after boot**: `kernelState` fields set in `kernel_main`, IDT, `cpuInfos` except the atomic fields, the kernel pml4.
- **Behind a lock**: page tables, `weightFree` -> `domain.lock`. `grants`, `sleepers`, `currentGrant`, `floorVirtualTime` -> `cpu.lock`. Ring state -> `ring.lock`. `pcidAllocator.next` -> its lock.
- **Atomic word with a rule** (next list).
- **Anybody, any time**: all ring 3 memory, all device memory.

### Atomic words and how they may change
- `currentGrant.weight`: another cpu may only store under `cpu.lock`. 0 stays 0 until the owner drops the grant.
- `currentGrant.domain`: only the owner cpu writes it.
- `domain.tlbGen`: only grows. Written under the domain write lock.
- `cpu.tlbAckGen`: only the owner cpu writes it.
- `tlbGenCounter`: only `atomic_add`.
- `cpuInfo.grantedWeight`: written under `cpu.lock`, read by anybody.
- `cpuInfo.online`: false to true once.
- `apReady`: 0 by the boot cpu, 1 by the starting cpu.

### Locks
- `Spinlock` and `RWLock`: at most one writer, never a writer together with a reader, the reader count never wraps, unlock only by a holder.
- Lock order, no cycles: domain (lower address first) -> `pcidAllocator` / `ring` -> `cpu` -> `serialPrintLock` -> `serialLock`.
- No fn takes a lock it already holds, also not a read lock while a writer waits.
- No lock is held while waiting for another cpu (shootdown, kill, AP start).
- Every path releases what it took, all early returns included. Fns that never return hold nothing.
- No lock is taken from an NMI or kernel exception that could already hold it, or the halt path does not need it.

### Protocols without a lock
- TLB shootdown (section 6).
- Kill: after `grant_kill_all` sees `currentGrant.domain != domain` everywhere, no cpu touches the domain object or its tables again.
- Two cpus that wait for each other in shootdown and kill both finish (each wait loop also syncs its own TLB or leaves if killed).
- Sleep and wake: `monitor`, check, `mwait` against store, IPI.
- Handle check and destroy: between the check of a handle and taking the target's lock the target can die. **[OPEN]**
- AP start: the trampoline page is not changed before the started cpu is done with it.

### Memory order
- Every plain store that another cpu relies on is ordered on x86: checked on the machine code, so a reordering by the compiler counts.
- Every IPI is sent after the stores it announces are visible (`wrmsr` to the x2APIC ICR does not wait for earlier stores). **[HW]**
- Doorbell writes come after the queue entries they announce.

## 12. Time

- Every syscall and interrupt ends. Each loop has a number that only goes down.
- The longest time with interrupts off has a stated bound. Today it grows with: region size / 4 KB (up to all of ram), `DebugPrint` length (256 bytes, about 67 ms at 38400 baud), 4096 grants + 4096 sleepers per wake, ring depth 65536.
- Lock waits are bounded: hold time times number of cpus. The spinlock is not fair, so one cpu can lose forever in theory. Decide if that is acceptable.
- No ring 3 program can keep a cpu, a lock or the serial port for longer than its share.

## 13. Boot

- The loader's promises are written down and checked: cpu count, stacks (page aligned, count == cpus), slices inside ram, image inside ram, `memoryMapDescSize` >= size of a descriptor.
- `mem_init` is right for every memory map: unsorted, overlapping, empty descriptors, unknown types, ram above 2^47.
- `firmware_reclaim` frees only memory nobody uses anymore: not the running stack, page tables, kernel params, PCI list, adam image.
- `paging_init` maps all ram once with the right rights, keeps guard pages unmapped, and the instruction after `write_cr3` is mapped.
- No page is both kernel image and free ram. Segments never share a page.
- Every cpu ends with the same CR0, CR4, EFER, XCR0, PAT, STAR, LSTAR, FMASK and SPEC_CTRL. In detail:
  - CR0.WP = 1 on every cpu.
  - SMEP on if the cpu has it. SMAP is not used today. Decide.
  - NXE on before the first `.NX` mapping is used.
- `FMASK` clears IF, DF, TF, NT, AC, IOPL.
- LAPIC timer, spurious, error vectors match the IDT.
- Every AP starts once, on its own stack, with its own `CpuState`, or boot stops with a message.
- BAR mapping: two BARs in one 4 KB page, a BAR over ram, a BAR above 2^47 and `addr + size` wrap are all handled or stop the boot with a message.
- Adam gets exactly: its image, PCI config pages, memory BARs, the PCI list, its stack, one save area. No kernel memory.
- Feature detection never says "safe" for a cpu that is not: `cpuid_meltdown_vulnerable`, `cpuNeedsVerw`, PCID, 1 GB pages, `xsavec`, invariant TSC.
- `XSAVE_AREA_BYTES` is enough for every enabled xsave part.

## 14. Side channels

Our prover cannot prove timing. These can only be checked as "the mitigation instruction is on every path":
- Meltdown cpus: on every exit to ring 3 cr3 is the domain's, and nothing secret of another domain is mapped in it. Today all kernel stacks are mapped in every domain, and they hold register values of other domains. **[OPEN]**
- `verw` runs on every exit to ring 3 when needed, and no other domain's data is loaded after it.
- L1TF: see the page table invariants.
- Spectre v1: an index from ring 3 is masked after its bounds check, where the result can be used as an address (`cpuIdx`, ring tokens, contract registers). Not done today. Decide.
- Spectre v2, branch history, return stack: nothing is done on a domain switch today. Decide.

## 15. Proposal for proving parallel code (not decided)

Goal: prove each fn once, alone, for any number of cpus. No list of interleavings.

1. Give every shared byte one rule from section 11. The prover checks each load and store in the machine code against it. No violation = no data race. On x86 a program without data races behaves as if the cpus took turns at the atomic instructions.
2. Lock = forget, then assume. When the code takes a lock, everything behind it becomes "any value that keeps the invariant". When it releases, the prover must show the invariant holds again. The `guards` argument our lock calls already pass is this table.
3. An atomic word has a rule for how others may change it. Each read gives any value the others could have written by that rule. Each own write is checked against it.
4. Ring 3 and device memory give a fresh unknown value on every read. That finds double reads for free.
5. The few protocols without a lock get an invariant about two cpus, me and any other. Each atomic step in the shipped code must keep it. Two are enough when the invariant only talks about pairs, so it holds for any number.
6. Deadlock: each lock has a number, and a cpu only takes a higher one than it holds.

Example, the TLB bug below. Invariant: "a cpu that acknowledged gen g has no translation for a page cleared for g". The step "clear region 2 after publishing g" breaks it.

## Broken today

Found by reading only, not run:
- A sleeping grant's watched address is still read after the domain lost the page. It can learn that the 8 bytes changed.
- A target domain can be destroyed by another cpu between the handle check and taking its lock. Edit, GrantSpawn and GrantEdit would then use freed memory. Not reachable today, because no second domain can be created.
