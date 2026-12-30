package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import harness "../src/harness"
import agent "./agent"
import mailconfig "./config"
import store "./store"

// MiMail's slash commands should match the harness ones: /new must archive the
// session like the CLI (and MiAgent) do, and commands MiMail does not add
// itself must reach the harness instead of failing as unknown.
//
// Runs on its own thread for the same allocator reason as the agent turn test.

Agent_Command_Result :: struct {
	root:            string,
	new_archived:    bool,
	new_file_empty:  bool,
	new_title:       string,
	new_sidecar:     string,
	context_note:    bool,
	unknown_command: bool,
	finished:        bool,
	note:            string,
}

agent_command_worker :: proc(res: ^Agent_Command_Result) {
	root := fmt.aprintf("/tmp/mimail-agent-command-test-%d", time.to_unix_nanoseconds(time.now()))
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
	_ = os.make_directory_all(fmt.tprintf("%s/prompts", config_dir))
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

	st, serr := store.store_open(fmt.tprintf("%s/mimail.db", project))
	if len(serr) > 0 do return
	defer store.store_close(&st)
	account, _ := store.store_insert_account(&st, store.Account_Input{
		address = "milo@example.com", display_name = "Milo", inbox_path = "/tmp/Inbox", archive_path = "/tmp/archive",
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
	// A session holding only an assistant item: `session_name_conversation`
	// finds no user prompts, so /new archives without needing a model call to
	// name the archive. The model endpoint here is unreachable on purpose.
	_ = os.write_entire_file_from_string(app.agent_session_path,
		`{"role":"assistant","content":"earlier answer"}` + "\n")
	if !agent_harness_start(&app) {
		res.note = strings.clone(app.agent_note)
		return
	}
	defer {
		agent_harness_stop(&app)
		agent_sources_clear(&app.agent_sources)
		agent_result_clear(&app.agent_result)
	}

	app.agent_session_title = strings.clone("Old title")
	_ = agent.session_set_name(app.agent_session_path, "Old title")

	// /new: archive the session, then start over in the same session file.
	quick_buf_set(app.agent_input[:], "/new")
	submit_agent(&app)
	for _ in 0 ..< 400 {
		poll_agent(&app)
		if !app.agent_running && !app.agent_new_pending do break
		time.sleep(25 * time.Millisecond)
	}

	entries, derr := os.read_all_directory_by_path(sessions, context.temp_allocator)
	if derr == nil {
		for entry in entries {
			if strings.has_prefix(entry.name, "archive-") && strings.has_suffix(entry.name, ".tar.gz") {
				res.new_archived = true
			}
		}
	}
	if st2, stat_err := os.stat(app.agent_session_path, context.temp_allocator); stat_err != nil {
		res.new_file_empty = true
	} else if st2.size == 0 {
		res.new_file_empty = true
	}
	res.new_title = strings.clone(app.agent_session_title)
	res.new_sidecar = agent.session_title(app.agent_session_path)

	// A harness command MiMail does not add itself must reach the harness.
	quick_buf_set(app.agent_input[:], "/context")
	submit_agent(&app)
	for _ in 0 ..< 400 {
		poll_agent(&app)
		if !app.agent_running && !harness.harness_is_busy(&app.agent_harness) do break
		time.sleep(25 * time.Millisecond)
	}
	for msg in app.agent_view.messages {
		if strings.has_prefix(msg.text, "context:") do res.context_note = true
		if strings.contains(msg.text, "Unknown command") do res.unknown_command = true
	}
	res.finished = true
}

@(test)
test_agent_new_archives_and_harness_commands_are_forwarded :: proc(t: ^testing.T) {
	res := new(Agent_Command_Result)
	defer free(res)
	worker := thread.create_and_start_with_poly_data(res, agent_command_worker)
	if !testing.expect(t, worker != nil, "could not start the test thread") do return
	thread.destroy(worker)
	defer if len(res.root) > 0 do os.remove_all(res.root)

	if !testing.expect(t, res.finished, "the command test did not finish") do return
	testing.expect(t, res.new_archived, "/new must archive the session")
	testing.expect(t, res.new_file_empty, "/new must retire the live session file")
	testing.expect_value(t, res.new_title, "")
	// The remembered title is dropped; with no sidecar entry and no prompts yet
	// the session falls back to its file name.
	testing.expect(t, res.new_sidecar != "Old title", "the old session title must be forgotten")
	testing.expect(t, res.context_note, "/context must reach the harness")
	testing.expect(t, !res.unknown_command, "MiMail must not swallow harness slash commands")
}
