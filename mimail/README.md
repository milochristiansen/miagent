# MiMail — local-first agent mail

A native email client for the MiAgent software family. It does **not** speak
IMAP/POP/JMAP: it ingests raw mail from a **Maildir** into its own database,
triages it with stored programs plus a decision model, and makes a
model-written daily brief and an in-app **code-mode agent** the primary ways to
deal with mail.

The app now builds as `build/mimail`. M1–M5 are implemented, M6 is usable,
and the SSH Maildir source is wired for the VPS. Sending (M7) remains user-only
and not yet implemented.

## Current MiMail build

```sh
make mimail
./build/mimail
```

All MiMail state lives under `$MIAGENT_CONFIG_DIR/mimail/`:

```text
mimail/accounts.json
mimail/config.json
mimail/ssh/mimail_ed25519
mimail/data/mimail.db
mimail/data/raw/            # local-source rebuild copies only
mimail/sessions/            # JSONL agent sessions + gui-sessions.json
```

`MIMAIL_DATA_DIR` can override the data subtree for tests.

Local fixture mode still uses `MIMAIL_MAILDIR`. Real accounts come from
`$MIAGENT_CONFIG_DIR/mimail/accounts.json` (see `accounts.example.json`;
`accounts.test.example.json` points at the VPS test mailbox).

The Mail view shows all inboxes together by default, with an account filter in
the footer. It has DB-backed search, keyboard navigation, read/archive/trash
actions, labels, attachments, and a thread panel. Compose supports To/Cc/Bcc,
send-as identities, attachments, outbox status, and proofreading. Sending goes
through the Postmark API using `POSTMARK_API_KEY` from the MiAgent `.env`.
Set `MIMAIL_AGENT_TOKEN_BUDGET` to change the per-session token cap (default
500,000).

Mail keys: `j`/`k` or arrows move, `a` archives, `d` trashes, `u` toggles read,
`/` or Ctrl-F focuses search, Escape clears search/labels/menus.

### VPS Maildir over SSH

The MiMail SSH key lives under the miagent config, not `~/.ssh`:

```sh
scripts/mimail-ssh-setup.sh
cp mimail/accounts.example.json ~/.config/miagent/mimail/accounts.json
# edit accounts.json, then:
make mimail && ./build/mimail
```

`accounts.json` has one top-level `server` transport (`source`, `ssh_host`,
`ssh_user`, optional `ssh_key`/`ssh_config`, `archive_root`, and archive
byte/free-space caps) and a list of inboxes. Each inbox has its own address,
Maildir path, scan folders, and optional `identities` for send-as aliases. Set
`"send": false` to make an inbox receive-only. The SSH key defaults to
`$MIAGENT_CONFIG_DIR/mimail/ssh/mimail_ed25519`; set `ssh_key` only to override
it. SSH is non-interactive, uses `BatchMode`, strict host-key checking, and the
dedicated private key. Ingest commits to SQLite first, then archives the
original on the server and removes it from the Maildir. No local archive copy
is kept for SSH accounts. A persistent SSH watcher compiles a tiny embedded
inotify helper on the server and wakes MiMail as soon as any inbox becomes
non-empty; the normal ingest/sync path then drains it.

## Additional resources

- **[mockup/index.html](mockup/index.html)** — clickable mockup. Open it in a
  browser; it is self-contained apart from the system Fira Code font.
- **[mockup/shots/](mockup/shots/)** — rendered 1440×900 views.
- **[spike/](spike/README.md)** — the passing psychoscript runtime spike:
  Rust staticlib + C ABI + Odin host callbacks, 14 tests, benchmark.

### Viewing the mockup

```sh
xdg-open mockup/index.html
```

Switch views by clicking, or with a query string:

```
mockup/index.html?view=daily
mockup/index.html?view=mail
mockup/index.html?view=agent
mockup/index.html?view=rules
mockup/index.html?view=compose
mockup/index.html?view=daily&toast=1
```

The screenshots were rendered with headless Chromium at 1440×900.

## Screenshots

![Daily](mockup/shots/daily.png)
![Mail](mockup/shots/mail.png)
![Agent](mockup/shots/agent.png)
![Rules](mockup/shots/rules.png)
![Compose](mockup/shots/compose.png)
![Notification toast](mockup/shots/daily-notify.png)

## The short version

- **Same family:** Odin + Dear ImGui + GLFW, Tomorrow Night palette, Fira Code,
  hand-drawn vector glyphs, 300 px left panel, 48 px right rail. Reuse MiAgent’s
  theme/UI/markdown and, centrally, its agent loop/provider/session code.
- **Local-first:** SQLite (WAL) + compressed raw `.eml` + content-addressed
  attachment blobs. The app is fully usable offline.
- **Maildir source, server deferred:** the Postfix/VPS work is undecided and
  deliberately not a blocker. A `MailSource` interface has a **local Maildir**
  implementation for fixtures, ingest, archive, and crash tests. The SSH/Maildir
  adapter lands when the VPS and second domain exist.
- **Inbox = queue:** ingest a file, commit locally, then move/compress the
  original to the server archive. If it is still in the inbox, it is
  unacknowledged. Crash-safe by ordering.
- **Archive retention:** storage cap plus a free-space floor, not age. Restore
  and rebuild are maintenance commands.
- **Sending:** Postmark `/email` HTTP API via the existing libcurl shim, with a
  persistent outbox. **Only the user can send.**
- **Triage:** stored **psychoscript** programs (the same mail host API as the
  agent) and natural-language **model policies**. A stored rule and an agent
  action are the same kind of JS program; only the trigger differs. Quick rules
  are a UI builder that compiles to a program.
- **In-app code-mode agent:** the model writes a short JS program that calls
  capability-scoped `mail.*` host functions. The Rust `psychoscript` VM has no
  ambient I/O; the host layer enforces the capability policy. The agent can
  search, read, answer questions, draft/edit replies, label, archive, snooze, and
  save/test rules. Stored rules get the same mail host API. The agent **cannot
  send** and **cannot permanently delete**. Beside that script tool the agent
  gets the standard TGI tools (a sandboxed `bash` and whatever else is
  installed); they work in the session's own workspace directory, which MiMail
  seeds at the start of every turn with the email conversation in context and
  its attachments. There is no external agent API.
- **Slash commands:** `/new`, `/close`, `/sessions`, `/load`, `/compact`,
  `/shake`, `/desc`, `/context`, `/models`, and `/help` come from the shared
  harness and behave as they do in MiAgent and the CLI (`/new` archives the
  session and starts a fresh conversation in the same session file). MiMail adds
  `/export`. The New and Sessions buttons in the agent header cover the actions
  MiAgent gives its tab strip.
- **Shared code, separate state:** MiMail and MiAgent are frontends for the
  same agent core (provider loop, sessions, prompts, capability policy) and the
  same main turn display. They differ in harness adapter (mail vs. projects/
  shell) and surrounding UI. They share a config directory, model settings,
  API-key references, and theme; they do **not** share mail DB, sessions,
  transcripts, or live agent state.
- **Daily brief:** assembled from database records, not hallucinated. The model
  writes 3–6 sentences and per-message “why” lines; cards and counts come from
  SQL. Deterministic fallback.
- **HTML:** plaintext by default. “Open HTML” writes a **sanitised** temp file
  (scripts/iframes removed, `cid:` images as data URIs, remote images allowed)
  and opens the system browser. No web engine in the app.
- **Hard delete:** user-only, maintenance-only, typed confirmation, no shortcut.
  The agent can only move mail to trash. The server archive copy remains until
  the storage policy prunes it.
- **Notifications:** D-Bus for `urgent` (and `high` from known people/rules that
  opt in), deduped by thread, quiet hours, in-app toast fallback.
- **Accounts:** `account` (inbox/domain) is separate from `identity` (send-as)
  from day one.

## Scripting spike: passing

`spike/` validates the runtime boundary before the mail UI is built:

- Rust `staticlib` embedding psychoscript 0.3.0, C ABI v1.
- Synchronous host callbacks from the script into C and Odin.
- Agent mode and stored-rule mode; rules share all `mail.*` actions but not
  rule/session meta-actions.
- No ambient I/O; fixed clock; disabled randomness; slice/source/output limits.
- 14 Rust tests, C ABI test, Odin test.
- ~33–43 µs per run (compile+execute), p99 under ~80 µs on the test machine.

Run it with `cd spike && ./run.sh`. See `spike/README.md` for details and sizes.

## Build requirements now include Rust

The `psychoscript` runtime is Rust, but it is **in-process**: built as a
`staticlib`, linked into the Odin app, with a minimal C ABI and Odin host
callbacks. No helper process and no IPC. The spike uses Rust 1.99.1, pinned by
`spike/ps-runtime/rust-toolchain.toml`. Odin, Zig, and C remain the app/build
core; Rust is only the code runtime. No Bun/Node is required at runtime.

## Planning close-out

Planning is complete; the remaining items are implementation choices with a
stated default, not blocking questions:

1. Shared-package extraction order: harness → UI/theme/markdown → TurnView.
2. Shared config key split and migration from MiAgent’s current `.env`.
3. Host-result streaming/growth (spike cap is 64 KB) and per-host-call
   deadlines/cancellation.
4. Optional compiled-program cache (spike is already ~33–43 µs/run).
5. Hard-delete second factor and archive pinning.
6. Tray icon and web/search host functions later.

## Repo layout

MiMail lives in `mimail/`, uses the promoted `code-runtime/`, and shares UI,
session, transcript, Markdown, and harness code through `shared/` and
`src/harness`.
