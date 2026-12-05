# todo

## 1. boot
- pmm.boot_alloc(p, bytes) -> phys
- map refs RO at REFS_ADDR, set refsCount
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
