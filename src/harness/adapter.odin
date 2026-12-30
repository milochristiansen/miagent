// Provider adapter seam. Adapters own the provider-specific URL shapes, auth and
// header requirements, and model discovery; the core request loop speaks the
// OpenAI Responses API and stays adapter-agnostic.
package harness

import "core:encoding/json"
import "core:fmt"
import "core:strings"

DEFAULT_USER_AGENT :: "MiAgent/2"

ADAPTER_OPENAI_COMPATIBLE :: "openai-compatible"
ADAPTER_OPENCODE_GO :: "opencode-go"

OPENCODE_GO_DEFAULT_ENDPOINT :: "https://opencode.ai/inference/go"

Adapter_Id :: enum i32 {
	Openai_Compatible,
	Opencode_Go,
}

adapter_parse :: proc(raw: string) -> (id: Adapter_Id, ok: bool) {
	s := strings.to_lower(strings.trim_space(raw))
	switch s {
	case ADAPTER_OPENAI_COMPATIBLE: return .Openai_Compatible, true
	case ADAPTER_OPENCODE_GO: return .Opencode_Go, true
	}
	return .Openai_Compatible, false
}

adapter_name :: proc(id: Adapter_Id) -> string {
	switch id {
	case .Openai_Compatible: return ADAPTER_OPENAI_COMPATIBLE
	case .Opencode_Go: return ADAPTER_OPENCODE_GO
	}
	return ADAPTER_OPENAI_COMPATIBLE
}

json_array_from_slice :: proc(vals: []json.Value) -> json.Array {
	arr := make(json.Array, 0, len(vals))
	for v in vals do append(&arr, v)
	return arr
}

Header :: struct {
	name:  string,
	value: string,
}

Call_Context :: struct {
	cfg:        ^Config,
	provider:   ^Provider_Spec,
	model:      ^Model_Spec,
	api_key:    string,
	session_id: string, // stable per-conversation id; empty for one-shot calls
}

Discovery_Context :: struct {
	cfg:       ^Config,
	provider:  ^Provider_Spec,
	api_key:   string,
	user_agent: string,
}

Discovered_Model :: struct {
	id:            string,
	label:         string,
	context_max:   int,
	max_output:    int,
	efforts:       []string,
	efforts_known: bool,
}

discovered_model_destroy :: proc(m: ^Discovered_Model) {
	delete(m.id)
	delete(m.label)
	for e in m.efforts do delete(e)
	delete(m.efforts)
	m^ = {}
}

discovered_models_destroy :: proc(models: []Discovered_Model) {
	for &m in models do discovered_model_destroy(&m)
	delete(models)
}

// adapter_auto_models reports whether the adapter discovers its own model list.
adapter_auto_models :: proc(id: Adapter_Id) -> bool {
	switch id {
	case .Openai_Compatible: return false
	case .Opencode_Go: return true
	}
	return false
}

trim_endpoint :: proc(base: string) -> string {
	b := strings.trim_space(base)
	for len(b) > 0 && b[len(b) - 1] == '/' do b = b[:len(b) - 1]
	return b
}

// provider_endpoint_base picks the base URL. The provider endpoint wins;
// adapters with a known default use it when the config leaves it empty.
provider_endpoint_base :: proc(p: ^Provider_Spec) -> string {
	if len(strings.trim_space(p.endpoint)) > 0 do return trim_endpoint(p.endpoint)
	switch p.adapter {
	case .Opencode_Go: return OPENCODE_GO_DEFAULT_ENDPOINT
	case .Openai_Compatible: return ""
	}
	return ""
}

// adapter_inference_url returns the exact POST URL for one request.
adapter_inference_url :: proc(p: ^Provider_Spec) -> string {
	base := provider_endpoint_base(p)
	if len(base) == 0 do return ""
	switch p.adapter {
	case .Openai_Compatible: return fmt.aprintf("%s/responses", base)
	case .Opencode_Go: return fmt.aprintf("%s/openai/v1/responses", base)
	}
	return ""
}

adapter_models_url :: proc(p: ^Provider_Spec) -> string {
	if len(strings.trim_space(p.models_url)) > 0 do return strings.clone(strings.trim_space(p.models_url))
	switch p.adapter {
	case .Opencode_Go:
		base := provider_endpoint_base(p)
		if len(base) == 0 do base = OPENCODE_GO_DEFAULT_ENDPOINT
		return fmt.aprintf("%s/v1/models", base)
	case .Openai_Compatible:
		base := provider_endpoint_base(p)
		if len(base) == 0 do return ""
		return fmt.aprintf("%s/models", base)
	}
	return ""
}

adapter_user_agent :: proc(p: ^Provider_Spec) -> string {
	ua := strings.trim_space(p.user_agent)
	if len(ua) > 0 do return strings.clone(ua)
	switch p.adapter {
	case .Opencode_Go, .Openai_Compatible:
		return strings.clone(DEFAULT_USER_AGENT)
	}
	return strings.clone(DEFAULT_USER_AGENT)
}

header_has_control :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		c := s[i]
		if c == '\r' || c == '\n' || c == 0 do return true
	}
	return false
}

header_valid :: proc(name, value: string) -> string {
	if len(name) == 0 do return "empty header name"
	if strings.contains(name, ":") || header_has_control(name) do return fmt.aprintf("invalid header name %q", name)
	if header_has_control(value) do return fmt.aprintf("invalid value for header %s", name)
	return ""
}

// set_header replaces an existing header with the same name (case-insensitive),
// so later layers (adapter hook) can override earlier ones (core/config).
set_header :: proc(headers: ^[dynamic]Header, name, value: string) -> string {
	if err := header_valid(name, value); err != "" do return err
	for &h in headers {
		if strings.equal_fold(h.name, name) {
			delete(h.name)
			delete(h.value)
			h.name = strings.clone(name)
			h.value = strings.clone(value)
			return ""
		}
	}
	append(headers, Header{name = strings.clone(name), value = strings.clone(value)})
	return ""
}

headers_destroy :: proc(headers: ^[dynamic]Header) {
	for h in headers^ {
		delete(h.name)
		delete(h.value)
	}
	delete(headers^)
	headers^ = nil
}

// expand_header_value resolves a "$VAR" template through the config loader.
// Literal values are returned unchanged.
expand_header_value :: proc(cfg: ^Config, raw: string) -> string {
	v := strings.trim_space(raw)
	if len(v) > 1 && v[0] == '$' {
		if cfg == nil do return strings.clone("")
		key := v[1:]
		if val, ok := lookup_env(cfg, key); ok && len(val) > 0 do return strings.clone(val)
		return strings.clone("")
	}
	return strings.clone(v)
}

// core_headers builds the base header set shared by inference and discovery
// requests. Adapter-specific headers are added by adapter_headers.
core_headers :: proc(cfg: ^Config, provider: ^Provider_Spec, api_key: string, accept: string) -> ([]Header, string) {
	headers := make([dynamic]Header, 0, 8)
	ok := false
	defer if !ok do headers_destroy(&headers)
	if err := set_header(&headers, "Content-Type", "application/json"); err != "" do return nil, err
	if err := set_header(&headers, "Accept", accept); err != "" do return nil, err
	if provider.auth != "none" && len(api_key) > 0 {
		bearer := fmt.aprintf("Bearer %s", api_key)
		err := set_header(&headers, "Authorization", bearer)
		delete(bearer)
		if err != "" do return nil, err
	}
	for h in provider.headers {
		value := expand_header_value(cfg, h.value)
		err := set_header(&headers, h.name, value)
		delete(value)
		if err != "" do return nil, err
	}
	out := make([]Header, len(headers))
	copy(out, headers[:])
	delete(headers) // strings transferred to out
	ok = true
	return out, ""
}

free_headers :: proc(headers: []Header) {
	for h in headers {
		delete(h.name)
		delete(h.value)
	}
	delete(headers)
}

// adapter_headers is the per-adapter dynamic header hook.
adapter_headers :: proc(ctx: ^Call_Context, headers: ^[dynamic]Header) -> string {
	switch ctx.provider.adapter {
	case .Openai_Compatible:
		return ""
	case .Opencode_Go:
		if len(ctx.session_id) > 0 {
			if err := set_header(headers, "x-opencode-session", ctx.session_id); err != "" do return err
		}
		return ""
	}
	return ""
}

// request_headers assembles the full header list for one inference request.
// The returned slice and its strings are owned by the caller.
request_headers :: proc(ctx: ^Call_Context, streaming: bool) -> ([]Header, string) {
	accept := streaming ? "text/event-stream" : "application/json"
	base, err := core_headers(ctx.cfg, ctx.provider, ctx.api_key, accept)
	if err != "" do return nil, err
	defer free_headers(base)

	headers := make([dynamic]Header, 0, len(base) + 4)
	for h in base {
		append(&headers, Header{name = strings.clone(h.name), value = strings.clone(h.value)})
	}
	if aerr := adapter_headers(ctx, &headers); aerr != "" {
		headers_destroy(&headers)
		return nil, aerr
	}
	out := make([]Header, len(headers))
	copy(out, headers[:])
	delete(headers) // strings transferred to out
	return out, ""
}

// discovery_headers assembles headers for a model-list request. It deliberately
// omits inference-only adapter headers (notably x-opencode-session).
discovery_headers :: proc(d: ^Discovery_Context) -> ([]Header, string) {
	base, err := core_headers(d.cfg, d.provider, d.api_key, "application/json")
	return base, err
}

// headers_to_cstrings formats validated headers for the C HTTP shim. All
// allocations land in the temp allocator.
headers_to_cstrings :: proc(headers: []Header) -> ([]cstring, string) {
	out := make([]cstring, len(headers))
	for h, i in headers {
		if err := header_valid(h.name, h.value); err != "" {
			delete(out)
			return nil, err
		}
		out[i] = cstring_copy(fmt.tprintf("%s: %s", h.name, h.value))
	}
	return out, ""
}
