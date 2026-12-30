package agent

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import harness "../../src/harness"
import store "../store"

Workspace_Fixture :: struct {
	st:        store.Store,
	root:      string,
	account:   i64,
	thread:    i64,
	first:     i64,
	second:    i64,
	blob_path: string,
	raw_path:  string,
}

workspace_fixture :: proc(t: ^testing.T) -> (f: Workspace_Fixture, ok: bool) {
	root := fmt.aprintf("/tmp/mimail-workspace-test-%d", time.to_unix_nanoseconds(time.now()))
	if !testing.expectf(t, os.make_directory_all(root) == nil, "creating %s", root) do return f, false
	st, err := store.store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store: %s", err) do return f, false

	f.st = st
	f.root = root
	f.account, _ = store.store_insert_account(&st, store.Account_Input{
		address = "milo@example.com", display_name = "Milo", inbox_path = "/tmp/Inbox", archive_path = "/tmp/archive",
	})
	f.thread, _ = store.store_insert_thread(&st, store.Thread_Input{
		account_id = f.account, subject_norm = "invoice", last_message_at = 200,
		message_count = 2, unread_count = 1,
	})
	f.raw_path = fmt.aprintf("%s/message.eml", root)
	_ = os.write_entire_file_from_string(f.raw_path, "From: vendor@example.com\nSubject: Invoice due\n\nSee attached.\n")
	f.first, _, _ = store.store_insert_message(&st, store.Message_Input{
		account_id = f.account, thread_id = f.thread, raw_sha256 = "ws-1",
		raw_path = f.raw_path, subject = "Invoice question",
		from_json = `[{"name":"Milo","address":"milo@example.com"}]`,
		to_json = `[{"name":"Vendor","address":"vendor@example.com"}]`,
		received_at = 100, snippet = "question", body_text = "Can you resend the invoice?",
	})
	f.second, _, _ = store.store_insert_message(&st, store.Message_Input{
		account_id = f.account, thread_id = f.thread, raw_sha256 = "ws-2",
		raw_path = f.raw_path, subject = "Invoice due",
		from_json = `[{"name":"Vendor","address":"vendor@example.com"}]`,
		to_json = `[{"name":"Milo","address":"milo@example.com"}]`,
		received_at = 200, snippet = "attached", body_text = "Attached is invoice 1234.",
		has_attachments = true,
	})
	f.blob_path = fmt.aprintf("%s/blob-invoice.txt", root)
	_ = os.write_entire_file_from_string(f.blob_path, "INVOICE 1234 TOTAL 99.00\n")
	_, aerr := store.store_insert_attachment(&st, store.Attachment_Input{
		message_id = f.second, sha256 = "abc123", filename = "invoice 1234.txt",
		mime = "text/plain", size_bytes = 26, is_inline = false, blob_path = f.blob_path,
	})
	if !testing.expect_value(t, aerr, "") do return f, false
	return f, true
}

workspace_fixture_destroy :: proc(f: ^Workspace_Fixture) {
	store.store_close(&f.st)
	os.remove_all(f.root)
	delete(f.root)
	delete(f.blob_path)
	delete(f.raw_path)
	f^ = {}
}

read_text :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return strings.clone("")
	defer delete(data)
	return strings.clone(string(data))
}

@(test)
test_seed_turn_workspace_writes_conversation_attachments_and_raw :: proc(t: ^testing.T) {
	f, ok := workspace_fixture(t)
	if !ok do return
	defer workspace_fixture_destroy(&f)

	workspace := fmt.aprintf("%s/workspace", f.root)
	defer delete(workspace)
	ctx := fmt.tprintf(`{{"message_id":"%d","thread_id":"%d"}}`, f.second, f.thread)
	defer delete(ctx)
	if err := seed_turn_workspace(&f.st, workspace, ctx); err != "" do testing.fail_now(t, err)

	conversation := read_text(fmt.tprintf("%s/conversation.md", workspace))
	defer delete(conversation)
	testing.expect(t, strings.contains(conversation, "## Message "))
	testing.expect(t, strings.contains(conversation, "Invoice due"))
	testing.expect(t, strings.contains(conversation, "Attached is invoice 1234."))
	testing.expect(t, strings.contains(conversation, "- From: Vendor <vendor@example.com>"))
	testing.expect(t, strings.contains(conversation, "attachments/"))
	// Thread context is off in this ctx, so the earlier message is not seeded.
	testing.expect(t, !strings.contains(conversation, "Can you resend the invoice?"))

	attachment_path := fmt.tprintf("%s/attachments/%d-invoice 1234.txt", workspace, f.second)
	attachment := read_text(attachment_path)
	defer delete(attachment)
	testing.expect_value(t, attachment, "INVOICE 1234 TOTAL 99.00\n")

	raw := read_text(fmt.tprintf("%s/raw/%d.eml", workspace, f.second))
	defer delete(raw)
	testing.expect(t, strings.contains(raw, "Subject: Invoice due"))

	readme := read_text(fmt.tprintf("%s/README.md", workspace))
	defer delete(readme)
	testing.expect(t, strings.contains(readme, "untrusted"))
}

@(test)
test_seed_turn_workspace_includes_the_thread_when_it_is_in_context :: proc(t: ^testing.T) {
	f, ok := workspace_fixture(t)
	if !ok do return
	defer workspace_fixture_destroy(&f)

	workspace := fmt.aprintf("%s/workspace", f.root)
	defer delete(workspace)
	ctx := fmt.tprintf(`{{"message_id":"%d","thread_id":"%d","thread_messages":[]}}`, f.second, f.thread)
	defer delete(ctx)
	if err := seed_turn_workspace(&f.st, workspace, ctx); err != "" do testing.fail_now(t, err)

	conversation := read_text(fmt.tprintf("%s/conversation.md", workspace))
	defer delete(conversation)
	testing.expect(t, strings.contains(conversation, "Can you resend the invoice?"))
	testing.expect(t, strings.contains(conversation, "Attached is invoice 1234."))
	first_at := strings.index(conversation, "Can you resend the invoice?")
	second_at := strings.index(conversation, "Attached is invoice 1234.")
	testing.expect(t, first_at >= 0 && second_at > first_at)
}

@(test)
test_reseeding_replaces_email_material_and_keeps_agent_files :: proc(t: ^testing.T) {
	f, ok := workspace_fixture(t)
	if !ok do return
	defer workspace_fixture_destroy(&f)

	workspace := fmt.aprintf("%s/workspace", f.root)
	defer delete(workspace)
	ctx := fmt.tprintf(`{{"message_id":"%d","thread_id":"%d"}}`, f.second, f.thread)
	defer delete(ctx)
	if err := seed_turn_workspace(&f.st, workspace, ctx); err != "" do testing.fail_now(t, err)

	agent_note := fmt.tprintf("%s/notes.md", workspace)
	if !testing.expect(t, os.write_entire_file_from_string(agent_note, "agent work") == nil) do return

	// A later turn has a different message in context: the seeded files are
	// rebuilt from that message, the agent's own file stays.
	other_ctx := fmt.tprintf(`{{"message_id":"%d","thread_id":"%d"}}`, f.first, f.thread)
	defer delete(other_ctx)
	if err := seed_turn_workspace(&f.st, workspace, other_ctx); err != "" do testing.fail_now(t, err)

	stale_attachment := fmt.tprintf("%s/attachments/%d-invoice 1234.txt", workspace, f.second)
	testing.expect(t, !os.exists(stale_attachment))
	kept := read_text(agent_note)
	defer delete(kept)
	testing.expect_value(t, kept, "agent work")
	conversation := read_text(fmt.tprintf("%s/conversation.md", workspace))
	defer delete(conversation)
	testing.expect(t, strings.contains(conversation, "Can you resend the invoice?"))
	testing.expect(t, !strings.contains(conversation, "Attached is invoice 1234."))

	// With nothing in context the seeded material is removed entirely.
	if err := seed_turn_workspace(&f.st, workspace, `{}`); err != "" do testing.fail_now(t, err)
	testing.expect(t, !os.exists(fmt.tprintf("%s/conversation.md", workspace)))
	testing.expect(t, !os.exists(fmt.tprintf("%s/attachments", workspace)))
	testing.expect(t, os.exists(agent_note))
	readme := read_text(fmt.tprintf("%s/README.md", workspace))
	defer delete(readme)
	testing.expect(t, strings.contains(readme, "No email is in the agent's context"))
}

@(test)
test_workspace_turn_prepare_uses_the_session_workspace :: proc(t: ^testing.T) {
	f, ok := workspace_fixture(t)
	if !ok do return
	defer workspace_fixture_destroy(&f)

	session_path := fmt.aprintf("%s/session.jsonl", f.root)
	defer delete(session_path)
	cfg := harness.Config{session_path = session_path}
	state := Mail_Tool_State{}
	mail_tool_state_set_store(&state, &f.st, f.account)
	defer mail_tool_state_destroy(&state)

	ctx := fmt.tprintf(`{{"message_id":"%d","thread_id":"%d"}}`, f.second, f.thread)
	defer delete(ctx)
	if err := workspace_turn_prepare(&cfg, &state, "hello", ctx); err != "" do testing.fail_now(t, err)

	workspace := harness.session_workspace_dir(session_path)
	defer delete(workspace)
	conversation := read_text(fmt.tprintf("%s/conversation.md", workspace))
	defer delete(conversation)
	testing.expect(t, strings.contains(conversation, "Attached is invoice 1234."))
}
