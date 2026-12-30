package main

import "core:os"
import "core:strings"
import "core:testing"
import store "./store"

@(test)
test_extract_agent_rule_result :: proc(t: ^testing.T) {
	calls := `[
	  {"name":"mail.saveProgram","args":"[\"Alert rule\",\"return null;\",\"ingest\"]",
	   "result":"{\"ok\":true,\"id\":\"agent-alert-rule\",\"enabled\":false}"}
	]`
	r := extract_agent_result(calls)
	defer agent_result_clear(&r)
	testing.expect_value(t, r.kind, "rule")
	testing.expect_value(t, r.id, "agent-alert-rule")
	testing.expect_value(t, r.name, "Alert rule")
}

@(test)
test_extract_agent_policy_result :: proc(t: ^testing.T) {
	calls := `[
	  {"name":"mail.saveModelPolicy","args":"[\"Vendor mail\",\"Treat vendor invoices as high priority\"]",
	   "result":"{\"ok\":true,\"id\":\"policy-vendor-mail\"}"}
	]`
	r := extract_agent_result(calls)
	defer agent_result_clear(&r)
	testing.expect_value(t, r.kind, "policy")
	testing.expect_value(t, r.id, "policy-vendor-mail")
}

@(test)
test_extract_agent_test_result :: proc(t: ^testing.T) {
	calls := `[
	  {"name":"mail.runRuleTests","args":"[\"agent-alert-rule\",20]",
	   "result":"{\"summary\":\"matched 3 of 20\",\"matched\":3,\"errors\":0}"}
	]`
	r := extract_agent_result(calls)
	defer agent_result_clear(&r)
	testing.expect_value(t, r.kind, "test")
	testing.expect_value(t, r.note, "matched 3 of 20")
}

@(test)
test_extract_agent_sources :: proc(t: ^testing.T) {
	calls := `[
	  {"name":"mail.getMessage","args":"[42]",
	   "result":"{\"id\":42,\"subject\":\"Invoice due\"}"},
	  {"name":"mail.search","args":"[\"vendor\"]",
	   "result":"[{\"id\":42,\"subject\":\"Invoice due\"},{\"id\":43,\"subject\":\"Receipt\"}]"}
	]`
	sources := extract_agent_sources(calls)
	defer agent_sources_clear(&sources)
	testing.expect_value(t, len(sources), 2)
	testing.expect_value(t, sources[0].id, i64(42))
	testing.expect_value(t, sources[0].subject, "Invoice due")
	testing.expect_value(t, sources[1].id, i64(43))
}

@(test)
test_compose_recipients_json :: proc(t: ^testing.T) {
	testing.expect_value(t, has_display_addresses(`not-an-address`), false)
	testing.expect_value(t, has_display_addresses(`milo@northstar.dev`), true)
}

has_display_addresses :: proc(input: string) -> bool {
	out, err := compose_recipients_json(input)
	defer delete(out)
	defer delete(err)
	return len(out) > 0
}

@(test)
test_rewrite_cid_images :: proc(t: ^testing.T) {
	path := "/tmp/mimail-cid-test.bin"
	defer os.remove(path)
	if !testing.expect(t, os.write_entire_file(path, "hello") == nil) do return
	atts := []store.Attachment_Row{{
		filename = "pixel.png", mime = "image/png", content_id = "<pixel@example>", blob_path = path,
	}}
	out := rewrite_cid_images(`<p><img src="cid:pixel@example" alt="pixel"></p>`, atts)
	defer delete(out)
	testing.expect(t, strings.contains(out, "data:image/png;base64,aGVsbG8="))
	testing.expect(t, !strings.contains(out, "cid:"))
}

@(test)
test_brief_debounce_window :: proc(t: ^testing.T) {
	a := Mimail_App{}
	brief_mark_dirty(&a, 100)
	testing.expect_value(t, a.brief_due_at, 400.0)
	brief_mark_dirty(&a, 200)
	testing.expect_value(t, a.brief_due_at, 500.0)
	brief_mark_dirty(&a, 1000)
	testing.expect_value(t, a.brief_due_at, 500.0)
}

// Compose never preselects a sender: the From address starts empty, a send
// without one is refused and queues nothing, and choosing one lets it through.
@(test)
test_compose_requires_an_explicit_sender :: proc(t: ^testing.T) {
	st, err := store.store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store: %s", err) do return
	defer store.store_close(&st)

	account, _ := store.store_insert_account(&st, store.Account_Input{
		address = "milo@example.com", display_name = "Milo", inbox_path = "/tmp/Inbox", archive_path = "/tmp/archive",
	})
	identity, ierr := store.store_ensure_identity(&st, account, "milo@example.com", "Milo")
	if !testing.expectf(t, len(ierr) == 0, "identity: %s", ierr) do return
	// A second identity proves the first is not selected automatically either.
	other, oerr := store.store_ensure_identity(&st, account, "sales@example.com", "Sales")
	if !testing.expectf(t, len(oerr) == 0, "second identity: %s", oerr) do return
	draft, derr := store.store_create_draft(&st, account, 0, "", "", "user")
	if !testing.expectf(t, len(derr) == 0, "draft: %s", derr) do return

	app := Mimail_App{}
	app.db = st
	app.store_ready = true
	app.account_id = account
	app.agent_draft_id = draft
	defer {
		store.identity_rows_destroy(&app.identities)
		delete(app.draft_note)
		delete(app.draft_created_by)
		delete(app.agent_note)
	}
	quick_buf_set(app.draft_to[:], "sarah@example.com")
	quick_buf_set(app.draft_subject_buf[:], "Invoice question")
	quick_buf_set(app.draft_body[:], "Could you resend the invoice?")

	load_identities(&app)
	testing.expect_value(t, len(app.identities), 2)
	testing.expect_value(t, app.draft_identity_id, i64(0))
	testing.expect_value(t, compose_identity_index(&app), -1)

	// A stale selection is dropped on reload instead of being sent from.
	app.draft_identity_id = 9999
	load_identities(&app)
	testing.expect_value(t, app.draft_identity_id, i64(0))
	testing.expect_value(t, compose_identity_index(&app), -1)

	// Sending with no address chosen is refused and nothing is queued.
	compose_send(&app)
	testing.expect(t, strings.contains(app.draft_note, "Choose an address to send from"))
	outbox, oerr2 := store.store_list_outbox(&st, 10)
	defer store.outbox_rows_destroy(&outbox)
	testing.expect_value(t, oerr2, "")
	testing.expect_value(t, len(outbox), 0)
	draft_row, dfound, gerr := store.store_get_draft(&st, draft)
	testing.expect_value(t, gerr, "")
	if testing.expect(t, dfound) {
		testing.expect_value(t, draft_row.status, "draft")
	}
	store.draft_row_destroy(&draft_row)

	// Choosing an address lets the send through, and it is recorded on the
	// outbox row.
	old_stub, had_stub := os.lookup_env("MIMAIL_SEND_STUB", context.allocator)
	defer {
		if had_stub {
			_ = os.set_env("MIMAIL_SEND_STUB", old_stub)
			delete(old_stub)
		} else {
			os.unset_env("MIMAIL_SEND_STUB")
		}
	}
	_ = os.set_env("MIMAIL_SEND_STUB", "ok")
	app.draft_identity_id = other
	compose_send(&app)

	sent, serr2 := store.store_list_outbox(&st, 10)
	defer store.outbox_rows_destroy(&sent)
	testing.expect_value(t, serr2, "")
	if !testing.expect_value(t, len(sent), 1) do return
	testing.expect_value(t, sent[0].status, "sent")
	testing.expect_value(t, sent[0].identity_address, "sales@example.com")
	testing.expect_value(t, sent[0].subject, "Invoice question")
	testing.expect(t, identity != other)
	testing.expect_value(t, app.draft_note, "Sent.")
}
