package agent

import "core:fmt"
import "core:strings"
import "core:os"
import "core:testing"
import harness "../../src/harness"
import mailconfig "../config"
import store "../store"

Fake :: struct {
	reply: string,
}

fake_complete :: proc(project_dir, model, system, prompt: string, max_tokens: int, user_data: rawptr) -> (string, string, harness.Usage) {
	_ = project_dir
	_ = model
	_ = system
	_ = prompt
	_ = max_tokens
	f := cast(^Fake)user_data
	return strings.clone(f.reply), "", harness.Usage{}
}

fixture :: proc(t: ^testing.T) -> (store.Store, i64, i64, i64, bool) {
	st, err := store.store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store: %s", err) do return {}, 0, 0, 0, false
	account: i64
	message: i64
	thread: i64
	account, _ = store.store_insert_account(&st, store.Account_Input{
		address = "milo@northstar.dev", display_name = "Milo", domain = "northstar.dev",
		color = "#81a2be", inbox_path = "/tmp/Inbox", archive_path = "/tmp/archive",
	})
	thread, _ = store.store_insert_thread(&st, store.Thread_Input{
		account_id = account, subject_norm = "contract", last_message_at = 10,
		message_count = 1, unread_count = 1,
	})
	message, _, _ = store.store_insert_message(&st, store.Message_Input{
		account_id = account, thread_id = thread, raw_sha256 = "agent-1",
		raw_path = "/tmp/raw", subject = "Contract redlines",
		from_json = `[{"name":"Sarah","address":"sarah@northstar.dev"}]`,
		to_json = `[{"name":"Milo","address":"milo@northstar.dev"}]`,
		received_at = 10, snippet = "redlines", body_text = "Please review section 4.2.",
		from_text = "Sarah", to_text_ = "Milo",
	})
	return st, account, thread, message, true
}

@(test)
test_agent_code_mode_loop :: proc(t: ^testing.T) {
	st, account, thread, message, ok := fixture(t)
	if !ok do return
	defer store.store_close(&st)
	ctx := strings.concatenate({`{"message_id":"`, fmt.tprintf("%d", message), `","thread_id":"`, fmt.tprintf("%d", thread), `"}`})
	defer delete(ctx)
	f := Fake{reply = "I'll search, read the thread, label it, and draft a reply.\n```js\nconst found = await mail.search(\"contract\");\nconst m = await mail.getMessage(found[0].id);\nawait mail.label(m.id, [\"seen\"]);\nconst d = await mail.draftReply(m.thread_id, { body: \"Ack\" });\nreturn { draftId: d.id, subject: m.subject };\n```"}
	turn, err := run_turn(&st, account, ".", "Read this thread, label it, and draft a reply", ctx, fake_complete, &f)
	defer turn_destroy(&turn)
	if !testing.expectf(t, len(err) == 0, "run_turn: %s", err) do return
	testing.expect_value(t, turn.error, "")
	testing.expect(t, strings.contains(turn.explanation, "draft a reply"))
	testing.expect(t, strings.contains(turn.program, "mail.getThread") == false)
	testing.expect(t, strings.contains(turn.program, "mail.search"))
	testing.expect(t, strings.contains(turn.program, "mail.getMessage"))
	testing.expect_value(t, turn.host_calls, 4)
	testing.expect(t, strings.contains(turn.result_json, `"draftId"`))
	testing.expect(t, len(turn.undo_token) > 0)

	labelled, _ := store.store_message_has_label(&st, message, "seen")
	testing.expect(t, labelled)

	events, eerr := store.store_list_recent_agent_events(&st, 5)
	defer store.agent_event_rows_destroy(&events)
	testing.expect_value(t, eerr, "")
	if testing.expect_value(t, len(events), 1) {
		testing.expect_value(t, events[0].kind, "code_run")
		testing.expect(t, strings.contains(events[0].source, "mail.getMessage"))
		testing.expect(t, len(events[0].undo_token) > 0)
		testing.expect(t, strings.contains(events[0].host_calls_json, "mail.search"))
	}
}

@(test)
test_agent_rejects_send_and_missing_fence :: proc(t: ^testing.T) {
	st, account, _, _, ok := fixture(t)
	if !ok do return
	defer store.store_close(&st)
	ctx := "{}"
	f := Fake{reply = "trying\n```js\nawait mail.send({ to: \"x@y.z\" });\nawait mail.delete(1);\nreturn null;\n```"}
	turn, err := run_turn(&st, account, ".", "send it", ctx, fake_complete, &f)
	defer turn_destroy(&turn)
	testing.expect_value(t, err, "")
	testing.expect(t, len(turn.error) > 0)
	testing.expect_value(t, turn.host_calls, 0)

	bad := Fake{reply = "no code here"}
	turn2, err2 := run_turn(&st, account, ".", "do something", ctx, fake_complete, &bad)
	defer turn_destroy(&turn2)
	testing.expect_value(t, err2, "")
	testing.expect(t, strings.contains(turn2.error, "code fence"))
}

@(test)
test_agent_meta_actions_save_test_and_enable_rule :: proc(t: ^testing.T) {
	st, account, _, _, ok := fixture(t)
	if !ok do return
	defer store.store_close(&st)
	ctx := "{}"
	f := Fake{reply = "I'll save, test, and enable a rule.\n```js\nconst r = await mail.saveProgram(\"Agent rule\", \"const m = input; return null;\", \"ingest\");\nconst test = await mail.runRuleTests(r.id, 5);\nawait mail.enableRule(r.id);\nconst policy = await mail.saveModelPolicy(\"GitHub FYI\", \"Treat GitHub notifications as low priority.\");\nconst info = await mail.explainRule(r.id);\nreturn { ruleId: r.id, tested: test.tested, policyId: policy.id, enabled: info.enabled };\n```"}
	turn, err := run_turn(&st, account, ".", "Save a no-op ingest rule and a model policy", ctx, fake_complete, &f)
	defer turn_destroy(&turn)
	if !testing.expectf(t, len(err) == 0, "run_turn: %s", err) do return
	testing.expect_value(t, turn.error, "")
	testing.expect_value(t, turn.host_calls, 5)

	rule, found, _ := store.store_get_rule_by_id(&st, "agent-Agent-rule")
	defer store.rule_row_destroy(&rule)
	testing.expect(t, found)
	testing.expect(t, rule.enabled)
	testing.expect_value(t, rule.engine, "program")
	testing.expect_value(t, rule.author, "agent")

	policy, pfound, _ := store.store_get_rule_by_id(&st, "policy-GitHub-FYI")
	defer store.rule_row_destroy(&policy)
	testing.expect(t, pfound)
	testing.expect_value(t, policy.engine, "model")
	testing.expect(t, strings.contains(policy.definition, "GitHub"))
}

@(test)
test_agent_session_export :: proc(t: ^testing.T) {
	st, account, thread, message, ok := fixture(t)
	if !ok do return
	defer store.store_close(&st)
	root := fmt.tprintf("/tmp/mimail-agent-session-%d", os.get_pid())
	os.remove_all(root)
	defer os.remove_all(root)
	old, had_old := os.lookup_env("MIAGENT_CONFIG_DIR", context.temp_allocator)
	defer {
		if had_old {
			_ = os.set_env("MIAGENT_CONFIG_DIR", old)
		} else {
			os.unset_env("MIAGENT_CONFIG_DIR")
		}
	}
	_ = os.set_env("MIAGENT_CONFIG_DIR", root)
	session, serr := session_new()
	testing.expect_value(t, serr, "")
	defer delete(session.path)
	defer delete(session.name)
	testing.expect_value(t, session_set_name(session.path, "Named session"), "")
	latest, latest_found, latest_err := session_latest()
	defer {
		delete(latest.path)
		delete(latest.name)
	}
	testing.expect_value(t, latest_err, "")
	testing.expect(t, latest_found)
	testing.expect_value(t, latest.path, session.path)
	title := session_title(session.path)
	defer delete(title)
	testing.expect_value(t, title, "Named session")
	names_path := session_names_path()
	defer delete(names_path)
	names_data, nerr := os.read_entire_file(names_path, context.allocator)
	defer delete(names_data)
	testing.expect_value(t, nerr, nil)
	testing.expect(t, strings.contains(string(names_data), `"file"`))
	testing.expect(t, strings.contains(string(names_data), os.base(session.path)))
	testing.expect(t, strings.contains(string(names_data), `"name": "Named session"`))
	renamed, rnerr := session_rename(session.path, "Renamed session")
	defer delete(renamed.path)
	defer delete(renamed.name)
	testing.expect_value(t, rnerr, "")
	renamed_title := session_title(session.path)
	defer delete(renamed_title)
	testing.expect_value(t, renamed_title, "Renamed session")
	ctx := strings.concatenate({`{"message_id":"`, fmt.tprintf("%d", message), `","thread_id":"`, fmt.tprintf("%d", thread), `"}`})
	defer delete(ctx)
	f := Fake{reply = "Doing it.\n```js\nconst m = await mail.getMessage(input.context.message_id);\nawait mail.label(m.id, [\"session\"]);\nreturn { ok: true };\n```"}
	turn, err := run_turn_in_path(&st, account, session.path, ".", "label this", ctx, fake_complete, &f)
	defer turn_destroy(&turn)
	testing.expect_value(t, err, "")
	items, ierr := session_items(session.path)
	defer harness.harness_free_items(items)
	testing.expect_value(t, ierr, "")
	testing.expect(t, len(items) >= 4)
	body, eerr := session_export_markdown(session.path, "Test session")
	defer delete(body)
	testing.expect_value(t, eerr, "")
	testing.expect(t, strings.contains(body, "Test session"))
	testing.expect(t, strings.contains(body, "label this"))
	testing.expect(t, strings.contains(body, "mail.label"))
	testing.expect(t, strings.contains(body, "Result"))
}

@(test)
test_proofread_uses_completion_and_trims :: proc(t: ^testing.T) {
	f := Fake{reply = "  Revised body.  "}
	text, err := proofread(".", "Subject", "Original body", fake_complete, &f)
	defer delete(text)
	testing.expect_value(t, err, "")
	testing.expect_value(t, text, "Revised body.")
}

@(test)
test_legacy_session_dir_migration :: proc(t: ^testing.T) {
	root := fmt.tprintf("/tmp/mimail-session-migrate-%d", os.get_pid())
	old := fmt.tprintf("%s/sessions/mimail", root)
	os.remove_all(root)
	defer os.remove_all(root)
	os.make_directory_all(old)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/session-1.jsonl", old), "{}"), nil)
	old_cfg, had_cfg := os.lookup_env("MIAGENT_CONFIG_DIR", context.temp_allocator)
	defer {
		if had_cfg do _ = os.set_env("MIAGENT_CONFIG_DIR", old_cfg)
		else do os.unset_env("MIAGENT_CONFIG_DIR")
	}
	os.set_env("MIAGENT_CONFIG_DIR", root)
	new_root := mailconfig.sessions_path()
	defer delete(new_root)
	migrate_legacy_sessions(new_root)
	testing.expect_value(t, new_root, fmt.tprintf("%s/mimail/sessions", root))
	testing.expect(t, os.exists(fmt.tprintf("%s/session-1.jsonl", new_root)))
	testing.expect(t, !os.exists(old))
}
