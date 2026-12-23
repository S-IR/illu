# prove

From the repo root, build and prove the samples: `odin run prove/build`. Harnesses are in `sample-proofs/`.

Kernel proofs are in `kernel-proofs/`. After `odin run .` (release) built `diskimg/kernel.elf`, from the repo root:

```
odin build prove/kernel-proofs -o:speed -use-separate-modules -define:KERNEL_BUILD=true "-extra-linker-flags:build-dir/kernel/asm_helpers.o -no-pie" -out:prove/build-dir/kernel-proofs
prove/build-dir/prove diskimg/kernel.elf prove/build-dir/kernel-proofs
```

A Proven harness is reused when another proof calls the same fn: its asserts become facts and the body is not run. If the call does not meet the harness's early returns, the body runs as usual. The output says `relies on prove_x`, or `not reusable:` and why. Only fns that write nothing but their own stack frame are reusable.

`assume.stack_is_private()` in a harness assumes that no pointer points into the unused stack. It is an assumption, nothing checks it.

## Zydis (decoder)

`zydis/` is a git submodule pinned at v4.1.1. `zydis-odin/` holds the generated Odin bindings (committed). `zydis-build/` and `odin-c-bindgen/` are gitignored.

Fedora packages:

```
sudo dnf install cmake ninja-build clang-devel
git submodule update --init --recursive
```

Build the static libs (`zydis-build/libZydis.a`, `zydis-build/zycore/libZycore.a`), from the repo root:

```
cmake -B prove/zydis-build -S prove/zydis -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DZYDIS_BUILD_TOOLS=OFF -DZYDIS_BUILD_EXAMPLES=OFF
cmake --build prove/zydis-build
```

## Regenerate the bindings

The bindgen repo (karl-zylinski/odin-c-bindgen) was archived on 2026-12-13. Pinned at commit 379291f.

```
cd prove
git clone https://github.com/karl-zylinski/odin-c-bindgen
git -C odin-c-bindgen checkout 379291f
cd odin-c-bindgen && odin build src -out:bindgen.bin && cd ..
rm -r zydis-odin
cd zydis-gen && ../odin-c-bindgen/bindgen.bin .
```

Config is in `zydis-gen/bindgen.sjson`. `clang_include_paths` has `/usr/lib/clang/23/include` (clang builtin headers, from `clang -print-resource-dir`): change it when the clang version changes.

Errors about `ZYAN_BITS_TO_REPRESENT` while generating are expected: they only hit the `*_REQUIRED_BITS` members, which are removed.

Status check: success is `status & 0x80000000 == 0` (C `ZYAN_SUCCESS`). The `ZYAN_STATUS_*` constants are removed because bindgen emits C `u` literal suffixes for them.
