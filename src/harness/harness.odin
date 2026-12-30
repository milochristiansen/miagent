// The desktop harness: config + session + tools + the agent loop, running on
// a worker thread and reporting structured events to the UI. Nothing in this
// package knows about Dear ImGui, so a future CLI can use the same guts.
package harness

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

Event_Kind :: enum {
	Note,
	User,
	Assistant_Start,
	Assistant_Delta,
	// Assistant_Replace sets the current assistant message to exactly `text`.
	// It is used after a continuation when the provider did not repeat the
	// carried prefix and the live transcript cannot be corrected by appending.
	Assistant_Replace,
	Assistant_End,
	Reasoning_Start,
	Reasoning_Delta,
	// Reasoning_Discard removes the live reasoning block for a model attempt
	// that is being discarded before a continuation/retry.
	Reasoning_Discard,
	Reasoning_End,
	Tool_Start,
	Tool_Output,
	Tool_End,
	Context,
	Error,
	// Turn_End marks the end of an agent turn: a prompt was accepted and the
	// model/tool loop ran. Work that finishes without starting a turn (a slash
	// command, an archive load, or a prompt rejected before it begins) emits
	// Action_End instead, so consumers can tell the two apart.
	Turn_End,
	Action_End,
	Session_Changed,
	// Session_Close asks a tabbed consumer (the desktop app) to remove the
	// current session's tab after `/close` archived it. The CLI ignores it;
	// `/close` behaves exactly like `/new` there.
	Session_Close,
}

Event :: struct {
	kind:     Event_Kind,
	text:     string,
	name:     string,
	meta:     string,
	call_id:  string,
	stream:   Tool_Stream,
	code:     int,
	tokens:   int,
	limit:    int,
	measured: bool,
}

event_destroy :: proc(ev: ^Event) {
	delete(ev.text)
	delete(ev.name)
	delete(ev.meta)
	delete(ev.call_id)
	ev^ = {}
}

// Work_Item is one queued operation for the harness worker. Archive loads keep
// their target separate from prompt text so a GUI action can pass an absolute
// path (including spaces) without going through slash-command word splitting.
Work_Item :: struct {
	prompt:           string,
	ctx:              string,
	archive:          string,
	refresh_provider: string,
	attachments:      []string,
}

work_item_destroy :: proc(w: ^Work_Item) {
	delete(w.prompt)
	delete(w.ctx)
	delete(w.archive)
	delete(w.refresh_provider)
	for path in w.attachments do delete(path)
	delete(w.attachments)
	w^ = {}
}

// Tool_Discovery selects where a harness gets its tool catalog. The zero value
// preserves MiAgent's existing TGI + MCP discovery.
Tool_Discovery :: enum {
	Auto,
	// Disabled exposes only the built-in recall_attachment / recall_output
	// tools. MiMail uses this when its mail host functions are not wired yet.
	Disabled,
	// Provided calls tool_provider at every turn boundary. The provider owns
	// the returned tools; the harness clones the slice header and always adds
	// the built-in recall tools that do not already exist by name.
	Provided,
}

// Tool_Provider runs on the harness worker thread at each turn boundary. It
// must be thread-safe with respect to the caller's user_data.
Tool_Provider :: proc(config: ^Config, user_data: rawptr) -> (tools: []Tool, warnings: string)

// Turn_Prepare runs on the harness worker thread at the start of every prompt
// turn (never for slash commands), after the runtime reload and the
// model/prompt checks. Frontends use it to refresh per-turn state; MiMail seeds
// the turn workspace from the email conversation here. config is the live
// configuration for the turn and prompt/ctx are the queued prompt and its
// per-turn context. A non-empty return aborts the turn with an error event.
Turn_Prepare :: proc(config: ^Config, user_data: rawptr, prompt, ctx: string) -> string

// Harness_Options customizes the shared agent loop for a frontend. The zero
// value is exactly MiAgent's historical behavior.
Harness_Options :: struct {
	// Tool_Discovery selects the base catalog. With .Auto a configured
	// tool_provider is merged into the discovered TGI/MCP tools (the provider
	// wins on a name collision), so a frontend can keep the standard tools and
	// add its own.
	tool_discovery: Tool_Discovery,
	tool_provider:  Tool_Provider,
	tool_user_data: rawptr,
	// instructions, when non-empty, replaces the prompt loaded from SYSTEM.md
	// and AGENTS.md. MiMail supplies its mail-specific agent prompt this way
	// until prompt assembly is fully adapter-driven.
	instructions:   string,
	// working_dir, when non-empty, is the directory TGI tools run in and the
	// sandbox's writable root. It defaults to the project directory. MiMail
	// points it at the session workspace so tools work on the seeded email
	// files instead of the mail data directory.
	working_dir: string,
	turn_prepare:      Turn_Prepare,
	turn_prepare_data: rawptr,
}

Harness :: struct {
	// config, tools, and startup_notes are replaced by the worker at turn
	// boundaries. UI readers take runtime_mutex; the worker itself is the only
	// writer and can use them directly between swaps.
	runtime_mutex: sync.Mutex,
	config:        Config,
	session:       Session,
	tools:         []Tool,
	startup_notes: string,
	options:       Harness_Options,

	events:       [dynamic]Event,
	events_mutex: sync.Mutex,

	work_mutex:   sync.Mutex,
	work_cond:    sync.Cond,
	work:         [dynamic]Work_Item,
	running:      bool,
	shutdown:     bool,
	cancel:       i32,

	worker:       ^thread.Thread,

	// Live-block state, touched only by the worker thread.
	reasoning_open: bool,
	assistant_open: bool,

	// state_mutex guards the session's in-memory items when the UI asks for a
	// snapshot after a Session_Changed event.
	state_mutex: sync.Mutex,
	// Cached context size, so the UI never walks the session while the worker
	// is appending to it.
	context_mutex: sync.Mutex,
	ctx_tokens:    int,
	ctx_limit:     int,
	ctx_measured:  bool,
	ctx_items:     int,

	// Last (or currently running) turn metrics for the details view. This is
	// deliberately separate from the event queue: events are drained by the UI,
	// while a details page can ask for a fresh snapshot at any time.
	turn_mutex: sync.Mutex,
	turn:       Turn_Info,

	// Input for the turn currently executing on the worker. Frontend tool
	// handlers read this to assemble their own program input; it is not part of
	// the persistent session.
	turn_input_mutex: sync.Mutex,
	turn_prompt:      string,
	turn_context:     string,
}

// --- events ----------------------------------------------------------------

h_emit :: proc(h: ^Harness, ev: Event) {
	e := ev
	e.text = strings.clone(ev.text)
	e.name = strings.clone(ev.name)
	e.meta = strings.clone(ev.meta)
	e.call_id = strings.clone(ev.call_id)
	sync.mutex_lock(&h.events_mutex)
	append(&h.events, e)
	sync.mutex_unlock(&h.events_mutex)
}

// harness_has_events reports whether the worker has emitted anything the UI
// has not drained yet. It lets an on-demand renderer wake without polling at
// the full display rate.
harness_has_events :: proc(h: ^Harness) -> bool {
	sync.mutex_lock(&h.events_mutex)
	defer sync.mutex_unlock(&h.events_mutex)
	return len(h.events) > 0
}

harness_poll_event :: proc(h: ^Harness, ev: ^Event) -> bool {
	sync.mutex_lock(&h.events_mutex)
	defer sync.mutex_unlock(&h.events_mutex)
	if len(h.events) == 0 do return false
	ev^ = h.events[0]
	ordered_remove(&h.events, 0)
	return true
}

h_emit_note :: proc(h: ^Harness, text: string) {
	h_emit(h, Event{kind = .Note, text = text})
}

h_emit_error :: proc(h: ^Harness, text: string) {
	h_emit(h, Event{kind = .Error, text = text})
}

h_emit_reasoning_delta :: proc(h: ^Harness, delta: string) {
	if !h.reasoning_open {
		h.reasoning_open = true
		h_emit(h, Event{kind = .Reasoning_Start})
	}
	h_emit(h, Event{kind = .Reasoning_Delta, text = delta})
}

h_emit_reasoning_end :: proc(h: ^Harness) {
	if h.reasoning_open {
		h.reasoning_open = false
		h_emit(h, Event{kind = .Reasoning_End})
	}
}

h_emit_reasoning_discard :: proc(h: ^Harness) {
	if h.reasoning_open {
		h.reasoning_open = false
		h_emit(h, Event{kind = .Reasoning_Discard})
	}
}

h_emit_assistant_delta :: proc(h: ^Harness, delta: string) {
	if !h.assistant_open {
		h.assistant_open = true
		h_emit(h, Event{kind = .Assistant_Start, name = "MiAgent"})
	}
	h_emit(h, Event{kind = .Assistant_Delta, text = delta})
}

h_emit_assistant_end :: proc(h: ^Harness) {
	if h.assistant_open {
		h.assistant_open = false
		h_emit(h, Event{kind = .Assistant_End, meta = clock_string()})
	}
}

h_emit_assistant_clear :: proc(h: ^Harness, text: string) {
	// Used when a continuation cannot proceed: the live partial answer must
	// not remain when there is no persisted answer to match it.
	h.assistant_open = false
	h_emit(h, Event{kind = .Assistant_Replace, text = text})
}

h_emit_tool_output :: proc(h: ^Harness, call_id: string, stream: Tool_Stream, text: string) {
	h_emit(h, Event{kind = .Tool_Output, call_id = call_id, stream = stream, text = text})
}

// harness_tool_output is the public streaming seam for in-process frontend
// tools. It must be called from the harness worker thread (i.e. from a
// Tool_Handler).
harness_tool_output :: proc(h: ^Harness, call_id: string, stream: Tool_Stream, text: string) {
	h_emit_tool_output(h, call_id, stream, text)
}

// harness_turn_input returns owned copies of the user prompt and frontend
// context for the turn currently executing. Frontend tool handlers use this to
// build their program input without parsing the event stream.
harness_turn_input :: proc(h: ^Harness) -> (prompt, ctx: string) {
	sync.mutex_lock(&h.turn_input_mutex)
	defer sync.mutex_unlock(&h.turn_input_mutex)
	return strings.clone(h.turn_prompt), strings.clone(h.turn_context)
}

h_emit_context :: proc(h: ^Harness) {
	refresh_context(h)
	info := harness_context(h)
	h_emit(h, Event{
		kind = .Context,
		tokens = info.tokens,
		limit = info.limit,
		measured = info.measured,
	})
}

clock_string :: proc() -> string {
	hour, minute, _ := time.clock_from_time(time.now())
	ampm := hour >= 12 ? "PM" : "AM"
	h12 := hour % 12
	if h12 == 0 do h12 = 12
	return fmt.aprintf("%d:%02d %s", h12, minute, ampm)
}

// --- lifecycle -------------------------------------------------------------

harness_init :: proc(h: ^Harness) -> string {
	return harness_init_project(h, ".")
}

// harness_init_project initializes a harness rooted at project_dir. The
// project directory is the working directory for tools and the base for the
// default .miagent/session.jsonl path, so several GUI projects can each own a
// harness without changing the process's working directory.
harness_init_project :: proc(h: ^Harness, project_dir: string) -> string {
	return harness_init_project_session(h, project_dir, "")
}

// harness_init_project_session is harness_init_project with an explicit
// session file. The GUI uses it to give each conversation tab its own file;
// MIAGENT_SESSION still selects the default file when session_path is empty.
// Per-turn reloads preserve this path. The caller keeps ownership of
// session_path.
harness_init_project_session_options :: proc(h: ^Harness, project_dir, session_path: string, options: Harness_Options) -> string {
	h.options = options
	h.options.instructions = strings.clone(options.instructions)
	h.options.working_dir = strings.clone(options.working_dir)
	if len(h.options.working_dir) > 0 {
		// Tools run in this directory, so it must exist before the first turn;
		// a failure here surfaces when a tool cannot start.
		_ = os.make_directory_all(h.options.working_dir)
	}
	h.config = config_load_for(project_dir)
	apply_instructions_override(&h.config, h.options.instructions)
	if len(session_path) > 0 {
		delete(h.config.session_path)
		h.config.session_path = strings.clone(session_path)
	}
	h.session = session_init(h.config.session_path)
	h.work = make([dynamic]Work_Item, 0, 4)
	h.events = make([dynamic]Event, 0, 64)

	notes := ""
	if len(h.config.setup_error) > 0 && len(h.config.registry_notes) > 0 {
		notes = fmt.aprintf("%s\n%s", h.config.setup_error, h.config.registry_notes)
	} else if len(h.config.setup_error) > 0 {
		notes = strings.clone(h.config.setup_error)
	} else if len(h.config.registry_notes) > 0 {
		notes = strings.clone(h.config.registry_notes)
	}
	if err := session_load(&h.session); err != "" {
		updated := join_notes(notes, err)
		delete(notes)
		notes = updated
	}

	// Tool discovery is intentionally deferred to the worker's first turn.
	// It runs subprocesses and, for MCP, IPC; doing it here would block the
	// GUI thread while a project/tab opens.
	h.startup_notes = notes
	refresh_context(h)

	h.worker = thread.create_and_start_with_poly_data(h, worker_loop)
	if h.worker == nil {
		return join_notes(notes, "could not start harness worker thread")
	}
	return ""
}

// harness_init_project_session keeps the historical default options.
harness_init_project_session :: proc(h: ^Harness, project_dir, session_path: string) -> string {
	return harness_init_project_session_options(h, project_dir, session_path, {})
}

// apply_instructions_override replaces a loaded prompt when a frontend supplies
// its own. The Config owns the new string and frees it with config_destroy.
apply_instructions_override :: proc(c: ^Config, instructions: string) {
	if len(instructions) == 0 do return
	delete(c.instructions)
	c.instructions = strings.clone(instructions)
}

// h_discover_tools applies the harness's Tool_Discovery policy. Auto preserves
// the MiAgent TGI/MCP path; Disabled and Provided give another frontend control
// over the catalog without inheriting MiAgent's host surface.
h_discover_tools :: proc(h: ^Harness, c: ^Config, cancel: ^i32) -> (tools: []Tool, warnings: string) {
	switch h.options.tool_discovery {
	case .Auto:
		discovered, discovered_warnings := discover_tools(c, cancel)
		if h.options.tool_provider == nil do return discovered, discovered_warnings
		provided, provider_warnings := h.options.tool_provider(c, h.options.tool_user_data)
		merged_warnings := discovered_warnings
		if len(provider_warnings) > 0 {
			merged := join_notes(discovered_warnings, provider_warnings)
			delete(discovered_warnings)
			delete(provider_warnings)
			merged_warnings = merged
		}
		return merge_provider_tools(discovered, provided), merged_warnings
	case .Disabled:
		return internal_tools(), ""
	case .Provided:
		if h.options.tool_provider == nil {
			return internal_tools(), "tool provider is not configured; using built-in recall tools only"
		}
		provided, provider_warnings := h.options.tool_provider(c, h.options.tool_user_data)
		return merge_internal_tools(provided), provider_warnings
	}
	return internal_tools(), ""
}

// merge_provider_tools merges a frontend provider's catalog into the
// discovered one. Provider tools come first and win on a name collision. It
// takes ownership of both slices.
merge_provider_tools :: proc(discovered, provided: []Tool) -> []Tool {
	out := make([dynamic]Tool, 0, len(discovered) + len(provided))
	for t in provided do append(&out, t)
	for t in discovered {
		duplicate := false
		for existing in out {
			if existing.name == t.name {
				duplicate = true
				break
			}
		}
		if duplicate {
			discard := t
			tool_destroy(&discard)
			continue
		}
		append(&out, t)
	}
	delete(discovered)
	delete(provided)
	return out[:]
}

// merge_internal_tools appends recall_attachment / recall_output to a provided
// catalog, resolving duplicates in the provider's favor. It takes ownership of
// the provided slice.
merge_internal_tools :: proc(provided: []Tool) -> []Tool {
	out := make([dynamic]Tool, 0, len(provided) + 2)
	for i in 0 ..< len(provided) {
		t := &provided[i]
		duplicate := false
		for existing in out {
			if existing.name == t.name {
				duplicate = true
				break
			}
		}
		if duplicate {
			tool_destroy(t)
			continue
		}
		append(&out, t^)
	}
	builtins := internal_tools()
	for &t in builtins {
		duplicate := false
		for existing in out {
			if existing.name == t.name {
				duplicate = true
				break
			}
		}
		if duplicate {
			tool_destroy(&t)
			continue
		}
		append(&out, t)
	}
	delete(builtins)
	delete(provided)
	return out[:]
}

// h_reload_runtime refreshes the long-lived harness at a turn boundary. It
// reloads dotenv/config and therefore the effective SYSTEM.md + AGENTS.md
// instructions, and optionally rediscovers tools. The active session file is
// preserved on purpose: editing MIAGENT_SESSION must not switch conversations
// under a live tab. This is also what lets the future multi-session UI own
// session selection while every tab still shares the project's fresh config.
h_reload_runtime :: proc(h: ^Harness, reload_tools: bool) {
	sync.mutex_lock(&h.runtime_mutex)
	project_dir := strings.clone(h.config.project_dir)
	active_session_path := strings.clone(h.session.path)
	had_selection := h.config.has_selection
	sel := selection_clone(h.config.selection)
	sync.mutex_unlock(&h.runtime_mutex)
	defer delete(project_dir)
	defer delete(active_session_path)
	defer selection_destroy(&sel)

	new_config := config_load_for(project_dir)
	apply_instructions_override(&new_config, h.options.instructions)
	if len(active_session_path) > 0 {
		delete(new_config.session_path)
		new_config.session_path = strings.clone(active_session_path)
	}

	reload_sel_error := ""
	if had_selection && len(sel.provider) > 0 && len(sel.model) > 0 {
		if serr := config_apply_selection(&new_config, sel); serr != "" {
			reload_sel_error = serr
		}
	}
	if len(reload_sel_error) > 0 && !reload_tools {
		delete(reload_sel_error)
		reload_sel_error = ""
	}

	new_tools: []Tool
	notes := ""
	notes_changed := false
	if reload_tools {
		tools, warnings := h_discover_tools(h, &new_config, &h.cancel)
		new_tools = tools
		// Copy the config's notes: new_config is moved into h.config below, so
		// `notes` must not alias its fields.
		if len(new_config.setup_error) > 0 && len(new_config.registry_notes) > 0 {
			notes = fmt.aprintf("%s\n%s", new_config.setup_error, new_config.registry_notes)
		} else if len(new_config.setup_error) > 0 {
			notes = strings.clone(new_config.setup_error)
		} else if len(new_config.registry_notes) > 0 {
			notes = strings.clone(new_config.registry_notes)
		}
		if len(reload_sel_error) > 0 {
			updated := join_notes(notes, reload_sel_error)
			delete(notes)
			notes = updated
			delete(reload_sel_error)
			reload_sel_error = ""
		}
		if len(warnings) > 0 {
			updated := join_notes(notes, warnings)
			delete(notes)
			notes = updated
			delete(warnings)
		}
	}

	sync.mutex_lock(&h.runtime_mutex)
	config_destroy(&h.config)
	h.config = new_config
	if reload_tools {
		tools_destroy(&h.tools)
		h.tools = new_tools
		notes_changed = notes != h.startup_notes
		delete(h.startup_notes)
		h.startup_notes = notes
	}
	sync.mutex_unlock(&h.runtime_mutex)

	refresh_context(h)
	if reload_tools && notes_changed && len(notes) > 0 {
		h_emit_note(h, notes)
	}
}

refresh_context :: proc(h: ^Harness) {
	sync.mutex_lock(&h.state_mutex)
	used, measured := session_context(&h.session)
	item_count := len(h.session.items)
	sync.mutex_unlock(&h.state_mutex)
	sync.mutex_lock(&h.context_mutex)
	h.ctx_tokens = used
	h.ctx_limit = h.config.context_limit
	h.ctx_measured = measured
	h.ctx_items = item_count
	sync.mutex_unlock(&h.context_mutex)
}

harness_destroy :: proc(h: ^Harness) {
	sync.mutex_lock(&h.work_mutex)
	h.shutdown = true
	sync.atomic_store(&h.cancel, 1)
	sync.cond_signal(&h.work_cond)
	sync.mutex_unlock(&h.work_mutex)
	if h.worker != nil {
		thread.destroy(h.worker)
		h.worker = nil
	}

	for &w in h.work do work_item_destroy(&w)
	delete(h.work)
	for &ev in h.events do event_destroy(&ev)
	delete(h.events)
	harness_reset_live(h)
	tools_destroy(&h.tools)
	session_destroy(&h.session)
	config_destroy(&h.config)
	delete(h.startup_notes)
	sync.mutex_lock(&h.turn_input_mutex)
	delete(h.turn_prompt)
	delete(h.turn_context)
	sync.mutex_unlock(&h.turn_input_mutex)
	delete(h.options.instructions)
	delete(h.options.working_dir)
	h.options = {}
	turn_info_destroy(&h.turn)
}

harness_reset_live :: proc(h: ^Harness) {
	h.reasoning_open = false
	h.assistant_open = false
}

harness_submit :: proc(h: ^Harness, prompt: string) -> bool {
	return harness_submit_context_files(h, prompt, "", nil)
}

// harness_submit_context queues a prompt with frontend-supplied context. The
// context is appended to the system instructions for this turn only; it is not
// persisted as a user message or replayed on later turns.
harness_submit_context :: proc(h: ^Harness, prompt, ctx: string) -> bool {
	return harness_submit_context_files(h, prompt, ctx, nil)
}

// harness_submit_files queues a prompt together with local file paths. The
// paths are read on the worker and attached directly after the prompt in the
// user message. The caller may free its path strings after this returns.
harness_submit_files :: proc(h: ^Harness, prompt: string, files: []string) -> bool {
	return harness_submit_context_files(h, prompt, "", files)
}

// harness_submit_context_files is the common submission path for frontends
// that need both per-turn context and attachments.
harness_submit_context_files :: proc(h: ^Harness, prompt, ctx: string, files: []string) -> bool {
	trimmed := strings.trim_space(prompt)
	if len(trimmed) == 0 do return false
	sync.mutex_lock(&h.work_mutex)
	if h.shutdown {
		sync.mutex_unlock(&h.work_mutex)
		return false
	}
	attachments := make([]string, len(files))
	for path, i in files do attachments[i] = strings.clone(path)
	append(&h.work, Work_Item{
		prompt = strings.clone(trimmed),
		ctx = strings.clone(ctx),
		attachments = attachments,
	})
	sync.cond_signal(&h.work_cond)
	sync.mutex_unlock(&h.work_mutex)
	return true
}

// harness_load_archive queues the same operation as `/load TARGET`, but takes
// the archive path directly. The current session is archived before the target
// is adopted, exactly like the slash command. The caller does not need to keep
// archive_path alive after this returns.
harness_load_archive :: proc(h: ^Harness, archive_path: string) -> bool {
	target := strings.trim_space(archive_path)
	if len(target) == 0 do return false
	sync.mutex_lock(&h.work_mutex)
	if h.shutdown {
		sync.mutex_unlock(&h.work_mutex)
		return false
	}
	append(&h.work, Work_Item{archive = strings.clone(target)})
	sync.cond_signal(&h.work_cond)
	sync.mutex_unlock(&h.work_mutex)
	return true
}

harness_cancel :: proc(h: ^Harness) {
	// Stop is an explicit cancellation of the current turn *and* anything
	// queued behind it. The worker clears `cancel` when it dequeues the next
	// item, so removing queued items here is what makes the user's action
	// stick.
	sync.mutex_lock(&h.work_mutex)
	sync.atomic_store(&h.cancel, 1)
	for &w in h.work do work_item_destroy(&w)
	clear(&h.work)
	sync.mutex_unlock(&h.work_mutex)
}

harness_is_running :: proc(h: ^Harness) -> bool {
	sync.mutex_lock(&h.work_mutex)
	defer sync.mutex_unlock(&h.work_mutex)
	return h.running
}

// harness_is_busy reports work that is either running or waiting. The UI must
// use this (not harness_is_running) to decide whether Stop is meaningful.
harness_is_busy :: proc(h: ^Harness) -> bool {
	sync.mutex_lock(&h.work_mutex)
	defer sync.mutex_unlock(&h.work_mutex)
	return h.running || len(h.work) > 0
}

harness_queued_count :: proc(h: ^Harness) -> int {
	sync.mutex_lock(&h.work_mutex)
	defer sync.mutex_unlock(&h.work_mutex)
	return len(h.work)
}

harness_has_queued :: proc(h: ^Harness) -> bool {
	sync.mutex_lock(&h.work_mutex)
	defer sync.mutex_unlock(&h.work_mutex)
	return len(h.work) > 0
}

h_cancelled :: proc(h: ^Harness) -> bool {
	return sync.atomic_load(&h.cancel) != 0
}

worker_loop :: proc(h: ^Harness) {
	for {
		sync.mutex_lock(&h.work_mutex)
		for len(h.work) == 0 && !h.shutdown {
			sync.cond_wait(&h.work_cond, &h.work_mutex)
		}
		if h.shutdown {
			sync.mutex_unlock(&h.work_mutex)
			break
		}
		item := h.work[0]
		ordered_remove(&h.work, 0)
		h.running = true
		sync.atomic_store(&h.cancel, 0)
		sync.mutex_unlock(&h.work_mutex)

		if len(item.refresh_provider) > 0 {
			if err := harness_refresh_models_sync(h, item.refresh_provider); err != "" {
				h_emit_note(h, fmt.aprintf("model refresh failed: %s", err))
			}
		} else if len(item.archive) > 0 {
			h_run_archive_load(h, item.archive)
		} else {
			h_run_prompt(h, item.prompt, item.attachments, item.ctx)
		}
		work_item_destroy(&item)

		sync.mutex_lock(&h.work_mutex)
		h.running = false
		sync.mutex_unlock(&h.work_mutex)

		// The worker thread outlives every turn. Odin's default temporary
		// allocator is thread-local and only reclaimed by forking threads at
		// exit, so a long-lived worker must release its per-turn scratch data
		// explicitly. Everything a finished work item retains is heap-owned.
		free_all(context.temp_allocator)
	}
}

// --- introspection ---------------------------------------------------------

// String getters return owned copies because the worker can replace the
// configuration and tool list at a turn boundary.
harness_model :: proc(h: ^Harness) -> string {
	sync.mutex_lock(&h.runtime_mutex)
	defer sync.mutex_unlock(&h.runtime_mutex)
	return strings.clone(h.config.model)
}

harness_base_url :: proc(h: ^Harness) -> string {
	sync.mutex_lock(&h.runtime_mutex)
	defer sync.mutex_unlock(&h.runtime_mutex)
	return strings.clone(h.config.base_url)
}

harness_session_path :: proc(h: ^Harness) -> string {
	sync.mutex_lock(&h.runtime_mutex)
	defer sync.mutex_unlock(&h.runtime_mutex)
	return strings.clone(h.config.session_path)
}

harness_project_dir :: proc(h: ^Harness) -> string {
	sync.mutex_lock(&h.runtime_mutex)
	defer sync.mutex_unlock(&h.runtime_mutex)
	return strings.clone(h.config.project_dir)
}

harness_startup_notes :: proc(h: ^Harness) -> string {
	sync.mutex_lock(&h.runtime_mutex)
	defer sync.mutex_unlock(&h.runtime_mutex)
	return strings.clone(h.startup_notes)
}

harness_tool_count :: proc(h: ^Harness) -> int {
	sync.mutex_lock(&h.runtime_mutex)
	defer sync.mutex_unlock(&h.runtime_mutex)
	return len(h.tools)
}

harness_config_dir :: proc(h: ^Harness) -> string {
	sync.mutex_lock(&h.runtime_mutex)
	defer sync.mutex_unlock(&h.runtime_mutex)
	return strings.clone(h.config.config_dir)
}

harness_tool_call_size :: proc(h: ^Harness) -> int {
	sync.mutex_lock(&h.runtime_mutex)
	defer sync.mutex_unlock(&h.runtime_mutex)
	return h.config.tool_call_size
}

harness_reasoning_effort :: proc(h: ^Harness) -> string {
	sync.mutex_lock(&h.runtime_mutex)
	defer sync.mutex_unlock(&h.runtime_mutex)
	return strings.clone(h.config.reasoning_effort)
}

harness_provider_id :: proc(h: ^Harness) -> string {
	sync.mutex_lock(&h.runtime_mutex)
	defer sync.mutex_unlock(&h.runtime_mutex)
	return strings.clone(h.config.provider_id)
}

harness_selection :: proc(h: ^Harness) -> Selection {
	sync.mutex_lock(&h.runtime_mutex)
	defer sync.mutex_unlock(&h.runtime_mutex)
	if !h.config.has_selection do return {}
	return selection_make(h.config.selection.provider, h.config.selection.model, h.config.reasoning_effort)
}

// harness_set_selection validates sel against the loaded registry and applies
// it to the harness. Persistence is owned by the frontend; the harness never
// writes config or session files.
harness_set_selection :: proc(h: ^Harness, sel: Selection) -> string {
	sync.mutex_lock(&h.runtime_mutex)
	err := config_apply_selection(&h.config, sel)
	sync.mutex_unlock(&h.runtime_mutex)
	if err != "" do return err
	refresh_context(h)
	return ""
}

// harness_apply_model_ref resolves "provider/model" (or a bare id), applies the
// optional effort, and selects it. Used by the CLI and one-shot frontends.
harness_apply_model_ref :: proc(h: ^Harness, ref, effort: string) -> string {
	sync.mutex_lock(&h.runtime_mutex)
	sel, rerr := resolve_model_ref(h.config.providers, ref)
	if rerr != "" {
		sync.mutex_unlock(&h.runtime_mutex)
		return rerr
	}
	delete(sel.effort)
	sel.effort = strings.clone(strings.trim_space(effort))
	err := config_apply_selection(&h.config, sel)
	selection_destroy(&sel)
	sync.mutex_unlock(&h.runtime_mutex)
	if err != "" do return err
	refresh_context(h)
	return ""
}

// harness_single_model_ref returns "provider/model" when exactly one enabled
// model is configured. The CLI uses it as a convenience fallback.
harness_single_model_ref :: proc(h: ^Harness) -> string {
	sync.mutex_lock(&h.runtime_mutex)
	defer sync.mutex_unlock(&h.runtime_mutex)
	found_provider := ""
	found_model := ""
	count := 0
	for &p in h.config.providers {
		if !p.enabled do continue
		for &m in p.catalog {
			if !m.enabled do continue
			count += 1
			found_provider = p.id
			found_model = m.id
		}
	}
	if count != 1 do return ""
	return fmt.aprintf("%s/%s", found_provider, found_model)
}

harness_efforts_for :: proc(h: ^Harness, provider_id, model_id: string) -> (efforts: []string, known: bool, err: string) {
	sync.mutex_lock(&h.runtime_mutex)
	defer sync.mutex_unlock(&h.runtime_mutex)
	pi := find_provider_index(h.config.providers, provider_id)
	if pi < 0 do return nil, false, fmt.aprintf("unknown provider %q", provider_id)
	p := &h.config.providers[pi]
	mi := find_model_index(p.catalog, model_id)
	if mi < 0 do return nil, false, fmt.aprintf("unknown model %q on provider %s", model_id, provider_id)
	m := p.catalog[mi]
	out := make([]string, len(m.efforts))
	for e, i in m.efforts do out[i] = strings.clone(e)
	return out, m.efforts_known, ""
}

Provider_Choice :: struct {
	id:          string,
	label:       string,
	adapter:     Adapter_Id,
	auto_models: bool,
	model_count: int,
}

Model_Choice :: struct {
	provider_id:    string,
	provider_label: string,
	model_id:       string,
	model_label:    string,
	context_max:    int,
	efforts:        []string,
	efforts_known:  bool,
	selected:       bool,
}

Model_Catalog :: struct {
	providers: []Provider_Choice,
	models:    []Model_Choice,
}

model_catalog_destroy :: proc(c: ^Model_Catalog) {
	for p in c.providers {
		delete(p.id)
		delete(p.label)
	}
	delete(c.providers)
	for m in c.models {
		delete(m.provider_id)
		delete(m.provider_label)
		delete(m.model_id)
		delete(m.model_label)
		for e in m.efforts do delete(e)
		delete(m.efforts)
	}
	delete(c.models)
	c^ = {}
}

harness_model_catalog :: proc(h: ^Harness) -> Model_Catalog {
	sync.mutex_lock(&h.runtime_mutex)
	defer sync.mutex_unlock(&h.runtime_mutex)
	out := Model_Catalog{}
	providers := make([dynamic]Provider_Choice, 0, len(h.config.providers))
	models := make([dynamic]Model_Choice, 0, 8)
	for &p in h.config.providers {
		if !p.enabled do continue
		count := 0
		for &m in p.catalog do if m.enabled do count += 1
		append(&providers, Provider_Choice{
			id = strings.clone(p.id),
			label = strings.clone(p.label),
			adapter = p.adapter,
			auto_models = p.auto_models,
			model_count = count,
		})
		for &m in p.catalog {
			if !m.enabled do continue
			eff := make([]string, len(m.efforts))
			for e, i in m.efforts do eff[i] = strings.clone(e)
			append(&models, Model_Choice{
				provider_id = strings.clone(p.id),
				provider_label = strings.clone(p.label),
				model_id = strings.clone(m.id),
				model_label = strings.clone(m.label),
				context_max = m.context_max,
				efforts = eff,
				efforts_known = m.efforts_known,
				selected = h.config.has_selection && h.config.provider_id == p.id && h.config.model == m.id,
			})
		}
	}
	out.providers = providers[:]
	out.models = models[:]
	return out
}

harness_context_limit :: proc(h: ^Harness) -> int {
	sync.mutex_lock(&h.runtime_mutex)
	defer sync.mutex_unlock(&h.runtime_mutex)
	return h.config.context_limit
}

harness_context_headroom :: proc(h: ^Harness) -> int {
	sync.mutex_lock(&h.runtime_mutex)
	defer sync.mutex_unlock(&h.runtime_mutex)
	return h.config.context_headroom
}

harness_session_compacted :: proc(h: ^Harness) -> bool {
	sync.mutex_lock(&h.state_mutex)
	defer sync.mutex_unlock(&h.state_mutex)
	return h.session.compacted
}

// harness_mcp_configured tells the desktop whether the MCP bridge is relevant
// for this project. harness_has_mcp_tools is the stronger signal that
// discovery actually produced MCP-backed tools.
harness_mcp_configured :: proc(h: ^Harness) -> bool {
	sync.mutex_lock(&h.runtime_mutex)
	defer sync.mutex_unlock(&h.runtime_mutex)
	return mcp_bridge_configured(&h.config)
}

harness_has_mcp_tools :: proc(h: ^Harness) -> bool {
	sync.mutex_lock(&h.runtime_mutex)
	defer sync.mutex_unlock(&h.runtime_mutex)
	for t in h.tools do if strings.has_prefix(t.name, "mcp__") do return true
	return false
}

Context_Info :: struct {
	tokens:   int,
	limit:    int,
	measured: bool,
	items:    int,
}

harness_context :: proc(h: ^Harness) -> Context_Info {
	sync.mutex_lock(&h.context_mutex)
	defer sync.mutex_unlock(&h.context_mutex)
	return Context_Info{
		tokens = h.ctx_tokens,
		limit = h.ctx_limit,
		measured = h.ctx_measured,
		items = h.ctx_items,
	}
}

clone_reasoning :: proc(src: Reasoning) -> Reasoning {
	r := Reasoning{}
	r.id = strings.clone(src.id)
	r.encrypted_content = strings.clone(src.encrypted_content)
	r.summary = make([]ReasoningPart, len(src.summary))
	for p, i in src.summary do r.summary[i] = ReasoningPart{kind = strings.clone(p.kind), text = strings.clone(p.text)}
	r.content = make([]ReasoningPart, len(src.content))
	for p, i in src.content do r.content[i] = ReasoningPart{kind = strings.clone(p.kind), text = strings.clone(p.text)}
	return r
}

clone_item :: proc(src: StoredItem) -> StoredItem {
	it := StoredItem{
		// item_destroy deliberately does not free role: most callers use string
		// literals. Sharing the source role is therefore safe and avoids an
		// allocation that would otherwise leak on every clone.
		role = src.role,
		content = strings.clone(src.content),
		call_id = strings.clone(src.call_id),
		name = strings.clone(src.name),
		arguments = strings.clone(src.arguments),
		output = strings.clone(src.output),
		output_blob = strings.clone(src.output_blob),
		output_size = src.output_size,
		output_omitted = src.output_omitted,
		recalled = src.recalled,
		source = strings.clone(src.source),
		nugget_id = strings.clone(src.nugget_id),
	}
	if r, ok := src.reasoning.?; ok do it.reasoning = clone_reasoning(r)
	if len(src.attachments) > 0 {
		it.attachments = make([]Attachment, len(src.attachments))
		for att, i in src.attachments {
			it.attachments[i] = Attachment{
				name = strings.clone(att.name),
				mime = strings.clone(att.mime),
				kind = strings.clone(att.kind),
				text = strings.clone(att.text),
				url = strings.clone(att.url),
				size = att.size,
				blob = strings.clone(att.blob),
				omitted = att.omitted,
			}
		}
	}
	return it
}

harness_free_items :: proc(items: []StoredItem) {
	for &it in items do item_destroy(&it)
	delete(items)
}

// harness_history returns a deep copy of the loaded conversation so the UI can
// build its initial transcript without sharing ownership with the worker.
harness_history :: proc(h: ^Harness) -> []StoredItem {
	sync.mutex_lock(&h.state_mutex)
	defer sync.mutex_unlock(&h.state_mutex)
	out := make([]StoredItem, len(h.session.items))
	for it, i in h.session.items do out[i] = clone_item(it)
	return out
}

// --- agent loop ------------------------------------------------------------

// h_run_archive_load adopts an archive without parsing a slash command. It
// mirrors the command path's event sequence so the GUI reloads the transcript
// and then appends the command's notes.
h_run_archive_load :: proc(h: ^Harness, target: string) {
	if len(h.config.project_dir) > 0 do h_reload_runtime(h, false)
	harness_reset_live(h)
	if err := cmd_load_target(h, target); err != "" do h_emit_error(h, err)
	h_emit(h, Event{kind = .Action_End})
}

h_run_prompt :: proc(h: ^Harness, prompt: string, files: []string = nil, ctx: string = "") {
	command := strings.has_prefix(prompt, "/")
	if len(h.config.project_dir) > 0 do h_reload_runtime(h, !command)
	harness_reset_live(h)

	// Per-turn context is part of the system instructions, not the user
	// message. Restore the base prompt before returning so it is not replayed
	// on the next turn (and so a reload resets cleanly).
	sync.mutex_lock(&h.turn_input_mutex)
	delete(h.turn_prompt)
	delete(h.turn_context)
	h.turn_prompt = strings.clone(prompt)
	h.turn_context = strings.clone(ctx)
	sync.mutex_unlock(&h.turn_input_mutex)
	defer {
		sync.mutex_lock(&h.turn_input_mutex)
		delete(h.turn_prompt)
		delete(h.turn_context)
		h.turn_prompt = ""
		h.turn_context = ""
		sync.mutex_unlock(&h.turn_input_mutex)
	}

	base_instructions := ""
	context_applied := false
	if !command && len(ctx) > 0 && len(h.config.instructions) > 0 {
		sync.mutex_lock(&h.runtime_mutex)
		base_instructions = h.config.instructions
		h.config.instructions = fmt.aprintf("%s\n\nCurrent request context:\n%s", base_instructions, ctx)
		sync.mutex_unlock(&h.runtime_mutex)
		context_applied = true
	}
	defer if context_applied {
		sync.mutex_lock(&h.runtime_mutex)
		delete(h.config.instructions)
		h.config.instructions = base_instructions
		sync.mutex_unlock(&h.runtime_mutex)
	}
	if h_cancelled(h) {
		// Cancellation during config/tool discovery must not append a user
		// item or start a model request.
		h_emit_error(h, "interrupted")
		h_emit(h, Event{kind = .Action_End})
		return
	}
	if command {
		if len(files) > 0 do h_emit_note(h, "attachments are ignored for slash commands")
		h_run_command(h, prompt)
		h_emit(h, Event{kind = .Action_End})
		return
	}

	if len(h.config.model) == 0 || !h.config.has_selection {
		h_emit_error(h, "no model selected: choose a provider and model")
		h_emit(h, Event{kind = .Action_End})
		return
	}
	if len(h.config.instructions) == 0 {
		h_emit_error(h, "system prompt missing: install prompts/SYSTEM.md in the MiAgent configuration directory")
		h_emit(h, Event{kind = .Action_End})
		return
	}
	if h.options.turn_prepare != nil {
		if perr := h.options.turn_prepare(&h.config, h.options.turn_prepare_data, prompt, ctx); perr != "" {
			h_emit_error(h, perr)
			h_emit(h, Event{kind = .Action_End})
			return
		}
	}
	// Context headroom: refuse before a request that can barely fit.
	if h.config.context_headroom > 0 && h.config.context_limit > 0 {
		sync.mutex_lock(&h.state_mutex)
		used, measured := session_context(&h.session)
		sync.mutex_unlock(&h.state_mutex)
		remaining := h.config.context_limit - used
		if remaining * 100 < h.config.context_limit * h.config.context_headroom {
			h_emit_note(h, fmt.aprintf(
				"context: %d / %d tokens%s, only %.1f%% left (below the %d%% headroom to start a turn); compact the session before sending again",
				used, h.config.context_limit, measured ? "" : " (estimated)",
				100 * f32(max(remaining, 0)) / f32(h.config.context_limit), h.config.context_headroom))
			h_emit(h, Event{kind = .Action_End})
			return
		}
	}

	store := attachment_store_init(h.session.path)
	defer attachment_store_destroy(&store)

	attachments := make([dynamic]Attachment, 0, len(files))
	total := i64(0)
	for path in files {
		att, err := attachment_from_path(&store, path)
		if len(err) > 0 {
			note := fmt.aprintf("attachment skipped: %s", err)
			h_emit_note(h, note)
			delete(note)
			delete(err)
			continue
		}
		total += i64(att.size)
		if total > PROMPT_ATTACHMENT_TOTAL_BYTES {
			attachment_destroy(&att)
			h_emit_note(h, "attachment total exceeds 48 MB; further files skipped")
			break
		}
		append(&attachments, att)
	}

	sync.mutex_lock(&h.state_mutex)
	session_append_item(&h.session, StoredItem{
		role = "user",
		content = strings.clone(prompt),
		attachments = attachments[:],
	})
	sync.mutex_unlock(&h.state_mutex)
	turn_info_begin(h, prompt)
	defer turn_info_auto_finish(h)
	meta := ""
	if len(attachments) > 0 {
		meta = fmt.aprintf("%d attachment%s", len(attachments), len(attachments) == 1 ? "" : "s")
	}
	h_emit(h, Event{kind = .User, text = prompt, meta = meta})
	delete(meta)

	// Nuggets are hard, unchanging context, so one copy per unique content is
	// enough. Seed the set from the whole session and keep it current as this
	// turn appends new nuggets. This also makes a repeated skill activation a
	// no-op at the context level.
	sync.mutex_lock(&h.state_mutex)
	nugget_digests := session_nugget_digests(h.session.items[:])
	sync.mutex_unlock(&h.state_mutex)
	defer delete(nugget_digests)

	for {
		sync.mutex_lock(&h.state_mutex)
		policy_changed, policy_notes := attachments_prepare_and_apply(&h.config, &h.session)
		sync.mutex_unlock(&h.state_mutex)
		_ = policy_changed
		if len(policy_notes) > 0 {
			h_emit_note(h, policy_notes)
			delete(policy_notes)
		}
		input := build_input_with_store(h.session.items[:], &store)
		tools := build_tools(h.tools)
		items, usage, got_usage, final, err := run_model_turn(h, input, tools)
		for v in tools do json.destroy_value(v)
		delete(tools)
		for v in input do json.destroy_value(v)
		delete(input)

		sync.mutex_lock(&h.state_mutex)
		if len(items) > 0 {
			for it in items do append(&h.session.items, it)
		}
		if got_usage {
			usage.at_items = len(h.session.items)
			session_append_usage(&h.session, usage)
		}
		sync.mutex_unlock(&h.state_mutex)

		if err != "" {
			// Answer any function calls the failed turn left behind so the
			// session remains replayable.
			sync.mutex_lock(&h.state_mutex)
			extra := unanswered_tool_outputs(items)
			for it in extra do append(&h.session.items, it)
			cerr := session_commit(&h.session)
			sync.mutex_unlock(&h.state_mutex)
			if cerr != "" do h_emit_error(h, cerr)
			h_emit_error(h, err)
			turn_info_finish(h, err == "interrupted" ? .Interrupted : .Failed, err)
			h_emit_context(h)
			h_emit(h, Event{kind = .Turn_End})
			delete(items)
			return
		}

		h_emit_context(h)

		if final {
			sync.mutex_lock(&h.state_mutex)
			cerr := session_commit(&h.session)
			sync.mutex_unlock(&h.state_mutex)
			if cerr != "" do h_emit_error(h, cerr)
			turn_info_finish(h, cerr != "" ? .Failed : .Completed, cerr)
			h_emit(h, Event{kind = .Turn_End})
			delete(items)
			return
		}

		// Nuggets become user messages in the request. Emitting one between tool
		// calls and their outputs makes strict Responses API implementations
		// report the later call as unanswered, so hold them until every output
		// from this model response has been appended.
		pending_nuggets := make([dynamic]StoredItem, 0, 4)
		defer {
			for &n in pending_nuggets do item_destroy(&n)
			delete(pending_nuggets)
		}
		for it in items {
			if it.role != "function_call" do continue
			h_emit_assistant_end(h)
			h_emit_reasoning_end(h)
			args := pretty_json(it.arguments)
			h_emit(h, Event{
				kind = .Tool_Start,
				call_id = it.call_id,
				name = it.name,
				text = args,
			})
			delete(args)

			tool := find_tool(h, it.name)
			start := time.tick_now()
			res: Tool_Result
			if tool == nil {
				res = Tool_Result{code = -1, stderr = fmt.aprintf("unknown tool: %s\n", it.name)}
				h_emit_tool_output(h, it.call_id, .Stderr, res.stderr)
			} else {
				res = run_tool(h, &h.config, tool, it.call_id, it.arguments)
			}
			kept_nuggets, skipped_names := select_new_nuggets(res.nuggets, &nugget_digests)
			delete(res.nuggets)
			res.nuggets = kept_nuggets
			skipped_count := len(skipped_names)
			if skipped_count > 0 {
				joined := strings.join(skipped_names, ", ")
				note := fmt.aprintf("duplicate nugget%s skipped: %s\n", skipped_count == 1 ? "" : "s", joined)
				delete(joined)
				if len(res.stderr) > 0 && res.stderr[len(res.stderr) - 1] != '\n' {
					updated := strings.concatenate({res.stderr, "\n"})
					delete(res.stderr)
					res.stderr = updated
				}
				updated := strings.concatenate({res.stderr, note})
				delete(res.stderr)
				res.stderr = updated
				h_emit_tool_output(h, it.call_id, .Stderr, note)
				delete(note)
			}
			for name in skipped_names do delete(name)
			delete(skipped_names)
			if len(res.err) > 0 && len(res.stderr) == 0 {
				note := fmt.aprintf("%s\n", res.err)
				h_emit_tool_output(h, it.call_id, .Stderr, note)
				delete(note)
			}
			envelope := ""
			if len(res.raw_output) > 0 {
				envelope = res.raw_output
				res.raw_output = ""
			} else {
				envelope = tool_envelope(res)
			}
			output_blob := ""
			output_text := envelope
			output_size := 0
			if i64(len(envelope)) > h.config.tool_body_blob_threshold {
				blob, berr := attachment_store_put(&store, transmute([]byte)envelope)
				if len(berr) == 0 {
					output_blob = blob
					output_size = len(envelope)
					delete(envelope)
					output_text = ""
				} else {
					delete(berr)
				}
			}
			status := res.code
			meta := fmt.aprintf("%.2fs", time.duration_seconds(time.tick_since(start)))

			if len(res.err) > 0 && res.code != -1 {
				res.code = -1
				status = -1
			}
			h_emit(h, Event{kind = .Tool_End, call_id = it.call_id, code = status, meta = meta})
			turn_info_tool_call(h, it.name)
			delete(meta)
			if len(res.attachments) > 0 {
				note := fmt.aprintf("attached %d file%s to the tool result",
					len(res.attachments), len(res.attachments) == 1 ? "" : "s")
				h_emit_note(h, note)
				delete(note)
			}
			if len(res.nuggets) > 0 {
				note := fmt.aprintf("preserved %d nugget%s for this session",
					len(res.nuggets), len(res.nuggets) == 1 ? "" : "s")
				h_emit_note(h, note)
				delete(note)
			}
			if skipped_count > 0 {
				note := fmt.aprintf("skipped %d duplicate nugget%s",
					skipped_count, skipped_count == 1 ? "" : "s")
				h_emit_note(h, note)
				delete(note)
			}

			sync.mutex_lock(&h.state_mutex)
			append(&h.session.items, StoredItem{
				role = "function_call_output",
				call_id = strings.clone(it.call_id),
				output = output_text,
				output_blob = output_blob,
				output_size = output_size,
				recalled = tool != nil && tool.kind != .TGI,
				attachments = res.attachments,
			})
			sync.mutex_unlock(&h.state_mutex)
			for nug in res.nuggets {
				append(&pending_nuggets, StoredItem{
					role = "nugget",
					name = nug.name,
					content = nug.content,
					source = fmt.aprintf("tool:%s", it.name),
					call_id = strings.clone(it.call_id),
					nugget_id = fmt.aprintf("%s:%s", it.call_id, nug.name),
				})
				delete(nug.mime)
			}
			delete(res.nuggets)
			// envelope, attachments, and nugget strings were transferred above.
			delete(res.stdout)
			delete(res.stderr)
			if len(res.err) > 0 do delete(res.err)
		}

		// All outputs for this model response are in place; now it is safe to
		// append the nuggets they produced.
		if len(pending_nuggets) > 0 {
			sync.mutex_lock(&h.state_mutex)
			for n in pending_nuggets do append(&h.session.items, n)
			sync.mutex_unlock(&h.state_mutex)
			clear(&pending_nuggets)
		}

		sync.mutex_lock(&h.state_mutex)
		cerr := session_commit(&h.session)
		sync.mutex_unlock(&h.state_mutex)
		if cerr != "" {
			h_emit_error(h, cerr)
			turn_info_finish(h, .Failed, cerr)
			h_emit(h, Event{kind = .Turn_End})
			delete(items)
			return
		}
		delete(items)
	}
}

find_tool :: proc(h: ^Harness, name: string) -> ^Tool {
	for &t in h.tools do if t.name == name do return &t
	return nil
}

pretty_json :: proc(s: string) -> string {
	trimmed := strings.trim_space(s)
	if len(trimmed) == 0 do return strings.clone("")
	v, err := json.parse_string(trimmed)
	if err != nil do return strings.clone(trimmed)
	defer json.destroy_value(v)
	data, merr := json.marshal(v, {pretty = true, use_spaces = true, spaces = 4})
	if merr != nil do return strings.clone(trimmed)
	defer delete(data)
	return strings.clone(string(data))
}

TGI_Envelope :: struct {
	exit_code: int    `json:"exit_code"`,
	stdout:    string `json:"stdout"`,
	stderr:    string `json:"stderr"`,
}

tool_envelope :: proc(res: Tool_Result) -> string {
	stderr := strings.builder_make()
	defer delete(stderr.buf)
	strings.write_string(&stderr, res.stderr)
	if len(res.err) > 0 {
		if len(res.stderr) > 0 && res.stderr[len(res.stderr) - 1] != '\n' do strings.write_byte(&stderr, '\n')
		strings.write_string(&stderr, res.err)
		strings.write_byte(&stderr, '\n')
	}
	env := TGI_Envelope{exit_code = res.code, stdout = res.stdout, stderr = strings.to_string(stderr)}
	data, err := json.marshal(env, {pretty = true, use_spaces = true, spaces = 4})
	if err != nil do return fmt.aprintf("{\"exit_code\":%d,\"stdout\":\"\",\"stderr\":\"encoding error\"}\n", res.code)
	defer delete(data)
	return fmt.aprintf("%s\n", string(data))
}

unanswered_tool_outputs :: proc(items: []StoredItem) -> []StoredItem {
	answered := make(map[string]bool, context.temp_allocator)
	for it in items do if it.role == "function_call_output" do answered[it.call_id] = true
	out := make([dynamic]StoredItem, 0, 2)
	for it in items {
		if it.role != "function_call" || len(it.call_id) == 0 || answered[it.call_id] do continue
		answered[it.call_id] = true
		env := tool_envelope(Tool_Result{code = -1, stderr = "not executed: interrupted by signal"})
		append(&out, StoredItem{role = "function_call_output", call_id = strings.clone(it.call_id), output = env})
	}
	return out[:]
}

// with_assistant_text returns items whose assistant message carries answer,
// inserting one after leading reasoning items when the response was tool-calls
// only. It may return a new backing array.
with_assistant_text :: proc(items: []StoredItem, answer: string) -> []StoredItem {
	for &it in items {
		if it.role == "assistant" {
			delete(it.content)
			it.content = strings.clone(answer)
			return items
		}
	}
	if len(answer) == 0 do return items

	at := 0
	for at < len(items) && items[at].role == "reasoning" do at += 1
	out := make([]StoredItem, len(items) + 1)
	copy(out[:at], items[:at])
	out[at] = StoredItem{role = "assistant", content = strings.clone(answer)}
	copy(out[at + 1:], items[at:])
	delete(items)
	return out
}

combined_answer :: proc(carry, attempt_answer, attempt_text: string) -> string {
	answer := attempt_answer
	if len(answer) == 0 do answer = attempt_text
	if len(carry) > 0 && strings.has_prefix(answer, carry) {
		// A provider that repeats the partial answer on a continuation is
		// common enough; do not persist the carried prefix twice.
		return fmt.aprintf("%s", answer)
	}
	return fmt.aprintf("%s%s", carry, answer)
}

// emit_continuation_display aligns the live transcript with the answer that
// will be persisted. Live deltas for a continuation attempt are suppressed,
// so either append the non-carried suffix or replace the block when the
// provider did not repeat the carried prefix.
emit_continuation_display :: proc(h: ^Harness, carry: string, answer: string) {
	if len(answer) == 0 do return
	if len(carry) == 0 {
		h_emit_assistant_delta(h, answer)
		return
	}
	if strings.has_prefix(answer, carry) {
		if len(answer) > len(carry) do h_emit_assistant_delta(h, answer[len(carry):])
		return
	}
	h_emit(h, Event{kind = .Assistant_Replace, text = answer})
}

// run_model_turn runs one model turn with the CLI's retry/continuation policy.
run_model_turn :: proc(h: ^Harness, conversation_input: []json.Value, tools: []json.Value) -> (
	items: []StoredItem,
	usage: Usage,
	got_usage: bool,
	final: bool,
	err: string,
) {
	carry := strings.builder_make()
	defer delete(carry.buf)
	continuing := false
	continue_prompt: string
	defer delete(continue_prompt)
	retries := 0
	continuations := 0

	for {
		input := conversation_input
		extra: [dynamic]json.Value
		owned: [dynamic]json.Value
		if continuing {
			extra = make([dynamic]json.Value, 0, len(conversation_input) + 2)
			owned = make([dynamic]json.Value, 0, 2)
			append(&extra, ..conversation_input[0:])
			carry_text := strings.to_string(carry)
			if len(carry_text) > 0 {
				v := message_input("assistant", "output_text", carry_text)
				append(&extra, v)
				append(&owned, v)
			}
			if len(continue_prompt) == 0 {
				p, perr := load_optional_prompt(h.config.config_dir, "CONTINUE.md", true)
				if perr != "" {
					if h.assistant_open do h_emit_assistant_clear(h, "")
					h_emit_reasoning_discard(h)
					err = perr
					items = []StoredItem{}
					return
				}
				continue_prompt = p
			}
			v := message_input("user", "input_text", continue_prompt)
			append(&extra, v)
			append(&owned, v)
			input = extra[:]
		}

		accum, aerr_raw := stream_model_turn(h, input, tools, !continuing)
		aerr := strings.clone(aerr_raw)
		attempt_text := strings.clone(strings.to_string(accum.assistant))
		attempt_items := take_turn_items(&accum)
		attempt_usage := accum.usage
		attempt_got_usage := accum.got_usage
		attempt_progress := accum.progress
		attempt_status := accum.http_status
		attempt_retry_after := strings.clone(accum.retry_after)
		defer delete(attempt_retry_after)
		turn_info_usage(h, attempt_usage, attempt_got_usage)
		turn_accum_destroy(&accum)
		if len(extra) > 0 do delete(extra)
		if len(owned) > 0 {
			for v in owned do json.destroy_value(v)
			delete(owned)
		}

		if aerr == "" {
			carry_text := strings.to_string(carry)
			attempt_answer := assistant_text_of(attempt_items)
			answer := combined_answer(carry_text, attempt_answer, attempt_text)
			delete(attempt_answer)
			attempt_items = with_assistant_text(attempt_items, answer)
			if continuing {
				emit_continuation_display(h, carry_text, answer)
			} else {
				// Echo any remainder the display did not see.
				streamed := fmt.aprintf("%s%s", carry_text, attempt_text)
				if len(answer) > len(streamed) && strings.has_prefix(answer, streamed) {
					h_emit_assistant_delta(h, answer[len(streamed):])
				}
				delete(streamed)
			}
			delete(answer)
			delete(attempt_text)
			h_emit_assistant_end(h)
			h_emit_reasoning_end(h)
			final = !turn_has_function_call(attempt_items)
			return attempt_items, attempt_usage, attempt_got_usage, final, ""
		}

		attempt_answer := assistant_text_of(attempt_items)
		answer := combined_answer(strings.to_string(carry), attempt_answer, attempt_text)
		delete(attempt_answer)
		attempt_items = with_assistant_text(attempt_items, answer)

		if h_cancelled(h) {
			if continuing do emit_continuation_display(h, strings.to_string(carry), answer)
			delete(answer)
			delete(attempt_text)
			h_emit_assistant_end(h)
			h_emit_reasoning_end(h)
			return attempt_items, attempt_usage, attempt_got_usage, false, "interrupted"
		}

		if attempt_progress {
			if continuations >= MAX_MODEL_CONTINUATIONS {
				if continuing do emit_continuation_display(h, strings.to_string(carry), answer)
				delete(answer)
				delete(attempt_text)
				h_emit_assistant_end(h)
				h_emit_reasoning_end(h)
				return attempt_items, attempt_usage, attempt_got_usage, false,
					fmt.aprintf("model turn did not complete after %d continuation attempts: %s", continuations, aerr)
			}
			// The attempt is being discarded. Its reasoning is not part of the
			// persisted session, so remove the live block rather than
			// appending the next attempt's thinking to it.
			h_emit_reasoning_discard(h)
			continuations += 1
			strings.write_string(&carry, attempt_text)
			delete(answer)
			delete(attempt_text)
			continuing = true
			retries = 0
			for &it in attempt_items do item_destroy(&it)
			delete(attempt_items)
			continue
		}

		// A rejected request (bad model, malformed body, auth failure) fails
		// identically on every resend, so report it now rather than spending
		// the retry budget on it.
		retry_class := retry_class_for_status(attempt_status)
		if retry_class == .Fatal || retries >= MAX_MODEL_RETRIES {
			if continuing do emit_continuation_display(h, strings.to_string(carry), answer)
			delete(answer)
			delete(attempt_text)
			h_emit_assistant_end(h)
			h_emit_reasoning_end(h)
			return attempt_items, attempt_usage, attempt_got_usage, false, aerr
		}

		// A provider that names a wait far beyond the backoff cap is telling us
		// the quota is spent, not that a retry will land. Report when the
		// window reopens instead of burning five attempts against a wall.
		if wait, far := retry_after_is_far(attempt_retry_after); far {
			if continuing do emit_continuation_display(h, strings.to_string(carry), answer)
			delete(answer)
			delete(attempt_text)
			h_emit_assistant_end(h)
			h_emit_reasoning_end(h)
			return attempt_items, attempt_usage, attempt_got_usage, false,
				fmt.aprintf("%s (provider asked to retry in %s)", aerr, retry_after_text(wait))
		}

		// Wait out the window the provider named, or a jittered exponential
		// backoff when it named none. Nothing was streamed to the live
		// transcript on this path (any delta would have set attempt_progress),
		// so the failed attempt is simply dropped before the wait.
		delay := retry_delay(attempt_retry_after, retries + 1)
		note := fmt.aprintf("%s; retrying in %s (attempt %d/%d)",
			retry_class == .Rate_Limit ? "rate limited" : "request failed",
			retry_delay_text(delay), retries + 1, MAX_MODEL_RETRIES)
		h_emit_note(h, note)
		delete(note)

		delete(answer)
		delete(attempt_text)
		for &it in attempt_items do item_destroy(&it)
		delete(attempt_items)

		// Stop must not be stuck behind a 30-second sleep.
		if !sleep_interruptible(h, delay) {
			return []StoredItem{}, attempt_usage, attempt_got_usage, false, "interrupted"
		}
		retries += 1
	}
}

// --- slash commands --------------------------------------------------------

h_run_command :: proc(h: ^Harness, prompt: string) {
	fields := strings.fields(prompt)
	defer delete(fields)
	if len(fields) == 0 do return
	name := fields[0][1:]
	args := fields[1:]
	switch name {
	case "help":
		h_emit_note(h, "Enter your prompt below. Slash commands:\n" +
			"  /help      list commands\n" +
			"  /context   context size for this session\n" +
			"  /models    list configured providers/models (/models refresh reloads discovery)\n" +
			"  /desc      describe the work done in this session\n" +
			"  /compact   summarize older conversation and archive the session\n" +
			"  /shake     drop all attachments and tool outputs over 64 KB\n" +
			"  /new       archive the session and start fresh\n" +
			"  /close     archive the session and close its tab (same as /new in the CLI)\n" +
			"  /sessions  list archived sessions\n" +
			"  /load      load an archived session")
	case "context":
		used, measured := session_context(&h.session)
		note := measured ? "" : ", estimated"
		if h.config.context_limit > 0 {
			h_emit_note(h, fmt.aprintf("context: %d / %d tokens (%.1f%%%s)", used, h.config.context_limit,
				100 * f32(used) / f32(h.config.context_limit), note))
		} else {
			h_emit_note(h, fmt.aprintf("context: %d tokens%s (maximum unknown for this model)", used, note))
		}
	case "models":
		if len(args) > 1 || (len(args) == 1 && args[0] != "refresh") {
			h_emit_error(h, "usage: /models [refresh]")
			return
		}
		if len(args) == 1 {
			ids := make([dynamic]string, 0, 4)
			for p in h.config.providers {
				if p.auto_models do append(&ids, strings.clone(p.id))
			}
			defer {
				for id in ids do delete(id)
				delete(ids)
			}
			for id in ids {
				if err := harness_refresh_models_sync(h, id); err != "" do h_emit_error(h, err)
			}
		}
		if err := cmd_models(h); err != "" do h_emit_error(h, err)
	case "new", "close":
		if len(args) > 0 {
			h_emit_error(h, "takes no arguments")
			return
		}
		if err := cmd_new(h); err != "" {
			h_emit_error(h, err)
			return
		}
		if name == "close" {
			// `/new` can leave a zero-byte session file behind when there is
			// nothing to archive. Closing the tab should not resurrect it as an
			// empty session on the next launch.
			if len(h.session.path) > 0 {
				if st, stat_err := os.stat(h.session.path, context.temp_allocator); stat_err == nil && st.size == 0 {
					_ = os.remove(h.session.path)
				}
			}
			h_emit(h, Event{kind = .Session_Close})
		}
	case "sessions":
		if err := cmd_sessions(h, args); err != "" do h_emit_error(h, err)
	case "load":
		if err := cmd_load(h, args); err != "" do h_emit_error(h, err)
	case "compact":
		if err := cmd_compact(h, args); err != "" do h_emit_error(h, err)
	case "shake":
		if err := cmd_shake(h, args); err != "" do h_emit_error(h, err)
	case "desc":
		if err := cmd_desc(h, args); err != "" do h_emit_error(h, err)
	case:
		h_emit_note(h, fmt.aprintf("unknown command /%s; run /help for the list", name))
	}
}

load_optional_prompt :: proc(config_dir, name: string, required: bool) -> (string, string) {
	return read_prompt(join_path(config_dir, PROMPTS_DIR, name), required)
}
