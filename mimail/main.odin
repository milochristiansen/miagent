// MiMail: the mail frontend over the shared agent/UI core. This first skeleton
// proves the second consumer of shared/ui and shared/markdown; the store,
// Maildir source, and agent host functions land in later milestones.
package main

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:sync"
import "core:thread"
import "core:strconv"
import "core:strings"
import "core:time"
import glfw "vendor:glfw"
import markdown "../shared/markdown"
import ui "../shared/ui"
import agent "./agent"
import brief "./brief"
import ingest "./ingest"
import mailconfig "./config"
import rules "./rules"
import send "./send"
import ssh "./ssh"
import htmlsafe "./htmlsafe"
import notify "./notify"
import quickrule "./quickrule"
import store "./store"
import triage "./triage"
import turnview "../shared/turnview"
import harness "../src/harness"

WIN_W :: i32(1440)
WIN_H :: i32(900)
RAIL_W :: f32(224)
LIST_W :: f32(360)
UI_PX :: f32(15.0)
SMALL_PX :: f32(12.0)
TINY_PX :: f32(10.5)
MONO_PX :: f32(14.0)

Picker_Target :: enum {
	Agent,
	Compose,
}

View :: enum {
	Daily,
	Mail,
	Drafts,
	Agent,
	Rules,
	Activity,
	Settings,
}

Nav_Item :: struct {
	view:  View,
	label: string,
}

NAV := [?]Nav_Item{
	{.Daily, "Daily"},
	{.Mail, "Mail"},
	{.Drafts, "Drafts"},
	{.Agent, "Agent"},
	{.Rules, "Rules"},
	{.Activity, "Activity"},
	{.Settings, "Settings"},
}

Ui_Message :: struct {
	id:        i64,
	account_id: i64,
	thread_id: i64,
	sender:    string,
	address: string,
	subject: string,
	snippet: string,
	body:    string,
	time:     string,
	unread:   bool,
	priority: string,
	priority_source: string,
	priority_reason: string,
	has_html: bool,
}

Quick_Condition :: struct {
	field_index: int,
	op_index:    int,
	value:       [192]u8,
}

Quick_Editor :: struct {
	open:           bool,
	name:           [96]u8,
	labels:         [128]u8,
	conditions:     [dynamic]Quick_Condition,
	match_all:      bool,
	priority_index: int,
	archive:        bool,
	notify:         bool,
	tested:         bool,
	test_errors:    int,
	test_summary:   string,
	error:          string,
}

QUICK_FIELDS := [?]string{
	"from.domain", "from.address", "from.name", "subject", "body_text",
	"to.any", "cc.any", "has_attachments", "list_id", "account.address", "account.domain",
}
QUICK_OPS := [?]string{
	"is", "is_not", "contains", "starts_with", "ends_with", "in", "not_in", "is_null", "exists",
}
QUICK_PRIORITIES := [?]string{"urgent", "high", "normal", "low", "noise"}

quick_buf_set :: proc(buf: []u8, value: string) {
	for i in 0 ..< len(buf) do buf[i] = 0
	copy(buf, value[:min(len(value), len(buf) - 1)])
}

quick_buf_string :: proc(buf: []u8) -> string {
	for i in 0 ..< len(buf) do if buf[i] == 0 do return string(buf[:i])
	return string(buf)
}

quick_condition_default :: proc() -> Quick_Condition {
	c := Quick_Condition{field_index = 0, op_index = 0}
	quick_buf_set(c.value[:], "uptime.dev")
	return c
}

quick_editor_reset :: proc(q: ^Quick_Editor) {
	delete(q.test_summary)
	delete(q.error)
	delete(q.conditions)
	q.test_summary = ""
	q.error = ""
	q.open = true
	q.name = {}
	q.labels = {}
	q.conditions = make([dynamic]Quick_Condition, 0, 4)
	append(&q.conditions, quick_condition_default())
	q.match_all = true
	q.priority_index = 1
	q.archive = true
	q.notify = true
	q.tested = false
	q.test_errors = 0
	quick_buf_set(q.name[:], "Deploy alerts")
	quick_buf_set(q.labels[:], "ops")
}

quick_editor_destroy :: proc(q: ^Quick_Editor) {
	delete(q.test_summary)
	delete(q.error)
	delete(q.conditions)
	q^ = {}
}

quick_build_definition :: proc(q: ^Quick_Editor) -> (definition: string, err: string) {
	name := quick_buf_string(q.name[:])
	if len(strings.trim_space(name)) == 0 do return "", "name is required"
	if len(q.conditions) == 0 do return "", "at least one condition is required"
	conditions := make(json.Array, 0, len(q.conditions))
	for &c in q.conditions {
		field := QUICK_FIELDS[c.field_index]
		op := QUICK_OPS[c.op_index]
		cond := make(json.Object)
		obj_set_json(&cond, "field", json.String(strings.clone(field)))
		obj_set_json(&cond, "op", json.String(strings.clone(op)))
		if op != "is_null" && op != "exists" {
			value := quick_buf_string(c.value[:])
			if len(strings.trim_space(value)) == 0 do return "", fmt.tprintf("value is required for %s", field)
			obj_set_json(&cond, "value", json.String(strings.clone(value)))
		}
		append(&conditions, cond)
	}
	when_obj := make(json.Object)
	obj_set_json(&when_obj, q.match_all ? "all" : "any", conditions)

	then_obj := make(json.Object)
	obj_set_json(&then_obj, "priority", json.String(strings.clone(QUICK_PRIORITIES[q.priority_index])))
	labels := make(json.Array, 0, 4)
	label_text := quick_buf_string(q.labels[:])
	label_parts := strings.split(label_text, ",")
	defer delete(label_parts)
	for part in label_parts {
		t := strings.trim_space(part)
		if len(t) > 0 do append(&labels, json.String(strings.clone(t)))
	}
	obj_set_json(&then_obj, "labels", labels)
	obj_set_json(&then_obj, "archive", json.Boolean(q.archive))
	obj_set_json(&then_obj, "notify", json.Boolean(q.notify))
	obj_set_json(&then_obj, "category", json.String(strings.clone("quick")))

	root := make(json.Object)
	obj_set_json(&root, "when", when_obj)
	obj_set_json(&root, "then", then_obj)
	data, jerr := json.marshal(root)
	json.destroy_value(root)
	if jerr != nil do return "", "could not encode rule definition"
	defer delete(data)
	return strings.clone(string(data)), ""
}

obj_set_json :: proc(o: ^json.Object, key: string, value: json.Value) {
	o[strings.clone(key)] = value
}

quick_editor_test :: proc(app: ^Mimail_App) {
	q := &app.quick
	definition, err := quick_build_definition(q)
	if len(err) > 0 {
		delete(q.error)
		q.error = err
		return
	}
	defer delete(definition)
	name := strings.clone(quick_buf_string(q.name[:]))
	defer delete(name)
	source, cerr := quickrule.compile(definition, name)
	if len(cerr) > 0 {
		delete(q.error)
		q.error = cerr
		return
	}
	defer delete(source)
	rule := store.Rule_Row{
		id = "quick-preview", name = name, engine = "quick", trigger = "ingest",
		authority = q.notify ? "hard" : "floor", source = source,
	}
	report, rerr := rules.test_rule(&app.db, app.account_id, rule, 20)
	if len(rerr) > 0 {
		delete(q.error)
		q.error = rerr
		return
	}
	delete(q.test_summary)
	q.test_summary = strings.clone(report.summary)
	q.tested = true
	q.test_errors = report.errors
	if report.errors > 0 && len(report.first_error) > 0 {
		delete(q.error)
		q.error = strings.clone(report.first_error)
	}
	rules.test_report_destroy(&report)
}

quick_editor_save :: proc(app: ^Mimail_App) {
	q := &app.quick
	if !q.tested || q.test_errors > 0 {
		delete(q.error)
		q.error = strings.clone("Run a passing test before saving.")
		return
	}
	definition, err := quick_build_definition(q)
	if len(err) > 0 {
		delete(q.error)
		q.error = err
		return
	}
	defer delete(definition)
	name := quick_buf_string(q.name[:])
	id, source, serr := quickrule.save(&app.db, quickrule.Quick_Rule_Input{
		name = name,
		definition = definition,
		enabled = true,
		order = 100 + len(app.rules),
		authority = q.notify ? "hard" : "floor",
	})
	delete(id)
	delete(source)
	if len(serr) > 0 {
		delete(q.error)
		q.error = serr
		return
	}
	load_rules(app)
	q.open = false
}

Settings_Editor :: struct {
	system_notifications: bool,
	quiet_start:          [16]u8,
	quiet_end:            [16]u8,
	sync_minutes:         int,
	note:                 string,
}

settings_editor_from_config :: proc(s: ^Settings_Editor, cfg: mailconfig.Mail_Config) {
	s.system_notifications = cfg.system_notifications
	s.quiet_start = {}
	s.quiet_end = {}
	quick_buf_set(s.quiet_start[:], cfg.quiet_start)
	quick_buf_set(s.quiet_end[:], cfg.quiet_end)
}

settings_editor_destroy :: proc(s: ^Settings_Editor) {
	delete(s.note)
	s^ = {}
}

Mimail_App :: struct {
	th:          ui.Theme,
	f:           ui.Fonts,
	width:       f32,
	height:      f32,
	dt:          f32,
	mouse:       ui.ImVec2,
	view:        View,
	selected:    int,
	messages:    [dynamic]Ui_Message,
	db:          store.Store,
	store_ready: bool,
	account_id:  i64,
	unified:     bool,
	search_buf:  [128]u8,
	search_query: string,
	search_focus: bool,
	label_filter: string,
	labels:      []string,
	label_menu_open: bool,
	label_input: [64]u8,
	thread_open: bool,
	thread_rows: []store.Message_Detail,
	thread_loaded_for: i64,
	selected_attachments: []store.Attachment_Row,
	selected_attachments_for: i64,
	rules:       []store.Rule_Row,
	rule_selected: int,
	rule_history: []store.Rule_Version_Row,
	rule_history_open: bool,
	events:      []store.Agent_Event_Row,
	why_open:    bool,
	quick:       Quick_Editor,
	notifications: []store.Notification_Row,
	mail_config: mailconfig.Mail_Config,
	settings:    Settings_Editor,
	sync_running: bool,
	last_auto_sync: f64,
	server_watch: ^ssh.Watch,
	watch_retry_at: f64,
	watch_note: string,
	data_dir:    string,
	account_name: string,
	account_address: string,
	account_choices: []store.Account_Row,
	account_menu_open: bool,
	drafts:      []store.Draft_Row,
	brief_body:  string,
	brief_model: string,
	brief_note:  string,
	brief_prev_body:  string,
	brief_prev_model: string,
	brief_prev_date:  string,
	brief_day:        string,
	brief_due_at:     f64,
	brief_pending_since: f64,
	brief_day_checked_at: f64,
	agent_view:  turnview.Conversation_View,
	reader_sel: ui.Sel_State,
	reader_for: i64,
	reader_link_press_url: string,
	reader_link_press_x: f32,
	reader_link_press_y: f32,
	reader_link_press_active: bool,
	reader_image_press_asset: ^markdown.Image_Entry,
	reader_image_press_x: f32,
	reader_image_press_y: f32,
	reader_image_press_active: bool,
	agent_image_cache: markdown.Image_Cache,
	agent_image_viewer: markdown.Image_Viewer,
	agent_input: [2048]u8,
	agent_input_focus: bool,
	agent_attachments: [dynamic]string,
	file_picker: Mimail_File_Picker,
	file_picker_target: Picker_Target,
	agent_note:  string,
	agent_session_path: string,
	agent_session_title: string,
	agent_title_edit: bool,
	agent_title_buf: [128]u8,
	agent_result: Agent_Result,
	agent_sources: []Agent_Source,
	session_picker_open: bool,
	session_choices: []agent.Session_Info,
	model_menu_kind:   ui.Pill_Menu_Kind,
	model_menu_anchor: ui.Rect,
	model_menu_state:  ui.Pill_Menu_State,
	dev_menu_opened:   bool,
	agent_context_enabled: bool,
	agent_thread_context_enabled: bool,
	agent_rule_id: string,
	agent_rule_name: string,
	agent_rule_source: string,
	agent_running: bool,
	// Set when a /new or /close command was submitted: the harness archives the
	// session in place, and the app resets its title/result state when the
	// command finishes.
	agent_new_pending: bool,
	agent_started_at: f64,
	agent_token_budget: i64,
	agent_tokens_used: i64,
	agent_harness: harness.Harness,
	agent_harness_ready: bool,
	agent_tool_state: agent.Mail_Tool_State,
	agent_draft_id: i64,
	draft_editor_open: bool,
	draft_subject: string,
	draft_subject_buf: [256]u8,
	draft_created_by: string,
	draft_body: [4096]u8,
	draft_note: string,
	draft_to: [512]u8,
	draft_cc: [512]u8,
	draft_bcc: [512]u8,
	draft_identity_id: i64,
	draft_attachments: [dynamic]string,
	draft_outbox_id: i64,
	draft_in_reply_to: string,
	draft_references: string,
	identities: []store.Identity_Row,
	identities_for: i64,
	outbox: []store.Outbox_Row,
	outbox_note: string,
	draft_suggestion: string,
	draft_suggestion_open: bool,
	proofread_job: ^Proofread_Job,
}

Agent_Source :: struct {
	id:      i64,
	subject: string,
}

agent_sources_clear :: proc(sources: ^[]Agent_Source) {
	for &src in sources^ do delete(src.subject)
	delete(sources^)
	sources^ = nil
}

Agent_Result :: struct {
	kind: string, // rule | policy | test
	id:   string,
	name: string,
	note: string,
}

agent_result_clear :: proc(r: ^Agent_Result) {
	delete(r.kind)
	delete(r.id)
	delete(r.name)
	delete(r.note)
	r^ = {}
}

Proofread_Job :: struct {
	thread:      ^thread.Thread,
	mutex:       sync.Mutex,
	done:        bool,
	text:        string,
	err:         string,
	project_dir: string,
	model_ref:   string,
	subject:     string,
	body:        string,
}

proofread_job_destroy :: proc(job: ^Proofread_Job) {
	if job.thread != nil {
		thread.join(job.thread)
		thread.destroy(job.thread)
	}
	delete(job.text)
	delete(job.err)
	delete(job.project_dir)
	delete(job.model_ref)
	delete(job.subject)
	delete(job.body)
	free(job)
}

proofread_worker :: proc(job: ^Proofread_Job) {
	text, err := agent.proofread(job.project_dir, job.model_ref, job.subject, job.body)
	sync.mutex_lock(&job.mutex)
	job.text = text
	job.err = err
	job.done = true
	sync.mutex_unlock(&job.mutex)
}

// mail_selection_ref returns "provider/model" for the configured agent
// selection, or "" when none is set.
mail_selection_ref :: proc(cfg: ^mailconfig.Mail_Config) -> string {
	if len(strings.trim_space(cfg.model.provider)) > 0 && len(strings.trim_space(cfg.model.model)) > 0 {
		return fmt.aprintf("%s/%s", cfg.model.provider, cfg.model.model)
	}
	return ""
}

mail_brief_model_ref :: proc(cfg: ^mailconfig.Mail_Config) -> string {
	if len(strings.trim_space(cfg.brief_model)) > 0 do return strings.clone(strings.trim_space(cfg.brief_model))
	return mail_selection_ref(cfg)
}

mail_proofread_model_ref :: proc(cfg: ^mailconfig.Mail_Config) -> string {
	if len(strings.trim_space(cfg.proofread_model)) > 0 do return strings.clone(strings.trim_space(cfg.proofread_model))
	return mail_selection_ref(cfg)
}

// apply_agent_session_selection applies the open session's sidecar selection,
// falling back to MiMail's configured default model.
apply_agent_session_selection :: proc(app: ^Mimail_App) -> string {
	if !app.agent_harness_ready do return ""
	sel: harness.Selection
	have := false
	if len(app.agent_session_path) > 0 {
		session_sel, found := agent.session_selection_get(app.agent_session_path)
		if found {
			sel = harness.Selection{
				provider = strings.clone(session_sel.provider),
				model = strings.clone(session_sel.model),
				effort = strings.clone(session_sel.effort),
			}
			have = true
			agent.session_selection_destroy(&session_sel)
		}
	}
	if !have && len(app.mail_config.model.provider) > 0 && len(app.mail_config.model.model) > 0 {
		sel = harness.Selection{
			provider = strings.clone(app.mail_config.model.provider),
			model = strings.clone(app.mail_config.model.model),
			effort = strings.clone(app.mail_config.model.effort),
		}
		have = true
	}
	if !have do return ""
	defer {
		delete(sel.provider)
		delete(sel.model)
		delete(sel.effort)
	}
	return harness.harness_set_selection(&app.agent_harness, sel)
}

// The shared harness owns turn execution. MiMail only supplies its tool
// adapter, prompt, per-turn context, and session path.
agent_harness_start :: proc(app: ^Mimail_App) -> bool {
	if app.agent_harness_ready {
		harness.harness_destroy(&app.agent_harness)
		app.agent_harness_ready = false
	}
	if len(app.agent_session_path) == 0 do return false
	agent.mail_tool_state_set_store(&app.agent_tool_state, &app.db, app.account_id)
	instructions := agent.mail_system_prompt()
	defer delete(instructions)
	workspace := harness.session_workspace_dir(app.agent_session_path)
	defer delete(workspace)
	err := harness.harness_init_project_session_options(
		&app.agent_harness,
		app.data_dir,
		app.agent_session_path,
		harness.Harness_Options{
			// The standard tools come from discovery; the mail host tool is
			// merged in on top of them.
			tool_discovery = .Auto,
			tool_provider = agent.mail_tool_provider,
			tool_user_data = &app.agent_tool_state,
			instructions = instructions,
			// Tools work in the session workspace, which MiMail seeds with the
			// email conversation in context at the start of every turn.
			working_dir = workspace,
			turn_prepare = agent.workspace_turn_prepare,
			turn_prepare_data = &app.agent_tool_state,
		},
	)
	if len(err) > 0 {
		harness.harness_destroy(&app.agent_harness)
		delete(app.agent_note)
		app.agent_note = err
		return false
	}
	app.agent_harness_ready = true
	agent.mail_tool_state_clear(&app.agent_tool_state)
	if sel_err := apply_agent_session_selection(app); sel_err != "" {
		delete(app.agent_note)
		app.agent_note = sel_err
	}
	load_agent_session(app)
	return true
}

agent_harness_stop :: proc(app: ^Mimail_App) {
	if app.agent_harness_ready {
		harness.harness_destroy(&app.agent_harness)
		app.agent_harness_ready = false
	}
	app.agent_running = false
}

cancel_agent :: proc(app: ^Mimail_App) {
	if app.agent_harness_ready do harness.harness_cancel(&app.agent_harness)
	delete(app.agent_note)
	app.agent_note = strings.clone("Cancelling after the current model call…")
}

finish_agent_turn :: proc(app: ^Mimail_App) {
	if !app.agent_harness_ready do return
	snap := agent.mail_tool_state_snapshot(&app.agent_tool_state)
	defer agent.mail_tool_snapshot_destroy(&snap)
	if snap.has_result {
		app.agent_draft_id = extract_draft_id(snap.result_json)
		if app.agent_draft_id <= 0 do app.agent_draft_id = extract_draft_id_from_calls(snap.host_calls_json)
		if app.agent_draft_id > 0 do load_agent_draft(app)
		load_drafts(app)
		agent_result_clear(&app.agent_result)
		app.agent_result = extract_agent_result(snap.host_calls_json)
		agent_sources_clear(&app.agent_sources)
		app.agent_sources = extract_agent_sources(snap.host_calls_json)
		if len(snap.error) > 0 {
			// The shared transcript already contains the tool's stderr. Keep the
			// note for callers that surface a final status outside the turn.
			delete(app.agent_note)
			app.agent_note = strings.clone(snap.error)
		}
	}
	h := harness.harness_snapshot(&app.agent_harness)
	defer harness.harness_snapshot_destroy(&h)
	if h.last_turn.got_usage {
		app.agent_tokens_used += i64(h.last_turn.turn_usage.total_tokens)
	}
	if app.agent_token_budget > 0 && app.agent_tokens_used >= app.agent_token_budget {
		delete(app.agent_note)
		app.agent_note = strings.clone("Token budget exhausted.")
	}
	load_messages(app)
}

agent_budget_from_env :: proc() -> i64 {
	value := os.get_env("MIMAIL_AGENT_TOKEN_BUDGET", context.temp_allocator)
	if len(value) > 0 {
		if n, ok := strconv.parse_i64(value); ok && n > 0 do return n
	}
	return 500_000
}

extract_agent_result :: proc(calls_json: string) -> (out: Agent_Result) {
	if len(calls_json) == 0 do return
	value, err := json.parse_string(calls_json)
	if err != nil do return
	defer json.destroy_value(value)
	calls, ok := value.(json.Array)
	if !ok do return
	for call_value in calls {
		call, cok := call_value.(json.Object)
		if !cok do continue
		name_val, _ := call["name"].(json.String)
		method := string(name_val)
		args_name := ""
		if args_val, aok := call["args"].(json.String); aok {
			if av, aerr := json.parse_string(string(args_val)); aerr == nil {
				if arr, is_arr := av.(json.Array); is_arr && len(arr) > 0 {
					if sval, is_str := arr[0].(json.String); is_str do args_name = strings.clone(string(sval))
				}
				json.destroy_value(av)
			}
		}
		result_id := ""
		result_summary := ""
		if result_val, rok := call["result"].(json.String); rok {
			if rv, rerr := json.parse_string(string(result_val)); rerr == nil {
				if obj, is_obj := rv.(json.Object); is_obj {
					if id, is_id := obj["id"].(json.String); is_id do result_id = strings.clone(string(id))
					if summary, is_sum := obj["summary"].(json.String); is_sum do result_summary = strings.clone(string(summary))
				}
				json.destroy_value(rv)
			}
		}
		switch method {
		case "mail.saveProgram":
			agent_result_clear(&out)
			out.kind = strings.clone("rule")
			out.id = strings.clone(result_id)
			out.name = strings.clone(args_name)
			out.note = strings.clone("Disabled")
		case "mail.saveModelPolicy":
			agent_result_clear(&out)
			out.kind = strings.clone("policy")
			out.id = strings.clone(result_id)
			out.name = strings.clone(args_name)
			out.note = strings.clone("Saved")
		case "mail.runRuleTests":
			agent_result_clear(&out)
			out.kind = strings.clone("test")
			out.name = strings.clone(args_name)
			out.note = strings.clone(result_summary)
		}
		delete(args_name)
		delete(result_id)
		delete(result_summary)
	}
	return
}

json_source_id :: proc(v: json.Value) -> i64 {
	#partial switch x in v {
	case json.Integer: return i64(x)
	case json.Float: return i64(x)
	case json.String:
		if n, ok := strconv.parse_i64(string(x)); ok do return n
	}
	return 0
}

agent_source_add :: proc(sources: ^[dynamic]Agent_Source, obj: json.Object) {
	id := json_source_id(obj["id"])
	subject_val, ok := obj["subject"].(json.String)
	subject := ok ? strings.trim_space(string(subject_val)) : ""
	if id <= 0 || len(subject) == 0 do return
	for src in sources^ do if src.id == id do return
	append(sources, Agent_Source{id = id, subject = strings.clone(subject)})
}

extract_agent_sources :: proc(calls_json: string) -> (out: []Agent_Source) {
	if len(calls_json) == 0 do return
	value, err := json.parse_string(calls_json)
	if err != nil do return
	defer json.destroy_value(value)
	calls, ok := value.(json.Array)
	if !ok do return
	sources := make([dynamic]Agent_Source, 0, 4)
	for call_value in calls {
		call, cok := call_value.(json.Object)
		if !cok do continue
		name_val, _ := call["name"].(json.String)
		result_val, rok := call["result"].(json.String)
		if !rok do continue
		rv, rerr := json.parse_string(string(result_val))
		if rerr != nil do continue
		switch string(name_val) {
		case "mail.getMessage":
			if obj, is_obj := rv.(json.Object); is_obj do agent_source_add(&sources, obj)
		case "mail.search":
			if arr, is_arr := rv.(json.Array); is_arr {
				for item in arr {
					if obj, is_obj := item.(json.Object); is_obj do agent_source_add(&sources, obj)
				}
			}
		case "mail.getThread":
			if obj, is_obj := rv.(json.Object); is_obj {
				if arr, is_arr := obj["messages"].(json.Array); is_arr {
					for item in arr {
						if msg_obj, is_msg := item.(json.Object); is_msg do agent_source_add(&sources, msg_obj)
					}
				}
			}
		}
		json.destroy_value(rv)
	}
	return sources[:]
}

start_proofread :: proc(app: ^Mimail_App) {
	if app.proofread_job != nil || app.agent_draft_id <= 0 do return
	job := new(Proofread_Job)
	job.project_dir = strings.clone(app.data_dir)
	job.model_ref = mail_proofread_model_ref(&app.mail_config)
	job.subject = strings.clone(app.draft_subject)
	job.body = strings.clone(quick_buf_string(app.draft_body[:]))
	job.thread = thread.create_and_start_with_poly_data(job, proofread_worker)
	if job.thread == nil {
		proofread_job_destroy(job)
		delete(app.draft_note)
		app.draft_note = strings.clone("Could not start proofreading.")
		return
	}
	app.proofread_job = job
	delete(app.draft_note)
	app.draft_note = strings.clone("Proofreading…")
}

poll_proofread :: proc(app: ^Mimail_App) {
	job := app.proofread_job
	if job == nil do return
	sync.mutex_lock(&job.mutex)
	done := job.done
	text := job.text
	err := job.err
	job.text = ""
	job.err = ""
	sync.mutex_unlock(&job.mutex)
	if !done do return
	app.proofread_job = nil
	proofread_job_destroy(job)
	delete(app.draft_suggestion)
	app.draft_suggestion = ""
	if len(err) > 0 {
		delete(app.draft_note)
		app.draft_note = err
		return
	}
	app.draft_suggestion = text
	app.draft_suggestion_open = true
	delete(app.draft_note)
	app.draft_note = strings.clone("Proofread suggestion ready.")
}

poll_agent :: proc(app: ^Mimail_App) {
	if !app.agent_harness_ready do return
	result := turnview.conversation_poll(&app.agent_view, &app.agent_harness)
	if result.events {
		ctx := harness.harness_context(&app.agent_harness)
		app.agent_view.context_tokens = ctx.tokens
		app.agent_view.context_limit = ctx.limit
		app.agent_view.context_measured = ctx.measured
	}
	if result.turn_ended {
		app.agent_running = false
		finish_agent_turn(app)
		load_rules(app)
		load_events(app)
		load_notifications(app)
		if app.agent_new_pending do agent_after_new_command(app)
	} else if result.action_ended {
		app.agent_running = false
		if app.agent_new_pending do agent_after_new_command(app)
	}
	if app.agent_harness_ready && !result.turn_ended && !result.action_ended {
		busy := harness.harness_is_busy(&app.agent_harness)
		if busy do app.agent_running = true
	}
}

ui_message_destroy :: proc(m: ^Ui_Message) {
	delete(m.sender)
	delete(m.address)
	delete(m.subject)
	delete(m.snippet)
	delete(m.body)
	delete(m.time)
	delete(m.priority)
	delete(m.priority_source)
	delete(m.priority_reason)
	m^ = {}
}

app_messages_destroy :: proc(app: ^Mimail_App) {
	for &m in app.messages do ui_message_destroy(&m)
	delete(app.messages)
	app.messages = nil
	app.selected_attachments_for = 0
	store.attachment_rows_destroy(&app.selected_attachments)
}

load_selected_attachments :: proc(app: ^Mimail_App) {
	if app.selected < 0 || app.selected >= len(app.messages) || app.messages[app.selected].id <= 0 {
		app.selected_attachments_for = 0
		store.attachment_rows_destroy(&app.selected_attachments)
		store.identity_rows_destroy(&app.identities)
		store.outbox_rows_destroy(&app.outbox)
		store.draft_rows_destroy(&app.drafts)
		for path in app.draft_attachments do delete(path)
		delete(app.draft_attachments)
		delete(app.outbox_note)
		return
	}
	id := app.messages[app.selected].id
	if app.selected_attachments_for == id do return
	store.attachment_rows_destroy(&app.selected_attachments)
	app.selected_attachments_for = id
	rows, err := store.store_list_attachments(&app.db, id)
	if len(err) > 0 {
		delete(err)
		return
	}
	app.selected_attachments = rows
}

open_attachment :: proc(app: ^Mimail_App, row: store.Attachment_Row) {
	if len(row.blob_path) == 0 || !os.exists(row.blob_path) {
		delete(app.agent_note)
		app.agent_note = strings.clone("Attachment file is missing.")
		return
	}
	name := os.base(row.filename)
	if len(name) == 0 do name = fmt.tprintf("attachment-%d", row.id)
	safe := strings.builder_make()
	defer delete(safe.buf)
	for c in name {
		if c == '/' || c == '\\' || c == ':' {
			strings.write_byte(&safe, '_')
		} else {
			strings.write_rune(&safe, c)
		}
	}
	dir := fmt.aprintf("/tmp/mimail-attachments-%d", os.get_pid())
	defer delete(dir)
	if err := os.make_directory_all(dir); err != nil && !os.exists(dir) {
		delete(app.agent_note)
		app.agent_note = fmt.aprintf("Opening attachment: %v", err)
		return
	}
	path := fmt.aprintf("%s/%d-%s", dir, row.id, strings.to_string(safe))
	defer delete(path)
	data, rerr := os.read_entire_file_from_path(row.blob_path, context.allocator)
	if rerr != nil {
		delete(app.agent_note)
		app.agent_note = fmt.aprintf("Opening attachment: %v", rerr)
		return
	}
	defer delete(data)
	if err := os.write_entire_file(path, data); err != nil {
		delete(app.agent_note)
		app.agent_note = fmt.aprintf("Opening attachment: %v", err)
		return
	}
	ui.mi_open_path(ui.zstr(path))
}

parse_sender :: proc(from_json: string) -> (name, address: string) {
	name = strings.clone("Unknown")
	address = strings.clone("")
	v, err := json.parse_string(from_json)
	if err != nil do return
	defer json.destroy_value(v)
	if arr, ok := v.(json.Array); ok && len(arr) > 0 {
		if obj, obj_ok := arr[0].(json.Object); obj_ok {
			if n, nok := obj["name"].(string); nok && len(n) > 0 {
				delete(name)
				name = strings.clone(n)
			}
			if a, aok := obj["address"].(string); aok {
				address = strings.clone(a)
			}
		}
	}
	return
}

format_mail_time :: proc(unix_seconds: i64) -> string {
	dt, ok := time.time_to_datetime(time.unix(unix_seconds, 0))
	if !ok do return strings.clone("")
	return fmt.aprintf("%02d:%02d", dt.hour, dt.minute)
}

load_messages :: proc(app: ^Mimail_App) {
	if app.messages != nil do app_messages_destroy(app)
	app.messages = make([dynamic]Ui_Message, 0, 8)
	if !app.store_ready do return

	account := app.account_id
	if account <= 0 {
		first, aerr := store.store_first_account(&app.db)
		if len(aerr) > 0 {
			delete(aerr)
			return
		}
		account = first
		app.account_id = account
	}
	if account_row, found, aerr := store.store_get_account(&app.db, account); len(aerr) == 0 && found {
		delete(app.account_name)
		delete(app.account_address)
		app.account_name = strings.clone(account_row.display_name)
		app.account_address = strings.clone(account_row.address)
		store.account_row_destroy(&account_row)
	} else if len(aerr) > 0 {
		delete(aerr)
	}

	rows: []store.Message_Row
	ierr: string
	query_account := app.unified ? i64(0) : account
	if len(app.search_query) > 0 {
		rows, ierr = store.store_search(&app.db, app.search_query, 100)
	} else if len(app.label_filter) > 0 {
		rows, ierr = store.store_messages_for_label(&app.db, query_account, app.label_filter, 100)
	} else {
		rows, ierr = store.store_inbox(&app.db, query_account, 100)
	}
	defer store.message_rows_destroy(&rows)
	if len(ierr) > 0 {
		fmt.eprintln("mimail inbox:", ierr)
		delete(ierr)
		return
	}
	for row in rows {
		name, address := parse_sender(row.from_json)
		append(&app.messages, Ui_Message{
			id = row.id,
			account_id = row.account_id,
			thread_id = row.thread_id,
			sender = name,
			address = address,
			subject = strings.clone(row.subject),
			snippet = strings.clone(row.snippet),
			body = strings.clone(row.body_text),
			time = format_mail_time(row.received_at),
			unread = !row.is_read,
			priority = strings.clone(row.priority),
			priority_source = strings.clone(row.priority_source),
			priority_reason = strings.clone(row.priority_reason),
			has_html = row.has_html,
		})
	}
	if len(app.messages) == 0 {
		app.selected = 0
	} else {
		app.selected = clamp(app.selected, 0, len(app.messages) - 1)
	}
	load_selected_attachments(app)
	load_identities(app)
}

load_labels :: proc(app: ^Mimail_App) {
	if len(app.labels) > 0 {
		for label in app.labels do delete(label)
		delete(app.labels)
		app.labels = nil
	}
	if !app.store_ready do return
	labels, err := store.store_list_labels(&app.db)
	if len(err) > 0 {
		fmt.eprintln("mimail labels:", err)
		delete(err)
		return
	}
	app.labels = labels
}

load_identities :: proc(app: ^Mimail_App) {
	if app.account_id <= 0 || !app.store_ready do return
	store.identity_rows_destroy(&app.identities)
	app.identities_for = app.account_id
	rows, err := store.store_list_all_identities(&app.db)
	if len(err) > 0 {
		fmt.eprintln("mimail identities:", err)
		delete(err)
		return
	}
	app.identities = rows
	// Never pick a sender on the user's behalf: draft_identity_id stays 0
	// until the user chooses an address in the compose form. Drop a selection
	// that no longer names a configured identity.
	if app.draft_identity_id > 0 && compose_identity_index(app) < 0 do app.draft_identity_id = 0
}

// compose_identity_index returns the index of the chosen sending identity, or
// -1 when none is chosen (or the chosen one is no longer configured). Every
// compose form starts unselected; the user has to pick an address before the
// message can be sent.
compose_identity_index :: proc(app: ^Mimail_App) -> int {
	if app.draft_identity_id <= 0 do return -1
	for item, idx in app.identities {
		if item.id == app.draft_identity_id do return idx
	}
	return -1
}

load_drafts :: proc(app: ^Mimail_App) {
	if !app.store_ready do return
	rows, err := store.store_list_drafts(&app.db)
	if len(err) > 0 {
		delete(app.agent_note)
		app.agent_note = err
		return
	}
	store.draft_rows_destroy(&app.drafts)
	app.drafts = rows
}

load_outbox :: proc(app: ^Mimail_App) {
	if !app.store_ready do return
	rows, err := store.store_list_outbox(&app.db, 50)
	if len(err) > 0 {
		delete(app.outbox_note)
		app.outbox_note = err
		return
	}
	store.outbox_rows_destroy(&app.outbox)
	app.outbox = rows
}

load_accounts :: proc(app: ^Mimail_App) {
	if len(app.account_choices) > 0 do store.account_rows_destroy(app.account_choices)
	app.account_choices = nil
	if !app.store_ready do return
	rows, err := store.store_list_accounts(&app.db)
	if len(err) > 0 {
		fmt.eprintln("mimail accounts:", err)
		delete(err)
		return
	}
	app.account_choices = rows
	if app.account_id <= 0 && len(rows) > 0 do app.account_id = rows[0].id
}

load_rules :: proc(app: ^Mimail_App) {
	if len(app.rules) > 0 {
		store.rule_rows_destroy(&app.rules)
	}
	if !app.store_ready do return
	rules, err := store.store_list_all_rules(&app.db)
	if len(err) > 0 {
		fmt.eprintln("mimail rules:", err)
		delete(err)
		return
	}
	app.rules = rules
	if app.rule_selected >= len(app.rules) do app.rule_selected = max(len(app.rules) - 1, 0)
}

load_rule_history :: proc(app: ^Mimail_App) {
	if len(app.rule_history) > 0 {
		store.rule_version_rows_destroy(&app.rule_history)
	}
	if !app.store_ready || app.rule_selected < 0 || app.rule_selected >= len(app.rules) do return
	rule := &app.rules[app.rule_selected]
	rows, err := store.store_list_rule_versions(&app.db, rule.id)
	if len(err) > 0 {
		fmt.eprintln("mimail rule history:", err)
		delete(err)
		return
	}
	app.rule_history = rows
}

draw_rule_history :: proc(app: ^Mimail_App, list: ^ui.ImDrawList) {
	if !app.rule_history_open do return
	if app.rule_selected < 0 || app.rule_selected >= len(app.rules) do return
	th := app.th
	f := app.f
	x0 := RAIL_W
	w := app.width - x0
	card := ui.rect(x0 + (w - 620) * 0.5, 60, 620, 440)
	ui.panel(list, card, th.bg_panel, 10, th.border, 1)
	rule := &app.rules[app.rule_selected]
	ui.text_font(list, f.ui, 18, card.x + 20, card.y + 16, th.fg, fmt.tprintf("History · %s", rule.name))
	ui.text_font(list, f.ui, 11, card.x + 20, card.y + 40, th.fg_faint,
		"Restoring creates a new version and keeps the old program snapshotted.")

	restore_version: int = 0
	y := card.y + 72
	for v in app.rule_history {
		row := ui.rect(card.x + 20, y, card.w - 40, 54)
		ui.panel(list, row, th.bg_raised, 6, th.border_soft, 1)
		ui.text_font(list, f.mono, 11, row.x + 12, row.y + 10, th.fg, fmt.tprintf("v%d", v.version))
		ui.text_font(list, f.ui, 11, row.x + 64, row.y + 10, th.fg_dim,
			fmt.tprintf("%s · %s · v%d", v.author, v.authority, v.version))
		ui.text_elided(list, f.mono, 10, row.x + 12, row.y + 30, row.w - 130, th.fg_faint, source_excerpt(v.source))
		if ui.button(list, ui.zstr(fmt.tprintf("##restore-%d", v.version)), ui.rect(row.x + row.w - 92, row.y + 14, 80, 26),
			"Restore", f.ui, 10.5, th.fg, th.bg_panel, th.bg_hover, th.bg_active, 5, th.border_soft) {
			restore_version = v.version
		}
		y += 60
	}
	if len(app.rule_history) == 0 {
		ui.text_font(list, f.ui, 12, card.x + 20, card.y + 90, th.fg_dim, "No prior versions yet.")
	}
	if ui.button(list, ui.zstr("##history-close"), ui.rect(card.x + card.w - 100, card.y + card.h - 40, 80, 26),
		"Close", f.ui, 11, th.fg_dim, th.bg_raised, th.bg_hover, th.bg_active, 5, th.border_soft) {
		app.rule_history_open = false
	}
	if restore_version > 0 {
		if err := store.store_restore_rule_version(&app.db, rule.id, restore_version); len(err) > 0 {
			fmt.eprintln("mimail restore:", err)
			delete(err)
		} else {
			load_rules(app)
			load_rule_history(app)
		}
	}
}

load_events :: proc(app: ^Mimail_App) {
	if len(app.events) > 0 {
		store.agent_event_rows_destroy(&app.events)
	}
	if !app.store_ready do return
	events, err := store.store_list_recent_agent_events(&app.db, 100)
	if len(err) > 0 {
		fmt.eprintln("mimail activity:", err)
		delete(err)
		return
	}
	app.events = events
}

load_notifications :: proc(app: ^Mimail_App) {
	if len(app.notifications) > 0 {
		store.notification_rows_destroy(&app.notifications)
	}
	if !app.store_ready do return
	rows, err := store.store_list_unread_notifications(&app.db, 8)
	if len(err) > 0 {
		fmt.eprintln("mimail notifications:", err)
		delete(err)
		return
	}
	app.notifications = rows
}

draw_notifications :: proc(app: ^Mimail_App, list: ^ui.ImDrawList) {
	if len(app.notifications) == 0 do return
	th := app.th
	f := app.f
	n := &app.notifications[0]
	card := ui.rect(app.width - 430, app.height - 152, 410, 118)
	ui.panel(list, card, th.bg_raised, 8, ui.alpha(th.accent, 0.55), 1)
	ui.dot(list, card.x + 16, card.y + 18, 4, th.accent)
	ui.text_font(list, f.ui, 13, card.x + 28, card.y + 10, th.fg, n.title)
	ui.text_wrapped(list, f.ui, 11.5, card.x + 16, card.y + 34, card.w - 120, th.fg_dim, n.body)
	ui.text_font(list, f.ui, TINY_PX, card.x + 16, card.y + card.h - 22, th.fg_faint,
		format_mail_time(n.at))
	if ui.button(list, ui.zstr("##dismiss-notification"), ui.rect(card.x + card.w - 96, card.y + card.h - 38, 80, 26),
		"Dismiss", f.ui, 10.5, th.fg, th.bg_panel, th.bg_hover, th.bg_active, 5, th.border_soft) {
		if err := store.store_mark_notification_read(&app.db, n.id); len(err) > 0 {
			fmt.eprintln("mimail notification:", err)
			delete(err)
		}
		load_notifications(app)
	}
	if len(app.notifications) > 1 {
		ui.text_font(list, f.ui, TINY_PX, card.x + 120, card.y + card.h - 22, th.fg_faint,
			fmt.tprintf("+%d more", len(app.notifications) - 1))
	}
}

load_daily_brief :: proc(app: ^Mimail_App) {
	delete(app.brief_body)
	delete(app.brief_model)
	delete(app.brief_prev_body)
	delete(app.brief_prev_model)
	delete(app.brief_prev_date)
	delete(app.brief_day)
	app.brief_body = ""
	app.brief_model = ""
	app.brief_prev_body = ""
	app.brief_prev_model = ""
	app.brief_prev_date = ""
	app.brief_day = ""
	if !app.store_ready do return
	body, model, found, err := brief.cached(&app.db)
	if len(err) > 0 {
		fmt.eprintln("mimail brief:", err)
		delete(err)
		delete(body)
		delete(model)
	} else if found {
		app.brief_body = body
		app.brief_model = model
	} else {
		delete(body)
		delete(model)
	}
	prev_body, prev_model, prev_found, prev_err := brief.cached_previous(&app.db)
	if len(prev_err) > 0 {
		fmt.eprintln("mimail previous brief:", prev_err)
		delete(prev_err)
		delete(prev_body)
		delete(prev_model)
	} else if prev_found {
		app.brief_prev_body = prev_body
		app.brief_prev_model = prev_model
		app.brief_prev_date = brief.previous_date()
	} else {
		delete(prev_body)
		delete(prev_model)
	}
	app.brief_day = brief.local_date()
}

generate_daily_brief :: proc(app: ^Mimail_App) {
	name := len(app.account_name) > 0 ? app.account_name : "there"
	account_id := app.unified ? i64(0) : app.account_id
	model_ref := mail_brief_model_ref(&app.mail_config)
	defer delete(model_ref)
	body, model, err := brief.generate_and_save(&app.db, account_id, name, app.data_dir, model_ref)
	if len(err) > 0 {
		delete(app.brief_note)
		app.brief_note = err
		return
	}
	delete(body)
	delete(model)
	app.brief_due_at = 0
	app.brief_pending_since = 0
	load_daily_brief(app)
	delete(app.brief_note)
	app.brief_note = strings.clone("Brief generated.")
}

brief_mark_dirty :: proc(app: ^Mimail_App, now: f64) {
	if app.brief_due_at <= 0 {
		app.brief_pending_since = now
		app.brief_due_at = now + 300.0
	} else if now - app.brief_pending_since < 900.0 {
		// Keep pushing the debounce window forward until it has been pending
		// for 15 minutes; after that, let the already-scheduled run happen.
		app.brief_due_at = now + 300.0
	}
}

run_model_triage :: proc(app: ^Mimail_App) {
	report := triage.classify(&app.db, app.account_id, app.data_dir, 20)
	delete(app.brief_note)
	if len(report.err) > 0 {
		app.brief_note = report.err
	} else {
		app.brief_note = fmt.aprintf("Triage: %d applied, %d low confidence, %d skipped, %d invalid (of %d)",
			report.applied, report.low_confidence, report.skipped, report.invalid, report.candidates)
	}
	load_messages(app)
	if report.applied > 0 do brief_mark_dirty(app, glfw.GetTime())
	delete(report.model)
	delete(report.err)
}

draw_daily :: proc(app: ^Mimail_App, list: ^ui.ImDrawList) {
	th := app.th
	f := app.f
	x := RAIL_W
	w := app.width - x
	h := app.height
	ui.panel(list, ui.rect(x, 0, w, h), th.bg, 0)
	ui.text_font(list, f.ui, 24, x + 28, 20, th.fg, "Daily")

	if ui.button(list, ui.zstr("##daily-generate"), ui.rect(x + w - 320, 20, 150, 28), "Generate brief", f.ui, 11.5,
		th.fg, th.bg_raised, th.bg_hover, th.bg_active, 6, th.border_soft) {
		generate_daily_brief(app)
	}
	if ui.button(list, ui.zstr("##daily-triage"), ui.rect(x + w - 160, 20, 140, 28), "Run model triage", f.ui, 11.5,
		th.fg, th.bg_raised, th.bg_hover, th.bg_active, 6, th.border_soft) {
		run_model_triage(app)
	}
	if len(app.brief_note) > 0 {
		ui.text_font(list, f.ui, 11, x + 28, 82, th.fg_dim, app.brief_note)
	}

	if len(app.brief_body) == 0 && len(app.brief_prev_body) == 0 {
		ui.text_font(list, f.ui, 14, x + 28, 116, th.fg_dim,
			"No brief yet.")
		return
	}
	if len(app.brief_model) > 0 {
		ui.text_font(list, f.ui, TINY_PX, x + w - 170, 58, th.fg_faint, fmt.tprintf("prose: %s", app.brief_model))
	}
	y := f32(108)
	if len(app.brief_body) > 0 {
		ui.text_font(list, f.mono, 10.5, x + 28, y, th.fg_faint,
			fmt.tprintf("TODAY · %s", len(app.brief_day) > 0 ? app.brief_day : ""))
		y += 24
		y += markdown.draw_markdown(list, f.ui, f.mono, 14.5, x + 28, y, w - 56, th, app.brief_body, th.fg)
		if len(app.brief_prev_body) > 0 do y += 24
	}
	if len(app.brief_prev_body) > 0 {
		ui.rule(list, x + 28, x + w - 28, y - 8, th.border_soft)
		ui.text_font(list, f.mono, 10.5, x + 28, y + 8, th.fg_faint,
			fmt.tprintf("PREVIOUS DAY · %s", app.brief_prev_date))
		y += 34
		_ = markdown.draw_markdown(list, f.ui, f.mono, 14.5, x + 28, y, w - 56, th, app.brief_prev_body, th.fg)
	}
}

rule_source_text :: proc(rule: store.Rule_Row) -> string {
	return len(rule.source) > 0 ? rule.source : rule.definition
}

source_excerpt :: proc(source: string) -> string {
	if idx := strings.index_byte(source, '\n'); idx >= 0 do return source[:idx]
	return source
}

next_priority :: proc(priority: string) -> string {
	switch priority {
	case "urgent": return "high"
	case "high": return "normal"
	case "normal": return "low"
	case "low": return "noise"
	}
	return "urgent"
}

priority_color :: proc(th: ui.Theme, priority: string) -> ui.Color {
	switch priority {
	case "urgent": return th.red
	case "high": return th.yellow
	case "normal": return th.accent
	case "low": return th.green
	case "noise": return th.fg_faint
	}
	return th.fg_faint
}

label_color :: proc(th: ui.Theme, index: int) -> ui.Color {
	palette := [?]ui.Color{th.green, th.cyan, th.magenta, th.yellow, th.accent}
	return palette[index % len(palette)]
}

draw_rail :: proc(app: ^Mimail_App, list: ^ui.ImDrawList) {
	th := app.th
	f := app.f
	h := app.height
	ui.panel(list, ui.rect(0, 0, RAIL_W, h), th.bg_panel, 0)
	ui.vrule(list, RAIL_W - 0.5, 0, h, th.border)

	ui.text_font(list, f.ui, 21, 18, 20, th.fg, "MiMail")
	ui.text_font(list, f.ui, TINY_PX, 19, 46, th.fg_faint, "LOCAL AGENT MAIL")

	compose := ui.rect(14, 66, RAIL_W - 28, 36)
	if ui.button(list, ui.cstr("##compose"), compose, "Compose", f.ui, 14,
		th.bg, th.accent, th.accent_hi, th.accent_hi, 7) {
		start_blank_draft(app)
	}

	y := f32(120)
	for item, i in NAV {
		r := ui.rect(10, y, RAIL_W - 20, 28)
		if ui.hit(ui.zstr(fmt.tprintf("##nav-%d", i)), r) {
			app.view = item.view
		}
		if app.view == item.view {
			ui.panel(list, r, ui.alpha(th.accent, 0.14), 6)
			ui.panel(list, ui.rect(r.x, r.y + 6, 2, r.h - 12), th.accent, 1)
		} else if ui.mi_hit_hovered() {
			ui.panel(list, r, th.bg_hover, 6)
		}
		col := app.view == item.view ? th.fg : th.fg_dim
		ui.text_font(list, f.ui, 14, r.x + 14, r.y + (r.h - ui.ui_text_px(14)) * 0.5 - 1, col, item.label)
		y += 30
	}

	y += 22
	ui.text_font(list, f.ui, TINY_PX, 20, y, th.fg_faint, "LABELS")
	y += 22
	if len(app.labels) == 0 {
		ui.text_font(list, f.ui, 11, 36, y - 1, th.fg_faint, "No labels")
	} else {
		for label, i in app.labels {
			row := ui.rect(10, y - 4, RAIL_W - 20, 22)
			active := app.label_filter == label
			if ui.hit(ui.zstr(fmt.tprintf("##label-%d", i)), row) {
				if active {
					clear_label_filter(app)
				} else {
					delete(app.label_filter)
					app.label_filter = strings.clone(label)
					delete(app.search_query)
					app.search_query = ""
					for j in 0 ..< len(app.search_buf) do app.search_buf[j] = 0
					load_messages(app)
				}
			}
			if active {
				ui.panel(list, row, ui.alpha(th.accent, 0.14), 5)
			} else if ui.mi_hit_hovered() {
				ui.panel(list, row, th.bg_hover, 5)
			}
			col := label_color(th, i)
			ui.dot(list, 24, y + 5, 3.5, col)
			ui.text_font(list, f.ui, 13, 36, y - 1, active ? th.fg : th.fg_dim, label)
			y += 24
		}
	}

	// Account footer + switcher.
	card := ui.rect(12, h - 66, RAIL_W - 24, 50)
	if ui.hit(ui.zstr("##account-menu"), card) {
		app.account_menu_open = !app.account_menu_open
	}
	ui.panel(list, card, app.account_menu_open ? th.bg_hover : th.bg_raised, 7, th.border_soft, 1)
	ui.dot(list, card.x + 16, card.y + 18, 4, th.green)
	ui.text_font(list, f.ui, 12.5, card.x + 28, card.y + 10, th.fg,
		app.unified ? "All inboxes" : (len(app.account_address) > 0 ? app.account_address : (len(app.account_name) > 0 ? app.account_name : "No account")))
	ui.text_font(list, f.ui, TINY_PX, card.x + 28, card.y + 29, th.fg_faint,
		app.unified ? fmt.tprintf("%d inbox%s together", len(app.account_choices), len(app.account_choices) == 1 ? "" : "es") : (len(app.account_name) > 0 ? app.account_name : "No mail source"))
	if app.account_menu_open {
		menu_h := 56 + f32(len(app.account_choices)) * 44
		menu := ui.rect(12, card.y - menu_h - 6, RAIL_W - 24, menu_h)
		ui.panel(list, menu, th.bg_raised, 7, th.border, 1)
		my := menu.y + 6
		all_item := ui.rect(menu.x + 4, my, menu.w - 8, 40)
		if app.unified {
			ui.panel(list, all_item, ui.alpha(th.accent, 0.14), 5)
		} else if ui.mi_hit_hovered() {
			ui.panel(list, all_item, th.bg_panel, 5)
		}
		ui.text_font(list, f.ui, 12.5, all_item.x + 10, all_item.y + 9, th.fg, "All inboxes")
		ui.text_font(list, f.ui, TINY_PX, all_item.x + 10, all_item.y + 25, th.fg_faint,
			fmt.tprintf("%d inbox%s", len(app.account_choices), len(app.account_choices) == 1 ? "" : "es"))
		if ui.hit(ui.zstr("##account-all"), all_item) {
			app.unified = true
			app.account_menu_open = false
			load_messages(app)
			load_identities(app)
		}
		my += 44
		for row, i in app.account_choices {
			item := ui.rect(menu.x + 4, my, menu.w - 8, 40)
			if !app.unified && app.account_id == row.id {
				ui.panel(list, item, ui.alpha(th.accent, 0.14), 5)
			} else if ui.mi_hit_hovered() {
				ui.panel(list, item, th.bg_panel, 5)
			}
			if ui.hit(ui.zstr(fmt.tprintf("##account-%d", i)), item) {
				app.account_id = row.id
				delete(app.search_query)
				app.search_query = ""
				for j in 0 ..< len(app.search_buf) do app.search_buf[j] = 0
				delete(app.label_filter)
				app.label_filter = ""
				load_messages(app)
				load_labels(app)
				app.account_menu_open = false
			}
			ui.text_font(list, f.ui, 11.5, item.x + 10, item.y + 7, th.fg, row.address)
			ui.text_font(list, f.ui, 10, item.x + 10, item.y + 24, th.fg_faint, row.display_name)
			my += 44
		}
	}
}

select_message :: proc(app: ^Mimail_App, index: int) {
	if index < 0 || index >= len(app.messages) do return
	if app.selected != index do app.why_open = false
	if app.selected != index do app.label_menu_open = false
	app.selected = index
	app.reader_for = 0
	ui.sel_clear(&app.reader_sel)
	load_selected_attachments(app)
	msg := &app.messages[index]
	if msg.unread && msg.id > 0 {
		if err := store.store_set_read(&app.db, msg.id, true); len(err) > 0 {
			delete(err)
		} else {
			msg.unread = false
		}
	}
}

archive_selected :: proc(app: ^Mimail_App) {
	if app.selected < 0 || app.selected >= len(app.messages) do return
	msg := app.messages[app.selected]
	if msg.id > 0 {
		if err := store.store_set_archived(&app.db, msg.id, true); len(err) > 0 {
			fmt.eprintln("mimail archive:", err)
			delete(err)
			return
		}
	}
	load_messages(app)
}

trash_selected :: proc(app: ^Mimail_App) {
	if app.selected < 0 || app.selected >= len(app.messages) do return
	msg := app.messages[app.selected]
	if msg.id > 0 {
		if err := store.store_set_trashed(&app.db, msg.id, true); len(err) > 0 {
			fmt.eprintln("mimail trash:", err)
			delete(err)
			return
		}
	}
	load_messages(app)
}

toggle_read_selected :: proc(app: ^Mimail_App) {
	if app.selected < 0 || app.selected >= len(app.messages) do return
	msg := &app.messages[app.selected]
	if msg.id <= 0 do return
	new_read := msg.unread
	if err := store.store_set_read(&app.db, msg.id, new_read); len(err) > 0 {
		fmt.eprintln("mimail read:", err)
		delete(err)
		return
	}
	msg.unread = !new_read
}

clear_search :: proc(app: ^Mimail_App) {
	delete(app.search_query)
	app.search_query = ""
	for i in 0 ..< len(app.search_buf) do app.search_buf[i] = 0
	load_messages(app)
}

clear_label_filter :: proc(app: ^Mimail_App) {
	delete(app.label_filter)
	app.label_filter = ""
	load_messages(app)
}

handle_mail_shortcuts :: proc(app: ^Mimail_App) {
	if app.view != .Mail do return
	if ui.igIsKeyPressed_Bool(ui.KEY_ESCAPE, false) {
		if len(app.search_query) > 0 {
			clear_search(app)
		} else if app.label_menu_open {
			app.label_menu_open = false
		} else if len(app.label_filter) > 0 {
			clear_label_filter(app)
		} else {
			app.why_open = false
		}
		return
	}
	if ui.mi_io_key_ctrl() != 0 && ui.igIsKeyPressed_Bool(ui.KEY_F, false) {
		app.search_focus = true
		return
	}
	if ui.mi_io_want_text_input() == 0 && ui.igIsKeyPressed_Bool(ui.KEY_SLASH, false) {
		app.search_focus = true
		return
	}
	if ui.mi_io_want_text_input() != 0 do return
	if ui.igIsKeyPressed_Bool(ui.KEY_DOWN, true) || ui.igIsKeyPressed_Bool(ui.KEY_J, true) {
		select_message(app, min(app.selected + 1, len(app.messages) - 1))
	}
	if ui.igIsKeyPressed_Bool(ui.KEY_UP, true) || ui.igIsKeyPressed_Bool(ui.KEY_K, true) {
		select_message(app, max(app.selected - 1, 0))
	}
	if ui.igIsKeyPressed_Bool(ui.KEY_A, false) do archive_selected(app)
	if ui.igIsKeyPressed_Bool(ui.KEY_D, false) do trash_selected(app)
	if ui.igIsKeyPressed_Bool(ui.KEY_U, false) do toggle_read_selected(app)
}

compose_reset :: proc(app: ^Mimail_App) {
	delete(app.draft_subject)
	app.draft_subject = ""
	app.draft_subject_buf = {}
	app.draft_body = {}
	app.draft_to = {}
	app.draft_cc = {}
	app.draft_bcc = {}
	app.draft_outbox_id = 0
	app.draft_identity_id = 0
	delete(app.draft_in_reply_to)
	delete(app.draft_references)
	app.draft_in_reply_to = ""
	app.draft_references = ""
	for path in app.draft_attachments do delete(path)
	clear(&app.draft_attachments)
	delete(app.draft_note)
	app.draft_note = ""
}

start_blank_draft :: proc(app: ^Mimail_App) {
	if !app.store_ready || app.account_id <= 0 do return
	compose_reset(app)
	id, err := store.store_create_draft(&app.db, app.account_id, 0, "", "", "user")
	if len(err) > 0 {
		fmt.eprintln("mimail draft:", err)
		delete(err)
		return
	}
	app.agent_draft_id = id
	load_agent_draft(app)
	load_identities(app)
	app.draft_editor_open = true
}

start_reply_draft :: proc(app: ^Mimail_App, forward := false) {
	if app.selected < 0 || app.selected >= len(app.messages) || !app.store_ready do return
	msg := &app.messages[app.selected]
	prefix := forward ? "Fwd: " : "Re: "
	subject := msg.subject
	subject_lower := strings.to_lower(subject)
	prefix_lower := strings.to_lower(prefix)
	already_prefixed := strings.has_prefix(subject_lower, prefix_lower)
	delete(subject_lower)
	delete(prefix_lower)
	if !already_prefixed {
		subject = fmt.tprintf("%s%s", prefix, msg.subject)
	}
	body := fmt.tprintf("\n\n---------- Original message ----------\nFrom: %s <%s>\nSubject: %s\n\n%s",
		msg.sender, msg.address, msg.subject, msg.body)
	compose_reset(app)
	quick_buf_set(app.draft_to[:], forward ? "" : msg.address)
	if !forward {
		if parent, found, perr := store.store_get_message(&app.db, msg.id); len(perr) == 0 && found {
			defer store.message_detail_destroy(&parent)
			app.draft_in_reply_to = strings.clone(parent.message_id)
			refs := strings.trim_space(parent.references)
			if len(parent.message_id) > 0 {
				app.draft_references = len(refs) > 0 ? fmt.aprintf("%s %s", refs, parent.message_id) : strings.clone(parent.message_id)
			}
		}
	}
	id, err := store.store_create_draft(&app.db, msg.account_id, msg.thread_id, subject, body, "user")
	if len(err) > 0 {
		fmt.eprintln("mimail draft:", err)
		delete(err)
		return
	}
	app.agent_draft_id = id
	load_agent_draft(app)
	load_identities(app)
	app.draft_editor_open = true
}

compose_recipients_json :: proc(text: string) -> (out: string, err: string) {
	normalized, normalized_allocated := strings.replace_all(text, ";", ",")
	defer if normalized_allocated do delete(normalized)
	parts := strings.split(normalized, ",")
	defer delete(parts)
	arr := make(json.Array, 0, len(parts))
	for part in parts {
		address := strings.trim_space(part)
		if len(address) == 0 do continue
		if !strings.contains(address, "@") {
			for item in arr do json.destroy_value(item)
			delete(arr)
			return "", fmt.aprintf("invalid recipient: %s", address)
		}
		item := make(json.Object)
		obj_set_json(&item, "name", json.String(""))
		obj_set_json(&item, "address", json.String(strings.clone(address)))
		append(&arr, item)
	}
	if len(arr) == 0 {
		delete(arr)
		return "", "at least one recipient is required"
	}
	data, jerr := json.marshal(arr)
	json.destroy_value(arr)
	if jerr != nil do return "", "encoding recipients failed"
	defer delete(data)
	return strings.clone(string(data)), ""
}

compose_attachments_json :: proc(paths: []string) -> string {
	arr := make(json.Array, 0, len(paths))
	for path in paths do append(&arr, json.String(strings.clone(path)))
	data, err := json.marshal(arr)
	json.destroy_value(arr)
	if err != nil do return strings.clone("[]")
	defer delete(data)
	return strings.clone(string(data))
}

compose_send :: proc(app: ^Mimail_App) {
	if !app.store_ready || app.account_id <= 0 do return
	to_text := strings.trim_space(quick_buf_string(app.draft_to[:]))
	to_json, terr := compose_recipients_json(to_text)
	if len(terr) > 0 {
		delete(app.draft_note)
		app.draft_note = terr
		return
	}
	defer delete(to_json)
	cc_text := strings.trim_space(quick_buf_string(app.draft_cc[:]))
	cc_json := ""
	if len(cc_text) == 0 {
		cc_json = strings.clone("[]")
	} else {
		ccerr := ""
		cc_json, ccerr = compose_recipients_json(cc_text)
		if len(ccerr) > 0 {
			delete(app.draft_note)
			app.draft_note = ccerr
			return
		}
	}
	defer delete(cc_json)
	bcc_text := strings.trim_space(quick_buf_string(app.draft_bcc[:]))
	bcc_json := ""
	if len(bcc_text) == 0 {
		bcc_json = strings.clone("[]")
	} else {
		bccerr := ""
		bcc_json, bccerr = compose_recipients_json(bcc_text)
		if len(bccerr) > 0 {
			delete(app.draft_note)
			app.draft_note = bccerr
			return
		}
	}
	defer delete(bcc_json)
	if len(app.identities) == 0 {
		delete(app.draft_note)
		app.draft_note = strings.clone("No sending identity is configured.")
		return
	}
	identity_index := compose_identity_index(app)
	if identity_index < 0 {
		delete(app.draft_note)
		app.draft_note = strings.clone("Choose an address to send from.")
		return
	}
	identity := &app.identities[identity_index]
	subject := strings.trim_space(quick_buf_string(app.draft_subject_buf[:]))
	body := quick_buf_string(app.draft_body[:])
	if err := store.store_update_draft_content(&app.db, app.agent_draft_id, subject, body); len(err) > 0 {
		delete(app.draft_note)
		app.draft_note = err
		return
	}
	message_id := fmt.tprintf("<%d.%d@mimail.local>", time.to_unix_nanoseconds(time.now()), os.get_pid())
	attachments_json := compose_attachments_json(app.draft_attachments[:])
	defer delete(attachments_json)
	id := app.draft_outbox_id
	if id <= 0 {
		aerr := ""
		id, aerr = store.store_enqueue_outbox(&app.db, store.Outbox_Input{
			identity_id = identity.id,
			to_json = to_json,
			cc_json = cc_json,
			bcc_json = bcc_json,
			subject = subject,
			body_text = body,
			in_reply_to = app.draft_in_reply_to,
			references = app.draft_references,
			message_id = message_id,
			attachments_json = attachments_json,
		})
		if len(aerr) > 0 {
			delete(app.draft_note)
			app.draft_note = aerr
			return
		}
		app.draft_outbox_id = id
	}
	result, serr := send.Attempt(&app.db, id, send.Default_Adapter)
	load_outbox(app)
	if len(serr) > 0 {
		delete(app.draft_note)
		app.draft_note = serr
		return
	}
	if result.ok {
		_ = store.store_set_draft_status(&app.db, app.agent_draft_id, "sent")
		delete(app.draft_note)
		app.draft_note = strings.clone("Sent.")
		app.draft_editor_open = false
		app.draft_outbox_id = 0
		app.agent_draft_id = 0
		load_drafts(app)
		return
	}
	delete(app.draft_note)
	app.draft_note = strings.clone(result.error)
	app.draft_outbox_id = 0
	delete(result.error)
	delete(result.provider_id)
}

account_address_by_id :: proc(app: ^Mimail_App, id: i64) -> string {
	for row in app.account_choices do if row.id == id do return row.address
	return ""
}

draw_message_list :: proc(app: ^Mimail_App, list: ^ui.ImDrawList) {
	th := app.th
	f := app.f
	h := app.height
	x := RAIL_W
	ui.panel(list, ui.rect(x, 0, LIST_W, h), th.bg, 0)
	ui.vrule(list, x + LIST_W - 0.5, 0, h, th.border)

	title := "Inbox"
	switch app.view {
	case .Daily: title = "Daily"
	case .Agent: title = "Agent"
	case .Rules: title = "Rules"
	case .Activity: title = "Activity"
	case .Settings: title = "Settings"
	case .Mail: title = "Inbox"
	case .Drafts: title = "Drafts"
	}
	ui.text_font(list, f.ui, 20, x + 20, 20, th.fg, title)
	unread := 0
	for msg in app.messages do if msg.unread do unread += 1
	ui.text_font(list, f.ui, SMALL_PX, x + 20, 50, th.fg_faint,
		fmt.tprintf("%d unread · %d in view", unread, len(app.messages)))

	// Search field. FTS rows are loaded on every edit; the DB stays the source
	// of truth, so results update after labels/archive/trash changes too.
	search := ui.rect(x + 20, 76, LIST_W - 40, 30)
	ui.panel(list, search, th.bg_raised, 6, th.border_soft, 1)
	ui.glyph_search(list, search.x + 15, search.y + search.h * 0.5, 7, th.fg_faint)
	if app.search_focus {
		ui.igSetKeyboardFocusHere(0)
		app.search_focus = false
	}
	ui.mi_set_cursor_screen(search.x + 27, search.y + 7)
	ui.igSetNextItemWidth(search.w - 48)
	// The painted panel is the search field; make the ImGui frame transparent
	// so the input does not render a second layered rectangle inside it.
	ui.igPushStyleColor_Vec4(ui.COL_FRAME_BG, ui.ImVec4{0, 0, 0, 0})
	ui.igPushStyleColor_Vec4(ui.COL_FRAME_BG_HOVERED, ui.ImVec4{0, 0, 0, 0})
	ui.igPushStyleColor_Vec4(ui.COL_FRAME_BG_ACTIVE, ui.ImVec4{0, 0, 0, 0})
	ui.igPushStyleColor_Vec4(ui.COL_BORDER, ui.ImVec4{0, 0, 0, 0})
	changed := ui.igInputText(ui.zstr("##mail-search"), &app.search_buf[0], uint(len(app.search_buf)),
		ui.ImGuiInputTextFlags(0), nil, nil)
	ui.igPopStyleColor(4)
	if len(quick_buf_string(app.search_buf[:])) == 0 {
		ui.text_font(list, f.ui, 12.5, search.x + 28, search.y + 8, th.fg_faint, "Search mail")
	}
	if changed {
		next := strings.trim_space(quick_buf_string(app.search_buf[:]))
		if next != app.search_query {
			delete(app.search_query)
			app.search_query = strings.clone(next)
			if len(app.search_query) > 0 {
				delete(app.label_filter)
				app.label_filter = ""
			}
			load_messages(app)
		}
	}
	if len(app.search_query) > 0 {
		clear_rect := ui.rect(search.x + search.w - 24, search.y + 5, 20, 20)
		if ui.hit(ui.zstr("##clear-search"), clear_rect) {
			clear_search(app)
		} else {
			ui.text_font(list, f.ui, 12, clear_rect.x + 6, clear_rect.y + 2, th.fg_faint, "x")
		}
	}

	y := f32(124)
	for msg, i in app.messages {
		row := ui.rect(x, y, LIST_W, 86)
		if ui.hit(ui.zstr(fmt.tprintf("##msg-%d", i)), row) {
			select_message(app, i)
		}
		if app.selected == i {
			ui.panel(list, row, th.bg_raised, 0)
			ui.panel(list, ui.rect(row.x, row.y, 2, row.h), th.accent, 0)
		} else if ui.mi_hit_hovered() {
			ui.panel(list, row, th.bg_hover, 0)
		}
		if msg.unread {
			ui.dot(list, row.x + 18, row.y + 22, 3.2, th.accent)
		}
		sender_col := msg.unread ? th.fg : th.fg_dim
		ui.text_font(list, f.ui, 13, row.x + 30, row.y + 12, sender_col, msg.sender)
		tw, _ := ui.measure(f.ui, TINY_PX, msg.time)
		ui.text_font(list, f.ui, TINY_PX, row.x + LIST_W - tw - 18, row.y + 14, th.fg_faint, msg.time)
		if len(msg.priority) > 0 {
			ui.dot(list, row.x + LIST_W - tw - 28, row.y + 19, 3.2, priority_color(th, msg.priority))
		}
		ui.text_font(list, f.ui, 12.5, row.x + 18, row.y + 34, msg.unread ? th.fg : th.fg_dim, msg.subject)
		snippet := msg.snippet
		if app.unified {
			account := account_address_by_id(app, msg.account_id)
			if len(account) > 0 do snippet = fmt.tprintf("%s  ·  %s", account, msg.snippet)
		}
		ui.text_elided(list, f.ui, 11.5, row.x + 18, row.y + 53, LIST_W - 36, th.fg_faint, snippet)
		ui.rule(list, row.x + 18, row.x + LIST_W - 18, row.y + 85, th.border_soft)
		y += 86
	}
	if len(app.messages) == 0 {
		empty := "No mail yet."
		if len(app.search_query) > 0 do empty = "No matches."
		else if len(app.label_filter) > 0 do empty = "No messages with this label."
		ui.text_font(list, f.ui, 13, x + 20, 150, th.fg_faint, empty)
	}
}

load_selected_thread :: proc(app: ^Mimail_App) {
	if app.selected < 0 || app.selected >= len(app.messages) || !app.store_ready do return
	thread_id := app.messages[app.selected].thread_id
	if app.thread_loaded_for == thread_id && app.thread_rows != nil do return
	if len(app.thread_rows) > 0 do store.message_details_destroy(app.thread_rows)
	app.thread_rows = nil
	app.thread_loaded_for = thread_id
	if thread_id <= 0 do return
	rows, err := store.store_thread_messages(&app.db, thread_id)
	if len(err) > 0 {
		fmt.eprintln("mimail thread:", err)
		delete(err)
		return
	}
	app.thread_rows = rows
}

draw_thread_panel :: proc(app: ^Mimail_App, list: ^ui.ImDrawList) {
	if !app.thread_open || len(app.thread_rows) == 0 do return
	th := app.th
	f := app.f
	x := RAIL_W + LIST_W
	w := app.width - x
	card_h := min(f32(80 + len(app.thread_rows) * 66), app.height - 180)
	card := ui.rect(x + w - 390, 108, 360, card_h)
	ui.panel(list, card, th.bg_raised, 8, th.border, 1)
	ui.text_font(list, f.ui, 13, card.x + 14, card.y + 12, th.fg,
		fmt.tprintf("Thread · %d messages", len(app.thread_rows)))
	if ui.button(list, ui.zstr("##thread-close"), ui.rect(card.x + card.w - 30, card.y + 8, 22, 20), "x", f.ui, 10,
		th.fg_faint, th.bg_panel, th.bg_hover, th.bg_active, 4, th.border_soft) {
		app.thread_open = false
		return
	}
	cy := card.y + 40
	for row, i in app.thread_rows {
		if cy + 60 > card.y + card.h do break
		name, _ := parse_sender(row.from_json)
		defer delete(name)
		item := ui.rect(card.x + 10, cy - 2, card.w - 20, 60)
		if item.y + item.h > card.y + card.h - 6 do break
		selected := row.id == app.messages[app.selected].id
		if selected || ui.mi_hit_hovered() do ui.panel(list, item, selected ? th.bg_hover : th.bg_panel, 5)
		if ui.hit(ui.zstr(fmt.tprintf("##thread-msg-%d", i)), item) {
			for msg, mi in app.messages {
				if msg.id == row.id {
					select_message(app, mi)
					break
				}
			}
		}
		ui.text_font(list, f.ui, 11.5, item.x + 10, item.y + 8, th.fg, name)
		ui.text_font(list, f.ui, 10, item.x + item.w - 58, item.y + 9, th.fg_faint, format_mail_time(row.received_at))
		ui.text_elided(list, f.ui, 10.5, item.x + 10, item.y + 27, item.w - 20, th.fg_faint, row.snippet)
		cy += 66
	}
}

draw_label_menu :: proc(app: ^Mimail_App, list: ^ui.ImDrawList) {
	if !app.label_menu_open || app.selected < 0 || app.selected >= len(app.messages) do return
	th := app.th
	f := app.f
	msg := &app.messages[app.selected]
	card_h := 92 + f32(len(app.labels)) * 26
	card := ui.rect(app.width - 334, 104, 310, card_h)
	ui.panel(list, card, th.bg_raised, 8, th.border, 1)
	ui.text_font(list, f.ui, 13, card.x + 14, card.y + 12, th.fg, "Labels")
	if ui.button(list, ui.zstr("##labels-close"), ui.rect(card.x + card.w - 30, card.y + 8, 22, 20), "x", f.ui, 10,
		th.fg_faint, th.bg_panel, th.bg_hover, th.bg_active, 4, th.border_soft) {
		app.label_menu_open = false
		return
	}
	cy := card.y + 40
	toggle := ""
	for label, i in app.labels {
		has, _ := store.store_message_has_label(&app.db, msg.id, label)
		row := ui.rect(card.x + 10, cy - 3, card.w - 20, 22)
		if ui.hit(ui.zstr(fmt.tprintf("##label-toggle-%d", i)), row) {
			toggle = label
		}
		if ui.mi_hit_hovered() do ui.panel(list, row, th.bg_hover, 4)
		ui.text_font(list, f.mono, 10.5, card.x + 18, cy, has ? th.accent : th.fg_faint, has ? "[x]" : "[ ]")
		ui.text_font(list, f.ui, 12, card.x + 48, cy - 1, th.fg_dim, label)
		cy += 26
	}
	if len(toggle) > 0 {
		has, _ := store.store_message_has_label(&app.db, msg.id, toggle)
		err := has ? store.store_remove_label(&app.db, msg.id, toggle) : store.store_apply_label(&app.db, msg.id, toggle)
		if len(err) > 0 {
			fmt.eprintln("mimail label:", err)
			delete(err)
		}
		load_labels(app)
		load_messages(app)
		return
	}
	if len(app.labels) == 0 {
		ui.text_font(list, f.ui, 11, card.x + 18, cy, th.fg_faint, "No labels")
		cy += 24
	}
	ui.mi_set_cursor_screen(card.x + 14, card.y + card.h - 34)
	ui.igSetNextItemWidth(card.w - 92)
	ui.igInputText(ui.zstr("##new-label"), &app.label_input[0], uint(len(app.label_input)),
		ui.ImGuiInputTextFlags(0), nil, nil)
	if ui.button(list, ui.zstr("##add-label"), ui.rect(card.x + card.w - 70, card.y + card.h - 36, 54, 26),
		"Add", f.ui, 11, th.bg, th.accent, th.accent_hi, th.accent_hi, 5) {
		name := strings.trim_space(quick_buf_string(app.label_input[:]))
		if len(name) > 0 {
			if err := store.store_apply_label(&app.db, msg.id, name); len(err) > 0 {
				fmt.eprintln("mimail label:", err)
				delete(err)
			} else {
				quick_buf_set(app.label_input[:], "")
				load_labels(app)
				load_messages(app)
				return
			}
		}
	}
}

rewrite_cid_images :: proc(html: string, atts: []store.Attachment_Row) -> string {
	out := strings.clone(html)
	for att in atts {
		cid := strings.trim_space(att.content_id)
		cid = strings.trim_prefix(cid, "<")
		cid = strings.trim_suffix(cid, ">")
		if len(cid) == 0 do continue
		needle := fmt.tprintf("cid:%s", cid)
		if !strings.contains(out, needle) do continue
		if len(att.blob_path) == 0 || !os.exists(att.blob_path) do continue
		data, rerr := os.read_entire_file_from_path(att.blob_path, context.allocator)
		if rerr != nil do continue
		encoded, eerr := base64.encode(data)
		delete(data)
		if eerr != nil do continue
		defer delete(encoded)
		mime := len(att.mime) > 0 ? att.mime : "application/octet-stream"
		uri := fmt.aprintf("data:%s;base64,%s", mime, encoded)
		defer delete(uri)
		next, allocated := strings.replace_all(out, needle, uri)
		if allocated {
			delete(out)
			out = next
		}
	}
	return out
}

open_message_html :: proc(app: ^Mimail_App) {
	if app.selected < 0 || app.selected >= len(app.messages) do return
	row, found, err := store.store_get_message(&app.db, app.messages[app.selected].id)
	if len(err) > 0 {
		delete(app.agent_note)
		app.agent_note = err
		return
	}
	defer store.message_detail_destroy(&row)
	if !found || !row.has_html || len(row.body_html) == 0 {
		delete(app.agent_note)
		app.agent_note = strings.clone("This message has no HTML part.")
		return
	}
	atts, aerr := store.store_list_attachments(&app.db, row.id)
	defer store.attachment_rows_destroy(&atts)
	if len(aerr) > 0 do delete(aerr)
	rewritten := rewrite_cid_images(row.body_html, atts)
	defer delete(rewritten)
	safe := htmlsafe.sanitize(rewritten)
	if !htmlsafe.has_visible_text(safe) && len(strings.trim_space(row.body_text)) > 0 {
		fallback := htmlsafe.plain_text_html(row.body_text)
		defer delete(fallback)
		combined := strings.concatenate({safe, "<hr><pre>", fallback, "</pre>"})
		delete(safe)
		safe = combined
	}
	defer delete(safe)
	doc := htmlsafe.wrap_document(safe, row.subject)
	defer delete(doc)
	dir := fmt.aprintf("/tmp/mimail-html-%d", os.get_pid())
	defer delete(dir)
	if derr := os.make_directory_all(dir); derr != nil && !os.exists(dir) {
		delete(app.agent_note)
		app.agent_note = fmt.aprintf("HTML hand-off: %v", derr)
		return
	}
	path := fmt.aprintf("%s/message-%d.html", dir, row.id)
	defer delete(path)
	if werr := os.write_entire_file(path, doc); werr != nil {
		delete(app.agent_note)
		app.agent_note = fmt.aprintf("HTML hand-off: %v", werr)
		return
	}
	ui.mi_open_path(ui.zstr(path))
}

attachment_size :: proc(n: int) -> string {
	if n >= 1024 * 1024 do return fmt.tprintf("%.1f MB", f32(n) / (1024.0 * 1024.0))
	if n >= 1024 do return fmt.tprintf("%.1f KB", f32(n) / 1024.0)
	return fmt.tprintf("%d B", n)
}

draw_reader :: proc(app: ^Mimail_App, list: ^ui.ImDrawList) {
	th := app.th
	f := app.f
	x := RAIL_W + LIST_W
	w := app.width - x
	h := app.height
	ui.panel(list, ui.rect(x, 0, w, h), th.bg_panel, 0)

	if len(app.messages) == 0 {
		ui.text_font(list, f.ui, 20, x + 32, 72, th.fg, "No message selected")
		return
	}
	msg := &app.messages[clamp(app.selected, 0, len(app.messages) - 1)]
	load_selected_thread(app)

	// Toolbar.
	tb_y := f32(14)
	bx := x + 20
	tools := [?]struct {
		id:    cstring,
		label: string,
	}{
		{"##mail-reply", "Reply"},
		{"##mail-forward", "Forward"},
		{"##mail-archive", "Archive"},
		{"##mail-delete", "Delete"},
		{"##mail-read", msg.unread ? "Mark read" : "Mark unread"},
		{"##mail-labels", "Labels"},
		{"##mail-html", "HTML"},
	}
	for tool in tools {
		tw, _ := ui.measure(f.ui, 11.5, tool.label)
		bw := tw + 20
		r := ui.rect(bx, tb_y, bw, 26)
		if ui.button(list, tool.id, r, tool.label, f.ui, 11.5,
			th.fg_dim, th.bg_raised, th.bg_hover, th.bg_active, 5, th.border_soft) {
			switch tool.id {
			case "##mail-reply": start_reply_draft(app)
			case "##mail-forward": start_reply_draft(app, forward = true)
			case "##mail-archive": archive_selected(app); return
			case "##mail-delete": trash_selected(app); return
			case "##mail-read": toggle_read_selected(app)
			case "##mail-labels": app.label_menu_open = !app.label_menu_open
			case "##mail-html": open_message_html(app)
			case "##mail-thread": app.thread_open = !app.thread_open
			}
		}
		bx += bw + 6
	}
	if len(app.thread_rows) > 1 {
		label := fmt.tprintf("Thread %d", len(app.thread_rows))
		tw, _ := ui.measure(f.ui, 11.5, label)
		if ui.button(list, ui.zstr("##mail-thread"), ui.rect(bx, tb_y, tw + 20, 26), label, f.ui, 11.5,
			th.fg_dim, th.bg_raised, th.bg_hover, th.bg_active, 5, th.border_soft) {
			app.thread_open = !app.thread_open
		}
		bx += tw + 26
	}
	if ui.button(list, ui.zstr("##ask-agent"), ui.rect(bx, tb_y, 86, 26), "Ask agent", f.ui, 11.5,
		th.fg, th.accent, th.accent_hi, th.accent_hi, 5) {
		ask_agent(app, "")
	}

	ui.rule(list, x + 24, x + w - 24, 54, th.border_soft)

	ui.text_font(list, f.ui, 23, x + 32, 72, th.fg, msg.subject)
	if len(msg.priority) > 0 {
		col := priority_color(th, msg.priority)
		label_w, _ := ui.measure(f.ui, 11, msg.priority)
		pill_x := x + w - label_w - 42
		ui.pill(list, pill_x, 74, 20, msg.priority, f.ui, 11,
			col, ui.alpha(col, 0.14), ui.alpha(col, 0.35))
		pill_rect := ui.rect(pill_x, 74, label_w + 18, 20)
		if ui.hit(ui.zstr(fmt.tprintf("##priority-%d", app.selected)), pill_rect) {
			next := next_priority(msg.priority)
			if err := store.store_set_user_priority(&app.db, msg.id, next, "user override"); len(err) > 0 {
				fmt.eprintln("mimail priority:", err)
				delete(err)
			} else {
				load_messages(app)
			}
			return
		}
		why_rect := ui.rect(pill_x - 54, 74, 46, 20)
		if ui.button(list, ui.zstr(fmt.tprintf("##why-%d", app.selected)), why_rect, "Why?", f.ui, 10.5,
			th.fg_dim, th.bg_raised, th.bg_hover, th.bg_active, 5, th.border_soft) {
			app.why_open = !app.why_open
		}
	}

	// Sender row.
	avatar := ui.rect(x + 32, 112, 34, 34)
	ui.panel(list, avatar, ui.mix(th.accent, th.bg, 0.55), 17)
	initials := len(msg.sender) > 0 ? msg.sender[:1] : "?"
	iw, ih := ui.measure(f.ui, 13, initials)
	ui.text_font(list, f.ui, 13, avatar.x + (avatar.w - iw) * 0.5, avatar.y + (avatar.h - ih) * 0.5 - 1, th.fg, initials)

	ui.text_font(list, f.ui, 14, x + 78, 112, th.fg, msg.sender)
	ui.text_font(list, f.ui, 11.5, x + 78, 132, th.fg_faint, fmt.tprintf("%s  ·  to me  ·  %s", msg.address, msg.time))

	labels, lerr := store.store_message_labels(&app.db, msg.id)
	defer {
		for label in labels do delete(label)
		delete(labels)
		if len(lerr) > 0 do delete(lerr)
	}
	label_y := f32(150)
	for label, i in labels {
		lw, _ := ui.measure(f.ui, 10, label)
		pw := lw + 16
		ui.pill(list, x + 78 + f32(i) * (pw + 6), label_y, 20, label, f.ui, 10,
			th.accent, ui.alpha(th.accent, 0.12), ui.alpha(th.accent, 0.3))
	}
	body_y := f32(184)
	if len(labels) > 0 do body_y = 198
	ui.rule(list, x + 24, x + w - 24, body_y - 16, th.border_soft)

	if len(app.selected_attachments) > 0 {
		ay := body_y
		ui.text_font(list, f.mono, 10, x + 32, ay, th.fg_faint,
			fmt.tprintf("ATTACHMENTS · %d", len(app.selected_attachments)))
		ay += 18
		for row, i in app.selected_attachments {
			chip := ui.rect(x + 32, ay, w - 64, 28)
			ui.panel(list, chip, th.bg_raised, 5, th.border_soft, 1)
			ui.text_elided(list, f.ui, 11.5, chip.x + 10, chip.y + 7, chip.w - 220, th.fg, row.filename)
			ui.text_font(list, f.mono, 9.5, chip.x + chip.w - 204, chip.y + 8, th.fg_faint,
				fmt.tprintf("%s · %s", attachment_size(row.size_bytes), row.mime))
			if ui.button(list, ui.zstr(fmt.tprintf("##attach-open-%d", i)),
				ui.rect(chip.x + chip.w - 72, chip.y + 3, 60, 22), "Open", f.ui, 10,
				th.fg, th.bg_panel, th.bg_hover, th.bg_active, 4, th.border_soft) {
				open_attachment(app, row)
			}
			ay += 32
		}
		body_y = ay + 8
	}

	body_w := w - 64
	body_rect := ui.rect(x + 32, body_y, body_w, max(f32(40), h - 54 - 12 - body_y))
	hover_body := ui.rect_contains(body_rect, app.mouse.x, app.mouse.y)
	links := make([dynamic]markdown.Md_Link_Rect, 0, 32)
	defer delete(links)
	image_rects := make([dynamic]markdown.Md_Image_Rect, 0, 8)
	defer delete(image_rects)
	image_ctx := markdown.Md_Image_Context{
		cache = &app.agent_image_cache,
		base_dir = app.data_dir,
		rects = &image_rects,
	}
	sel_interest := hover_body || app.reader_sel.dragging || ui.sel_has_selection(&app.reader_sel)
	rec_local := ui.Sel_Recorder{items = &app.reader_sel.items, msg_index = 0}
	rec: ^ui.Sel_Recorder = sel_interest ? &rec_local : nil
	ui.sel_begin_frame(&app.reader_sel)
	ui.mi_set_cursor_screen(body_rect.x, body_rect.y)
	if ui.igBeginChild_Str(ui.zstr("##mail-body"), ui.ivec2(body_rect.w, body_rect.h), 0, 0) {
		child := ui.igGetWindowDrawList()
		if app.reader_for != msg.id {
			app.reader_for = msg.id
			ui.igSetScrollY_Float(0)
		}
		origin := ui.mi_cursor_screen()
		y := origin.y
		y += markdown.draw_markdown(child, f.ui, f.mono, 15.0, origin.x, y, body_w, th, msg.body, th.fg,
			rec, &links, &image_ctx)
		ui.sel_draw_highlights(child, &app.reader_sel, th)
		ui.mi_set_cursor_screen(origin.x, y)
		ui.igDummy(ui.ivec2(1, 1))
		ui.igEndChild()
	}

	hovered_link := -1
	hovered_image := -1
	if !app.agent_image_viewer.open && hover_body {
		for link, i in links {
			if ui.rect_contains(link.rect, app.mouse.x, app.mouse.y) {
				hovered_link = i
				break
			}
		}
		for image, i in image_rects {
			if ui.rect_contains(image.rect, app.mouse.x, app.mouse.y) {
				hovered_image = i
				break
			}
		}
	}

	if !app.agent_image_viewer.open && ui.igIsMouseClicked_Bool(0, false) {
		delete(app.reader_link_press_url)
		app.reader_link_press_url = ""
		app.reader_link_press_active = false
		app.reader_image_press_asset = nil
		app.reader_image_press_active = false
		if hovered_image >= 0 {
			app.reader_image_press_asset = image_rects[hovered_image].asset
			app.reader_image_press_x = app.mouse.x
			app.reader_image_press_y = app.mouse.y
			app.reader_image_press_active = true
		} else if hovered_link >= 0 {
			app.reader_link_press_url = strings.clone(links[hovered_link].url)
			app.reader_link_press_x = app.mouse.x
			app.reader_link_press_y = app.mouse.y
			app.reader_link_press_active = true
		}
	}

	if !app.agent_image_viewer.open {
		if app.reader_image_press_active {
			app.reader_sel.mouse_was_down = ui.igIsMouseDown_Nil(0)
		} else {
			ui.sel_process_mouse(&app.reader_sel, body_rect, app.mouse)
		}
	}

	if ui.igIsMouseReleased_Nil(0) {
		if app.reader_link_press_active {
			moved_x := math.abs(app.mouse.x - app.reader_link_press_x)
			moved_y := math.abs(app.mouse.y - app.reader_link_press_y)
			if hovered_link >= 0 && moved_x <= 4 && moved_y <= 4 &&
			   links[hovered_link].url == app.reader_link_press_url {
				ui.mi_open_uri(ui.zstr(links[hovered_link].url))
			}
			delete(app.reader_link_press_url)
			app.reader_link_press_url = ""
			app.reader_link_press_active = false
		}
		if app.reader_image_press_active {
			moved_x := math.abs(app.mouse.x - app.reader_image_press_x)
			moved_y := math.abs(app.mouse.y - app.reader_image_press_y)
			if hovered_image >= 0 && moved_x <= 4 && moved_y <= 4 &&
			   image_rects[hovered_image].asset == app.reader_image_press_asset {
				markdown.image_viewer_open(&app.agent_image_viewer, app.reader_image_press_asset)
			}
			app.reader_image_press_asset = nil
			app.reader_image_press_active = false
		}
	}

	if hover_body && ui.sel_hovered(&app.reader_sel, app.mouse.x, app.mouse.y) {
		ui.mi_io_set_mouse_cursor(i32(ui.CURSOR_TEXT))
	}
	if hovered_link >= 0 {
		ui.mi_io_set_mouse_cursor(i32(ui.CURSOR_HAND))
		if len(links[hovered_link].tip) > 0 do ui.tooltip(links[hovered_link].tip)
	}
	if hovered_image >= 0 {
		ui.mi_io_set_mouse_cursor(i32(ui.CURSOR_HAND))
		if len(image_rects[hovered_image].alt) > 0 do ui.tooltip(image_rects[hovered_image].alt)
	}
	if ui.mi_io_key_ctrl() != 0 && ui.mi_io_key_shift() == 0 && ui.mi_io_want_text_input() == 0 &&
	   ui.igIsKeyPressed_Bool(ui.KEY_C, false) && (ui.sel_has_selection(&app.reader_sel) || hover_body) {
		copied := ui.sel_has_selection(&app.reader_sel) ? ui.sel_copy(&app.reader_sel) : strings.clone(msg.body)
		if len(copied) > 0 {
			ui.mi_set_clipboard(ui.zstr(copied))
			delete(copied)
		}
	}

	hint := ui.rect(x + 24, h - 54, w - 48, 36)
	ui.panel(list, hint, ui.alpha(th.bg_raised, 0.8), 6, th.border_soft, 1)
	ui.text_font(list, f.ui, 11.5, hint.x + 12, hint.y + 11, th.fg_faint,
		"j/k · a · d · u · /")

	if app.why_open && len(msg.priority) > 0 {
		card := ui.rect(x + w - 390, 150, 360, 132)
		ui.panel(list, card, th.bg_raised, 8, th.border, 1)
		ui.text_font(list, f.ui, 13, card.x + 14, card.y + 12, th.fg, "Why this priority?")
		ui.text_font(list, f.ui, 11, card.x + 14, card.y + 32, th.fg_dim,
			fmt.tprintf("%s · %s", msg.priority, len(msg.priority_source) > 0 ? msg.priority_source : "unknown source"))
		reason := len(msg.priority_reason) > 0 ? msg.priority_reason : "No reason recorded."
		ui.text_wrapped(list, f.ui, 11.5, card.x + 14, card.y + 54, card.w - 28, th.fg_dim, reason)
		ui.text_font(list, f.ui, 10, card.x + 14, card.y + card.h - 24, th.fg_faint,
			"Click the priority chip to override; user overrides are not reclassified.")
	}
	draw_label_menu(app, list)
	draw_thread_panel(app, list)
}

draw_drafts :: proc(app: ^Mimail_App, list: ^ui.ImDrawList) {
	th := app.th
	f := app.f
	x := RAIL_W
	w := app.width - x
	h := app.height
	ui.panel(list, ui.rect(x, 0, w, h), th.bg, 0)
	ui.text_font(list, f.ui, 24, x + 28, 20, th.fg, "Drafts")
	ui.text_font(list, f.ui, 12, x + 28, 54, th.fg_faint,
		fmt.tprintf("%d draft%s", len(app.drafts), len(app.drafts) == 1 ? "" : "s"))
	if len(app.drafts) == 0 {
		ui.text_font(list, f.ui, 14, x + 28, 110, th.fg_dim, "No drafts.")
		return
	}
	y := f32(88)
	for row, i in app.drafts {
		if y + 84 > h - 20 do break
		card := ui.rect(x + 24, y, min(f32(760), w - 48), 76)
		ui.panel(list, card, i == 0 ? th.bg_raised : th.bg_panel, 7, th.border_soft, 1)
		title := len(row.subject) > 0 ? row.subject : "(no subject)"
		ui.text_elided(list, f.ui, 13.5, card.x + 14, card.y + 12, card.w - 210, th.fg, title)
		snippet := strings.trim_space(row.body_text)
		if len(snippet) > 220 do snippet = snippet[:220]
		ui.text_elided(list, f.ui, 11.5, card.x + 14, card.y + 34, card.w - 210, th.fg_dim, snippet)
		ui.text_font(list, f.mono, 9.5, card.x + 14, card.y + 55, th.fg_faint,
			fmt.tprintf("%s · %s", row.created_by, format_mail_time(row.updated_at)))
		if ui.button(list, ui.zstr(fmt.tprintf("##draft-open-%d", i)),
			ui.rect(card.x + card.w - 152, card.y + 24, 70, 28), "Open", f.ui, 11,
			th.fg, th.bg_panel, th.bg_hover, th.bg_active, 5, th.border_soft) {
			open_draft(app, row.id)
			return
		}
		if ui.button(list, ui.zstr(fmt.tprintf("##draft-delete-%d", i)),
			ui.rect(card.x + card.w - 76, card.y + 24, 64, 28), "Delete", f.ui, 11,
			th.red, th.bg_panel, th.bg_hover, th.bg_active, 5, th.border_soft) {
			delete_draft(app, row.id)
			return
		}
		y += 84
	}
}

draw_activity :: proc(app: ^Mimail_App, list: ^ui.ImDrawList) {
	th := app.th
	f := app.f
	x := RAIL_W
	w := app.width - x
	h := app.height
	ui.panel(list, ui.rect(x, 0, w, h), th.bg, 0)
	ui.text_font(list, f.ui, 24, x + 28, 20, th.fg, "Activity")

	undo_id: i64 = 0
	retry_id: i64 = 0
	y := f32(92)
	if len(app.outbox) > 0 {
		ui.text_font(list, f.mono, 10, x + 28, y, th.fg_faint, "OUTBOX")
		y += 20
		for row, i in app.outbox {
			if y + 50 > h - 16 do break
			item := ui.rect(x + 20, y, w - 40, 46)
			ui.panel(list, item, th.bg_panel, 6, th.border_soft, 1)
			col := row.status == "sent" ? th.green : (row.status == "failed" ? th.red : th.yellow)
			ui.text_font(list, f.mono, 10, item.x + 12, item.y + 8, col, row.status)
			ui.text_elided(list, f.ui, 12, item.x + 92, item.y + 7, item.w - 300, th.fg, row.subject)
			ui.text_elided(list, f.mono, 9.5, item.x + 12, item.y + 26, item.w - 300, th.fg_faint,
				len(row.last_error) > 0 ? row.last_error : fmt.tprintf("%s · attempts %d", row.identity_address, row.attempts))
			if row.status != "sent" {
				if ui.button(list, ui.zstr(fmt.tprintf("##outbox-retry-%d", i)),
					ui.rect(item.x + item.w - 78, item.y + 10, 64, 24), "Retry", f.ui, 10,
					th.fg, th.bg_raised, th.bg_hover, th.bg_active, 4, th.border_soft) {
					retry_id = row.id
				}
			}
			y += 54
		}
		if len(app.outbox_note) > 0 {
			ui.text_elided(list, f.ui, 10.5, x + 28, y, w - 56, th.fg_dim, app.outbox_note)
			y += 20
		}
		y += 12
	}

	if len(app.events) == 0 {
		if len(app.outbox) == 0 do ui.text_font(list, f.ui, 14, x + 28, 110, th.fg_dim, "No agent activity yet.")
	} else {
		ui.text_font(list, f.mono, 10, x + 28, y, th.fg_faint, "AGENT")
		y += 20
		for ev, i in app.events {
			row := ui.rect(x + 20, y, w - 40, 62)
			ui.panel(list, row, i == 0 ? th.bg_raised : th.bg_panel, 7, th.border_soft, 1)
			kind_col := ev.kind == "code_run" ? th.cyan : th.fg_dim
			ui.text_font(list, f.mono, 11, row.x + 14, row.y + 12, kind_col, ev.kind)
			ui.text_font(list, f.ui, 12, row.x + 110, row.y + 11, th.fg,
				len(ev.rule_id) > 0 ? ev.rule_id : (len(ev.tool) > 0 ? ev.tool : "agent"))
			ui.text_font(list, f.ui, TINY_PX, row.x + row.w - 74, row.y + 13, th.fg_faint, format_mail_time(ev.at))
			ui.text_elided(list, f.mono, 10.5, row.x + 14, row.y + 32, row.w - 110, th.fg_faint, ev.result_json)
			ui.text_font(list, f.ui, TINY_PX, row.x + 14, row.y + 46, th.fg_faint,
				fmt.tprintf("%s · %s", ev.trigger, ev.run_id))

			if len(ev.undo_token) > 0 {
				undo_rect := ui.rect(row.x + row.w - 80, row.y + 30, 66, 22)
				if ui.button(list, ui.zstr(fmt.tprintf("##undo-%d", i)), undo_rect, "Undo", f.ui, 10.5,
					th.fg, th.bg_raised, th.bg_hover, th.bg_active, 5, th.border_soft) {
					undo_id = ev.id
				}
			}
			y += 70
		}
	}

	if retry_id > 0 {
		result, err := send.Attempt(&app.db, retry_id, send.Default_Adapter)
		delete(result.provider_id)
		delete(result.error)
		delete(app.outbox_note)
		if len(err) > 0 {
			app.outbox_note = err
		} else {
			app.outbox_note = strings.clone("Retry finished.")
		}
		load_outbox(app)
	}
	if undo_id > 0 {
		if err := rules.undo_agent_event(&app.db, undo_id); len(err) > 0 {
			fmt.eprintln("mimail undo:", err)
			delete(err)
		}
		load_messages(app)
		load_events(app)
	}
}

quick_input :: proc(id: string, buf: []u8, x, y, w: f32) {
	ui.mi_set_cursor_screen(x, y)
	ui.igSetNextItemWidth(w)
	ui.igInputText(ui.zstr(id), &buf[0], uint(len(buf)), ui.ImGuiInputTextFlags(0), nil, nil)
}

quick_cycle :: proc(
	list: ^ui.ImDrawList,
	id: string,
	x, y, w: f32,
	values: []string,
	index: ^int,
	font: ^ui.ImFont,
	th: ui.Theme,
) {
	r := ui.rect(x, y, w, 26)
	if ui.button(list, ui.zstr(id), r, values[index^], font, 11.5,
		th.fg, th.bg_raised, th.bg_hover, th.bg_active, 5, th.border_soft) {
		index^ = (index^ + 1) % len(values)
	}
}

quick_toggle :: proc(
	list: ^ui.ImDrawList,
	id: string,
	x, y: f32,
	value: ^bool,
	label: string,
	font: ^ui.ImFont,
	th: ui.Theme,
) {
	r := ui.rect(x, y, 100, 26)
	col := value^ ? th.green : th.fg_faint
	if ui.button(list, ui.zstr(id), r, fmt.tprintf("%s: %s", label, value^ ? "on" : "off"), font, 10.5,
		col, th.bg_raised, th.bg_hover, th.bg_active, 5, th.border_soft) {
		value^ = !value^
	}
}

draw_quick_editor :: proc(app: ^Mimail_App, list: ^ui.ImDrawList) {
	q := &app.quick
	if !q.open do return
	th := app.th
	f := app.f
	x0 := RAIL_W
	w := app.width - x0
	cond_count := len(q.conditions)
	card_h := max(f32(420), 300 + f32(cond_count) * 38)
	card := ui.rect(x0 + (w - 600) * 0.5, 50, 600, card_h)
	ui.panel(list, card, th.bg_panel, 10, th.border, 1)
	ui.text_font(list, f.ui, 18, card.x + 20, card.y + 16, th.fg, "New quick rule")
	ui.text_font(list, f.ui, 11, card.x + 20, card.y + 40, th.fg_faint,
		"Compiles to a stored psychoscript rule on save.")

	row_x := card.x + 140
	row_w := card.w - 160
	y := card.y + 66
	ui.text_font(list, f.ui, 12, card.x + 20, y + 5, th.fg_dim, "Name")
	quick_input("##qr-name", q.name[:], row_x, y, row_w)
	y += 40

	match_label := q.match_all ? "Match: all" : "Match: any"
	if ui.button(list, ui.zstr("##qr-match"), ui.rect(card.x + 20, y, 110, 26), match_label, f.ui, 11,
		th.fg, th.bg_raised, th.bg_hover, th.bg_active, 5, th.border_soft) {
		q.match_all = !q.match_all
	}
	if ui.button(list, ui.zstr("##qr-add-condition"), ui.rect(card.x + 140, y, 140, 26), "Add condition", f.ui, 11,
		th.fg, th.bg_raised, th.bg_hover, th.bg_active, 5, th.border_soft) {
		if len(q.conditions) < 6 do append(&q.conditions, quick_condition_default())
	}
	ui.text_font(list, f.ui, TINY_PX, card.x + 294, y + 7, th.fg_faint,
		fmt.tprintf("%d condition%s", len(q.conditions), len(q.conditions) == 1 ? "" : "s"))
	y += 38

	remove_index := -1
	for &c, i in q.conditions {
		field_w := f32(140)
		op_w := f32(120)
		value_w := card.w - 20 - 20 - field_w - 6 - op_w - 6 - 36
		quick_cycle(list, fmt.tprintf("##qr-field-%d", i), card.x + 20, y, field_w, QUICK_FIELDS[:], &c.field_index, f.ui, th)
		quick_cycle(list, fmt.tprintf("##qr-op-%d", i), card.x + 20 + field_w + 6, y, op_w, QUICK_OPS[:], &c.op_index, f.ui, th)
		quick_input(fmt.tprintf("##qr-value-%d", i), c.value[:], card.x + 20 + field_w + 6 + op_w + 6, y, value_w)
		if ui.button(list, ui.zstr(fmt.tprintf("##qr-remove-%d", i)), ui.rect(card.x + card.w - 50, y, 30, 26), "x", f.ui, 11,
			th.red, th.bg_raised, th.bg_hover, th.bg_active, 5, th.border_soft) {
			remove_index = i
		}
		y += 38
	}
	if remove_index >= 0 {
		ordered_remove(&q.conditions, remove_index)
	}

	ui.text_font(list, f.ui, 12, card.x + 20, y + 5, th.fg_dim, "Priority")
	quick_cycle(list, "##qr-priority", card.x + 140, y, 150, QUICK_PRIORITIES[:], &q.priority_index, f.ui, th)
	y += 40
	ui.text_font(list, f.ui, 12, card.x + 20, y + 5, th.fg_dim, "Labels")
	quick_input("##qr-labels", q.labels[:], card.x + 140, y, card.w - 160)
	y += 42
	quick_toggle(list, "##qr-archive", card.x + 20, y, &q.archive, "Archive", f.ui, th)
	quick_toggle(list, "##qr-notify", card.x + 130, y, &q.notify, "Notify", f.ui, th)
	y += 44

	if len(q.test_summary) > 0 {
		ui.text_font(list, f.ui, 11, card.x + 20, y, th.fg_dim, q.test_summary)
		y += 20
	}
	if len(q.error) > 0 {
		ui.text_font(list, f.ui, 11, card.x + 20, y, th.red, q.error)
		y += 20
	}

	btn_y := card.y + card.h - 44
	if ui.button(list, ui.zstr("##qr-test"), ui.rect(card.x + 20, btn_y, 90, 30), "Test", f.ui, 12,
		th.fg, th.bg_hover, th.bg_active, th.bg_active, 6, th.border_soft) {
		quick_editor_test(app)
	}
	if ui.button(list, ui.zstr("##qr-save"), ui.rect(card.x + 120, btn_y, 150, 30), "Save & Enable", f.ui, 12,
		th.bg, th.accent, th.accent_hi, th.accent_hi, 6) {
		quick_editor_save(app)
	}
	if ui.button(list, ui.zstr("##qr-cancel"), ui.rect(card.x + 280, btn_y, 90, 30), "Cancel", f.ui, 12,
		th.fg_dim, th.bg_panel, th.bg_hover, th.bg_active, 6, th.border_soft) {
		q.open = false
	}
}

draw_rules :: proc(app: ^Mimail_App, list: ^ui.ImDrawList) {
	th := app.th
	f := app.f
	x := RAIL_W
	w := app.width - x
	h := app.height
	ui.panel(list, ui.rect(x, 0, w, h), th.bg, 0)

	ui.text_font(list, f.ui, 24, x + 28, 20, th.fg, "Rules")
	if ui.button(list, ui.zstr("##new-quick-rule"), ui.rect(x + w - 160, 20, 140, 28), "New quick rule", f.ui, 11.5,
		th.fg, th.bg_raised, th.bg_hover, th.bg_active, 6, th.border_soft) {
		app.rule_history_open = false
		quick_editor_reset(&app.quick)
	}

	if len(app.rules) == 0 {
		ui.text_font(list, f.ui, 14, x + 28, 110, th.fg_dim, "No rules yet.")
		draw_quick_editor(app, list)
		return
	}

	list_w := min(f32(520), w * 0.48)
	row_x := x + 20
	row_w := list_w - 40
	y := f32(94)
	for rule, i in app.rules {
		row := ui.rect(row_x, y, row_w, 78)
		hit_w := row_w - 96
		if ui.hit(ui.zstr(fmt.tprintf("##rule-%d", i)), ui.rect(row.x, row.y, hit_w, row.h)) {
			if app.rule_selected != i {
				app.rule_selected = i
				app.rule_history_open = false
			}
		}
		if app.rule_selected == i {
			ui.panel(list, row, th.bg_raised, 7, th.border_soft, 1)
		} else if ui.mi_hit_hovered() {
			ui.panel(list, row, th.bg_hover, 7)
		}

		name_col := rule.enabled ? th.fg : th.fg_faint
		ui.text_font(list, f.ui, 14, row.x + 14, row.y + 12, name_col, rule.name)
		auth_col := rule.authority == "hard" ? th.yellow : (rule.authority == "hint" ? th.accent : th.cyan)
		aw, _ := ui.measure(f.ui, 10, rule.authority)
		ui.pill(list, row.x + row.w - aw - 78, row.y + 12, 18, rule.authority, f.ui, 10,
			auth_col, ui.alpha(auth_col, 0.12), ui.alpha(auth_col, 0.28))
		ui.text_font(list, f.ui, TINY_PX, row.x + row.w - 54, row.y + 17,
			rule.enabled ? th.green : th.fg_faint, rule.enabled ? "on" : "off")
		ui.text_elided(list, f.mono, 10.5, row.x + 14, row.y + 38, row.w - 100, th.fg_dim, source_excerpt(rule_source_text(rule)))
		ui.text_font(list, f.ui, TINY_PX, row.x + 14, row.y + 58, th.fg_faint,
			fmt.tprintf("%s · v%d · %s · runs %d · hits %d · err %d",
				rule.author, rule.version, rule.trigger, rule.runs, rule.matches, rule.errors))

		toggle := ui.rect(row.x + row.w - 82, row.y + 36, 68, 24)
		if ui.button(list, ui.zstr(fmt.tprintf("##rule-toggle-%d", i)), toggle,
			rule.enabled ? "Disable" : "Enable", f.ui, 10.5,
			th.fg, th.bg_hover, th.bg_active, th.bg_active, 5, th.border_soft) {
			if err := store.store_set_rule_enabled(&app.db, rule.id, !rule.enabled); len(err) > 0 {
				fmt.eprintln("mimail rule:", err)
				delete(err)
			} else {
				load_rules(app)
			}
		}
		y += 86
	}

	// Detail pane.
	dx := x + list_w + 16
	dw := app.width - dx - 24
	ui.vrule(list, x + list_w + 4, 24, h - 24, th.border_soft)
	if app.rule_selected < 0 || app.rule_selected >= len(app.rules) do return
	rule := &app.rules[app.rule_selected]
	ui.text_font(list, f.ui, 18, dx, 28, th.fg, rule.name)
	ui.text_font(list, f.ui, SMALL_PX, dx, 58, th.fg_faint,
		fmt.tprintf("%s · %s · %s", rule.engine, rule.authority, rule.trigger))
	history_rect := ui.rect(dx + dw - 196, 24, 92, 26)
	if ui.button(list, ui.zstr(fmt.tprintf("##rule-history-%d", app.rule_selected)), history_rect, "History", f.ui, 11.5,
		th.fg, th.bg_raised, th.bg_hover, th.bg_active, 5, th.border_soft) {
		app.quick.open = false
		app.rule_history_open = true
		load_rule_history(app)
	}
	test_rect := ui.rect(dx + dw - 96, 24, 92, 26)
	if ui.button(list, ui.zstr(fmt.tprintf("##rule-test-%d", app.rule_selected)), test_rect, "Test", f.ui, 11.5,
		th.fg, th.bg_raised, th.bg_hover, th.bg_active, 5, th.border_soft) {
		report, terr := rules.test_rule(&app.db, app.account_id, rule^, 20)
		if len(terr) > 0 {
			fmt.eprintln("mimail rule test:", terr)
			delete(terr)
		} else {
			fmt.printf("mimail rule test: %s\n", report.summary)
			if len(report.first_error) > 0 do fmt.eprintln("mimail rule test error:", report.first_error)
		}
		rules.test_report_destroy(&report)
		load_rules(app)
	}
	if len(rule.test_summary) > 0 {
		ui.text_font(list, f.ui, SMALL_PX, dx, 80, th.fg_dim, rule.test_summary)
	}
	if len(rule.last_run_error) > 0 {
		ui.text_font(list, f.ui, TINY_PX, dx, 96, th.red, rule.last_run_error)
	}
	ui.rule(list, dx, dx + dw, 104, th.border_soft)

	lines := strings.split(rule_source_text(rule^), "\n")
	defer delete(lines)
	cy := f32(116)
	for line, i in lines {
		if i >= 18 do break
		ui.text_font(list, f.mono, 11, dx, cy, th.fg_dim, line)
		cy += 15
	}
	draw_quick_editor(app, list)
}

ask_agent :: proc(app: ^Mimail_App, prompt: string, keep_message_context := true) {
	delete(app.agent_rule_id)
	delete(app.agent_rule_name)
	delete(app.agent_rule_source)
	app.agent_rule_id = ""
	app.agent_rule_name = ""
	app.agent_rule_source = ""
	if app.view == .Rules && app.rule_selected >= 0 && app.rule_selected < len(app.rules) {
		rule := &app.rules[app.rule_selected]
		app.agent_rule_id = strings.clone(rule.id)
		app.agent_rule_name = strings.clone(rule.name)
		app.agent_rule_source = strings.clone(rule_source_text(rule^))
	}
	app.view = .Agent
	app.agent_input_focus = true
	app.agent_context_enabled = keep_message_context
	if len(prompt) > 0 do quick_buf_set(app.agent_input[:], prompt)
}

agent_context_json :: proc(app: ^Mimail_App) -> string {
	account_id := app.account_id
	if app.unified && app.selected >= 0 && app.selected < len(app.messages) do account_id = app.messages[app.selected].account_id
	obj := make(json.Object)
	obj_set_json(&obj, "account_id", json.Integer(account_id))
	if len(app.agent_rule_id) > 0 {
		obj_set_json(&obj, "rule_id", json.String(strings.clone(app.agent_rule_id)))
		obj_set_json(&obj, "rule_name", json.String(strings.clone(app.agent_rule_name)))
		obj_set_json(&obj, "rule_source", json.String(strings.clone(app.agent_rule_source)))
	}
	if app.agent_context_enabled && app.selected >= 0 && app.selected < len(app.messages) {
		msg := &app.messages[app.selected]
		if msg.id > 0 {
			obj_set_json(&obj, "message_id", json.String(fmt.aprintf("%d", msg.id)))
			obj_set_json(&obj, "thread_id", json.String(fmt.aprintf("%d", msg.thread_id)))
			obj_set_json(&obj, "subject", json.String(strings.clone(msg.subject)))
			obj_set_json(&obj, "sender", json.String(strings.clone(msg.sender)))
			obj_set_json(&obj, "priority", json.String(strings.clone(msg.priority)))
			atts, aerr := store.store_list_attachments(&app.db, msg.id)
			if len(aerr) == 0 && len(atts) > 0 {
				arr := make(json.Array, 0, len(atts))
				for att in atts {
					item := make(json.Object)
					obj_set_json(&item, "filename", json.String(strings.clone(att.filename)))
					obj_set_json(&item, "mime", json.String(strings.clone(att.mime)))
					obj_set_json(&item, "size_bytes", json.Integer(att.size_bytes))
					obj_set_json(&item, "is_inline", json.Boolean(att.is_inline))
					append(&arr, item)
				}
				obj_set_json(&obj, "attachments", arr)
			}
			store.attachment_rows_destroy(&atts)
			if len(aerr) > 0 do delete(aerr)
			if app.agent_thread_context_enabled && msg.thread_id > 0 {
				details, derr := store.store_thread_messages(&app.db, msg.thread_id)
				if len(derr) == 0 {
					arr := make(json.Array, 0, min(len(details), 12))
					for detail, i in details {
						if i >= 12 do break
						item := make(json.Object)
						obj_set_json(&item, "id", json.Integer(detail.id))
						obj_set_json(&item, "subject", json.String(strings.clone(detail.subject)))
						obj_set_json(&item, "from", json.String(strings.clone(detail.from_json)))
						obj_set_json(&item, "received_at", json.Integer(detail.received_at))
						body := detail.body_text
						if len(body) > 4000 do body = body[:4000]
						obj_set_json(&item, "body_text", json.String(strings.clone(body)))
						append(&arr, item)
					}
					obj_set_json(&obj, "thread_message_count", json.Integer(len(details)))
					obj_set_json(&obj, "thread_messages", arr)
					store.message_details_destroy(details)
				} else {
					delete(derr)
				}
			}
		}
	}
	data, err := json.marshal(obj)
	json.destroy_value(obj)
	if err != nil do return strings.clone("{}")
	defer delete(data)
	return strings.clone(string(data))
}

draft_id_from_object :: proc(root: json.Object) -> i64 {
	if v, ok := root["draftId"]; ok {
		#partial switch x in v {
		case json.Integer: return i64(x)
		case json.Float: return i64(x)
		case json.String:
			if n, pok := strconv.parse_i64(string(x)); pok do return n
		}
	}
	if value, ok := root["value"].(json.Object); ok {
		if id := draft_id_from_object(value); id > 0 do return id
	}
	status, _ := root["status"].(json.String)
	if strings.equal_fold(string(status), "draft") {
		#partial switch v in root["id"] {
		case json.Integer: return i64(v)
		case json.Float: return i64(v)
		case json.String:
			if n, pok := strconv.parse_i64(string(v)); pok do return n
		}
	}
	return 0
}

extract_draft_id :: proc(body: string) -> i64 {
	value, err := json.parse_string(body)
	if err != nil do return 0
	defer json.destroy_value(value)
	root, ok := value.(json.Object)
	if !ok do return 0
	return draft_id_from_object(root)
}

extract_draft_id_from_calls :: proc(calls_json: string) -> i64 {
	if len(calls_json) == 0 do return 0
	value, err := json.parse_string(calls_json)
	if err != nil do return 0
	defer json.destroy_value(value)
	calls, ok := value.(json.Array)
	if !ok do return 0
	found: i64 = 0
	for call_value in calls {
		call, cok := call_value.(json.Object)
		if !cok do continue
		name, _ := call["name"].(json.String)
		method := string(name)
		if method != "mail.createDraft" && method != "mail.draftReply" do continue
		if result_val, rok := call["result"].(json.String); rok {
			if id := extract_draft_id(string(result_val)); id > 0 do found = id
		}
	}
	return found
}

load_agent_draft :: proc(app: ^Mimail_App) {
	if app.agent_draft_id <= 0 do return
	row, found, err := store.store_get_draft(&app.db, app.agent_draft_id)
	if len(err) > 0 {
		delete(app.draft_note)
		app.draft_note = err
		return
	}
	if !found {
		app.agent_draft_id = 0
		app.draft_editor_open = false
		delete(app.agent_note)
		app.agent_note = strings.clone("Draft no longer exists.")
		return
	}
	defer store.draft_row_destroy(&row)
	delete(app.draft_subject)
	delete(app.draft_created_by)
	app.draft_subject = strings.clone(row.subject)
	app.draft_created_by = strings.clone(row.created_by)
	quick_buf_set(app.draft_subject_buf[:], row.subject)
	app.draft_body = {}
	quick_buf_set(app.draft_body[:], row.body_text)
}

open_draft :: proc(app: ^Mimail_App, id: i64) {
	if id <= 0 do return
	app.agent_draft_id = id
	load_agent_draft(app)
	if app.agent_draft_id == id {
		load_identities(app)
		// Opening a draft starts with no sender chosen.
		app.draft_identity_id = 0
		app.draft_editor_open = true
	}
}

delete_draft :: proc(app: ^Mimail_App, id: i64) {
	if id <= 0 do return
	if err := store.store_delete_draft(&app.db, id); len(err) > 0 {
		delete(app.agent_note)
		app.agent_note = err
		return
	}
	if app.agent_draft_id == id {
		app.agent_draft_id = 0
		app.draft_editor_open = false
		compose_reset(app)
	}
	delete(app.agent_note)
	app.agent_note = strings.clone("Draft deleted.")
	load_drafts(app)
}

load_agent_session :: proc(app: ^Mimail_App) {
	if !app.agent_harness_ready do return
	items := harness.harness_history(&app.agent_harness)
	turnview.view_clear_messages(&app.agent_view)
	turnview.view_load_history(&app.agent_view, items, app.agent_session_path)
	harness.harness_free_items(items)
	ctx := harness.harness_context(&app.agent_harness)
	app.agent_view.context_tokens = ctx.tokens
	app.agent_view.context_limit = ctx.limit
	app.agent_view.context_measured = ctx.measured
	app.agent_view.message_count = len(app.agent_view.messages)
	delete(app.agent_view.session_path)
	app.agent_view.session_path = strings.clone(app.agent_session_path)
	delete(app.agent_view.model)
	app.agent_view.model = harness.harness_model(&app.agent_harness)
	app.agent_view.follow = true
	agent_result_clear(&app.agent_result)
	agent_sources_clear(&app.agent_sources)
}

ensure_agent_session :: proc(app: ^Mimail_App) {
	if app.agent_harness_ready && len(app.agent_session_path) > 0 do return
	if len(app.agent_session_path) == 0 {
		if latest, found, err := agent.session_latest(); len(err) > 0 {
			delete(app.agent_note)
			app.agent_note = err
			return
		} else if found {
			delete(app.agent_session_path)
			delete(app.agent_session_title)
			// session_latest returns owned strings; move the path into app and let
			// the title derive from the name sidecar or first user message.
			app.agent_session_path = latest.path
			app.agent_session_title = agent.session_title(latest.path)
			delete(latest.name)
		} else {
			info, nerr := agent.session_new()
			if len(nerr) > 0 {
				delete(app.agent_note)
				app.agent_note = nerr
				return
			}
			app.agent_session_path = info.path
			app.agent_session_title = info.name
		}
	}
	_ = agent_harness_start(app)
}

// new_agent_session starts a brand-new conversation in a new session file. The
// current session is left on disk as-is; `/new` is the command that archives.
new_agent_session :: proc(app: ^Mimail_App) {
	agent_harness_stop(app)
	turnview.view_clear_messages(&app.agent_view)
	agent_result_clear(&app.agent_result)
	agent_sources_clear(&app.agent_sources)
	info, nerr := agent.session_new()
	if len(nerr) > 0 {
		delete(app.agent_note)
		app.agent_note = nerr
		// Fall back to whatever session is already loaded so the agent stays
		// usable even when the new file could not be created.
		ensure_agent_session(app)
		return
	}
	delete(app.agent_session_path)
	delete(app.agent_session_title)
	app.agent_session_path = info.path
	app.agent_session_title = ""
	delete(info.name)
	app.agent_new_pending = false
	app.agent_draft_id = 0
	app.agent_tokens_used = 0
	app.draft_editor_open = false
	for path in app.agent_attachments do delete(path)
	clear(&app.agent_attachments)
	delete(app.agent_note)
	app.agent_note = ""
	if !agent_harness_start(app) {
		if len(app.agent_note) == 0 {
			app.agent_note = strings.clone("Agent session is not ready.")
		}
	}
}

// agent_after_new_command finishes a `/new` or `/close` harness command: the
// harness has archived and retired the session file, so this session starts
// over from an empty conversation. The session path stays the same, exactly
// as it does in the CLI and MiAgent.
agent_after_new_command :: proc(app: ^Mimail_App) {
	app.agent_new_pending = false
	if len(app.agent_session_path) == 0 do return
	// The command can fail before archiving (no model to name the archive, or
	// nothing to archive). In that case the session file is still there with
	// its content and nothing about the session should change.
	if st, stat_err := os.stat(app.agent_session_path, context.temp_allocator); stat_err == nil && st.size > 0 {
		return
	}
	delete(app.agent_session_title)
	app.agent_session_title = ""
	// Drop the remembered title so the next prompt names the new conversation.
	if nerr := agent.session_set_name(app.agent_session_path, ""); len(nerr) > 0 {
		delete(nerr)
	}
	app.agent_draft_id = 0
	app.agent_tokens_used = 0
	agent_result_clear(&app.agent_result)
	agent_sources_clear(&app.agent_sources)
}

export_agent_session :: proc(app: ^Mimail_App) {
	if len(app.agent_session_path) == 0 do return
	body, err := agent.session_export_markdown(app.agent_session_path,
		len(app.agent_session_title) > 0 ? app.agent_session_title : "MiMail agent session")
	if len(err) > 0 {
		delete(app.agent_note)
		app.agent_note = err
		return
	}
	defer delete(body)
	dir := fmt.aprintf("%s/exports", app.data_dir)
	defer delete(dir)
	if derr := os.make_directory_all(dir); derr != nil && !os.exists(dir) {
		delete(app.agent_note)
		app.agent_note = fmt.aprintf("Export: %v", derr)
		return
	}
	name := len(app.agent_session_title) > 0 ? app.agent_session_title : "session"
	path := fmt.aprintf("%s/%s.md", dir, name)
	defer delete(path)
	if werr := os.write_entire_file(path, body); werr != nil {
		delete(app.agent_note)
		app.agent_note = fmt.aprintf("Export: %v", werr)
		return
	}
	delete(app.agent_note)
	app.agent_note = fmt.aprintf("Exported to %s", path)
}

// handle_agent_command runs the slash commands MiMail adds on top of the
// harness ones. Everything else that starts with "/" is forwarded to the
// harness, so /new, /close, /sessions, /load, /compact, /shake, /desc,
// /context, /models, and /help behave the same as in the CLI and MiAgent.
handle_agent_command :: proc(app: ^Mimail_App, prompt: string) -> bool {
	if !strings.has_prefix(prompt, "/") do return false
	command := strings.trim_space(prompt)
	if command == "/export" {
		export_agent_session(app)
		return true
	}
	return false
}

submit_agent :: proc(app: ^Mimail_App) {
	prompt := strings.trim_space(quick_buf_string(app.agent_input[:]))
	if len(prompt) == 0 || !app.store_ready || app.agent_running do return
	if handle_agent_command(app, prompt) {
		app.agent_input = {}
		app.agent_input_focus = true
		return
	}
	if app.agent_token_budget > 0 && app.agent_tokens_used >= app.agent_token_budget {
		delete(app.agent_note)
		app.agent_note = strings.clone("Token budget exhausted.")
		return
	}
	ensure_agent_session(app)
	if !app.agent_harness_ready {
		if len(app.agent_note) == 0 {
			app.agent_note = strings.clone("Agent session is not ready.")
		}
		return
	}
	is_command := strings.has_prefix(prompt, "/")
	command_fields := strings.fields(prompt, context.temp_allocator)
	command_name := ""
	if is_command && len(command_fields) > 0 do command_name = command_fields[0][1:]
	// /new and /close archive the session in the harness; the app resets its
	// per-session state once the command has finished.
	app.agent_new_pending = command_name == "new" || command_name == "close"

	agent_result_clear(&app.agent_result)
	agent_sources_clear(&app.agent_sources)
	app.agent_draft_id = 0
	delete(app.draft_subject)
	app.draft_subject = ""
	if !is_command && (len(app.agent_session_title) == 0 || strings.has_prefix(app.agent_session_title, "session-")) {
		title := strings.trim_space(prompt)
		if len(title) > 56 do title = title[:56]
		delete(app.agent_session_title)
		app.agent_session_title = strings.clone(title)
		if len(app.agent_session_path) > 0 {
			if nerr := agent.session_set_name(app.agent_session_path, app.agent_session_title); len(nerr) > 0 {
				delete(app.agent_note)
				app.agent_note = nerr
			}
		}
	}
	tool_account_id := app.account_id
	if app.unified && app.selected >= 0 && app.selected < len(app.messages) do tool_account_id = app.messages[app.selected].account_id
	agent.mail_tool_state_set_store(&app.agent_tool_state, &app.db, tool_account_id)
	agent.mail_tool_state_clear(&app.agent_tool_state)
	ctx_json := agent_context_json(app)
	defer delete(ctx_json)
	if !harness.harness_submit_context_files(&app.agent_harness, prompt, ctx_json, app.agent_attachments[:]) {
		delete(app.agent_note)
		app.agent_note = strings.clone("Could not queue the agent turn.")
		return
	}
	app.agent_view.follow = true
	app.agent_running = true
	app.agent_started_at = glfw.GetTime()
	app.agent_input = {}
	for path in app.agent_attachments do delete(path)
	clear(&app.agent_attachments)
}

load_agent_sessions :: proc(app: ^Mimail_App) {
	if len(app.session_choices) > 0 do agent.session_rows_destroy(&app.session_choices)
	rows, err := agent.session_list()
	if len(err) > 0 {
		delete(app.agent_note)
		app.agent_note = err
		return
	}
	app.session_choices = rows
}

draw_session_picker :: proc(app: ^Mimail_App, list: ^ui.ImDrawList) {
	if !app.session_picker_open do return
	x := RAIL_W
	w := app.width - x
	card_h := min(f32(80 + len(app.session_choices) * 54), app.height - 170)
	card := ui.rect(x + 16, 80, min(f32(420), w - 32), card_h)
	items := make([]ui.Session_Picker_Item, len(app.session_choices))
	defer {
		for item in items do delete(item.title)
		delete(items)
	}
	for row, i in app.session_choices {
		items[i] = ui.Session_Picker_Item{
			path = row.path,
			name = row.name,
			title = agent.session_title(row.path),
			busy = app.agent_running && row.path == app.agent_session_path,
		}
	}
	result := ui.session_picker_draw(list, ui.Session_Picker_Options{
		id = "mimail-sessions",
		rect = card,
		items = items,
		selected_path = app.agent_session_path,
		title = "Agent sessions",
		fonts = app.f,
		theme = app.th,
	})
	if result.closed {
		app.session_picker_open = false
		return
	}
	if result.selected >= 0 && result.selected < len(app.session_choices) {
		selected_path := app.session_choices[result.selected].path
		title := agent.session_title(selected_path)
		agent_harness_stop(app)
		turnview.view_clear_messages(&app.agent_view)
		for path in app.agent_attachments do delete(path)
		clear(&app.agent_attachments)
		delete(app.agent_session_path)
		delete(app.agent_session_title)
		app.agent_session_path = strings.clone(selected_path)
		app.agent_session_title = title
		app.agent_tokens_used = 0
		agent_result_clear(&app.agent_result)
		agent_sources_clear(&app.agent_sources)
		_ = agent_harness_start(app)
		app.session_picker_open = false
	}
}

find_rule_index :: proc(app: ^Mimail_App, id: string) -> int {
	for rule, i in app.rules do if rule.id == id do return i
	return -1
}

draw_agent_sources :: proc(app: ^Mimail_App, list: ^ui.ImDrawList, x, y, w: f32) {
	if len(app.agent_sources) == 0 do return
	th := app.th
	f := app.f
	ui.text_font(list, f.mono, 9.5, x, y + 4, th.fg_faint, "SOURCES")
	cx := x + 62
	for src, i in app.agent_sources {
		label := src.subject
		lw, _ := ui.measure(f.ui, 10.5, label)
		chip_w := min(lw + 18, 230)
		if cx + chip_w > x + w - 4 do break
		chip := ui.rect(cx, y, chip_w, 24)
		hovered := false
		if ui.hit(ui.zstr(fmt.tprintf("##source-%d", i)), chip) {
			for msg, mi in app.messages {
				if msg.id == src.id {
					select_message(app, mi)
					app.view = .Mail
					break
				}
			}
		}
		hovered = ui.mi_hit_hovered()
		ui.panel(list, chip, hovered ? th.bg_hover : th.bg_raised, 5, th.border_soft, 1)
		ui.text_elided(list, f.ui, 10.5, chip.x + 8, chip.y + 6, chip.w - 14, th.fg_dim, label)
		if hovered do ui.tooltip(fmt.tprintf("#%d · %s", src.id, src.subject))
		cx += chip_w + 6
	}
}

draw_agent_result :: proc(app: ^Mimail_App, list: ^ui.ImDrawList, x, y, w: f32) {
	r := &app.agent_result
	if len(r.kind) == 0 do return
	th := app.th
	f := app.f
	card := ui.rect(x, y, w, 74)
	ui.panel(list, card, th.bg_raised, 7, ui.alpha(th.accent, 0.45), 1)
	title := r.kind == "rule" ? "RULE SAVED · DISABLED" : (r.kind == "policy" ? "MODEL POLICY SAVED" : "RULE TEST")
	col := r.kind == "test" ? th.cyan : th.accent
	ui.text_font(list, f.mono, 10, card.x + 12, card.y + 9, col, title)
	name := len(r.name) > 0 ? r.name : r.id
	ui.text_elided(list, f.ui, 12.5, card.x + 12, card.y + 26, card.w - 310, th.fg, name)
	if len(r.note) > 0 {
		ui.text_elided(list, f.ui, 10.5, card.x + 12, card.y + 47, card.w - 310, th.fg_faint, r.note)
	}
	bx := card.x + card.w - 286
	if r.kind != "test" {
		if ui.button(list, ui.zstr("##result-open"), ui.rect(bx, card.y + 22, 62, 26), "Open", f.ui, 10.5,
			th.fg, th.bg_panel, th.bg_hover, th.bg_active, 5, th.border_soft) {
			idx := find_rule_index(app, r.id)
			if idx >= 0 {
				app.rule_selected = idx
				app.view = .Rules
			}
		}
		bx += 68
	}
	if r.kind == "rule" {
		if ui.button(list, ui.zstr("##result-test"), ui.rect(bx, card.y + 22, 62, 26), "Test", f.ui, 10.5,
			th.fg, th.bg_panel, th.bg_hover, th.bg_active, 5, th.border_soft) {
			idx := find_rule_index(app, r.id)
			if idx >= 0 {
				report, err := rules.test_rule(&app.db, app.account_id, app.rules[idx], 20)
				if len(err) > 0 {
					delete(r.note)
					r.note = err
				} else {
					delete(r.note)
					r.note = strings.clone(report.summary)
					rules.test_report_destroy(&report)
				}
			}
		}
		bx += 68
		idx := find_rule_index(app, r.id)
		enabled := idx >= 0 && app.rules[idx].enabled
		if ui.button(list, ui.zstr("##result-enable"), ui.rect(bx, card.y + 22, 70, 26),
			enabled ? "Disable" : "Enable", f.ui, 10.5,
			th.bg, th.green, th.green, th.green, 5) {
			if err := store.store_set_rule_enabled(&app.db, r.id, !enabled); len(err) > 0 {
				fmt.eprintln("mimail rule enable:", err)
				delete(err)
			} else {
				load_rules(app)
				delete(r.note)
				r.note = strings.clone(enabled ? "Disabled." : "Enabled.")
			}
		}
		bx += 76
	}
	if ui.button(list, ui.zstr("##result-close"), ui.rect(card.x + card.w - 28, card.y + 8, 20, 20), "x", f.ui, 10,
		th.fg_faint, th.bg_panel, th.bg_hover, th.bg_active, 4, th.border_soft) {
		agent_result_clear(r)
	}
}

draw_agent_attachment_chips :: proc(app: ^Mimail_App, list: ^ui.ImDrawList, x, y, width: f32) {
	th := app.th
	f := app.f
	cx := x
	for path, i in app.agent_attachments {
		name := os.base(path)
		if len(name) == 0 do name = path
		w := min(f32(240), width)
		chip := ui.rect(cx, y, w, 24)
		ui.panel(list, chip, ui.mix(th.bg_raised, th.fg, 0.035), 5, th.border_soft, 1)
		ui.text_elided(list, f.ui, 11, chip.x + 8, chip.y + 6, chip.w - 34, th.fg_dim, name)
		if ui.button(list, ui.zstr(fmt.tprintf("##agent-attach-remove-%d", i)),
			ui.rect(chip.x + chip.w - 22, chip.y + 2, 20, 20), "x", f.ui, 9,
			th.fg_faint, th.bg_raised, th.bg_hover, th.bg_active, 3, th.border_soft) {
			delete(path)
			ordered_remove(&app.agent_attachments, i)
			return
		}
		cx += w + 6
		if cx + w > x + width do break
	}
}

draw_agent :: proc(app: ^Mimail_App, list: ^ui.ImDrawList) {
	th := app.th
	f := app.f
	x := RAIL_W
	w := app.width - x
	h := app.height
	ui.panel(list, ui.rect(x, 0, w, h), th.bg, 0)
	ctx_w := f32(300)
	chat_x := x + 16
	chat_w := app.width - ctx_w - chat_x - 16
	header_bottom := f32(100)

	// Full-height context sidebar on the right.
	ctx_rect := ui.rect(app.width - ctx_w, 0, ctx_w, h)
	ui.panel(list, ctx_rect, th.bg_panel, 0)
	ui.vrule(list, ctx_rect.x, 0, h, th.border_soft)
	ui.text_font(list, f.ui, TINY_PX, ctx_rect.x + 14, 12, th.fg_faint, "CONTEXT")
	if app.agent_context_enabled && app.selected >= 0 && app.selected < len(app.messages) {
		if ui.button(list, ui.zstr("##agent-drop-context"), ui.rect(ctx_rect.x + ctx_rect.w - 32, 8, 22, 20), "x", f.ui, 10,
			th.red, th.bg_raised, th.bg_hover, th.bg_active, 4, th.border_soft) {
			app.agent_context_enabled = false
		}
	}
	cy := f32(42)
	if app.agent_context_enabled && app.selected >= 0 && app.selected < len(app.messages) {
		msg := &app.messages[app.selected]
		ui.text_font(list, f.ui, 13, ctx_rect.x + 14, cy, th.fg, msg.sender)
		cy += 18
		ui.text_wrapped(list, f.ui, 12, ctx_rect.x + 14, cy, ctx_rect.w - 28, th.fg_dim, msg.subject)
		cy += 48
		ui.text_font(list, f.ui, 10, ctx_rect.x + 14, cy, th.fg_faint,
			fmt.tprintf("%s · %s", msg.priority, msg.time))
		if msg.thread_id > 0 {
			cy += 22
			if ui.button(list, ui.zstr("##agent-thread-context"), ui.rect(ctx_rect.x + 14, cy, 150, 22),
				"Thread", f.ui, 10.5, app.agent_thread_context_enabled ? th.accent : th.fg_faint,
				th.bg_raised, th.bg_hover, th.bg_active, 4, th.border_soft) {
				app.agent_thread_context_enabled = !app.agent_thread_context_enabled
			}
		}
	} else {
		ui.text_font(list, f.ui, 12, ctx_rect.x + 14, cy, th.fg_dim, "No message selected")
	}

	// Header: session name, session info, context size.
	title := len(app.agent_session_title) > 0 ? app.agent_session_title : "Agent"
	right := chat_x + chat_w
	if app.agent_running {
		elapsed := max(glfw.GetTime() - app.agent_started_at, 0)
		ui.text_font(list, f.ui, 11, right - 610, 25, th.yellow,
			fmt.tprintf("Agent is thinking… %.1fs", elapsed))
		if ui.button(list, ui.zstr("##agent-cancel"), ui.rect(right - 450, 18, 100, 26), "Cancel", f.ui, 11,
			th.fg, th.bg_raised, th.bg_hover, th.bg_active, 5, th.border_soft) {
			cancel_agent(app)
		}
	}

	title_w := app.agent_running ? chat_w - 140 : chat_w - 24
	title_rect := ui.rect(chat_x, 10, title_w, 28)
	if ui.hit(ui.zstr("##agent-title-hit"), title_rect) {
		app.agent_title_edit = true
		quick_buf_set(app.agent_title_buf[:], title)
	}
	ui.text_elided(list, f.ui, 19.5, chat_x, 14, title_w, th.fg, title)
	if app.agent_title_edit {
		quick_input("##agent-title", app.agent_title_buf[:], chat_x, 44, 240)
		if ui.button(list, ui.zstr("##agent-title-save"), ui.rect(chat_x + 250, 44, 54, 24), "Save", f.ui, 10.5,
			th.bg, th.accent, th.accent_hi, th.accent_hi, 4) {
			title_text := quick_buf_string(app.agent_title_buf[:])
			if info, err := agent.session_rename(app.agent_session_path, title_text); len(err) > 0 {
				delete(app.agent_note)
				app.agent_note = err
			} else {
				delete(app.agent_session_path)
				delete(app.agent_session_title)
				app.agent_session_path = info.path
				app.agent_session_title = info.name
				app.agent_title_edit = false
			}
		}
		if ui.button(list, ui.zstr("##agent-title-cancel"), ui.rect(chat_x + 310, 44, 60, 24), "Close", f.ui, 10.5,
			th.fg_dim, th.bg_panel, th.bg_hover, th.bg_active, 4, th.border_soft) {
			app.agent_title_edit = false
		}
	} else {
		session_name := len(app.agent_session_path) > 0 ? os.base(app.agent_session_path) : "No session"
		info := fmt.tprintf("%d items  ·  %d tools", app.agent_view.message_count, app.agent_view.tool_count)
		if title != session_name do info = fmt.tprintf("%s  ·  %s", session_name, info)
		// Session controls in the header, so switching and starting sessions do
		// not require a slash command (MiAgent has the tab strip for this).
		ui.text_elided(list, f.ui, 12.0, chat_x, 42, chat_w - 190, th.fg_faint, info)
		if ui.button(list, ui.zstr("##agent-new-session"), ui.rect(right - 168, 38, 60, 24), "New", f.ui, 11,
			th.fg_dim, th.bg_panel, th.bg_hover, th.bg_active, 5, th.border_soft) {
			new_agent_session(app)
		}
		if ui.mi_hit_hovered() do ui.tooltip("Start a new session (this one stays on disk; /new archives it)")
		if ui.button(list, ui.zstr("##agent-sessions"), ui.rect(right - 102, 38, 102, 24), "Sessions", f.ui, 11,
			th.fg_dim, th.bg_panel, th.bg_hover, th.bg_active, 5, th.border_soft) {
			load_agent_sessions(app)
			app.session_picker_open = true
		}
		ctx_text := "context  n/a"
		if app.agent_view.context_limit > 0 {
			ctx_text = fmt.tprintf("context  %s / %s tokens",
				turnview.format_count(app.agent_view.context_tokens),
				turnview.format_count(app.agent_view.context_limit))
		} else if app.agent_view.context_tokens > 0 {
			ctx_text = fmt.tprintf("context  ~%s tokens", turnview.format_count(app.agent_view.context_tokens))
		}
		ui.text_elided(list, f.ui, 11.5, chat_x, 62, chat_w - 24, th.fg_faint, ctx_text)
	}
	if len(app.agent_note) > 0 {
		ui.text_elided(list, f.ui, 10.5, chat_x, 80, chat_w - 24, th.fg_dim, app.agent_note)
	}
	ui.rule(list, chat_x, chat_x + chat_w, header_bottom, th.border_soft)

	attach_h := len(app.agent_attachments) > 0 ? f32(32) : 0
	composer_h := 118 + attach_h
	composer_y := h - composer_h - 16
	result_h := len(app.agent_result.kind) > 0 ? f32(82) : 0
	sources_h := len(app.agent_sources) > 0 ? f32(30) : 0
	sources_y := composer_y - sources_h
	result_card_y := sources_y - result_h
	draft_card_y := result_card_y - (app.agent_draft_id > 0 ? 78 : 0)
	clip_bottom := composer_y - 8
	if sources_h > 0 do clip_bottom = min(clip_bottom, sources_y - 8)
	if len(app.agent_result.kind) > 0 do clip_bottom = min(clip_bottom, result_card_y - 8)
	if app.agent_draft_id > 0 do clip_bottom = min(clip_bottom, draft_card_y - 8)
	links := make([dynamic]markdown.Md_Link_Rect, 0, 32)
	defer delete(links)
	image_rects := make([dynamic]markdown.Md_Image_Rect, 0, 8)
	defer delete(image_rects)
	image_ctx := markdown.Md_Image_Context{
		cache = &app.agent_image_cache,
		base_dir = app.data_dir,
		rects = &image_rects,
	}
	transcript_rect := ui.rect(chat_x, header_bottom + 8, chat_w, clip_bottom - (header_bottom + 8))
	hover_transcript := ui.rect_contains(transcript_rect, app.mouse.x, app.mouse.y)
	sel_interest := hover_transcript || app.agent_view.sel.dragging || ui.sel_has_selection(&app.agent_view.sel)
	ui.sel_begin_frame(&app.agent_view.sel)
	render_ctx := turnview.Render_Context{
		fonts = app.f,
		th = app.th,
		now = f32(glfw.GetTime()),
		active = app.agent_running,
		sel = sel_interest ? &app.agent_view.sel : nil,
		links = &links,
		images = &image_ctx,
		assistant_name = "MiAgent",
	}
	ui.mi_set_cursor_screen(chat_x, header_bottom + 8)
	if ui.igBeginChild_Str(ui.zstr("##agent-transcript"), ui.ivec2(chat_w, clip_bottom - (header_bottom + 8)), 0, 0) {
		child := ui.igGetWindowDrawList()
		origin := ui.mi_cursor_screen()
		scroll_y := ui.igGetScrollY()
		if app.agent_view.last_scroll_y > 0 && math.abs(scroll_y - app.agent_view.last_scroll_y) > 1.0 {
			app.agent_view.follow = false
		}
		y := origin.y
		for &msg, i in app.agent_view.messages {
			y += turnview.draw_message(child, &msg, i, origin.x, y, chat_w, &render_ctx)
		}
		ui.sel_draw_highlights(child, &app.agent_view.sel, th)
		ui.mi_set_cursor_screen(origin.x, y)
		ui.igDummy(ui.ivec2(1, 1))
		if app.agent_view.follow do ui.igSetScrollHereY(1.0)
		if !app.agent_view.follow && ui.igGetScrollY() >= ui.igGetScrollMaxY() - 1.0 {
			app.agent_view.follow = true
		}
		app.agent_view.last_scroll_y = ui.igGetScrollY()
		ui.igEndChild()
	}

	hovered_link := -1
	hovered_image := -1
	if !app.agent_image_viewer.open && hover_transcript {
		for link, i in links {
			if ui.rect_contains(link.rect, app.mouse.x, app.mouse.y) {
				hovered_link = i
				break
			}
		}
		for image, i in image_rects {
			if ui.rect_contains(image.rect, app.mouse.x, app.mouse.y) {
				hovered_image = i
				break
			}
		}
	}

	if !app.agent_image_viewer.open && ui.igIsMouseClicked_Bool(0, false) {
		delete(app.agent_view.link_press_url)
		app.agent_view.link_press_url = ""
		app.agent_view.link_press_active = false
		app.agent_view.image_press_asset = nil
		app.agent_view.image_press_active = false
		if hovered_image >= 0 {
			app.agent_view.image_press_asset = image_rects[hovered_image].asset
			app.agent_view.image_press_x = app.mouse.x
			app.agent_view.image_press_y = app.mouse.y
			app.agent_view.image_press_active = true
		} else if hovered_link >= 0 {
			app.agent_view.link_press_url = strings.clone(links[hovered_link].url)
			app.agent_view.link_press_x = app.mouse.x
			app.agent_view.link_press_y = app.mouse.y
			app.agent_view.link_press_active = true
		}
	}

	suppress_selection := app.agent_view.image_press_active || app.agent_image_viewer.open
	if !suppress_selection {
		ui.sel_process_mouse(&app.agent_view.sel, transcript_rect, app.mouse)
	} else {
		app.agent_view.sel.mouse_was_down = ui.igIsMouseDown_Nil(0)
	}

	if ui.igIsMouseReleased_Nil(0) {
		if app.agent_view.link_press_active {
			moved_x := math.abs(app.mouse.x - app.agent_view.link_press_x)
			moved_y := math.abs(app.mouse.y - app.agent_view.link_press_y)
			if hovered_link >= 0 && moved_x <= 4 && moved_y <= 4 &&
			   links[hovered_link].url == app.agent_view.link_press_url {
				ui.mi_open_uri(ui.zstr(links[hovered_link].url))
			}
			delete(app.agent_view.link_press_url)
			app.agent_view.link_press_url = ""
			app.agent_view.link_press_active = false
		}
		if app.agent_view.image_press_active {
			moved_x := math.abs(app.mouse.x - app.agent_view.image_press_x)
			moved_y := math.abs(app.mouse.y - app.agent_view.image_press_y)
			if hovered_image >= 0 && moved_x <= 4 && moved_y <= 4 &&
			   image_rects[hovered_image].asset == app.agent_view.image_press_asset {
				markdown.image_viewer_open(&app.agent_image_viewer, app.agent_view.image_press_asset)
			}
			app.agent_view.image_press_asset = nil
			app.agent_view.image_press_active = false
		}
	}

	if hover_transcript && ui.sel_hovered(&app.agent_view.sel, app.mouse.x, app.mouse.y) {
		ui.mi_io_set_mouse_cursor(i32(ui.CURSOR_TEXT))
	}
	if hovered_link >= 0 {
		ui.mi_io_set_mouse_cursor(i32(ui.CURSOR_HAND))
		if len(links[hovered_link].tip) > 0 do ui.tooltip(links[hovered_link].tip)
	}
	if hovered_image >= 0 {
		ui.mi_io_set_mouse_cursor(i32(ui.CURSOR_HAND))
		if len(image_rects[hovered_image].alt) > 0 do ui.tooltip(image_rects[hovered_image].alt)
	}
	if ui.mi_io_key_ctrl() != 0 && ui.mi_io_key_shift() == 0 && ui.mi_io_want_text_input() == 0 &&
	   ui.igIsKeyPressed_Bool(ui.KEY_C, false) && (ui.sel_has_selection(&app.agent_view.sel) || hover_transcript) {
		copied := ""
		if ui.sel_has_selection(&app.agent_view.sel) {
			copied = ui.sel_copy(&app.agent_view.sel)
		} else {
			copied = turnview.view_copy_all(&app.agent_view)
		}
		if len(copied) > 0 {
			ui.mi_set_clipboard(ui.zstr(copied))
			delete(copied)
		}
	}

	if sources_h > 0 {
		draw_agent_sources(app, list, chat_x, sources_y, chat_w)
	}
	if len(app.agent_result.kind) > 0 {
		draw_agent_result(app, list, chat_x, result_card_y, chat_w)
	}

	if app.agent_draft_id > 0 {
		ui.panel(list, ui.rect(chat_x, draft_card_y, chat_w, 70), th.bg_raised, 7, ui.alpha(th.accent, 0.45), 1)
		ui.text_font(list, f.mono, 10, chat_x + 12, draft_card_y + 9, th.accent, "DRAFT · not sent")
		ui.text_elided(list, f.ui, 12.5, chat_x + 12, draft_card_y + 26, chat_w - 140, th.fg,
			len(app.draft_subject) > 0 ? app.draft_subject : "(no subject)")
		ui.text_elided(list, f.mono, 10, chat_x + 12, draft_card_y + 45, chat_w - 140, th.fg_faint,
			quick_buf_string(app.draft_body[:]))
		if ui.button(list, ui.zstr("##open-draft"), ui.rect(chat_x + chat_w - 112, draft_card_y + 20, 100, 28), "Open draft", f.ui, 11,
			th.fg, th.bg_panel, th.bg_hover, th.bg_active, 5, th.border_soft) {
			open_draft(app, app.agent_draft_id)
		}
		if ui.button(list, ui.zstr("##delete-draft-card"), ui.rect(chat_x + chat_w - 188, draft_card_y + 20, 68, 28), "Delete", f.ui, 11,
			th.red, th.bg_panel, th.bg_hover, th.bg_active, 5, th.border_soft) {
			delete_draft(app, app.agent_draft_id)
		}
	}

	composer_rect := ui.rect(chat_x, composer_y, chat_w, composer_h)
	ui.panel(list, composer_rect, th.bg_panel, 7, th.border_soft, 1)
	if attach_h > 0 do draw_agent_attachment_chips(app, list, composer_rect.x + 14, composer_rect.y + 5, composer_rect.w - 28)
	input_rect := ui.rect(composer_rect.x, composer_rect.y + attach_h, composer_rect.w, 118)
	refocus := app.agent_input_focus
	app.agent_input_focus = false
	pills := mail_model_pills(app)
	composer_result := ui.prompt_composer(list, ui.Prompt_Composer_Options{
		id = "##agent-input",
		buffer = &app.agent_input[0],
		buffer_len = uint(len(app.agent_input)),
		hint = "Message MiMail…",
		instruction = "Enter to send  ·  Shift+Enter for a new line  ·  Esc to stop",
		rect = input_rect,
		font = f.ui,
		font_size = 15.0,
		theme = th,
		refocus = refocus,
		running = app.agent_running,
		show_attach = true,
		attach_tooltip = app.file_picker.running ? "Choosing files…" : "Attach files",
		pills = pills,
	})
	if composer_result.pill_clicked >= 0 && app.agent_harness_ready && app.model_menu_kind == .None {
		kind := ui.Pill_Menu_Kind.Provider
		switch composer_result.pill_clicked {
		case 0: kind = .Provider
		case 1: kind = .Model
		case 2: kind = .Effort
		}
		app.model_menu_kind = kind
		app.model_menu_state = {}
		app.model_menu_anchor = ui.rect(
			composer_rect.x + (composer_result.pill_clicked == 0 ? 52 : composer_result.pill_clicked == 1 ? 190 : 330),
			composer_rect.y + composer_rect.h - 42, 118, 26)
	}
	if !app.dev_menu_opened {
		if menu := os.get_env("MIMAIL_MODEL_MENU", context.temp_allocator); len(menu) > 0 {
			app.dev_menu_opened = true
			switch menu {
			case "provider": app.model_menu_kind = .Provider
			case "effort": app.model_menu_kind = .Effort
			case: app.model_menu_kind = .Model
			}
			app.model_menu_state = {}
			app.model_menu_anchor = ui.rect(composer_rect.x + 52, composer_rect.y + composer_rect.h - 42, 118, 26)
		}
	}
	if composer_result.submitted && !app.agent_running do submit_agent(app)
	if composer_result.stop_clicked {
		cancel_agent(app)
	}
	if composer_result.attach_clicked {
		if !mimail_file_picker_start(app, "Attach files", .Agent) {
			delete(app.agent_note)
			app.agent_note = strings.clone("Could not open the file picker.")
		}
	}


	draw_session_picker(app, list)
}

draw_settings :: proc(app: ^Mimail_App, list: ^ui.ImDrawList) {
	th := app.th
	f := app.f
	x := RAIL_W
	w := app.width - x
	h := app.height
	ui.panel(list, ui.rect(x, 0, w, h), th.bg, 0)
	ui.text_font(list, f.ui, 24, x + 28, 20, th.fg, "Settings")

	q := &app.settings
	card := ui.rect(x + 24, 92, min(f32(560), w - 48), 270)
	ui.panel(list, card, th.bg_panel, 8, th.border_soft, 1)
	ui.text_font(list, f.ui, 15, card.x + 18, card.y + 14, th.fg, "Notifications")

	y := card.y + 64
	quick_toggle(list, "##set-system-notify", card.x + 18, y, &q.system_notifications, "System", f.ui, th)
	y += 44
	ui.text_font(list, f.ui, 12, card.x + 18, y + 5, th.fg_dim, "Quiet start")
	quick_input("##set-quiet-start", q.quiet_start[:], card.x + 130, y, 120)
	ui.text_font(list, f.ui, 12, card.x + 270, y + 5, th.fg_dim, "Quiet end")
	quick_input("##set-quiet-end", q.quiet_end[:], card.x + 360, y, 120)
	y += 44
	values := [?]string{"off", "5 min", "15 min", "30 min", "60 min"}
	minutes := [?]int{0, 5, 15, 30, 60}
	idx := 0
	switch q.sync_minutes {
	case 5: idx = 1
	case 15: idx = 2
	case 30: idx = 3
	case 60: idx = 4
	}
	ui.text_font(list, f.ui, 12, card.x + 18, y + 5, th.fg_dim, "Sync every")
	if ui.button(list, ui.zstr("##set-sync-every"), ui.rect(card.x + 130, y, 110, 26), values[idx], f.ui, 11,
		th.fg, th.bg_raised, th.bg_hover, th.bg_active, 5, th.border_soft) {
		q.sync_minutes = minutes[(idx + 1) %% len(minutes)]
	}
	y += 44
	if ui.button(list, ui.zstr("##settings-save"), ui.rect(card.x + 18, y, 130, 30), "Save settings", f.ui, 12,
		th.bg, th.accent, th.accent_hi, th.accent_hi, 6) {
		cfg := mailconfig.Mail_Config{
			system_notifications = q.system_notifications,
			quiet_start = strings.clone(quick_buf_string(q.quiet_start[:])),
			quiet_end = strings.clone(quick_buf_string(q.quiet_end[:])),
			sync_minutes = q.sync_minutes,
			model = mailconfig.Model_Selection{
				provider = strings.clone(app.mail_config.model.provider),
				model = strings.clone(app.mail_config.model.model),
				effort = strings.clone(app.mail_config.model.effort),
			},
			brief_model = strings.clone(app.mail_config.brief_model),
			proofread_model = strings.clone(app.mail_config.proofread_model),
		}
		if err := mailconfig.save(cfg); len(err) > 0 {
			mailconfig.destroy(&cfg)
			delete(q.note)
			q.note = err
		} else {
			mailconfig.destroy(&app.mail_config)
			app.mail_config = cfg
			delete(q.note)
			q.note = strings.clone("Saved.")
		}
	}
	if len(q.note) > 0 {
		ui.text_font(list, f.ui, 11, card.x + 160, y + 9, th.fg_dim, q.note)
	}

	source_card := ui.rect(x + 24, 382, min(f32(560), w - 48), 150)
	ui.panel(list, source_card, th.bg_panel, 8, th.border_soft, 1)
	ui.text_font(list, f.ui, 15, source_card.x + 18, source_card.y + 14, th.fg, "Mail sources")
	ui.text_font(list, f.ui, 11.5, source_card.x + 18, source_card.y + 42, th.fg_dim,
		fmt.tprintf("Sending: %d identity%s · Postmark", len(app.identities), len(app.identities) == 1 ? "y" : "ies"))
	ui.text_font(list, f.ui, 11.5, source_card.x + 18, source_card.y + 62, th.fg_dim,
		fmt.tprintf("%d account%s", len(app.account_choices), len(app.account_choices) == 1 ? "" : "s"))
	if len(app.watch_note) > 0 {
		ui.text_elided(list, f.ui, 10.5, source_card.x + 18, source_card.y + 78, source_card.w - 36, th.fg_faint,
			app.watch_note)
	}
	if ui.button(list, ui.zstr("##settings-sync"), ui.rect(source_card.x + 18, source_card.y + 92, 130, 30),
		"Sync now", f.ui, 12, th.fg, th.bg_raised, th.bg_hover, th.bg_active, 6, th.border_soft) {
		if configured_accounts_ingest(app) {
			load_accounts(app)
			load_messages(app)
			load_labels(app)
			delete(q.note)
			q.note = strings.clone("Sync complete.")
		} else {
			delete(q.note)
			q.note = strings.clone("No accounts.json configured.")
		}
	}
	if ui.button(list, ui.zstr("##settings-accounts"), ui.rect(source_card.x + 158, source_card.y + 92, 150, 30),
		"Open accounts file", f.ui, 12, th.fg_dim, th.bg_panel, th.bg_hover, th.bg_active, 6, th.border_soft) {
		path := mailconfig.accounts_path()
		defer delete(path)
		ui.mi_open_path(ui.zstr(path))
	}
	if ui.button(list, ui.zstr("##settings-data"), ui.rect(source_card.x + 318, source_card.y + 92, 130, 30),
		"Open data folder", f.ui, 12, th.fg_dim, th.bg_panel, th.bg_hover, th.bg_active, 6, th.border_soft) {
		ui.mi_open_path(ui.zstr(app.data_dir))
	}

	accounts_card := ui.rect(x + 24, 550, min(f32(560), w - 48), 180)
	ui.panel(list, accounts_card, th.bg_panel, 8, th.border_soft, 1)
	ui.text_font(list, f.ui, 15, accounts_card.x + 18, accounts_card.y + 14, th.fg, "Accounts")
	ay := accounts_card.y + 44
	for row, i in app.account_choices {
		if i >= 4 || ay + 28 > accounts_card.y + accounts_card.h - 8 do break
		col := app.account_id == row.id ? th.accent : th.fg_dim
		ui.dot(list, accounts_card.x + 24, ay + 8, 3.5, col)
		ui.text_elided(list, f.ui, 12, accounts_card.x + 40, ay, accounts_card.w - 190, th.fg,
			fmt.tprintf("%s  ·  %s", row.address, row.display_name))
		ui.text_font(list, f.mono, 9.5, accounts_card.x + accounts_card.w - 126, ay + 1, th.fg_faint, row.source)
		ay += 28
	}
}

draw_compose_overlay :: proc(app: ^Mimail_App) {
	if !app.draft_editor_open || app.agent_draft_id <= 0 do return
	if !ui.mi_begin_overlay("##compose-overlay", 0, 0, app.width, app.height) {
		ui.igEnd()
		return
	}
	defer ui.igEnd()
	th := app.th
	f := app.f
	list := ui.igGetWindowDrawList()
	ui.panel(list, ui.rect(0, 0, app.width, app.height), ui.rgb(0, 0, 0, 0.55), 0)
	x := RAIL_W
	w := app.width - x
	h := app.height
	modal_w := min(f32(760), w - 40)
	modal_h := min(f32(650), h - 80)
	modal := ui.rect(x + (w - modal_w) * 0.5, 50, modal_w, modal_h)
	ui.panel(list, modal, th.bg_panel, 10, th.border, 1)
	ui.text_font(list, f.ui, 18, modal.x + 20, modal.y + 16, th.fg, "Compose")
	ui.text_font(list, f.mono, 9.5, modal.x + 104, modal.y + 20, th.fg_faint, "Postmark")

	// The From selector starts with nothing chosen; the user picks the address
	// to send from explicitly (and Send stays disabled until they do).
	identity_index := compose_identity_index(app)
	identity_label := "From: choose address"
	identity_chosen := identity_index >= 0
	if len(app.identities) == 0 {
		identity_label = "From: (no identity configured)"
	} else if identity_chosen {
		identity_label = fmt.tprintf("From: %s", app.identities[identity_index].address)
	}
	from_border := th.border_soft
	if len(app.identities) > 0 && !identity_chosen do from_border = ui.alpha(th.yellow, 0.55)
	if ui.button(list, ui.zstr("##compose-from"), ui.rect(modal.x + 20, modal.y + 48, 260, 26), identity_label,
		f.ui, 11, identity_chosen ? th.fg : th.fg_dim, th.bg_raised, th.bg_hover, th.bg_active, 5, from_border) {
		if len(app.identities) > 0 {
			if identity_index < 0 {
				app.draft_identity_id = app.identities[0].id
			} else {
				app.draft_identity_id = app.identities[(identity_index + 1) %% len(app.identities)].id
			}
		}
	}
	if len(app.identities) > 0 && !identity_chosen {
		hint := "Choose the address to send from"
		hint_w, _ := ui.measure(f.ui, 10.5, hint)
		if modal.x + 292 + hint_w < modal.x + modal.w - 20 {
			ui.text_font(list, f.ui, 10.5, modal.x + 292, modal.y + 55, th.yellow, hint)
		}
	}

	ui.text_font(list, f.ui, 10.5, modal.x + 20, modal.y + 84, th.fg_faint, "To")
	quick_input("##compose-to", app.draft_to[:], modal.x + 76, modal.y + 78, modal.w - 96)
	ui.text_font(list, f.ui, 10.5, modal.x + 20, modal.y + 114, th.fg_faint, "Cc")
	quick_input("##compose-cc", app.draft_cc[:], modal.x + 76, modal.y + 108, modal.w - 96)
	ui.text_font(list, f.ui, 10.5, modal.x + 20, modal.y + 144, th.fg_faint, "Bcc")
	quick_input("##compose-bcc", app.draft_bcc[:], modal.x + 76, modal.y + 138, modal.w - 96)
	ui.text_font(list, f.ui, 10.5, modal.x + 20, modal.y + 174, th.fg_faint, "Subject")
	quick_input("##compose-subject", app.draft_subject_buf[:], modal.x + 76, modal.y + 168, modal.w - 96)

	attach_y := modal.y + 202
	cx := modal.x + 76
	for path, i in app.draft_attachments {
		name := os.base(path)
		if len(name) == 0 do name = path
		w := min(f32(200), modal.w - 240)
		chip := ui.rect(cx, attach_y, w, 24)
		ui.panel(list, chip, th.bg_raised, 5, th.border_soft, 1)
		ui.text_elided(list, f.ui, 10.5, chip.x + 8, chip.y + 6, chip.w - 32, th.fg_dim, name)
		if ui.button(list, ui.zstr(fmt.tprintf("##compose-attach-remove-%d", i)),
			ui.rect(chip.x + chip.w - 20, chip.y + 2, 18, 20), "x", f.ui, 9,
			th.fg_faint, th.bg_raised, th.bg_hover, th.bg_active, 3, th.border_soft) {
			delete(path)
			ordered_remove(&app.draft_attachments, i)
			break
		}
		cx += w + 6
		if cx + w > modal.x + modal.w - 20 do break
	}
	if ui.button(list, ui.zstr("##compose-attach"), ui.rect(modal.x + 20, attach_y, 50, 24), "Attach",
		f.ui, 10, th.fg_dim, th.bg_raised, th.bg_hover, th.bg_active, 4, th.border_soft) {
		if !mimail_file_picker_start(app, "Attach files", .Compose) {
			delete(app.draft_note)
			app.draft_note = strings.clone("Could not open the file picker.")
		}
	}

	body_y := attach_y + 34
	body_h := modal.h - (body_y - modal.y) - 58
	ui.mi_set_cursor_screen(modal.x + 20, body_y)
	ui.igInputTextMultiline(ui.zstr("##draft-body"), &app.draft_body[0], uint(len(app.draft_body)),
		ui.ImVec2{modal.w - 40, body_h}, ui.ImGuiInputTextFlags(0), nil, nil)

	footer_y := modal.y + modal.h - 44
	if ui.button(list, ui.zstr("##draft-save"), ui.rect(modal.x + 20, footer_y, 100, 30), "Save", f.ui, 12,
		th.fg, th.bg_raised, th.bg_hover, th.bg_active, 6, th.border_soft) {
		body := quick_buf_string(app.draft_body[:])
		subject := strings.trim_space(quick_buf_string(app.draft_subject_buf[:]))
		if err := store.store_update_draft_content(&app.db, app.agent_draft_id, subject, body); len(err) > 0 {
			delete(app.draft_note)
			app.draft_note = err
		} else {
			delete(app.draft_subject)
			app.draft_subject = strings.clone(subject)
			delete(app.draft_note)
			app.draft_note = strings.clone("Draft saved.")
		}
	}
	can_send := compose_identity_index(app) >= 0
	send_clicked := ui.button(list, ui.zstr("##draft-send"), ui.rect(modal.x + 128, footer_y, 90, 30), "Send", f.ui, 12,
		can_send ? th.bg : th.fg_faint, can_send ? th.accent : th.bg_raised,
		can_send ? th.accent_hi : th.bg_raised, can_send ? th.accent_hi : th.bg_raised, 6)
	if !can_send && ui.mi_hit_hovered() {
		ui.tooltip(len(app.identities) == 0 ? "No sending identity is configured" : "Choose an address to send from first")
	}
	if send_clicked && can_send {
		compose_send(app)
	}
	proof_label := app.proofread_job != nil ? "Proofreading…" : "Proofread"
	if ui.button(list, ui.zstr("##draft-proofread"), ui.rect(modal.x + 226, footer_y, 110, 30), proof_label, f.ui, 12,
		th.fg_dim, th.bg_raised, th.bg_hover, th.bg_active, 6, th.border_soft) {
		start_proofread(app)
	}
	if ui.button(list, ui.zstr("##draft-close"), ui.rect(modal.x + modal.w - 110, footer_y, 90, 30), "Close", f.ui, 12,
		th.fg_dim, th.bg_raised, th.bg_hover, th.bg_active, 6, th.border_soft) {
		app.draft_editor_open = false
	}
	if len(app.draft_note) > 0 {
		ui.text_elided(list, f.ui, 10.5, modal.x + 344, footer_y + 9, modal.w - 464, th.fg_dim, app.draft_note)
	}
}

draw_proofread_overlay :: proc(app: ^Mimail_App) {
	if !app.draft_suggestion_open do return
	if !ui.mi_begin_overlay("##proofread-overlay", 0, 0, app.width, app.height) {
		ui.igEnd()
		return
	}
	defer ui.igEnd()
	th := app.th
	f := app.f
	list := ui.igGetWindowDrawList()
	ui.panel(list, ui.rect(0, 0, app.width, app.height), ui.rgb(0, 0, 0, 0.55), 0)
	x := RAIL_W
	w := app.width - x
	h := app.height
	modal := ui.rect(x + (w - 620) * 0.5, 90, 620, 420)
	ui.panel(list, modal, th.bg_panel, 10, th.border, 1)
	ui.text_font(list, f.ui, 18, modal.x + 20, modal.y + 16, th.fg, "Proofread suggestion")
	ui.mi_clip_push(list, modal.x + 20, modal.y + 66, modal.x + modal.w - 20, modal.y + modal.h - 58)
	_ = markdown.draw_markdown(list, f.ui, f.mono, 13.5, modal.x + 20, modal.y + 66,
		modal.w - 40, th, app.draft_suggestion, th.fg)
	ui.mi_clip_pop(list)
	if ui.button(list, ui.zstr("##suggest-apply"), ui.rect(modal.x + 20, modal.y + modal.h - 44, 130, 30),
		"Apply", f.ui, 12, th.bg, th.accent, th.accent_hi, th.accent_hi, 6) {
		quick_buf_set(app.draft_body[:], app.draft_suggestion)
		app.draft_suggestion_open = false
		delete(app.draft_note)
		app.draft_note = strings.clone("Suggestion applied; save to keep it.")
	}
	if ui.button(list, ui.zstr("##suggest-close"), ui.rect(modal.x + 160, modal.y + modal.h - 44, 90, 30),
		"Dismiss", f.ui, 12, th.fg_dim, th.bg_raised, th.bg_hover, th.bg_active, 6, th.border_soft) {
		app.draft_suggestion_open = false
	}
}

draw_mimail_image_viewer :: proc(app: ^Mimail_App) {
	v := &app.agent_image_viewer
	if !v.open || v.asset == nil || v.asset.texture == 0 {
		if v.open do markdown.image_viewer_close(v)
		return
	}
	if !ui.mi_begin_overlay("##mimail-imageviewer", 0, 0, app.width, app.height) {
		ui.igEnd()
		return
	}
	defer ui.igEnd()
	th := app.th
	ui.mi_io_set_mouse_cursor(i32(ui.CURSOR_ARROW))
	_ = ui.hit(ui.zstr("##mimail-imageviewer-block"), ui.rect(0, 0, app.width, app.height))

	if ui.igIsKeyPressed_Bool(ui.KEY_ESCAPE, false) {
		markdown.image_viewer_close(v)
		return
	}
	list := ui.igGetForegroundDrawList_Nil()
	ui.panel(list, ui.rect(0, 0, app.width, app.height), ui.rgb(0, 0, 0, 0.84), 0)
	margin := markdown.IMAGE_VIEW_MARGIN
	area := ui.rect(margin, margin, max(app.width - margin * 2, 40), max(app.height - margin * 2, 40))
	_, _, width, height := markdown.image_entry_snapshot(v.asset)
	fit := markdown.image_fit_rect(width, height, area.w, area.h, true, markdown.IMAGE_VIEW_MAX_SCALE)
	img := ui.rect(area.x + (area.w - fit.w) * 0.5, area.y + (area.h - fit.h) * 0.5, fit.w, fit.h)
	ui.panel(list, ui.rect(img.x - 10, img.y - 10, img.w + 20, img.h + 20), ui.rgb(0, 0, 0, 0.35), 10)
	ui.mi_draw_image(list, u64(v.asset.texture), img.x, img.y, img.x + img.w, img.y + img.h,
		0, 0, 1, 1, ui.color_u32(ui.rgb(255, 255, 255)), 6)
	ui.panel(list, img, ui.rgb(0, 0, 0, 0), 6, ui.alpha(th.fg, 0.16), 1)

	label := "Open externally"
	tw, _ := ui.measure(app.f.ui, 12.0, label)
	btn := ui.rect(img.x + img.w - tw - 34, img.y + 10, tw + 24, 28)
	if img.w < btn.w + 32 || img.h < 56 {
		btn.x = img.x + img.w - btn.w
		btn.y = max(img.y - btn.h - 8, area.y)
	}
	over_btn := ui.rect_contains(btn, app.mouse.x, app.mouse.y)
	fill := ui.alpha(th.bg_raised, over_btn ? 0.96 : 0.72)
	ui.panel(list, btn, fill, 6, ui.alpha(th.fg, over_btn ? 0.22 : 0.10), 1)
	ts := ui.ui_text_px(12.0)
	ui.text_font(list, app.f.ui, 12.0, btn.x + 12, btn.y + (btn.h - ts) * 0.5 - ts * 0.06,
		over_btn ? th.fg : th.fg_dim, label)
	over_img := ui.rect_contains(img, app.mouse.x, app.mouse.y)
	if over_btn || over_img do ui.mi_io_set_mouse_cursor(i32(ui.CURSOR_HAND))
	if ui.igIsMouseClicked_Bool(0, false) {
		if over_btn {
			markdown.image_open_external(v.asset)
		} else {
			markdown.image_viewer_close(v)
		}
	}
}

brief_tick :: proc(app: ^Mimail_App) {
	now := glfw.GetTime()
	if app.brief_due_at > 0 && now >= app.brief_due_at {
		app.brief_due_at = 0
		app.brief_pending_since = 0
		generate_daily_brief(app)
	}
	if app.store_ready && now - app.brief_day_checked_at >= 30.0 {
		app.brief_day_checked_at = now
		date := brief.local_date()
		if date != app.brief_day do load_daily_brief(app)
		delete(date)
	}
}

run_inbox_sync :: proc(app: ^Mimail_App) {
	if app.sync_running || !app.store_ready do return
	app.sync_running = true
	_ = configured_accounts_ingest(app)
	load_accounts(app)
	load_messages(app)
	load_labels(app)
	load_notifications(app)
	app.sync_running = false
}

start_server_watch :: proc(app: ^Mimail_App) -> bool {
	accounts, server, note := mailconfig.accounts_load()
	if len(note) > 0 do delete(note)
	defer mailconfig.accounts_destroy(accounts)
	defer mailconfig.server_destroy(&server)
	if len(accounts) == 0 do return false
	source := len(server.source) > 0 ? server.source : accounts[0].source
	if source != "ssh" do return false
	host := len(server.ssh_host) > 0 ? server.ssh_host : accounts[0].ssh_host
	user := len(server.ssh_user) > 0 ? server.ssh_user : accounts[0].ssh_user
	key := len(server.ssh_key) > 0 ? server.ssh_key : accounts[0].ssh_key
	config := len(server.ssh_config) > 0 ? server.ssh_config : accounts[0].ssh_config
	if len(host) == 0 || len(key) == 0 do return false
	inboxes := make([dynamic]string, 0, len(accounts))
	defer {
		for inbox in inboxes do delete(inbox)
		delete(inboxes)
	}
	for cfg in accounts do append(&inboxes, strings.clone(cfg.inbox_path))
	client, err := ssh.open(host, user, key, config)
	if len(err) > 0 {
		delete(app.watch_note)
		app.watch_note = err
		return false
	}
	defer ssh.destroy(&client)
	watch, werr := ssh.watch_start(client, inboxes[:])
	if len(werr) > 0 {
		delete(app.watch_note)
		app.watch_note = werr
		return false
	}
	delete(app.watch_note)
	app.watch_note = strings.clone("Watching inboxes")
	app.server_watch = watch
	return true
}

watch_tick :: proc(app: ^Mimail_App) {
	now := glfw.GetTime()
	if app.server_watch == nil {
		if now < app.watch_retry_at do return
		app.watch_retry_at = now + 15
		_ = start_server_watch(app)
		return
	}
	dirty, running, err := ssh.watch_poll(app.server_watch)
	if len(err) > 0 {
		delete(app.watch_note)
		app.watch_note = err
	}
	if !running {
		ssh.watch_destroy(app.server_watch)
		app.server_watch = nil
		app.watch_retry_at = now + 5
		return
	}
	if dirty do run_inbox_sync(app)
}

auto_sync_tick :: proc(app: ^Mimail_App) {
	if app.sync_running || app.mail_config.sync_minutes <= 0 || !app.store_ready do return
	now := glfw.GetTime()
	if now - app.last_auto_sync < f64(app.mail_config.sync_minutes) * 60.0 do return
	app.last_auto_sync = now
	run_inbox_sync(app)
}

mimail_frame :: proc(app: ^Mimail_App) {
	auto_sync_tick(app)
	watch_tick(app)
	brief_tick(app)
	mimail_file_picker_poll(app)
	poll_agent(app)
	poll_proofread(app)
	handle_mail_shortcuts(app)
	if !ui.mi_begin_panel("##mimail", 0, 0, app.width, app.height, true) {
		ui.igEnd()
		return
	}
	defer ui.igEnd()

	list := ui.igGetWindowDrawList()
	ui.panel(list, ui.rect(0, 0, app.width, app.height), app.th.bg, 0)
	draw_rail(app, list)
	switch app.view {
	case .Mail:
		draw_message_list(app, list)
		draw_reader(app, list)
	case .Rules:
		draw_rules(app, list)
	case .Activity:
		draw_activity(app, list)
	case .Settings:
		draw_settings(app, list)
	case .Daily:
		draw_daily(app, list)
	case .Agent:
		draw_agent(app, list)
	case .Drafts:
		draw_drafts(app, list)
	}
	draw_notifications(app, list)
}

notify_new_ingest :: proc(app: ^Mimail_App, before_unread: i64) {
	after_unread, after_err := store.store_unread_notification_count(&app.db)
	if len(after_err) > 0 {
		delete(after_err)
		return
	}
	if after_unread <= before_unread do return
	notes, nerr := store.store_list_unread_notifications(&app.db, 1)
	if len(nerr) > 0 {
		delete(nerr)
		return
	}
	defer store.notification_rows_destroy(&notes)
	if len(notes) == 0 do return
	cfg := notify.config_from_values(app.mail_config.system_notifications,
		app.mail_config.quiet_start, app.mail_config.quiet_end)
	cfg = notify.apply_env_overrides(cfg)
	sent, send_err := notify.send(notes[0].title, notes[0].body, cfg)
	if sent do fmt.printf("mimail system notification sent\n")
	if len(send_err) > 0 {
		fmt.eprintln("mimail system notification:", send_err)
		delete(send_err)
	}
}

// configured_accounts_ingest loads accounts.json, upserts every account into
// SQLite, and ingests each one through its configured local/SSH source.
configured_accounts_ingest :: proc(app: ^Mimail_App) -> bool {
	accounts, server, note := mailconfig.accounts_load()
	if len(note) > 0 {
		fmt.eprintln("mimail accounts:", note)
		delete(note)
	}
	if len(accounts) == 0 {
		mailconfig.accounts_destroy(accounts)
		mailconfig.server_destroy(&server)
		return false
	}
	defer mailconfig.accounts_destroy(accounts)
	defer mailconfig.server_destroy(&server)
	any_new := false

	for cfg in accounts {
		archive_root := len(server.archive_root) > 0 ? server.archive_root : cfg.archive_path
		archive_max := server.archive_max_bytes > 0 ? server.archive_max_bytes : cfg.archive_max_bytes
		archive_min := server.archive_min_free_bytes > 0 ? server.archive_min_free_bytes : cfg.archive_min_free_bytes
		input := store.Account_Input{
			address = cfg.address,
			display_name = cfg.display_name,
			source = cfg.source,
			ssh_host = cfg.ssh_host,
			ssh_user = cfg.ssh_user,
			inbox_path = cfg.inbox_path,
			archive_path = archive_root,
			scan_new = cfg.scan_new,
			scan_cur = cfg.scan_cur,
			archive_max_bytes = archive_max,
			archive_min_free_bytes = archive_min,
		}
		account, aerr := store.store_upsert_account(&app.db, input)
		if len(aerr) > 0 {
			fmt.eprintln("mimail account:", aerr)
			delete(aerr)
			continue
		}
		for ident in cfg.identities {
			if _, ierr := store.store_ensure_identity(&app.db, account, ident.address, ident.display_name); len(ierr) > 0 {
				fmt.eprintln("mimail identity:", ierr)
				delete(ierr)
			}
		}
		row, found, rerr := store.store_get_account(&app.db, account)
		if len(rerr) > 0 {
			fmt.eprintln("mimail account:", rerr)
			delete(rerr)
			continue
		}
		if !found do continue
		source_name := len(server.source) > 0 ? server.source : cfg.source
		opts := ingest.Ingest_Options{
			source_kind = source_name == "ssh" ? .SSH : .Local,
			maildir_root = row.inbox_path,
			raw_dir = fmt.tprintf("%s/raw", app.data_dir),
			attachment_dir = fmt.tprintf("%s/attachments", app.data_dir),
			archive_root = row.archive_path,
			archive_max_bytes = row.archive_max_bytes,
			archive_min_free_bytes = row.archive_min_free_bytes,
			scan_new = row.scan_new,
			scan_cur = row.scan_cur,
			ssh_host = len(server.ssh_host) > 0 ? server.ssh_host : row.ssh_host,
			ssh_user = len(server.ssh_user) > 0 ? server.ssh_user : row.ssh_user,
			ssh_key = len(server.ssh_key) > 0 ? server.ssh_key : cfg.ssh_key,
			ssh_config = len(server.ssh_config) > 0 ? server.ssh_config : cfg.ssh_config,
		}
		before_unread, before_err := store.store_unread_notification_count(&app.db)
		if len(before_err) > 0 do delete(before_err)
		stats, warnings := ingest.ingest_account(&app.db, account, opts)
		fmt.printf("mimail ingest %s: %d listed, %d inserted, %d duplicates, %d archived, %d pruned, %d rules (%d matched, %d notified), %d failed\n",
			cfg.address, stats.listed, stats.inserted, stats.duplicates, stats.archived, stats.pruned,
			stats.rules_run, stats.rules_matched, stats.notifications, stats.failed)
		notify_new_ingest(app, before_unread)
		if stats.inserted > 0 do any_new = true
		// Filters/rules already ran inside ingest. Classify any messages that
		// still have no priority/category decision before moving on.
		triage_report := triage.classify_unclassified(&app.db, account, app.data_dir)
		if len(triage_report.err) > 0 {
			fmt.eprintln("mimail triage:", triage_report.err)
		} else if triage_report.applied > 0 {
			fmt.printf("mimail triage %s: %d applied, %d low confidence, %d invalid (of %d)\n",
				cfg.address, triage_report.applied, triage_report.low_confidence,
				triage_report.invalid, triage_report.candidates)
		}
		delete(triage_report.model)
		delete(triage_report.err)
		if len(warnings) > 0 {
			fmt.eprintln("mimail ingest warnings:", warnings)
			delete(warnings)
		}
		store.account_row_destroy(&row)
	}
	if any_new do brief_mark_dirty(app, glfw.GetTime())
	return true
}

main :: proc() {
	// Hidden child mode for the XDG portal multi-file picker.
	args := os.args
	if len(args) >= 2 && args[1] == MIMAIL_FILES_FLAG {
		mimail_file_picker_helper(args)
		return
	}

	win_cfg := ui.Window_Config{
		title = "MiMail",
		width = WIN_W,
		height = WIN_H,
		min_width = 900,
		min_height = 600,
		platform = ui.window_platform_from_env("MIMAIL_GLFW_PLATFORM", "MIAGENT_GLFW_PLATFORM"),
		ui_px = ui.ui_text_px(UI_PX),
		mono_px = MONO_PX,
	}
	win_state, win_err := ui.window_open(win_cfg)
	if len(win_err) > 0 {
		fmt.eprintln("mimail:", win_err)
		delete(win_err)
		return
	}
	defer ui.window_destroy(&win_state)
	win := win_state.handle
	th := win_state.th
	fonts := win_state.fonts
	if len(win_state.theme_note) > 0 {
		fmt.eprintln("mimail theme:", win_state.theme_note)
	}

	app := Mimail_App{
		th = th,
		f = fonts,
		view = .Mail,
		unified = true,
		selected = 0,
		agent_context_enabled = true,
		agent_thread_context_enabled = true,
		agent_token_budget = agent_budget_from_env(),
	}
	switch strings.to_lower(os.get_env("MIMAIL_VIEW", context.temp_allocator)) {
	case "daily": app.view = .Daily
	case "drafts": app.view = .Drafts
	case "agent": app.view = .Agent
	case "rules": app.view = .Rules
	case "activity": app.view = .Activity
	case "settings": app.view = .Settings
	}

	turnview.view_init(&app.agent_view)
	ui.sel_init(&app.reader_sel)
	markdown.image_cache_init(&app.agent_image_cache)
	mail_cfg, config_note := mailconfig.load()
	app.mail_config = mail_cfg
	app.last_auto_sync = glfw.GetTime()
	settings_editor_from_config(&app.settings, app.mail_config)
	if len(config_note) > 0 {
		fmt.eprintln("mimail config:", config_note)
		delete(config_note)
	}

	// All MiMail state lives under the miagent config directory.
	// MIMAIL_DATA_DIR remains a development/testing override.
	data_dir := os.get_env("MIMAIL_DATA_DIR", context.temp_allocator)
	owned_data_dir := ""
	if len(data_dir) == 0 {
		owned_data_dir = mailconfig.data_path()
		data_dir = owned_data_dir
	}
	defer if len(owned_data_dir) > 0 do delete(owned_data_dir)
	if len(data_dir) == 0 do data_dir = "."
	app.data_dir = strings.clone(data_dir)
	if !os.exists(data_dir) {
		if err := os.make_directory_all(data_dir); err != nil {
			fmt.eprintln("mimail data dir:", err)
			data_dir = ""
		}
	}
	if len(data_dir) > 0 {
		db_path := fmt.tprintf("%s/mimail.db", data_dir)
		st, sterr := store.store_open(db_path)
		if len(sterr) > 0 {
			fmt.eprintln("mimail store:", sterr)
			delete(sterr)
		} else {
			app.db = st
			app.store_ready = true
			// Rows committed by an older header decoder keep undecoded
			// encoded-words in their derived columns, and ingest never revisits
			// them (the message is already archived). Fix them in place before
			// anything reads the store. Idempotent: a clean DB does nothing.
			if rstats, rerr := ingest.repair_encoded_headers(&app.db); len(rerr) > 0 {
				fmt.eprintln("mimail repair:", rerr)
				delete(rerr)
			} else if rstats.messages > 0 || rstats.derived_texts > 0 {
				fmt.printf("mimail repair: %d message headers, %d derived texts%s\n",
					rstats.messages, rstats.derived_texts, rstats.fts_rebuilt ? ", index rebuilt" : "")
			}
			maildir_root := os.get_env("MIMAIL_MAILDIR", context.temp_allocator)
			if configured_accounts_ingest(&app) {
				// accounts.json is the real source; the env fallback is for dev fixtures.
			} else if len(maildir_root) > 0 {
				address := os.get_env("MIMAIL_ADDRESS", context.temp_allocator)
				if len(address) == 0 do address = "milo@northstar.dev"
				display_name := os.get_env("MIMAIL_NAME", context.temp_allocator)
				if len(display_name) == 0 do display_name = "Milo"
				account, found, aerr := store.store_account_id_by_address(&app.db, address)
				if len(aerr) > 0 {
					fmt.eprintln("mimail account:", aerr)
					delete(aerr)
				} else {
					if !found {
						account, aerr = store.store_insert_account(&app.db, store.Account_Input{
							address = address,
							display_name = display_name,
							inbox_path = maildir_root,
							archive_path = fmt.tprintf("%s/archive", data_dir),
						})
						if len(aerr) > 0 {
							fmt.eprintln("mimail account:", aerr)
							delete(aerr)
						}
					}
					if account > 0 {
						if _, ierr := store.store_ensure_identity(&app.db, account, address, display_name); len(ierr) > 0 {
							fmt.eprintln("mimail identity:", ierr)
							delete(ierr)
						}
						account_row, row_found, row_err := store.store_get_account(&app.db, account)
						if len(row_err) > 0 {
							fmt.eprintln("mimail account:", row_err)
							delete(row_err)
						} else if row_found {
							archive_root := account_row.archive_path
							if len(archive_root) == 0 do archive_root = fmt.tprintf("%s/archive", data_dir)
							opts := ingest.Ingest_Options{
								maildir_root = maildir_root,
								raw_dir = fmt.tprintf("%s/raw", data_dir),
								attachment_dir = fmt.tprintf("%s/attachments", data_dir),
								archive_root = archive_root,
								archive_max_bytes = account_row.archive_max_bytes,
								archive_min_free_bytes = account_row.archive_min_free_bytes,
							}
							before_unread, before_err := store.store_unread_notification_count(&app.db)
							if len(before_err) > 0 do delete(before_err)
							stats, warnings := ingest.ingest_maildir(&app.db, account, opts)
							fmt.printf("mimail ingest: %d listed, %d inserted, %d duplicates, %d archived, %d pruned, %d rules (%d matched, %d notified), %d failed\n",
								stats.listed, stats.inserted, stats.duplicates, stats.archived, stats.pruned, stats.rules_run,
								stats.rules_matched, stats.notifications, stats.failed)
							triage_report := triage.classify_unclassified(&app.db, account, app.data_dir)
							if len(triage_report.err) > 0 do fmt.eprintln("mimail triage:", triage_report.err)
							delete(triage_report.model)
							delete(triage_report.err)
							if stats.inserted > 0 do brief_mark_dirty(&app, glfw.GetTime())
							after_unread, after_err := store.store_unread_notification_count(&app.db)
							if len(after_err) > 0 {
								delete(after_err)
							} else if after_unread > before_unread {
								notes, nerr := store.store_list_unread_notifications(&app.db, 1)
								if len(nerr) > 0 {
									delete(nerr)
								} else if len(notes) > 0 {
									cfg := notify.config_from_values(app.mail_config.system_notifications,
										app.mail_config.quiet_start, app.mail_config.quiet_end)
									cfg = notify.apply_env_overrides(cfg)
									sent, nsend_err := notify.send(notes[0].title, notes[0].body, cfg)
									if sent do fmt.printf("mimail system notification sent\n")
									if len(nsend_err) > 0 {
										fmt.eprintln("mimail system notification:", nsend_err)
										delete(nsend_err)
									}
								}
								store.notification_rows_destroy(&notes)
							}
							if len(warnings) > 0 {
								fmt.eprintln("mimail ingest warnings:", warnings)
								delete(warnings)
							}
							store.account_row_destroy(&account_row)
						}
					}
				}
		}
	}
}
	load_accounts(&app)
	load_messages(&app)
	load_labels(&app)
	load_drafts(&app)
	ensure_agent_session(&app)
	if prompt := os.get_env("MIMAIL_AGENT_PROMPT", context.temp_allocator); len(prompt) > 0 && app.store_ready {
		quick_buf_set(app.agent_input[:], prompt)
		submit_agent(&app)
	}
	if len(os.get_env("MIMAIL_TRIAGE", context.temp_allocator)) > 0 && app.store_ready {
		run_model_triage(&app)
	}
	load_rules(&app)
	load_events(&app)
	load_notifications(&app)
	load_outbox(&app)
	load_daily_brief(&app)
	if len(os.get_env("MIMAIL_BRIEF", context.temp_allocator)) > 0 && app.store_ready {
		name := len(app.account_name) > 0 ? app.account_name : "there"
		brief_account := app.unified ? i64(0) : app.account_id
		body, berr := brief.generate_deterministic(&app.db, brief_account, name)
		if len(berr) == 0 {
			hash := brief.input_hash(body)
			date := brief.local_date()
			_ = store.store_save_brief(&app.db, date, "all", body, "", hash)
			delete(date)
			delete(hash)
			delete(body)
			load_daily_brief(&app)
		} else {
			delete(berr)
		}
	}
	if len(os.get_env("MIMAIL_WHY", context.temp_allocator)) > 0 do app.why_open = true
	if len(os.get_env("MIMAIL_QUICK", context.temp_allocator)) > 0 {
		app.view = .Rules
		quick_editor_reset(&app.quick)
	}
	if prompt := os.get_env("MIMAIL_AGENT_PROMPT", context.temp_allocator); len(prompt) > 0 {
		app.view = .Agent
	}
	if len(os.get_env("MIMAIL_OPEN_HTML", context.temp_allocator)) > 0 && app.store_ready && app.selected >= 0 && app.selected < len(app.messages) {
		open_message_html(&app)
	}
	if len(os.get_env("MIMAIL_COMPOSE", context.temp_allocator)) > 0 && app.store_ready {
		start_blank_draft(&app)
		if len(os.get_env("MIMAIL_COMPOSE_SEND", context.temp_allocator)) > 0 {
			// The compose form no longer preselects a sender, so the smoke
			// helper picks one the way a user would.
			if len(app.identities) > 0 do app.draft_identity_id = app.identities[0].id
			quick_buf_set(app.draft_to[:], "sarah@example.com")
			quick_buf_set(app.draft_subject_buf[:], "M7 compose smoke")
			quick_buf_set(app.draft_body[:], "Hello from the compose smoke test.")
			compose_send(&app)
			app.view = .Activity
		}
	}
	defer {
		app_messages_destroy(&app)
		if len(app.rules) > 0 do store.rule_rows_destroy(&app.rules)
		if len(app.rule_history) > 0 do store.rule_version_rows_destroy(&app.rule_history)
		if len(app.events) > 0 do store.agent_event_rows_destroy(&app.events)
		if len(app.notifications) > 0 do store.notification_rows_destroy(&app.notifications)
		quick_editor_destroy(&app.quick)
		settings_editor_destroy(&app.settings)
		mailconfig.destroy(&app.mail_config)
		delete(app.data_dir)
		delete(app.account_name)
		delete(app.account_address)
		delete(app.search_query)
		delete(app.label_filter)
		for label in app.labels do delete(label)
		delete(app.labels)
		if len(app.thread_rows) > 0 do store.message_details_destroy(app.thread_rows)
		store.attachment_rows_destroy(&app.selected_attachments)
		store.identity_rows_destroy(&app.identities)
		store.outbox_rows_destroy(&app.outbox)
		store.draft_rows_destroy(&app.drafts)
		for path in app.draft_attachments do delete(path)
		delete(app.draft_attachments)
		delete(app.outbox_note)
		if len(app.session_choices) > 0 do agent.session_rows_destroy(&app.session_choices)
		if len(app.account_choices) > 0 do store.account_rows_destroy(app.account_choices)
		agent_result_clear(&app.agent_result)
		agent_sources_clear(&app.agent_sources)
		agent_harness_stop(&app)
		if app.server_watch != nil do ssh.watch_destroy(app.server_watch)
		delete(app.watch_note)
		markdown.image_viewer_close(&app.agent_image_viewer)
		markdown.image_cache_destroy(&app.agent_image_cache)
		ui.sel_destroy(&app.reader_sel)
		delete(app.reader_link_press_url)
		agent.mail_tool_state_destroy(&app.agent_tool_state)
		mimail_file_picker_destroy(&app.file_picker)
		for path in app.agent_attachments do delete(path)
		delete(app.agent_attachments)
		if app.proofread_job != nil do proofread_job_destroy(app.proofread_job)
		delete(app.draft_suggestion)
		delete(app.agent_rule_id)
		delete(app.agent_rule_name)
		delete(app.agent_rule_source)
		delete(app.draft_created_by)
		delete(app.brief_body)
		delete(app.brief_model)
		delete(app.brief_note)
		delete(app.brief_prev_body)
		delete(app.brief_prev_model)
		delete(app.brief_prev_date)
		delete(app.brief_day)
		delete(app.agent_note)
		delete(app.agent_session_path)
		delete(app.agent_session_title)
		delete(app.draft_note)
		delete(app.draft_subject)
		delete(app.draft_in_reply_to)
		delete(app.draft_references)
		if len(os.get_env("MIMAIL_KEEP_TEMP", context.temp_allocator)) == 0 {
			os.remove_all(fmt.tprintf("/tmp/mimail-html-%d", os.get_pid()))
			os.remove_all(fmt.tprintf("/tmp/mimail-attachments-%d", os.get_pid()))
		}
		if app.store_ready do store.store_close(&app.db)
	}

	shot := os.get_env("MIMAIL_SCREENSHOT", context.allocator)
	shot_wait_idle := len(os.get_env("MIMAIL_SCREENSHOT_WAIT_IDLE", context.temp_allocator)) > 0
	frames := 0
	for !glfw.WindowShouldClose(win) {
		glfw.PollEvents()
		fw, fh, frame_ok := ui.window_new_frame(&win_state)
		if !frame_ok do continue

		ui.mi_io_display_size(&app.width, &app.height)
		app.mouse = ui.igGetMousePos()
		app.dt = min(ui.mi_io_dt(), 0.1)

		mimail_frame(&app)
		draw_mimail_image_viewer(&app)
		draw_compose_overlay(&app)
		draw_proofread_overlay(&app)
		draw_mail_model_menu(&app)
		ui.window_present(&win_state, true)
		free_all(context.temp_allocator)

		frames += 1
		if len(shot) > 0 && frames >= 3 && (!shot_wait_idle || !app.agent_running) {
			ui.capture_framebuffer(fw, fh, shot)
			break
		}
	}
}
