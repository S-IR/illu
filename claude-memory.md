# claude memory

## How the user wants to work
- One small step at a time. Long answers make the user scroll back to reread.
- Pseudocode by default, the user writes the code. Write to files only when asked (they sometimes hand over mechanical edits, or ask for types + signatures and write the bodies themselves).
- The user pastes the code back and asks "this?". Read the file on disk, build it, test it, then say what is wrong and give the next step.
- Work in this repo, never build things in a separate copy of it (user, 2026-12-23). Answer the question first, then do long work: the user was angry about waiting half an hour for a reply. Verify facts by running them. The user called out many mistakes.
- The user is learning symbolic execution as we go. Explain with a concrete example with real numbers (trace table, bit picture of rax), not abstract rules. When they are lost, show one worked case. Avoid one word for two things (`low` as bit number and `low` as piece confused them).
- The user wants to see things run on the sample early.
- What worked for explaining: a tiny 2-bit version of the problem, the same function written with plain bools, one row of a table per line of code, everyday comparisons (sudoku for propagate, maze with markers for undo). What did not work: naming a scheme before the reason for it (`variable * 2 + negated`), and pseudocode phrases that do not map to code ("the part of a starting at ..."). When a line is not obvious Odin, give the Odin line.
- Functions that jump between levels of detail are unreadable for the user. Split the small details into helpers.
- Before hand-rolling something, check whether Odin or core already has it (bit_field, slice.linear_search). The user asks for this.
- Test the user's code for bugs that the small example hides (an index used as a value, a wrong Concat offset): use random checks, not only the sample.
- The prover must be thorough (real guarantees) and pragmatic (easy, fast to use). One unsupported thing must not stop the other specs.
- Follow a tool's own build path (cmake for Zydis, bindgen README). No custom magic on top.
- Design docs hold only what is decided now, no history or rejected alternatives.
- Before writing kernel code, read the "Decided" lines in todo.md and do exactly what they say. If the code seems to need something else, the code is wrong: fix it or ask. Never do the opposite and then list it as an open decision. On 2026-12-23 Claude switched cr3 in every syscall although the user had decided "in the very specific those syscalls not default", and stubbed the handle check, which was also decided.
- Do not read deleted files or old versions from git history unless the user asks. What they deleted, they deleted for a reason.
- The user asserts with shared.assert on bad input on purpose (dev: panic at the failing check). Do not flag that.

## What the user has understood
Nodes are formulas, not values. a/b are operand nodes. Same index = same formula. Extract, Concat, Zext, Ult. A Var is any input. eval plugs numbers into the formulas. Lines (clauses) are lits joined with "or" and all lines must hold. cnf_and's 3 lines define its new bit. We ask the solver for a failing input: found = Fail, none exists = Proven. propagate = forced bits, solve = guess, undo, flip. A jump forks into paths (told, not built yet). Clause learning is understood and written by the user (solver_blame, solver_learn, reasons, levels, undo to a level): the user's own framing is "remember dead configs", and `? 0 ? ? 0` (store only the bits that mattered) is what made it click. Guessing the most blamed bit (activity) is written too.
On 2026-12-23 the user asked Claude to rewrite the prover for speed, so the user has not written or read this version: paths, loops, memory, linear sums, replay, guess order. Explain these from zero when they come up.
We say "line" for clause.

## Where things are
- After a restart: read next.md first (kernel state, stubs, prover plan).
- Prover design: proof-design.md (max ~7 lines, user rule 2026-12-21: current design only, no progress log). Prover state: read the code in prove/.
- Build/regenerate Zydis + bindings: prove/README.md.
- Iterate: `odin run prove/build` from repo root. For other code: `prove <shipped exe> <harness exe>`, harness built with `-use-separate-modules` so the target is not inlined.
- Claude may change the prover's code without asking (user, 2026-12-23). The rest of the repo still follows CLAUDE.md. We prove the executables we ship to people (user rule).
- Not supported yet, gives Unknown: loops that write memory, mul, div, SSE, data inside the executable (globals, constant tables).
- Checked on 2026-12-23 with throwaway programs outside the repo: instruction meaning against the real CPU, solver against brute force, "no input exists" answers with a second checker, random loops against native runs. Redo these after changing step, solve, blast or loops.
- Memory: 20 of those CPU checks at once used all 15 GB and the system killed a browser process. Cap with `systemd-run --user --scope -p MemoryMax=`.

## Odin traps we hit
- `t.nodes[f(&t)]` where f appends: Odin reads `t.nodes` before the call, so the bounds check fails. Get the index on its own line first. Same for `b.bits[i] = f(b)` where f grows `b.bits`.
- `len()` is int: `int(max(u32))` when comparing.
- An enum switch without `#partial` must list every case, even with a default `case:`.
- `x := ...` for a named return value does not compile (shadowing). Use `=`.
- `#reverse for` does not work on ranges. Use `for i := n; i > 0; i -= 1`.
- `LIT_TRUE if cond else LIT_FALSE` with bit_field constants can fail to compile ("Cannot cast"). Write `Lit{negated = cond}`.
- Map keys are compared as raw bytes including padding: Node has no padding on purpose (`#assert(size_of(Node) == 24)`).
