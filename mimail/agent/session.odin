// MiMail agent sessions use the same JSONL format as MiAgent sessions. The
// synthetic project has no on-disk mail directory; its sessions live under the
// global config dir at sessions/mimail/.
package agent

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import harness "../../src/harness"
import shared_config "../../shared/config"

SESSION_EXT :: ".jsonl"

Session_Info :: struct {
	path:  string,
	name:  string,
	mtime: i64,
}

session_rows_destroy :: proc(rows: ^[]Session_Info) {
	for &row in rows^ {
		delete(row.path)
		delete(row.name)
	}
	delete(rows^)
	rows^ = nil
}

session_root :: proc() -> string {
	base := shared_config.config_dir_path()
	defer delete(base)
	return fmt.aprintf("%s/sessions/mimail", base)
}

session_latest :: proc() -> (info: Session_Info, found: bool, err: string) {
	rows, rerr := session_list()
	if len(rerr) > 0 do return {}, false, rerr
	defer session_rows_destroy(&rows)
	if len(rows) == 0 do return {}, false, ""
	return rows[0], true, ""
}

session_list :: proc() -> (rows: []Session_Info, err: string) {
	root := session_root()
	defer delete(root)
	infos, derr := os.read_all_directory_by_path(root, context.allocator)
	if derr != nil {
		if !os.exists(root) do return nil, ""
		return nil, fmt.aprintf("reading %s: %v", root, derr)
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	out := make([dynamic]Session_Info, 0, 8)
	for info in infos {
		if info.type != .Regular || !strings.has_suffix(info.name, SESSION_EXT) do continue
		append(&out, Session_Info{
			path = strings.clone(info.fullpath),
			name = strings.clone(info.name[:len(info.name) - len(SESSION_EXT)]),
			mtime = time.to_unix_nanoseconds(info.modification_time),
		})
	}
	for i in 1 ..< len(out) {
		j := i
		for j > 0 && out[j].mtime > out[j - 1].mtime {
			out[j], out[j - 1] = out[j - 1], out[j]
			j -= 1
		}
	}
	return out[:], ""
}

session_new :: proc() -> (info: Session_Info, err: string) {
	root := session_root()
	defer delete(root)
	if derr := os.make_directory_all(root); derr != nil && !os.exists(root) {
		return {}, fmt.aprintf("creating %s: %v", root, derr)
	}
	name := fmt.tprintf("session-%d", time.to_unix_nanoseconds(time.now()))
	path := fmt.aprintf("%s/%s%s", root, name, SESSION_EXT)
	f, oerr := os.create(path)
	if oerr != nil {
		delete(name)
		delete(path)
		return {}, fmt.aprintf("creating %s: %v", path, oerr)
	}
	os.close(f)
	return Session_Info{path = path, name = strings.clone(name), mtime = time.to_unix_nanoseconds(time.now())}, ""
}

session_rename :: proc(path, new_name: string) -> (info: Session_Info, err: string) {
	name := strings.trim_space(new_name)
	if len(name) == 0 do return {}, "session name is empty"
	if nerr := session_set_name(path, name); len(nerr) > 0 do return {}, nerr
	return Session_Info{path = strings.clone(path), name = strings.clone(name), mtime = time.to_unix_nanoseconds(time.now())}, ""
}

sanitize_session_name :: proc(value: string) -> string {
	b := strings.builder_make()
	last_dash := false
	for c in value {
		alnum := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
			(c >= '0' && c <= '9') || c == '_' || c == '-'
		if alnum {
			strings.write_rune(&b, c)
			last_dash = false
		} else if !last_dash && strings.builder_len(b) > 0 {
			strings.write_byte(&b, '-')
			last_dash = true
		}
	}
	out := strings.to_string(b)
	if len(out) == 0 {
		delete(out)
		return strings.clone("session")
	}
	return out
}

session_items :: proc(path: string) -> ([]harness.StoredItem, string) {
	return harness.harness_read_session_items(path)
}

session_append_turn :: proc(path, prompt: string, turn: Turn) -> string {
	if len(path) == 0 do return ""
	items := make([dynamic]harness.StoredItem, 0, 4)
	defer delete(items)
	append(&items, harness.StoredItem{role = "user", content = prompt})
	if len(turn.explanation) > 0 {
		append(&items, harness.StoredItem{role = "assistant", content = turn.explanation})
	}
	append(&items, harness.StoredItem{
		role = "function_call",
		name = "psychoscript",
		call_id = turn.run_id,
		arguments = turn.program,
	})
	append(&items, harness.StoredItem{
		role = "function_call_output",
		call_id = turn.run_id,
		output = turn.result_json,
	})
	usages: []harness.Usage
	if turn.usage.total_tokens > 0 || turn.usage.input_tokens > 0 || turn.usage.output_tokens > 0 {
		usages = []harness.Usage{turn.usage}
	}
	return harness.append_session(path, items[:], usages)
}

session_export_markdown :: proc(path, title: string) -> (body, err: string) {
	items, ierr := session_items(path)
	if len(ierr) > 0 do return "", ierr
	defer harness.harness_free_items(items)
	b := strings.builder_make()
	strings.write_string(&b, fmt.tprintf("# %s\n\n", len(title) > 0 ? title : "MiMail agent session"))
	for item in items {
		switch item.role {
		case "user":
			strings.write_string(&b, fmt.tprintf("**You:** %s\n\n", item.content))
		case "assistant":
			strings.write_string(&b, fmt.tprintf("**Agent:** %s\n\n", item.content))
		case "function_call":
			strings.write_string(&b, "```js\n")
			strings.write_string(&b, item.arguments)
			strings.write_string(&b, "\n```\n\n")
		case "function_call_output":
			strings.write_string(&b, fmt.tprintf("**Result:** `%s`\n\n", item.output))
		}
	}
	return strings.to_string(b), ""
}

session_items_destroy :: proc(items: []harness.StoredItem) {
	harness.harness_free_items(items)
}

session_title :: proc(path: string) -> string {
	if named := session_name_lookup(path); len(named) > 0 do return named
	items, err := session_items(path)
	if len(err) > 0 {
		delete(err)
		return strings.clone(os.base(path))
	}
	defer session_items_destroy(items)
	for item in items {
		if item.role == "user" && len(strings.trim_space(item.content)) > 0 {
			title := strings.trim_space(item.content)
			if len(title) > 56 do title = title[:56]
			return strings.clone(title)
		}
	}
	return strings.clone(os.base(path))
}

SESSION_NAMES_FILE :: "gui-sessions.json"
SESSION_NAMES_VER :: 1

Gui_Session_Name :: struct {
	file: string `json:"file"`,
	name: string `json:"name"`,
}

Gui_Session_Names :: struct {
	version:  int               `json:"version"`,
	sessions: []Gui_Session_Name `json:"sessions"`,
}

gui_session_names_destroy :: proc(names: ^Gui_Session_Names) {
	for &s in names.sessions {
		delete(s.file)
		delete(s.name)
	}
	delete(names.sessions)
	names^ = {}
}

session_names_path :: proc() -> string {
	root := session_root()
	defer delete(root)
	return fmt.aprintf("%s/%s", root, SESSION_NAMES_FILE)
}

session_names_load :: proc() -> (names: Gui_Session_Names, err: string) {
	names = Gui_Session_Names{version = SESSION_NAMES_VER}
	path := session_names_path()
	defer delete(path)
	if !os.exists(path) do return names, ""
	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil do return names, fmt.aprintf("reading %s: %v", path, rerr)
	defer delete(data)
	if jerr := json.unmarshal_string(string(data), &names); jerr != nil {
		gui_session_names_destroy(&names)
		return Gui_Session_Names{version = SESSION_NAMES_VER}, fmt.aprintf("reading %s: %v", path, jerr)
	}
	if names.version <= 0 do names.version = SESSION_NAMES_VER
	return names, ""
}

session_names_save :: proc(names: ^Gui_Session_Names) -> string {
	root := session_root()
	defer delete(root)
	if derr := os.make_directory_all(root); derr != nil && !os.exists(root) {
		return fmt.aprintf("creating %s: %v", root, derr)
	}
	path := fmt.aprintf("%s/%s", root, SESSION_NAMES_FILE)
	defer delete(path)
	data, jerr := json.marshal(names^, {pretty = true, use_spaces = true, spaces = 2})
	if jerr != nil do return fmt.aprintf("encoding %s: %v", path, jerr)
	defer delete(data)
	tmp := fmt.aprintf("%s.tmp-%d", path, os.get_pid())
	defer delete(tmp)
	if werr := os.write_entire_file(tmp, data); werr != nil {
		return fmt.aprintf("writing %s: %v", tmp, werr)
	}
	if rerr := os.rename(tmp, path); rerr != nil {
		os.remove(tmp)
		return fmt.aprintf("replacing %s: %v", path, rerr)
	}
	return ""
}

session_name_lookup :: proc(path: string) -> string {
	names, err := session_names_load()
	if len(err) > 0 {
		delete(err)
		return ""
	}
	defer gui_session_names_destroy(&names)
	key := os.base(path)
	for s in names.sessions {
		if s.file == key do return strings.clone(s.name)
	}
	return ""
}

session_set_name :: proc(path, name: string) -> string {
	names, err := session_names_load()
	if len(err) > 0 do return err
	defer gui_session_names_destroy(&names)
	key := os.base(path)
	found := false
	out := make([dynamic]Gui_Session_Name, 0, len(names.sessions) + 1)
	for s in names.sessions {
		if s.file == key {
			if found do continue
			found = true
			if len(strings.trim_space(name)) > 0 {
				append(&out, Gui_Session_Name{file = strings.clone(s.file), name = strings.clone(strings.trim_space(name))})
			}
		} else {
			append(&out, Gui_Session_Name{file = strings.clone(s.file), name = strings.clone(s.name)})
		}
	}
	if !found && len(strings.trim_space(name)) > 0 {
		append(&out, Gui_Session_Name{file = strings.clone(key), name = strings.clone(strings.trim_space(name))})
	}
	names.sessions = out[:]
	return session_names_save(&names)
}
