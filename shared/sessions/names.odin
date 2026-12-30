// The GUI session-name sidecar shared by MiAgent and MiMail. The file maps
// session filenames to user-visible names; it does not contain session data.
package sessions

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

SESSION_NAMES_FILE :: "gui-sessions.json"
SESSION_NAMES_VER  :: 2

Gui_Session_Name :: struct {
	file:     string `json:"file"`,
	name:     string `json:"name"`,
	provider: string `json:"provider,omitempty"`,
	model:    string `json:"model,omitempty"`,
	effort:   string `json:"effort,omitempty"`,
}

// Session_Selection is the optional per-conversation model selection kept in
// the GUI session sidecar. It is not part of the CLI-compatible JSONL history.
Session_Selection :: struct {
	provider: string,
	model:    string,
	effort:   string,
}

selection_destroy :: proc(s: ^Session_Selection) {
	delete(s.provider)
	delete(s.model)
	delete(s.effort)
	s^ = {}
}

Gui_Session_Names :: struct {
	version:  int                `json:"version"`,
	sessions: []Gui_Session_Name `json:"sessions"`,
}

names_destroy :: proc(n: ^Gui_Session_Names) {
	for &s in n.sessions {
		delete(s.file)
		delete(s.name)
		delete(s.provider)
		delete(s.model)
		delete(s.effort)
	}
	delete(n.sessions)
	n^ = {}
}

names_path :: proc(state_dir: string) -> string {
	return fmt.aprintf("%s/%s", state_dir, SESSION_NAMES_FILE)
}

names_load :: proc(state_dir: string) -> (names: Gui_Session_Names, err: string) {
	names = Gui_Session_Names{version = SESSION_NAMES_VER}
	path := names_path(state_dir)
	defer delete(path)
	if !os.exists(path) do return names, ""
	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil do return names, fmt.aprintf("reading %s: %v", path, rerr)
	defer delete(data)
	if jerr := json.unmarshal_string(string(data), &names); jerr != nil {
		names_destroy(&names)
		return Gui_Session_Names{version = SESSION_NAMES_VER}, fmt.aprintf("reading %s: %v", path, jerr)
	}
	names_drop_keyless(&names)
	if names.version <= 0 do names.version = SESSION_NAMES_VER
	return names, ""
}

names_save :: proc(state_dir: string, names: ^Gui_Session_Names) -> string {
	names.version = SESSION_NAMES_VER
	if !os.exists(state_dir) {
		if err := os.make_directory_all(state_dir); err != nil {
			return fmt.aprintf("creating %s: %v", state_dir, err)
		}
	}
	path := names_path(state_dir)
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

// names_drop_keyless removes entries that name no session file. Such records
// cannot identify a conversation; keeping them would resurrect a phantom tab
// for whatever path an empty key resolves to.
names_drop_keyless :: proc(names: ^Gui_Session_Names) {
	keep := make([dynamic]Gui_Session_Name, 0, len(names.sessions))
	for s in names.sessions {
		if len(strings.trim_space(s.file)) == 0 {
			delete(s.file)
			delete(s.name)
			delete(s.provider)
			delete(s.model)
			delete(s.effort)
			continue
		}
		append(&keep, s)
	}
	delete(names.sessions)
	names.sessions = keep[:]
}

// file_key normalizes a session path to the key stored in gui-sessions.json.
// Paths under the state directory use their basename; other paths stay intact.
file_key :: proc(path, state_dir: string) -> string {
	if len(path) > len(state_dir) && strings.has_prefix(path, state_dir) && path[len(state_dir)] == '/' {
		return strings.clone(os.base(path))
	}
	return strings.clone(path)
}

path_from_key :: proc(state_dir, key: string) -> string {
	if os.is_absolute_path(key) do return strings.clone(key)
	return fmt.aprintf("%s/%s", state_dir, key)
}

find :: proc(names: ^Gui_Session_Names, key: string) -> string {
	for &s in names.sessions do if s.file == key do return s.name
	return ""
}

// upsert updates or adds one name entry. Empty names remove the entry.
upsert :: proc(names: ^Gui_Session_Names, state_dir, path, name: string) {
	key := file_key(path, state_dir)
	defer delete(key)
	name_trimmed := strings.trim_space(name)
	out := make([dynamic]Gui_Session_Name, 0, len(names.sessions) + 1)
	found := false
	for &s in names.sessions {
		if s.file == key {
			if found do continue
			found = true
			if len(name_trimmed) > 0 {
				append(&out, Gui_Session_Name{
					file = strings.clone(s.file),
					name = strings.clone(name_trimmed),
					provider = strings.clone(s.provider),
					model = strings.clone(s.model),
					effort = strings.clone(s.effort),
				})
			}
		} else {
			append(&out, Gui_Session_Name{
				file = strings.clone(s.file),
				name = strings.clone(s.name),
				provider = strings.clone(s.provider),
				model = strings.clone(s.model),
				effort = strings.clone(s.effort),
			})
		}
	}
	if !found && len(name_trimmed) > 0 {
		append(&out, Gui_Session_Name{file = strings.clone(key), name = strings.clone(name_trimmed)})
	}
	for &s in names.sessions {
		delete(s.file)
		delete(s.name)
		delete(s.provider)
		delete(s.model)
		delete(s.effort)
	}
	delete(names.sessions)
	names.sessions = out[:]
}

// selection_lookup returns the session's stored selection, if any. The caller
// owns the returned strings and destroys them with selection_destroy.
selection_lookup :: proc(names: ^Gui_Session_Names, key: string) -> (sel: Session_Selection, found: bool) {
	for &s in names.sessions {
		if s.file == key && len(s.provider) > 0 && len(s.model) > 0 {
			return Session_Selection{
				provider = strings.clone(s.provider),
				model = strings.clone(s.model),
				effort = strings.clone(s.effort),
			}, true
		}
	}
	return {}, false
}

// selection_set records (or updates) a session's model selection. An entry is
// created when the session has no name entry yet.
selection_set :: proc(names: ^Gui_Session_Names, state_dir, path, provider, model, effort: string) -> bool {
	key := file_key(path, state_dir)
	defer delete(key)
	for &s in names.sessions {
		if s.file == key {
			delete(s.provider)
			delete(s.model)
			delete(s.effort)
			s.provider = strings.clone(provider)
			s.model = strings.clone(model)
			s.effort = strings.clone(effort)
			return true
		}
	}
	out := make([]Gui_Session_Name, len(names.sessions) + 1)
	copy(out[:len(names.sessions)], names.sessions)
	out[len(names.sessions)] = Gui_Session_Name{
		file = strings.clone(key),
		name = strings.clone(""),
		provider = strings.clone(provider),
		model = strings.clone(model),
		effort = strings.clone(effort),
	}
	delete(names.sessions)
	names.sessions = out
	return true
}
