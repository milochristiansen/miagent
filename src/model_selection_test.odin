package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "harness"

@(test)
test_tab_selection_from_gui_defaults_and_sidecar_persistence :: proc(t: ^testing.T) {
	root := fmt.aprintf("/tmp/miagent-ui-selection-test-%d", time.to_unix_nanoseconds(time.now()))
	defer delete(root)
	defer os.remove_all(root)
	config_dir := fmt.aprintf("%s/config", root)
	defer delete(config_dir)
	project_dir := fmt.aprintf("%s/project", root)
	defer delete(project_dir)
	state_dir := fmt.aprintf("%s/.miagent", project_dir)
	defer delete(state_dir)
	if !testing.expect(t, os.make_directory_all(fmt.tprintf("%s/prompts", config_dir)) == nil) do return
	if !testing.expect(t, os.make_directory_all(state_dir) == nil) do return

	old_env, had_env := os.lookup_env("MIAGENT_CONFIG_DIR", context.allocator)
	defer {
		if had_env {
			_ = os.set_env("MIAGENT_CONFIG_DIR", old_env)
			delete(old_env)
		} else {
			os.unset_env("MIAGENT_CONFIG_DIR")
		}
	}
	_ = os.set_env("MIAGENT_CONFIG_DIR", config_dir)

	models := `{
		"version": 1,
		"providers": [{
			"id": "local",
			"adapter": "openai-compatible",
			"endpoint": "http://127.0.0.1:1/v1",
			"models": [
				{"id": "m1", "context_max": 1111, "efforts": ["low", "high"]},
				{"id": "m2", "context_max": 2222, "efforts": ["low", "high"]}
			]
		}]
	}`
	if !testing.expect(t, os.write_entire_file_from_string(fmt.tprintf("%s/models.json", config_dir), models) == nil) do return
	if !testing.expect(t, os.write_entire_file_from_string(fmt.tprintf("%s/prompts/SYSTEM.md", config_dir), "test system") == nil) do return

	gui_text := strings.concatenate({
		`{"version": 1, "projects": [{"path": "`, project_dir,
		`", "provider": "local", "model": "m1", "effort": "high"}], `,
		`"default_model": {"provider": "local", "model": "m1", "effort": "high"}}`,
	})
	defer delete(gui_text)
	if !testing.expect(t, os.write_entire_file_from_string(fmt.tprintf("%s/gui.json", config_dir), gui_text) == nil) do return

	gui, gui_note := gui_config_load()
	defer gui_config_destroy(&gui)
	testing.expect_value(t, gui_note, "")
	app := App{}
	app.gui = &gui

	p := Project{path = project_dir, active_tab = 0}
	p.tabs = make([dynamic]^Conversation_Tab, 0, 2)
	defer {
		for tab in p.tabs do conversation_tab_destroy(tab)
		delete(p.tabs)
	}
	session1 := fmt.aprintf("%s/session.jsonl", state_dir)
	defer delete(session1)
	first := new(Conversation_Tab)
	conversation_tab_init(first, session1, "First")
	append(&p.tabs, first)

	tab_ensure_runtime(&app, &p, first)
	if !testing.expect(t, first.harness_ready) do return
	sel := harness.harness_selection(&first.harness)
	defer {
		delete(sel.provider)
		delete(sel.model)
		delete(sel.effort)
	}
	testing.expect_value(t, sel.provider, "local")
	testing.expect_value(t, sel.model, "m1")
	testing.expect_value(t, sel.effort, "high")
	testing.expect_value(t, first.view.model, "m1")
	testing.expect_value(t, first.view.context_limit, 1111)

	// Changing the pills updates the harness, gui.json, and the session sidecar.
	if err := app_tab_set_selection(&app, &p, first, "local", "m2", "low"); err != "" {
		testing.fail_now(t, err)
	}
	sel2 := harness.harness_selection(&first.harness)
	defer {
		delete(sel2.provider)
		delete(sel2.model)
		delete(sel2.effort)
	}
	testing.expect_value(t, sel2.model, "m2")
	testing.expect_value(t, sel2.effort, "low")
	testing.expect_value(t, first.view.model, "m2")
	testing.expect_value(t, first.view.context_limit, 2222)

	reloaded, reload_note := gui_config_load()
	defer gui_config_destroy(&reloaded)
	testing.expect_value(t, reload_note, "")
	project_sel, found := gui_selection_project(&reloaded, project_dir)
	testing.expect(t, found)
	testing.expect_value(t, project_sel.model, "m2")
	testing.expect_value(t, project_sel.effort, "low")
	delete(project_sel.provider); delete(project_sel.model); delete(project_sel.effort)
	default_sel, dfound := gui_selection_default(&reloaded)
	testing.expect(t, dfound)
	testing.expect_value(t, default_sel.model, "m2")
	delete(default_sel.provider); delete(default_sel.model); delete(default_sel.effort)

	sidecar, sfound := project_session_selection_get(&p, session1)
	defer session_selection_destroy(&sidecar)
	testing.expect(t, sfound)
	testing.expect_value(t, sidecar.model, "m2")
	testing.expect_value(t, sidecar.effort, "low")

	// A new session falls back to the project default from gui.json.
	session2 := fmt.aprintf("%s/session-2.jsonl", state_dir)
	defer delete(session2)
	second := new(Conversation_Tab)
	conversation_tab_init(second, session2, "Second")
	append(&p.tabs, second)
	tab_ensure_runtime(&app, &p, second)
	if !testing.expect(t, second.harness_ready) do return
	sel3 := harness.harness_selection(&second.harness)
	defer {
		delete(sel3.provider)
		delete(sel3.model)
		delete(sel3.effort)
	}
	testing.expect_value(t, sel3.model, "m2")

	// An existing session's sidecar override wins over the project default.
	third_path := fmt.aprintf("%s/session-3.jsonl", state_dir)
	defer delete(third_path)
	if serr := project_session_selection_set(&p, third_path, "local", "m1", "high"); serr != "" {
		testing.fail_now(t, serr)
	}
	third := new(Conversation_Tab)
	conversation_tab_init(third, third_path, "Third")
	append(&p.tabs, third)
	tab_ensure_runtime(&app, &p, third)
	if !testing.expect(t, third.harness_ready) do return
	sel4 := harness.harness_selection(&third.harness)
	defer {
		delete(sel4.provider)
		delete(sel4.model)
		delete(sel4.effort)
	}
	testing.expect_value(t, sel4.model, "m1")
	testing.expect_value(t, sel4.effort, "high")

	// Names-file save preserves session selections.
	if nerr := project_session_names_save(&p); nerr != "" do testing.fail_now(t, nerr)
	again, afound := project_session_selection_get(&p, third_path)
	defer session_selection_destroy(&again)
	testing.expect(t, afound)
	testing.expect_value(t, again.model, "m1")
}
