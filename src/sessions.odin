// Conversation tabs and their GUI-only session names.
//
// A project can own several session files in its .miagent directory. Each tab
// gets its own Harness rooted at the same project, so turns keep running in the
// background and switching tabs does not disturb the active request.
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "harness"
import shared_sessions "../shared/sessions"
import ui "../shared/ui"

SESSION_TAB_BAR_H   :: f32(38)
SESSION_NAMES_FILE  :: "gui-sessions.json"
SESSION_NAMES_VER   :: 1
SESSION_NAME_MAX    :: 128

Conversation_Tab :: struct {
	session_path: string,
	name:         string,
	default:      bool,

	harness_ready: bool,
	harness:       harness.Harness,
	view:          Conversation_View,

	composer:         [4096]u8,
	composer_refocus: bool,
	// Files chosen for the next prompt. The full path is both the chip label
	// and the argument passed to the harness when the prompt is sent.
	attachments:      [dynamic]string,

	details_open: bool,
	details:      Details_State,

	// Remembered model selection for this tab (frontend state; persisted in
	// gui.json and the gui-sessions.json sidecar, never in models.json).
	selection_provider: string,
	selection_model:    string,
	selection_effort:   string,

	// A close button queues `/close` on the harness. `closing` keeps the button
	// disabled while the archive runs; `close_requested` is set once the
	// harness reports success and the app can safely remove the tab.
	closing:         bool,
	close_requested: bool,
}

ATTACHMENT_MAX :: 16

conversation_tab_init :: proc(t: ^Conversation_Tab, session_path, name: string) {
	t.session_path = strings.clone(session_path)
	t.name = strings.clone(name)
	t.attachments = make([dynamic]string, 0, 4)
	view_init(&t.view)
	details_init(&t.details)
}

conversation_tab_clear_attachments :: proc(t: ^Conversation_Tab) {
	for path in t.attachments do delete(path)
	clear(&t.attachments)
}

conversation_tab_add_attachment :: proc(t: ^Conversation_Tab, path: string) -> bool {
	if t == nil || len(path) == 0 || len(t.attachments) >= ATTACHMENT_MAX do return false
	for existing in t.attachments {
		if existing == path do return false
	}
	append(&t.attachments, strings.clone(path))
	return true
}

conversation_tab_remove_attachment :: proc(t: ^Conversation_Tab, index: int) {
	if t == nil || index < 0 || index >= len(t.attachments) do return
	delete(t.attachments[index])
	ordered_remove(&t.attachments, index)
}

conversation_tab_destroy :: proc(t: ^Conversation_Tab) {
	if t.harness_ready do harness.harness_destroy(&t.harness)
	view_destroy(&t.view)
	details_destroy(&t.details)
	conversation_tab_clear_attachments(t)
	delete(t.attachments)
	delete(t.session_path)
	delete(t.name)
	delete(t.selection_provider)
	delete(t.selection_model)
	delete(t.selection_effort)
	t^ = {}
}

project_active_tab :: proc(p: ^Project) -> ^Conversation_Tab {
	if p == nil || p.active_tab < 0 || p.active_tab >= len(p.tabs) do return nil
	return p.tabs[p.active_tab]
}

app_active_tab :: proc(app: ^App) -> ^Conversation_Tab {
	return project_active_tab(app_active_project(app))
}

project_any_tab_ready :: proc(p: ^Project) -> bool {
	for t in p.tabs do if t.harness_ready do return true
	return false
}

project_any_tab_running :: proc(p: ^Project) -> bool {
	for t in p.tabs {
		if t.harness_ready && harness.harness_is_busy(&t.harness) do return true
	}
	return false
}

// --- session names file ----------------------------------------------------

Gui_Session_Name :: shared_sessions.Gui_Session_Name
Gui_Session_Names :: shared_sessions.Gui_Session_Names
gui_session_names_destroy :: shared_sessions.names_destroy

project_session_names_path :: proc(p: ^Project) -> string {
	dir := project_state_dir(p)
	defer delete(dir)
	return shared_sessions.names_path(dir)
}

session_file_key :: proc(p: ^Project, path: string) -> string {
	state := project_state_dir(p)
	defer delete(state)
	return shared_sessions.file_key(path, state)
}

session_path_from_key :: proc(p: ^Project, key: string) -> string {
	state := project_state_dir(p)
	defer delete(state)
	return shared_sessions.path_from_key(state, key)
}

project_session_names_load :: proc(p: ^Project) -> (Gui_Session_Names, string) {
	state := project_state_dir(p)
	defer delete(state)
	return shared_sessions.names_load(state)
}

project_session_names_save :: proc(p: ^Project) -> string {
	dir := project_state_dir(p)
	defer delete(dir)
	existing, existing_err := project_session_names_load(p)
	defer gui_session_names_destroy(&existing)
	if len(existing_err) > 0 do delete(existing_err)

	names := Gui_Session_Names{version = SESSION_NAMES_VER}
	defer gui_session_names_destroy(&names)
	seen := make(map[string]bool, len(p.tabs) + 4)
	// Keys borrow the entry strings owned by names.sessions; the map backing
	// store is all that is freed here.
	defer delete(seen)

	saved := make([dynamic]Gui_Session_Name, 0, len(p.tabs))
	for t in p.tabs {
		// A tab whose runtime never resolved a session path has nothing to
		// record; writing it would produce a keyless sidecar entry.
		if len(strings.trim_space(t.session_path)) == 0 do continue
		key := session_file_key(p, t.session_path)
		seen[key] = true
		entry := Gui_Session_Name{file = key, name = strings.clone(t.name)}
		if len(t.selection_provider) > 0 && len(t.selection_model) > 0 {
			entry.provider = strings.clone(t.selection_provider)
			entry.model = strings.clone(t.selection_model)
			entry.effort = strings.clone(t.selection_effort)
		} else if sel, found := shared_sessions.selection_lookup(&existing, key); found {
			// Preserve a session selection even before the tab has resolved it.
			entry.provider = sel.provider
			entry.model = sel.model
			entry.effort = sel.effort
		}
		append(&saved, entry)
	}

	// Carry over selection-only records (empty name) for sessions that are not
	// open as tabs, so reopening a conversation restores its model without
	// resurrecting closed tabs.
	for &s in existing.sessions {
		if len(s.provider) == 0 || len(s.model) == 0 do continue
		if s.file in seen do continue
		carried := shared_sessions.path_from_key(dir, s.file)
		exists := os.exists(carried)
		delete(carried)
		if !exists do continue
		append(&saved, Gui_Session_Name{
			file = strings.clone(s.file),
			name = strings.clone(s.name),
			provider = strings.clone(s.provider),
			model = strings.clone(s.model),
			effort = strings.clone(s.effort),
		})
	}
	names.sessions = saved[:]
	return shared_sessions.names_save(dir, &names)
}

// --- session file discovery ------------------------------------------------

project_scan_session_files :: proc(p: ^Project) -> []string {
	state := project_state_dir(p)
	defer delete(state)
	files, err := shared_sessions.scan_jsonl(state, .Path_Numeric)
	if len(err) > 0 {
		delete(err)
		return nil
	}
	defer shared_sessions.files_destroy(&files)
	out := make([]string, len(files))
	for f, i in files do out[i] = strings.clone(f.path)
	return out
}

session_name_from_path :: proc(path: string, is_default: bool) -> string {
	if is_default do return strings.clone("Default session")
	base := os.base(path)
	if strings.has_suffix(base, ".jsonl") do base = base[:len(base) - 6]
	if strings.has_prefix(base, "session-") {
		if n, ok := strconv.parse_int(base[len("session-"):]); ok && n > 0 {
			return fmt.aprintf("Session %d", n)
		}
	}
	if len(base) == 0 || base == "session" do return strings.clone("Session")
	return strings.clone(base)
}

session_file_stem :: proc(p: ^Project) -> string {
	if len(p.tabs) > 0 {
		state := project_state_dir(p)
		defer delete(state)
		path := p.tabs[0].session_path
		if len(path) > len(state) && strings.has_prefix(path, state) && path[len(state)] == '/' {
			base := os.base(path)
			if strings.has_suffix(base, ".jsonl") do base = base[:len(base) - 6]
			// If the default itself is session-3.jsonl, continue the sequence at
			// session-4.jsonl rather than producing session-3-2.jsonl.
			if dash := strings.last_index_byte(base, '-'); dash > 0 {
				suffix := base[dash + 1:]
				all_digits := len(suffix) > 0
				for ch in suffix do if ch < '0' || ch > '9' do all_digits = false
				if all_digits do base = base[:dash]
			}
			if len(base) > 0 do return strings.clone(base)
		}
	}
	return strings.clone("session")
}

project_has_session_path :: proc(p: ^Project, path: string) -> bool {
	for t in p.tabs do if t.session_path == path do return true
	return false
}

project_next_session_path :: proc(p: ^Project) -> string {
	state := project_state_dir(p)
	defer delete(state)
	os.make_directory_all(state)
	base := session_file_stem(p)
	defer delete(base)
	for n := 2; ; n += 1 {
		candidate := fmt.aprintf("%s/%s-%d.jsonl", state, base, n)
		if !os.exists(candidate) && !project_has_session_path(p, candidate) {
			return candidate
		}
		delete(candidate)
	}
	return ""
}

// --- tab lifecycle ---------------------------------------------------------

tab_ensure_runtime :: proc(app: ^App, p: ^Project, t: ^Conversation_Tab) {
	if t.harness_ready do return

	if !os.exists(p.path) {
		if len(t.view.session_path) == 0 {
			if len(t.session_path) > 0 {
				t.view.session_path = strings.clone(t.session_path)
			} else {
				path := project_default_session_path(p)
				t.view.session_path = path
			}
		}
		if len(t.view.messages) == 0 {
			note := fmt.aprintf("%s: project directory not found", p.path)
			view_add_error(&t.view, note)
			delete(note)
		}
		t.view.scroll_pending = 6
		return
	}

	// A project that was missing at startup may have appeared since then.
	delete(p.error)
	p.error = ""
	view_clear_messages(&t.view)
	delete(t.view.session_path)
	t.view.session_path = ""

	init_err: string
	if t.default || len(t.session_path) == 0 {
		init_err = harness.harness_init_project(&t.harness, p.path)
	} else {
		init_err = harness.harness_init_project_session(&t.harness, p.path, t.session_path)
	}
	if len(init_err) > 0 {
		// harness_ready must mean there is a live worker. A partial harness is
		// destroyed so a later project/tab selection can retry cleanly.
		harness.harness_destroy(&t.harness)
		t.harness_ready = false
		if len(t.session_path) > 0 do t.view.session_path = strings.clone(t.session_path)
		view_add_error(&t.view, init_err)
		delete(init_err)
		t.view.scroll_pending = 6
		return
	}
	t.harness_ready = true
	apply_tab_selection(app, p, t)

	sp := harness.harness_session_path(&t.harness)
	delete(t.session_path)
	t.session_path = sp
	t.view.session_path = strings.clone(t.session_path)

	t.view.model = harness.harness_model(&t.harness)
	ctx := harness.harness_context(&t.harness)
	t.view.context_tokens = ctx.tokens
	t.view.context_limit = ctx.limit
	t.view.context_measured = ctx.measured

	history := harness.harness_history(&t.harness)
	view_load_history(&t.view, history, t.view.session_path)
	harness.harness_free_items(history)
	notes := harness.harness_startup_notes(&t.harness)
	if len(notes) > 0 do view_add_note(&t.view, notes)
	delete(notes)
	t.view.scroll_pending = 6
	t.composer_refocus = true
}

session_names_find :: proc(names: ^Gui_Session_Names, key: string) -> string {
	return shared_sessions.find(names, key)
}

Session_Selection :: shared_sessions.Session_Selection
session_selection_destroy :: shared_sessions.selection_destroy

project_session_selection_get :: proc(p: ^Project, path: string) -> (sel: Session_Selection, found: bool) {
	names, err := project_session_names_load(p)
	if len(err) > 0 {
		delete(err)
		return {}, false
	}
	defer gui_session_names_destroy(&names)
	key := session_file_key(p, path)
	defer delete(key)
	return shared_sessions.selection_lookup(&names, key)
}

project_session_selection_set :: proc(p: ^Project, path, provider, model, effort: string) -> string {
	names, err := project_session_names_load(p)
	if len(err) > 0 do return err
	defer gui_session_names_destroy(&names)
	state := project_state_dir(p)
	defer delete(state)
	shared_sessions.selection_set(&names, state, path, provider, model, effort)
	return shared_sessions.names_save(state, &names)
}

// apply_tab_selection resolves the tab's model selection: the session sidecar
// override first, then the project's gui.json entry, then the app default.
apply_tab_selection :: proc(app: ^App, p: ^Project, t: ^Conversation_Tab) {
	record_tab_selection :: proc(t: ^Conversation_Tab) {
		eff := harness.harness_selection(&t.harness)
		defer {
			delete(eff.provider)
			delete(eff.model)
			delete(eff.effort)
		}
		if len(eff.provider) == 0 || len(eff.model) == 0 do return
		delete(t.selection_provider)
		delete(t.selection_model)
		delete(t.selection_effort)
		t.selection_provider = strings.clone(eff.provider)
		t.selection_model = strings.clone(eff.model)
		t.selection_effort = strings.clone(eff.effort)
	}

	// 1. Per-session sidecar override.
	sidecar, sfound := project_session_selection_get(p, t.session_path)
	if sfound {
		sel := harness.Selection{provider = sidecar.provider, model = sidecar.model, effort = sidecar.effort}
		err := harness.harness_set_selection(&t.harness, sel)
		session_selection_destroy(&sidecar)
		if err == "" {
			record_tab_selection(t)
			return
		}
		view_add_note(&t.view, err)
		delete(err)
	}

	// 2. Frontend default: project entry, then app-wide default.
	if app == nil || app.gui == nil do return
	gs, gfound := gui_selection_project(app.gui, p.path)
	if !gfound do gs, gfound = gui_selection_default(app.gui)
	if !gfound do return
	sel := harness.Selection{provider = gs.provider, model = gs.model, effort = gs.effort}
	err := harness.harness_set_selection(&t.harness, sel)
	delete(gs.provider)
	delete(gs.model)
	delete(gs.effort)
	if err != "" {
		view_add_note(&t.view, err)
		delete(err)
		return
	}
	record_tab_selection(t)
}

// app_tab_set_selection applies a user's pill choice: the harness updates in
// memory, MiAgent remembers it in gui.json, and the open session's sidecar
// entry records the per-conversation choice.
app_tab_set_selection :: proc(app: ^App, p: ^Project, t: ^Conversation_Tab, provider, model, effort: string) -> string {
	sel := harness.Selection{
		provider = strings.clone(provider),
		model = strings.clone(model),
		effort = strings.clone(effort),
	}
	defer {
		delete(sel.provider)
		delete(sel.model)
		delete(sel.effort)
	}
	if err := harness.harness_set_selection(&t.harness, sel); err != "" do return err
	eff := harness.harness_selection(&t.harness)
	defer {
		delete(eff.provider)
		delete(eff.model)
		delete(eff.effort)
	}
	if len(eff.provider) == 0 || len(eff.model) == 0 do return "no model selected"
	delete(t.selection_provider)
	delete(t.selection_model)
	delete(t.selection_effort)
	t.selection_provider = strings.clone(eff.provider)
	t.selection_model = strings.clone(eff.model)
	t.selection_effort = strings.clone(eff.effort)
	delete(t.view.model)
	t.view.model = strings.clone(eff.model)
	ctx := harness.harness_context(&t.harness)
	t.view.context_limit = ctx.limit
	t.details.dirty = true
	if app.gui != nil {
		gui_selection_set(app.gui, p.path, eff.provider, eff.model, eff.effort)
		if serr := gui_config_save(app.gui); serr != "" do return serr
	}
	if serr := project_session_selection_set(p, t.session_path, eff.provider, eff.model, eff.effort); serr != "" do return serr
	return ""
}

project_init_tabs :: proc(app: ^App, p: ^Project) {
	if p.tabs_initialized do return
	p.tabs_initialized = true
	p.active_tab = -1
	if p.tabs == nil do p.tabs = make([dynamic]^Conversation_Tab, 0, 4)

	if !os.exists(p.path) {
		path := project_default_session_path(p)
		defer delete(path)
		t := new(Conversation_Tab)
		conversation_tab_init(t, path, "Default session")
		t.default = true
		append(&p.tabs, t)
		p.active_tab = 0
		tab_ensure_runtime(app, p, t)
		return
	}

	default_tab := new(Conversation_Tab)
	conversation_tab_init(default_tab, "", "")
	default_tab.default = true
	append(&p.tabs, default_tab)
	p.active_tab = 0
	tab_ensure_runtime(app, p, default_tab)

	names, name_err := project_session_names_load(p)
	defer gui_session_names_destroy(&names)
	if len(name_err) > 0 {
		view_add_error(&default_tab.view, name_err)
		delete(name_err)
	}

	default_key := session_file_key(p, default_tab.session_path)
	defer delete(default_key)
	if from_names := session_names_find(&names, default_key); len(from_names) > 0 {
		delete(default_tab.name)
		default_tab.name = strings.clone(from_names)
	} else {
		delete(default_tab.name)
		default_tab.name = session_name_from_path(default_tab.session_path, true)
	}

	paths := make([dynamic]string, 0, 8)
	append(&paths, strings.clone(default_tab.session_path))
	// add_path takes ownership of path on success.
	add_path :: proc(paths: ^[dynamic]string, path: string) -> bool {
		for p in paths^ do if p == path do return false
		append(paths, path)
		return true
	}

	for &s in names.sessions {
		// Selection-only records (empty name) belong to closed sessions; do not
		// resurrect them as tabs.
		if len(strings.trim_space(s.name)) == 0 do continue
		if len(strings.trim_space(s.file)) == 0 do continue
		path := session_path_from_key(p, s.file)
		if path == default_tab.session_path || os.exists(path) {
			if !add_path(&paths, path) do delete(path)
		} else {
			delete(path)
		}
	}

	scanned := project_scan_session_files(p)
	for path in scanned {
		if !add_path(&paths, path) do delete(path)
	}
	delete(scanned)

	for path, i in paths {
		if i == 0 do continue
		key := session_file_key(p, path)
		name := session_names_find(&names, key)
		delete(key)
		owned_name := ""
		if len(name) == 0 {
			owned_name = session_name_from_path(path, false)
			name = owned_name
		}
		t := new(Conversation_Tab)
		conversation_tab_init(t, path, name)
		delete(owned_name)
		append(&p.tabs, t)
	}
	for path in paths do delete(path)
	delete(paths)

	if err := project_session_names_save(p); len(err) > 0 {
		view_add_note(&default_tab.view, err)
		delete(err)
	}
}

// app_project_ensure_runtime is retained as the project-activation entry point.
app_project_ensure_runtime :: proc(app: ^App, p: ^Project) {
	project_init_tabs(app, p)
	if t := project_active_tab(p); t != nil do tab_ensure_runtime(app, p, t)
}

app_select_tab :: proc(app: ^App, p: ^Project, index: int) {
	if index < 0 || index >= len(p.tabs) do return
	if p.session_name_editing do app_session_name_commit(p)
	changed := index != p.active_tab
	p.active_tab = index
	p.session_name_editing = false
	p.session_name_was_active = false
	p.session_name_input[0] = 0
	app.preview_active = false
	app.selected_session = -1
	t := p.tabs[index]
	tab_ensure_runtime(app, p, t)
	if changed {
		t.view.follow = true
		t.view.scroll_pending = 4
		t.composer_refocus = true
		t.details.dirty = true
	}
	app.mcp_status_refreshed = false
	app_refresh_mcp_status(app, true)
}

app_add_session_tab :: proc(app: ^App, p: ^Project) -> int {
	project_init_tabs(app, p)
	if p.session_name_editing do app_session_name_commit(p)
	if !os.exists(p.path) {
		if t := project_active_tab(p); t != nil {
			note := fmt.aprintf("%s: project directory not found", p.path)
			view_add_error(&t.view, note)
			delete(note)
		}
		return -1
	}
	path := project_next_session_path(p)
	defer delete(path)
	if err := os.write_entire_file_from_string(path, ""); err != nil {
		if t := project_active_tab(p); t != nil {
			note := fmt.aprintf("creating session %s: %v", path, err)
			view_add_error(&t.view, note)
			delete(note)
		}
		return -1
	}

	name := session_name_from_path(path, false)
	defer delete(name)
	t := new(Conversation_Tab)
	conversation_tab_init(t, path, name)
	append(&p.tabs, t)
	p.active_tab = len(p.tabs) - 1
	p.session_name_editing = false
	p.session_name_was_active = false
	p.session_name_input[0] = 0
	app.preview_active = false
	app.selected_session = -1
	tab_ensure_runtime(app, p, t)

	if err := project_session_names_save(p); len(err) > 0 {
		view_add_note(&t.view, err)
		delete(err)
	}
	app.mcp_status_refreshed = false
	app_refresh_mcp_status(app, true)
	return p.active_tab
}

// app_request_close_tab archives the session through the harness and asks it
// to close the tab. The worker is used because naming the archive can require
// a model call; the Session_Close event triggers the actual removal.
app_request_close_tab :: proc(p: ^Project, index: int) {
	if index < 0 || index >= len(p.tabs) do return
	t := p.tabs[index]
	if t.closing || t.close_requested do return
	if !t.harness_ready {
		// Without a worker there is nothing to archive through. Close the tab
		// anyway rather than stranding it.
		t.closing = true
		t.close_requested = true
		return
	}
	if !harness.harness_submit(&t.harness, "/close") {
		view_add_note(&t.view, "could not queue /close")
		return
	}
	t.closing = true
}

project_close_tab :: proc(app: ^App, p: ^Project, index: int) {
	if index < 0 || index >= len(p.tabs) do return
	if p.session_name_editing do app_session_name_commit(p)
	t := p.tabs[index]
	was_active := index == p.active_tab
	conversation_tab_destroy(t)
	free(t)
	ordered_remove(&p.tabs, index)

	if len(p.tabs) == 0 {
		p.active_tab = -1
		p.session_name_editing = false
		p.session_name_was_active = false
		p.session_name_input[0] = 0
	} else if was_active {
		p.active_tab = min(index, len(p.tabs) - 1)
		// Only the selected project owns the global focus/preview state.
		if p == app_active_project(app) && !app.preview_active {
			next := p.tabs[p.active_tab]
			tab_ensure_runtime(app, p, next)
			next.view.follow = true
			next.view.scroll_pending = 4
			next.composer_refocus = true
			next.details.dirty = true
			app.mcp_status_refreshed = false
			app_refresh_mcp_status(app, true)
		}
	} else if index < p.active_tab {
		p.active_tab -= 1
	}

	if err := project_session_names_save(p); len(err) > 0 {
		if at := project_active_tab(p); at != nil do view_add_note(&at.view, err)
		delete(err)
	}
}

// app_close_finished_tabs removes tabs whose `/close` command has completed.
// It runs after the event-polling loops, so removing tabs cannot invalidate an
// in-progress iteration over a project's tab slice.
app_close_finished_tabs :: proc(app: ^App) {
	for p in app.projects {
		for i := len(p.tabs) - 1; i >= 0; i -= 1 {
			if p.tabs[i].close_requested do project_close_tab(app, p, i)
		}
	}
}

// --- session rename --------------------------------------------------------

session_name_copy :: proc(buf: []u8, s: string) {
	n := min(len(s), len(buf) - 1)
	copy(buf[:n], s)
	buf[n] = 0
}

app_session_name_begin :: proc(p: ^Project) {
	t := project_active_tab(p)
	if t == nil do return
	p.session_name_editing = true
	p.session_name_focus = true
	p.session_name_was_active = false
	session_name_copy(p.session_name_input[:], t.name)
}

app_session_name_commit :: proc(p: ^Project) {
	if !p.session_name_editing do return
	t := project_active_tab(p)
	name := strings.trim_space(string(cstring(&p.session_name_input[0])))
	if t != nil && len(name) > 0 {
		delete(t.name)
		t.name = strings.clone(name)
		if err := project_session_names_save(p); len(err) > 0 {
			view_add_note(&t.view, err)
			delete(err)
		}
	}
	p.session_name_editing = false
	p.session_name_focus = false
	p.session_name_was_active = false
	p.session_name_input[0] = 0
	igClearActiveID()
}

app_session_name_cancel :: proc(p: ^Project) {
	p.session_name_editing = false
	p.session_name_focus = false
	p.session_name_was_active = false
	p.session_name_input[0] = 0
	igClearActiveID()
}

// --- tab bar ---------------------------------------------------------------

draw_session_tabs :: proc(app: ^App, p: ^Project, r: Rect) {
	th := app.th
	list := igGetWindowDrawList()
	x := r.x + 22
	y := r.y + 7
	h: f32 = 26
	gap: f32 = 6
	avail := r.w - 44
	plus_w: f32 = 26
	picker_w: f32 = 26

	n := len(p.tabs)
	tab_w: f32 = 120
	if n > 0 {
		tab_w = (avail - plus_w - picker_w - gap * f32(n + 2)) / f32(n)
		tab_w = clamp(tab_w, 54, 210)
	}

	for t, i in p.tabs {
		tr := rect(x, y, tab_w, h)
		close_w: f32 = 20
		close_r := rect(tr.x + tr.w - close_w, tr.y + (h - close_w) * 0.5, close_w, close_w)
		idbuf: [32]u8
		// Keep the close target out of the tab-selection target so a click on
		// the X cannot also select the tab underneath it.
		clicked := hit(id_cstr(idbuf[:], "sessiontab%d", i),
			rect(tr.x, tr.y, max(tr.w - close_w, 1), tr.h))
		hovered := mi_hit_hovered()
		active := i == p.active_tab
		if active {
			panel(list, tr, th.bg_active, 7)
			panel(list, rect(tr.x + 10, tr.y + tr.h - 2, tr.w - 20, 2), th.accent, 1)
		} else if hovered {
			panel(list, tr, th.bg_hover, 7)
		}
		name_x := tr.x + 10
		if t.harness_ready && harness.harness_is_busy(&t.harness) {
			dot(list, tr.x + 8, tr.y + tr.h * 0.5, 2.4, th.yellow)
			name_x = tr.x + 16
		}
		name_w := max(tr.w - (name_x - tr.x) - close_w - 6, 8)
		name_col := t.closing ? th.fg_faint : (active ? th.fg : th.fg_dim)
		text_elided(list, app.f.ui, 12.0, name_x, tr.y + 5, name_w, name_col, t.name)
		if hovered do tooltip(t.closing ? "Closing session..." : t.name)

		close_hovered := false
		close_clicked := false
		if !t.closing && !t.close_requested {
			close_idbuf: [32]u8
			close_clicked = hit(id_cstr(close_idbuf[:], "sessiontabclose%d", i), close_r)
			close_hovered = mi_hit_hovered()
		}
		if close_hovered do panel(list, close_r, th.bg_hover, 5)
		glyph_close(list, close_r.x + close_w * 0.5, close_r.y + close_w * 0.5, 3.2,
			(t.closing || t.close_requested) ? th.fg_faint : (close_hovered ? th.fg : th.fg_dim), 1.3)
		if close_hovered do tooltip("Close session (archives it)")
		if t.closing && rect_contains(close_r, app.mouse.x, app.mouse.y) {
			tooltip("Closing session...")
		}

		if clicked do app_select_tab(app, p, i)
		if close_clicked do app_request_close_tab(p, i)
		x += tab_w + gap
	}

	add_r := rect(x, y, plus_w, h)
	add_clicked := hit(cstr("##addsessiontab"), add_r)
	add_hovered := mi_hit_hovered()
	if add_hovered do panel(list, add_r, th.bg_hover, 7)
	glyph_plus(list, add_r.x + plus_w * 0.5, add_r.y + h * 0.5, 4.5, th.fg_dim, 1.4)
	if add_hovered do tooltip("New session")
	if add_clicked do app_add_session_tab(app, p)

	picker_r := rect(add_r.x + plus_w + gap, y, picker_w, h)
	picker_clicked := hit(cstr("##sessionspicker"), picker_r)
	picker_hovered := mi_hit_hovered()
	if picker_hovered do panel(list, picker_r, th.bg_hover, 7)
	text_font(list, app.f.ui, 15, picker_r.x + 8, picker_r.y + 2,
		picker_hovered ? th.fg : th.fg_dim, "...")
	if picker_hovered do tooltip("All sessions")
	if picker_clicked do app.session_picker_open = true
}

// draw_session_picker_overlay is the shared explicit-selection path used by
// both frontends. MiAgent also keeps its tab strip for fast switching.
draw_session_picker_overlay :: proc(app: ^App, p: ^Project, r: Rect) {
	if !app.session_picker_open || p == nil do return
	project_init_tabs(app, p)
	items := make([]ui.Session_Picker_Item, len(p.tabs))
	defer delete(items)
	for t, i in p.tabs {
		items[i] = ui.Session_Picker_Item{
			path = t.session_path,
			name = t.session_path,
			title = t.name,
			busy = t.harness_ready && harness.harness_is_busy(&t.harness),
		}
	}
	card_w := min(f32(420), r.w - 32)
	card_h := min(f32(80 + len(items) * 54), app.height - 120)
	card := rect(r.x + 16, SESSION_TAB_BAR_H + 8, card_w, card_h)
	active_path := ""
	if p.active_tab >= 0 && p.active_tab < len(p.tabs) do active_path = p.tabs[p.active_tab].session_path
	result := ui.session_picker_draw(igGetWindowDrawList(), ui.Session_Picker_Options{
		id = "miagent-sessions",
		rect = card,
		items = items,
		selected_path = active_path,
		title = "Agent sessions",
		fonts = app.f,
		theme = app.th,
	})
	if result.closed {
		app.session_picker_open = false
		return
	}
	if result.selected >= 0 {
		app_select_tab(app, p, result.selected)
		app.session_picker_open = false
	}
}
