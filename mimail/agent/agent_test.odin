package agent

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import harness "../../src/harness"
import store "../store"

fake_complete :: proc(project_dir, model, system, prompt: string, max_tokens: int, user_data: rawptr) -> (string, string, harness.Usage) {
	_ = project_dir
	_ = model
	_ = system
	_ = prompt
	_ = max_tokens
	f := cast(^string)user_data
	return strings.clone(f^), "", harness.Usage{}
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
test_mail_tool_runs_program :: proc(t: ^testing.T) {
	st, account, _, message, ok := fixture(t)
	if !ok do return
	defer store.store_close(&st)
	state := Mail_Tool_State{}
	mail_tool_state_set_store(&state, &st, account)
	defer mail_tool_state_destroy(&state)
	h: harness.Harness
	args := `{"program":"const found = await mail.search(\"contract\"); await mail.label(found[0].id, [\"seen\"]); return { ok: true, count: found.length, id: found[0].id };"}`
	res := run_mail_program(&h, &state, "call-1", args)
	defer {
		delete(res.raw_output)
		delete(res.stdout)
		delete(res.stderr)
		for &ev in h.events do harness.event_destroy(&ev)
		delete(h.events)
	}
	if !testing.expectf(t, res.code == 0, "tool failed: %s %s", res.stderr, res.raw_output) do return
	snap := mail_tool_state_snapshot(&state)
	defer mail_tool_snapshot_destroy(&snap)
	testing.expect(t, snap.has_result)
	testing.expect(t, snap.host_calls >= 2)
	testing.expect(t, strings.contains(snap.result_json, `"ok":true`))
	testing.expect(t, strings.contains(snap.result_json, fmt.tprintf(`"id":%d`, message)))
	labelled, _ := store.store_message_has_label(&st, message, "seen")
	testing.expect(t, labelled)

	events, eerr := store.store_list_recent_agent_events(&st, 5)
	defer store.agent_event_rows_destroy(&events)
	testing.expect_value(t, eerr, "")
	if testing.expect_value(t, len(events), 1) {
		testing.expect_value(t, events[0].kind, "code_run")
		testing.expect(t, strings.contains(events[0].host_calls_json, "mail.search"))
		testing.expect(t, len(events[0].undo_token) > 0)
	}
}

@(test)
test_mail_tool_rejects_missing_program :: proc(t: ^testing.T) {
	st, account, _, _, ok := fixture(t)
	if !ok do return
	defer store.store_close(&st)
	state := Mail_Tool_State{}
	mail_tool_state_set_store(&state, &st, account)
	defer mail_tool_state_destroy(&state)
	h: harness.Harness
	res := run_mail_program(&h, &state, "call-2", `{}`)
	testing.expect(t, len(res.err) > 0)
}

@(test)
test_mail_tool_provider_shape :: proc(t: ^testing.T) {
	state := Mail_Tool_State{}
	tools, warnings := mail_tool_provider(nil, &state)
	defer {
		for &tool in tools {
			delete(tool.name)
			delete(tool.description)
			json.destroy_value(tool.parameters)
		}
		delete(tools)
	}
	testing.expect_value(t, warnings, "")
	if testing.expect_value(t, len(tools), 1) {
		testing.expect_value(t, tools[0].name, MAIL_PROGRAM_TOOL)
		testing.expect_value(t, tools[0].kind, harness.Tool_Kind.Frontend)
		testing.expect(t, tools[0].handler != nil)
	}
}

@(test)
test_result_helpers :: proc(t: ^testing.T) {
	testing.expect(t, result_ok(`{"ok":true}`))
	testing.expect(t, !result_ok(`{"ok":false}`))
	msg := result_error(`{"ok":false,"error":{"message":"no"}}`)
	defer delete(msg)
	testing.expect_value(t, msg, "no")
	fallback := result_error(`not json`)
	defer delete(fallback)
	testing.expect_value(t, fallback, "agent program failed")
}

@(test)
test_proofread_uses_completion_and_trims :: proc(t: ^testing.T) {
	reply := "  Revised body.  "
	text, err := proofread(".", "Subject", "Original body", fake_complete, &reply)
	defer delete(text)
	testing.expect_value(t, err, "")
	testing.expect_value(t, text, "Revised body.")
}

@(test)
test_mail_tool_envelope_is_renderable :: proc(t: ^testing.T) {
	// The shared history renderer expects TGI-shaped output so resumed
	// sessions display the tool result without a mail-specific parser.
	body := `{"exit_code":0,"stdout":"Ran 1 host call.\n","stderr":"","result":{"ok":true}}`
	env: struct {
		exit_code: int `json:"exit_code"`,
		stdout:    string `json:"stdout"`,
		stderr:    string `json:"stderr"`,
	}
	err := json.unmarshal_string(body, &env)
	defer delete(env.stdout)
	defer delete(env.stderr)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, env.exit_code, 0)
	testing.expect(t, strings.contains(env.stdout, "Ran 1 host call"))
}
