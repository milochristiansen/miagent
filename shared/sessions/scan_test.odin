package sessions

import "core:fmt"
import "core:os"
import "core:testing"

@(test)
test_scan_jsonl_numeric_order :: proc(t: ^testing.T) {
	dir := fmt.tprintf("/tmp/miagent-session-scan-%d", os.get_pid())
	os.remove_all(dir)
	defer os.remove_all(dir)
	os.make_directory_all(dir)
	names := []string{"session-10.jsonl", "session-2.jsonl", "session-1.jsonl", "note.txt"}
	for name in names {
		path := fmt.tprintf("%s/%s", dir, name)
		testing.expect_value(t, os.write_entire_file(path, "{}"), nil)
	}
	files, err := scan_jsonl(dir, .Path_Numeric)
	defer files_destroy(&files)
	testing.expect_value(t, err, "")
	testing.expect_value(t, len(files), 3)
	testing.expect_value(t, files[0].name, "session-1")
	testing.expect_value(t, files[1].name, "session-2")
	testing.expect_value(t, files[2].name, "session-10")

	missing, merr := scan_jsonl(fmt.tprintf("%s/missing", dir), .Mtime_Newest)
	defer files_destroy(&missing)
	testing.expect_value(t, merr, "")
	testing.expect_value(t, len(missing), 0)
}
