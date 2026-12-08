package mailhost

import "core:encoding/json"
import "core:strings"
import "core:testing"
import code_runtime "../../code-runtime/odin"
import store "../store"

@(test)
test_rule_mail_host_and_undo :: proc(t: ^testing.T) {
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
		account_id = account, thread_id = thread, raw_sha256 = "mailhost-1",
		raw_path = "/tmp/raw", subject = "Deploy failed",
		from_json = `[{"name":"Bilal","address":"bilal@uptime.dev"}]`,
		to_json = `[{"name":"Milo","address":"milo@northstar.dev"}]`,
		received_at = 10, snippet = "deploy", body_text = "deploy failed",
		from_text = "Bilal", to_text_ = "Milo",
	})

	h := host_init(&st, account, "run-1", "rule-1")
	defer host_destroy(&h)

	input := make(json.Object)
	obj_set(&input, "id", json.Integer(message))
	obj_set(&input, "thread_id", json.Integer(thread))
	input_data, _ := json.marshal(input)
	json.destroy_value(input)
	defer delete(input_data)

	source := `const m = await mail.getMessage(input.id);
await mail.label(m.id, ["oss"]);
await mail.archive(m.id);
await mail.setPriority(m.id, "low");
const d = await mail.draftReply(m.thread_id, { body: "On it" });
return { priority: "low", reason: "test", draftId: d.id };`
	run := code_runtime.run(source, string(input_data), callback, &h, .Stored_Rule)
	defer code_runtime.run_result_destroy(&run)
	if !testing.expect_value(t, run.err, code_runtime.Run_Error.None) do return
	testing.expect(t, strings.contains(run.body, `"ok":true`), run.body)
	testing.expect_value(t, len(h.calls), 5)
	testing.expect_value(t, len(h.actions), 3)

	row, found, _ := store.store_get_message(&st, message)
	if !testing.expect(t, found) do return
	defer store.message_detail_destroy(&row)
	testing.expect(t, row.is_archived)

	had_label, _ := store.store_message_has_label(&st, message, "oss")
	testing.expect(t, had_label)
	priority, priority_source, priority_reason, pfound, _ := store.store_get_priority(&st, message)
	defer {
		delete(priority)
		delete(priority_source)
		delete(priority_reason)
	}
	testing.expect(t, pfound)
	testing.expect_value(t, priority, "low")

	// Undo reverses the batch: archive, label, and priority.
	testing.expect_value(t, host_undo_all(&h), "")
	row2, _, _ := store.store_get_message(&st, message)
	defer store.message_detail_destroy(&row2)
	testing.expect(t, !row2.is_archived)
	had_label2, _ := store.store_message_has_label(&st, message, "oss")
	testing.expect(t, !had_label2)
	p2, s2, r2, pfound2, _ := store.store_get_priority(&st, message)
	delete(p2)
	delete(s2)
	delete(r2)
	testing.expect(t, !pfound2)
}

@(test)
test_rule_cannot_use_meta_actions :: proc(t: ^testing.T) {
	st, err := store.store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store: %s", err) do return
	defer store.store_close(&st)

	h := host_init(&st, 1, "run-2", "rule-2")
	defer host_destroy(&h)

	run := code_runtime.run(`await mail.saveProgram("x", "return null;"); return { ok: true };`, "{}", callback, &h, .Stored_Rule)
	defer code_runtime.run_result_destroy(&run)
	testing.expect_value(t, run.err, code_runtime.Run_Error.None)
	testing.expect(t, strings.contains(run.body, `"ok":false`), run.body)
	testing.expect_value(t, len(h.calls), 0)
}

@(test)
test_rule_cannot_send_or_purge :: proc(t: ^testing.T) {
	st, err := store.store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store: %s", err) do return
	defer store.store_close(&st)
	h := host_init(&st, 1, "run-3", "rule-3")
	defer host_destroy(&h)

	send_run := code_runtime.run(`await mail.send({ to: "x@y.z" }); return null;`, "{}", callback, &h, .Stored_Rule)
	defer code_runtime.run_result_destroy(&send_run)
	testing.expect(t, strings.contains(send_run.body, `"ok":false`), send_run.body)

	purge_run := code_runtime.run(`await mail.purge(1); return null;`, "{}", callback, &h, .Stored_Rule)
	defer code_runtime.run_result_destroy(&purge_run)
	testing.expect(t, strings.contains(purge_run.body, `"ok":false`), purge_run.body)
	testing.expect_value(t, len(h.calls), 0)
}
