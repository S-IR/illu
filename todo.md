# todo

## 1. boot
- exposed run (claude-memory.md "Exposed kernel state"):
  - kernel_main: kernelBytes computed (DONE); pass to mem_init (param type int vs u64 mismatch)
  - mem_init: runBytes = round_up(kernelBytes + refsBytes, 2MB); refs scan (pmm.odin:63) finds 2MB-aligned spot of runBytes
  - mem_init: zero refs tail of last refs page
  - layout: KernelState, cpus, cpu infos, refs (each RUN_PART_ALIGN); kernelState becomes pointer to run start
  - pointers inside run = phys (refs, cpus, cpuInfos)
  - after paging_init: build runBytes / 2MB PT pages, identity, {.Present, .User, .NX}
  - map the run into the entry region too (idt.odin:155 reads kernelState.cpuMeltdownVulnerable under user cr3)
  - domain create: link run PT pages into domain PD entries
  - remove REFS_ADDR, CPU_INFO_ADDR, SHARED_REGION_BASE, slot 255 copy (paging.odin:148), shared_region_map
- globals into KernelState: asm 6 via one root symbol to run (kernel_cr3_value, kernel_cpu_needs_verw, kernel_cpu_has_smap, kernel_xsave_mask, kernel_has_xsavec, kernel_init_xsave), idt/GIDTDescriptor, gKernelCtx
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

## 2. contracts (B)
- [DECIDE] ops: state ld/st, pin/unpin, doorbell, cq read
- contract object in program pages
- contract_create, contract_memory_access
- submit/reap via rules, delete ring.odin
- [DECIDE] who reaps after domain death
- per-command memory (PRP lists)
- lib/syscalls, lib/nvme, adam tests on new api
- prove interpreter + pins
- update contracts.md, os-design.md

## 3. fs
- nvme lib over contracts, per-cpu queue
- ifs_test through it
- disk perms = fake pages, extents page aligned
- [DECIDE] disk reuse: sparse per-range counts
- [DECIDE] multi-writer disk alloc
- 2nd program, out-of-file write denied
- ntdll file calls -> ifs
