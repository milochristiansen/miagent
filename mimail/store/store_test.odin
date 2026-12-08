package store

import "core:testing"

@(test)
test_store_roundtrip_and_search :: proc(t: ^testing.T) {
	s, err := store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store_open: %s", err) do return
	defer store_close(&s)

	account, aerr := store_insert_account(&s, Account_Input{
		address = "milo@northstar.dev",
		display_name = "Milo",
		domain = "northstar.dev",
		color = "#81a2be",
		inbox_path = "/tmp/mail/Inbox",
		archive_path = "/tmp/mail/archive",
	})
	if !testing.expectf(t, len(aerr) == 0, "insert account: %s", aerr) do return
	testing.expect(t, account > 0)

	thread, terr := store_insert_thread(&s, Thread_Input{
		account_id = account,
		subject_norm = "deploy failed",
		last_message_at = 1_800_000_000,
		message_count = 1,
		unread_count = 1,
	})
	if !testing.expectf(t, len(terr) == 0, "insert thread: %s", terr) do return

	input := Message_Input{
		account_id = account,
		thread_id = thread,
		raw_sha256 = "aaaa",
		raw_path = "/tmp/mail/raw/aaaa.eml.zst",
		subject = "Deploy failed",
		from_json = `[{"name":"Bilal","address":"bilal@uptime.dev"}]`,
		to_json = `[{"name":"Milo","address":"milo@northstar.dev"}]`,
		received_at = 1_800_000_000,
		snippet = "The production deploy failed three times.",
		body_text = "The production deploy failed three times. Roll back and check the proxy.",
		from_text = "Bilal bilal@uptime.dev",
		to_text_ = "Milo milo@northstar.dev",
	}
	first, inserted, merr := store_insert_message(&s, input)
	if !testing.expectf(t, len(merr) == 0, "insert message: %s", merr) do return
	testing.expect(t, inserted)
	testing.expect(t, first > 0)

	// The same raw hash is the duplicate-delivery invariant.
	again, inserted_again, derr := store_insert_message(&s, input)
	if !testing.expectf(t, len(derr) == 0, "duplicate insert: %s", derr) do return
	testing.expect(t, !inserted_again)
	testing.expect_value(t, again, first)

	inbox, ierr := store_inbox(&s, account, 10)
	defer message_rows_destroy(&inbox)
	if !testing.expectf(t, len(ierr) == 0, "inbox: %s", ierr) do return
	if !testing.expect_value(t, len(inbox), 1) do return
	testing.expect_value(t, inbox[0].id, first)
	testing.expect_value(t, inbox[0].subject, "Deploy failed")
	testing.expect(t, !inbox[0].is_read)

	found, serr := store_search(&s, "proxy", 10)
	defer message_rows_destroy(&found)
	if !testing.expectf(t, len(serr) == 0, "search: %s", serr) do return
	testing.expect_value(t, len(found), 1)
	testing.expect_value(t, found[0].id, first)
}
