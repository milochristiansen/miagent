# MiMail — decisions (planning close-out)

This is the decision log for the planning stage. Everything here is settled unless
marked as an implementation choice to validate.

## Home and layout

| Area | Decision |
|---|---|
| Repository | MiMail lives in the **MiAgent repository**. |
| Initial layout | `mimail/` at the repo root; `code-runtime/` for the shared Rust/psychoscript crate and Odin binding; `shared/` for Odin packages extracted from MiAgent. |
| Phasing | Do not move `src/` immediately. First run MiMail against `../src/harness` and copy the small UI files if needed. Extract shared UI/agent-core packages incrementally. See `MIGRATION.md`. |
| Repo layout decision | Closed. |

## Scripting and agent

| Area | Decision |
|---|---|
| Runtime | In-process Rust `psychoscript` `staticlib` + C ABI + Odin host callbacks. No helper process, no IPC. |
| Odin port | Deferred until it is clearly worth the parser/VM effort. `CodeRuntime` stays the seam. |
| Runtime validation | `spike/` passes 14 Rust tests, a C ABI test, and an Odin callback test; ~33–43 µs/run. |
| Agent/rule split | Agent mode exposes rule/session meta-actions. Stored-rule mode exposes every `mail.*` action except rule/session meta-actions. |
| Rule creation | The agent saves/enables rules itself. There is no approval gate. Tests, versioning, audit, batch undo, and no recursive rule runs are the safety net. |
| Rule power | Stored rules share the full mail action API: search/read/draft/label/archive/snooze/priority. They cannot send, purge, run a host shell, or change credentials. |
| Hard rules | A hard rule may set `urgent`/`notify`; it gets tests, a warning, audit, batch undo, and an easy disable. |
| Shared model | Shared **code**, not shared **state**. MiMail uses the shared `Harness` worker/stream/tool loop; it supplies only the mail system prompt, `run_mail_program` frontend tool, per-turn mail context, and session path. TurnView, renderer, prompt composer, and session picker are shared. Separate mail DB, sessions, transcripts, live agent state. |
| Shared config | Same `~/.config/miagent/` directory. Shared model provider/API key reference/model names/reasoning/theme. Mail-specific settings under `~/.config/miagent/mimail/`. |
| Code-mode UX | Code is visible by default and collapsible. “Save as rule” is prominent; it attaches a trigger, not a capability reduction. |
| MCP | Not used by MiMail. The agent is in-app. |
| Sending | Compose, identities, outbox, retry, and HTML browser hand-off are implemented. Postmark is the live provider (`POSTMARK_API_KEY`); `MIMAIL_SEND_STUB` remains a deterministic dev stub. |
| Server/identity | One server transport is configured once at the top of `accounts.json`. Accounts are inboxes on that server and are shown together in a unified inbox by default. Identities are send-as addresses under an inbox and can include aliases; `send: false` hides an inbox from the From selector. |

## Mail source and archive

| Area | Decision |
|---|---|
| Inbox source | Maildir behind a `MailSource` interface. `LocalMaildirSource` now; `SSHMaildirSource` later. |
| Postfix | Deferred until the VPS move and second domain exist. Not a blocker for M1–M7. |
| Server helper | None. Standard SSH commands / a small optional forced-command wrapper. |
| Ingest invariant | Fetch → hash/parse → commit locally → move/compress the original to the server archive. If it is still in the inbox, it is unacknowledged. |
| Archive retention | Move originals to a separate tree/volume, compress with `zstd` (fallback `gzip`). Default cap: **250 GiB** and **20 GiB free**; prune oldest until both are satisfied. No time-based floor. Configurable. Optional pin list. |
| Archive backup | The server archive is a backup, not the client’s source of truth. Restore/rebuild is a maintenance command. |

## Sending, HTML, deletion

| Area | Decision |
|---|---|
| Sending | Postmark `/email` HTTP API via the existing libcurl shim, persistent outbox. Only the user can send. |
| HTML | Plaintext default. “Open HTML” writes a **sanitised** temp file and opens the system browser. Remote images allowed (privacy is not a constraint); `cid:` images rewritten to `data:` URIs. Raw HTML is out of v1. No web engine in-app. |
| Hard delete | User-only, `Settings → Maintenance → Purge local copy`, typed confirmation, no shortcut/context-menu item. The server archive copy remains until the storage policy prunes it. The agent can only trash. |
| Trash | Reversible; never purged by the agent. |

## Defaults for implementation

| Area | Default |
|---|---|
| Model provider | DeepSeek via the existing harness. |
| Models | Cheap/fast triage model; stronger brief/agent model; all configurable. |
| Budgets | Daily token/code-run/host-call budgets, configurable; visible “paused” state. |
| Multi-device | Local triage state in v1; schema ready for server-side state later. |
| Background notifications | App-resident first; `mimail-cli` + systemd user timer later. No tray icon in v1. |
| Agent scope | Labels and rules in scope; settings/credentials/audit user-only; web/search host functions deferred. |
| Name | MiMail is the working name. |

## Implementation choices to validate during the build

These are not product decisions; they are engineering details with a stated default:

1. Exact shared-package extraction order: harness first, then UI/theme/markdown, then TurnView.
2. Shared config key split and migration from MiAgent’s current `.env`.
3. Host-result streaming/growth (spike cap is 64 KB) and per-host-call deadlines/cancellation.
4. Compiled-program cache (optional; spike is already ~33–43 µs).
5. Hard-delete second factor (typed confirmation vs. type the subject).
6. Archive pinning UI and whether a small time floor is ever useful.
7. Tray icon and web/search host functions later.
