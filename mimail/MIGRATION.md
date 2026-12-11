# Moving MiMail into the MiAgent repository

The planning artifacts are already grouped as a copyable `mimail/` directory.
This document is the migration checklist and the proposed repo layout.

## Target layout

Low-risk first phase (do not move `src/` yet):

```
MiAgentDesktop/
  src/                      existing MiAgent app (unchanged at first)
  mimail/                   this handoff directory
    PLAN.md
    DECISIONS.md
    MIGRATION.md
    README.md
    mockup/
    spike/
    main.odin              (future app)
    ...
  code-runtime/             promoted from mimail/spike/ps-runtime
    Cargo.toml
    src/lib.rs
    include/ps_runtime.h
    odin/ps_runtime.odin
    tests/
  shared/                   extracted from src/ incrementally
    agent-core/             provider loop, sessions, prompts, capability policy
    turnview/               shared turn display
    ui/                     theme/draw helpers
    markdown/
  Makefile                  add code-runtime + mimail targets
```

Later, optionally:

```
  apps/miagent/             move src/ here
  apps/mimail/
```

That final move is not required for MiMail to ship; it is a cleanliness choice once
the shared packages are stable.

## Phase 1 — land the handoff (no app code yet)

1. Create a branch in the MiAgent repo.
2. Copy this `mimail/` directory to the repo root.
3. Copy `mimail/spike/ps-runtime` to `code-runtime/`; copy `spike/c/ps_runtime.h` to
   `code-runtime/include/`; adapt `spike/odin/main.odin` into
   `code-runtime/odin/ps_runtime.odin` as a small package.
4. Add a `code-runtime` target to the root `Makefile`:
   - `cargo build --release` with the pinned 1.99.1 toolchain.
   - Link flags for Odin: `-lpthread -ldl -lm`.
5. Add `mimail`/`code-runtime` to `.gitignore` rules for `target/`, test binaries.
6. Verify:
   - `make code-runtime`
   - `cd mimail/spike && ./run.sh` (source-only; builds locally)
   - MiAgent `make all` still green.
7. Commit: “mimail: planning handoff, mockup, validated scripting spike”.

## Phase 2 — MiMail shell and shared harness

1. Add `mimail/main.odin` and the app skeleton.
2. Import the existing harness package with a relative import:
   ```odin
   import "../src/harness"
   ```
   This works in Odin and avoids copying `harness` on day one.
3. The UI/theme/markdown files in `src/` are `package main`, so they are **not**
   importable yet. Either:
   - copy the small set into `mimail/` temporarily, or
   - extract them into `shared/ui` + `shared/markdown` first.
   Preferred: extract first, because copying invites drift.
4. Add `mimail` target to `Makefile`; link `code-runtime` and OpenGL/GLFW/curl
   as MiAgent does.
5. Commit: “mimail: shell, SQLite, local Maildir source” (or split into smaller
   commits).

## Phase 3 — extract shared packages

Do this with the MiAgent build green after each step:

1. **`shared/ui`**: `theme.odin`, `theme_config.odin`, `ui.odin`, `util.odin`,
   `imgui.odin` and the font-loading helpers. Update `src/` imports.
2. **`shared/markdown`**: `markdown.odin`.
3. **`shared/agent-core`**: the reusable `harness` pieces — provider loop,
   sessions, prompt assembly, capability policy, code-run records. Keep
   project/shell/MCP-specific pieces in MiAgent.
4. **`shared/turnview`**: the main turn display from the conversation UI:
   messages, code blocks, run status, host-call trace, result-card slot.
   Mail-specific result renderers stay in `mimail/`.
5. **`code-runtime` Odin binding**: a package that hides the C ABI and exposes a
   safe `run`/`run_rule` API, plus the host callback table.
6. Realize MiMail’s harness adapter (`mail.*`) and MiAgent’s harness adapter
   (projects/shell/filesystem) against the shared agent core.

## Build changes

- Rust 1.99.1 pinned via `code-runtime/rust-toolchain.toml`.
- `cargo build --release` produces `libps_runtime.a`.
- Odin links it with `-lpthread -ldl -lm`.
- No Bun/Node and no runtime helper.
- Keep the Rust crate MIT attribution and `Cargo.lock`.

## Config migration

- Shared config stays in `~/.config/miagent/`:
  - model provider/endpoint, API-key reference, model names, reasoning, theme.
  - existing `.env` remains the source for shared model settings.
- Mail-specific config moves under `~/.config/miagent/mimail/`:
  - `config.json`, `accounts.json`, `rules/`, `policy.md`.
- State stays separate: `$MIAGENT_CONFIG_DIR/mimail/` for DB/raw/blobs/sessions; MiAgent
  sessions/state are untouched.
- No shared DB, sessions, transcripts, or live agent state.

## Definition of done for the move

- `mimail/` is in the MiAgent repo with plan, decisions, mockup, and spike.
- `code-runtime/` builds and `mimail/spike/run.sh` passes from the new location.
- MiAgent `make all` is green.
- The first MiMail skeleton target builds.
- `shared/` extraction starts with UI/theme/markdown, then agent-core/TurnView.
- No planning questions remain that block implementation; implementation choices
  are listed in `DECISIONS.md`.

## Risks

- Odin relative imports (`../src/harness`) are convenient but temporary; extract
  the package before it becomes a permanent coupling.
- The TurnView extraction is the largest UI refactor; do it after the MiMail
  shell exists, so there are two real consumers.
- Rust staticlib size (52 MB) and link flags are proven; final packaging should
  strip/LTO the app.
- Shared config needs a migration story from MiAgent’s current `.env`; keep the
  existing keys as the source of truth initially.
