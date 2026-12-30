package harness

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// These tests point the process env at a temp config directory. The harness
// test target runs single-threaded so this cannot race reload_test.odin, which
// uses the same variable for the same reason.
test_use_config_dir :: proc(config_dir: string) -> (old: string, had_old: bool) {
	old, had_old = os.lookup_env(CONFIG_DIR_ENV, context.allocator)
	_ = os.set_env(CONFIG_DIR_ENV, config_dir)
	return
}

test_restore_config_dir :: proc(old: string, had_old: bool) {
	if had_old {
		_ = os.set_env(CONFIG_DIR_ENV, old)
		delete(old)
	} else {
		os.unset_env(CONFIG_DIR_ENV)
	}
}

write_fixture :: proc(project, config_dir, models_json: string) -> string {
	state := fmt.aprintf("%s/.miagent", project)
	defer delete(state)
	if err := os.make_directory_all(state); err != nil && !os.exists(state) {
		return fmt.aprintf("creating %s: %v", state, err)
	}
	if err := os.make_directory_all(config_dir); err != nil && !os.exists(config_dir) {
		return fmt.aprintf("creating %s: %v", config_dir, err)
	}
	if len(models_json) > 0 {
		if err := os.write_entire_file_from_string(fmt.tprintf("%s/models.json", config_dir), models_json); err != nil {
			return fmt.aprintf("writing models.json: %v", err)
		}
	}
	return ""
}

@(test)
test_models_json_parses_static_providers_and_rejects_unknown_keys :: proc(t: ^testing.T) {
	root := fmt.aprintf("/tmp/miagent-models-test-%d", time.to_unix_nanoseconds(time.now()))
	config_dir := fmt.aprintf("%s/config", root)
	defer delete(root)
	defer delete(config_dir)
	defer os.remove_all(root)
	if !testing.expect(t, os.make_directory_all(root) == nil) do return
	old_env, had_env := test_use_config_dir(config_dir)
	defer test_restore_config_dir(old_env, had_env)

	text := `{
		"version": 1,
		"selection": {"provider": "nope", "model": "nope"},
		"providers": [
			{
				"id": "deepseek",
				"label": "DeepSeek",
				"adapter": "openai-compatible",
				"endpoint": "https://api.deepseek.com/v1",
				"api_key_env": "TEST_DEEPSEEK_KEY",
				"headers": {"X-Vendor": "yes"},
				"models": [
					{"id": "deepseek-chat", "context_max": 128000, "efforts": ["low", "medium"]}
				]
			},
			{
				"id": "opencode-go",
				"adapter": "opencode-go",
				"api_key_env": "TEST_OPENCODE_KEY"
			}
		]
	}`
	if ferr := write_fixture(root, config_dir, text); ferr != "" {
		testing.fail_now(t, ferr)
	}
	_ = os.set_env("TEST_DEEPSEEK_KEY", "sk-test")
	defer os.unset_env("TEST_DEEPSEEK_KEY")

	cfg := config_load_for(root)
	defer config_destroy(&cfg)
	testing.expect(t, strings.contains(cfg.registry_notes, "unknown top-level key"))
	testing.expect_value(t, len(cfg.providers), 2)
	if len(cfg.providers) != 2 do return

	p := &cfg.providers[0]
	testing.expect_value(t, p.id, "deepseek")
	testing.expect_value(t, p.label, "DeepSeek")
	testing.expect_value(t, p.adapter, Adapter_Id.Openai_Compatible)
	testing.expect_value(t, p.api_key_resolved, "sk-test")
	testing.expect_value(t, len(p.catalog), 1)
	testing.expect_value(t, p.catalog[0].context_max, 128000)
	testing.expect(t, p.catalog[0].efforts_known)
	testing.expect_value(t, len(p.catalog[0].efforts), 2)

	q := &cfg.providers[1]
	testing.expect_value(t, q.adapter, Adapter_Id.Opencode_Go)
	testing.expect(t, q.auto_models)
	testing.expect(t, !cfg.has_selection)
	testing.expect_value(t, cfg.context_limit, 0)
}

@(test)
test_selection_resolution_and_derived_config :: proc(t: ^testing.T) {
	root := fmt.aprintf("/tmp/miagent-selection-test-%d", time.to_unix_nanoseconds(time.now()))
	config_dir := fmt.aprintf("%s/config", root)
	defer delete(root)
	defer delete(config_dir)
	defer os.remove_all(root)
	if !testing.expect(t, os.make_directory_all(root) == nil) do return
	old_env, had_env := test_use_config_dir(config_dir)
	defer test_restore_config_dir(old_env, had_env)

	text := `{
		"version": 1,
		"providers": [{
			"id": "local",
			"adapter": "openai-compatible",
			"endpoint": "http://127.0.0.1:9999/v1",
			"models": [{
				"id": "m1",
				"context_max": 64000,
				"efforts": ["low", "high"]
			}]
		}]
	}`
	if ferr := write_fixture(root, config_dir, text); ferr != "" {
		testing.fail_now(t, ferr)
	}

	cfg := config_load_for(root)
	defer config_destroy(&cfg)

	sel := selection_make("local", "m1", "high")
	defer selection_destroy(&sel)
	if err := config_apply_selection(&cfg, sel); err != "" {
		testing.fail_now(t, err)
	}
	testing.expect_value(t, cfg.provider_id, "local")
	testing.expect_value(t, cfg.model, "m1")
	testing.expect_value(t, cfg.context_limit, 64000)
	testing.expect_value(t, cfg.base_url, "http://127.0.0.1:9999/v1")
	testing.expect_value(t, cfg.api_key, "")
	testing.expect_value(t, cfg.reasoning_effort, "high")

	bad := selection_make("local", "m1", "ultra")
	defer selection_destroy(&bad)
	testing.expect(t, strings.contains(config_apply_selection(&cfg, bad), "not supported"))
	// A failed change leaves the previous selection intact.
	testing.expect_value(t, cfg.model, "m1")

	ref, rerr := resolve_model_ref(cfg.providers, "local/m1")
	defer selection_destroy(&ref)
	testing.expect_value(t, rerr, "")
	testing.expect_value(t, ref.provider, "local")
	testing.expect_value(t, ref.model, "m1")

	bare, berr := resolve_model_ref(cfg.providers, "m1")
	defer selection_destroy(&bare)
	testing.expect_value(t, berr, "")
	testing.expect_value(t, bare.provider, "local")
}

@(test)
test_project_models_json_overrides_and_unknown_adapter :: proc(t: ^testing.T) {
	root := fmt.aprintf("/tmp/miagent-merge-test-%d", time.to_unix_nanoseconds(time.now()))
	config_dir := fmt.aprintf("%s/config", root)
	state := fmt.aprintf("%s/.miagent", root)
	defer delete(root)
	defer delete(config_dir)
	defer delete(state)
	defer os.remove_all(root)
	if !testing.expect(t, os.make_directory_all(root) == nil) do return
	old_env, had_env := test_use_config_dir(config_dir)
	defer test_restore_config_dir(old_env, had_env)

	global := `{
		"version": 1,
		"providers": [
			{"id": "p1", "adapter": "openai-compatible", "endpoint": "http://a/v1",
			 "models": [{"id": "m1", "context_max": 1000}, {"id": "m2", "context_max": 2000}]},
			{"id": "bad", "adapter": "does-not-exist", "models": []}
		]
	}`
	project := `{
		"providers": [
			{"id": "p1", "labelless": true,
			 "models": [{"id": "m1", "context_max": 4000}]}
		]
	}`
	if ferr := write_fixture(root, config_dir, global); ferr != "" {
		testing.fail_now(t, ferr)
	}
	if !testing.expect(t, os.write_entire_file_from_string(fmt.tprintf("%s/models.json", state), project) == nil) do return

	cfg := config_load_for(root)
	defer config_destroy(&cfg)
	testing.expect_value(t, len(cfg.providers), 1)
	if len(cfg.providers) != 1 do return
	testing.expect(t, strings.contains(cfg.registry_notes, "unknown adapter"))
	p := &cfg.providers[0]
	testing.expect_value(t, len(p.catalog), 2)
	testing.expect_value(t, p.catalog[0].context_max, 4000)
	testing.expect_value(t, p.catalog[1].context_max, 2000)
}

@(test)
test_opencode_model_list_parsing_and_cache :: proc(t: ^testing.T) {
	payload := `{
		"object": "list",
		"data": [
			{"id": "gpt-5.6-luna", "name": "Luna", "type": "chat",
			 "limit": {"context": 400000, "output": 128000},
			 "capabilities": {"tools": {"supported": true}, "reasoning": {"supported": true, "effort": ["low", "high"]}},
			 "api": {"responses": {"base_url": "https://opencode.ai/inference/go/openai/v1"}}},
			{"id": "glm-5.3", "name": "GLM", "type": "chat",
			 "limit": {"context": 128000, "output": 8192},
			 "capabilities": {"tools": {"supported": true}, "reasoning": {"supported": false}},
			 "api": {"chat-completions": {"base_url": "https://opencode.ai/inference/go/openai/v1"}}},
			{"id": "some-decision", "name": "Decision", "type": "decision"},
			{"id": "no-tools", "name": "No tools", "type": "chat", "capabilities": {"tools": {"supported": false}}},
			{"id": "metadata-less"}
		]
	}`
	models, err := opencode_parse_models(payload, nil)
	defer discovered_models_destroy(models)
	testing.expect_value(t, err, "")
	if len(models) != 2 {
		testing.fail_now(t, fmt.aprintf("expected 2 chat models, got %d", len(models)))
	}
	testing.expect_value(t, models[0].id, "gpt-5.6-luna")
	testing.expect_value(t, models[0].context_max, 400000)
	testing.expect_value(t, len(models[0].efforts), 2)
	testing.expect_value(t, models[1].id, "glm-5.3")
	testing.expect(t, models[1].efforts_known && len(models[1].efforts) == 0)

	// Session affinity ids are stable and path-specific.
	a := session_id_for_path("/tmp/s1.jsonl")
	b := session_id_for_path("/tmp/s1.jsonl")
	c := session_id_for_path("/tmp/s2.jsonl")
	defer delete(a)
	defer delete(b)
	defer delete(c)
	testing.expect(t, strings.has_prefix(a, "ms-"))
	testing.expect_value(t, a, b)
	testing.expect(t, a != c)
}

@(test)
test_adapter_urls_and_headers :: proc(t: ^testing.T) {
	p := Provider_Spec{
		id = strings.clone("oc"),
		adapter = .Opencode_Go,
		auth = strings.clone("bearer"),
	}
	defer provider_spec_destroy(&p)
	testing.expect_value(t, adapter_inference_url(&p), "https://opencode.ai/inference/go/openai/v1/responses")
	testing.expect_value(t, adapter_models_url(&p), "https://opencode.ai/inference/go/v1/models")

	q := Provider_Spec{
		id = strings.clone("local"),
		adapter = .Openai_Compatible,
		endpoint = strings.clone("http://127.0.0.1:1234/v1/"),
		auth = strings.clone("bearer"),
	}
	defer provider_spec_destroy(&q)
	testing.expect_value(t, adapter_inference_url(&q), "http://127.0.0.1:1234/v1/responses")
	testing.expect_value(t, adapter_models_url(&q), "http://127.0.0.1:1234/v1/models")

	cfg := Config{}
	ctx := Call_Context{cfg = &cfg, provider = &p, api_key = "secret", session_id = "ms-abc"}
	headers, herr := request_headers(&ctx, true)
	defer free_headers(headers)
	testing.expect_value(t, herr, "")
	found_auth := false
	found_session := false
	found_accept := false
	for h in headers {
		if h.name == "Authorization" && h.value == "Bearer secret" do found_auth = true
		if h.name == "x-opencode-session" && h.value == "ms-abc" do found_session = true
		if h.name == "Accept" && h.value == "text/event-stream" do found_accept = true
	}
	testing.expect(t, found_auth && found_session && found_accept)

	dctx := Discovery_Context{cfg = &cfg, provider = &p, api_key = "secret"}
	dheaders, derr := discovery_headers(&dctx)
	defer free_headers(dheaders)
	testing.expect_value(t, derr, "")
	for h in dheaders {
		testing.expect(t, !strings.equal_fold(h.name, "x-opencode-session"))
	}
	// Static header templates reject CR/LF.
	bad := Header{name = "X-Test", value = "a\r\nb"}
	testing.expect(t, header_valid(bad.name, bad.value) != "")

	// Provider key resolution: env reference wins; the value is not stored in
	// models.json when an env name is configured.
	p2 := Provider_Spec{id = strings.clone("k"), api_key_env = strings.clone("TEST_KEY_ENV")}
	defer provider_spec_destroy(&p2)
	_ = os.set_env("TEST_KEY_ENV", "from-env")
	defer os.unset_env("TEST_KEY_ENV")
	cfg2 := Config{}
	resolved := resolve_provider_key(&cfg2, &p2)
	defer delete(resolved)
	testing.expect_value(t, resolved, "from-env")
}

@(test)
test_json_array_helper_and_merge_free :: proc(t: ^testing.T) {
	// Guard against regressions in the JSON merge path used by project
	// overrides: cloned values must be independently destroyable.
	g := `{"version":1,"providers":[{"id":"p","adapter":"openai-compatible","endpoint":"http://x","models":[{"id":"m","context_max":10}]}]}`
	pv := `{"providers":[{"id":"p","models":[{"id":"m","context_max":20}]}]}`
	gval, gerr := json.parse_string(g)
	testing.expect_value(t, gerr, nil)
	defer json.destroy_value(gval)
	pval, perr := json.parse_string(pv)
	testing.expect_value(t, perr, nil)
	defer json.destroy_value(pval)
	go, _ := jobj(gval)
	po, _ := jobj(pval)
	merged := merge_registry_objects(go, po)
	defer json.destroy_value(merged)
	mo, _ := jobj(merged)
	arr, _ := jarr(jget(mo, "providers"))
	prov, _ := jobj(arr[0])
	models, _ := jarr(jget(prov, "models"))
	m, _ := jobj(models[0])
	testing.expect_value(t, int(jint(jget(m, "context_max"))), 20)
}

// A provider that declares "none" as a level must be able to select it: it is a
// real effort value ("reasoning off"), not the "omit the field" default.
@(test)
test_explicit_none_effort_is_preserved_and_selectable :: proc(t: ^testing.T) {
	root := fmt.aprintf("/tmp/miagent-effort-test-%d", time.to_unix_nanoseconds(time.now()))
	config_dir := fmt.aprintf("%s/config", root)
	defer delete(root)
	defer delete(config_dir)
	defer os.remove_all(root)
	if !testing.expect(t, os.make_directory_all(root) == nil) do return
	old_env, had_env := test_use_config_dir(config_dir)
	defer test_restore_config_dir(old_env, had_env)

	text := `{
		"version": 1,
		"providers": [{
			"id": "local",
			"adapter": "openai-compatible",
			"endpoint": "http://127.0.0.1:9/v1",
			"models": [{"id": "m1", "context_max": 1000, "efforts": ["none", "low", "max"]}]
		}]
	}`
	if ferr := write_fixture(root, config_dir, text); ferr != "" do testing.fail_now(t, ferr)

	cfg := config_load_for(root)
	defer config_destroy(&cfg)
	if len(cfg.providers) != 1 do testing.fail_now(t, "provider did not load")
	efforts := cfg.providers[0].catalog[0].efforts
	if !testing.expect_value(t, len(efforts), 3) do return
	testing.expect_value(t, efforts[0], "none")
	testing.expect_value(t, efforts[1], "low")

	sel := selection_make("local", "m1", "none")
	defer selection_destroy(&sel)
	if err := config_apply_selection(&cfg, sel); err != "" do testing.fail_now(t, err)
	testing.expect_value(t, cfg.reasoning_effort, "none")

	// "default" still means "omit the field".
	def := selection_make("local", "m1", "default")
	defer selection_destroy(&def)
	if err := config_apply_selection(&cfg, def); err != "" do testing.fail_now(t, err)
	testing.expect_value(t, cfg.reasoning_effort, "")
}
