package ingest

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import store "../store"

archive_entry_count :: proc(root: string) -> int {
	infos, err := os.read_all_directory_by_path(root, context.temp_allocator)
	if err != nil do return 0
	defer os.file_info_slice_delete(infos, context.temp_allocator)
	count := 0
	for info in infos {
		if info.type == .Regular && len(info.name) > len(".eml.zst") &&
		   info.name[len(info.name) - len(".eml.zst"):] == ".eml.zst" {
			count += 1
		}
	}
	return count
}

@(test)
test_ingest_maildir_commits_then_archives :: proc(t: ^testing.T) {
	root := fmt.tprintf("/tmp/mimail-ingest-test-%d", os.get_pid())
	raw_dir := fmt.tprintf("%s-raw", root)
	archive_root := fmt.tprintf("%s-archive", root)
	os.remove_all(root)
	os.remove_all(raw_dir)
	os.remove_all(archive_root)
	defer os.remove_all(root)
	defer os.remove_all(raw_dir)
	defer os.remove_all(archive_root)

	_ = os.make_directory_all(fmt.tprintf("%s/new", root))
	_ = os.make_directory_all(fmt.tprintf("%s/cur", root))

	first := "From: Bilal <bilal@uptime.dev>\r\n" +
		"To: Milo <milo@northstar.dev>\r\n" +
		"Subject: Deploy failed\r\n" +
		"Content-Type: text/plain; charset=utf-8\r\n" +
		"\r\n" +
		"The production deploy failed three times.\r\n"
	second := "From: Sarah <sarah@northstar.dev>\r\n" +
		"To: Milo <milo@northstar.dev>\r\n" +
		"Subject: Lunch?\r\n" +
		"Content-Type: text/plain; charset=utf-8\r\n" +
		"\r\n" +
		"Are you free for lunch today?\r\n"
	first_path := fmt.tprintf("%s/new/deploy.eml", root)
	second_path := fmt.tprintf("%s/cur/lunch.eml", root)
	if !testing.expectf(t, os.write_entire_file(first_path, first) == nil, "write deploy") do return
	if !testing.expectf(t, os.write_entire_file(second_path, second) == nil, "write lunch") do return

	st, err := store.store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store: %s", err) do return
	defer store.store_close(&st)
	account, aerr := store.store_insert_account(&st, store.Account_Input{
		address = "milo@northstar.dev",
		display_name = "Milo",
		inbox_path = root,
		archive_path = archive_root,
	})
	if !testing.expectf(t, len(aerr) == 0, "account: %s", aerr) do return

	testing.expect_value(t, store.store_upsert_rule(&st, store.Rule_Row{
		id = "deploy", name = "Deploy alerts", engine = "program", trigger = "ingest",
		authority = "hard",
		source = `const m = input;
if (m.from.domain === "uptime.dev") {
  await mail.label(m.id, ["ops"]);
  return { priority: "high", reason: "Deploy alert", notify: true };
}
return null;`,
		sort_order = 10, author = "user", enabled = true,
	}), "")

	opts := Ingest_Options{
		maildir_root = root,
		raw_dir = raw_dir,
		archive_root = archive_root,
		archive_max_bytes = 250 * 1024 * 1024 * 1024,
		archive_min_free_bytes = 0,
	}
	stats, warnings := ingest_maildir(&st, account, opts)
	testing.expect_value(t, warnings, "")
	testing.expect_value(t, stats.listed, 2)
	testing.expect_value(t, stats.inserted, 2)
	testing.expect_value(t, stats.duplicates, 0)
	testing.expect_value(t, stats.archived, 2)
	testing.expect_value(t, stats.rules_run, 2)
	testing.expect_value(t, stats.rules_matched, 1)
	testing.expect_value(t, stats.notifications, 1)
	testing.expect_value(t, stats.failed, 0)

	// Commit-then-archive removes the inbox originals and leaves compressed
	// originals plus raw local copies.
	testing.expect(t, !os.exists(first_path))
	testing.expect(t, !os.exists(second_path))
	testing.expect_value(t, archive_entry_count(archive_root), 2)
	raw_entries, raw_err := os.read_all_directory_by_path(raw_dir, context.temp_allocator)
	if testing.expectf(t, raw_err == nil, "reading raw dir: %v", raw_err) {
		testing.expect_value(t, len(raw_entries), 2)
		os.file_info_slice_delete(raw_entries, context.temp_allocator)
	}

	inbox, ierr := store.store_inbox(&st, account, 10)
	defer store.message_rows_destroy(&inbox)
	if !testing.expectf(t, len(ierr) == 0, "inbox: %s", ierr) do return
	testing.expect_value(t, len(inbox), 2)

	found, serr := store.store_search(&st, "deploy", 10)
	defer store.message_rows_destroy(&found)
	if !testing.expectf(t, len(serr) == 0, "search: %s", serr) do return
	testing.expect_value(t, len(found), 1)
	testing.expect_value(t, found[0].subject, "Deploy failed")
	testing.expect(t, len(found[0].body_text) > 0)

	had_label, _ := store.store_message_has_label(&st, found[0].id, "ops")
	testing.expect(t, had_label)
	priority, psource, preason, pfound, _ := store.store_get_priority(&st, found[0].id)
	defer {
		delete(priority)
		delete(psource)
		delete(preason)
	}
	testing.expect(t, pfound)
	testing.expect_value(t, priority, "high")
	testing.expect_value(t, psource, "script")

	// Re-deliver the same bytes. The ledger must collapse them, and MiMail
	// should clear the duplicate inbox files without re-archiving.
	_ = os.write_entire_file(first_path, first)
	_ = os.write_entire_file(second_path, second)
	again, again_warnings := ingest_maildir(&st, account, opts)
	testing.expect_value(t, again_warnings, "")
	testing.expect_value(t, again.listed, 2)
	testing.expect_value(t, again.inserted, 0)
	testing.expect_value(t, again.duplicates, 2)
	testing.expect_value(t, again.failed, 0)
	testing.expect(t, !os.exists(first_path))
	testing.expect(t, !os.exists(second_path))

	// A one-byte cap forces the storage policy to prune both archive files.
	opts.archive_max_bytes = 1
	pruned, prune_warnings := ingest_maildir(&st, account, opts)
	testing.expect_value(t, prune_warnings, "")
	testing.expect_value(t, pruned.listed, 0)
	testing.expect_value(t, pruned.pruned, 2)
	testing.expect_value(t, archive_entry_count(archive_root), 0)
}

// Cc and the threading headers are read by rules, the agent, the mail host
// and reply composition, so they have to survive ingest into the store.
@(test)
test_ingest_stores_cc_and_threading_headers :: proc(t: ^testing.T) {
	root := fmt.tprintf("/tmp/mimail-ingest-headers-%d", os.get_pid())
	raw_dir := fmt.tprintf("%s-raw", root)
	archive_root := fmt.tprintf("%s-archive", root)
	os.remove_all(root)
	os.remove_all(raw_dir)
	os.remove_all(archive_root)
	defer os.remove_all(root)
	defer os.remove_all(raw_dir)
	defer os.remove_all(archive_root)
	_ = os.make_directory_all(fmt.tprintf("%s/new", root))
	_ = os.make_directory_all(fmt.tprintf("%s/cur", root))

	raw := "From: Bilal <bilal@uptime.dev>\r\n" +
		"To: Milo <milo@northstar.dev>\r\n" +
		"Cc: Sam <sam@uptime.dev>\r\n" +
		"Subject: Re: Deploy failed\r\n" +
		"Message-ID: <child@uptime.dev>\r\n" +
		"In-Reply-To: <parent@uptime.dev>\r\n" +
		"References: <root@uptime.dev> <parent@uptime.dev>\r\n" +
		"Content-Type: text/plain; charset=utf-8\r\n" +
		"\r\n" +
		"Rolling back now.\r\n"
	if !testing.expectf(t, os.write_entire_file(fmt.tprintf("%s/new/reply.eml", root), raw) == nil, "write message") do return

	st, err := store.store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store: %s", err) do return
	defer store.store_close(&st)
	account, aerr := store.store_insert_account(&st, store.Account_Input{
		address = "milo@northstar.dev", display_name = "Milo",
		inbox_path = root, archive_path = archive_root,
	})
	if !testing.expectf(t, len(aerr) == 0, "account: %s", aerr) do return

	stats, warnings := ingest_maildir(&st, account, Ingest_Options{
		maildir_root = root, raw_dir = raw_dir, archive_root = archive_root,
	})
	defer delete(warnings)
	if !testing.expect_value(t, stats.inserted, 1) do return

	inbox, ierr := store.store_inbox(&st, account, 10)
	defer store.message_rows_destroy(&inbox)
	if !testing.expectf(t, len(ierr) == 0, "inbox: %s", ierr) do return
	if !testing.expect_value(t, len(inbox), 1) do return

	detail, found, derr := store.store_get_message(&st, inbox[0].id)
	defer store.message_detail_destroy(&detail)
	if !testing.expectf(t, len(derr) == 0, "message: %s", derr) do return
	if !testing.expect(t, found) do return
	testing.expect(t, strings.contains(detail.cc_json, `"address":"sam@uptime.dev"`))
	testing.expect_value(t, detail.message_id, "<child@uptime.dev>")
	testing.expect_value(t, detail.in_reply_to, "<parent@uptime.dev>")
	testing.expect_value(t, detail.references, "<root@uptime.dev> <parent@uptime.dev>")
}

@(test)
test_ingest_extracts_attachment_blob :: proc(t: ^testing.T) {
	root := fmt.tprintf("/tmp/mimail-ingest-attach-%d", os.get_pid())
	raw_dir := fmt.tprintf("%s-raw", root)
	attachment_dir := fmt.tprintf("%s-attachments", root)
	archive_root := fmt.tprintf("%s-archive", root)
	os.remove_all(root)
	os.remove_all(raw_dir)
	os.remove_all(attachment_dir)
	os.remove_all(archive_root)
	defer os.remove_all(root)
	defer os.remove_all(raw_dir)
	defer os.remove_all(attachment_dir)
	defer os.remove_all(archive_root)
	_ = os.make_directory_all(fmt.tprintf("%s/new", root))
	_ = os.make_directory_all(fmt.tprintf("%s/cur", root))

	raw := "From: Sarah <sarah@northstar.dev>\r\n" +
		"To: Milo <milo@northstar.dev>\r\n" +
		"Subject: Files\r\n" +
		"Content-Type: multipart/mixed; boundary=\"m\"\r\n" +
		"\r\n" +
		"--m\r\n" +
		"Content-Type: text/plain; charset=utf-8\r\n" +
		"\r\n" +
		"see attached\r\n" +
		"--m\r\n" +
		"Content-Type: application/pdf; name=\"report.pdf\"\r\n" +
		"Content-Disposition: attachment; filename=\"report.pdf\"\r\n" +
		"Content-Transfer-Encoding: base64\r\n" +
		"\r\n" +
		"aGVsbG8=\r\n" +
		"--m--\r\n"
	if !testing.expectf(t, os.write_entire_file(fmt.tprintf("%s/new/files.eml", root), raw) == nil, "write message") do return

	st, err := store.store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store: %s", err) do return
	defer store.store_close(&st)
	account, aerr := store.store_insert_account(&st, store.Account_Input{
		address = "milo@northstar.dev", display_name = "Milo", inbox_path = root, archive_path = archive_root,
	})
	if !testing.expectf(t, len(aerr) == 0, "account: %s", aerr) do return

	stats, warnings := ingest_maildir(&st, account, Ingest_Options{
		maildir_root = root,
		raw_dir = raw_dir,
		attachment_dir = attachment_dir,
		archive_root = archive_root,
	})
	testing.expect_value(t, stats.inserted, 1)
	testing.expect_value(t, warnings, "")

	inbox, ierr := store.store_inbox(&st, account, 10)
	defer store.message_rows_destroy(&inbox)
	if !testing.expectf(t, len(ierr) == 0, "inbox: %s", ierr) do return
	if !testing.expect_value(t, len(inbox), 1) do return

	atts, atterr := store.store_list_attachments(&st, inbox[0].id)
	defer store.attachment_rows_destroy(&atts)
	if !testing.expectf(t, len(atterr) == 0, "attachments: %s", atterr) do return
	if testing.expect_value(t, len(atts), 1) {
		testing.expect_value(t, atts[0].filename, "report.pdf")
		testing.expect_value(t, atts[0].mime, "application/pdf")
		testing.expect_value(t, atts[0].size_bytes, 5)
		testing.expect(t, os.exists(atts[0].blob_path))
		blob, berr := os.read_entire_file_from_path(atts[0].blob_path, context.allocator)
		if testing.expect(t, berr == nil) {
			defer delete(blob)
			testing.expect_value(t, string(blob), "hello")
		}
	}
}
