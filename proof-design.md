# proof design (decided with user 2026-12-19)

Replaces the old modelcheck plan (2026-10-30, parked 2026-10-31). lib/modelcheck deleted 2026-12-19. Its call sites (spinlock schedHook etc.) left in place on purpose: they show who touches which memory and what protection each fn needs.
Kernel work stopped for this side quest.

## Goal
A prover that takes a compiled Odin binary and proves properties of a fn for ALL inputs, by symbolic execution over x86-64 machine code.
Start tiny (prove/sample/sample.odin: less_than_100), grow until it proves kernel fns, later contract VM programs.

## Decided
- Input is machine code (ELF), not Odin source, not LLVM IR. Backend independent, widths are in the instructions, no compiler trust, asm helpers provable too.
- Decoder: Zydis v4.1.1 (submodule prove/zydis), Odin bindings generated with odin-c-bindgen into prove/zydis-odin. See prove/README.md.
- ELF: extend lib/elf (kernel will need it too) with symbol lookup in .symtab/.strtab -> fn bytes + address. Prover lives in prove/.
- Spec lives in prove/ Odin code, not in the target. Prover input = only the shipped executable, untouched. A spec = fn name + assume Expr + goal Expr, built with Expr builders over the fn's ABI inputs (arg 0 = rdi ...) and outputs (al ...). Assume = start fact, paths where it is false are dropped. No per-fn pre/post annotations in the kernel.
- Start state: every reg and memory byte = its own name (any value). Only ABI facts fixed (rsp alignment, return address at [rsp]).
- Goal: every path reaching the fn's ret satisfies the spec's goal Expr, provable from its facts.
- Result per spec: PROVEN / FAIL (path facts + concrete counterexample input) / UNKNOWN (could not decide). UNKNOWN is never reported as FAIL or PROVEN.
- Decision procedure: own bit-vector solver. Exprs bit-blasted to SAT, own CDCL solver. Simplifier in front (constant fold, known bits) so most queries never reach SAT. Later: DRAT check of UNSAT answers so the solver need not be trusted.
- Expr storage: one append-only, deduplicated table. Structurally equal <=> same index (O(1) equality). Constructor simplifies on insert.
- State: fixed-size value (pc, regs as Expr indices, flags, facts). Fork = memcpy. At a conditional jump each side gets its condition as a fact.
- Instruction semantics: one switch case per instruction. First set: cmp, jcc (jae/jb), mov, xor, setcc, ret. Add more only when a real fn needs them.
- Parallel work units, all independent: specs; paths (queue of States shared by N threads); solver queries (cached by (facts, goal) indices).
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
- Shared Expr table across threads needs thread-safe interning; per-thread tables break index equality. Start one thread per spec, path-parallel later.

## Progress
Milestone 2026-12-21: the whole chain works on `is_less_than_100` against a spec of 100. Sample `x < 100` prints Proven, `x < 95` prints Fail with rdi = 96, `x < 200` prints Fail with rdi = 128. Nothing under prove/ is committed yet.

Chain: machine code -> step (nodes) -> goal node -> blast (lits + lines) -> solver -> Proven, or Fail + input that eval confirmed.

- lib/elf/elf-fns.odin: find_fn, .symtab/.strtab -> fn bytes + addr. Input is a linked executable, never .o. The target fn needs @(export), otherwise it is stripped.
- prove/expr.odin: Table (nodes[0] = dummy, so NodeIdx 0 = no operand), table_make, table_add (dedup), table_add_var / const / ult / eq / zext / extract / concat, each folds constants. Eq sorts its operands. Extract looks inside Concat. Extract keeps its start bit in `value`. Concat a = high, b = low. Operands always have a smaller index than the node that uses them.
- prove/state.odin: Reg (x86 numbering), State{rip, regs, cf}, state_make (regs[i] = Var id i, cf = Var id 16 width 1), reg_merge (writes 8/16 bits and keeps the rest, 32 bits zeroes the top, 64 replaces), reg_locate (Zydis register -> Reg, low bit, width; asserts GPR64 class, because XMM0 also has id 0).
- prove/step.odin: operand_read (register, immediate; memory -> not ok), StepResult{Continue, Return, Unknown}, step (CMP sets cf, SETB, RET; anything else prints the mnemonic and returns Unknown).
- prove/specs.odin: Spec{fn, goal: proc(t, start, end: State) -> NodeIdx}, prove_less_than_100.
- prove/eval.odin: eval(t, vars) -> values, one number per node for one concrete input. Checks every counterexample, so a solver bug cannot give a false Fail.
- prove/cnf.odin: Lit = bit_field{negated, bit}. Bit 0 is reserved and always false, so LIT_FALSE = Lit{} and LIT_TRUE = NOT bit 0. Cnf = all lines (clauses) in one flat `lits` array, `ends` says where each line stops. cnf_and makes a new bit and adds 3 lines. cnf_or / cnf_same / cnf_ult / cnf_eq are built from cnf_and and lit_not.
- prove/blast.odin: blast(c, t, goal) -> bits per node, lowest bit first, only for nodes the goal uses (others stay nil).
- prove/solve.odin: Solver{cnf, values, trail}. solver_propagate fills in forced bits, solver_solve guesses, undoes and flips. false = no answer exists.
- prove/prove.odin: main runs every spec. spec_check follows end.rip through step until Return, demands goal = false, solves. No answer = Proven. Answer = read the Vars back, assert eval says goal is 0, print ret address, used input registers and Rax, Fail.
- Zydis immediates are already sign-extended to 64. table_add_const masks them to the width of the first operand.
- Sample asm: -o:speed (used) `cmp; setb al; ret`. -o:minimal adds `and al,0x1`. -o:none spills rdi to the stack first (needs memory).

Known limits:
- The solver is slow when code and spec have different shapes: `x < 100` against the spec `!(99 < x)` is Proven but took 10.6 s (debug build). It learns nothing from a contradiction and rescans every line on each pass.
- Nothing re-checks a Proven. A bug in step, cnf, blast or solve can give a false Proven.
- Counterexamples are the first found, not the smallest.

## Next (order proposed by Claude, user has not decided)
The user wants to grow through small sample fns until real kernel fns can be proven. The fns below are already in prove/sample/sample.odin. Only is_less_than_100 has a spec. Asm is from -o:speed.

| # | sample fn | asm | what the prover needs |
|---|---|---|---|
| done | is_less_than_100 | cmp setb ret | |
| 1 | ranges_overlap (copy of kernel/protdomain-resources.odin) | add cmp setb and ret | Add and And nodes in expr / eval / blast (add = ripple carry), then Spec.assume |
| 2 | has_range (has_range of lib/pe/pe.odin, with the length as a param) | sub setae cmp setbe and ret | Sub, zf |
| 3 | align_up (same formula as lib/alloc/alloc.odin) | lea dec neg and ret | lea, dec, neg |
| 4 | clamp_100 | cmp mov cmovb ret | mov, cmov (an if-then-else node) |
| 5 | add_or_trap | add jb mov ret ud2 | jcc, forking paths, trap paths |
| 6 | range_grow | add with a memory operand, jae, store | memory through a pointer |
| 7 | range_grow_twice | push pop call jmp (tail call) | stack, calls (summaries) |
| 8 | find_byte | cmp byte ptr, je, inc, jne | loops with invariants |

ADD, SUB and AND also write flags. Every flag we track must be updated or marked unknown, never left stale.

Spec idea for ranges_overlap: an extra free Var p. If p is inside both ranges, the result must be true. Expected to Fail when phys + size wraps past 2^64 (not run yet). That is the reason for Spec.assume (the sums do not wrap), added as lines that must hold.

Clause learning (the CL in CDCL) and watched lits: do them as soon as a sample is too slow. Not measured whether ranges_overlap already needs them.

Also wanted: keep a self check in the prover. Two checks were run in a scratch copy only and are not in the repo:
- random node tables + random inputs: set the Var bits, propagate, every node's bits must equal eval.
- random small line lists (8 bits, 36 lines of 3 lits): solver_solve must agree with trying all 256 combinations.
