#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

echo "== Rust: build + 14 tests =="
(cd ps-runtime && cargo build --release && cargo test --release)

echo "== Rust: benchmark =="
(cd ps-runtime && cargo run --release --example bench)

echo "== C ABI =="
(cd c && cc -O2 -I. -o test_ps test_ps.c ../ps-runtime/target/release/libps_runtime.a -lpthread -ldl -lm && ./test_ps)

echo "== Odin in-process callback =="
(cd odin && odin build . -out:ps-odin-test -extra-linker-flags:"-lpthread -ldl -lm" && ./ps-odin-test)
