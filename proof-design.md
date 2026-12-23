# proof design

- Goal: prove a spec about a fn for ALL inputs, from the machine code of the shipped executable. Thorough and as fast as possible.
- Two executables: the shipped one, never changed for proofs, and the harness one. A harness is a plain Odin fn `prove_*` in its own package: params are the inputs, an early return is the assume, an assert is the goal. When it calls a target fn, the prover runs the bytes of the shipped executable.
- Chain: ELF -> fn bytes -> Zydis decode -> `step` turns each instruction into formula nodes -> each jump splits the path -> each assert asks the solver for an input that breaks it.
- Proven = no input exists. Fail = an input exists, and running it again with those numbers fails too. Anything unsupported or too slow = Unknown with the reason. Proven does not promise that a loop ends, or that reads stay in bounds.
- Loops: forget what the loop changes, guess facts about it (limits, every earlier trip kept going), keep only the facts the solver proves for the first trip and from each trip to the next.
- Solver: our own, learns from every dead end (CDCL), guesses the highest bits first. Each question is asked with few facts first, and with more only when needed.
