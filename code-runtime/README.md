# code-runtime

The in-process `psychoscript` runtime shared by MiAgent and MiMail.

This is the validated spike promoted into a buildable package:

- `src/lib.rs` — Rust `staticlib` and the two-symbol C ABI (`ps_run`,
  `ps_abi_version`). Host functions call back into the embedder synchronously.
- `include/ps_runtime.h` — C ABI header.
- `odin/ps_runtime.odin` — Odin package `code_runtime`; owns the foreign
  declarations and a safe `run` wrapper.
- `tests/spike.rs` — 14 runtime tests.
- `examples/bench.rs` — compile+run benchmark.

Build the static library:

```sh
make code-runtime
```

That runs `cargo build --release` with the toolchain pinned by
`rust-toolchain.toml` and copies `target/release/libps_runtime.a` to
`lib/libps_runtime.a`. Link Odin callers with `-lpthread -ldl -lm`.

The crate is MIT-licensed; see `Cargo.toml`. `psychoscript` is pinned to
`=0.3.0` with `Cargo.lock` committed.

Current limits are intentionally conservative and live in `src/lib.rs`: 2 s
wall clock, 1 MB output, 64 MiB heap, 32 value depth, 128 KiB source, 50 ms
slice budget. Host-call results are capped at 64 KiB per call; streaming or
size negotiation is still a production follow-up.
