// OpenAI Responses API client: build the same request shape the MiAgent CLI
// sends, consume its SSE stream, and reconstruct the items and usage the CLI
// persists.
package harness

import "core:encoding/base64"
import "core:encoding/json"
import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import jsonutil "../../shared/jsonutil"

MI_HTTP_Write_Fn :: #type proc "c" (userdata: rawptr, data: cstring, size: uint) -> uint

foreign import harness_http "../../build/libharness.a"

@(default_calling_convention = "c")
foreign harness_http {
	mi_http_post_stream :: proc(
		url: cstring,
		api_key: cstring,
		body: cstring,
		body_len: uint,
		accept: cstring,
		fn: MI_HTTP_Write_Fn,
		userdata: rawptr,
		errbuf: [^]u8,
		errcap: uint,
		cancel: ^i32,
	) -> i32 ---
	mi_http_post_stream_header :: proc(
		url: cstring,
		header_name: cstring,
		header_value: cstring,
		body: cstring,
		body_len: uint,
		accept: cstring,
		fn: MI_HTTP_Write_Fn,
		userdata: rawptr,
		errbuf: [^]u8,
		errcap: uint,
		cancel: ^i32,
	) -> i32 ---
	mi_http_post_stream_headers :: proc(
		url: cstring,
		headers: [^]cstring,
		header_count: i32,
		user_agent: cstring,
		body: cstring,
		body_len: uint,
		fn: MI_HTTP_Write_Fn,
		userdata: rawptr,
		errbuf: [^]u8,
		errcap: uint,
		cancel: ^i32,
	) -> i32 ---
	mi_http_post_stream_headers_retry :: proc(
		url: cstring,
		headers: [^]cstring,
		header_count: i32,
		user_agent: cstring,
		body: cstring,
		body_len: uint,
		fn: MI_HTTP_Write_Fn,
		userdata: rawptr,
		errbuf: [^]u8,
		errcap: uint,
		cancel: ^i32,
		retry_after: [^]u8,
		retry_after_cap: uint,
	) -> i32 ---
	mi_http_get_buffered_headers :: proc(
		url: cstring,
		headers: [^]cstring,
		header_count: i32,
		user_agent: cstring,
		out: [^]u8,
		outcap: uint,
		outlen: ^uint,
		errbuf: [^]u8,
		errcap: uint,
	) -> i32 ---
	mi_gzip_compress :: proc(data: rawptr, len: uint, out: ^^u8, outlen: ^uint) -> i32 ---
	mi_gzip_decompress :: proc(data: rawptr, len: uint, out: ^^u8, outlen: ^uint) -> i32 ---
	mi_free :: proc(p: rawptr) ---
	mi_http_get_buffered :: proc(
		url: cstring,
		api_key: cstring,
		out: [^]u8,
		outcap: uint,
		outlen: ^uint,
		errbuf: [^]u8,
		errcap: uint,
	) -> i32 ---
	mi_kill_process_tree :: proc(pid: i32) -> i32 ---
}

MODEL_IDLE_TIMEOUT_SECONDS :: 120
MAX_MODEL_RETRIES :: 5
MAX_MODEL_CONTINUATIONS :: 10

COMPACTION_PREFIX :: "The conversation history before this point was compacted into the following summary:\n\n<summary>\n"
COMPACTION_SUFFIX :: "\n</summary>"
NUGGET_PREFIX :: "<miagent-nugget name=\"%s\" source=\"%s\">\n"
NUGGET_SUFFIX :: "\n</miagent-nugget>"

cstring_copy :: proc(s: string) -> cstring {
	b := make([]u8, len(s) + 1, context.temp_allocator)
	copy(b, s)
	b[len(s)] = 0
	return cstring(raw_data(b))
}

// --- JSON helpers ----------------------------------------------------------

jget :: jsonutil.get
jstr :: jsonutil.str
jobj :: jsonutil.object
jarr :: jsonutil.array
obj_set :: jsonutil.set
jint :: proc(v: json.Value) -> int {
	return int(jsonutil.integer(v))
}

str_value :: proc(s: string) -> json.Value {
	return json.String(strings.clone(s))
}

// --- request construction --------------------------------------------------

Reasoning_Config :: struct {
	effort: string `json:"effort,omitempty"`,
}

Tools_Item :: struct {
	kind:        string     `json:"type"`,
	name:        string     `json:"name"`,
	description: string     `json:"description,omitempty"`,
	parameters:  json.Value `json:"parameters"`,
}

Request :: struct {
	model:            string                 `json:"model"`,
	instructions:     string                 `json:"instructions,omitempty"`,
	input:            []json.Value           `json:"input"`,
	tools:            []json.Value           `json:"tools,omitempty"`,
	reasoning:        Maybe(Reasoning_Config) `json:"reasoning,omitempty"`,
	max_output_tokens: Maybe(int)             `json:"max_output_tokens,omitempty"`,
	stream:           bool                   `json:"stream,omitempty"`,
}

text_part :: proc(kind, text: string) -> json.Value {
	o := make(json.Object)
	obj_set(&o, "type", str_value(kind))
	obj_set(&o, "text", str_value(text))
	return o
}

message_input :: proc(role, kind, text: string) -> json.Value {
	o := make(json.Object)
	obj_set(&o, "type", str_value("message"))
	obj_set(&o, "role", str_value(role))
	parts := make(json.Array, 0, 1)
	append(&parts, text_part(kind, text))
	obj_set(&o, "content", parts)
	return o
}

reasoning_input :: proc(r: ^Reasoning) -> json.Value {
	parts := make(json.Array, 0, len(r.content) + len(r.summary))
	summary := make(json.Array, 0, len(r.summary))
	for p in r.summary {
		o := make(json.Object)
		obj_set(&o, "type", str_value(p.kind))
		obj_set(&o, "text", str_value(p.text))
		append(&summary, o)
	}
	if len(r.content) > 0 {
		for p in r.content {
			o := make(json.Object)
			obj_set(&o, "type", str_value(p.kind))
			obj_set(&o, "text", str_value(p.text))
			append(&parts, o)
		}
	} else {
		for p in r.summary {
			o := make(json.Object)
			obj_set(&o, "type", str_value("reasoning_text"))
			obj_set(&o, "text", str_value(p.text))
			append(&parts, o)
		}
	}
	// A representation with no text is rejected by some providers; omit it.
	if len(parts) == 0 do return nil

	o := make(json.Object)
	obj_set(&o, "type", str_value("reasoning"))
	if len(r.id) > 0 do obj_set(&o, "id", str_value(r.id))
	obj_set(&o, "summary", summary)
	obj_set(&o, "content", parts)
	if len(r.encrypted_content) > 0 && len(r.content) > 0 {
		obj_set(&o, "encrypted_content", str_value(r.encrypted_content))
	}
	return o
}

function_call_input :: proc(it: StoredItem) -> json.Value {
	o := make(json.Object)
	obj_set(&o, "type", str_value("function_call"))
	obj_set(&o, "call_id", str_value(it.call_id))
	obj_set(&o, "name", str_value(it.name))
	obj_set(&o, "arguments", str_value(it.arguments))
	obj_set(&o, "status", str_value("completed"))
	return o
}

attachment_placeholder :: proc(att: Attachment, reason: string) -> string {
	return fmt.aprintf("[miagent attachment %s v1: name=%s kind=%s bytes=%d blob=%s]",
		reason, att.name, att.kind, att.size, att.blob)
}

output_placeholder :: proc(it: StoredItem, reason: string) -> string {
	size := it.output_size
	if size <= 0 do size = len(it.output)
	return fmt.aprintf("[miagent tool output %s v1: call_id=%s bytes=%d blob=%s]",
		reason, it.call_id, size, it.output_blob)
}

resolve_output_text :: proc(it: StoredItem, store: ^Attachment_Store) -> string {
	if it.output_omitted do return output_placeholder(it, "omitted")
	if len(it.output_blob) > 0 {
		if store == nil do return output_placeholder(it, "missing")
		text, err := attachment_store_read_text(store, it.output_blob)
		if len(err) > 0 {
			delete(err)
			return output_placeholder(it, "missing")
		}
		return text
	}
	return strings.clone(it.output)
}

attachment_data_url :: proc(kind: string, mime: string, data: []byte) -> string {
	encoded, err := base64.encode(data)
	if err != nil do return ""
	url := fmt.aprintf("data:%s;base64,%s", mime, encoded)
	delete(encoded)
	return url
}

// append_attachment_parts emits the same attachment representation for tool
// results and user prompts: images become input_image, text files become an
// input_text part, and other files become input_file data URLs. Blob-backed
// attachments are expanded only when they are still active. Omitted, missing,
// and duplicate references become deterministic placeholder text.
append_attachment_parts :: proc(
	parts: ^json.Array,
	attachments: []Attachment,
	store: ^Attachment_Store = nil,
	seen_blobs: ^map[string]bool = nil,
	item_index: int = -1,
	newest_active: ^map[string]int = nil,
) {
	for att in attachments {
		if att.omitted {
			text := attachment_placeholder(att, "omitted")
			append(parts, text_part("input_text", text))
			delete(text)
			continue
		}
		if len(att.blob) > 0 {
			if newest_active != nil {
				if newest, ok := newest_active[att.blob]; ok && newest != item_index {
					text := attachment_placeholder(att, "duplicate")
					append(parts, text_part("input_text", text))
					delete(text)
					continue
				}
			}
			if seen_blobs != nil && seen_blobs[att.blob] {
				text := attachment_placeholder(att, "duplicate")
				append(parts, text_part("input_text", text))
				delete(text)
				continue
			}
			if seen_blobs != nil do seen_blobs[att.blob] = true
			if store == nil {
				text := attachment_placeholder(att, "missing")
				append(parts, text_part("input_text", text))
				delete(text)
				continue
			}
			if att.kind == "text" {
				text, err := attachment_store_read_text(store, att.blob)
				if len(err) > 0 {
					delete(err)
					text = attachment_placeholder(att, "missing")
				}
				file_text := fmt.aprintf("[Attached file: %s]\n%s", att.name, text)
				append(parts, text_part("input_text", file_text))
				delete(file_text)
				delete(text)
				continue
			}
			data, err := attachment_store_get(store, att.blob)
			if len(err) > 0 {
				delete(err)
				text := attachment_placeholder(att, "missing")
				append(parts, text_part("input_text", text))
				delete(text)
				continue
			}
			url := attachment_data_url(att.kind, att.mime, data)
			delete(data)
			if len(url) == 0 {
				text := attachment_placeholder(att, "missing")
				append(parts, text_part("input_text", text))
				delete(text)
				continue
			}
			if att.kind == "image" {
				p := make(json.Object)
				obj_set(&p, "type", str_value("input_image"))
				obj_set(&p, "detail", str_value("high"))
				obj_set(&p, "image_url", str_value(url))
				append(parts, p)
			} else {
				p := make(json.Object)
				obj_set(&p, "type", str_value("input_file"))
				obj_set(&p, "filename", str_value(att.name))
				obj_set(&p, "file_data", str_value(url))
				append(parts, p)
			}
			delete(url)
			continue
		}

		// Legacy inline representation.
		switch att.kind {
		case "image":
			p := make(json.Object)
			obj_set(&p, "type", str_value("input_image"))
			obj_set(&p, "detail", str_value("high"))
			obj_set(&p, "image_url", str_value(att.url))
			append(parts, p)
		case "text":
			file_text := fmt.aprintf("[Attached file: %s]\n%s", att.name, att.text)
			append(parts, text_part("input_text", file_text))
			delete(file_text)
		case "binary":
			p := make(json.Object)
			obj_set(&p, "type", str_value("input_file"))
			obj_set(&p, "filename", str_value(att.name))
			obj_set(&p, "file_data", str_value(att.url))
			append(parts, p)
		}
	}
}

function_output_input :: proc(
	it: StoredItem,
	store: ^Attachment_Store = nil,
	seen_blobs: ^map[string]bool = nil,
	item_index: int = -1,
	newest_active: ^map[string]int = nil,
) -> json.Value {
	o := make(json.Object)
	obj_set(&o, "type", str_value("function_call_output"))
	obj_set(&o, "call_id", str_value(it.call_id))
	output_text := resolve_output_text(it, store)
	if len(it.attachments) == 0 {
		obj_set(&o, "output", str_value(output_text))
		delete(output_text)
		return o
	}
	parts := make(json.Array, 0, len(it.attachments) + 1)
	if len(output_text) > 0 {
		append(&parts, text_part("input_text", output_text))
	}
	append_attachment_parts(&parts, it.attachments, store, seen_blobs, item_index, newest_active)
	delete(output_text)
	if len(parts) == 0 {
		append(&parts, text_part("input_text", "[miagent empty tool output]"))
	}
	obj_set(&o, "output", parts)
	return o
}

// user_input keeps the prompt first and places the files immediately after it
// in the same message content array.
user_input :: proc(
	it: StoredItem,
	store: ^Attachment_Store = nil,
	seen_blobs: ^map[string]bool = nil,
	item_index: int = -1,
	newest_active: ^map[string]int = nil,
) -> json.Value {
	o := make(json.Object)
	obj_set(&o, "type", str_value("message"))
	obj_set(&o, "role", str_value("user"))
	parts := make(json.Array, 0, len(it.attachments) + 1)
	if len(it.content) > 0 do append(&parts, text_part("input_text", it.content))
	append_attachment_parts(&parts, it.attachments, store, seen_blobs, item_index, newest_active)
	if len(parts) == 0 {
		append(&parts, text_part("input_text", "[miagent empty message]"))
	}
	obj_set(&o, "content", parts)
	return o
}

nugget_input :: proc(it: StoredItem) -> json.Value {
	wrapped := fmt.aprintf(NUGGET_PREFIX, it.name, it.source)
	text := fmt.aprintf("%s%s%s", wrapped, it.content, NUGGET_SUFFIX)
	delete(wrapped)
	defer delete(text)
	return message_input("user", "input_text", text)
}

item_to_input :: proc(
	it: StoredItem,
	store: ^Attachment_Store = nil,
	seen_blobs: ^map[string]bool = nil,
	item_index: int = -1,
	newest_active: ^map[string]int = nil,
) -> json.Value {
	switch it.role {
	case "user":
		return user_input(it, store, seen_blobs, item_index, newest_active)
	case "compaction":
		return message_input("user", "input_text", fmt.aprintf("%s%s%s", COMPACTION_PREFIX, it.content, COMPACTION_SUFFIX))
	case "assistant":
		return message_input("assistant", "output_text", it.content)
	case "reasoning":
		if r, ok := it.reasoning.?; ok do return reasoning_input(&r)
		return nil
	case "function_call":
		return function_call_input(it)
	case "function_call_output":
		return function_output_input(it, store, seen_blobs, item_index, newest_active)
	case "nugget":
		return nugget_input(it)
	}
	return nil
}

// missing_output_input returns a truthful result for a call whose output was
// never persisted (for example, a crash between the call and its result). The
// Responses API rejects an unanswered call, so the session would otherwise be
// unusable no matter what the user did next.
missing_output_input :: proc(call_id: string) -> json.Value {
	env := tool_envelope(Tool_Result{code = -1, stderr = "not executed: tool output missing from session"})
	defer delete(env)
	o := make(json.Object)
	obj_set(&o, "type", str_value("function_call_output"))
	obj_set(&o, "call_id", str_value(call_id))
	obj_set(&o, "output", str_value(env))
	return o
}

// build_input converts stored items into Responses API input items. Tool
// outputs are emitted immediately after the block of calls they answer, even
// if the session stored something else (notably a nugget) between a later call
// and its output. Strict Responses API implementations require that adjacency:
// otherwise they report "No tool output found for tool call <id>" even though
// the output is present elsewhere in the request.
build_input :: proc(items: []StoredItem) -> []json.Value {
	return build_input_with_store(items, nil)
}

build_input_with_store :: proc(items: []StoredItem, store: ^Attachment_Store) -> []json.Value {
	seen_blobs := make(map[string]bool, 8)
	defer delete(seen_blobs)
	newest_active := make(map[string]int, 8)
	defer delete(newest_active)
	for it, i in items {
		for att in it.attachments {
			if len(att.blob) > 0 && !att.omitted do newest_active[att.blob] = i
		}
	}
	output_index := make(map[string]int, len(items))
	defer delete(output_index)
	for it, i in items {
		if it.role != "function_call_output" || len(it.call_id) == 0 do continue
		if _, exists := output_index[it.call_id]; !exists do output_index[it.call_id] = i
	}
	consumed := make([]bool, len(items))
	defer delete(consumed)

	out := make([dynamic]json.Value, 0, len(items))
	i := 0
	for i < len(items) {
		it := items[i]
		switch it.role {
		case "function_call":
			// Calls from one model response are contiguous. Emit the whole
			// block, then its outputs in call order, before moving on.
			start := i
			for i < len(items) && items[i].role == "function_call" do i += 1
			for k in start ..< i do append(&out, function_call_input(items[k]))
			for k in start ..< i {
				call_id := items[k].call_id
				if idx, ok := output_index[call_id]; ok && !consumed[idx] {
					consumed[idx] = true
					append(&out, function_output_input(items[idx], store, &seen_blobs, idx, &newest_active))
				} else {
					append(&out, missing_output_input(call_id))
				}
			}
		case "function_call_output":
			// Outputs paired with a call above were already emitted. Anything
			// left is an orphan or duplicate and would itself be rejected.
			i += 1
		case:
			if v := item_to_input(it, store, &seen_blobs, i, &newest_active); v != nil do append(&out, v)
			i += 1
		}
	}
	return out[:]
}

tool_value :: proc(t: Tool) -> json.Value {
	o := make(json.Object)
	obj_set(&o, "type", str_value("function"))
	obj_set(&o, "name", str_value(t.name))
	if len(t.description) > 0 do obj_set(&o, "description", str_value(t.description))
	obj_set(&o, "parameters", json.clone_value(t.parameters))
	return o
}

build_tools :: proc(tools: []Tool) -> []json.Value {
	out := make([]json.Value, len(tools))
	for t, i in tools do out[i] = tool_value(t)
	return out
}

// --- SSE -------------------------------------------------------------------

Stream_Event :: struct {
	kind:          string     `json:"type"`,
	item_id:       string     `json:"item_id,omitempty"`,
	delta:         string     `json:"delta,omitempty"`,
	text:          string     `json:"text,omitempty"`,
	message:       string     `json:"message,omitempty"`,
	content_index: int        `json:"content_index,omitempty"`,
	summary_index: int        `json:"summary_index,omitempty"`,
	item:          json.Value `json:"item,omitempty"`,
	response:      json.Value `json:"response,omitempty"`,
	error:         json.Value `json:"error,omitempty"`,
}

Turn_Accum :: struct {
	assistant: strings.Builder,
	got_assistant_delta: bool,

	reasoning_items: [dynamic]StoredItem,
	reasoning_index: map[string]int,

	fn_items: [dynamic]StoredItem,
	fn_index: map[string]int,

	completed: bool,
	final_items: []StoredItem,
	usage: Usage,
	got_usage: bool,
	progress: bool,
	err: string,
	// http_status is the provider's HTTP status for a failed attempt (0 when
	// the request succeeded and the stream failed, negative for a transport
	// error). run_model_turn needs it to tell a rate limit from a rejection.
	http_status: int,
	// retry_after is the server's Retry-After header, empty when absent.
	retry_after: string,
}

turn_accum_init :: proc() -> Turn_Accum {
	a := Turn_Accum{}
	a.assistant = strings.builder_make()
	a.reasoning_items = make([dynamic]StoredItem, 0, 4)
	a.reasoning_index = make(map[string]int)
	a.fn_items = make([dynamic]StoredItem, 0, 4)
	a.fn_index = make(map[string]int)
	return a
}

turn_accum_destroy :: proc(a: ^Turn_Accum) {
	delete(a.assistant.buf)
	for &it in a.reasoning_items do item_destroy(&it)
	delete(a.reasoning_items)
	for key in a.reasoning_index do delete(key)
	delete(a.reasoning_index)
	for &it in a.fn_items do item_destroy(&it)
	delete(a.fn_items)
	for key in a.fn_index do delete(key)
	delete(a.fn_index)
	for &it in a.final_items do item_destroy(&it)
	delete(a.final_items)
	delete(a.err)
	delete(a.retry_after)
}

// append_owned grows *dst by suffix and releases the previous value. The
// streaming path calls this once per delta; without the delete every prefix
// would remain allocated for the lifetime of the session.
append_owned :: proc(dst: ^string, suffix: string) {
	if len(suffix) == 0 do return
	previous := dst^
	dst^ = strings.concatenate({previous, suffix})
	delete(previous)
}

add_reasoning_delta :: proc(a: ^Turn_Accum, id: string, summary: bool, part_index: int, delta: string) {
	if len(id) == 0 || len(delta) == 0 do return
	idx, exists := a.reasoning_index[id]
	if !exists {
		idx = len(a.reasoning_items)
		a.reasoning_index[strings.clone(id)] = idx
		r := Reasoning{}
		r.id = strings.clone(id)
		append(&a.reasoning_items, StoredItem{role = "reasoning", reasoning = r})
	}
	r, _ := a.reasoning_items[idx].reasoning.?
	if summary {
		if part_index >= len(r.summary) {
			old := r.summary
			grown := make([]ReasoningPart, part_index + 1)
			copy(grown, old)
			for i in len(old) ..= part_index do grown[i] = ReasoningPart{kind = "summary_text", text = ""}
			delete(old)
			r.summary = grown
		}
		append_owned(&r.summary[part_index].text, delta)
	} else {
		if part_index >= len(r.content) {
			old := r.content
			grown := make([]ReasoningPart, part_index + 1)
			copy(grown, old)
			for i in len(old) ..= part_index do grown[i] = ReasoningPart{kind = "reasoning_text", text = ""}
			delete(old)
			r.content = grown
		}
		append_owned(&r.content[part_index].text, delta)
	}
	a.reasoning_items[idx].reasoning = r
}

add_fn :: proc(a: ^Turn_Accum, id: string) -> int {
	if idx, exists := a.fn_index[id]; exists do return idx
	a.fn_index[strings.clone(id)] = len(a.fn_items)
	append(&a.fn_items, StoredItem{role = "function_call"})
	return len(a.fn_items) - 1
}

streamed_items :: proc(a: ^Turn_Accum) -> []StoredItem {
	out := make([dynamic]StoredItem, 0, len(a.reasoning_items) + 1 + len(a.fn_items))
	for it in a.reasoning_items do append(&out, clone_item(it))
	answer := strings.to_string(a.assistant)
	if len(answer) > 0 {
		append(&out, StoredItem{role = "assistant", content = strings.clone(answer)})
	}
	for call in a.fn_items {
		if len(call.name) > 0 && len(call.call_id) > 0 {
			clone := call
			clone.name = strings.clone(call.name)
			clone.call_id = strings.clone(call.call_id)
			clone.arguments = strings.clone(call.arguments)
			append(&out, clone)
		}
	}
	return out[:]
}

read_reasoning_parts :: proc(ro: json.Object, key: string, out: ^[]ReasoningPart) {
	val, ok := jarr(jget(ro, key))
	if !ok do return
	parts := make([dynamic]ReasoningPart, 0, len(val))
	for p in val {
		po, pok := jobj(p)
		if !pok do continue
		append(&parts, ReasoningPart{
			kind = strings.clone(jstr(jget(po, "type"))),
			text = strings.clone(jstr(jget(po, "text"))),
		})
	}
	out^ = parts[:]
}

reasoning_destroy :: proc(r: ^Reasoning) {
	delete(r.id)
	delete(r.encrypted_content)
	for &p in r.summary do delete(p.text)
	for &p in r.content do delete(p.text)
	delete(r.summary)
	delete(r.content)
	r^ = {}
}

// parse_output_items converts response.output into stored items, matching the
// CLI's responseItems.
parse_output_items :: proc(response: json.Value) -> []StoredItem {
	ro, ok := jobj(response)
	if !ok do return nil
	output_value := jget(ro, "output")
	arr, ok2 := jarr(output_value)
	if !ok2 do return nil

	items := make([dynamic]StoredItem, 0, len(arr))
	for raw in arr {
		item_obj, is_obj := jobj(raw)
		if !is_obj do continue
		kind := jstr(jget(item_obj, "type"))
		switch kind {
		case "message":
			if jstr(jget(item_obj, "role")) != "assistant" do continue
			content, cok := jarr(jget(item_obj, "content"))
			if !cok do continue
			b := strings.builder_make()
			for part in content {
				po, pok := jobj(part)
				if !pok do continue
				if jstr(jget(po, "type")) == "output_text" {
					strings.write_string(&b, jstr(jget(po, "text")))
				}
			}
			text := strings.clone(strings.to_string(b))
			delete(b.buf)
			if len(text) > 0 do append(&items, StoredItem{role = "assistant", content = text})
		case "reasoning":
			r := Reasoning{}
			r.id = strings.clone(jstr(jget(item_obj, "id")))
			r.encrypted_content = strings.clone(jstr(jget(item_obj, "encrypted_content")))
			read_reasoning_parts(item_obj, "summary", &r.summary)
			read_reasoning_parts(item_obj, "content", &r.content)
			has_text := false
			for p in r.summary do if len(strings.trim_space(p.text)) > 0 do has_text = true
			for p in r.content do if len(strings.trim_space(p.text)) > 0 do has_text = true
			if !has_text && len(r.encrypted_content) == 0 {
				reasoning_destroy(&r)
				continue
			}
			append(&items, StoredItem{role = "reasoning", reasoning = r})
		case "function_call":
			call_id := jstr(jget(item_obj, "call_id"))
			name := jstr(jget(item_obj, "name"))
			if len(call_id) == 0 || len(name) == 0 do continue
			append(&items, StoredItem{
				role = "function_call",
				call_id = strings.clone(call_id),
				name = strings.clone(name),
				arguments = strings.clone(jstr(jget(item_obj, "arguments"))),
			})
		}
	}
	return items[:]
}

parse_usage :: proc(response: json.Value) -> (Usage, bool) {
	ro, ok := jobj(response)
	if !ok do return Usage{}, false
	uo, uok := jobj(jget(ro, "usage"))
	if !uok do return Usage{}, false
	u := Usage{
		input_tokens = jint(jget(uo, "input_tokens")),
		output_tokens = jint(jget(uo, "output_tokens")),
		total_tokens = jint(jget(uo, "total_tokens")),
	}
	if d, dok := jobj(jget(uo, "input_tokens_details")); dok {
		u.cached_tokens = jint(jget(d, "cached_tokens"))
	}
	if d, dok := jobj(jget(uo, "output_tokens_details")); dok {
		u.reasoning_tokens = jint(jget(d, "reasoning_tokens"))
	}
	return u, true
}

SSE_State :: struct {
	h:              ^Harness,
	turn:           ^Turn_Accum,
	pending:        strings.Builder,
	data:           strings.Builder,
	aborted:        bool,
	emit_live:      bool,
}

handle_stream_payload :: proc(state: ^SSE_State, payload: string) {
	handle_stream_event(state, payload)
}

sse_write_cb :: proc "c" (userdata: rawptr, data: cstring, size: uint) -> uint {
	context = runtime.default_context()
	state := cast(^SSE_State)userdata
	if h_cancelled(state.h) {
		state.aborted = true
		return 0
	}
	ptr := cast([^]u8)data
	chunk := string(ptr[:size])
	strings.write_string(&state.pending, chunk)

	text := strings.to_string(state.pending)
	start := 0
	for i in 0 ..< len(text) {
		if text[i] != '\n' do continue
		line := text[start:i]
		if len(line) > 0 && line[len(line) - 1] == '\r' do line = line[:len(line) - 1]
		start = i + 1
		if len(line) == 0 {
			if strings.builder_len(state.data) > 0 {
				payload := strings.to_string(state.data)
				handle_stream_payload(state, payload)
				strings.builder_reset(&state.data)
			}
			continue
		}
		if strings.has_prefix(line, "data:") {
			value := line[5:]
			if len(value) > 0 && value[0] == ' ' do value = value[1:]
			if strings.builder_len(state.data) > 0 do strings.write_byte(&state.data, '\n')
			strings.write_string(&state.data, value)
		}
	}
	if start > 0 {
		remaining := strings.clone(text[start:])
		strings.builder_reset(&state.pending)
		strings.write_string(&state.pending, remaining)
		delete(remaining)
	}
	return uint(size)
}

stream_event_destroy :: proc(ev: ^Stream_Event) {
	delete(ev.kind)
	delete(ev.item_id)
	delete(ev.delta)
	delete(ev.text)
	delete(ev.message)
	if ev.item != nil do json.destroy_value(ev.item)
	if ev.response != nil do json.destroy_value(ev.response)
	if ev.error != nil do json.destroy_value(ev.error)
	ev^ = {}
}

handle_stream_event :: proc(state: ^SSE_State, payload: string) {
	if len(strings.trim_space(payload)) == 0 do return
	ev: Stream_Event
	if err := json.unmarshal_string(payload, &ev); err != nil {
		if len(state.turn.err) == 0 do state.turn.err = fmt.aprintf("bad stream event: %v", err)
		return
	}
	defer stream_event_destroy(&ev)
	a := state.turn
	h := state.h

	switch ev.kind {
	case "response.reasoning_text.delta":
		if len(ev.delta) > 0 {
			a.progress = true
			add_reasoning_delta(a, ev.item_id, false, ev.content_index, ev.delta)
			if state.emit_live do h_emit_reasoning_delta(h, ev.delta)
		}
	case "response.reasoning_summary_text.delta":
		if len(ev.delta) > 0 {
			a.progress = true
			add_reasoning_delta(a, ev.item_id, true, ev.summary_index, ev.delta)
			if state.emit_live do h_emit_reasoning_delta(h, ev.delta)
		}
	case "response.output_text.delta":
		if len(ev.delta) > 0 {
			a.progress = true
			a.got_assistant_delta = true
			strings.write_string(&a.assistant, ev.delta)
			if state.emit_live do h_emit_assistant_delta(h, ev.delta)
		}
	case "response.function_call_arguments.delta":
		if len(ev.item_id) > 0 {
			a.progress = true
			idx := add_fn(a, ev.item_id)
			append_owned(&a.fn_items[idx].arguments, ev.delta)
		}
	case "response.output_item.added":
		if item, ok := jobj(ev.item); ok {
			kind := jstr(jget(item, "type"))
			if kind == "function_call" {
				a.progress = true
				id := jstr(jget(item, "id"))
				idx := add_fn(a, id)
				name := jstr(jget(item, "name"))
				call_id := jstr(jget(item, "call_id"))
				if len(name) > 0 {
					delete(a.fn_items[idx].name)
					a.fn_items[idx].name = strings.clone(name)
				}
				if len(call_id) > 0 {
					delete(a.fn_items[idx].call_id)
					a.fn_items[idx].call_id = strings.clone(call_id)
				}
			}
		}
	case "response.output_item.done":
		// The completed item may carry fields the deltas did not, notably
		// reasoning IDs and encrypted content. It is also authoritative for a
		// function call's call_id.
		if item, ok := jobobj_item(ev.item); ok {
			kind := jstr(jget(item, "type"))
			if kind == "function_call" {
				id := jstr(jget(item, "id"))
				if len(id) > 0 {
					idx := add_fn(a, id)
					if n := jstr(jget(item, "name")); len(n) > 0 {
						delete(a.fn_items[idx].name)
						a.fn_items[idx].name = strings.clone(n)
					}
					if c := jstr(jget(item, "call_id")); len(c) > 0 {
						delete(a.fn_items[idx].call_id)
						a.fn_items[idx].call_id = strings.clone(c)
					}
					if len(a.fn_items[idx].arguments) == 0 {
						a.fn_items[idx].arguments = strings.clone(jstr(jget(item, "arguments")))
					}
				}
			}
		}
	case "response.completed":
		a.completed = true
		a.final_items = parse_output_items(ev.response)
		if u, ok := parse_usage(ev.response); ok {
			a.usage = u
			a.got_usage = true
		}
		// Some compatible servers stream no text deltas but put the answer in
		// the completed response's output. Emit it now so the UI is not empty.
		if !a.got_assistant_delta {
			if text := assistant_text_of(a.final_items); len(text) > 0 {
				strings.write_string(&a.assistant, text)
				if state.emit_live do h_emit_assistant_delta(h, text)
				a.progress = true
			}
		}
	case "response.failed":
		msg := "response failed"
		if ro, ok := jobj(ev.response); ok {
			if eo, eok := jobj(jget(ro, "error")); eok {
				if m := jstr(jget(eo, "message")); len(m) > 0 do msg = m
			}
		}
		a.err = fmt.aprintf("%s", msg)
	case "response.incomplete":
		msg := "response incomplete"
		if ro, ok := jobj(ev.response); ok {
			if eo, eok := jobj(jget(ro, "error")); eok {
				if m := jstr(jget(eo, "message")); len(m) > 0 do msg = fmt.aprintf("response incomplete: %s", m)
			}
		}
		if len(a.err) == 0 do a.err = strings.clone(msg)
	case "error":
		msg := ev.message
		if len(msg) == 0 {
			if eo, ok := jobj(ev.error); ok do msg = jstr(jget(eo, "message"))
		}
		if len(msg) == 0 do msg = "unknown stream error"
		a.err = fmt.aprintf("%s", msg)
	}
}

jobobj_item :: proc(v: json.Value) -> (json.Object, bool) {
	return jobj(v)
}

assistant_text_of :: proc(items: []StoredItem) -> string {
	b := strings.builder_make()
	defer delete(b.buf)
	for it in items {
		if it.role == "assistant" do strings.write_string(&b, it.content)
	}
	return strings.clone(strings.to_string(b))
}

// marshal_request encodes a request body with a deterministic key order.
//
// Requests are assembled from json.Value objects, and a json.Object is a map
// whose iteration order varies between allocations. Marshal it as-is and every
// turn re-emits the same tools and items with a different key order. Providers
// cache on an exact token prefix, and the Responses API flattens the tool
// schemas ahead of the conversation, so that alone makes every request a cache
// miss from its first token. Sorted maps also match what the Go CLI produces:
// its tool definitions go through map[string]any, which encoding/json sorts.
marshal_request :: proc(request: Request) -> ([]byte, json.Marshal_Error) {
	return json.marshal(request, {sort_maps_by_key = true})
}

// h_call_context builds the provider/model request context for the harness's
// current selection. Returns false when the config has no usable selection.
h_call_context :: proc(h: ^Harness) -> (ctx: Call_Context, ok: bool) {
	if !h.config.has_selection || len(h.config.model) == 0 do return {}, false
	pi := find_provider_index(h.config.providers, h.config.provider_id)
	if pi < 0 do return {}, false
	provider := &h.config.providers[pi]
	model_ptr: ^Model_Spec
	if mi := find_model_index(provider.catalog, h.config.model); mi >= 0 {
		model_ptr = &provider.catalog[mi]
	}
	ctx = Call_Context{
		cfg      = &h.config,
		provider = provider,
		model    = model_ptr,
		api_key  = h.config.api_key,
	}
	return ctx, true
}

h_request_session_id :: proc(h: ^Harness) -> string {
	if len(h.session.path) > 0 do return session_id_for_path(h.session.path)
	return session_id_for_feature("completion", h.config.project_dir)
}

// stream_model_turn performs one streaming request. On success it returns the
// response items and usage. On failure it returns the partial items plus
// whether any model output arrived.
stream_model_turn :: proc(h: ^Harness, input: []json.Value, tools: []json.Value, emit_live := true) -> (Turn_Accum, string) {
	a := turn_accum_init()
	if len(h.config.model) == 0 || !h.config.has_selection {
		a.err = strings.clone("no model selected: choose a provider and model")
		return a, a.err
	}
	ctx, ctx_ok := h_call_context(h)
	if !ctx_ok {
		a.err = fmt.aprintf("selected provider %q is not configured", h.config.provider_id)
		return a, a.err
	}
	ctx.session_id = h_request_session_id(h)
	defer delete(ctx.session_id)

	request := Request{
		model = h.config.model,
		instructions = h.config.instructions,
		input = input,
		tools = tools,
		stream = true,
	}
	if len(h.config.reasoning_effort) > 0 {
		request.reasoning = Reasoning_Config{effort = h.config.reasoning_effort}
	}
	body, jerr := marshal_request(request)
	if jerr != nil {
		a.err = fmt.aprintf("encoding request: %v", jerr)
		return a, a.err
	}
	defer delete(body)
	if h.config.request_hard_bytes > 0 && i64(len(body)) > h.config.request_hard_bytes {
		a.err = fmt.aprintf("request body is %d bytes, over the %d-byte hard limit; run /shake or /compact to drop payloads before sending",
			len(body), h.config.request_hard_bytes)
		return a, a.err
	}

	endpoint := adapter_inference_url(ctx.provider)
	if len(endpoint) == 0 {
		a.err = fmt.aprintf("provider %s has no endpoint", ctx.provider.id)
		return a, a.err
	}
	defer delete(endpoint)

	headers, herr := request_headers(&ctx, true)
	if herr != "" {
		a.err = herr
		return a, a.err
	}
	defer free_headers(headers)
	cs, cerr := headers_to_cstrings(headers)
	if cerr != "" {
		a.err = cerr
		return a, a.err
	}
	ua := adapter_user_agent(ctx.provider)
	defer delete(ua)

	turn_info_request(h, h.config.model, endpoint, len(input), len(tools), len(body), len(h.config.instructions))

	state := SSE_State{h = h, turn = &a, emit_live = emit_live}
	state.pending = strings.builder_make()
	state.data = strings.builder_make()
	defer {
		delete(state.pending.buf)
		delete(state.data.buf)
	}

	errbuf: [2048]u8
	retrybuf: [128]u8
	status := mi_http_post_stream_headers_retry(
		cstring_copy(endpoint),
		raw_data(cs),
		i32(len(cs)),
		cstring_copy(ua),
		cstring(raw_data(body)),
		uint(len(body)),
		sse_write_cb,
		&state,
		&errbuf[0],
		uint(len(errbuf)),
		&h.cancel,
		&retrybuf[0],
		uint(len(retrybuf)),
	)
	if status == -2 || state.aborted || h_cancelled(h) {
		a.err = strings.clone("interrupted")
		return a, a.err
	}
	if status != 0 {
		a.http_status = int(status)
		if retry := strings.trim_space(string(cstring(&retrybuf[0]))); len(retry) > 0 {
			a.retry_after = strings.clone(retry)
		}
		msg := strings.trim_space(string(cstring(&errbuf[0])))
		if len(msg) == 0 do msg = "request failed"
		a.err = strings.clone(msg)
		return a, a.err
	}
	if len(a.err) > 0 do return a, a.err
	if !a.completed {
		a.err = strings.clone("stream ended before response.completed")
		return a, a.err
	}
	return a, ""
}

// take_turn_items transfers ownership of the turn's items to the caller. The
// accumulator is left empty so its destructor cannot free them twice.
take_turn_items :: proc(a: ^Turn_Accum) -> []StoredItem {
	if len(a.final_items) > 0 {
		items := a.final_items
		a.final_items = nil
		for &it in a.reasoning_items do item_destroy(&it)
		clear(&a.reasoning_items)
		for &it in a.fn_items do item_destroy(&it)
		clear(&a.fn_items)
		strings.builder_reset(&a.assistant)
		return items
	}

	items := streamed_items(a)
	// streamed_items copied the reasoning and call items by value; move their
	// contents out of the accumulator and leave the accumulator empty.
	for &it in a.reasoning_items do item_destroy(&it)
	clear(&a.reasoning_items)
	for &it in a.fn_items do item_destroy(&it)
	clear(&a.fn_items)
	strings.builder_reset(&a.assistant)
	return items
}

turn_has_function_call :: proc(items: []StoredItem) -> bool {
	for it in items do if it.role == "function_call" do return true
	return false
}


// --- non-streaming summarization ------------------------------------------

HTTP_Collect_State :: struct {
	body: strings.Builder,
}

http_collect_cb :: proc "c" (userdata: rawptr, data: cstring, size: uint) -> uint {
	context = runtime.default_context()
	state := cast(^HTTP_Collect_State)userdata
	ptr := cast([^]u8)data
	strings.write_string(&state.body, string(ptr[:size]))
	return uint(size)
}

response_output_text :: proc(response: json.Value) -> string {
	ro, ok := jobj(response)
	if !ok do return ""
	if top := jstr(jget(ro, "output_text")); len(top) > 0 do return strings.clone(top)
	output, ok2 := jarr(jget(ro, "output"))
	if !ok2 do return ""
	b := strings.builder_make()
	defer delete(b.buf)
	for raw in output {
		item, iok := jobj(raw)
		if !iok do continue
		if jstr(jget(item, "type")) != "message" do continue
		if jstr(jget(item, "role")) != "assistant" do continue
		content, cok := jarr(jget(item, "content"))
		if !cok do continue
		for part in content {
			po, pok := jobj(part)
			if !pok do continue
			if jstr(jget(po, "type")) == "output_text" do strings.write_string(&b, jstr(jget(po, "text")))
		}
	}
	return strings.clone(strings.to_string(b))
}

// summarize is the non-streaming model call /new, /desc, /compact, and MiMail's
// one-shot completions use. It sends one user message with the given system
// prompt, the caller's max tokens, and reasoning disabled.
summarize :: proc(h: ^Harness, system, prompt: string, max_tokens: int) -> (string, Usage, string) {
	if len(h.config.model) == 0 || !h.config.has_selection {
		return "", Usage{}, "no model selected: choose a provider and model"
	}
	ctx, ctx_ok := h_call_context(h)
	if !ctx_ok do return "", Usage{}, fmt.aprintf("selected provider %q is not configured", h.config.provider_id)
	ctx.session_id = h_request_session_id(h)
	defer delete(ctx.session_id)

	input := make([]json.Value, 1)
	input[0] = message_input("user", "input_text", prompt)
	defer {
		json.destroy_value(input[0])
		delete(input)
	}
	request := Request{
		model = h.config.model,
		instructions = system,
		input = input,
		reasoning = Reasoning_Config{effort = "none"},
		max_output_tokens = max_tokens,
		stream = false,
	}
	data, jerr := marshal_request(request)
	if jerr != nil do return "", Usage{}, fmt.aprintf("encoding summarization request: %v", jerr)
	body := data
	defer delete(body)

	endpoint := adapter_inference_url(ctx.provider)
	if len(endpoint) == 0 do return "", Usage{}, fmt.aprintf("provider %s has no endpoint", ctx.provider.id)
	defer delete(endpoint)

	headers, herr := request_headers(&ctx, false)
	if herr != "" do return "", Usage{}, herr
	defer free_headers(headers)
	cs, cerr := headers_to_cstrings(headers)
	if cerr != "" do return "", Usage{}, cerr
	ua := adapter_user_agent(ctx.provider)
	defer delete(ua)

	state := HTTP_Collect_State{body = strings.builder_make()}
	defer delete(state.body.buf)
	errbuf: [2048]u8
	status := mi_http_post_stream_headers(
		cstring_copy(endpoint),
		raw_data(cs),
		i32(len(cs)),
		cstring_copy(ua),
		cstring(raw_data(body)),
		uint(len(body)),
		http_collect_cb,
		&state,
		&errbuf[0],
		uint(len(errbuf)),
		&h.cancel,
	)
	if status == -2 || h_cancelled(h) do return "", Usage{}, "interrupted"
	if status != 0 {
		msg := strings.trim_space(string(cstring(&errbuf[0])))
		if len(msg) == 0 do msg = "summarization request failed"
		return "", Usage{}, strings.clone(msg)
	}

	payload := strings.to_string(state.body)
	if len(strings.trim_space(payload)) == 0 do return "", Usage{}, "summarization returned an empty response"
	value, perr := json.parse_string(payload)
	if perr != nil do return "", Usage{}, fmt.aprintf("bad summarization response: %v", perr)
	defer json.destroy_value(value)

	ro, ok := jobj(value)
	if !ok do return "", Usage{}, "bad summarization response"
	if status_text := jstr(jget(ro, "status")); len(status_text) > 0 && status_text != "completed" {
		msg := status_text
		if eo, eok := jobj(jget(ro, "error")); eok {
			if m := jstr(jget(eo, "message")); len(m) > 0 do msg = m
		}
		return "", Usage{}, fmt.aprintf("summarization response %s", msg)
	}

	extracted := response_output_text(value)
	u: Usage
	if parsed, uok := parse_usage(value); uok do u = parsed
	text := strings.trim_space(extracted)
	if len(text) == 0 {
		delete(extracted)
		return "", Usage{}, "summarization returned no text"
	}
	result := strings.clone(text)
	delete(extracted)
	return result, u, ""
}

// --- model listing (/models) ----------------------------------------------

model_list_text :: proc(h: ^Harness) -> (string, string) {
	b := strings.builder_make()
	if len(h.config.providers) == 0 {
		strings.write_string(&b, "no model providers configured (create models.json)\n")
		return strings.to_string(b), ""
	}
	for pi in 0 ..< len(h.config.providers) {
		p := &h.config.providers[pi]
		if !p.enabled do continue
		endpoint := provider_endpoint_base(p)
		fmt.sbprintf(&b, "provider %s (%s)", p.id, adapter_name(p.adapter))
		if len(endpoint) > 0 do fmt.sbprintf(&b, "  endpoint %s", endpoint)
		strings.write_string(&b, "\n")
		width := 0
		for m in p.catalog do width = max(width, len(m.id))
		if len(p.catalog) == 0 {
			strings.write_string(&b, "  (no models)")
			if p.auto_models do strings.write_string(&b, " — refresh models to discover them")
			strings.write_string(&b, "\n")
		}
		for m in p.catalog {
			if !m.enabled do continue
			marker := "  "
			if h.config.has_selection && h.config.provider_id == p.id && h.config.model == m.id do marker = "* "
			pad := width - len(m.id)
			ctx_text := "ctx unknown"
			if m.context_max > 0 do ctx_text = fmt.tprintf("ctx %d", m.context_max)
			eff := "effort unknown"
			if m.efforts_known {
				if len(m.efforts) == 0 {
					eff = "no effort"
				} else {
					joined := strings.join(m.efforts, ", ")
					eff = fmt.tprintf("effort %s", joined)
					delete(joined)
				}
			}
			fmt.sbprintf(&b, "%s%s%s  %s  %s\n", marker, m.id,
				strings.repeat(" ", pad, context.temp_allocator), ctx_text, eff)
		}
		// Diagnostic live listing; failure does not hide the configured catalog.
		ids, lerr := fetch_remote_model_ids(h, p)
		if lerr != "" {
			fmt.sbprintf(&b, "  live: %s\n", lerr)
		} else {
			fmt.sbprintf(&b, "  live: endpoint lists %d model%s\n", len(ids), len(ids) == 1 ? "" : "s")
			for id in ids do delete(id)
			delete(ids)
		}
	}
	if h.config.has_selection {
		eff := len(h.config.reasoning_effort) > 0 ? h.config.reasoning_effort : "default"
		fmt.sbprintf(&b, "selected: %s/%s (effort %s)\n", h.config.provider_id, h.config.model, eff)
	} else {
		strings.write_string(&b, "no model selected\n")
	}
	return strings.to_string(b), ""
}

fetch_remote_model_ids :: proc(h: ^Harness, p: ^Provider_Spec) -> ([]string, string) {
	MAX_MODELS_BYTES :: 8 << 20
	url := adapter_models_url(p)
	if len(url) == 0 do return nil, strings.clone("no model list URL")
	defer delete(url)
	ua := adapter_user_agent(p)
	defer delete(ua)
	dctx := Discovery_Context{cfg = &h.config, provider = p, api_key = p.api_key_resolved, user_agent = ua}
	headers, herr := discovery_headers(&dctx)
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
		cstring_copy(url), raw_data(cs), i32(len(cs)), cstring_copy(ua),
		raw_data(buf), uint(len(buf)), &outlen, raw_data(errbuf), uint(errcap),
	)
	if status != 0 {
		msg := strings.trim_space(string(cstring(&errbuf[0])))
		if len(msg) == 0 do msg = "model list request failed"
		return nil, strings.clone(msg)
	}
	payload := string(buf[:outlen])
	root, perr := json.parse_string(payload)
	if perr != nil do return nil, fmt.aprintf("model list: %v", perr)
	defer json.destroy_value(root)
	out := make([dynamic]string, 0, 16)
	if ro, rok := jobj(root); rok {
		data: json.Array
		if d, dok := jarr(jget(ro, "data")); dok {
			data = d
		} else if d2, dok2 := jarr(jget(ro, "models")); dok2 {
			data = d2
		}
		for raw in data {
			if obj, ook := jobj(raw); ook {
				id := strings.trim_space(jstr(jget(obj, "id")))
				if len(id) > 0 do append(&out, strings.clone(id))
			} else if s2, sok := raw.(json.String); sok {
				id := strings.trim_space(string(s2))
				if len(id) > 0 do append(&out, strings.clone(id))
			}
		}
	}
	return out[:], ""
}

cmd_models :: proc(h: ^Harness) -> string {
	text, err := model_list_text(h)
	if err != "" do return err
	defer delete(text)
	h_emit_note(h, text)
	return ""
}

// Completion_Result is the non-streaming model call shared with sibling
// frontends such as MiMail's classifier and daily brief.
Completion_Result :: struct {
	text:  string,
	usage: Usage,
	err:   string,
}

// harness_complete_in loads the shared model configuration rooted at
// project_dir, resolves the given model reference ("provider/model" or a bare
// id), and performs one non-streaming completion. It does not start a worker
// or touch sessions.
harness_complete_in :: proc(project_dir, model_ref, system, prompt: string, max_tokens: int) -> Completion_Result {
	cfg := config_load_for(project_dir)
	defer config_destroy(&cfg)
	ref := strings.trim_space(model_ref)
	if len(ref) == 0 do return Completion_Result{err = strings.clone("no model specified")}
	if err := config_apply_model_ref(&cfg, ref); err != "" {
		return Completion_Result{err = err}
	}
	h: Harness
	h.config = cfg
	text, usage, err := summarize(&h, system, prompt, max_tokens)
	return Completion_Result{text = text, usage = usage, err = err}
}

harness_complete :: proc(system, prompt: string, max_tokens: int) -> Completion_Result {
	return harness_complete_in(".", "", system, prompt, max_tokens)
}

// Buffered_HTTP_Result is a simple JSON POST result for sibling frontends that
// need a one-shot model call outside the conversation loop.
Buffered_HTTP_Result :: struct {
	status: int,
	body:   string,
	err:    string,
}

harness_http_post_json_header :: proc(url, header_name, header_value, body: string) -> Buffered_HTTP_Result {
	state := HTTP_Collect_State{body = strings.builder_make()}
	errbuf: [2048]u8
	status := mi_http_post_stream_header(
		cstring_copy(url),
		cstring_copy(header_name),
		cstring_copy(header_value),
		cstring(raw_data(body)),
		uint(len(body)),
		cstring_copy("application/json"),
		http_collect_cb,
		&state,
		&errbuf[0],
		uint(len(errbuf)),
		nil,
	)
	if status == 0 {
		return Buffered_HTTP_Result{status = 0, body = strings.to_string(state.body)}
	}
	msg := strings.trim_space(string(cstring(&errbuf[0])))
	if len(msg) == 0 do msg = "HTTP request failed"
	return Buffered_HTTP_Result{
		status = int(status),
		body = strings.to_string(state.body),
		err = strings.clone(msg),
	}
}

harness_http_post_json :: proc(url, api_key, body: string) -> Buffered_HTTP_Result {
	state := HTTP_Collect_State{body = strings.builder_make()}
	errbuf: [2048]u8
	status := mi_http_post_stream(
		cstring_copy(url),
		cstring_copy(api_key),
		cstring(raw_data(body)),
		uint(len(body)),
		cstring_copy("application/json"),
		http_collect_cb,
		&state,
		&errbuf[0],
		uint(len(errbuf)),
		nil,
	)
	if status != 0 {
		delete(state.body.buf)
		msg := strings.trim_space(string(cstring(&errbuf[0])))
		if len(msg) == 0 do msg = "HTTP request failed"
		return Buffered_HTTP_Result{status = int(status), err = strings.clone(msg)}
	}
	return Buffered_HTTP_Result{status = 0, body = strings.to_string(state.body)}
}

buffered_result_destroy :: proc(r: ^Buffered_HTTP_Result) {
	delete(r.body)
	delete(r.err)
	r^ = {}
}
