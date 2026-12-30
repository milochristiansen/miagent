package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import harness "../src/harness"
import mailconfig "./config"
import store "./store"

// The MiMail agent gets the standard tools (here a stand-in TGI tool) on top of
// its mail-program tool, and every turn runs with the session workspace seeded
// from the email in context. The turn below cannot reach a model, so it fails
// at the request; everything up to that point still has to be in place.
//
// The body runs on its own thread because the harness worker thread allocates
// with the runtime's default allocator while an odin test runs on a
// rollback-stack allocator; driving a worker straight from the test thread
// frees memory across allocators. Real binaries have no such split.

Agent_Turn_Result :: struct {
	started:      bool,
	note:         string,
	submitted:    bool,
	finished:     bool,
	found_mail:   bool,
	found_probe:  bool,
	found_recall: bool,
	conversation: string,
	attachment:   string,
	workspace:    string,
	root:         string,
}

agent_turn_worker :: proc(res: ^Agent_Turn_Result) {
	root := fmt.aprintf("/tmp/mimail-agent-turn-test-%d", time.to_unix_nanoseconds(time.now()))
	res.root = strings.clone(root)
	config_dir := fmt.aprintf("%s/config", root)
	project := fmt.aprintf("%s/data", root)
	sessions := fmt.aprintf("%s/sessions", root)
	for dir in ([3]string{config_dir, project, sessions}) {
		if os.make_directory_all(dir) != nil && !os.exists(dir) do return
	}

	old_env, had_env := os.lookup_env("MIAGENT_CONFIG_DIR", context.allocator)
	_ = os.set_env("MIAGENT_CONFIG_DIR", config_dir)
	defer {
		if had_env {
			_ = os.set_env("MIAGENT_CONFIG_DIR", old_env)
			delete(old_env)
		} else {
			os.unset_env("MIAGENT_CONFIG_DIR")
		}
	}

	// Minimal install: prompt, a model, and one TGI tool next to the mail tool.
	_ = os.make_directory_all(fmt.tprintf("%s/prompts", config_dir))
	_ = os.make_directory_all(fmt.tprintf("%s/tools", config_dir))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/prompts/SYSTEM.md", config_dir), "test prompt")
	models := `{
		"version": 1,
		"providers": [{
			"id": "local",
			"adapter": "openai-compatible",
			"endpoint": "http://127.0.0.1:1/v1",
			"models": [{"id": "m1", "context_max": 100000}]
		}]
	}`
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/models.json", config_dir), models)
	tool_path := fmt.tprintf("%s/tools/probe-tool", config_dir)
	tool_script := `#!/bin/sh
printf '%s\n' '{"name":"probe-tool","description":"stand-in TGI tool","parameters":{"type":"object"}}'
`
	write_err := os.write_entire_file_from_string(tool_path, tool_script,
		os.Permissions_Read_All + {.Write_User, .Execute_User})
	if write_err != nil do return

	st, serr := store.store_open(fmt.tprintf("%s/mimail.db", project))
	if len(serr) > 0 do return
	defer store.store_close(&st)
	account, _ := store.store_insert_account(&st, store.Account_Input{
		address = "milo@example.com", display_name = "Milo", inbox_path = "/tmp/Inbox", archive_path = "/tmp/archive",
	})
	thread_id, _ := store.store_insert_thread(&st, store.Thread_Input{
		account_id = account, subject_norm = "invoice", last_message_at = 50,
		message_count = 1, unread_count = 1,
	})
	message, _, _ := store.store_insert_message(&st, store.Message_Input{
		account_id = account, thread_id = thread_id, raw_sha256 = "turn-1",
		raw_path = "/tmp/none.eml", subject = "Invoice 1234",
		from_json = `[{"name":"Vendor","address":"vendor@example.com"}]`,
		to_json = `[{"name":"Milo","address":"milo@example.com"}]`,
		received_at = 50, snippet = "attached", body_text = "Please pay invoice 1234.",
		has_attachments = true,
	})
	blob := fmt.tprintf("%s/invoice.txt", root)
	_ = os.write_entire_file_from_string(blob, "TOTAL DUE 99.00\n")
	store.store_insert_attachment(&st, store.Attachment_Input{
		message_id = message, sha256 = "deadbeef", filename = "invoice.txt",
		mime = "text/plain", size_bytes = 17, is_inline = false, blob_path = blob,
	})

	app := Mimail_App{}
	app.db = st
	app.store_ready = true
	app.data_dir = strings.clone(project)
	app.account_id = account
	app.mail_config.model = mailconfig.Model_Selection{
		provider = strings.clone("local"),
		model = strings.clone("m1"),
		effort = strings.clone(""),
	}
	app.agent_session_path = fmt.tprintf("%s/session-1.jsonl", sessions)
	_ = os.write_entire_file_from_string(app.agent_session_path, "")
	app.agent_session_title = strings.clone("Invoice turn")
	app.messages = make([dynamic]Ui_Message, 0, 1)
	append(&app.messages, Ui_Message{
		id = message, account_id = account, thread_id = thread_id, sender = "Vendor",
		address = "vendor@example.com", subject = "Invoice 1234", snippet = "attached",
		body = "Please pay invoice 1234.", priority = "normal",
	})
	app.selected = 0
	app.agent_context_enabled = true
	app.agent_thread_context_enabled = false
	defer {
		agent_harness_stop(&app)
		agent_sources_clear(&app.agent_sources)
		agent_result_clear(&app.agent_result)
	}

	res.started = agent_harness_start(&app)
	if !res.started {
		res.note = strings.clone(app.agent_note)
		return
	}

	ctx := agent_context_json(&app)
	res.submitted = harness.harness_submit_context_files(&app.agent_harness,
		"what is in the attachment?", ctx, nil)
	if !res.submitted do return

	// Discovery may start several subprocesses on a loaded machine; allow
	// enough time for slow CI/development hosts without making a hung turn
	// wait forever.
	for _ in 0 ..< 1200 {
		ev: harness.Event
		for harness.harness_poll_event(&app.agent_harness, &ev) {
			if ev.kind == .Turn_End || ev.kind == .Action_End do res.finished = true
			harness.event_destroy(&ev)
		}
		if res.finished do break
		time.sleep(25 * time.Millisecond)
	}
	if !res.finished do return

	snap := harness.harness_snapshot(&app.agent_harness)
	for tool in snap.tools {
		switch tool.name {
		case "run_mail_program": res.found_mail = true
		case "probe-tool":       res.found_probe = true
		case harness.RECALL_ATTACHMENT_TOOL: res.found_recall = true
		}
	}
	harness.harness_snapshot_destroy(&snap)

	workspace := harness.session_workspace_dir(app.agent_session_path)
	res.workspace = strings.clone(workspace)
	conversation, cerr := os.read_entire_file(fmt.tprintf("%s/conversation.md", workspace), context.allocator)
	if cerr == nil {
		res.conversation = strings.clone(string(conversation))
		delete(conversation)
	}
	attachment, aerr := os.read_entire_file(
		fmt.tprintf("%s/attachments/%d-invoice.txt", workspace, message), context.allocator)
	if aerr == nil {
		res.attachment = strings.clone(string(attachment))
		delete(attachment)
	}
}

@(test)
test_agent_turn_uses_standard_tools_and_seeded_workspace :: proc(t: ^testing.T) {
	res := new(Agent_Turn_Result)
	defer free(res)
	worker := thread.create_and_start_with_poly_data(res, agent_turn_worker)
	if !testing.expect(t, worker != nil, "could not start the turn thread") do return
	thread.destroy(worker)
	defer if len(res.root) > 0 do os.remove_all(res.root)

	if !testing.expect(t, res.started, "the agent harness did not start") do return
	if !testing.expect(t, res.submitted, "the turn was not queued") do return
	if !testing.expect(t, res.finished, "the turn did not finish") do return

	testing.expect(t, res.found_mail, "run_mail_program must stay available")
	testing.expect(t, res.found_probe, "discovered TGI tools must be available")
	testing.expect(t, res.found_recall, "built-in recall tools must still be there")

	if !testing.expect(t, len(res.conversation) > 0, "the workspace was not seeded") do return
	testing.expect(t, strings.contains(res.conversation, "Please pay invoice 1234."))
	testing.expect(t, strings.contains(res.conversation, "Invoice 1234"))
	testing.expect_value(t, res.attachment, "TOTAL DUE 99.00\n")
}
