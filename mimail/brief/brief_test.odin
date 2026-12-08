package brief

import "core:strings"
import "core:testing"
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
		received_at = 20, snippet = "invoice", body_text = "Pay the invoice.",
	})
	second, _, _ := store.store_insert_message(&st, store.Message_Input{
		account_id = account, thread_id = thread, raw_sha256 = "brief-2",
		raw_path = "/tmp/r2", subject = "Deploy failed",
		from_json = `[{"name":"Ops","address":"ops@example.com"}]`,
		to_json = `[{"name":"Milo","address":"milo@northstar.dev"}]`,
		received_at = 10, snippet = "deploy", body_text = "Roll back.",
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
	testing.expect(t, strings.contains(f.prompt, `"urgent":1`))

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
