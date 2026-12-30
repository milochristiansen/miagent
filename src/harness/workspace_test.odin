package harness

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// --- tool discovery + working directory ------------------------------------

@(test)
test_auto_discovery_merges_provider_tools :: proc(t: ^testing.T) {
	root := fmt.aprintf("/tmp/miagent-auto-merge-test-%d", time.to_unix_nanoseconds(time.now()))
	defer delete(root)
	if !testing.expectf(t, os.make_directory_all(root) == nil, "creating %s", root) do return
	defer os.remove_all(root)

	h: Harness
	h.options.tool_discovery = .Auto
	h.options.tool_provider = test_tool_provider
	calls := 0
	h.options.tool_user_data = &calls
	cfg := Config{
		project_dir = strings.clone(root),
		config_dir = strings.clone(root),
		state_dir = join_path(root, STATE_DIR),
		env = make(map[string]string, 0),
	}
	defer config_destroy(&cfg)

	tools, warnings := h_discover_tools(&h, &cfg, nil)
	defer tools_destroy(&tools)
	defer delete(warnings)
	testing.expect_value(t, calls, 1)
	testing.expect(t, strings.contains(warnings, "provider warning"))
	if !testing.expect_value(t, len(tools), 3) do return
	testing.expect_value(t, tools[0].name, "mail.search")
	testing.expect_value(t, tools[1].name, RECALL_ATTACHMENT_TOOL)
	testing.expect_value(t, tools[2].name, RECALL_OUTPUT_TOOL)
}

@(test)
test_tgi_tool_runs_in_the_working_dir_option :: proc(t: ^testing.T) {
	root := fmt.aprintf("/tmp/miagent-working-dir-test-%d", time.to_unix_nanoseconds(time.now()))
	defer delete(root)
	if !testing.expectf(t, os.make_directory_all(root) == nil, "creating %s", root) do return
	defer os.remove_all(root)

	workspace := join_path(root, "workspace")
	defer delete(workspace)
	if !testing.expect(t, os.make_directory_all(workspace) == nil) do return
	tool_path := join_path(root, "pwd-tool")
	defer delete(tool_path)
	if err := os.write_entire_file_from_string(tool_path, "#!/bin/sh\npwd -P\n",
		os.Permissions_Read_All + {.Write_User, .Execute_User}); err != nil {
		testing.fail_now(t, fmt.aprintf("writing tool: %v", err))
	}

	cfg := Config{
		project_dir = join_path(root, "project"),
		config_dir = strings.clone(root),
		state_dir = join_path(root, "state"),
		session_path = join_path(root, "session.jsonl"),
		env = make(map[string]string, 0),
	}
	defer config_destroy(&cfg)
	if !testing.expect(t, os.make_directory_all(cfg.state_dir) == nil) do return

	h := Harness{}
	h.options.working_dir = strings.clone(workspace)
	defer {
		delete(h.options.working_dir)
		for &ev in h.events do event_destroy(&ev)
		delete(h.events)
	}
	tool := Tool{name = strings.clone("pwd-tool"), exec_path = strings.clone(tool_path), kind = .TGI}
	defer tool_destroy(&tool)

	res := run_tool(&h, &cfg, &tool, "call-1", "{}")
	defer {
		delete(res.stdout)
		delete(res.stderr)
		delete(res.err)
	}
	testing.expect_value(t, res.code, 0)
	testing.expect_value(t, strings.trim_space(res.stdout), workspace)
}

// --- turn_prepare -----------------------------------------------------------

Turn_Prepare_Probe :: struct {
	calls:  int,
	prompt: string,
	ctx:    string,
	fail:   bool,
}

turn_prepare_probe :: proc(config: ^Config, user_data: rawptr, prompt, ctx: string) -> string {
	probe := cast(^Turn_Prepare_Probe)user_data
	probe.calls += 1
	delete(probe.prompt)
	delete(probe.ctx)
	probe.prompt = strings.clone(prompt)
	probe.ctx = strings.clone(ctx)
	_ = config
	if probe.fail do return strings.clone("workspace seed failed")
	return ""
}

@(test)
test_turn_prepare_hook_runs_and_can_abort_the_turn :: proc(t: ^testing.T) {
	root := fmt.aprintf("/tmp/miagent-turn-prepare-test-%d", time.to_unix_nanoseconds(time.now()))
	config_dir := fmt.aprintf("%s/config", root)
	project := fmt.aprintf("%s/project", root)
	defer delete(root)
	defer delete(config_dir)
	defer delete(project)
	defer os.remove_all(root)
	if !testing.expect(t, os.make_directory_all(fmt.tprintf("%s/prompts", config_dir)) == nil) do return
	if !testing.expect(t, os.make_directory_all(project) == nil) do return
	old_env, had_env := test_use_config_dir(config_dir)
	defer test_restore_config_dir(old_env, had_env)

	models := `{
		"version": 1,
		"providers": [{
			"id": "local",
			"adapter": "openai-compatible",
			"endpoint": "http://127.0.0.1:1/v1",
			"models": [{"id": "m1", "context_max": 1000}]
		}]
	}`
	if ferr := write_fixture(project, config_dir, models); ferr != "" do testing.fail_now(t, ferr)
	if !testing.expect(t, os.write_entire_file_from_string(fmt.tprintf("%s/prompts/SYSTEM.md", config_dir), "test system prompt") == nil) do return

	probe := Turn_Prepare_Probe{fail = true}
	h: Harness
	defer {
		for &ev in h.events do event_destroy(&ev)
		delete(h.events)
		delete(h.options.instructions)
		delete(h.options.working_dir)
		delete(probe.prompt)
		delete(probe.ctx)
		config_destroy(&h.config)
		session_destroy(&h.session)
	}
	h.config = config_load_for(project)
	sel := selection_make("local", "m1", "")
	defer selection_destroy(&sel)
	if err := config_apply_selection(&h.config, sel); err != "" do testing.fail_now(t, err)
	session_path := join_path(project, "session.jsonl")
	defer delete(session_path)
	h.session = session_init(session_path)

	h.options.turn_prepare = turn_prepare_probe
	h.options.turn_prepare_data = &probe

	h_run_prompt(&h, "hello", nil, `{"message_id":7}`)

	testing.expect_value(t, probe.calls, 1)
	testing.expect_value(t, probe.prompt, "hello")
	testing.expect_value(t, probe.ctx, `{"message_id":7}`)
	// The failed hook aborts before any session item is appended, and the
	// reported error reaches the event stream.
	testing.expect_value(t, len(h.session.items), 0)
	found_error := false
	found_action_end := false
	for ev in h.events {
		if ev.kind == .Error && strings.contains(ev.text, "workspace seed failed") do found_error = true
		if ev.kind == .Action_End do found_action_end = true
	}
	testing.expect(t, found_error)
	testing.expect(t, found_action_end)
}

// --- session workspace ------------------------------------------------------

@(test)
test_session_workspace_dir_sits_beside_the_session :: proc(t: ^testing.T) {
	dir := fmt.aprintf("/tmp/miagent-workspace-path-test-%d", time.to_unix_nanoseconds(time.now()))
	defer delete(dir)
	session_path := join_path(dir, "session.jsonl")
	defer delete(session_path)
	workspace := session_workspace_dir(session_path)
	defer delete(workspace)
	testing.expect_value(t, workspace, join_path(join_path(dir, WORKSPACE_DIR), "session"))
}

@(test)
test_workspace_archives_and_restores_with_the_session :: proc(t: ^testing.T) {
	dir := fmt.aprintf("/tmp/miagent-workspace-archive-test-%d", time.to_unix_nanoseconds(time.now()))
	defer delete(dir)
	if !testing.expectf(t, os.make_directory_all(dir) == nil, "creating %s", dir) do return
	defer os.remove_all(dir)

	session_path := join_path(dir, "session.jsonl")
	defer delete(session_path)
	workspace := session_workspace_dir(session_path)
	defer delete(workspace)
	notes_dir := join_path(workspace, "attachments")
	defer delete(notes_dir)
	scratch_dir := join_path(join_path(workspace, STATE_DIR), "tmp")
	defer delete(scratch_dir)
	if !testing.expect(t, os.make_directory_all(notes_dir) == nil) do return
	if !testing.expect(t, os.make_directory_all(scratch_dir) == nil) do return
	if !testing.expect(t, os.write_entire_file_from_string(join_path(workspace, "conversation.md"), "hello email") == nil) do return
	if !testing.expect(t, os.write_entire_file_from_string(join_path(notes_dir, "invoice.txt"), "INVOICE") == nil) do return
	// Harness scratch inside the workspace is not session content.
	if !testing.expect(t, os.write_entire_file_from_string(join_path(scratch_dir, "scratch"), "junk") == nil) do return

	entries := make([dynamic]Archive_Entry, 0, 8)
	defer {
		for &e in entries {
			delete(e.name)
			delete(e.content)
		}
		delete(entries)
	}
	if werr := archive_collect_workspace(session_path, &entries); werr != "" do testing.fail_now(t, werr)
	if !testing.expect_value(t, len(entries), 2) do return
	testing.expect_value(t, entries[0].name, "workspace/conversation.md")
	testing.expect_value(t, entries[1].name, "workspace/attachments/invoice.txt")

	// Pack a bundle holding a session file and the workspace, then load it into
	// a harness whose current workspace must be replaced.
	session_content := `{"role":"user","content":"from archive"}` + "\n"
	bundle_entries := make([dynamic]Archive_Entry, 0, 4)
	defer {
		for &e in bundle_entries {
			delete(e.name)
			delete(e.content)
		}
		delete(bundle_entries)
	}
	append(&bundle_entries, Archive_Entry{name = strings.clone("session.jsonl"), content = strings.clone(session_content)})
	append(&bundle_entries, Archive_Entry{name = strings.clone("workspace/conversation.md"), content = strings.clone("archived email")})
	append(&bundle_entries, Archive_Entry{name = strings.clone("workspace/attachments/invoice.txt"), content = strings.clone("ARCHIVED INVOICE")})
	target := join_path(dir, "archive-test.tar.gz")
	defer delete(target)
	if err := archive_pack(target, nil, bundle_entries[:]); err != "" do testing.fail_now(t, err)

	h := Harness{}
	h.session = session_init(session_path)
	defer session_destroy(&h.session)
	defer {
		for &ev in h.events do event_destroy(&ev)
		delete(h.events)
	}
	if err := cmd_load_target(&h, target); err != "" do testing.fail_now(t, err)

	restored_conversation := join_path(workspace, "conversation.md")
	defer delete(restored_conversation)
	restored_attachment := join_path(notes_dir, "invoice.txt")
	defer delete(restored_attachment)
	data, rerr := os.read_entire_file(restored_conversation, context.allocator)
	if !testing.expectf(t, rerr == nil, "reading restored conversation: %v", rerr) do return
	defer delete(data)
	testing.expect_value(t, string(data), "archived email")
	att_data, aerr := os.read_entire_file(restored_attachment, context.allocator)
	if !testing.expectf(t, aerr == nil, "reading restored attachment: %v", aerr) do return
	defer delete(att_data)
	testing.expect_value(t, string(att_data), "ARCHIVED INVOICE")
	// The restored workspace replaces the live one: files the archive did not
	// carry are gone.
	testing.expect(t, os.exists(workspace))
	testing.expect(t, !os.exists(join_path(workspace, "attachments/other.txt")))
}

@(test)
test_archive_rejects_unsafe_workspace_entries :: proc(t: ^testing.T) {
	dir := fmt.aprintf("/tmp/miagent-workspace-unsafe-test-%d", time.to_unix_nanoseconds(time.now()))
	defer delete(dir)
	if !testing.expectf(t, os.make_directory_all(dir) == nil, "creating %s", dir) do return
	defer os.remove_all(dir)

	session_path := join_path(dir, "session.jsonl")
	defer delete(session_path)
	target := join_path(dir, "evil.tar.gz")
	defer delete(target)
	entries := make([]Archive_Entry, 2)
	entries[0] = Archive_Entry{name = strings.clone("session.jsonl"), content = strings.clone("{}\n")}
	entries[1] = Archive_Entry{name = strings.clone("workspace/../escape.txt"), content = strings.clone("nope")}
	defer archive_entries_destroy(entries)
	if err := archive_pack(target, nil, entries); err != "" do testing.fail_now(t, err)

	h := Harness{}
	h.session = session_init(session_path)
	defer session_destroy(&h.session)
	defer {
		for &ev in h.events do event_destroy(&ev)
		delete(h.events)
	}
	err := cmd_load_target(&h, target)
	testing.expect(t, strings.contains(err, "unsafe workspace entry"))
	delete(err)
}
