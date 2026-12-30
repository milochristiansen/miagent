// Model discovery cache + refresh. Discovery results are runtime state and live
// under the XDG cache directory, never in models.json.
package harness

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import jsonutil "../../shared/jsonutil"

DISCOVERY_CACHE_VERSION :: 1
DISCOVERY_TTL_SECONDS :: 24 * 60 * 60

discovery_cache_dir :: proc() -> string {
	base := os.get_env("XDG_CACHE_HOME", context.temp_allocator)
	if len(base) == 0 || base[0] != '/' {
		home, err := os.user_home_dir(context.temp_allocator)
		if err != nil || len(home) == 0 do home = "."
		return fmt.aprintf("%s/.cache/miagent/models", home)
	}
	for len(base) > 0 && base[len(base) - 1] == '/' do base = base[:len(base) - 1]
	return fmt.aprintf("%s/miagent/models", base)
}

discovery_cache_path :: proc(provider_id: string) -> string {
	dir := discovery_cache_dir()
	defer delete(dir)
	return fmt.aprintf("%s/%s.json", dir, provider_id)
}

discovery_models_to_json :: proc(models: []Model_Spec) -> json.Value {
	arr := make(json.Array, 0)
	for m in models {
		o := make(json.Object)
		obj_set(&o, "id", str_value(m.id))
		obj_set(&o, "label", str_value(m.label))
		obj_set(&o, "context_max", json.Integer(m.context_max))
		obj_set(&o, "max_output", json.Integer(m.max_output))
		obj_set(&o, "efforts_known", json.Boolean(m.efforts_known))
		eff := make(json.Array, len(m.efforts))
		for e, i in m.efforts do eff[i] = str_value(e)
		obj_set(&o, "efforts", eff)
		append(&arr, o)
	}
	return arr
}

discovery_cache_save :: proc(provider_id: string, models: []Model_Spec, fetched_at: i64) -> string {
	dir := discovery_cache_dir()
	defer delete(dir)
	if err := os.make_directory_all(dir); err != nil && !os.exists(dir) {
		return fmt.aprintf("creating %s: %v", dir, err)
	}
	root := make(json.Object)
	obj_set(&root, "version", json.Integer(DISCOVERY_CACHE_VERSION))
	obj_set(&root, "provider", str_value(provider_id))
	obj_set(&root, "fetched_at", json.Integer(fetched_at))
	obj_set(&root, "models", discovery_models_to_json(models))
	data, jerr := json.marshal(root, {sort_maps_by_key = true})
	json.destroy_value(root)
	if jerr != nil do return "encoding model cache failed"
	defer delete(data)

	path := discovery_cache_path(provider_id)
	defer delete(path)
	tmp := fmt.aprintf("%s.tmp-%d", path, os.get_pid())
	defer delete(tmp)
	if err := os.write_entire_file(tmp, data); err != nil {
		return fmt.aprintf("writing %s: %v", tmp, err)
	}
	if err := os.rename(tmp, path); err != nil {
		os.remove(tmp)
		return fmt.aprintf("replacing %s: %v", path, err)
	}
	return ""
}

discovery_cache_load :: proc(provider_id: string) -> (models: []Model_Spec, fetched_at: i64, ok: bool) {
	path := discovery_cache_path(provider_id)
	defer delete(path)
	if !os.exists(path) do return nil, 0, false
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return nil, 0, false
	defer delete(data)
	root_val, perr := json.parse_string(string(data))
	if perr != nil do return nil, 0, false
	defer json.destroy_value(root_val)
	root, rok := jobj(root_val)
	if !rok do return nil, 0, false
	fetched_at = jsonutil.integer(jget(root, "fetched_at"))
	arr, aok := jarr(jget(root, "models"))
	if !aok do return nil, 0, false
	out := make([dynamic]Model_Spec, 0, len(arr))
	for raw in arr {
		obj, ook := jobj(raw)
		if !ook do continue
		m := Model_Spec{enabled = true, discovered = true}
		m.id = strings.clone(jstr(jget(obj, "id")))
		if len(m.id) == 0 {
			model_spec_destroy(&m)
			continue
		}
		label := jstr(jget(obj, "label"))
		m.label = strings.clone(len(label) > 0 ? label : m.id)
		m.context_max = int(jsonutil.integer(jget(obj, "context_max")))
		m.max_output = int(jsonutil.integer(jget(obj, "max_output")))
		m.efforts_known = jsonutil.boolean(jget(obj, "efforts_known"))
		if eff, eok := jarr(jget(obj, "efforts")); eok {
			es := make([dynamic]string, 0, len(eff))
			for ev in eff {
				e := normalize_effort(jstr(ev))
				if len(e) > 0 do append(&es, e)
			}
			m.efforts = es[:]
		}
		append(&out, m)
	}
	return out[:], fetched_at, true
}

provider_attach_cached_discovery :: proc(c: ^Config, p: ^Provider_Spec) {
	models, fetched_at, ok := discovery_cache_load(p.id)
	if !ok do return
	p.discovered = models
	p.discovery_at = fetched_at
	p.discovery_loaded = true
}

discovery_cache_stale :: proc(fetched_at: i64) -> bool {
	if fetched_at <= 0 do return true
	now := time.to_unix_seconds(time.now())
	return now - fetched_at > DISCOVERY_TTL_SECONDS
}

provider_spec_clone :: proc(src: ^Provider_Spec) -> Provider_Spec {
	p := src^
	p.id = strings.clone(src.id)
	p.label = strings.clone(src.label)
	p.endpoint = strings.clone(src.endpoint)
	p.api_key_env = strings.clone(src.api_key_env)
	p.api_key = strings.clone(src.api_key)
	p.api_key_resolved = strings.clone(src.api_key_resolved)
	p.auth = strings.clone(src.auth)
	p.user_agent = strings.clone(src.user_agent)
	if len(src.headers) > 0 {
		p.headers = make([]Header, len(src.headers))
		for h, i in src.headers {
			p.headers[i] = Header{name = strings.clone(h.name), value = strings.clone(h.value)}
		}
	} else {
		p.headers = nil
	}
	p.models_url = strings.clone(src.models_url)
	p.models = make([]Model_Spec, len(src.models))
	for m, i in src.models do p.models[i] = model_spec_clone(m)
	p.discovered = make([]Model_Spec, len(src.discovered))
	for m, i in src.discovered do p.discovered[i] = model_spec_clone(m)
	p.catalog = nil // rebuilt by provider_build_catalog when needed
	return p
}

// provider_discover_remote performs one adapter model-list fetch. cfg may be
// nil if all header templates were already expanded.
provider_discover_remote :: proc(p: ^Provider_Spec, previous: []Model_Spec) -> ([]Model_Spec, string) {
	ctx := Discovery_Context{
		cfg = nil,
		provider = p,
		api_key = p.api_key_resolved,
		user_agent = adapter_user_agent(p),
	}
	ua := ctx.user_agent
	defer delete(ua)
	discovered: []Discovered_Model
	err := ""
	switch p.adapter {
	case .Opencode_Go:
		discovered, err = opencode_discover_models(&ctx, previous)
	case .Openai_Compatible:
		return nil, strings.clone("openai-compatible providers use the static model list in models.json")
	}
	if err != "" do return nil, err
	defer discovered_models_destroy(discovered)
	out := make([]Model_Spec, len(discovered))
	for dm, i in discovered {
		m := Model_Spec{
			id = strings.clone(dm.id),
			label = strings.clone(len(dm.label) > 0 ? dm.label : dm.id),
			context_max = dm.context_max,
			context_max_set = dm.context_max > 0,
			max_output = dm.max_output,
			max_output_set = dm.max_output > 0,
			efforts_known = dm.efforts_known,
			enabled = true,
			discovered = true,
		}
		if len(dm.efforts) > 0 {
			m.efforts = make([]string, len(dm.efforts))
			for e, j in dm.efforts do m.efforts[j] = strings.clone(e)
		}
		out[i] = m
	}
	return out, ""
}

// h_registry_reload_locked reloads models.json and re-resolves the current
// selection. The caller must hold h.runtime_mutex.
h_registry_reload_locked :: proc(h: ^Harness) -> string {
	had_selection := h.config.has_selection || len(h.config.selection.provider) > 0
	sel := selection_clone(h.config.selection)
	defer selection_destroy(&sel)

	fresh, notes := registry_load(&h.config)
	providers_destroy(h.config.providers)
	h.config.providers = fresh
	delete(h.config.registry_notes)
	h.config.registry_notes = notes

	if !had_selection do return ""
	if len(sel.provider) > 0 && len(sel.model) > 0 {
		if err := config_apply_selection(&h.config, sel); err != "" {
			config_clear_selection(&h.config)
			return err
		}
	}
	return ""
}

// harness_refresh_models_sync fetches a provider's model list, updates the
// cache, reloads the registry, and re-resolves the selection. It never runs on
// the UI thread for interactive use (see harness_refresh_models_async).
harness_refresh_models_sync :: proc(h: ^Harness, provider_id: string) -> string {
	// Snapshot the provider so the network call does not hold runtime_mutex.
	sync.mutex_lock(&h.runtime_mutex)
	idx := find_provider_index(h.config.providers, provider_id)
	if idx < 0 {
		sync.mutex_unlock(&h.runtime_mutex)
		return fmt.aprintf("unknown provider %q", provider_id)
	}
	if !h.config.providers[idx].auto_models {
		sync.mutex_unlock(&h.runtime_mutex)
		return fmt.aprintf("provider %s uses a static model list", provider_id)
	}
	pclone := provider_spec_clone(&h.config.providers[idx])
	for &hdr in pclone.headers {
		expanded := expand_header_value(&h.config, hdr.value)
		delete(hdr.value)
		hdr.value = expanded
	}
	sync.mutex_unlock(&h.runtime_mutex)
	defer provider_spec_destroy(&pclone)

	models, err := provider_discover_remote(&pclone, pclone.discovered)
	if err != "" do return err
	defer models_destroy(models)

	now := time.to_unix_seconds(time.now())
	if serr := discovery_cache_save(provider_id, models, now); serr != "" do return serr

	sync.mutex_lock(&h.runtime_mutex)
	reload_err := h_registry_reload_locked(h)
	sync.mutex_unlock(&h.runtime_mutex)
	refresh_context(h)
	return reload_err
}

harness_refresh_models_async :: proc(h: ^Harness, provider_id: string) -> bool {
	sync.mutex_lock(&h.work_mutex)
	if h.shutdown {
		sync.mutex_unlock(&h.work_mutex)
		return false
	}
	append(&h.work, Work_Item{refresh_provider = strings.clone(provider_id)})
	sync.cond_signal(&h.work_cond)
	sync.mutex_unlock(&h.work_mutex)
	return true
}
