// Static provider/model registry loaded from models.json. The file contains
// nothing mutable: no selection, no roles, no UI state, no discovery caches.
package harness

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import jsonutil "../../shared/jsonutil"

MODELS_FILE :: "models.json"
MODELS_VERSION :: 1

Selection :: struct {
	provider: string,
	model:    string,
	effort:   string,
}

selection_make :: proc(provider, model: string, effort := "") -> Selection {
	return Selection{
		provider = strings.clone(provider),
		model = strings.clone(model),
		effort = strings.clone(effort),
	}
}

selection_destroy :: proc(s: ^Selection) {
	delete(s.provider)
	delete(s.model)
	delete(s.effort)
	s^ = {}
}

selection_clone :: proc(s: Selection) -> Selection {
	return selection_make(s.provider, s.model, s.effort)
}

Model_Spec :: struct {
	id:              string,
	label:           string,
	label_set:       bool,
	context_max:     int,
	context_max_set: bool,
	max_output:      int,
	max_output_set:  bool,
	efforts:         []string,
	efforts_known:   bool,
	enabled:         bool,
	enabled_set:     bool,
	discovered:      bool,
}

model_spec_clone :: proc(src: Model_Spec) -> Model_Spec {
	m := src
	m.id = strings.clone(src.id)
	m.label = strings.clone(src.label)
	m.efforts = make([]string, len(src.efforts))
	for e, i in src.efforts do m.efforts[i] = strings.clone(e)
	return m
}

model_spec_destroy :: proc(m: ^Model_Spec) {
	delete(m.id)
	delete(m.label)
	for e in m.efforts do delete(e)
	delete(m.efforts)
	m^ = {}
}

models_destroy :: proc(models: []Model_Spec) {
	for &m in models do model_spec_destroy(&m)
	delete(models)
}

Provider_Spec :: struct {
	id:               string,
	label:            string,
	adapter:          Adapter_Id,
	endpoint:         string,
	api_key_env:      string,
	api_key:          string,
	api_key_resolved: string,
	auth:             string,
	user_agent:       string,
	headers:          []Header,
	models_url:       string,
	models:           []Model_Spec, // static entries from models.json
	discovered:       []Model_Spec, // cached discovery results
	catalog:          []Model_Spec, // merged view used by selectors and requests
	auto_models:      bool,
	enabled:          bool,
	discovery_loaded: bool,
	discovery_at:     i64,
}

provider_spec_destroy :: proc(p: ^Provider_Spec) {
	delete(p.id)
	delete(p.label)
	delete(p.endpoint)
	delete(p.api_key_env)
	delete(p.api_key)
	delete(p.api_key_resolved)
	delete(p.auth)
	delete(p.user_agent)
	for h in p.headers {
		delete(h.name)
		delete(h.value)
	}
	delete(p.headers)
	delete(p.models_url)
	models_destroy(p.models)
	models_destroy(p.discovered)
	models_destroy(p.catalog)
	p^ = {}
}

providers_destroy :: proc(providers: []Provider_Spec) {
	for &p in providers do provider_spec_destroy(&p)
	delete(providers)
}

registry_path_global :: proc(c: ^Config) -> string {
	return join_path(c.config_dir, MODELS_FILE)
}

registry_path_project :: proc(c: ^Config) -> string {
	if len(c.state_dir) == 0 do return ""
	return join_path(c.state_dir, MODELS_FILE)
}

// --- JSON merge -----------------------------------------------------------

merge_model_object :: proc(base: json.Object, patch: json.Object) -> json.Value {
	out := make(json.Object)
	for k, v in base do out[strings.clone(k)] = json.clone_value(v)
	for k, v in patch {
		if existing, has := out[k]; has {
			json.destroy_value(existing)
			out[k] = json.clone_value(v)
		} else {
			out[strings.clone(k)] = json.clone_value(v)
		}
	}
	return out
}

merge_model_arrays :: proc(base: json.Array, patch: json.Array) -> json.Value {
	out := make([dynamic]json.Value, 0, len(base) + len(patch))
	index := make(map[string]int, len(base))
	defer delete(index)
	for v in base {
		obj, ok := jobj(v)
		if ok {
			if id := jstr(jget(obj, "id")); len(id) > 0 do index[id] = len(out)
		}
		append(&out, json.clone_value(v))
	}
	for v in patch {
		obj, ok := jobj(v)
		if !ok {
			append(&out, json.clone_value(v))
			continue
		}
		id := jstr(jget(obj, "id"))
		if idx, found := index[id]; found && len(id) > 0 {
			base_obj, bok := jobj(out[idx])
			if bok {
				merged := merge_model_object(base_obj, obj)
				json.destroy_value(out[idx])
				out[idx] = merged
				continue
			}
		}
		if len(id) > 0 do index[id] = len(out)
		append(&out, json.clone_value(v))
	}
	arr := json_array_from_slice(out[:])
	delete(out)
	return arr
}

merge_provider_object :: proc(base: json.Object, patch: json.Object) -> json.Value {
	out := make(json.Object)
	for k, v in base do out[strings.clone(k)] = json.clone_value(v)
	for k, v in patch {
		if k == "models" {
			pa, pok := jarr(v)
			ba: json.Array
			if existing, has := out[k]; has {
				if ba2, baok := jarr(existing); baok do ba = ba2
			}
			if pok {
				merged := merge_model_arrays(ba, pa)
				if existing, has := out[k]; has {
					json.destroy_value(existing)
					out[k] = merged
				} else {
					out[strings.clone(k)] = merged
				}
				continue
			}
		}
		if existing, has := out[k]; has {
			json.destroy_value(existing)
			out[k] = json.clone_value(v)
		} else {
			out[strings.clone(k)] = json.clone_value(v)
		}
	}
	return out
}

merge_provider_arrays :: proc(base: json.Array, patch: json.Array) -> json.Value {
	out := make([dynamic]json.Value, 0, len(base) + len(patch))
	index := make(map[string]int, len(base))
	defer delete(index)
	for v in base {
		obj, ok := jobj(v)
		if ok {
			if id := jstr(jget(obj, "id")); len(id) > 0 do index[id] = len(out)
		}
		append(&out, json.clone_value(v))
	}
	for v in patch {
		obj, ok := jobj(v)
		if !ok {
			append(&out, json.clone_value(v))
			continue
		}
		id := jstr(jget(obj, "id"))
		if idx, found := index[id]; found && len(id) > 0 {
			base_obj, bok := jobj(out[idx])
			if bok {
				merged := merge_provider_object(base_obj, obj)
				json.destroy_value(out[idx])
				out[idx] = merged
				continue
			}
		}
		if len(id) > 0 do index[id] = len(out)
		append(&out, json.clone_value(v))
	}
	arr := json_array_from_slice(out[:])
	delete(out)
	return arr
}

merge_registry_objects :: proc(base: json.Object, patch: json.Object) -> json.Value {
	out := make(json.Object)
	for k, v in base do out[strings.clone(k)] = json.clone_value(v)
	for k, v in patch {
		if k == "providers" {
			pa, pok := jarr(v)
			ba: json.Array
			if existing, has := out[k]; has {
				if ba2, baok := jarr(existing); baok do ba = ba2
			}
			if pok {
				merged := merge_provider_arrays(ba, pa)
				if existing, has := out[k]; has {
					json.destroy_value(existing)
					out[k] = merged
				} else {
					out[strings.clone(k)] = merged
				}
				continue
			}
		}
		if existing, has := out[k]; has {
			json.destroy_value(existing)
			out[k] = json.clone_value(v)
		} else {
			out[strings.clone(k)] = json.clone_value(v)
		}
	}
	return out
}

// --- parsing --------------------------------------------------------------

// normalize_effort canonicalizes one effort string. Only "default" (and an
// empty value) means "omit the field so the provider uses its own default";
// values such as "none" are real levels a provider may declare and are kept
// verbatim so they can be selected and sent.
normalize_effort :: proc(raw: string) -> string {
	e := strings.to_lower(strings.trim_space(raw))
	switch e {
	case "", "default":
		return ""
	}
	return strings.clone(e)
}

parse_model_object :: proc(obj: json.Object, notes: ^string, allow_missing_context: bool) -> (Model_Spec, bool) {
	m := Model_Spec{enabled = true}
	id := strings.trim_space(jstr(jget(obj, "id")))
	if len(id) == 0 {
		notes^ = join_notes(notes^, "models.json: model entry is missing \"id\"")
		return {}, false
	}
	m.id = strings.clone(id)
	if v, has := obj["label"]; has {
		l := strings.trim_space(jstr(v))
		if len(l) > 0 {
			m.label = strings.clone(l)
			m.label_set = true
		}
	}
	if len(m.label) == 0 do m.label = strings.clone(id)
	if v, has := obj["context_max"]; has {
		n := int(jsonutil.integer(v))
		if n > 0 {
			m.context_max = n
			m.context_max_set = true
		}
	}
	if !m.context_max_set && !allow_missing_context {
		notes^ = join_notes(notes^, fmt.aprintf("models.json: model %s has no context_max", id))
	}
	if v, has := obj["max_output"]; has {
		n := int(jsonutil.integer(v))
		if n > 0 {
			m.max_output = n
			m.max_output_set = true
		}
	}
	if v, has := obj["efforts"]; has {
		if arr, ok := jarr(v); ok {
			m.efforts_known = true
			eff := make([dynamic]string, 0, len(arr))
			for ev in arr {
				e := normalize_effort(jstr(ev))
				if len(e) > 0 do append(&eff, e)
			}
			m.efforts = eff[:]
		} else {
			notes^ = join_notes(notes^, fmt.aprintf("models.json: model %s \"efforts\" is not an array", id))
		}
	}
	if v, has := obj["protocol"]; has {
		notes^ = join_notes(notes^, fmt.aprintf("models.json: model %s sets \"protocol\" (%q); the harness only speaks the Responses API, so the key is ignored", id, jstr(v)))
	}
	if v, has := obj["enabled"]; has {
		m.enabled = jsonutil.boolean(v)
		m.enabled_set = true
	}
	return m, true
}

parse_provider_object :: proc(c: ^Config, obj: json.Object, notes: ^string) -> (Provider_Spec, bool) {
	p := Provider_Spec{enabled = true}
	p.auth = strings.clone("bearer")
	id := strings.trim_space(jstr(jget(obj, "id")))
	if len(id) == 0 {
		notes^ = join_notes(notes^, "models.json: provider entry is missing \"id\"")
		provider_spec_destroy(&p)
		return {}, false
	}
	p.id = strings.clone(id)

	adapter_raw := jstr(jget(obj, "adapter"))
	adapter, aok := adapter_parse(adapter_raw)
	if !aok || len(strings.trim_space(adapter_raw)) == 0 {
		notes^ = join_notes(notes^, fmt.aprintf("models.json: provider %s has unknown adapter %q; provider skipped", id, adapter_raw))
		provider_spec_destroy(&p)
		return {}, false
	}
	p.adapter = adapter
	p.auto_models = adapter_auto_models(adapter)

	label := strings.trim_space(jstr(jget(obj, "label")))
	p.label = strings.clone(len(label) > 0 ? label : id)

	if v, has := obj["endpoint"]; has do p.endpoint = strings.clone(strings.trim_space(jstr(v)))
	if v, has := obj["endpoints"]; has {
		notes^ = join_notes(notes^, fmt.aprintf("models.json: provider %s sets \"endpoints\"; the harness only speaks the Responses API, so the key is ignored", id))
	}
	if v, has := obj["protocol"]; has {
		notes^ = join_notes(notes^, fmt.aprintf("models.json: provider %s sets \"protocol\" (%q); the harness only speaks the Responses API, so the key is ignored", id, jstr(v)))
	}
	if len(strings.trim_space(p.endpoint)) == 0 && p.adapter == .Openai_Compatible {
		notes^ = join_notes(notes^, fmt.aprintf("models.json: provider %s (openai-compatible) requires \"endpoint\"; provider skipped", id))
		provider_spec_destroy(&p)
		return {}, false
	}
	if v, has := obj["api_key_env"]; has do p.api_key_env = strings.clone(strings.trim_space(jstr(v)))
	if v, has := obj["api_key"]; has do p.api_key = strings.clone(jstr(v))
	if v, has := obj["auth"]; has {
		raw := strings.to_lower(strings.trim_space(jstr(v)))
		switch raw {
		case "bearer", "none":
			delete(p.auth)
			p.auth = strings.clone(raw)
		case "":
			// keep the default bearer auth
		case:
			notes^ = join_notes(notes^, fmt.aprintf("models.json: provider %s has unknown auth %q; using bearer", id, raw))
		}
	}
	if v, has := obj["user_agent"]; has do p.user_agent = strings.clone(strings.trim_space(jstr(v)))
	if v, has := obj["models_url"]; has do p.models_url = strings.clone(strings.trim_space(jstr(v)))
	if v, has := obj["max_tokens_field"]; has {
		notes^ = join_notes(notes^, fmt.aprintf("models.json: provider %s sets \"max_tokens_field\" (%q); the Responses API uses max_output_tokens, so the key is ignored", id, jstr(v)))
	}
	if v, has := obj["enabled"]; has do p.enabled = jsonutil.boolean(v)
	if v, has := obj["headers"]; has {
		if ho, ok := jobj(v); ok {
			headers := make([dynamic]Header, 0, len(ho))
			for k, hv in ho {
				name := strings.trim_space(k)
				value := jstr(hv)
				if err := header_valid(name, value); err != "" {
					notes^ = join_notes(notes^, fmt.aprintf("models.json: provider %s: %s", id, err))
					continue
				}
				append(&headers, Header{name = strings.clone(name), value = strings.clone(value)})
			}
			p.headers = headers[:]
		} else {
			notes^ = join_notes(notes^, fmt.aprintf("models.json: provider %s \"headers\" is not an object", id))
		}
	}

	if v, has := obj["models"]; has {
		if arr, ok := jarr(v); ok {
			models := make([dynamic]Model_Spec, 0, len(arr))
			seen := make(map[string]bool, len(arr))
			defer {
				for k in seen do delete(k)
				delete(seen)
			}
			for raw in arr {
				mo, mok := jobj(raw)
				if !mok {
					notes^ = join_notes(notes^, fmt.aprintf("models.json: provider %s has a non-object model entry", id))
					continue
				}
				m, mok2 := parse_model_object(mo, notes, p.auto_models)
				if !mok2 do continue
				if seen[m.id] {
					notes^ = join_notes(notes^, fmt.aprintf("models.json: provider %s duplicate model %s; last one wins", id, m.id))
					for &old in models {
						if old.id == m.id {
							model_spec_destroy(&old)
							old = m
							break
						}
					}
					continue
				}
				seen[strings.clone(m.id)] = true
				append(&models, m)
			}
			p.models = models[:]
		} else {
			notes^ = join_notes(notes^, fmt.aprintf("models.json: provider %s \"models\" is not an array", id))
		}
	}
	if !p.auto_models && len(p.models) == 0 {
		notes^ = join_notes(notes^, fmt.aprintf("models.json: provider %s (%s) has no models; provider skipped", id, adapter_name(p.adapter)))
		provider_spec_destroy(&p)
		return {}, false
	}
	return p, true
}

parse_registry_object :: proc(c: ^Config, root: json.Object, notes: ^string) -> []Provider_Spec {
	for k, _ in root {
		if k != "version" && k != "providers" {
			notes^ = join_notes(notes^, fmt.aprintf("models.json: unknown top-level key %q ignored", k))
		}
	}
	if v, has := root["version"]; has {
		ver := int(jsonutil.integer(v))
		if ver != 0 && ver != MODELS_VERSION {
			notes^ = join_notes(notes^, fmt.aprintf("models.json: unsupported version %d (expected %d)", ver, MODELS_VERSION))
		}
	}
	arr, ok := jarr(jget(root, "providers"))
	if !ok {
		if _, has := root["providers"]; has {
			notes^ = join_notes(notes^, "models.json: \"providers\" is not an array")
		}
		return nil
	}
	providers := make([dynamic]Provider_Spec, 0, len(arr))
	seen := make(map[string]bool, len(arr))
	defer {
		for k in seen do delete(k)
		delete(seen)
	}
	for raw in arr {
		obj, ook := jobj(raw)
		if !ook {
			notes^ = join_notes(notes^, "models.json: provider entry is not an object")
			continue
		}
		p, pok := parse_provider_object(c, obj, notes)
		if !pok do continue
		if seen[p.id] {
			notes^ = join_notes(notes^, fmt.aprintf("models.json: duplicate provider %s; last one wins", p.id))
			for &old in providers {
				if old.id == p.id {
					provider_spec_destroy(&old)
					old = p
					break
				}
			}
			continue
		}
		seen[strings.clone(p.id)] = true
		append(&providers, p)
	}
	return providers[:]
}

read_json_file :: proc(path: string) -> (json.Value, string) {
	if !os.exists(path) do return nil, ""
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return nil, fmt.aprintf("reading %s: %v", path, err)
	defer delete(data)
	v, perr := json.parse_string(string(data))
	if perr != nil do return nil, fmt.aprintf("parsing %s: %v", path, perr)
	if _, ok := jobj(v); !ok {
		json.destroy_value(v)
		return nil, fmt.aprintf("%s is not a JSON object", path)
	}
	return v, ""
}

// resolve_provider_key resolves the env reference or literal API key.
resolve_provider_key :: proc(c: ^Config, p: ^Provider_Spec) -> string {
	if len(p.api_key_env) > 0 {
		if v, ok := lookup_env(c, p.api_key_env); ok do return strings.clone(v)
		return ""
	}
	raw := strings.trim_space(p.api_key)
	if len(raw) == 0 do return ""
	if len(raw) > 1 && raw[0] == '$' {
		if v, ok := lookup_env(c, raw[1:]); ok do return strings.clone(v)
		return ""
	}
	return strings.clone(raw)
}

// registry_load parses models.json (global + optional project override), merges
// cached discovery results into each catalog, and resolves API keys.
registry_load :: proc(c: ^Config) -> (providers: []Provider_Spec, notes: string) {
	global_path := registry_path_global(c)
	defer delete(global_path)
	project_path := registry_path_project(c)
	defer if len(project_path) > 0 do delete(project_path)

	gval, gerr := read_json_file(global_path)
	if gerr != "" do notes = join_notes(notes, gerr)

	pval: json.Value
	if len(project_path) > 0 && os.exists(project_path) {
		perr: string
		pval, perr = read_json_file(project_path)
		if perr != "" do notes = join_notes(notes, perr)
	}
	defer if gval != nil do json.destroy_value(gval)
	defer if pval != nil do json.destroy_value(pval)

	merged: json.Value
	if gval != nil && pval != nil {
		bo, _ := jobj(gval)
		po, _ := jobj(pval)
		merged = merge_registry_objects(bo, po)
	} else if pval != nil {
		merged = json.clone_value(pval)
	} else if gval != nil {
		merged = json.clone_value(gval)
	}

	if merged != nil {
		ro, _ := jobj(merged)
		providers = parse_registry_object(c, ro, &notes)
		json.destroy_value(merged)
	}

	// Attach cached discovery and build each catalog.
	for &p in providers {
		if p.auto_models do provider_attach_cached_discovery(c, &p)
		p.catalog = provider_build_catalog(&p)
		p.api_key_resolved = resolve_provider_key(c, &p)
		if p.auth != "none" && len(p.api_key_resolved) == 0 && len(p.api_key_env) > 0 {
			notes = join_notes(notes, fmt.aprintf("provider %s: API key %s is not set", p.id, p.api_key_env))
		}
	}
	if len(providers) == 0 {
		notes = join_notes(notes, fmt.aprintf("no model providers configured: create %s", global_path))
	}
	return providers, notes
}

// --- catalog + selection --------------------------------------------------

find_provider_index :: proc(providers: []Provider_Spec, id: string) -> int {
	for p, i in providers do if p.id == id do return i
	return -1
}

find_model_index :: proc(models: []Model_Spec, id: string) -> int {
	for m, i in models do if m.id == id do return i
	return -1
}

// provider_build_catalog merges cached discovery with static model entries.
// Static entries overlay fields they explicitly set.
provider_build_catalog :: proc(p: ^Provider_Spec) -> []Model_Spec {
	out := make([dynamic]Model_Spec, 0, len(p.models) + len(p.discovered))
	seen := make(map[string]bool, len(p.discovered) + len(p.models))
	defer delete(seen)

	for dm in p.discovered {
		m := model_spec_clone(dm)
		m.discovered = true
		m.enabled = true
		if idx := find_model_index(p.models, dm.id); idx >= 0 {
			ov := p.models[idx]
			if ov.label_set {
				delete(m.label)
				m.label = strings.clone(ov.label)
			}
			if ov.context_max_set do m.context_max = ov.context_max
			if ov.max_output_set do m.max_output = ov.max_output
			if ov.efforts_known {
				for e in m.efforts do delete(e)
				delete(m.efforts)
				m.efforts = make([]string, len(ov.efforts))
				for e, i in ov.efforts do m.efforts[i] = strings.clone(e)
				m.efforts_known = true
			}
			if ov.enabled_set do m.enabled = ov.enabled
		}
		seen[m.id] = true
		append(&out, m)
	}
	for sm in p.models {
		if seen[sm.id] do continue
		append(&out, model_spec_clone(sm))
	}
	return out[:]
}

Resolved_Selection :: struct {
	provider:       ^Provider_Spec,
	model:          ^Model_Spec,
	provider_id:    string,
	provider_label: string,
	model_id:       string,
	model_label:    string,
	effort:         string, // normalized; "" means provider default
	context_max:    int,
	efforts:        []string, // borrowed from model.catalog
	efforts_known:  bool,
}

selection_resolution_destroy :: proc(r: ^Resolved_Selection) {
	delete(r.effort)
	r^ = {}
}

// resolve_selection validates a selection against the loaded registry. The
// caller owns res.effort; the other strings/pointers stay owned by providers.
resolve_selection :: proc(providers: []Provider_Spec, sel: Selection) -> (res: Resolved_Selection, err: string) {
	pid := strings.trim_space(sel.provider)
	mid := strings.trim_space(sel.model)
	if len(pid) == 0 {
		return {}, strings.clone("no provider selected")
	}
	pi := find_provider_index(providers, pid)
	if pi < 0 {
		return {}, fmt.aprintf("unknown provider %q", pid)
	}
	p := &providers[pi]
	if !p.enabled {
		return {}, fmt.aprintf("provider %s is disabled", pid)
	}
	if len(mid) == 0 {
		return {}, fmt.aprintf("no model selected for provider %s", pid)
	}
	var_model: ^Model_Spec
	mi := find_model_index(p.catalog, mid)
	if mi >= 0 {
		if !p.catalog[mi].enabled {
			return {}, fmt.aprintf("model %s on provider %s is disabled", mid, pid)
		}
		var_model = &p.catalog[mi]
	} else if !p.auto_models {
		return {}, fmt.aprintf("unknown model %q on provider %s", mid, pid)
	}

	res.provider = p
	res.model = var_model
	res.provider_id = p.id
	res.provider_label = p.label
	if var_model != nil {
		res.model_id = var_model.id
		res.model_label = var_model.label
		res.context_max = var_model.context_max
		res.efforts = var_model.efforts
		res.efforts_known = var_model.efforts_known
	} else {
		// Borrowed from sel; valid for the duration of the call.
		res.model_id = mid
		res.model_label = mid
	}

	eff := normalize_effort(sel.effort)
	if len(eff) > 0 && res.efforts_known {
		if len(res.efforts) == 0 {
			delete(eff)
			return {}, fmt.aprintf("model %s does not accept a reasoning effort", mid)
		}
		supported := false
		for e in res.efforts {
			if e == eff {
				supported = true
				break
			}
		}
		if !supported {
			joined := strings.join(res.efforts, ", ")
			defer delete(joined)
			delete(eff)
			return {}, fmt.aprintf("effort %q is not supported by %s (supported: %s)", strings.to_lower(strings.trim_space(sel.effort)), mid, joined)
		}
	}
	res.effort = eff
	return res, ""
}

// resolve_model_ref converts a "provider/model" or bare model id into a
// concrete selection (without an effort).
resolve_model_ref :: proc(providers: []Provider_Spec, ref: string) -> (sel: Selection, err: string) {
	raw := strings.trim_space(ref)
	if len(raw) == 0 do return {}, strings.clone("no model specified")
	if slash := strings.index_byte(raw, '/'); slash > 0 {
		pid := raw[:slash]
		mid := raw[slash + 1:]
		pi := find_provider_index(providers, pid)
		if pi < 0 do return {}, fmt.aprintf("unknown provider %q", pid)
		if !providers[pi].enabled do return {}, fmt.aprintf("provider %s is disabled", pid)
		if len(mid) == 0 do return {}, fmt.aprintf("missing model id after %s/", pid)
		if !providers[pi].auto_models {
			if mi := find_model_index(providers[pi].catalog, mid); mi < 0 {
				return {}, fmt.aprintf("unknown model %q on provider %s", mid, pid)
			}
		}
		return selection_make(strings.clone(pid), strings.clone(mid), ""), ""
	}
	matches: [dynamic]Selection
	defer {
		for &m in matches do selection_destroy(&m)
		delete(matches)
	}
	for p in providers {
		if !p.enabled do continue
		for m in p.catalog {
			if m.enabled && m.id == raw {
				append(&matches, selection_make(strings.clone(p.id), strings.clone(m.id), ""))
			}
		}
	}
	if len(matches) == 0 do return {}, fmt.aprintf("unknown model %q", raw)
	if len(matches) > 1 {
		names: [dynamic]string
		defer delete(names)
		for m in matches do append(&names, fmt.aprintf("%s/%s", m.provider, m.model))
		joined := strings.join(names[:], ", ")
		defer delete(joined)
		return {}, fmt.aprintf("model %q is ambiguous (%s); use provider/model", raw, joined)
	}
	return selection_clone(matches[0]), ""
}

// --- Config integration ---------------------------------------------------

config_clear_selection :: proc(c: ^Config) {
	delete(c.provider_id)
	delete(c.provider_label)
	delete(c.model_label)
	delete(c.model)
	delete(c.reasoning_effort)
	delete(c.base_url)
	delete(c.api_key)
	for e in c.model_efforts do delete(e)
	delete(c.model_efforts)
	c.provider_id = ""
	c.provider_label = ""
	c.model_label = ""
	c.model = ""
	c.reasoning_effort = ""
	c.base_url = ""
	c.api_key = ""
	c.model_efforts = nil
	c.model_efforts_known = false
	c.model_context_max = 0
	c.context_limit = 0
	c.has_selection = false
	selection_destroy(&c.selection)
}

// config_apply_selection validates sel and updates the derived config fields.
// On failure the previous selection is left untouched.
config_apply_selection :: proc(c: ^Config, sel: Selection) -> string {
	res, err := resolve_selection(c.providers, sel)
	if err != "" do return err
	defer selection_resolution_destroy(&res)

	config_clear_selection(c)
	c.selection = selection_make(res.provider_id, res.model_id, res.effort)
	c.has_selection = true
	c.provider_id = strings.clone(res.provider_id)
	c.provider_label = strings.clone(res.provider_label)
	c.model_label = strings.clone(res.model_label)
	c.model = strings.clone(res.model_id)
	c.reasoning_effort = strings.clone(res.effort)
	c.api_key = resolve_provider_key(c, res.provider)
	c.adapter_id = res.provider.adapter
	c.model_context_max = res.context_max
	c.context_limit = res.context_max
	c.model_efforts_known = res.efforts_known
	if len(res.efforts) > 0 {
		c.model_efforts = make([]string, len(res.efforts))
		for e, i in res.efforts do c.model_efforts[i] = strings.clone(e)
	}
	base := provider_endpoint_base(res.provider)
	c.base_url = strings.clone(base)
	return ""
}

// selection_for_model_ref resolves a model reference and applies it to cfg.
// Used by one-shot completion callers (brief, proofread, naming).
config_apply_model_ref :: proc(c: ^Config, ref: string) -> string {
	sel, err := resolve_model_ref(c.providers, ref)
	if err != "" do return err
	defer selection_destroy(&sel)
	return config_apply_selection(c, sel)
}

// config_refind_selection re-applies the current selection after a registry
// reload. Returns an error when the selection no longer resolves.
config_refind_selection :: proc(c: ^Config) -> string {
	if !c.has_selection && len(c.selection.provider) == 0 do return ""
	sel := selection_clone(c.selection)
	defer selection_destroy(&sel)
	return config_apply_selection(c, sel)
}
