// Shared conversation state for MiAgent and MiMail. This half of the
// transcript knows how to build messages from harness events and loaded
// sessions; the renderer and composer stay in each frontend.
package turnview

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import harness "../../src/harness"
import markdown "../markdown"
import ui "../ui"


View_Kind :: enum {
	Note,
	User,
	Assistant,
	Reasoning,
	Tool,
	Error,
}

View_Status :: enum {
	None,
	Running,
	Ok,
	Failed,
}

View_Message :: struct {
	kind:    View_Kind,
	text:    string,
	name:    string,
	meta:    string,
	call_id: string,
	args:    string,
	stdout:  string,
	stderr:  string,
	status:  View_Status,
	code:    int,
	open:    bool,

	// Streaming strings are appended through builders so a long answer or a
	// chatty tool does not become an O(n^2) copy every delta. The public
	// text/stdout/stderr fields are views into these buffers while a builder
	// is in use.
	text_buf:   strings.Builder,
	stdout_buf: strings.Builder,
	stderr_buf: strings.Builder,

	// Render-height cache. Messages outside the transcript viewport are skipped
	// entirely once their height has been measured once at the current width.
	cached_height: f32,
	cached_width:  f32,
	height_valid:  bool,
}

Conversation_View :: struct {
	messages:        [dynamic]View_Message,
	assistant_index: int,
	reasoning_index: int,
	// True between a user prompt and Turn_End/Action_End. Auto-collapse is
	// deferred until the work item finishes so a block cannot be compacted the
	// moment a tool call settles while the agent is still working.
	turn_running:    bool,

	context_tokens:   int,
	context_limit:    int,
	context_measured: bool,
	message_count:    int,
	tool_count:       int,

	model:        string,
	session_path: string,

	scroll_pending:  int,
	follow:          bool,
	last_scroll_y:      f32,
	layout_width:       f32,
	pending_width:      f32,
	width_stable_frames: int,
	layout_ready:        bool,
	session_changed:     bool,
	// Reflow anchoring: distance from the bottom of the transcript that the
	// viewport should keep after message heights have been recalculated.
	reflow_pending:      bool,
	reflow_from_bottom:  f32,
	sel:                ui.Sel_State,

	// A press that began on a link is held until release so dragging can still
	// select text over a link without opening it. The URL is cloned because the
	// frame-local link record it came from is gone by the next frame.
	link_press_url:    string,
	link_press_x:      f32,
	link_press_y:      f32,
	link_press_active: bool,

	// Image clicks open a viewer on release. The cache entry pointer is stable
	// for the lifetime of the cache, so it is safe to hold across frames.
	image_press_asset:  ^markdown.Image_Entry,
	image_press_x:      f32,
	image_press_y:      f32,
	image_press_active: bool,
}

view_init :: proc(v: ^Conversation_View) {
	v.messages = make([dynamic]View_Message, 0, 64)
	v.assistant_index = -1
	v.reasoning_index = -1
	v.scroll_pending = 4
	v.follow = true
	ui.sel_init(&v.sel)
}

// format_count inserts thousands separators for token counts in the header.
format_count :: proc(n: int) -> string {
	if n < 0 do return fmt.tprintf("-%s", format_count(-n))
	s := fmt.tprintf("%d", n)
	if len(s) <= 3 do return s
	b := strings.builder_make(context.temp_allocator)
	head := len(s) % 3
	if head == 0 do head = 3
	strings.write_string(&b, s[:head])
	for i := head; i < len(s); i += 3 {
		strings.write_byte(&b, ',')
		strings.write_string(&b, s[i:i + 3])
	}
	return strings.to_string(b)
}

// strip_ansi removes terminal SGR/CSI sequences from tool output for display.
// The model still receives the raw bytes in the tool envelope.
strip_ansi :: proc(s: string) -> string {
	if !strings.contains(s, "\x1b") do return s
	b := strings.builder_make()
	i := 0
	for i < len(s) {
		if s[i] == 0x1b && i + 1 < len(s) {
			if s[i + 1] == '[' {
				i += 2
				for i < len(s) && !(s[i] >= 0x40 && s[i] <= 0x7e) do i += 1
				if i < len(s) do i += 1
				continue
			}
			i += 2
			continue
		}
		strings.write_byte(&b, s[i])
		i += 1
	}
	return strings.to_string(b)
}

view_clear_messages :: proc(v: ^Conversation_View) {
	for &m in v.messages do view_message_destroy(&m)
	clear(&v.messages)
	v.assistant_index = -1
	v.reasoning_index = -1
	v.message_count = 0
	v.tool_count = 0
	v.layout_width = 0
	v.pending_width = 0
	v.width_stable_frames = 0
	v.layout_ready = false
	v.last_scroll_y = 0
	v.reflow_pending = false
	v.reflow_from_bottom = 0
	v.turn_running = false
	delete(v.link_press_url)
	v.link_press_url = ""
	v.link_press_active = false
	v.image_press_asset = nil
	v.image_press_active = false
	ui.sel_clear(&v.sel)
}

// view_arm_reflow_anchor records how far the viewport is from the bottom so
// the next frame can restore that position after message heights change.
view_arm_reflow_anchor :: proc(v: ^Conversation_View, old_max, old_scroll: f32) {
	if v.reflow_pending do return
	distance := max(old_max - old_scroll, 0)
	if v.follow || old_scroll >= old_max - 2 do distance = 0
	v.reflow_from_bottom = distance
	v.reflow_pending = true
	v.scroll_pending = 0
}

view_message_destroy :: proc(m: ^View_Message) {
	if m.text_buf.buf != nil {
		delete(m.text_buf.buf)
	} else {
		delete(m.text)
	}
	if m.stdout_buf.buf != nil {
		delete(m.stdout_buf.buf)
	} else {
		delete(m.stdout)
	}
	if m.stderr_buf.buf != nil {
		delete(m.stderr_buf.buf)
	} else {
		delete(m.stderr)
	}
	delete(m.name)
	delete(m.meta)
	delete(m.call_id)
	delete(m.args)
	m^ = {}
}

view_destroy :: proc(v: ^Conversation_View) {
	for &m in v.messages do view_message_destroy(&m)
	delete(v.messages)
	delete(v.model)
	delete(v.session_path)
	delete(v.link_press_url)
	ui.sel_destroy(&v.sel)
}

view_append :: proc(v: ^Conversation_View, m: View_Message) {
	msg := m
	msg.text = strings.clone(m.text)
	msg.name = strings.clone(m.name)
	msg.meta = strings.clone(m.meta)
	msg.call_id = strings.clone(m.call_id)
	msg.args = strings.clone(m.args)
	msg.stdout = strings.clone(m.stdout)
	msg.stderr = strings.clone(m.stderr)
	append(&v.messages, msg)
	v.message_count = len(v.messages)
	v.scroll_pending = 4
}

view_add_note :: proc(v: ^Conversation_View, text: string) {
	view_append(v, View_Message{kind = .Note, text = text})
}

view_add_error :: proc(v: ^Conversation_View, text: string) {
	view_append(v, View_Message{kind = .Error, text = text})
}

view_add_user :: proc(v: ^Conversation_View, text: string) {
	view_append(v, View_Message{kind = .User, text = text})
	v.follow = true
}

view_add_user_meta :: proc(v: ^Conversation_View, text, meta: string) {
	view_append(v, View_Message{kind = .User, text = text, meta = meta})
	v.follow = true
}

view_append_to :: proc(v: ^Conversation_View, idx: int, text: string, field: int) {
	if idx < 0 || idx >= len(v.messages) || len(text) == 0 do return
	m := &v.messages[idx]
	switch field {
	case 0:
		if m.text_buf.buf == nil {
			m.text_buf = strings.builder_make()
			if len(m.text) > 0 do strings.write_string(&m.text_buf, m.text)
			delete(m.text)
		}
		strings.write_string(&m.text_buf, text)
		m.text = strings.to_string(m.text_buf)
	case 1:
		clean := strip_ansi(text)
		if m.stdout_buf.buf == nil {
			m.stdout_buf = strings.builder_make()
			if len(m.stdout) > 0 do strings.write_string(&m.stdout_buf, m.stdout)
			delete(m.stdout)
		}
		strings.write_string(&m.stdout_buf, clean)
		m.stdout = strings.to_string(m.stdout_buf)
		if clean != text do delete(clean)
	case 2:
		clean := strip_ansi(text)
		if m.stderr_buf.buf == nil {
			m.stderr_buf = strings.builder_make()
			if len(m.stderr) > 0 do strings.write_string(&m.stderr_buf, m.stderr)
			delete(m.stderr)
		}
		strings.write_string(&m.stderr_buf, clean)
		m.stderr = strings.to_string(m.stderr_buf)
		if clean != text do delete(clean)
	}
	m.height_valid = false
	v.scroll_pending = 2
}

view_set_assistant_text :: proc(v: ^Conversation_View, text: string) {
	idx := v.assistant_index
	if idx >= 0 && idx < len(v.messages) && v.messages[idx].kind == .Assistant {
		m := &v.messages[idx]
		if m.text_buf.buf != nil {
			delete(m.text_buf.buf)
			m.text_buf = {}
		}
		delete(m.text)
		if len(text) == 0 {
			view_message_destroy(m)
			ordered_remove(&v.messages, idx)
			v.assistant_index = -1
			if v.reasoning_index > idx do v.reasoning_index -= 1
			v.message_count = len(v.messages)
			v.scroll_pending = 2
			return
		}
		m.text = strings.clone(text)
		m.height_valid = false
		v.message_count = len(v.messages)
		v.scroll_pending = 2
		return
	}
	if len(text) == 0 do return
	view_append(v, View_Message{kind = .Assistant, name = "MiAgent", text = text})
	v.assistant_index = len(v.messages) - 1
}

view_discard_reasoning :: proc(v: ^Conversation_View) {
	idx := v.reasoning_index
	if idx >= 0 && idx < len(v.messages) && v.messages[idx].kind == .Reasoning {
		view_message_destroy(&v.messages[idx])
		ordered_remove(&v.messages, idx)
		if v.assistant_index > idx do v.assistant_index -= 1
		v.message_count = len(v.messages)
		v.scroll_pending = 2
	}
	v.reasoning_index = -1
}

view_find_tool :: proc(v: ^Conversation_View, call_id: string) -> int {
	for i := len(v.messages) - 1; i >= 0; i -= 1 {
		if v.messages[i].kind == .Tool && v.messages[i].call_id == call_id do return i
	}
	return -1
}

TGI_Env :: struct {
	exit_code: int    `json:"exit_code"`,
	stdout:    string `json:"stdout"`,
	stderr:    string `json:"stderr"`,
}

pretty_args :: proc(s: string) -> string {
	trimmed := strings.trim_space(s)
	if len(trimmed) == 0 do return ""
	v, err := json.parse_string(trimmed)
	if err != nil do return strings.clone(trimmed)
	defer json.destroy_value(v)
	data, merr := json.marshal(v, {pretty = true, use_spaces = true, spaces = 4})
	if merr != nil do return strings.clone(trimmed)
	defer delete(data)
	return strings.clone(string(data))
}

view_load_history :: proc(v: ^Conversation_View, items: []harness.StoredItem, session_path: string) {
	v.turn_running = false
	label := len(items) > 0 ? "Session resumed" : "Session started"
	intro := fmt.aprintf("%s  ·  %s", label, session_path)
	view_add_note(v, intro)
	delete(intro)
	for it in items {
		switch it.role {
		case "user":
			if len(it.attachments) > 0 {
				meta := fmt.aprintf("%d attachment%s", len(it.attachments), len(it.attachments) == 1 ? "" : "s")
				view_add_user_meta(v, it.content, meta)
				delete(meta)
			} else {
				view_add_user(v, it.content)
			}
		case "assistant":
			view_append(v, View_Message{kind = .Assistant, text = it.content, name = "MiAgent"})
		case "reasoning":
			if r, ok := it.reasoning.?; ok {
				b := strings.builder_make()
				for p in r.content do strings.write_string(&b, p.text)
				if strings.builder_len(b) == 0 {
					for p in r.summary do strings.write_string(&b, p.text)
				}
				if strings.builder_len(b) > 0 {
					view_append(v, View_Message{kind = .Reasoning, text = strings.to_string(b), open = false})
				}
				delete(b.buf)
			}
		case "compaction":
			view_add_note(v, "Compacted session summary")
		case "nugget":
			name := len(it.name) > 0 ? it.name : "nugget"
			note := fmt.aprintf("Nugget · %s", name)
			view_add_note(v, note)
			delete(note)
		case "function_call":
			args := pretty_args(it.arguments)
			view_append(v, View_Message{
				kind = .Tool, call_id = it.call_id, name = it.name, args = args, status = .None, open = false,
			})
			delete(args)
			v.tool_count += 1
		case "function_call_output":
			idx := view_find_tool(v, it.call_id)
			if idx < 0 do continue
			env: TGI_Env
			if err := json.unmarshal_string(it.output, &env); err != nil {
				v.messages[idx].stdout = strings.clone(it.output)
				v.messages[idx].status = .Ok
			} else {
				stdout := strip_ansi(env.stdout)
				stderr := strip_ansi(env.stderr)
				v.messages[idx].stdout = strings.clone(stdout)
				v.messages[idx].stderr = strings.clone(stderr)
				if stdout != env.stdout do delete(stdout)
				if stderr != env.stderr do delete(stderr)
				v.messages[idx].code = env.exit_code
				v.messages[idx].status = env.exit_code == 0 ? .Ok : .Failed
			}
			if len(it.attachments) > 0 {
				v.messages[idx].meta = fmt.aprintf("%d attachment%s", len(it.attachments), len(it.attachments) == 1 ? "" : "s")
			}
		}
	}
	v.message_count = len(v.messages)
	v.scroll_pending = 6
}

view_apply_event :: proc(v: ^Conversation_View, ev: ^harness.Event) {
	switch ev.kind {
	case .Note:
		view_add_note(v, ev.text)
	case .Error:
		view_add_error(v, ev.text)
	case .User:
		v.turn_running = true
		view_add_user_meta(v, ev.text, ev.meta)
	case .Assistant_Start:
		view_append(v, View_Message{kind = .Assistant, name = len(ev.name) > 0 ? ev.name : "MiAgent"})
		v.assistant_index = len(v.messages) - 1
	case .Assistant_Delta:
		if v.assistant_index < 0 || v.assistant_index >= len(v.messages) {
			view_append(v, View_Message{kind = .Assistant, name = "MiAgent"})
			v.assistant_index = len(v.messages) - 1
		}
		view_append_to(v, v.assistant_index, ev.text, 0)
	case .Assistant_Replace:
		view_set_assistant_text(v, ev.text)
	case .Assistant_End:
		if v.assistant_index >= 0 && v.assistant_index < len(v.messages) {
			delete(v.messages[v.assistant_index].meta)
			v.messages[v.assistant_index].meta = strings.clone(ev.meta)
		}
		v.assistant_index = -1
	case .Reasoning_Start:
		view_append(v, View_Message{kind = .Reasoning, open = true})
		v.reasoning_index = len(v.messages) - 1
	case .Reasoning_Delta:
		if v.reasoning_index < 0 || v.reasoning_index >= len(v.messages) {
			view_append(v, View_Message{kind = .Reasoning, open = true})
			v.reasoning_index = len(v.messages) - 1
		}
		view_append_to(v, v.reasoning_index, ev.text, 0)
	case .Reasoning_Discard:
		view_discard_reasoning(v)
	case .Reasoning_End:
		// Leave live reasoning expanded: it is part of the turn the user just
		// watched. Historical reasoning from a session starts collapsed.
		v.reasoning_index = -1
	case .Tool_Start:
		view_append(v, View_Message{
			kind = .Tool, call_id = ev.call_id, name = ev.name, args = ev.text,
			status = .Running, open = true,
		})
		v.tool_count += 1
	case .Tool_Output:
		idx := view_find_tool(v, ev.call_id)
		if idx >= 0 {
			view_append_to(v, idx, ev.text, ev.stream == .Stdout ? 1 : 2)
		}
	case .Tool_End:
		idx := view_find_tool(v, ev.call_id)
		if idx >= 0 {
			v.messages[idx].code = ev.code
			v.messages[idx].status = ev.code == 0 ? .Ok : .Failed
			delete(v.messages[idx].meta)
			v.messages[idx].meta = strings.clone(ev.meta)
		}
	case .Context:
		v.context_tokens = ev.tokens
		v.context_limit = ev.limit
		v.context_measured = ev.measured
	case .Turn_End, .Action_End:
		v.assistant_index = -1
		v.reasoning_index = -1
		v.turn_running = false
	case .Session_Changed:
		// Handled by conversation_poll, which can reload immediately.
	case .Session_Close:
		// Handled by conversation_poll, which tells the app to remove the tab.
	}
}

// view_copy_all renders the transcript's source text directly from the view
// model. It is used by Ctrl+C when there is no selection, so copying the whole
// conversation does not depend on which messages happened to be on screen.
view_copy_all :: proc(v: ^Conversation_View) -> string {
	b := strings.builder_make()
	for m, i in v.messages {
		if i > 0 do strings.write_byte(&b, '\n')
		switch m.kind {
		case .Note, .Error, .User, .Assistant, .Reasoning:
			strings.write_string(&b, m.text)
		case .Tool:
			strings.write_string(&b, m.name)
			if len(m.args) > 0 {
				strings.write_byte(&b, '\n')
				strings.write_string(&b, m.args)
			}
			if len(m.stdout) > 0 {
				strings.write_byte(&b, '\n')
				strings.write_string(&b, m.stdout)
			}
			if len(m.stderr) > 0 {
				strings.write_byte(&b, '\n')
				strings.write_string(&b, m.stderr)
			}
		}
	}
	return strings.to_string(b)
}

conversation_reload :: proc(v: ^Conversation_View, h: ^harness.Harness) {
	view_clear_messages(v)
	delete(v.session_path)
	v.session_path = harness.harness_session_path(h)
	history := harness.harness_history(h)
	view_load_history(v, history, v.session_path)
	harness.harness_free_items(history)
	ctx := harness.harness_context(h)
	v.context_tokens = ctx.tokens
	v.context_limit = ctx.limit
	v.context_measured = ctx.measured
	v.follow = true
	v.scroll_pending = 6
	v.session_changed = true
}

Conversation_Poll_Result :: struct {
	// The batch contained an agent turn end. The caller can ring the audio
	// alert alongside the project card's running/idle status change. A slash
	// command or other Action_End must not ring it.
	turn_ended:      bool,
	// Non-turn work finished. A close button uses this to stop showing a
	// pending state if `/close` failed before it could archive the session.
	action_ended:    bool,
	// `/close` archived the session and asked for its tab to be removed.
	close_requested: bool,
	// At least one harness event was drained. Any event can change the
	// transcript, header, or status indicators, so the renderer must draw.
	events: bool,
}

// conversation_poll drains a harness event queue into the view.
conversation_poll :: proc(v: ^Conversation_View, h: ^harness.Harness) -> Conversation_Poll_Result {
	result: Conversation_Poll_Result
	for {
		ev: harness.Event
		if !harness.harness_poll_event(h, &ev) do break
		result.events = true
		#partial switch ev.kind {
		case .Session_Changed:
			// The worker has already finished mutating the session before it
			// emits this event. Reloading now lets the command's notes, which
			// follow, land at the bottom of the new transcript.
			conversation_reload(v, h)
		case .Session_Close:
			result.close_requested = true
		case:
			view_apply_event(v, &ev)
		}
		#partial switch ev.kind {
		case .Turn_End:
			result.turn_ended = true
		case .Action_End:
			result.action_ended = true
		case:
		}
		harness.event_destroy(&ev)
	}
	return result
}
