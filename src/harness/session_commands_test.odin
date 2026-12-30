package harness

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// The GUI resumes a preview by passing its absolute archive path straight to
// the harness, so the load path must not depend on the slash command's
// whitespace splitting.
@(test)
test_harness_archive_load_accepts_path_with_spaces :: proc(t: ^testing.T) {
	dir := fmt.aprintf("/tmp/miagent-load-test-%d", time.to_unix_nanoseconds(time.now()))
	defer delete(dir)
	if !testing.expectf(t, os.make_directory_all(dir) == nil, "creating %s", dir) do return
	defer os.remove_all(dir)

	session_path := join_path(dir, "session.jsonl")
	defer delete(session_path)
	target := join_path(dir, "archive with spaces.tar.gz")
	defer delete(target)

	content := `{"role":"user","content":"hello"}` + "\n" +
		`{"role":"assistant","content":"hi"}` + "\n"
	entries := make([]Archive_Entry, 1)
	entries[0] = Archive_Entry{name = strings.clone("session.jsonl"), content = strings.clone(content)}
	defer archive_entries_destroy(entries)
	if err := archive_pack(target, nil, entries); err != "" {
		testing.fail_now(t, err)
	}

	h := Harness{}
	h.session = session_init(session_path)
	defer session_destroy(&h.session)
	defer {
		for &ev in h.events do event_destroy(&ev)
		delete(h.events)
	}
	defer {
		for &w in h.work {
			delete(w.prompt)
			delete(w.archive)
		}
		delete(h.work)
	}

	if !testing.expect(t, harness_load_archive(&h, target), "archive load must queue") do return
	if !testing.expect_value(t, len(h.work), 1) do return
	item := h.work[0]
	ordered_remove(&h.work, 0)
	defer delete(item.archive)

	if err := cmd_load_target(&h, item.archive); err != "" {
		testing.fail_now(t, err)
	}
	if !testing.expect_value(t, len(h.session.items), 2) do return
	testing.expect_value(t, h.session.items[0].role, "user")
	testing.expect_value(t, h.session.items[0].content, "hello")
	testing.expect_value(t, h.session.items[1].role, "assistant")
	testing.expect_value(t, h.session.items[1].content, "hi")

	data, rerr := os.read_entire_file(session_path, context.allocator)
	if !testing.expectf(t, rerr == nil, "reading loaded session: %v", rerr) do return
	defer delete(data)
	testing.expect_value(t, string(data), content)
}

// Loading the same foreign archive twice used to retire the live session and
// then fail while restoring an existing compaction file. Staging must make the
// second load replace the file without losing the active session.
@(test)
test_foreign_archive_load_twice_is_transactional :: proc(t: ^testing.T) {
	dir := fmt.aprintf("/tmp/miagent-load-twice-%d", time.to_unix_nanoseconds(time.now()))
	defer delete(dir)
	if !testing.expectf(t, os.make_directory_all(dir) == nil, "creating %s", dir) do return
	defer os.remove_all(dir)

	session_path := join_path(dir, "session.jsonl")
	defer delete(session_path)
	target := join_path(dir, "foreign.tar.gz")
	defer delete(target)

	session_content := `{"role":"assistant","content":"foreign answer"}` + "\n"
	entries := make([]Archive_Entry, 2)
	entries[0] = Archive_Entry{name = strings.clone("other.jsonl"), content = strings.clone(session_content)}
	entries[1] = Archive_Entry{
		name = strings.clone("prepak-20240101T000000Z-other.jsonl.tar.gz"),
		content = strings.clone("not a real nested archive"),
	}
	defer archive_entries_destroy(entries)
	if err := archive_pack(target, nil, entries); err != "" do testing.fail_now(t, err)

	h := Harness{}
	h.session = session_init(session_path)
	defer session_destroy(&h.session)
	defer {
		for &ev in h.events do event_destroy(&ev)
		delete(h.events)
	}
	defer {
		for &w in h.work {
			delete(w.prompt)
			delete(w.archive)
		}
		delete(h.work)
	}

	if err := cmd_load_target(&h, target); err != "" do testing.fail_now(t, err)
	if !testing.expect_value(t, len(h.session.items), 1) do return
	extra_path := join_path(dir, entries[1].name)
	defer delete(extra_path)
	if !testing.expect(t, os.exists(extra_path), "first load must restore the compaction archive") do return

	if err := cmd_load_target(&h, target); err != "" do testing.fail_now(t, err)
	if !testing.expect_value(t, len(h.session.items), 1) do return
	testing.expect_value(t, h.session.items[0].content, "foreign answer")
	testing.expect(t, os.exists(session_path), "second load must leave an active session file")
	testing.expect(t, os.exists(extra_path), "second load must leave the restored compaction archive")
}

// /compact must summarize only what the live request would send. An omitted
// tool body is replaced by its placeholder in the live request
// (resolve_output_text), so re-serializing the retained text here would send
// content the live context no longer carries: the token estimate charges an
// omitted item almost nothing, so a session the UI reports as only partly full
// could still build a summary request that blows the context window.
@(test)
test_serialize_conversation_uses_placeholder_for_omitted_output :: proc(t: ^testing.T) {
	body := strings.repeat("x", 50000)
	defer delete(body)

	items := make([]StoredItem, 2)
	defer harness_free_items(items)
	items[0] = StoredItem{role = "user", content = strings.clone("what is in the attachment?")}
	items[1] = StoredItem{
		role = "function_call_output",
		call_id = strings.clone("call_1"),
		output = strings.clone(body),   // still retained in memory
		output_size = 50000,
		output_omitted = true,          // but omitted from the live request
	}

	text := serialize_conversation(items)
	defer delete(text)

	testing.expect(t, !strings.contains(text, "xxxx"), "omitted body must not be summarized")
	testing.expect(t, strings.contains(text, "miagent tool output omitted"), "expected the live placeholder")

	// The serialized form must not be wildly larger than what the live request
	// would send for the same items.
	live := 0
	for it in items {
		if it.role != "function_call_output" do continue
		placeholder := resolve_output_text(it, nil)
		live += len(placeholder)
		delete(placeholder)
	}
	testing.expectf(t, len(text) < live * 4,
		"compaction serialized %d chars for items the live request sends %d chars for", len(text), live)
}

// A non-omitted body keeps the existing behavior: it is summarized, truncated
// to TOOL_RESULT_SUMMARY_CHARS.
@(test)
test_serialize_conversation_still_summarizes_live_output :: proc(t: ^testing.T) {
	body := strings.repeat("y", 5000)
	defer delete(body)

	items := make([]StoredItem, 1)
	defer harness_free_items(items)
	items[0] = StoredItem{
		role = "function_call_output",
		call_id = strings.clone("call_1"),
		output = strings.clone(body),
		output_size = 5000,
		output_omitted = false,
	}

	text := serialize_conversation(items)
	defer delete(text)
	testing.expect(t, strings.contains(text, "yyy"), "a live tool body must still be summarized")
	testing.expect(t, strings.contains(text, "more characters truncated"),
		"a body over the summary cap must be truncated")
}

// The live request sends reasoning content parts when it has them and only
// falls back to the summary, so serializing both would add text the live
// context never carried.
@(test)
test_serialize_conversation_reasoning_matches_live_shape :: proc(t: ^testing.T) {
	items := make([]StoredItem, 1)
	defer harness_free_items(items)
	r := Reasoning{}
	r.content = make([]ReasoningPart, 1)
	r.content[0] = ReasoningPart{kind = strings.clone("reasoning_text"), text = strings.clone("CONTENT_TEXT")}
	r.summary = make([]ReasoningPart, 1)
	r.summary[0] = ReasoningPart{kind = strings.clone("summary_text"), text = strings.clone("SUMMARY_TEXT")}
	items[0] = StoredItem{role = "reasoning", reasoning = r}

	text := serialize_conversation(items)
	defer delete(text)
	testing.expect(t, strings.contains(text, "CONTENT_TEXT"), "content parts must be summarized")
	testing.expect(t, !strings.contains(text, "SUMMARY_TEXT"),
		"summary parts must not ride along when content parts exist, matching reasoning_input")
}
