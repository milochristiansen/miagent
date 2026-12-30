
## Note To Agents

There is a very good chance that if you are working on this project you yourself are a running instance of MiAgent.
Normally this won't matter, but sometimes a bug will crop up that can make this useful to know.


## Development aids

Render a frame to a PPM and exit (useful on headless machines):

```sh
MIAGENT_SCREENSHOT=/tmp/miagent.ppm ./build/miagent-desktop
magick /tmp/miagent.ppm /tmp/miagent.png
```

Submit one prompt immediately at launch (handy with a local mock endpoint):

```sh
MIAGENT_PROMPT='summarize this project' ./build/miagent-desktop
```

Render MiMail to a PPM and exit:

```sh
MIMAIL_DATA_DIR=/tmp/mimail-data MIMAIL_MAILDIR=/path/to/Maildir \
  MIMAIL_SCREENSHOT=/tmp/mimail.ppm ./build/mimail
magick /tmp/mimail.ppm /tmp/mimail.png
```

Wait for an in-flight agent turn to finish before capturing:

```sh
MIMAIL_SCREENSHOT_WAIT_IDLE=1 MIMAIL_AGENT_PROMPT='summarize the inbox' \
  MIMAIL_SCREENSHOT=/tmp/mimail.ppm ./build/mimail
```

Open MiAgent with the shared session picker visible:

```sh
MIAGENT_SESSIONS=1 MIAGENT_SCREENSHOT=/tmp/miagent.ppm ./build/miagent-desktop
```

Open MiMail with the priority "Why?" card expanded (dev aid):

```sh
MIMAIL_DATA_DIR=/tmp/mimail-data MIMAIL_WHY=1 ./build/mimail
```

Open the quick-rule editor at launch:

```sh
MIMAIL_DATA_DIR=/tmp/mimail-data MIMAIL_QUICK=1 ./build/mimail
```

Disable system notifications or set quiet hours:

```sh
MIMAIL_SYSTEM_NOTIFY=0 ./build/mimail
MIMAIL_QUIET_START=22:00 MIMAIL_QUIET_END=07:00 ./build/mimail
```

Open MiMail with a blank compose window:

```sh
MIMAIL_COMPOSE=1 ./build/mimail
```

Queue and attempt a compose send through Postmark (or use `MIMAIL_SEND_STUB=ok` for the dev stub):

```sh
MIMAIL_COMPOSE=1 MIMAIL_COMPOSE_SEND=1 MIMAIL_SEND_STUB=ok ./build/mimail
```

Open MiMail on a specific view (`daily`, `mail`, `agent`, `rules`, `activity`, `settings`):

```sh
MIMAIL_DATA_DIR=/tmp/mimail-data MIMAIL_VIEW=rules ./build/mimail
MIMAIL_DATA_DIR=/tmp/mimail-data MIMAIL_VIEW=daily MIMAIL_BRIEF=1 ./build/mimail
MIMAIL_DATA_DIR=/tmp/mimail-data MIMAIL_MAILDIR=/path/to/Maildir MIMAIL_TRIAGE=1 ./build/mimail
```

Run one agent code-mode turn at launch (live provider):
```sh
MIMAIL_DATA_DIR=/tmp/mimail-data MIMAIL_VIEW=agent \
  MIMAIL_AGENT_PROMPT='Read the selected message and label it reviewed' ./build/mimail
```

Decision-model triage/budget overrides (MiMail's chat/brief/proofread model
selection lives in `<MIAGENT_CONFIG_DIR>/mimail/config.json`):
```sh
MIMAIL_TRIAGE_MODEL=... MIMAIL_DAILY_TOKEN_BUDGET=500000 ./build/mimail
```

Open the composer's model selector on launch (dev aid, both apps support it):
```sh
MIAGENT_MODEL_MENU=model MIAGENT_SCREENSHOT=/tmp/miagent.ppm ./build/miagent-desktop
MIMAIL_MODEL_MENU=model MIMAIL_SCREENSHOT=/tmp/mimail.ppm ./build/mimail
```

Open one shell drawer at launch (handy with `MIAGENT_SCREENSHOT`):

```sh
MIAGENT_DRAWER=1 ./build/miagent-desktop
```

Print frame timings (first frames plus every 60th frame) to stderr:

```sh
MIAGENT_PROFILE=1 ./build/miagent-desktop
```

Run the MCP bridge smoke test (stdio + streamable HTTP, attachments, errors,
and session persistence):

```sh
./tests/mcp_test.sh
```

Run the Agent Skills smoke test (discovery, parsing, precedence, activation,
and the bundled `tgi-tools` skill):

```sh
./tests/skills_test.sh
```

Run the bash tool smoke test (multi-line scripts, the `script` argument,
exit codes, and attachments):

```sh
./tests/bash_test.sh
```

`scripts/preview.py out.png [cols] [rows]` prints a coarse ASCII preview and
samples colors at normalized coordinates.


## Project Map

Keep this section up to date! If any of this information is outdated make sure to correct it. This is intended to be
helpful for finding what you want in the project, it is not intended to be an authoritative source of truth.

```
src/
  main.odin       GLFW window, OpenGL context, ImGui setup, font/emoji order, frame loop
  app.odin        app state, layout constants, per-project drawer lifecycle
  panels.odin     terminal rail and drawers
  projects.odin   per-project harness/view/shell state + projects pane
  sessions.odin   conversation tabs, per-tab harness/view, GUI session names
  details.odin    behind-the-scenes session/config/tools/details page
  filepicker.odin async portal folder/multi-file picker child process + fallback path entry
  audio.odin      turn-end tone via dlopen'd ALSA + terminal-bell fallback
  gui_config.odin window metrics, known projects, model selection in gui.json
  portal.c       XDG Desktop Portal FileChooser D-Bus/GIO shim
  conversation.odin  transcript renderer, composer, prompt attachment chips
  model_menu.odin  composer provider/model/effort pills + selector menu wiring
  image.c         stb_image decode + libcurl image fetch shims
  stb_image.h     vendored public-domain image decoder
  terminal.odin   PTY <- libghostty-vt <- ImGui draw list; state, input, rendering cache
  terminal_effects.odin  terminal effects (queries, bell, clipboard, focus, reset, compression)
  terminal_selection.odin selection gestures, word/line/block selection, OSC 8 links
  image_viewer.odin  App-owned expanded image overlay
  markdown_compat.odin  package-main aliases for shared markdown/image
  terminal_color.odin  Ghostty RGB -> shared ui.Color
  turnview_compat.odin  package-main aliases for shared turnview
  ui_compat.odin  package-main aliases for the shared ui package (migration bridge)
  ghostty.odin    libghostty-vt bindings (terminal, render state, key + mouse encoders, effects)
  harness/        the reusable agent harness (no UI dependencies)
    harness.odin  public API, worker thread, event queue, agent loop, Harness_Options (tools, instructions, working dir, turn prepare)
    config.odin   per-project dotenv map, prompts, paths, environment
    model_registry.odin  static models.json providers/models, selection resolution, refs
    model_discovery.odin  adapter model-list cache (XDG cache) and refresh
    adapter.odin  provider adapter seam (URLs, headers, UA, discovery hook)
    adapter_openai.odin  openai-compatible adapter
    adapter_opencode_go.odin  OpenCode Go endpoints, session id, model-list parsing
    session.odin  CLI-compatible JSONL sessions, context sizing, nugget digests
    attachment_store.odin  per-session content-addressed attachment blobs
    attachment_policy.odin  attachment/output migration, retention, cache-aware pruning, /shake helpers
    provider.odin request orchestration, Responses wire, /models, prompt/tool attachments
    tools.odin    TGI/internal/frontend tool dispatch, prompt + tool attachment collection, nuggets
    http.c        libcurl streaming + buffered GET shim
    archive.odin  tar.gz session archives, naming, and atomic file operations
    session_commands.odin  /new, /close, /sessions, /load, /compact, /shake, /desc
    introspect.odin  read-only harness snapshot for the details page
    options_test.odin  adapter-seam tests (disabled/provided tools, instruction override)
    archive.c     zlib gzip compression/decompression
  cli/
    main.odin     CLI entry point: prompt/command dispatch, signals, event loop
    display.odin  terminal markdown renderers + live tool boxes, raw fallback
  termark/        terminal markdown formatter ported from the Go CLI
    api.odin      public termark entry points
    style.odin    monokai/dark styles and SGR helpers
    render.odin   block scanner + inline/block ANSI renderer
    renderer.odin streaming Renderer (commit/tail model)
    screen.odin   cursor-protocol screen manager
    livebox.odin  live tool-call code box
    box.odin      code-box helpers, tab expansion, terminal sizing
    syntax.odin   compact monokai syntax highlighter
    ansi.odin     SGR, width measurement, ANSI-aware wrapping
  mcp/            MCP config, JSON-RPC, host, sessions, and IPC client
    config.odin   mcp.json discovery/normalization/fingerprints
    protocol.odin JSON-RPC shapes, advertised tools, JSON helpers
    session.odin  one live stdio/streamable-HTTP MCP session
    host.odin     detached host daemon, session map, resource tools
    ipc.odin      endpoint/token file, loopback IPC, host start/stop/status
    native.odin   libmcp C bindings (spawn/random/signals/HTTP)
  host/main.odin  the detached background host binary
  mcptool/main.odin  the TGI-shaped MCP bridge binary
  pty.c           forkpty/resize/read/write shim
  bridge.c        ImGuiIO/style/font/varargs bridge
shared/
  config/config.odin  shared MIAGENT_CONFIG_DIR resolution used by harness + theme
  sessions/names.odin shared gui-sessions.json schema/load/save for both apps
  sessions/scan.odin  shared JSONL session discovery and ordering
  jsonutil/       package `jsonutil`: tolerant JSON value/object accessors
  textutil/       package `textutil`: stable slug/identifier helpers
  ui/             package `ui`: theme, terminal palette, draw helpers, ImGui bindings, fonts
    theme_config.odin  built-in palette/font + theme.json overrides
    theme.odin      derived UI palette + ImGui style
    session_picker.odin shared explicit session-selection list for both apps
    ui.odin         draw-list helpers
    util.odin       Rect/color/UTF-8/OSC-7 helpers
    imgui.odin      cimgui bindings
    fonts.odin      font candidates, load/merge helpers, shared load_fonts(theme)
    window.odin     shared GLFW/ImGui bootstrap, frame begin/present, PPM capture
    prompt.odin     shared multiline prompt input + selector pills for MiAgent + MiMail
    pill_menu.odin  shared provider/model/effort selector overlay
    selection.odin  transcript drag-selection state and clipboard copy
    system.odin     open-URI/path + stb_image/libcurl shims
  turnview/       package `turnview`: shared transcript state + event application
    turnview.odin  message model, harness event application, history loading, polling
    render.odin    shared transcript renderer used by both apps
    turnview_test.odin  event-stream and history-envelope tests
  markdown/       package `markdown`: Markdown renderer and image cache
    markdown.odin  paragraphs, headings, code, lists, tables, links, images
    image.odin     image cache, worker-thread loading, markdown image drawing
    ui_compat.odin aliases for the shared ui names used by the renderer
code-runtime/     in-process psychoscript runtime shared with MiMail
  src/lib.rs      Rust staticlib + C ABI (`ps_run`, `ps_abi_version`), limits, host bridge
  include/ps_runtime.h  C ABI header
  odin/ps_runtime.odin  package `code_runtime`: foreign imports + safe run wrapper
  tests/          runtime tests (promoted from the validated spike)
mimail/           MiMail mail frontend (M1 shell) + planning handoff
  main.odin       three-pane inbox/ui shell over shared ui + markdown; agent turns use shared harness
  model_menu.odin MiMail provider/model/effort pills + selector wiring
  filepicker.odin async portal multi-file picker for agent prompt attachments
  sqlite.c        minimal SQLite C shim (Odin has no stdlib binding)
  archive.c       zstd compression + flock shim for the archive
  store/          package `store`: schema, SQLite, mail rows, FTS, agent events/undo, notifications, model usage
  maildir/        package `maildir`: new/cur enumeration, stat, SHA-256
  ssh/            dedicated SSH transport, remote Maildir list/fetch/archive/prune
    watch.odin     persistent SSH watcher client; embeds and compiles watcher.c
    watcher.py     tiny inotify watcher; emits DIRTY/EMPTY only
  source/         local/SSH mail source abstraction used by ingest
  mime/           package `mime`: tolerant headers/multipart/QP/base64/HTML-to-text + attachment parts
  ingest/         package `ingest`: Maildir -> MIME -> raw copy + attachment blobs -> SQLite -> archive
  archive/        package `archive`: zstd put/restore, manifest, lock, cap pruning
  mailhost/       package `mailhost`: JSON mail.* host bridge + in-memory batch undo
  rules/          package `rules`: stored-program input/output, dry-run tests, execution, audit, undo
  quickrule/      package `quickrule`: JSON condition/action vocabulary -> psychoscript
  notify/         package `notify`: notify-send bridge + quiet-hours policy
  config/         package `mailconfig`: config.json + accounts.json (single server, inboxes, identities)
  send/           package `send`: outbound request/result seam + Postmark adapter
  htmlsafe/       package `htmlsafe`: conservative HTML sanitizer + browser-handoff wrapper
  agent/          package `agent`: mail frontend tool adapter + prompt + result helpers
    tool.odin     `run_mail_program` frontend tool; runs psychoscript on the harness worker
    workspace.odin turn-prepare hook that seeds the session workspace with the email in context
    session.odin  CLI-compatible JSONL sessions + gui-sessions.json under <config>/mimail/sessions
  clef/           package `clef`: Cloudflare Clef decision-model client
  triage/         package `triage`: deterministic facts + Cloudflare Clef classifier
  brief/          package `brief`: deterministic daily brief + optional model prose
  mockup/         clickable mockup and screenshots
  spike/          standalone Rust/C/Odin validation (`cd mimail/spike && ./run.sh`)
prompts/          shared system/compaction/session prompts (installed into the config dir)
tools/            bundled TGI tools: bash, deepseek-search, activate_skill (installed into the config dir)
skills/           bundled global Agent Skills; tgi-tools carries the TGI protocol reference (installed into the config dir)
assets/fonts/     bundled scalable monochrome emoji fallback + OFL license
assets/icons/     hicolor app icon tree: scalable SVG + rendered PNG sizes
README.md         user-facing overview, build/run instructions, development aids
ATTACH.md         design reference for external attachments, pruning, and /shake
AGENTS.md         agent-facing development aids and this project map
.env.example      secrets + non-model settings reference, installed as the config .env when missing
models.json.example  static provider/model registry example (models.json is not auto-installed)
theme.json.example  default terminal colors/font, installed for users to copy to theme.json
install.sh        dependency check, build, asset install, launchers, desktop entries, icons
uninstall.sh      remove only the launcher symlinks and installed icons; leaves the config directory
tests/            bash, MCP bridge, Agent Skills, and install smoke tests + mock MCP servers
Makefile          desktop/CLI/MCP/MiMail builds; `make code-runtime` builds the Rust staticlib
scripts/
  bootstrap.sh    fetch + build pinned native dependencies
  mimail-ssh-setup.sh  generate/install the MiMail-only SSH key
  preview.py      ASCII screenshot preview helper (dev aid)
```
