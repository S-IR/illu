# prove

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
