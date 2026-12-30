package ingest

import "core:testing"
import store "../store"

// Rows committed before the decoder fix keep the raw encoded-word in their
// derived columns; ingest never revisits them because sync_files says the
// message is archived. The repair decodes what the row still carries and
// rebuilds the index over the decoded text.
@(test)
test_repair_decodes_stored_header_and_reindexes :: proc(t: ^testing.T) {
	st, err := store.store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store_open: %s", err) do return
	defer store.store_close(&st)

	account, aerr := store.store_insert_account(&st, store.Account_Input{
		address = "milo@example.test",
		display_name = "Milo",
		inbox_path = "/tmp/inbox",
		archive_path = "/tmp/archive",
	})
	if !testing.expectf(t, len(aerr) == 0, "account: %s", aerr) do return

	encoded := "=?utf-8?Q?=F0=9F=A6=86=20Gate=20Guard=20Simulator=3A=20Gates=20Open=20in=20January?="
	thread, terr := store.store_upsert_thread(&st, account, encoded, 1_798_069_773, true)
	if !testing.expectf(t, len(terr) == 0, "thread: %s", terr) do return

	id, inserted, merr := store.store_insert_message(&st, store.Message_Input{
		account_id = account,
		thread_id = thread,
		raw_sha256 = "dup-1",
		raw_path = "",
		subject = encoded,
		from_json = `[{"name":"Forklift Crew","address":"crew@forklift.gg"}]`,
		to_json = `[{"name":"","address":"milo@example.test"}]`,
		cc_json = `[{"name":"","address":""}]`,
		received_at = 1_798_069_773,
		snippet = "View this email in your browser",
		body_text = "Gate Guard Simulator",
		from_text = "Forklift Crew <crew@forklift.gg>",
		to_text_ = "milo@example.test",
	})
	if !testing.expectf(t, len(merr) == 0 && inserted && id > 0, "insert message: %s", merr) do return

	done := store.store_set_model_decision(&st, id, "low", "marketing", false,
		encoded, "Clef: low", "clef", 0.58)
	testing.expect_value(t, done, "")

	// A rule notification that quoted the subject as its body, and an
	// attachment whose filename came through the same decoder.
	_, nerr := store.store_add_notification(&st, account, id, "rule-1", "Rule matched", encoded, 1_798_069_800)
	testing.expect_value(t, nerr, "")
	attach_id, aerr2 := store.store_insert_attachment(&st, store.Attachment_Input{
		message_id = id,
		sha256 = "att-1",
		filename = encoded,
		mime = "application/pdf",
		size_bytes = 3,
		blob_path = "/tmp/attachments/att-1",
	})
	if !testing.expectf(t, len(aerr2) == 0, "attachment: %s", aerr2) do return
	testing.expect(t, attach_id > 0)

	stats, rerr := repair_encoded_headers(&st)
	if !testing.expectf(t, len(rerr) == 0, "repair: %s", rerr) do return
	testing.expect_value(t, stats.messages, 1)
	// decisions.summary, notifications.body, attachments.filename
	testing.expect_value(t, stats.derived_texts, 3)
	testing.expect(t, stats.fts_rebuilt)

	detail, found, derr := store.store_get_message(&st, id)
	if !testing.expectf(t, len(derr) == 0 && found, "get message: %s", derr) do return
	defer store.message_detail_destroy(&detail)
	testing.expect_value(t, detail.subject, "\U0001F986 Gate Guard Simulator: Gates Open in January")

	// The thread key follows the decoded subject, so a later message on the
	// same subject joins the thread instead of starting a second one.
	info, ierr := store.store_thread_info(&st, detail.thread_id)
	defer store.thread_info_destroy(&info)
	if !testing.expectf(t, len(ierr) == 0, "thread info: %s", ierr) do return
	testing.expect_value(t, info.subject_norm, "\U0001F986 gate guard simulator: gates open in january")
	testing.expect_value(t, info.message_count, 1)

	// The classifier summary, rule-notification body and attachment filename
	// were derived from the same broken header and are repaired with it.
	items, berr := store.store_brief_items(&st, account, 0, 2_000_000_000)
	defer store.brief_items_destroy(&items)
	testing.expect_value(t, berr, "")
	if testing.expect_value(t, len(items), 1) {
		testing.expect_value(t, items[0].summary, "\U0001F986 Gate Guard Simulator: Gates Open in January")
	}
	notes, nlerr := store.store_list_unread_notifications(&st, 10)
	defer store.notification_rows_destroy(&notes)
	testing.expect_value(t, nlerr, "")
	if testing.expect_value(t, len(notes), 1) {
		testing.expect_value(t, notes[0].body, "\U0001F986 Gate Guard Simulator: Gates Open in January")
	}
	atts, alerr := store.store_list_attachments(&st, id)
	defer store.attachment_rows_destroy(&atts)
	testing.expect_value(t, alerr, "")
	if testing.expect_value(t, len(atts), 1) {
		testing.expect_value(t, atts[0].filename, "\U0001F986 Gate Guard Simulator: Gates Open in January")
	}

	// Search covers the decoded text and no longer indexes the encoded soup.
	decoded_hits, serr := store.store_search(&st, "Simulator", 10)
	defer store.message_rows_destroy(&decoded_hits)
	if !testing.expectf(t, len(serr) == 0, "search: %s", serr) do return
	if testing.expect_value(t, len(decoded_hits), 1) {
		testing.expect_value(t, decoded_hits[0].id, id)
	}
	encoded_hits, eerr := store.store_search(&st, "?Q?", 10)
	defer store.message_rows_destroy(&encoded_hits)
	if !testing.expectf(t, len(eerr) == 0, "encoded search: %s", eerr) do return
	testing.expect_value(t, len(encoded_hits), 0)

	// Running again is a no-op: nothing left to decode, no index rebuild.
	again, aerr3 := repair_encoded_headers(&st)
	if !testing.expectf(t, len(aerr3) == 0, "repair again: %s", aerr3) do return
	testing.expect_value(t, again.messages, 0)
	testing.expect_value(t, again.derived_texts, 0)
	testing.expect(t, !again.fts_rebuilt)
}

// A clean row must be untouched, and an untouched store must not trigger an
// index rebuild.
@(test)
test_repair_leaves_clean_rows_alone :: proc(t: ^testing.T) {
	st, err := store.store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store_open: %s", err) do return
	defer store.store_close(&st)

	account, _ := store.store_insert_account(&st, store.Account_Input{
		address = "milo@example.test", display_name = "Milo",
		inbox_path = "/tmp/inbox", archive_path = "/tmp/archive",
	})
	thread, _ := store.store_upsert_thread(&st, account, "Deploy failed", 10, true)
	_, _, _ = store.store_insert_message(&st, store.Message_Input{
		account_id = account, thread_id = thread, raw_sha256 = "clean-1",
		subject = "Deploy failed",
		from_json = `[{"name":"Bilal","address":"bilal@uptime.dev"}]`,
		to_json = `[{"name":"Milo","address":"milo@example.test"}]`,
		cc_json = `[{"name":"","address":""}]`,
		received_at = 10, snippet = "deploy", body_text = "deploy failed",
		from_text = "Bilal <bilal@uptime.dev>", to_text_ = "Milo <milo@example.test>",
	})

	stats, rerr := repair_encoded_headers(&st)
	if !testing.expectf(t, len(rerr) == 0, "repair: %s", rerr) do return
	testing.expect_value(t, stats.messages, 0)
	testing.expect_value(t, stats.derived_texts, 0)
	testing.expect(t, !stats.fts_rebuilt)

	hits, serr := store.store_search(&st, "deploy", 10)
	defer store.message_rows_destroy(&hits)
	if !testing.expectf(t, len(serr) == 0, "search: %s", serr) do return
	testing.expect_value(t, len(hits), 1)
}

// Decoding a subject can make two threads that were separate (one keyed by the
// encoded soup, one by the decoded subject) collide. The repair has to merge
// them rather than leave two threads with the same normalized subject.
@(test)
test_repair_merges_thread_collision :: proc(t: ^testing.T) {
	st, err := store.store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store_open: %s", err) do return
	defer store.store_close(&st)

	account, _ := store.store_insert_account(&st, store.Account_Input{
		address = "milo@example.test", display_name = "Milo",
		inbox_path = "/tmp/inbox", archive_path = "/tmp/archive",
	})
	decoded := "\U0001F986 Gate Guard Simulator"

	encoded_thread, _ := store.store_upsert_thread(&st, account,
		"=?utf-8?Q?=F0=9F=A6=86=20Gate=20Guard=20Simulator?=", 20, false)
	clean_thread, _ := store.store_upsert_thread(&st, account, decoded, 30, true)

	_, _, _ = store.store_insert_message(&st, store.Message_Input{
		account_id = account, thread_id = encoded_thread, raw_sha256 = "merge-1",
		subject = "=?utf-8?Q?=F0=9F=A6=86=20Gate=20Guard=20Simulator?=",
		from_json = `[{"name":"Forklift Crew","address":"crew@forklift.gg"}]`,
		to_json = `[{"name":"","address":"milo@example.test"}]`,
		cc_json = `[{"name":"","address":""}]`,
		received_at = 20, snippet = "s", body_text = "first",
	})
	_, _, _ = store.store_insert_message(&st, store.Message_Input{
		account_id = account, thread_id = clean_thread, raw_sha256 = "merge-2",
		subject = decoded,
		from_json = `[{"name":"Forklift Crew","address":"crew@forklift.gg"}]`,
		to_json = `[{"name":"","address":"milo@example.test"}]`,
		cc_json = `[{"name":"","address":""}]`,
		received_at = 30, snippet = "s", body_text = "second", is_read = true,
	})

	// A draft hanging off the thread that loses the merge has to be rehomed,
	// or deleting it would break the foreign key.
	draft, dferr := store.store_create_draft(&st, account, encoded_thread,
		"Re: Gate Guard Simulator", "draft body", "user")
	if !testing.expectf(t, len(dferr) == 0, "draft: %s", dferr) do return

	stats, rerr := repair_encoded_headers(&st)
	if !testing.expectf(t, len(rerr) == 0, "repair: %s", rerr) do return
	testing.expect_value(t, stats.messages, 1)

	drafts, dlr := store.store_list_drafts(&st)
	defer store.draft_rows_destroy(&drafts)
	testing.expect_value(t, dlr, "")
	if testing.expect_value(t, len(drafts), 1) {
		testing.expect_value(t, drafts[0].id, draft)
		testing.expect_value(t, drafts[0].thread_id, clean_thread)
	}

	// Only the pre-existing decoded thread survives, holding both messages.
	survivor, serr := store.store_thread_info(&st, clean_thread)
	defer store.thread_info_destroy(&survivor)
	if !testing.expectf(t, len(serr) == 0, "thread info: %s", serr) do return
	testing.expect(t, survivor.found)
	// Recounted from the messages, not summed from the two threads' counters.
	testing.expect_value(t, survivor.message_count, 2)
	testing.expect_value(t, survivor.unread_count, 1)

	gone, gerr := store.store_thread_info(&st, encoded_thread)
	defer store.thread_info_destroy(&gone)
	testing.expect_value(t, gerr, "")
	testing.expect(t, !gone.found)
	// Picks up the newer of the two messages.
	testing.expect_value(t, survivor.subject_norm, "\U0001F986 gate guard simulator")
}
