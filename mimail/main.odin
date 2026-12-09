// MiMail: the mail frontend over the shared agent/UI core. This first skeleton
// proves the second consumer of shared/ui and shared/markdown; the store,
// Maildir source, and agent host functions land in later milestones.
package main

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
import gl "vendor:OpenGL"
import markdown "../shared/markdown"
import ui "../shared/ui"
import agent "./agent"
import brief "./brief"
import ingest "./ingest"
import mailconfig "./config"
import rules "./rules"
import notify "./notify"
import quickrule "./quickrule"
import store "./store"
import triage "./triage"
import turnview "../shared/turnview"

WIN_W :: i32(1440)
WIN_H :: i32(900)
RAIL_W :: f32(224)
LIST_W :: f32(360)
UI_PX :: f32(15.0)
SMALL_PX :: f32(12.0)
TINY_PX :: f32(10.5)
MONO_PX :: f32(14.0)

View :: enum {
	Daily,
	Mail,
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
	{.Agent, "Agent"},
	{.Rules, "Rules"},
	{.Activity, "Activity"},
	{.Settings, "Settings"},
}

Ui_Message :: struct {
	id:        i64,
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
}

DEMO_MESSAGES := [?]Ui_Message{
	{
		sender = "Sarah Chen",
		address = "sarah@northstar.dev",
		subject = "Contract redlines - final before 3pm",
		snippet = "Two changes: 2.1 is fine if we drop the audit clause; 7.5 stays exactly only...",
		time = "10:42",
		unread = true,
		body = `Hi Milo,

Two changes, and then I think we are done:

- **Section 2.1** is fine if we drop the audit clause.
- **Section 7.5** stays exactly as written.

If you can approve both by 3pm, we can execute today. Otherwise it slips to Friday.

Thanks,
Sarah

---

**Attachments:** contract-redlines-v4.pdf · 1.2 MB
`,
	},
	{
		sender = "Bilal Kaya",
		address = "bilal@uptime.dev",
		subject = "Re: Uptime report - step-change in our data",
		snippet = "Graphs look good. The 16:9 numbers are the only ones that matter. Ship it.",
		time = "09:18",
		unread = true,
		body = `Milo,

The graphs look good. The 16:9 numbers are the only ones that matter for the board deck.

Ship it.

Bilal
`,
	},
	{
		sender = "GitHub",
		address = "notifications@github.com",
		subject = "[mimail] PR #42: add Maildir ingest",
		snippet = "CI is green. Two approvals. The retention policy test still needs a real filesystem...",
		time = "Yesterday",
		unread = false,
		body = `**PR #42** is ready for review.

- Maildir scan + sync ledger
- Duplicate collapse on raw SHA-256
- Archive hand-off stub

CI: green. Approvals: 2.
`,
	},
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
	data_dir:    string,
	account_name: string,
	brief_body:  string,
	brief_model: string,
	brief_note:  string,
	agent_view:  turnview.Conversation_View,
	agent_input: [2048]u8,
	agent_note:  string,
	agent_session_path: string,
	agent_session_title: string,
	agent_title_edit: bool,
	agent_title_buf: [128]u8,
	agent_context_enabled: bool,
	agent_running: bool,
	agent_job: ^Agent_Job,
	agent_draft_id: i64,
	draft_editor_open: bool,
	draft_subject: string,
	draft_body: [4096]u8,
	draft_note: string,
}

Agent_Job :: struct {
	thread:     ^thread.Thread,
	mutex:      sync.Mutex,
	done:       bool,
	discard:    bool,
	turn:       agent.Turn,
	err:        string,
	st:         ^store.Store,
	account_id: i64,
	session_path: string,
	project_dir: string,
	prompt:     string,
	context_json: string,
}

agent_worker :: proc(job: ^Agent_Job) {
	turn, err := agent.run_turn_in_path(job.st, job.account_id, job.session_path,
		job.project_dir, job.prompt, job.context_json)
	sync.mutex_lock(&job.mutex)
	job.turn = turn
	job.err = err
	job.done = true
	sync.mutex_unlock(&job.mutex)
}

agent_job_destroy :: proc(job: ^Agent_Job, destroy_turn: bool) {
	if job.thread != nil {
		thread.join(job.thread)
		thread.destroy(job.thread)
	}
	delete(job.project_dir)
	delete(job.session_path)
	delete(job.prompt)
	delete(job.context_json)
	if destroy_turn do agent.turn_destroy(&job.turn)
	if len(job.err) > 0 do delete(job.err)
	free(job)
}

poll_agent :: proc(app: ^Mimail_App) {
	job := app.agent_job
	if job == nil do return
	done := false
	sync.mutex_lock(&job.mutex)
	done = job.done
	sync.mutex_unlock(&job.mutex)
	if !done do return

	turn := job.turn
	err := job.err
	discard := job.discard
	job.turn = {}
	job.err = ""
	app.agent_job = nil
	app.agent_running = false
	agent_job_destroy(job, false)

	if discard {
		agent.turn_destroy(&turn)
		delete(err)
		turnview.view_add_note(&app.agent_view, "Agent turn cancelled.")
		return
	}
	if len(err) > 0 {
		turnview.view_add_error(&app.agent_view, err)
		delete(err)
	} else {
		if len(turn.explanation) > 0 {
			turnview.view_append(&app.agent_view, turnview.View_Message{
				kind = .Assistant, text = turn.explanation, name = "MiMail",
			})
		}
		if len(turn.program) > 0 {
			turnview.view_append(&app.agent_view, turnview.View_Message{
				kind = .Tool, name = "psychoscript", args = turn.program,
				stdout = turn.host_calls_json,
				status = len(turn.error) > 0 ? .Failed : .Ok,
				code = turn.host_calls,
			})
		}
		if len(turn.error) > 0 {
			turnview.view_add_error(&app.agent_view, turn.error)
		} else {
			turnview.view_add_note(&app.agent_view, fmt.tprintf("Ran %d host call%s.",
				turn.host_calls, turn.host_calls == 1 ? "" : "s"))
			if len(turn.result_json) > 0 {
				summary := turn.result_json
				if len(summary) > 240 do summary = summary[:240]
				turnview.view_add_note(&app.agent_view, fmt.tprintf("Result: %s", summary))
				app.agent_draft_id = extract_draft_id(turn.result_json)
				if app.agent_draft_id > 0 do load_agent_draft(app)
			}
		}
	}
	agent.turn_destroy(&turn)
	load_messages(app)
	load_events(app)
	load_notifications(app)
}

ui_message_clone :: proc(m: Ui_Message) -> Ui_Message {
	return Ui_Message{
		id = m.id,
		thread_id = m.thread_id,
		sender = strings.clone(m.sender),
		address = strings.clone(m.address),
		subject = strings.clone(m.subject),
		snippet = strings.clone(m.snippet),
		body = strings.clone(m.body),
		time = strings.clone(m.time),
		unread = m.unread,
		priority = strings.clone(m.priority),
		priority_source = strings.clone(m.priority_source),
		priority_reason = strings.clone(m.priority_reason),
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

seed_demo_store :: proc(st: ^store.Store) -> string {
	account, err := store.store_insert_account(st, store.Account_Input{
		address = "milo@northstar.dev",
		display_name = "Milo",
		domain = "northstar.dev",
		color = "#81a2be",
		inbox_path = "/tmp/mimail-demo/Inbox",
		archive_path = "/tmp/mimail-demo/archive",
	})
	if len(err) > 0 do return err

	to_json := `[{"name":"Milo","address":"milo@northstar.dev"}]`
	now := time.to_unix_seconds(time.now())
	for msg, i in DEMO_MESSAGES {
		from_json := strings.concatenate({`[{"name":"`, msg.sender, `","address":"`, msg.address, `"}]`})
		thread, terr := store.store_insert_thread(st, store.Thread_Input{
			account_id = account,
			subject_norm = msg.subject,
			last_message_at = now - i64(i) * 3600,
			message_count = 1,
			unread_count = msg.unread ? 1 : 0,
		})
		if len(terr) > 0 do return terr
		_, _, merr := store.store_insert_message(st, store.Message_Input{
			account_id = account,
			thread_id = thread,
			raw_sha256 = fmt.tprintf("demo-%d", i),
			raw_path = fmt.tprintf("/tmp/mimail-demo/raw/demo-%d.eml", i),
			subject = msg.subject,
			from_json = from_json,
			to_json = to_json,
			received_at = now - i64(i) * 3600,
			snippet = msg.snippet,
			body_text = msg.body,
			from_text = fmt.tprintf("%s %s", msg.sender, msg.address),
			to_text_ = "Milo milo@northstar.dev",
			is_read = !msg.unread,
		})
		delete(from_json)
		if len(merr) > 0 do return merr
	}
	return ""
}

load_messages :: proc(app: ^Mimail_App) {
	if app.messages != nil do app_messages_destroy(app)
	app.messages = make([dynamic]Ui_Message, 0, 8)
	if app.store_ready {
		account, aerr := store.store_first_account(&app.db)
		if len(aerr) > 0 {
			delete(aerr)
		} else {
			app.account_id = account
			if account_row, found, aerr := store.store_get_account(&app.db, account); len(aerr) == 0 && found {
				delete(app.account_name)
				app.account_name = strings.clone(account_row.display_name)
				store.account_row_destroy(&account_row)
			} else if len(aerr) > 0 {
				delete(aerr)
			}
			rows, ierr := store.store_inbox(&app.db, account, 100)
			defer store.message_rows_destroy(&rows)
			if len(ierr) == 0 {
				for row in rows {
					// Take ownership of the row projections directly; the rows
					// themselves are freed by message_rows_destroy below.
					name, address := parse_sender(row.from_json)
					append(&app.messages, Ui_Message{
						id = row.id,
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
					})
				}
			} else {
				fmt.eprintln("mimail inbox:", ierr)
				delete(ierr)
			}
		}
	}
	if len(app.messages) == 0 {
		for msg in DEMO_MESSAGES do append(&app.messages, ui_message_clone(msg))
	}
}

capture :: proc(w, h: i32, path: string) {
	px := make([]u8, int(w) * int(h) * 4, context.temp_allocator)
	gl.ReadPixels(0, 0, w, h, gl.RGBA, gl.UNSIGNED_BYTE, raw_data(px))
	f, err := os.create(path)
	if err != nil {
		fmt.eprintln("screenshot:", err)
		return
	}
	defer os.close(f)
	fmt.fprintf(f, "P6\n%d %d\n255\n", w, h)
	row := make([]u8, int(w) * 3, context.temp_allocator)
	for y := int(h) - 1; y >= 0; y -= 1 {
		for x := 0; x < int(w); x += 1 {
			i := (y * int(w) + x) * 4
			row[x * 3 + 0] = px[i + 0]
			row[x * 3 + 1] = px[i + 1]
			row[x * 3 + 2] = px[i + 2]
		}
		os.write(f, row)
	}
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
	if len(app.brief_body) > 0 {
		delete(app.brief_body)
		delete(app.brief_model)
		app.brief_body = ""
		app.brief_model = ""
	}
	if !app.store_ready do return
	body, model, found, err := brief.cached(&app.db)
	if len(err) > 0 {
		fmt.eprintln("mimail brief:", err)
		delete(err)
		delete(body)
		delete(model)
		return
	}
	if found {
		app.brief_body = body
		app.brief_model = model
	} else {
		delete(body)
		delete(model)
	}
}

generate_daily_brief :: proc(app: ^Mimail_App) {
	name := len(app.account_name) > 0 ? app.account_name : "there"
	body, model, err := brief.generate_and_save(&app.db, app.account_id, name, app.data_dir)
	if len(err) > 0 {
		delete(app.brief_note)
		delete(app.agent_session_title)
		delete(app.agent_session_path)
		delete(app.agent_note)
		delete(app.draft_subject)
		delete(app.draft_note)
		if job := app.agent_job; job != nil {
			sync.mutex_lock(&job.mutex)
			job.discard = true
			sync.mutex_unlock(&job.mutex)
			agent_job_destroy(job, true)
			app.agent_job = nil
		}
		turnview.view_destroy(&app.agent_view)
		app.brief_note = err
		return
	}
	delete(app.brief_body)
	delete(app.brief_model)
	app.brief_body = body
	app.brief_model = model
	delete(app.brief_note)
	app.brief_note = strings.clone("Brief generated.")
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
}

draw_daily :: proc(app: ^Mimail_App, list: ^ui.ImDrawList) {
	th := app.th
	f := app.f
	x := RAIL_W
	w := app.width - x
	h := app.height
	ui.panel(list, ui.rect(x, 0, w, h), th.bg, 0)
	ui.text_font(list, f.ui, 24, x + 28, 20, th.fg, "Daily")
	ui.text_font(list, f.ui, SMALL_PX, x + 28, 54, th.fg_faint,
		"Deterministic cards from SQLite, with optional model prose.")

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

	if len(app.brief_body) == 0 {
		ui.text_font(list, f.ui, 14, x + 28, 116, th.fg_dim,
			"No brief yet. Generate one after ingest and triage.")
		return
	}
	if len(app.brief_model) > 0 {
		ui.text_font(list, f.ui, TINY_PX, x + w - 170, 58, th.fg_faint, fmt.tprintf("prose: %s", app.brief_model))
	}
	_ = markdown.draw_markdown(list, f.ui, f.mono, 14.5, x + 28, 108, w - 56, th, app.brief_body, th.fg)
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
		app.view = .Mail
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
	labels := [?]struct {
		name: string,
		col:  ui.Color,
	}{
		{"Personal", th.green},
		{"Work", th.cyan},
		{"OSS", th.magenta},
		{"Finance", th.yellow},
		{"Travel", th.accent},
	}
	for label in labels {
		ui.dot(list, 24, y + 5, 3.5, label.col)
		ui.text_font(list, f.ui, 13, 36, y - 1, th.fg_dim, label.name)
		y += 24
	}

	// Account footer.
	card := ui.rect(12, h - 66, RAIL_W - 24, 50)
	ui.panel(list, card, th.bg_raised, 7, th.border_soft, 1)
	ui.dot(list, card.x + 16, card.y + 18, 4, th.green)
	ui.text_font(list, f.ui, 12.5, card.x + 28, card.y + 10, th.fg, "milo@northstar.dev")
	ui.text_font(list, f.ui, TINY_PX, card.x + 28, card.y + 29, th.fg_faint, "Synced 2m ago")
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
	}
	ui.text_font(list, f.ui, 20, x + 20, 20, th.fg, title)
	unread := 0
	for msg in app.messages do if msg.unread do unread += 1
	ui.text_font(list, f.ui, SMALL_PX, x + 20, 50, th.fg_faint,
		fmt.tprintf("%d unread · %d in view", unread, len(app.messages)))

	// Search field.
	search := ui.rect(x + 20, 76, LIST_W - 40, 30)
	ui.panel(list, search, th.bg_raised, 6, th.border_soft, 1)
	ui.glyph_search(list, search.x + 15, search.y + search.h * 0.5, 7, th.fg_faint)
	ui.text_font(list, f.ui, 12.5, search.x + 28, search.y + 8, th.fg_faint, "Search mail")

	y := f32(124)
	for msg, i in app.messages {
		row := ui.rect(x, y, LIST_W, 86)
		if ui.hit(ui.zstr(fmt.tprintf("##msg-%d", i)), row) {
			if app.selected != i do app.why_open = false
			app.selected = i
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
		ui.text_elided(list, f.ui, 11.5, row.x + 18, row.y + 53, LIST_W - 36, th.fg_faint, msg.snippet)
		ui.rule(list, row.x + 18, row.x + LIST_W - 18, row.y + 85, th.border_soft)
		y += 86
	}
	if len(app.messages) == 0 {
		ui.text_font(list, f.ui, 13, x + 20, 150, th.fg_faint, "No mail yet.")
	}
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

	// Toolbar.
	tb_y := f32(14)
	bx := x + 20
	for label in ([]string{"Reply", "Forward", "Archive", "Delete"}) {
		tw, _ := ui.measure(f.ui, 11.5, label)
		bw := tw + 20
		r := ui.rect(bx, tb_y, bw, 26)
		if ui.button(list, ui.zstr(fmt.tprintf("##tool-%s", label)), r, label, f.ui, 11.5,
			th.fg_dim, th.bg_raised, th.bg_hover, th.bg_active, 5, th.border_soft) {
			// Actions land with the mail store.
		}
		bx += bw + 6
	}
	if ui.button(list, ui.zstr("##ask-agent"), ui.rect(bx, tb_y, 86, 26), "Ask agent", f.ui, 11.5,
		th.fg, th.accent, th.accent_hi, th.accent_hi, 5) {
		app.view = .Agent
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

	ui.rule(list, x + 24, x + w - 24, 164, th.border_soft)

	body_w := w - 64
	_ = markdown.draw_markdown(list, f.ui, f.mono, 15.0, x + 32, 184, body_w, th, msg.body, th.fg)

	// Result-card slot reserved for the agent: a quiet footer hint for now.
	hint := ui.rect(x + 24, h - 54, w - 48, 36)
	ui.panel(list, hint, ui.alpha(th.bg_raised, 0.8), 6, th.border_soft, 1)
	ui.text_font(list, f.ui, 11.5, hint.x + 12, hint.y + 11, th.fg_faint,
		"Agent actions and saved rules render here in M4-M6.")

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
}

draw_activity :: proc(app: ^Mimail_App, list: ^ui.ImDrawList) {
	th := app.th
	f := app.f
	x := RAIL_W
	w := app.width - x
	h := app.height
	ui.panel(list, ui.rect(x, 0, w, h), th.bg, 0)
	ui.text_font(list, f.ui, 24, x + 28, 20, th.fg, "Activity")
	ui.text_font(list, f.ui, SMALL_PX, x + 28, 54, th.fg_faint,
		"Every rule and agent run, with a reversible action log.")

	if len(app.events) == 0 {
		ui.text_font(list, f.ui, 14, x + 28, 110, th.fg_dim, "No agent activity yet.")
		return
	}

	undo_id: i64 = 0
	y := f32(92)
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
	ui.text_font(list, f.ui, SMALL_PX, x + 28, 54, th.fg_faint,
		"Stored psychoscript programs. Every run is audited and reversible.")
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

agent_context_json :: proc(app: ^Mimail_App) -> string {
	obj := make(json.Object)
	obj_set_json(&obj, "account_id", json.Integer(app.account_id))
	if app.agent_context_enabled && app.selected >= 0 && app.selected < len(app.messages) {
		msg := &app.messages[app.selected]
		if msg.id > 0 {
			obj_set_json(&obj, "message_id", json.String(fmt.aprintf("%d", msg.id)))
			obj_set_json(&obj, "thread_id", json.String(fmt.aprintf("%d", msg.thread_id)))
			obj_set_json(&obj, "subject", json.String(strings.clone(msg.subject)))
			obj_set_json(&obj, "sender", json.String(strings.clone(msg.sender)))
			obj_set_json(&obj, "priority", json.String(strings.clone(msg.priority)))
		}
	}
	data, err := json.marshal(obj)
	json.destroy_value(obj)
	if err != nil do return strings.clone("{}")
	defer delete(data)
	return strings.clone(string(data))
}

extract_draft_id :: proc(body: string) -> i64 {
	value, err := json.parse_string(body)
	if err != nil do return 0
	defer json.destroy_value(value)
	root, ok := value.(json.Object)
	if !ok do return 0
	result, rok := root["value"].(json.Object)
	if !rok do return 0
	#partial switch v in result["draftId"] {
	case json.Integer: return i64(v)
	case json.String:
		n, pok := strconv.parse_i64(string(v))
		if pok do return n
	case:
	}
	return 0
}

load_agent_draft :: proc(app: ^Mimail_App) {
	if app.agent_draft_id <= 0 do return
	row, found, err := store.store_get_draft(&app.db, app.agent_draft_id)
	if len(err) > 0 {
		delete(app.draft_note)
		app.draft_note = err
		return
	}
	if !found do return
	defer store.draft_row_destroy(&row)
	delete(app.draft_subject)
	app.draft_subject = strings.clone(row.subject)
	app.draft_body = {}
	quick_buf_set(app.draft_body[:], row.body_text)
}

load_agent_session :: proc(app: ^Mimail_App) {
	if len(app.agent_session_path) == 0 do return
	items, err := agent.session_items(app.agent_session_path)
	if len(err) > 0 {
		delete(app.agent_note)
		app.agent_note = err
		return
	}
	turnview.view_clear_messages(&app.agent_view)
	turnview.view_load_history(&app.agent_view, items, app.agent_session_path)
	agent.session_items_destroy(items)
}

ensure_agent_session :: proc(app: ^Mimail_App) {
	if len(app.agent_session_path) > 0 do return
	if latest, found, err := agent.session_latest(); len(err) > 0 {
		delete(app.agent_note)
		app.agent_note = err
		return
	} else if found {
		delete(app.agent_session_path)
		delete(app.agent_session_title)
		app.agent_session_path = strings.clone(latest.path)
		app.agent_session_title = agent.session_title(latest.path)
		load_agent_session(app)
		return
	}
	info, nerr := agent.session_new()
	if len(nerr) > 0 {
		delete(app.agent_note)
		app.agent_note = nerr
		return
	}
	app.agent_session_path = info.path
	app.agent_session_title = info.name
	turnview.view_clear_messages(&app.agent_view)
}

new_agent_session :: proc(app: ^Mimail_App) {
	turnview.view_clear_messages(&app.agent_view)
	delete(app.agent_session_path)
	delete(app.agent_session_title)
	app.agent_session_path = ""
	app.agent_session_title = ""
	app.agent_draft_id = 0
	app.draft_editor_open = false
	delete(app.agent_note)
	app.agent_note = ""
	ensure_agent_session(app)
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

submit_agent :: proc(app: ^Mimail_App) {
	prompt := strings.trim_space(quick_buf_string(app.agent_input[:]))
	if len(prompt) == 0 || !app.store_ready || app.agent_running do return
	ensure_agent_session(app)
	app.agent_draft_id = 0
	delete(app.draft_subject)
	app.draft_subject = ""
	turnview.view_add_user(&app.agent_view, prompt)
	if len(app.agent_session_title) == 0 || strings.has_prefix(app.agent_session_title, "session-") {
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
	ctx_json := agent_context_json(app)
	job := new(Agent_Job)
	job.st = &app.db
	job.account_id = app.account_id
	job.session_path = strings.clone(app.agent_session_path)
	job.project_dir = strings.clone(app.data_dir)
	job.prompt = strings.clone(prompt)
	job.context_json = ctx_json
	job.thread = thread.create_and_start_with_poly_data(job, agent_worker)
	if job.thread == nil {
		delete(job.project_dir); delete(job.session_path); delete(job.prompt); delete(job.context_json); free(job)
		turnview.view_add_error(&app.agent_view, "Could not start agent worker")
		return
	}
	app.agent_job = job
	app.agent_running = true
	app.agent_input = {}
}

draw_agent :: proc(app: ^Mimail_App, list: ^ui.ImDrawList) {
	th := app.th
	f := app.f
	x := RAIL_W
	w := app.width - x
	h := app.height
	ui.panel(list, ui.rect(x, 0, w, h), th.bg, 0)
	ui.text_font(list, f.ui, 24, x + 24, 18, th.fg, "Agent")
	if len(app.agent_session_title) > 0 {
		if ui.button(list, ui.zstr("##agent-session-title"), ui.rect(x + 108, 22, 190, 22),
			app.agent_session_title, f.ui, 11, th.fg_faint, th.bg_panel, th.bg_hover, th.bg_active, 4, th.border_soft) {
			app.agent_title_edit = true
			quick_buf_set(app.agent_title_buf[:], app.agent_session_title)
		}
	}
	if app.agent_title_edit {
		quick_input("##agent-title", app.agent_title_buf[:], x + 108, 52, 190)
		if ui.button(list, ui.zstr("##agent-title-save"), ui.rect(x + 304, 52, 54, 24), "Save", f.ui, 10.5,
			th.bg, th.accent, th.accent_hi, th.accent_hi, 4) {
			title := quick_buf_string(app.agent_title_buf[:])
			if info, err := agent.session_rename(app.agent_session_path, title); len(err) > 0 {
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
		if ui.button(list, ui.zstr("##agent-title-cancel"), ui.rect(x + 364, 52, 60, 24), "Close", f.ui, 10.5,
			th.fg_dim, th.bg_panel, th.bg_hover, th.bg_active, 4, th.border_soft) {
			app.agent_title_edit = false
		}
	}
	ui.text_font(list, f.ui, 11, x + 24, 50, th.fg_faint, "In-process code mode · mail.* host functions")
	if ui.button(list, ui.zstr("##agent-new-session"), ui.rect(x + w - 240, 18, 108, 26), "New session", f.ui, 11,
		th.fg, th.bg_raised, th.bg_hover, th.bg_active, 5, th.border_soft) {
		new_agent_session(app)
	}
	if ui.button(list, ui.zstr("##agent-export"), ui.rect(x + w - 124, 18, 100, 26), "Export", f.ui, 11,
		th.fg, th.bg_raised, th.bg_hover, th.bg_active, 5, th.border_soft) {
		export_agent_session(app)
	}
	if app.agent_running {
		ui.text_font(list, f.ui, 11, x + w - 330, 25, th.yellow, "Agent is thinking…")
		if ui.button(list, ui.zstr("##agent-cancel"), ui.rect(x + w - 350, 18, 100, 26), "Cancel", f.ui, 11,
			th.fg, th.bg_raised, th.bg_hover, th.bg_active, 5, th.border_soft) {
			if job := app.agent_job; job != nil {
				sync.mutex_lock(&job.mutex)
				job.discard = true
				sync.mutex_unlock(&job.mutex)
			}
			delete(app.agent_note)
			app.agent_note = strings.clone("Cancelling after the current model call…")
		}
	}
	if len(app.agent_note) > 0 {
		ui.text_font(list, f.ui, 10.5, x + 24, 66, th.fg_dim, app.agent_note)
	}

	ctx_w := f32(300)
	ctx_rect := ui.rect(x + 16, 80, ctx_w, h - 170)
	ui.panel(list, ctx_rect, th.bg_panel, 8, th.border_soft, 1)
	ui.text_font(list, f.ui, TINY_PX, ctx_rect.x + 14, ctx_rect.y + 12, th.fg_faint, "CONTEXT")
	if app.agent_context_enabled && app.selected >= 0 && app.selected < len(app.messages) {
		if ui.button(list, ui.zstr("##agent-drop-context"), ui.rect(ctx_rect.x + ctx_rect.w - 32, ctx_rect.y + 8, 22, 20), "x", f.ui, 10,
			th.red, th.bg_raised, th.bg_hover, th.bg_active, 4, th.border_soft) {
			app.agent_context_enabled = false
		}
	}
	cy := ctx_rect.y + 34
	if app.agent_context_enabled && app.selected >= 0 && app.selected < len(app.messages) {
		msg := &app.messages[app.selected]
		ui.text_font(list, f.ui, 13, ctx_rect.x + 14, cy, th.fg, msg.sender)
		cy += 18
		ui.text_wrapped(list, f.ui, 12, ctx_rect.x + 14, cy, ctx_rect.w - 28, th.fg_dim, msg.subject)
		cy += 48
		ui.text_font(list, f.ui, 10, ctx_rect.x + 14, cy, th.fg_faint,
			fmt.tprintf("%s · %s", msg.priority, msg.time))
	} else {
		ui.text_font(list, f.ui, 12, ctx_rect.x + 14, cy, th.fg_dim, "No message selected")
	}
	cy = ctx_rect.y + 150
	ui.text_font(list, f.ui, TINY_PX, ctx_rect.x + 14, cy, th.fg_faint, "CAN DO")
	cy += 18
	ui.text_wrapped(list, f.ui, 10.5, ctx_rect.x + 14, cy, ctx_rect.w - 28, th.fg_dim,
		"search · read · run code · draft · label · archive · snooze · write & test rules")
	cy += 70
	ui.text_font(list, f.ui, TINY_PX, ctx_rect.x + 14, cy, th.fg_faint, "CANNOT")
	cy += 18
	ui.text_wrapped(list, f.ui, 10.5, ctx_rect.x + 14, cy, ctx_rect.w - 28, th.red,
		"send mail · permanently delete · host shell · fetch URLs · file I/O")

	chat_x := ctx_rect.x + ctx_rect.w + 16
	chat_w := app.width - chat_x - 20
	composer_h := f32(92)
	composer_y := h - composer_h - 16
	draft_card_y := composer_y - 78
	clip_bottom := app.agent_draft_id > 0 ? draft_card_y - 8 : composer_y - 8
	ui.mi_clip_push(list, chat_x, 74, chat_x + chat_w, clip_bottom)
	y := f32(80)
	for msg in app.agent_view.messages {
		switch msg.kind {
		case .User:
			_, text_h := ui.measure(f.ui, 12.5, msg.text, chat_w - 28)
			card_h := text_h + 20
			ui.panel(list, ui.rect(chat_x, y, chat_w, card_h), th.bg_raised, 6, th.border_soft, 1)
			ui.text_wrapped(list, f.ui, 12.5, chat_x + 14, y + 10, chat_w - 28, th.fg, msg.text)
			y += card_h + 8
		case .Assistant:
			ui.text_font(list, f.ui, 11, chat_x + 4, y, th.accent, "agent")
			y += 16
			y += _text_height(msg.text, chat_w - 20)
			_ = markdown.draw_markdown(list, f.ui, f.mono, 13.5, chat_x + 4, y, chat_w - 20, th, msg.text, th.fg)
			y += 14
		case .Tool:
			head := ui.rect(chat_x, y, chat_w, 24)
			ui.panel(list, head, th.bg_panel, 5, th.border_soft, 1)
			ui.text_font(list, f.mono, 10.5, head.x + 10, head.y + 6, th.fg_dim,
				fmt.tprintf("CODE · %d host call%s", msg.code, msg.code == 1 ? "" : "s"))
			y += 24
			lines := strings.split(msg.args, "\n")
			defer delete(lines)
			code_h := min(f32(len(lines) * 15 + 12), 200)
			ui.panel(list, ui.rect(chat_x, y, chat_w, code_h), th.bg_deep, 5, th.border_soft, 1)
			ly := y + 6
			for line, i in lines {
				if i >= 12 do break
				ui.text_font(list, f.mono, 10.5, chat_x + 10, ly, th.fg_dim, line)
				ly += 15
			}
			y += code_h + 8
			if len(msg.stdout) > 0 {
				ui.text_font(list, f.mono, 9.5, chat_x + 6, y, th.fg_faint, "host-call trace recorded")
				y += 16
			}
			y += 8
		case .Error:
			card_h := ui.text_wrapped(list, f.ui, 11.5, chat_x + 12, y + 8, chat_w - 24, th.red, msg.text) + 16
			ui.panel(list, ui.rect(chat_x, y, chat_w, card_h), ui.alpha(th.red, 0.10), 6, ui.alpha(th.red, 0.35), 1)
			y += card_h + 8
		case .Note:
			ui.text_font(list, f.ui, 10.5, chat_x + 4, y, th.fg_faint, msg.text)
			y += 18
		case .Reasoning:
			ui.text_font(list, f.ui, 10.5, chat_x + 4, y, th.fg_faint, "reasoning hidden")
			y += 16
		}
	}
	ui.mi_clip_pop(list)

	if app.agent_draft_id > 0 {
		ui.panel(list, ui.rect(chat_x, draft_card_y, chat_w, 70), th.bg_raised, 7, ui.alpha(th.accent, 0.45), 1)
		ui.text_font(list, f.mono, 10, chat_x + 12, draft_card_y + 9, th.accent, "DRAFT · not sent")
		ui.text_elided(list, f.ui, 12.5, chat_x + 12, draft_card_y + 26, chat_w - 140, th.fg,
			len(app.draft_subject) > 0 ? app.draft_subject : "(no subject)")
		ui.text_elided(list, f.mono, 10, chat_x + 12, draft_card_y + 45, chat_w - 140, th.fg_faint,
			quick_buf_string(app.draft_body[:]))
		if ui.button(list, ui.zstr("##open-draft"), ui.rect(chat_x + chat_w - 112, draft_card_y + 20, 100, 28), "Open draft", f.ui, 11,
			th.fg, th.bg_panel, th.bg_hover, th.bg_active, 5, th.border_soft) {
			app.draft_editor_open = true
		}
	}

	ui.panel(list, ui.rect(chat_x, composer_y, chat_w, composer_h), th.bg_panel, 7, th.border_soft, 1)
	ui.text_font(list, f.ui, 10.5, chat_x + 12, composer_y + 10, th.fg_faint,
		"Ask about this message, or ask the agent to act. Enter runs; writes return undo tokens.")
	ui.mi_set_cursor_screen(chat_x + 10, composer_y + 30)
	ui.igSetNextItemWidth(chat_w - 120)
	submit := ui.igInputText(ui.zstr("##agent-input"), &app.agent_input[0], uint(len(app.agent_input)),
		ui.INPUT_TEXT_ENTER_RETURNS_TRUE, nil, nil)
	if ui.button(list, ui.zstr("##agent-run"), ui.rect(chat_x + chat_w - 100, composer_y + 30, 88, 28),
		app.agent_running ? "Running" : "Run", f.ui, 11.5,
		app.agent_running ? th.fg_faint : th.bg,
		app.agent_running ? th.bg_panel : th.accent,
		th.bg_hover, th.bg_active, 5) || (submit && !app.agent_running) {
		submit_agent(app)
	}

	if app.draft_editor_open && app.agent_draft_id > 0 {
		modal := ui.rect(x + (w - 620) * 0.5, 70, 620, 500)
		ui.panel(list, modal, th.bg_panel, 10, th.border, 1)
		ui.text_font(list, f.ui, 18, modal.x + 20, modal.y + 16, th.fg, "Draft · not sent")
		ui.text_font(list, f.ui, 11, modal.x + 20, modal.y + 40, th.fg_faint,
			"Saving updates the local draft. Sending is user-only and lands in M7.")
		ui.text_font(list, f.ui, 12, modal.x + 20, modal.y + 70, th.fg_dim, "Subject")
		ui.text_font(list, f.ui, 13, modal.x + 90, modal.y + 69, th.fg,
			len(app.draft_subject) > 0 ? app.draft_subject : "(no subject)")
		ui.mi_set_cursor_screen(modal.x + 20, modal.y + 96)
		ui.igInputTextMultiline(ui.zstr("##draft-body"), &app.draft_body[0], uint(len(app.draft_body)),
			ui.ImVec2{modal.w - 40, 320}, ui.ImGuiInputTextFlags(0), nil, nil)
		if ui.button(list, ui.zstr("##draft-save"), ui.rect(modal.x + 20, modal.y + modal.h - 44, 120, 30), "Save draft", f.ui, 12,
			th.bg, th.accent, th.accent_hi, th.accent_hi, 6) {
			body := quick_buf_string(app.draft_body[:])
			if err := store.store_update_draft(&app.db, app.agent_draft_id, body); len(err) > 0 {
				delete(app.draft_note)
				app.draft_note = err
			} else {
				delete(app.draft_note)
				app.draft_note = strings.clone("Draft saved.")
				app.draft_editor_open = false
			}
		}
		if ui.button(list, ui.zstr("##draft-close"), ui.rect(modal.x + 150, modal.y + modal.h - 44, 90, 30), "Close", f.ui, 12,
			th.fg_dim, th.bg_raised, th.bg_hover, th.bg_active, 6, th.border_soft) {
			app.draft_editor_open = false
		}
		if len(app.draft_note) > 0 {
			ui.text_font(list, f.ui, 11, modal.x + 260, modal.y + modal.h - 36, th.fg_dim, app.draft_note)
		}
	}
}

_text_height :: proc(text: string, width: f32) -> f32 {
	lines := strings.count(text, "\n") + 1
	return f32(lines) * 18
}

draw_settings :: proc(app: ^Mimail_App, list: ^ui.ImDrawList) {
	th := app.th
	f := app.f
	x := RAIL_W
	w := app.width - x
	h := app.height
	ui.panel(list, ui.rect(x, 0, w, h), th.bg, 0)
	ui.text_font(list, f.ui, 24, x + 28, 20, th.fg, "Settings")
	ui.text_font(list, f.ui, SMALL_PX, x + 28, 54, th.fg_faint,
		"Mail-specific settings live in ~/.config/miagent/mimail/config.json.")

	q := &app.settings
	card := ui.rect(x + 24, 92, min(f32(560), w - 48), 270)
	ui.panel(list, card, th.bg_panel, 8, th.border_soft, 1)
	ui.text_font(list, f.ui, 15, card.x + 18, card.y + 14, th.fg, "Notifications")
	ui.text_font(list, f.ui, 11, card.x + 18, card.y + 36, th.fg_faint,
		"System notifications use notify-send. In-app toasts are always shown.")

	y := card.y + 64
	quick_toggle(list, "##set-system-notify", card.x + 18, y, &q.system_notifications, "System", f.ui, th)
	y += 44
	ui.text_font(list, f.ui, 12, card.x + 18, y + 5, th.fg_dim, "Quiet start")
	quick_input("##set-quiet-start", q.quiet_start[:], card.x + 130, y, 120)
	ui.text_font(list, f.ui, 12, card.x + 270, y + 5, th.fg_dim, "Quiet end")
	quick_input("##set-quiet-end", q.quiet_end[:], card.x + 360, y, 120)
	ui.text_font(list, f.ui, 10, card.x + 18, y + 32, th.fg_faint, "HH:MM, local time. Leave both empty to disable quiet hours.")
	y += 74
	if ui.button(list, ui.zstr("##settings-save"), ui.rect(card.x + 18, y, 130, 30), "Save settings", f.ui, 12,
		th.bg, th.accent, th.accent_hi, th.accent_hi, 6) {
		cfg := mailconfig.Mail_Config{
			system_notifications = q.system_notifications,
			quiet_start = strings.clone(quick_buf_string(q.quiet_start[:])),
			quiet_end = strings.clone(quick_buf_string(q.quiet_end[:])),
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
}

draw_placeholder :: proc(app: ^Mimail_App, list: ^ui.ImDrawList) {
	th := app.th
	f := app.f
	x := RAIL_W + LIST_W
	w := app.width - x
	title := "Daily"
	switch app.view {
	case .Daily: title = "Daily brief"
	case .Agent: title = "Agent"
	case .Rules: title = "Rules"
	case .Activity: title = "Activity"
	case .Settings: title = "Settings"
	case .Mail: title = "Mail"
	}
	ui.text_font(list, f.ui, 24, x + 32, 72, th.fg, title)
	ui.text_font(list, f.ui, 14, x + 32, 116, th.fg_dim,
		"Shell landed. Store, Maildir ingest, triage, and the agent land in M1-M6.")
}

mimail_frame :: proc(app: ^Mimail_App) {
	poll_agent(app)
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
	}
	draw_notifications(app, list)
}

main :: proc() {
	platform := os.get_env("MIMAIL_GLFW_PLATFORM", context.temp_allocator)
	if len(platform) == 0 do platform = os.get_env("MIAGENT_GLFW_PLATFORM", context.temp_allocator)
	switch platform {
	case "x11": glfw.InitHint(glfw.PLATFORM, glfw.PLATFORM_X11)
	case "wayland": glfw.InitHint(glfw.PLATFORM, glfw.PLATFORM_WAYLAND)
	}
	if !glfw.Init() {
		fmt.eprintln("mimail: failed to initialize GLFW")
		return
	}
	defer glfw.Terminate()

	glfw.WindowHint(glfw.CONTEXT_VERSION_MAJOR, 3)
	glfw.WindowHint(glfw.CONTEXT_VERSION_MINOR, 3)
	glfw.WindowHint(glfw.OPENGL_PROFILE, glfw.OPENGL_CORE_PROFILE)
	glfw.WindowHint(glfw.SAMPLES, 0)
	win := glfw.CreateWindow(WIN_W, WIN_H, "MiMail", nil, nil)
	if win == nil {
		fmt.eprintln("mimail: failed to create window")
		return
	}
	defer glfw.DestroyWindow(win)
	glfw.MakeContextCurrent(win)
	glfw.SwapInterval(1)
	glfw.SetWindowSizeLimits(win, 900, 600, glfw.DONT_CARE, glfw.DONT_CARE)
	gl.load_up_to(3, 3, glfw.gl_set_proc_address)

	ctx := ui.igCreateContext(nil)
	defer ui.igDestroyContext(ctx)
	ui.mi_io_setup(nil)
	ui.mi_style_apply(1.0)
	if !ui.ImGui_ImplGlfw_InitForOpenGL(cast(^ui.GLFWwindow)win, true) {
		fmt.eprintln("mimail: failed to initialize the GLFW backend")
		return
	}
	defer ui.ImGui_ImplGlfw_Shutdown()
	if !ui.ImGui_ImplOpenGL3_Init("#version 330 core") {
		fmt.eprintln("mimail: failed to initialize the OpenGL3 backend")
		return
	}
	defer ui.ImGui_ImplOpenGL3_Shutdown()

	theme, theme_note := ui.theme_config_load()
	defer ui.terminal_theme_destroy(&theme)
	th := ui.theme_init(theme)
	ui.theme_apply_imgui(th)
	if len(theme_note) > 0 {
		fmt.eprintln("mimail theme:", theme_note)
		delete(theme_note)
	}

	mono_px := MONO_PX
	if theme.font_size > 0 {
		mono_px = math.round(clamp(theme.font_size * (96.0 / 72.0) * 1.25, 10.0, 32.0))
	}
	ui_px := ui.ui_text_px(UI_PX)
	ui_font := ui.load_font(ui.FONT_REGULAR[:], ui_px)
	ui.merge_fallback(ui_font, ui.FONT_SYMBOL[:], ui_px)
	ui.merge_emoji(ui_font, theme, ui_px)

	mono := ui.load_font_path(ui.theme_font_path(theme, false), mono_px)
	if mono == nil do mono = ui.load_font(ui.FONT_MONO[:], mono_px)
	ui.merge_fallback(mono, ui.FONT_NERD[:], mono_px)
	ui.merge_fallback(mono, ui.FONT_SYMBOL[:], mono_px)
	ui.merge_emoji(mono, theme, mono_px)
	if ui_font != nil do ui.mi_font_set_default(ui_font)

	app := Mimail_App{
		th = th,
		f = ui.Fonts{ui = ui_font, mono = mono, ui_size = ui_px, mono_size = mono_px},
		view = .Mail,
		selected = 0,
		agent_context_enabled = true,
	}
	switch strings.to_lower(os.get_env("MIMAIL_VIEW", context.temp_allocator)) {
	case "daily": app.view = .Daily
	case "agent": app.view = .Agent
	case "rules": app.view = .Rules
	case "activity": app.view = .Activity
	case "settings": app.view = .Settings
	}

	turnview.view_init(&app.agent_view)
	mail_cfg, config_note := mailconfig.load()
	app.mail_config = mail_cfg
	settings_editor_from_config(&app.settings, app.mail_config)
	if len(config_note) > 0 {
		fmt.eprintln("mimail config:", config_note)
		delete(config_note)
	}

	// Mail state is separate from MiAgent's sessions. MIMAIL_DATA_DIR is a
	// development override; the default follows the plan.
	data_dir := os.get_env("MIMAIL_DATA_DIR", context.temp_allocator)
	if len(data_dir) == 0 {
		home, _ := os.user_home_dir(context.temp_allocator)
		data_dir = fmt.tprintf("%s/.local/share/mimail", home)
	}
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
			maildir_root := os.get_env("MIMAIL_MAILDIR", context.temp_allocator)
			if len(maildir_root) > 0 {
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
							domain = "local",
							color = "#81a2be",
							inbox_path = maildir_root,
							archive_path = fmt.tprintf("%s/archive", data_dir),
						})
						if len(aerr) > 0 {
							fmt.eprintln("mimail account:", aerr)
							delete(aerr)
						}
					}
					if account > 0 {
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
			} else {
				count, cerr := store.store_account_count(&app.db)
				if len(cerr) == 0 && count == 0 {
					if serr := seed_demo_store(&app.db); len(serr) > 0 {
						fmt.eprintln("mimail seed:", serr)
						delete(serr)
					}
				} else {
					delete(cerr)
				}
			}
		}
	}
	load_messages(&app)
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
	load_daily_brief(&app)
	if len(os.get_env("MIMAIL_BRIEF", context.temp_allocator)) > 0 && app.store_ready {
		name := len(app.account_name) > 0 ? app.account_name : "there"
		body, berr := brief.generate_deterministic(&app.db, app.account_id, name)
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
		delete(app.brief_body)
		delete(app.brief_model)
		delete(app.brief_note)
		if app.store_ready do store.store_close(&app.db)
	}

	shot := os.get_env("MIMAIL_SCREENSHOT", context.allocator)
	frames := 0
	for !glfw.WindowShouldClose(win) {
		glfw.PollEvents()
		fw, fh := glfw.GetFramebufferSize(win)
		if fw <= 0 || fh <= 0 do continue

		ui.ImGui_ImplOpenGL3_NewFrame()
		ui.ImGui_ImplGlfw_NewFrame()
		ui.igNewFrame()
		ui.mi_io_display_size(&app.width, &app.height)
		app.mouse = ui.igGetMousePos()
		app.dt = min(ui.mi_io_dt(), 0.1)

		gl.Viewport(0, 0, fw, fh)
		gl.ClearColor(th.bg[0], th.bg[1], th.bg[2], 1.0)
		gl.Clear(gl.COLOR_BUFFER_BIT)

		mimail_frame(&app)
		ui.igRender()
		ui.ImGui_ImplOpenGL3_RenderDrawData(ui.igGetDrawData())
		glfw.SwapBuffers(win)
		free_all(context.temp_allocator)

		frames += 1
		if len(shot) > 0 && frames >= 3 {
			capture(fw, fh, shot)
			break
		}
	}
}
