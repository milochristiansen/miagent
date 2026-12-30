package store

import "core:fmt"
import "core:os"
import "core:testing"

@(test)
test_store_roundtrip_and_search :: proc(t: ^testing.T) {
	s, err := store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store_open: %s", err) do return
	defer store_close(&s)

	account, aerr := store_insert_account(&s, Account_Input{
		address = "milo@northstar.dev",
		display_name = "Milo",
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

@(test)
test_mail_host_store_operations :: proc(t: ^testing.T) {
	s, err := store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store_open: %s", err) do return
	defer store_close(&s)

	account, _ := store_insert_account(&s, Account_Input{
		address = "milo@northstar.dev", display_name = "Milo", inbox_path = "/tmp/Inbox", archive_path = "/tmp/archive",
	})
	thread, _ := store_insert_thread(&s, Thread_Input{
		account_id = account, subject_norm = "deploy failed", last_message_at = 10,
		message_count = 1, unread_count = 1,
	})
	message, _, _ := store_insert_message(&s, Message_Input{
		account_id = account, thread_id = thread, raw_sha256 = "host-1",
		raw_path = "/tmp/raw-1", subject = "Deploy failed",
		from_json = `[{"name":"Bilal","address":"bilal@uptime.dev"}]`,
		to_json = `[{"name":"Milo","address":"milo@northstar.dev"}]`,
		received_at = 10, snippet = "deploy", body_text = "deploy failed",
		from_text = "Bilal", to_text_ = "Milo",
	})

	detail, found, derr := store_get_message(&s, message)
	if !testing.expectf(t, len(derr) == 0 && found, "message detail: %s", derr) do return
	defer message_detail_destroy(&detail)
	testing.expect_value(t, detail.subject, "Deploy failed")

	thread_rows, terr := store_thread_messages(&s, thread)
	defer message_details_destroy(thread_rows)
	testing.expect_value(t, terr, "")
	testing.expect_value(t, len(thread_rows), 1)

	testing.expect_value(t, store_apply_label(&s, message, "oss"), "")
	labels, lerr := store_list_labels(&s)
	defer {
		for &label in labels do delete(label)
		delete(labels)
	}
	testing.expect_value(t, lerr, "")
	testing.expect_value(t, len(labels), 1)
	testing.expect_value(t, labels[0], "oss")

	testing.expect_value(t, store_set_priority(&s, message, "low", "script", "GitHub notification"), "")
	priority, source, reason, pfound, perr := store_get_priority(&s, message)
	defer {
		delete(priority)
		delete(source)
		delete(reason)
	}
	testing.expect_value(t, perr, "")
	testing.expect(t, pfound)
	testing.expect_value(t, priority, "low")
	testing.expect_value(t, source, "script")
	testing.expect_value(t, reason, "GitHub notification")

	inbox2, ierr2 := store_inbox(&s, account, 10)
	defer message_rows_destroy(&inbox2)
	testing.expect_value(t, ierr2, "")
	if testing.expect_value(t, len(inbox2), 1) {
		testing.expect_value(t, inbox2[0].priority, "low")
		testing.expect_value(t, inbox2[0].priority_source, "script")
		testing.expect_value(t, inbox2[0].priority_reason, "GitHub notification")
	}

	testing.expect_value(t, store_set_archived(&s, message, true), "")
	testing.expect_value(t, store_set_read(&s, message, true), "")
	testing.expect_value(t, store_set_trashed(&s, message, false), "")
	detail2, _, _ := store_get_message(&s, message)
	defer message_detail_destroy(&detail2)
	testing.expect(t, detail2.is_archived)
	testing.expect(t, detail2.is_read)
	testing.expect(t, !detail2.is_trashed)

	testing.expect_value(t, store_upsert_rule(&s, Rule_Row{
		id = "gh", name = "GitHub", engine = "program", trigger = "ingest",
		authority = "floor", source = "return null;", sort_order = 10, author = "user",
		enabled = true,
	}), "")
	rules, rerr := store_list_ingest_rules(&s)
	defer rule_rows_destroy(&rules)
	testing.expect_value(t, rerr, "")
	testing.expect_value(t, len(rules), 1)
	testing.expect_value(t, rules[0].id, "gh")
	testing.expect_value(t, store_set_rule_enabled(&s, "gh", false), "")
	rules2, _ := store_list_ingest_rules(&s)
	defer rule_rows_destroy(&rules2)
	testing.expect_value(t, len(rules2), 0)

	event_id, eerr := store_record_agent_event(&s, Agent_Event_Input{
		kind = "code_run", rule_id = "gh", run_id = "run-1", source = "return null;",
		trigger = "ingest", result_json = `{"ok":true}`,
	})
	testing.expect_value(t, eerr, "")
	testing.expect(t, event_id > 0)
}

@(test)
test_rule_version_history_and_restore :: proc(t: ^testing.T) {
	s, err := store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store: %s", err) do return
	defer store_close(&s)

	first := Rule_Row{
		id = "v", name = "Versioned", engine = "program", trigger = "ingest",
		authority = "floor", source = `return null;`, sort_order = 10,
		author = "user", enabled = true, version = 1,
	}
	testing.expect_value(t, store_upsert_rule(&s, first), "")
	first.source = `return { priority: "high" };`
	testing.expect_value(t, store_upsert_rule(&s, first), "")

	versions, verr := store_list_rule_versions(&s, "v")
	defer rule_version_rows_destroy(&versions)
	testing.expect_value(t, verr, "")
	if !testing.expect_value(t, len(versions), 1) do return
	testing.expect_value(t, versions[0].version, 1)
	testing.expect_value(t, versions[0].source, `return null;`)

	testing.expect_value(t, store_restore_rule_version(&s, "v", 1), "")
	current, found, _ := store_get_rule_by_id(&s, "v")
	defer rule_row_destroy(&current)
	testing.expect(t, found)
	testing.expect_value(t, current.source, `return null;`)
	testing.expect_value(t, current.version, 3)

	versions2, _ := store_list_rule_versions(&s, "v")
	defer rule_version_rows_destroy(&versions2)
	testing.expect_value(t, len(versions2), 2)
}

@(test)
test_agent_sessions_and_drafts :: proc(t: ^testing.T) {
	s, err := store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store: %s", err) do return
	defer store_close(&s)
	account, _ := store_insert_account(&s, Account_Input{
		address = "milo@northstar.dev", display_name = "Milo", inbox_path = "/tmp/Inbox", archive_path = "/tmp/archive",
	})
	session, serr := store_create_agent_session(&s, "First", "fake")
	testing.expect_value(t, serr, "")
	testing.expect(t, session > 0)
	testing.expect_value(t, store_rename_agent_session(&s, session, "Renamed"), "")
	sessions, lerr := store_list_agent_sessions(&s, 5)
	defer agent_session_rows_destroy(&sessions)
	testing.expect_value(t, lerr, "")
	if testing.expect_value(t, len(sessions), 1) do testing.expect_value(t, sessions[0].title, "Renamed")

	draft_id, derr := store_create_draft(&s, account, 0, "Subject", "Body", "agent")
	testing.expect_value(t, derr, "")
	row, found, gerr := store_get_draft(&s, draft_id)
	defer draft_row_destroy(&row)
	testing.expect_value(t, gerr, "")
	testing.expect(t, found)
	testing.expect_value(t, row.body_text, "Body")
	testing.expect_value(t, store_update_draft(&s, draft_id, "Updated"), "")
	row2, _, _ := store_get_draft(&s, draft_id)
	defer draft_row_destroy(&row2)
	testing.expect_value(t, row2.body_text, "Updated")
}

@(test)
test_account_upsert_keeps_source_fields :: proc(t: ^testing.T) {
	s, err := store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store_open: %s", err) do return
	defer store_close(&s)

	input := Account_Input{
		address = "test@rsnotifier.com",
		display_name = "Test",
		source = "ssh",
		ssh_host = "ssh.rsnotifier.com",
		ssh_user = "mimail",
		inbox_path = "/srv/mail/test",
		archive_path = "/srv/mail-archive/test",
		scan_new = true,
		scan_cur = false,
		archive_max_bytes = 1234,
		archive_min_free_bytes = 567,
	}
	id, uerr := store_upsert_account(&s, input)
	if !testing.expectf(t, len(uerr) == 0, "upsert: %s", uerr) do return
	row, found, gerr := store_get_account(&s, id)
	defer account_row_destroy(&row)
	if !testing.expectf(t, len(gerr) == 0 && found, "get account: %s", gerr) do return
	testing.expect_value(t, row.source, "ssh")
	testing.expect_value(t, row.ssh_host, "ssh.rsnotifier.com")
	testing.expect_value(t, row.ssh_user, "mimail")
	testing.expect(t, row.scan_new)
	testing.expect(t, !row.scan_cur)
	testing.expect_value(t, row.archive_max_bytes, i64(1234))
	testing.expect_value(t, row.archive_min_free_bytes, i64(567))

	input.display_name = "Test Inbox"
	again, aerr := store_upsert_account(&s, input)
	testing.expect_value(t, aerr, "")
	testing.expect_value(t, again, id)
}

@(test)
test_label_filter_returns_inbox_messages :: proc(t: ^testing.T) {
	s, err := store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store_open: %s", err) do return
	defer store_close(&s)
	account, _ := store_insert_account(&s, Account_Input{
		address = "label@example.test", display_name = "Label", inbox_path = "/tmp/in", archive_path = "/tmp/arc",
	})
	thread, _ := store_insert_thread(&s, Thread_Input{
		account_id = account, subject_norm = "filter me", last_message_at = 10,
		message_count = 1, unread_count = 1,
	})
	msg, _, _ := store_insert_message(&s, Message_Input{
		account_id = account, thread_id = thread, raw_sha256 = "label-sha", raw_path = "/tmp/raw",
		subject = "Filter me", from_json = `[{"name":"A","address":"a@example.test"}]`,
		to_json = `[{"name":"B","address":"b@example.test"}]`, received_at = 10,
		snippet = "body", body_text = "body", from_text = "A a@example.test", to_text_ = "B b@example.test",
	})
	testing.expect_value(t, store_apply_label(&s, msg, "ops"), "")
	rows, lerr := store_messages_for_label(&s, account, "ops", 10)
	defer message_rows_destroy(&rows)
	testing.expect_value(t, lerr, "")
	if !testing.expect_value(t, len(rows), 1) do return
	testing.expect_value(t, rows[0].id, msg)
	testing.expect_value(t, store_remove_label(&s, msg, "ops"), "")
	rows2, _ := store_messages_for_label(&s, account, "ops", 10)
	defer message_rows_destroy(&rows2)
	testing.expect_value(t, len(rows2), 0)
}

@(test)
test_search_quotes_fts_syntax :: proc(t: ^testing.T) {
	s, err := store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store_open: %s", err) do return
	defer store_close(&s)
	account, _ := store_insert_account(&s, Account_Input{
		address = "search@example.test", display_name = "Search", inbox_path = "/tmp/in", archive_path = "/tmp/arc",
	})
	thread, _ := store_insert_thread(&s, Thread_Input{
		account_id = account, subject_norm = "hyphen", last_message_at = 10,
		message_count = 1, unread_count = 0,
	})
	_, _, _ = store_insert_message(&s, Message_Input{
		account_id = account, thread_id = thread, raw_sha256 = "search-sha", raw_path = "/tmp/raw",
		subject = "Purple-mailbox test", from_json = `[{"name":"A","address":"a@example.test"}]`,
		to_json = `[]`, received_at = 10, snippet = "purple-mailbox", body_text = "magic purple-mailbox",
		from_text = "A", to_text_ = "B",
	})
	rows, serr := store_search(&s, "purple-mailbox", 10)
	defer message_rows_destroy(&rows)
	testing.expect_value(t, serr, "")
	testing.expect_value(t, len(rows), 1)
	quoted, qerr := store_search(&s, `"purple-mailbox"`, 10)
	defer message_rows_destroy(&quoted)
	testing.expect_value(t, qerr, "")
	testing.expect_value(t, len(quoted), 1)
}

@(test)
test_attachment_rows_roundtrip :: proc(t: ^testing.T) {
	s, err := store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store_open: %s", err) do return
	defer store_close(&s)
	account, _ := store_insert_account(&s, Account_Input{
		address = "milo@northstar.dev", display_name = "Milo", inbox_path = "/tmp/Inbox", archive_path = "/tmp/archive",
	})
	thread, _ := store_insert_thread(&s, Thread_Input{
		account_id = account, subject_norm = "files", last_message_at = 1, message_count = 1, unread_count = 0,
	})
	message, inserted, merr := store_insert_message(&s, Message_Input{
		account_id = account, thread_id = thread, raw_sha256 = "attach-1", raw_path = "/tmp/raw",
		subject = "Files", from_json = "[]", to_json = "[]", received_at = 1, snippet = "",
		body_text = "see attached", has_attachments = true, from_text = "", to_text_ = "",
	})
	if !testing.expectf(t, len(merr) == 0 && inserted, "message: %s", merr) do return
	id, aerr := store_insert_attachment(&s, Attachment_Input{
		message_id = message, sha256 = "abc", filename = "report.pdf", mime = "application/pdf",
		size_bytes = 5, blob_path = "/tmp/attachments/abc", content_id = "<pixel@example>",
	})
	if !testing.expectf(t, len(aerr) == 0, "insert attachment: %s", aerr) do return
	testing.expect(t, id > 0)
	rows, lerr := store_list_attachments(&s, message)
	defer attachment_rows_destroy(&rows)
	if !testing.expectf(t, len(lerr) == 0, "list attachments: %s", lerr) do return
	if testing.expect_value(t, len(rows), 1) {
		testing.expect_value(t, rows[0].filename, "report.pdf")
		testing.expect_value(t, rows[0].mime, "application/pdf")
		testing.expect_value(t, rows[0].size_bytes, 5)
		testing.expect_value(t, rows[0].blob_path, "/tmp/attachments/abc")
		testing.expect_value(t, rows[0].content_id, "<pixel@example>")
	}
}

@(test)
test_unified_inbox_spans_accounts :: proc(t: ^testing.T) {
	s, err := store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store_open: %s", err) do return
	defer store_close(&s)
	for address, i in ([]string{"one@example.com", "two@example.com"}) {
		account, _ := store_insert_account(&s, Account_Input{
			address = address, display_name = address, inbox_path = "/tmp/Inbox", archive_path = "/tmp/archive",
		})
		thread, _ := store_insert_thread(&s, Thread_Input{
			account_id = account, subject_norm = "hello", last_message_at = i64(i + 1),
			message_count = 1, unread_count = 0,
		})
		_, _, _ = store_insert_message(&s, Message_Input{
			account_id = account, thread_id = thread, raw_sha256 = fmt.tprintf("raw-%d", i),
			raw_path = "/tmp/raw", subject = "Hello", from_json = "[]", to_json = "[]",
			received_at = i64(i + 1), snippet = "", body_text = "body",
			from_text = "", to_text_ = "",
		})
	}
	rows, ierr := store_inbox(&s, 0, 10)
	defer message_rows_destroy(&rows)
	if !testing.expectf(t, len(ierr) == 0, "inbox: %s", ierr) do return
	if testing.expect_value(t, len(rows), 2) {
		testing.expect(t, rows[0].account_id != rows[1].account_id)
	}
}

@(test)
test_draft_list_status_and_delete :: proc(t: ^testing.T) {
	s, err := store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store_open: %s", err) do return
	defer store_close(&s)
	account, _ := store_insert_account(&s, Account_Input{
		address = "milo@example.com", display_name = "Milo", inbox_path = "/tmp/Inbox", archive_path = "/tmp/archive",
	})
	id, derr := store_create_draft(&s, account, 0, "Hello", "Body", "agent")
	if !testing.expectf(t, len(derr) == 0, "create draft: %s", derr) do return
	rows, lerr := store_list_drafts(&s)
	defer draft_rows_destroy(&rows)
	if !testing.expectf(t, len(lerr) == 0, "list drafts: %s", lerr) do return
	if testing.expect_value(t, len(rows), 1) {
		testing.expect_value(t, rows[0].id, id)
		testing.expect_value(t, rows[0].subject, "Hello")
	}
	testing.expect_value(t, store_set_draft_status(&s, id, "sent"), "")
	after, aerr := store_list_drafts(&s)
	defer draft_rows_destroy(&after)
	testing.expect_value(t, aerr, "")
	testing.expect_value(t, len(after), 0)
	testing.expect_value(t, store_delete_draft(&s, id), "")
}

// A message the classifier has not reached yet still belongs in the brief:
// it is unread mail in the inbox, not quietly dropped.
@(test)
test_brief_items_include_undecided_mail :: proc(t: ^testing.T) {
	s, err := store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store_open: %s", err) do return
	defer store_close(&s)
	account, _ := store_insert_account(&s, Account_Input{
		address = "milo@example.com", display_name = "Milo", inbox_path = "/tmp/Inbox", archive_path = "/tmp/archive",
	})
	thread, _ := store_insert_thread(&s, Thread_Input{
		account_id = account, subject_norm = "brief", last_message_at = 200,
		message_count = 3, unread_count = 3,
	})
	inputs := [?]Message_Input{
		{account_id = account, thread_id = thread, raw_sha256 = "b-undecided", raw_path = "/tmp/r1",
		 subject = "Undecided", from_json = "[]", to_json = "[]", received_at = 100},
		{account_id = account, thread_id = thread, raw_sha256 = "b-noise", raw_path = "/tmp/r2",
		 subject = "Noise", from_json = "[]", to_json = "[]", received_at = 150},
		{account_id = account, thread_id = thread, raw_sha256 = "b-urgent", raw_path = "/tmp/r3",
		 subject = "Urgent", from_json = "[]", to_json = "[]", received_at = 200},
	}
	ids: [len(inputs)]i64
	for inp, i in inputs {
		id, _, merr := store_insert_message(&s, inp)
		if !testing.expectf(t, len(merr) == 0, "insert message: %s", merr) do return
		ids[i] = id
	}
	if !testing.expect_value(t, store_set_model_decision(&s, ids[1], "noise", "marketing",
		false, "Ad", "Marketing", "clef", 0.9), "") {
		return
	}
	if !testing.expect_value(t, store_set_model_decision(&s, ids[2], "urgent", "ops",
		true, "Outage", "Production down", "clef", 0.9), "") {
		return
	}

	items, ierr := store_brief_items(&s, account, 50, 250)
	defer brief_items_destroy(&items)
	if !testing.expectf(t, len(ierr) == 0, "brief items: %s", ierr) do return
	if !testing.expect_value(t, len(items), 2) do return
	testing.expect_value(t, items[0].subject, "Undecided")
	testing.expect_value(t, items[0].priority, "")
	testing.expect_value(t, items[1].subject, "Urgent")
	testing.expect_value(t, items[1].priority, "urgent")
}

// A database created before V8 keeps its old columns until store_open drops
// them; the migration is guarded so it is a no-op on later opens.
@(test)
test_open_drops_dead_columns_once :: proc(t: ^testing.T) {
	path := fmt.tprintf("/tmp/mimail-migrate-%d.db", os.get_pid())
	os.remove_all(path)
	defer os.remove_all(path)

	// Build a V1-shaped database by hand, then open it through the store.
	legacy, oerr := db_open(path)
	if !testing.expectf(t, len(oerr) == 0, "db_open: %s", oerr) do return
	if e := db_exec(legacy, SCHEMA_V1); len(e) > 0 do return
	if e := db_exec(legacy, `ALTER TABLE accounts ADD COLUMN last_sync_at INTEGER`); len(e) > 0 do return
	if e := db_exec(legacy, `ALTER TABLE messages ADD COLUMN is_starred INTEGER NOT NULL DEFAULT 0`); len(e) > 0 do return
	if e := db_exec(legacy, `INSERT INTO accounts(address, display_name, source, inbox_path, archive_path, archive_max_bytes, archive_min_free_bytes) VALUES('a@example.test', 'A', 'local', '/in', '/arch', 1, 1)`); len(e) > 0 do return
	db_close(&legacy)

	st, err := store_open(path)
	if !testing.expectf(t, len(err) == 0, "store_open: %s", err) do return
	// Opening twice must not fail once the columns are gone.
	store_close(&st)
	st, err = store_open(path)
	if !testing.expectf(t, len(err) == 0, "reopen: %s", err) do return
	defer store_close(&st)

	version_stmt, version_err := stmt_prepare(st.db, `PRAGMA user_version`)
	testing.expect_value(t, version_err, "")
	defer stmt_finalize(&version_stmt)
	testing.expect_value(t, stmt_step(version_stmt), SQLITE_ROW)
	testing.expect_value(t, stmt_column_i64(version_stmt, 0), i64(SCHEMA_VERSION))

	exists, cerr := column_exists(&st, "accounts", "last_sync_at")
	testing.expect_value(t, cerr, "")
	testing.expect(t, !exists)
	exists, _ = column_exists(&st, "messages", "is_starred")
	testing.expect(t, !exists)

	accounts, aerr := store_list_accounts(&st)
	defer account_rows_destroy(accounts)
	testing.expect_value(t, aerr, "")
	if testing.expect_value(t, len(accounts), 1) {
		testing.expect_value(t, accounts[0].address, "a@example.test")
	}
}
