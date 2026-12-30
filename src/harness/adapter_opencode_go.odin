// OpenCode Go adapter (Console Go plan).
//
// Endpoints follow https://opencode.ai/docs/console/go/ and the harness page:
//   base            https://opencode.ai/inference/go
//   responses       <base>/openai/v1/responses
//   models          <base>/v1/models
// The Go gateway requires an honest User-Agent and a stable per-conversation
// x-opencode-session header on inference requests.
package harness

import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import crypto_hash "core:crypto/hash"
import jsonutil "../../shared/jsonutil"

// opencode_session_id derives a stable opaque session id from a seed string.
// The shape is intentionally simple and derived rather than random so the same
// conversation keeps the same id across restarts and machines.
opencode_session_id :: proc(seed: string) -> string {
	digest: [32]byte
	crypto_hash.hash_string_to_buffer(.SHA256, seed, digest[:])
	encoded := hex.encode(digest[:])
	defer delete(encoded)
	n := min(len(encoded), 32)
	b := strings.builder_make()
	strings.write_string(&b, "ms-")
	strings.write_string(&b, string(encoded[:n]))
	out := strings.to_string(b)
	return out
}

// session_id_for_path is the affinity id for a live conversation session.
session_id_for_path :: proc(session_path: string) -> string {
	if len(session_path) == 0 do return ""
	seed := fmt.aprintf("miagent-session:%s", session_path)
	defer delete(seed)
	return opencode_session_id(seed)
}

// session_id_for_feature is the affinity id for one-shot calls (brief,
// proofread, naming) that have no conversation of their own.
session_id_for_feature :: proc(feature, project_dir: string) -> string {
	seed := fmt.aprintf("miagent-feature:%s:%s", feature, project_dir)
	defer delete(seed)
	return opencode_session_id(seed)
}

// opencode_parse_models maps the Go model-list payload into discovered models.
// Only chat models that support tools are usable by the agent loop. Previous
// cached metadata is used when models.dev fields are temporarily absent.
opencode_parse_models :: proc(payload: string, previous: []Model_Spec) -> ([]Discovered_Model, string) {
	root, perr := json.parse_string(payload)
	if perr != nil do return nil, fmt.aprintf("model list: %v", perr)
	defer json.destroy_value(root)
	ro, ok := jobj(root)
	if !ok do return nil, "model list: unexpected response"
	data, dok := jarr(jget(ro, "data"))
	if !dok do return nil, "model list: response has no data array"

	prev_by_id := make(map[string]^Model_Spec, len(previous))
	defer delete(prev_by_id)
	for &pm in previous do if len(pm.id) > 0 do prev_by_id[pm.id] = &pm

	out := make([dynamic]Discovered_Model, 0, len(data))
	for raw in data {
		obj, ook := jobj(raw)
		if !ook do continue
		id := strings.trim_space(jstr(jget(obj, "id")))
		if len(id) == 0 do continue
		prev := prev_by_id[id]

		type_val, has_type := obj["type"]
		if has_type {
			if jstr(type_val) != "chat" do continue
		} else if prev == nil {
			// Metadata-less inventory item with no cached record; we cannot tell
			// whether it is a chat model, so skip it until metadata returns.
			continue
		}

		// Tools are required by the agent loop.
		tools_ok := true
		tools_known := false
		if caps, cok := jobj(jget(obj, "capabilities")); cok {
			if tools_obj, tok := jobj(jget(caps, "tools")); tok {
				if v, has := tools_obj["supported"]; has {
					tools_ok = jsonutil.boolean(v)
					tools_known = true
				}
			}
		}
		if tools_known && !tools_ok do continue

		dm := Discovered_Model{}
		dm.id = strings.clone(id)
		label := strings.trim_space(jstr(jget(obj, "name")))
		if len(label) > 0 && label != id {
			dm.label = strings.clone(label)
		} else if prev != nil && len(prev.label) > 0 {
			dm.label = strings.clone(prev.label)
		} else {
			dm.label = strings.clone(id)
		}

		// Context and output limits.
		context_max := 0
		max_output := 0
		if limit_obj, lok := jobj(jget(obj, "limit")); lok {
			if v, has := limit_obj["context"]; has do context_max = int(jsonutil.integer(v))
			if v, has := limit_obj["output"]; has do max_output = int(jsonutil.integer(v))
		}
		if context_max == 0 && prev != nil do context_max = prev.context_max
		if max_output == 0 && prev != nil do max_output = prev.max_output
		dm.context_max = context_max
		dm.max_output = max_output

		// Reasoning effort capability.
		if caps, cok := jobj(jget(obj, "capabilities")); cok {
			if r_obj, rok := jobj(jget(caps, "reasoning")); rok {
				supported := true
				if v, has := r_obj["supported"]; has do supported = jsonutil.boolean(v)
				if supported {
					dm.efforts_known = true
					if arr, aok := jarr(jget(r_obj, "effort")); aok && len(arr) > 0 {
						eff := make([dynamic]string, 0, len(arr))
						for ev in arr {
							e := strings.to_lower(strings.trim_space(jstr(ev)))
							if len(e) > 0 do append(&eff, strings.clone(e))
						}
						dm.efforts = eff[:]
					}
				} else {
					dm.efforts_known = true
					dm.efforts = nil
				}
			}
		}
		if !dm.efforts_known && prev != nil {
			dm.efforts_known = prev.efforts_known
			if len(prev.efforts) > 0 {
				dm.efforts = make([]string, len(prev.efforts))
				for e, i in prev.efforts do dm.efforts[i] = strings.clone(e)
			}
		}

		append(&out, dm)
	}
	return out[:], ""
}

// opencode_discover_models performs the synchronous model-list request.
opencode_discover_models :: proc(ctx: ^Discovery_Context, previous: []Model_Spec) -> ([]Discovered_Model, string) {
	MAX_MODELS_BYTES :: 8 << 20
	url := adapter_models_url(ctx.provider)
	if len(url) == 0 do return nil, "opencode-go: model list URL is empty"
	defer delete(url)

	headers, herr := discovery_headers(ctx)
	if herr != "" do return nil, herr
	defer free_headers(headers)
	cs, cerr := headers_to_cstrings(headers)
	if cerr != "" do return nil, cerr

	buf := make([]u8, MAX_MODELS_BYTES)
	defer delete(buf)
	errcap := 4096
	errbuf := make([]u8, errcap)
	defer delete(errbuf)
	outlen: uint
	status := mi_http_get_buffered_headers(
		cstring_copy(url),
		raw_data(cs),
		i32(len(cs)),
		cstring_copy(ctx.user_agent),
		raw_data(buf),
		uint(len(buf)),
		&outlen,
		raw_data(errbuf),
		uint(errcap),
	)
	if status != 0 {
		msg := strings.trim_space(string(cstring(&errbuf[0])))
		if len(msg) == 0 do msg = "model list request failed"
		return nil, strings.clone(msg)
	}
	payload := string(buf[:outlen])
	if len(strings.trim_space(payload)) == 0 do return nil, "model list: empty response"
	return opencode_parse_models(payload, previous)
}
