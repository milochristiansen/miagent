package maildir

import "core:fmt"
import "core:os"
import "core:testing"

@(test)
test_scan_new_and_cur :: proc(t: ^testing.T) {
	root := fmt.tprintf("/tmp/mimail-maildir-test-%d", os.get_pid())
	os.remove_all(root)
	defer os.remove_all(root)

	if !testing.expectf(t, os.make_directory_all(fmt.tprintf("%s/new", root)) == nil, "mkdir new") do return
	if !testing.expectf(t, os.make_directory_all(fmt.tprintf("%s/cur", root)) == nil, "mkdir cur") do return
	if !testing.expectf(t, os.make_directory_all(fmt.tprintf("%s/tmp", root)) == nil, "mkdir tmp") do return

	first := "Subject: Deploy failed\r\n\r\nbody one\r\n"
	second := "Subject: Lunch\r\n\r\nbody two\r\n"
	if !testing.expectf(t, os.write_entire_file(fmt.tprintf("%s/new/one.eml", root), first) == nil, "write new") do return
	if !testing.expectf(t, os.write_entire_file(fmt.tprintf("%s/cur/two.eml", root), second) == nil, "write cur") do return
	if !testing.expectf(t, os.write_entire_file(fmt.tprintf("%s/tmp/draft.eml", root), "ignore") == nil, "write tmp") do return

	messages, warnings := scan(root)
	defer maildir_messages_destroy(&messages)
	testing.expect_value(t, warnings, "")
	if !testing.expect_value(t, len(messages), 2) do return

	testing.expect_value(t, messages[0].folder, "cur")
	testing.expect_value(t, messages[0].filename, "two.eml")
	testing.expect_value(t, messages[1].folder, "new")
	testing.expect_value(t, messages[1].filename, "one.eml")
	testing.expect_value(t, len(messages[0].sha256), 64)
	testing.expect_value(t, len(messages[1].sha256), 64)
	testing.expect(t, messages[0].sha256 != messages[1].sha256)
	testing.expect_value(t, messages[1].size, i64(len(first)))
}

@(test)
test_duplicate_content_has_same_hash :: proc(t: ^testing.T) {
	root := fmt.tprintf("/tmp/mimail-maildir-dup-%d", os.get_pid())
	os.remove_all(root)
	defer os.remove_all(root)
	_ = os.make_directory_all(fmt.tprintf("%s/new", root))
	_ = os.make_directory_all(fmt.tprintf("%s/cur", root))

	raw := "Subject: Duplicate\r\n\r\nsame bytes\r\n"
	_ = os.write_entire_file(fmt.tprintf("%s/new/a.eml", root), raw)
	_ = os.write_entire_file(fmt.tprintf("%s/cur/b.eml", root), raw)

	messages, _ := scan(root)
	defer maildir_messages_destroy(&messages)
	if !testing.expect_value(t, len(messages), 2) do return
	testing.expect_value(t, messages[0].sha256, messages[1].sha256)
}
