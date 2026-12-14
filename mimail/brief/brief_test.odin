package brief

import "core:strings"
import "core:testing"
import "core:time"
import harness "../../src/harness"
import store "../store"

Fake :: struct {
	prompt: string,
}

fake_complete :: proc(project_dir, model, system, prompt: string, max_tokens: int, user_data: rawptr) -> (string, string, harness.Usage) {
	_ = project_dir
	_ = model
	_ = system
	_ = max_tokens
	f := cast(^Fake)user_data
	f.prompt = strings.clone(prompt)
	return strings.clone("You have one urgent invoice and one deploy alert."), "", harness.Usage{}
}

@(test)
test_deterministic_and_model_brief :: proc(t: ^testing.T) {
	st, err := store.store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store: %s", err) do return
	defer store.store_close(&st)
	account, _ := store.store_insert_account(&st, store.Account_Input{
		address = "milo@northstar.dev", display_name = "Milo", domain = "northstar.dev",
		color = "#81a2be", inbox_path = "/tmp/Inbox", archive_path = "/tmp/archive",
	})
	thread, _ := store.store_insert_thread(&st, store.Thread_Input{
		account_id = account, subject_norm = "mix", last_message_at = 10,
		message_count = 2, unread_count = 2,
	})
	first, _, _ := store.store_insert_message(&st, store.Message_Input{
		account_id = account, thread_id = thread, raw_sha256 = "brief-1",
		raw_path = "/tmp/r1", subject = "Invoice overdue",
		from_json = `[{"name":"Billing","address":"billing@example.com"}]`,
		to_json = `[{"name":"Milo","address":"milo@northstar.dev"}]`,
		received_at = time.to_unix_seconds(time.now()) - 10, snippet = "invoice", body_text = "Pay the invoice.",
	})
	second, _, _ := store.store_insert_message(&st, store.Message_Input{
		account_id = account, thread_id = thread, raw_sha256 = "brief-2",
		raw_path = "/tmp/r2", subject = "Deploy failed",
		from_json = `[{"name":"Ops","address":"ops@example.com"}]`,
		to_json = `[{"name":"Milo","address":"milo@northstar.dev"}]`,
		received_at = time.to_unix_seconds(time.now()) - 20, snippet = "deploy", body_text = "Roll back.",
	})
	testing.expect_value(t, store.store_set_model_decision(&st, first, "urgent", "finance", true,
		"Pay invoice", "Money and deadline", "triage", 0.95), "")
	testing.expect_value(t, store.store_set_model_decision(&st, second, "high", "ops", true,
		"Roll back deploy", "Production failure", "triage", 0.93), "")

	body, derr := generate_deterministic(&st, account, "Milo")
	defer delete(body)
	testing.expect_value(t, derr, "")
	testing.expect(t, strings.contains(body, "1 urgent"))
	testing.expect(t, strings.contains(body, "Invoice overdue"))
	testing.expect(t, strings.contains(body, "Deploy failed"))
	testing.expect(t, strings.contains(body, "Needs you"))

	f := Fake{}
	model_body, model, merr := generate_with(&st, account, "Milo", ".", fake_complete, &f, true)
	defer delete(model_body)
	defer delete(model)
	defer delete(f.prompt)
	testing.expect_value(t, merr, "")
	testing.expect(t, len(model) > 0)
	testing.expect(t, strings.contains(model_body, "one urgent invoice"))
	testing.expect(t, strings.contains(model_body, "**1 urgent"))
	testing.expect(t, strings.contains(f.prompt, `"priority":"urgent"`))

	hash := input_hash(model_body)
	defer delete(hash)
	date := local_date()
	defer delete(date)
	testing.expect_value(t, store.store_save_brief(&st, date, "all", model_body, model, hash), "")
	cached_body, cached_model, found, cerr := cached(&st)
	defer {
		delete(cached_body)
		delete(cached_model)
	}
	testing.expect_value(t, cerr, "")
	testing.expect(t, found)
	testing.expect_value(t, cached_body, model_body)
	testing.expect_value(t, cached_model, model)
}

@(test)
test_brief_day_split_and_previous_day :: proc(t: ^testing.T) {
	st, err := store.store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store: %s", err) do return
	defer store.store_close(&st)
	account, _ := store.store_insert_account(&st, store.Account_Input{
		address = "milo@example.com", display_name = "Milo", domain = "example.com",
		color = "#81a2be", inbox_path = "/tmp/Inbox", archive_path = "/tmp/archive",
	})
	thread, _ := store.store_insert_thread(&st, store.Thread_Input{
		account_id = account, subject_norm = "day", last_message_at = 1, message_count = 2, unread_count = 0,
	})
	now := time.to_unix_seconds(time.now())
	start, day_end := local_day_bounds(now)
	today_old, _, _ := store.store_insert_message(&st, store.Message_Input{
		account_id = account, thread_id = thread, raw_sha256 = "day-old", raw_path = "/tmp/raw",
		subject = "Older today", from_json = "[]", to_json = "[]", received_at = now - 60,
		snippet = "", body_text = "older", from_text = "", to_text_ = "",
	})
	today_new, _, _ := store.store_insert_message(&st, store.Message_Input{
		account_id = account, thread_id = thread, raw_sha256 = "day-new", raw_path = "/tmp/raw",
		subject = "Newer today", from_json = "[]", to_json = "[]", received_at = now - 10,
		snippet = "", body_text = "newer", from_text = "", to_text_ = "",
	})
	yesterday, _, _ := store.store_insert_message(&st, store.Message_Input{
		account_id = account, thread_id = thread, raw_sha256 = "day-yesterday", raw_path = "/tmp/raw",
		subject = "Yesterday only", from_json = "[]", to_json = "[]", received_at = start - 10,
		snippet = "", body_text = "yesterday", from_text = "", to_text_ = "",
	})
	for entry in ([?]struct{id: i64, subject: string}{
		{today_old, "Older today"}, {today_new, "Newer today"}, {yesterday, "Yesterday only"},
	}) {
		testing.expect_value(t, store.store_set_model_decision(&st, entry.id, "normal", "other", false,
			entry.subject, "test", "triage", 0.9), "")
	}

	items, ierr := store.store_brief_items(&st, account, start, day_end)
	defer store.brief_items_destroy(&items)
	if !testing.expectf(t, len(ierr) == 0, "brief items: %s", ierr) do return
	if testing.expect_value(t, len(items), 2) {
		testing.expect_value(t, items[0].subject, "Older today")
		testing.expect_value(t, items[1].subject, "Newer today")
	}

	body, derr := generate_deterministic(&st, account, "Milo")
	defer delete(body)
	testing.expect_value(t, derr, "")
	testing.expect(t, strings.contains(body, "Newer today"))
	testing.expect(t, !strings.contains(body, "Yesterday only"))

	prev_date := previous_date()
	defer delete(prev_date)
	testing.expect_value(t, store.store_save_brief(&st, prev_date, "all", "previous brief", "", "h"), "")
	prev, pmodel, pfound, perr := cached_previous(&st)
	defer { delete(prev); delete(pmodel) }
	testing.expect_value(t, perr, "")
	testing.expect(t, pfound)
	testing.expect_value(t, prev, "previous brief")
}
