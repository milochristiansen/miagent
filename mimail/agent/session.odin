// MiMail agent sessions use the same JSONL format as MiAgent sessions. They
// live under the miagent config directory at mimail/sessions/ so all MiMail
// state stays in one place.
package agent

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import harness "../../src/harness"
import mailconfig "../config"
import shared_sessions "../../shared/sessions"
import textutil "../../shared/textutil"

SESSION_EXT :: shared_sessions.SESSION_EXT

Session_Info :: shared_sessions.Session_File
session_rows_destroy :: shared_sessions.files_destroy

session_root :: proc() -> string {
	return mailconfig.sessions_path()
}

session_latest :: proc() -> (info: Session_Info, found: bool, err: string) {
	rows, rerr := session_list()
	if len(rerr) > 0 do return {}, false, rerr
	defer session_rows_destroy(&rows)
	if len(rows) == 0 do return {}, false, ""
	// The directory listing owns its strings only until this function returns;
	// hand the caller an independent copy.
	return Session_Info{
		path = strings.clone(rows[0].path),
		name = strings.clone(rows[0].name),
		mtime = rows[0].mtime,
	}, true, ""
}

session_list :: proc() -> (rows: []Session_Info, err: string) {
	root := session_root()
	defer delete(root)
	return shared_sessions.scan_jsonl(root, .Mtime_Newest)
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
	return textutil.slugify(value, "session", keep_ident = true)
}

session_items :: proc(path: string) -> ([]harness.StoredItem, string) {
	return harness.harness_read_session_items(path)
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

SESSION_NAMES_FILE :: shared_sessions.SESSION_NAMES_FILE
SESSION_NAMES_VER :: shared_sessions.SESSION_NAMES_VER

Gui_Session_Name :: shared_sessions.Gui_Session_Name
Gui_Session_Names :: shared_sessions.Gui_Session_Names
Session_Selection :: shared_sessions.Session_Selection
gui_session_names_destroy :: shared_sessions.names_destroy
session_selection_destroy :: shared_sessions.selection_destroy

session_names_path :: proc() -> string {
	root := session_root()
	defer delete(root)
	return shared_sessions.names_path(root)
}

session_names_load :: proc() -> (names: Gui_Session_Names, err: string) {
	root := session_root()
	defer delete(root)
	return shared_sessions.names_load(root)
}

session_names_save :: proc(names: ^Gui_Session_Names) -> string {
	root := session_root()
	defer delete(root)
	return shared_sessions.names_save(root, names)
}

session_name_lookup :: proc(path: string) -> string {
	names, err := session_names_load()
	if len(err) > 0 {
		delete(err)
		return ""
	}
	defer gui_session_names_destroy(&names)
	root := session_root()
	defer delete(root)
	key := shared_sessions.file_key(path, root)
	defer delete(key)
	return strings.clone(shared_sessions.find(&names, key))
}

session_set_name :: proc(path, name: string) -> string {
	names, err := session_names_load()
	if len(err) > 0 do return err
	defer gui_session_names_destroy(&names)
	root := session_root()
	defer delete(root)
	shared_sessions.upsert(&names, root, path, name)
	return session_names_save(&names)
}


// session_selection_get returns the session's stored model selection, if any.
session_selection_get :: proc(path: string) -> (sel: Session_Selection, found: bool) {
	names, err := session_names_load()
	if len(err) > 0 {
		delete(err)
		return {}, false
	}
	defer gui_session_names_destroy(&names)
	root := session_root()
	defer delete(root)
	key := shared_sessions.file_key(path, root)
	defer delete(key)
	return shared_sessions.selection_lookup(&names, key)
}

// session_selection_set records the conversation's model selection in the
// shared GUI session sidecar.
session_selection_set :: proc(path, provider, model, effort: string) -> string {
	names, err := session_names_load()
	if len(err) > 0 do return err
	defer gui_session_names_destroy(&names)
	root := session_root()
	defer delete(root)
	shared_sessions.selection_set(&names, root, path, provider, model, effort)
	return session_names_save(&names)
}
