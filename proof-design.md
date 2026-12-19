# proof design (decided with user 2026-12-19)

Replaces the old modelcheck plan (2026-10-30, parked 2026-10-31). lib/modelcheck deleted 2026-12-19. Its call sites (spinlock schedHook etc.) left in place on purpose: they show who touches which memory and what protection each fn needs.
Kernel work stopped for this side quest.

## Goal
A prover that takes a compiled Odin binary and proves properties of a fn for ALL inputs, by symbolic execution over x86-64 machine code.
Start tiny (prove/sample/sample.odin: less_than_100), grow until it proves kernel fns, later contract VM programs.

## Decided
- Input is machine code (ELF), not Odin source, not LLVM IR. Backend independent, widths are in the instructions, no compiler trust, asm helpers provable too.
- Decoder: Zydis via github.com/pushfq/zydis-odin. Bindings only have a Windows foreign import; need a Linux one for libZydis.a, built on Fedora.
- ELF: extend lib/elf (kernel will need it too) with symbol lookup in .symtab/.strtab -> fn bytes + address. Prover lives in prove/.
- Spec = harness fn in Odin returning bool. `assume(cond)` = empty fn the prover knows by name: adds cond as a fact, drops the path if cond is false. Post is written once, inside the harness. No per-fn pre/post annotations (user does not want annotation effort when writing the kernel).
- Start state: every reg and memory byte = its own name (any value). Only ABI facts fixed (rsp alignment, return address at [rsp]).
- Only goal: every path reaching the harness ret has al != 0 provable from its facts.
- Result per harness: PROVEN / FAIL (path facts + concrete counterexample input) / UNKNOWN (could not decide). UNKNOWN is never reported as FAIL or PROVEN.
- Decision procedure: own bit-vector solver. Exprs bit-blasted to SAT, own CDCL solver. Simplifier in front (constant fold, known bits) so most queries never reach SAT. Later: DRAT check of UNSAT answers so the solver need not be trusted.
- Expr storage: one append-only, deduplicated table. Structurally equal <=> same index (O(1) equality). Constructor simplifies on insert.
- State: fixed-size value (pc, regs as Expr indices, flags, facts). Fork = memcpy. At a conditional jump each side gets its condition as a fact.
- Instruction semantics: one switch case per instruction. First set: cmp, jcc (jae/jb), mov, xor, setcc, ret. Add more only when a real fn needs them.
- Parallel work units, all independent: harnesses; paths (queue of States shared by N threads); solver queries (cached by (facts, goal) indices).
- Calls: fn summaries, computed automatically (user idea). First time a fn is reached, run it symbolically once with its own params as names; store fn -> list of (path condition, outputs) in a table. Every later call site substitutes its args into the summary instead of re-running the callee. Summaries are in terms of params, not concrete results.
- Prove a buggy version (x < 200) fails, to show bugs are caught.

## Stages
1. sample less_than_100.
2. range_ok-style u64 math.
3. memory: stack, then struct pointers.
4. calls (summaries).
5. loops with invariants.
6. indirect calls / context.allocator.
Bounds-check panics are trap paths; user decides whether they count as bugs.

## Not certain / to check
- Context pointer: with 1 u64 param it arrives in rsi (seen: `add rax,[rsi+0x60]` for context.user_index). Looks like a hidden last arg after the real params; not certain for other param counts / struct params.
- Summary size when callees write memory; summary paths x caller paths can grow.
- Shared Expr table across threads needs thread-safe interning; per-thread tables break index equality. Start one thread per harness, path-parallel later.

## Progress
- 2026-12-19: design decided. No prover code yet.
- 2026-12-19: lib/modelcheck deleted, CLAUDE.md proof line updated. prove/sample/sample.odin exists (user): `is_less_than_100 :: proc(x: u64) -> bool` (not contextless).
- Sample asm (odin dev-2026-12): not @(export) = stripped from obj. Build: `odin build prove/sample -build-mode:obj -use-single-module -o:speed -out:sample.o`, then `objdump -d -M intel sample.o`.
  -o:speed: `cmp rdi,0x64; setb al; ret`. -o:minimal adds `and al,0x1`. -o:none spills rdi to [rsp-0x10]/[rsp-0x8] first (needs stack memory).
  No branch at any level: no fork for the sample. Instruction set needed: cmp, setb, and, ret (+ mov to/from stack for -o:none).

## Next (when resuming)
1. User adds @(export) to is_less_than_100, builds sample.o with the command above.
2. Build Zydis on Fedora (libZydis.a), add Linux foreign import to the zydis-odin bindings.
3. Extend lib/elf: find symbol in .symtab/.strtab -> fn bytes + address.
4. Expr table, State, cmp/setb/and/ret semantics, harness + assume, then the solver.
