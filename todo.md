# todo

## Grants: fixed per-cpu arrays (decided 2026-12-19, not started)

No heap in grants. Cap 4096 grants per cpu.

1. grant.odin: `MAX_GRANTS_PER_CPU :: 4096`.
2. cpu.odin CpuState: add
   - `grants: [dynamic; MAX_GRANTS_PER_CPU]CpuGrant`
   - `sleepers: [dynamic; MAX_GRANTS_PER_CPU]SleepingGrant`
   - CpuState grows by a few hundred KB per cpu (in the run). Check size_of(CpuState).
3. lib/shared/error.odin: add `CpuFull` after `NoTablePage`.
4. Invariant per cpu: `len(grants) + len(sleepers) + (current with weight > 0 ? 1 : 0) <= MAX_GRANTS_PER_CPU`.
   - grant_spawn is the only place that adds a grant: check under the cpu lock, return `.CpuFull`.
   - Moves between arrays (wake, switch_out, requeue) can never fail: assert, no kensure.
5. grant_enqueue: `ok := inject_at(&cpu.grants, low, grant)`, `assert(ok)`, returns nothing.
6. grant_switch_out: `n := append(&cpu.sleepers, SleepingGrant{...})`, `assert(n == 1)`.
7. grant_wake_locked: drop the kensure, call grant_enqueue directly.
8. Delete `grantCpus`. Replace with `grant_find_locked(cpu, domain) != nil` under the cpu lock:
   - grant_spawn: "already on cpu" check moves inside the cpu-lock block, with the cap check.
   - grant_edit: lock cpu, `if grant_find_locked(...) == nil do return .NotOnCpu`.
   - grant_kill_all: for every cpu, lock, if found grant_kill_locked.
   - grant_kill_locked: delete bit_array.unset + its assert.
9. Guards: the arrays are inside CpuState, so `mem.ptr_to_bytes(cpu)` covers them. Remove the `slice_to_bytes(cpu.grants[:])` / `slice_to_bytes(cpu.sleepers[:])` entries. Not certain how the guards are used: check.

Odin runtime (checked): inject_at returns `ok: bool`, append returns `num_appended: int`, pop / ordered_remove / unordered_remove all support `[dynamic; N]`.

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
- Kernel mappings in a domain's tables: only what the kernel needs by default (kernel image, run, kernel stacks, the domain's own memory). Syscalls that touch memory the caller doesn't map switch to kernel cr3: ring_submit / ring_reap / ring_cq_drain, contract_memory_access, prot domain create / edit / destroy, grant_spawn (walks target tables). grant_wake_locked / sleep_target already run on kernel cr3 (grant_loop).

## Open decisions

1. Taking given pages away from the caller: a page that becomes a page table / domain object must be unmapped from the caller, else the caller writes PTEs and maps any memory. Costs a TLB shootdown on the caller.
2. Handle check hole: kernel stacks are also U=0 and hold user-chosen bytes (regionsBuf from user_copy_in, never zeroed). A pointer into a kernel stack could pass "U=0 + magic". The kernel must also know the page is a domain-object page. How? (Not certain programs can learn stack addresses.)
3. Held-but-unmapped ranges (mem_region_valid allows non-Present regions): if the page tables hold the perms, how is such a range recorded?
4. Other hidden allocs to move to caller memory: syscall_mmap (pmm.alloc_zeroed no longer exists), ring create (slots, freeTokens, rules), contract rules (were in res.contract; syscall_contract_create missing).
