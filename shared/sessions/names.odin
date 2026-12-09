// The GUI session-name sidecar shared by MiAgent and MiMail. The file maps
// session filenames to user-visible names; it does not contain session data.
package sessions

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

SESSION_NAMES_FILE :: "gui-sessions.json"
SESSION_NAMES_VER  :: 1

Gui_Session_Name :: struct {
	file: string `json:"file"`,
	name: string `json:"name"`,
}

Gui_Session_Names :: struct {
	version:  int                `json:"version"`,
	sessions: []Gui_Session_Name `json:"sessions"`,
}

names_destroy :: proc(n: ^Gui_Session_Names) {
	for &s in n.sessions {
		delete(s.file)
		delete(s.name)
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
	if names.version <= 0 do names.version = SESSION_NAMES_VER
	return names, ""
}

names_save :: proc(state_dir: string, names: ^Gui_Session_Names) -> string {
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
	for s in names.sessions {
		if s.file == key {
			if found do continue
			found = true
			if len(name_trimmed) > 0 {
				append(&out, Gui_Session_Name{file = strings.clone(s.file), name = strings.clone(name_trimmed)})
			}
		} else {
			append(&out, Gui_Session_Name{file = strings.clone(s.file), name = strings.clone(s.name)})
		}
	}
	if !found && len(name_trimmed) > 0 {
		append(&out, Gui_Session_Name{file = strings.clone(key), name = strings.clone(name_trimmed)})
	}
	for &s in names.sessions {
		delete(s.file)
		delete(s.name)
	}
	delete(names.sessions)
	names.sessions = out[:]
}
