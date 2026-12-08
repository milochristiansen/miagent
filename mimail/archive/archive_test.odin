package archive

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_archive_put_restore_and_prune :: proc(t: ^testing.T) {
	root := fmt.tprintf("/tmp/mimail-archive-test-%d", os.get_pid())
	src := fmt.tprintf("/tmp/mimail-archive-src-%d.eml", os.get_pid())
	restored := fmt.tprintf("/tmp/mimail-archive-restored-%d.eml", os.get_pid())
	os.remove_all(root)
	_ = os.remove(src)
	_ = os.remove(restored)
	defer os.remove_all(root)
	defer os.remove(src)
	defer os.remove(restored)

	raw := "From: Sarah <sarah@northstar.dev>\r\nSubject: Archive me\r\n\r\nbody\r\n"
	if !testing.expectf(t, os.write_entire_file(src, raw) == nil, "writing source") do return

	a, aerr := archive_init(root, 0, 0)
	if !testing.expectf(t, len(aerr) == 0, "archive_init: %s", aerr) do return
	defer archive_destroy(&a)

	lock, lerr := archive_lock(a)
	if !testing.expectf(t, len(lerr) == 0, "archive_lock: %s", lerr) do return
	defer archive_unlock(&lock)

	f, perr := archive_put(a, src, "0123456789abcdef")
	if !testing.expectf(t, len(perr) == 0, "archive_put: %s", perr) do return
	defer archive_file_destroy(&f)
	testing.expect(t, f.compressed_size > 0)
	testing.expect(t, os.exists(f.path))

	if !testing.expectf(t, archive_restore(a, "0123456789abcdef", restored) == "", "restore") do return
	back, rerr := os.read_entire_file(restored, context.allocator)
	if !testing.expectf(t, rerr == nil, "reading restored") do return
	defer delete(back)
	testing.expect_value(t, string(back), raw)

	testing.expect(t, os.exists(a.manifest_path))
	manifest, merr := os.read_entire_file(a.manifest_path, context.allocator)
	if testing.expectf(t, merr == nil, "reading manifest: %v", merr) {
		defer delete(manifest)
		testing.expect(t, strings.contains(string(manifest), `"sha256":"0123456789abcdef"`))
	}

	count, bytes, cerr := archive_list_count(a)
	testing.expect_value(t, cerr, "")
	testing.expect_value(t, count, 1)
	testing.expect(t, bytes > 0)

	// One byte under the current usage must prune the file.
	a.max_bytes = bytes - 1
	stats, prune_err := archive_prune(a)
	testing.expect_value(t, prune_err, "")
	testing.expect_value(t, stats.pruned, 1)
	testing.expect(t, stats.remaining <= a.max_bytes)
	testing.expect(t, !os.exists(f.path))
}
