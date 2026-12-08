package quickrule

import "core:strings"
import "core:testing"
import rules "../rules"
import store "../store"

@(test)
test_compile_and_run_quick_rule :: proc(t: ^testing.T) {
	st, err := store.store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store: %s", err) do return
	defer store.store_close(&st)
	account, _ := store.store_insert_account(&st, store.Account_Input{
		address = "milo@northstar.dev", display_name = "Milo", domain = "northstar.dev",
		color = "#81a2be", inbox_path = "/tmp/Inbox", archive_path = "/tmp/archive",
	})
	thread, _ := store.store_insert_thread(&st, store.Thread_Input{
		account_id = account, subject_norm = "deploy failed", last_message_at = 10,
		message_count = 1, unread_count = 1,
	})
	message, _, _ := store.store_insert_message(&st, store.Message_Input{
		account_id = account, thread_id = thread, raw_sha256 = "quick-1",
		raw_path = "/tmp/raw", subject = "Deploy failed",
		from_json = `[{"name":"Bilal","address":"bilal@uptime.dev"}]`,
		to_json = `[{"name":"Milo","address":"milo@northstar.dev"}]`,
		received_at = 10, snippet = "deploy", body_text = "deploy failed",
		from_text = "Bilal", to_text_ = "Milo",
	})

	definition := `{
		"when": {"all": [
			{"field": "from.domain", "op": "is", "value": "uptime.dev"},
			{"field": "list_id", "op": "is_null"}
		]},
		"then": {"priority": "high", "labels": ["ops"], "notify": true, "archive": true, "category": "ops"}
	}`
	source, cerr := compile(definition, "Deploy alerts")
	if !testing.expectf(t, len(cerr) == 0, "compile: %s", cerr) do return
	defer delete(source)
	testing.expect(t, strings.contains(source, "mail.label"))
	testing.expect(t, strings.contains(source, "mail.archive"))
	testing.expect(t, strings.contains(source, `priority: "high"`))

	id, saved_source, serr := save(&st, Quick_Rule_Input{
		name = "Deploy alerts", definition = definition, enabled = true, order = 10,
	})
	if !testing.expectf(t, len(serr) == 0, "save: %s", serr) do return
	delete(saved_source)
	defer delete(id)
	testing.expect_value(t, id, "Deploy-alerts")

	runs, rerr := rules.run_ingest_rules(&st, account, message)
	defer rules.rule_runs_destroy(&runs)
	if !testing.expectf(t, len(rerr) == 0, "run: %s", rerr) do return
	if !testing.expect_value(t, len(runs), 1) do return
	testing.expectf(t, len(runs[0].error) == 0, "rule error: %s", runs[0].error)
	testing.expect(t, runs[0].matched)
	testing.expect_value(t, len(runs[0].host.calls), 2)

	row, _, _ := store.store_get_message(&st, message)
	defer store.message_detail_destroy(&row)
	testing.expect(t, row.is_archived)
	labelled, _ := store.store_message_has_label(&st, message, "ops")
	testing.expect(t, labelled)
	priority, source_kind, reason, found, _ := store.store_get_priority(&st, message)
	defer {
		delete(priority)
		delete(source_kind)
		delete(reason)
	}
	testing.expect(t, found)
	testing.expect_value(t, priority, "high")
	testing.expect_value(t, source_kind, "script")
	testing.expect(t, strings.contains(reason, "Quick rule"))

	notifications, nerr := store.store_list_unread_notifications(&st, 10)
	defer store.notification_rows_destroy(&notifications)
	testing.expect_value(t, nerr, "")
	if testing.expect_value(t, len(notifications), 1) {
		testing.expect_value(t, notifications[0].rule_id, "Deploy-alerts")
	}
	if len(notifications) > 0 {
		testing.expect_value(t, store.store_mark_notification_read(&st, notifications[0].id), "")
		after, _ := store.store_list_unread_notifications(&st, 10)
		defer store.notification_rows_destroy(&after)
		testing.expect_value(t, len(after), 0)
	}
}

@(test)
test_compile_rejects_unknown_vocabulary :: proc(t: ^testing.T) {
	_, err := compile(`{"when":{"field":"nope","op":"is","value":"x"},"then":{}}`, "x")
	testing.expect(t, len(err) > 0)
	delete(err)
	_, err2 := compile(`{"when":{"field":"subject","op":"regex","value":".*"},"then":{}}`, "x")
	testing.expect(t, len(err2) > 0)
	delete(err2)
}

@(test)
test_to_any_condition :: proc(t: ^testing.T) {
	source, err := compile(`{"when":{"field":"to.any","op":"is","value":"milo@northstar.dev"},"then":{"priority":"normal"}}`, "To me")
	defer delete(source)
	testing.expect_value(t, err, "")
	testing.expect(t, strings.contains(source, ".some("))
}

@(test)
test_nested_any_and_not :: proc(t: ^testing.T) {
	source, err := compile(`{
		"when": {"any": [
			{"field": "from.domain", "op": "is", "value": "uptime.dev"},
			{"not": {"field": "subject", "op": "contains", "value": "routine"}}
		]},
		"then": {"priority": "normal"}
	}`, "Nested")
	defer delete(source)
	testing.expect_value(t, err, "")
	testing.expect(t, strings.contains(source, "||"))
	testing.expect(t, strings.contains(source, "!("))
}
