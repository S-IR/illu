# proof design

- Goal: prove a spec about a fn for ALL inputs, from the machine code of the shipped executable. Thorough and as fast as possible.
- Chain: ELF -> fn bytes -> Zydis decode -> `step` turns each instruction into formula nodes -> goal node -> true/false lines -> solver.
- Specs are imperative: a plain Odin harness fn calls the target fn. Its params are the inputs, an early return is the assume, an assert is the goal. Proven = no input reaches an assert failure. The target code is never annotated.
- We ask the solver for an input that breaks the goal. None exists = Proven. Found = Fail, input printed after `eval` confirms it. Cannot decide = Unknown, never reported as Proven or Fail.
- Solver: our own, learns from every dead end (CDCL) and only looks at the lines a new bit can affect (watched lits). A simplifier in front keeps most queries away from it.
- Later: a jump forks the State into independent paths, calls use fn summaries, loops need invariants. Specs, paths and queries can run in parallel.
