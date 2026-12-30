package sessions

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_names_roundtrip_and_keys :: proc(t: ^testing.T) {
	dir := fmt.tprintf("/tmp/miagent-session-names-%d", os.get_pid())
	os.remove_all(dir)
	defer os.remove_all(dir)
	os.make_directory_all(dir)

	names, err := names_load(dir)
	testing.expect_value(t, err, "")
	testing.expect_value(t, names.version, SESSION_NAMES_VER)
	testing.expect_value(t, len(names.sessions), 0)

	path := fmt.tprintf("%s/session-1.jsonl", dir)
	testing.expect_value(t, os.write_entire_file(path, "{}"), nil)
	upsert(&names, dir, path, "Project X")
	testing.expect_value(t, names_save(dir, &names), "")
	names_destroy(&names)

	loaded, lerr := names_load(dir)
	defer names_destroy(&loaded)
	testing.expect_value(t, lerr, "")
	key := file_key(path, dir)
	defer delete(key)
	testing.expect_value(t, key, "session-1.jsonl")
	testing.expect_value(t, find(&loaded, key), "Project X")
	from_key := path_from_key(dir, key)
	defer delete(from_key)
	testing.expect_value(t, from_key, path)

	npath := names_path(dir)
	defer delete(npath)
	data, rerr := os.read_entire_file(npath, context.allocator)
	defer delete(data)
	testing.expect_value(t, rerr, nil)
	testing.expect(t, strings.contains(string(data), `"name": "Project X"`))
}

@(test)
test_session_selection_sidecar_round_trip :: proc(t: ^testing.T) {
	root := "/tmp/miagent-session-selection-test"
	os.remove_all(root)
	defer os.remove_all(root)
	if !testing.expect(t, os.make_directory_all(root) == nil) do return

	names, err := names_load(root)
	testing.expect_value(t, err, "")
	defer names_destroy(&names)
	path := fmt.tprintf("%s/session.jsonl", root)
	testing.expect(t, selection_set(&names, root, path, "opencode-go", "glm-5.3", "high"))
	upsert(&names, root, path, "GLM chat")
	testing.expect_value(t, names_save(root, &names), "")

	loaded, lerr := names_load(root)
	defer names_destroy(&loaded)
	testing.expect_value(t, lerr, "")
	testing.expect_value(t, find(&loaded, "session.jsonl"), "GLM chat")
	sel, found := selection_lookup(&loaded, "session.jsonl")
	defer selection_destroy(&sel)
	testing.expect(t, found)
	testing.expect_value(t, sel.provider, "opencode-go")
	testing.expect_value(t, sel.model, "glm-5.3")
	testing.expect_value(t, sel.effort, "high")

	// Clearing the name keeps the selection entry, while an explicit selection
	// update on a nameless entry still creates one.
	upsert(&loaded, root, path, "Renamed")
	testing.expect_value(t, names_save(root, &loaded), "")
	again, aerr := names_load(root)
	defer names_destroy(&again)
	testing.expect_value(t, aerr, "")
	sel2, found2 := selection_lookup(&again, "session.jsonl")
	defer selection_destroy(&sel2)
	testing.expect(t, found2)
	testing.expect_value(t, find(&again, "session.jsonl"), "Renamed")
}

// A sidecar entry with no file key cannot name a conversation; loading must
// drop it rather than let an empty key resolve to a directory later.
@(test)
test_names_load_drops_keyless_entries :: proc(t: ^testing.T) {
	root := "/tmp/miagent-session-keyless-test"
	os.remove_all(root)
	defer os.remove_all(root)
	if !testing.expect(t, os.make_directory_all(root) == nil) do return
	raw := `{"version": 2, "sessions": [
		{"file": "session.jsonl", "name": "Real", "provider": "p", "model": "m"},
		{"file": "", "name": "Ghost"}
	]}`
	if !testing.expect(t, os.write_entire_file_from_string(fmt.tprintf("%s/%s", root, SESSION_NAMES_FILE), raw) == nil) do return
	names, err := names_load(root)
	defer names_destroy(&names)
	testing.expect_value(t, err, "")
	if !testing.expect_value(t, len(names.sessions), 1) do return
	testing.expect_value(t, names.sessions[0].file, "session.jsonl")
	testing.expect_value(t, names.sessions[0].name, "Real")
}
