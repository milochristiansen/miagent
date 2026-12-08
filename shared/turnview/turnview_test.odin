package turnview

import "core:testing"
import harness "../../src/harness"

@(test)
test_event_stream_builds_messages :: proc(t: ^testing.T) {
	v: Conversation_View
	view_init(&v)
	defer view_destroy(&v)

	view_apply_event(&v, &harness.Event{kind = .User, text = "hello"})
	view_apply_event(&v, &harness.Event{kind = .Assistant_Start, name = "MiAgent"})
	view_apply_event(&v, &harness.Event{kind = .Assistant_Delta, text = "hi "})
	view_apply_event(&v, &harness.Event{kind = .Assistant_Delta, text = "there"})
	view_apply_event(&v, &harness.Event{kind = .Assistant_End})
	view_apply_event(&v, &harness.Event{kind = .Tool_Start, call_id = "c1", name = "bash", text = "{}"})
	view_apply_event(&v, &harness.Event{kind = .Tool_Output, call_id = "c1", text = "ok\n", stream = .Stdout})
	view_apply_event(&v, &harness.Event{kind = .Tool_End, call_id = "c1", code = 0})
	view_apply_event(&v, &harness.Event{kind = .Context, tokens = 12, limit = 100, measured = true})
	view_apply_event(&v, &harness.Event{kind = .Turn_End})

	testing.expect_value(t, len(v.messages), 3)
	testing.expect_value(t, v.messages[0].kind, View_Kind.User)
	testing.expect_value(t, v.messages[1].kind, View_Kind.Assistant)
	testing.expect_value(t, v.messages[1].text, "hi there")
	testing.expect_value(t, v.messages[2].kind, View_Kind.Tool)
	testing.expect_value(t, v.messages[2].stdout, "ok\n")
	testing.expect_value(t, v.messages[2].status, View_Status.Ok)
	testing.expect_value(t, v.context_tokens, 12)
	testing.expect_value(t, v.context_limit, 100)
	testing.expect(t, !v.turn_running)
}

@(test)
test_history_tool_envelope :: proc(t: ^testing.T) {
	v: Conversation_View
	view_init(&v)
	defer view_destroy(&v)

	items := []harness.StoredItem{
		{role = "user", content = "run it"},
		{
			role = "function_call", name = "bash", call_id = "c1",
			arguments = `{"command":"true"}`,
		},
		{
			role = "function_call_output", call_id = "c1",
			output = `{"exit_code":0,"stdout":"done\n","stderr":""}`,
		},
	}
	view_load_history(&v, items, "/tmp/session.jsonl")

	testing.expect_value(t, len(v.messages), 3)
	testing.expect_value(t, v.messages[0].kind, View_Kind.Note)
	testing.expect_value(t, v.messages[1].kind, View_Kind.User)
	testing.expect_value(t, v.messages[2].kind, View_Kind.Tool)
	testing.expect_value(t, v.messages[2].stdout, "done\n")
	testing.expect_value(t, v.messages[2].status, View_Status.Ok)
	testing.expect_value(t, v.messages[2].code, 0)
}
