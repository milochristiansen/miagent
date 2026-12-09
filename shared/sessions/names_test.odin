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
