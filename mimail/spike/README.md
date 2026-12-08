# Psychoscript runtime spike

Status: **passing**. This validates the scripting layer before the mail UI is built.

## What this is

A minimal in-process integration of [`psychoscript`](https://crates.io/crates/psychoscript) 0.3.0:

- Rust `staticlib` with a small C ABI (`ps_run`, ABI version 1).
- Host function callbacks cross back into the embedder synchronously.
- Agent mode (`mode = 0`) exposes rule/session meta-actions.
- Stored-rule mode (`mode = 1`) exposes all `mail.*` actions except rule/session meta-actions.
- C and Odin callers link the staticlib and provide the host callback.
- No helper process, no JSON-over-stdio, no ambient I/O.

## Run it

```sh
./run.sh
```

Requirements: Rust 1.99.1 (the crate MSRV; pinned by `ps-runtime/rust-toolchain.toml`), a C compiler, and Odin.

## Results

**Rust tests: 14/14 pass.**

- Stored rule runs without host calls.
- Code-mode program calls `mail.getThread` / `mail.draftReply` and receives objects.
- Host call order is `mail.getThread`, `mail.draftReply`.
- Stored rule calls the same `mail.label` / `mail.archive` API as the agent.
- Host failures are catchable by the program.
- Rule mode cannot call `mail.saveProgram`; agent mode can.
- `fetch`, `process`, `fs`, and `eval` are undefined.
- `require` exists as the language module loader, but no host modules are registered: `require("fs")` fails.
- `Date.now()` is fixed at 0; `Math.random()` is disabled.
- An infinite loop trips the slice limit.
- Oversized source is rejected.
- Oversized output is rejected/truncated.

**C ABI: pass.** `test_ps` prints successful stored-rule, code-mode, and stored-rule-same-API results, `host_calls=4`, and `ps_run` returns `-2` for a too-small output buffer.

**Odin: pass.** `ps-odin-test` links `libps_runtime.a`, passes a `proc "c"` callback, and gets the same three successful results.

## Benchmark (release, 1000 runs each)

| Case | avg | p50 | p95 | p99 |
|---|---:|---:|---:|---:|
| Stored rule, compile+run | 34.8 µs | 33.9 µs | 43.0 µs | 56.3 µs |
| Code mode, 1 host call | 33.2 µs | 32.8 µs | 37.0 µs | 43.2 µs |
| Stored rule, 4 KB input | 35.0 µs | 34.5 µs | 38.8 µs | 44.1 µs |
| Code mode, 2 host calls | 43.4 µs | 40.8 µs | 61.5 µs | 81.7 µs |

The current `ps_run` creates a fresh `Runtime` and compiles the source each call. That is already far below the 1 ms target, so a compiled-program cache is optional. A 4 KB message input costs a few microseconds more.

Sizes: `libps_runtime.a` 52 MB; linked C/Odin test binary 22 MB. The final app can strip/LTO further.

## Caveats / production work

- **Host result buffer is 64 KB per call.** Production should either raise it, stream large results, or use a size-negotiation protocol. Mail search results can exceed this.
- **Host callbacks are synchronous.** This is intentional for tight UI/API coupling, but a long DB call blocks the agent/rule worker (not the UI). Add per-call deadlines/cancellation.
- **`ps_run` compiles every time.** Fine at ~35 µs for rules; add a compiled-program cache if profiles change.
- **ABI mode is a `u32`.** Production should use a named trigger/capability set and version the host API.
- **`require` is a language module loader.** No host modules are registered; keep that true, or shadow it if the semantics are unwanted.
- **Error mapping is JSON.** Production needs structured error codes, source locations, and host-call IDs.
- **Output/panic boundary:** Rust panics are caught at `ps_run`; the C ABI never unwinds into Odin.

## Files

```
ps-runtime/src/lib.rs        staticlib + C ABI + host namespace
ps-runtime/tests/spike.rs    14 tests
ps-runtime/examples/bench.rs benchmark
c/ps_runtime.h               C header
c/test_ps.c                  C ABI test
odin/main.odin               Odin caller + host callback
run.sh                       all of the above
```
