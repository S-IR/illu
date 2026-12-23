# todo

## Kernel memory refactor (goal)

No hidden kernel allocation after adam starts. Every memory the kernel needs is given by the caller: prot domains, their page tables, rings, contract rules.
One build fn shared by adam_init (memory from boot_alloc, no perm checks) and the syscalls (check caller perms on the given memory, then call the same build fn). Build fn: no perm checks, only asserts.
pmm.map_page already takes caller-given `tables: ^[]u64`.

## Decided (2026-12-19)

- Ownership: the page tables hold the memory perms.
- Handle: a pointer to the domain + a magic value.
- Destroy: the domain object, pml4 and table pages get freed like anything else.
- Table pages: the kernel counts how many it needs first.
- Handle check: the kernel walks the caller's page tables, the domain pointer's page must be present with U=0, plus the magic. Domain objects are mapped U=0 in the tables of domains allowed to use them.
- Kernel cr3: never by default, only in the syscalls listed below (user: "in the very specific those syscalls not default"). A domain's own object, pml4 and table pages are mapped U=0 in itself, so checks on the caller need no switch.
- Kernel mappings in a domain's tables: only what the kernel needs by default (kernel image, run, kernel stacks, the domain's own memory). Syscalls that touch memory the caller doesn't map switch to kernel cr3: ring_submit / ring_reap / ring_cq_drain, contract_memory_access, prot domain create / edit / destroy, grant_spawn (walks target tables). grant_wake_locked / sleep_target already run on kernel cr3 (grant_loop).

## Decided (2026-12-23)

- `refs[page]` = how many use the page: one per pml4 entry that maps it, plus one per use by the kernel. 0 = free. Programs read it, read only.
- Getting memory: the program picks a free page and asks for it. `ProtDomainEdit` op `Claim`: refs 0 to 1, zeroed, mapped. There is no MMap syscall.
- Memory for kernel objects (domain, page tables, ring, contract): the program passes the address of free pages. The kernel claims them and gives back what it did not use.
- The object's page is mapped U=0 in the caller. Its pointer is the handle.
- Contracts: the rules do math on the address being accessed and get a page address. The caller needs read or write on that page in its own pml4. There is no byte range concept in the rules. Needs `Mul` and `Div` ops (divide by 0 = deny).
- A contract's rules live in a given page. Whoever has that page mapped U=0 can use the contract.

## Open decisions

1. Handle check hole: kernel stacks are also U=0 and hold user-chosen bytes (regionsBuf from user_copy_in, never zeroed). A pointer into a kernel stack could pass "U=0 + magic". The kernel must also know the page is a domain-object page. How? (Not certain programs can learn stack addresses.) Code today: a handle inside the kernel image, the run or the kernel stacks is refused (`kernel_memory_contains`), and the magic can never look like a page table entry. The user has not confirmed this.
2. Held-but-unmapped ranges (mem_region_valid allows non-Present regions): if the page tables hold the perms, how is such a range recorded?
3. A sleeping grant's watched address is still read by the kernel after the domain lost the page. Idea: the sleep counts in `refs`, so the page can't be given to somebody else while a grant sleeps on it.
4. Fake handles out of given pages: contract rules and ring tokens are bytes the user chose, in pages mapped U=0. A page of them could pass as a domain handle. Proposal: every kernel object starts with a magic the kernel writes, and only the object's first page is mapped U=0 in domains.

Not written yet: the fns in kernel/undecided.odin (they refuse for now).
