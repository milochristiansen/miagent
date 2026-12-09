// The mail host functions exposed to psychoscript. Stored rules and (later) the
// interactive agent share this surface. There is deliberately no send, purge,
// shell, or credential method here.
package mailhost

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"
import code_runtime "../../code-runtime/odin"
import store "../store"

Undo_Kind :: enum {
	Archive,
	Trash,
	Read,
	Priority,
	Label,
}

Undo_Action :: struct {
	kind:          Undo_Kind,
	message_id:    i64,
	label:         string,
	priority:      string,
	source:        string,
	reason:        string,
	had_previous:  bool,
	previous_bool: bool,
}

Host_Call :: struct {
	name:   string,
	args:   string,
	result: string,
}

Host :: struct {
	st:         ^store.Store,
	account_id: i64,
	run_id:     string,
	rule_id:    string,
	actions:    [dynamic]Undo_Action,
	calls:      [dynamic]Host_Call,
	last_error: string,
	allocator:  runtime.Allocator,
	dry_run:    bool,
	allow_meta: bool,
	rule_test_cb: Rule_Test_Callback,
	rule_test_user_data: rawptr,
}

Rule_Test_Callback :: proc(user_data: rawptr, rule_source: string, limit: int) -> (body, err: string)

host_init :: proc(st: ^store.Store, account_id: i64, run_id, rule_id: string, dry_run := false, allow_meta := false) -> Host {
	allocator := context.allocator
	return Host{
		dry_run = dry_run,
		allow_meta = allow_meta,
		st = st,
		account_id = account_id,
		run_id = strings.clone(run_id, allocator),
		rule_id = strings.clone(rule_id, allocator),
		actions = make([dynamic]Undo_Action, 0, 8, allocator),
		calls = make([dynamic]Host_Call, 0, 16, allocator),
		allocator = allocator,
	}
}

host_destroy :: proc(h: ^Host) {
	undo_action_destroy_all(h)
	for &call in h.calls {
		delete(call.name, h.allocator)
		delete(call.args, h.allocator)
		delete(call.result, h.allocator)
	}
	delete(h.calls)
	delete(h.actions)
	delete(h.run_id, h.allocator)
	delete(h.rule_id, h.allocator)
	delete(h.last_error, h.allocator)
	h^ = {}
}

undo_action_destroy :: proc(a: ^Undo_Action, allocator: runtime.Allocator) {
	delete(a.label, allocator)
	delete(a.priority, allocator)
	delete(a.source, allocator)
	delete(a.reason, allocator)
	a^ = {}
}

undo_action_destroy_all :: proc(h: ^Host) {
	for &a in h.actions do undo_action_destroy(&a, h.allocator)
	clear(&h.actions)
}

callback :: proc "c" (
	ctx: rawptr,
	name: cstring,
	args_json: cstring,
	out: [^]u8,
	out_cap: uintptr,
) -> i64 {
	context = runtime.default_context()
	h := cast(^Host)ctx
	if h == nil do return -1
	context.allocator = h.allocator
	method := string(name)
	raw_args := string(args_json)
	result, err := dispatch(h, method, raw_args)
	if len(err) > 0 {
		delete(result)
		delete(err)
		return -1
	}
	defer delete(result)
	append(&h.calls, Host_Call{
		name = strings.clone(method, h.allocator),
		args = strings.clone(raw_args, h.allocator),
		result = strings.clone(result, h.allocator),
	})
	return code_runtime.host_write(out, out_cap, result)
}

dispatch :: proc(h: ^Host, method, raw_args: string) -> (result: string, err: string) {
	args_value, parse_err := json.parse_string(raw_args)
	if parse_err != nil do return "", "invalid host arguments"
	defer json.destroy_value(args_value)
	args, ok := args_value.(json.Array)
	if !ok do return "", "host arguments must be an array"

	switch method {
	case "mail.getMessage":
		id, id_ok := message_id(arg(args, 0))
		if !id_ok do return "", "getMessage: invalid id"
		row, found, rerr := store.store_get_message(h.st, id)
		if len(rerr) > 0 do return "", rerr
		if !found do return "", "getMessage: not found"
		defer store.message_detail_destroy(&row)
		obj := message_object(row)
		return marshal_object(obj)
	case "mail.search":
		query := jstr(arg(args, 0))
		rows, rerr := store.store_search(h.st, query, 50)
		if len(rerr) > 0 do return "", rerr
		defer store.message_rows_destroy(&rows)
		arr := make(json.Array, 0, len(rows))
		for row in rows do append(&arr, row_object(row))
		return marshal_array(arr)
	case "mail.getThread":
		thread_id, tid_ok := message_id(arg(args, 0))
		if !tid_ok do return "", "getThread: invalid thread id"
		rows, rerr := store.store_thread_messages(h.st, thread_id)
		if len(rerr) > 0 do return "", rerr
		defer store.message_details_destroy(rows)
		obj := make(json.Object)
		obj_set(&obj, "id", json.Integer(thread_id))
		arr := make(json.Array, 0, len(rows))
		for row in rows do append(&arr, message_object(row))
		obj_set(&obj, "messages", arr)
		return marshal_object(obj)
	case "mail.listAccounts":
		row, found, rerr := store.store_get_account(h.st, h.account_id)
		if len(rerr) > 0 do return "", rerr
		if !found do return "[]", ""
		defer store.account_row_destroy(&row)
		arr := make(json.Array, 0, 1)
		obj := make(json.Object)
		obj_set(&obj, "id", json.Integer(row.id))
		obj_set(&obj, "address", json.String(strings.clone(row.address)))
		obj_set(&obj, "display_name", json.String(strings.clone(row.display_name)))
		append(&arr, obj)
		return marshal_array(arr)
	case "mail.listLabels":
		labels, lerr := store.store_list_labels(h.st)
		if len(lerr) > 0 do return "", lerr
		defer {
			for &label in labels do delete(label)
			delete(labels)
		}
		arr := make(json.Array, 0, len(labels))
		for label in labels do append(&arr, json.String(strings.clone(label)))
		return marshal_array(arr)
	case "mail.getBrief":
		obj := make(json.Object)
		obj_set(&obj, "body_md", json.String(strings.clone("")))
		return marshal_object(obj)
	case "mail.explainPriority":
		id, id_ok := message_id(arg(args, 0))
		if !id_ok do return "", "explainPriority: invalid id"
		priority, source, reason, found, perr := store.store_get_priority(h.st, id)
		defer {
			delete(priority)
			delete(source)
			delete(reason)
		}
		if len(perr) > 0 do return "", perr
		obj := make(json.Object)
		obj_set(&obj, "found", json.Boolean(found))
		obj_set(&obj, "priority", json.String(strings.clone(priority)))
		obj_set(&obj, "source", json.String(strings.clone(source)))
		obj_set(&obj, "reason", json.String(strings.clone(reason)))
		return marshal_object(obj)
	case "mail.label":
		id, id_ok := message_id(arg(args, 0))
		if !id_ok do return "", "label: invalid id"
		labels, labels_ok := arg(args, 1).(json.Array)
		if !labels_ok do return "", "label: expected an array of labels"
		for value in labels {
			label := jstr(value)
			if len(label) == 0 do continue
			had, herr := store.store_message_has_label(h.st, id, label)
			if len(herr) > 0 do return "", herr
			if !h.dry_run {
				if aerr := store.store_apply_label(h.st, id, label); len(aerr) > 0 do return "", aerr
			}
			if !had do append(&h.actions, Undo_Action{kind = .Label, message_id = id, label = strings.clone(label)})
		}
		return ok_object(id)
	case "mail.archive":
		id, id_ok := message_id(arg(args, 0))
		if !id_ok do return "", "archive: invalid id"
		row, found, rerr := store.store_get_message(h.st, id)
		if len(rerr) > 0 do return "", rerr
		if !found do return "", "archive: not found"
		defer store.message_detail_destroy(&row)
		if !row.is_archived {
			if !h.dry_run {
				if aerr := store.store_set_archived(h.st, id, true); len(aerr) > 0 do return "", aerr
			}
			append(&h.actions, Undo_Action{kind = .Archive, message_id = id})
		}
		return ok_object(id)
	case "mail.markRead":
		id, id_ok := message_id(arg(args, 0))
		if !id_ok do return "", "markRead: invalid id"
		row, found, rerr := store.store_get_message(h.st, id)
		if len(rerr) > 0 do return "", rerr
		if !found do return "", "markRead: not found"
		defer store.message_detail_destroy(&row)
		if !row.is_read {
			if !h.dry_run {
				if aerr := store.store_set_read(h.st, id, true); len(aerr) > 0 do return "", aerr
			}
			append(&h.actions, Undo_Action{kind = .Read, message_id = id, previous_bool = false, had_previous = true})
		}
		return ok_object(id)
	case "mail.moveToTrash":
		id, id_ok := message_id(arg(args, 0))
		if !id_ok do return "", "moveToTrash: invalid id"
		row, found, rerr := store.store_get_message(h.st, id)
		if len(rerr) > 0 do return "", rerr
		if !found do return "", "moveToTrash: not found"
		defer store.message_detail_destroy(&row)
		if !row.is_trashed {
			if !h.dry_run {
				if aerr := store.store_set_trashed(h.st, id, true); len(aerr) > 0 do return "", aerr
			}
			append(&h.actions, Undo_Action{kind = .Trash, message_id = id})
		}
		return ok_object(id)
	case "mail.setPriority":
		id, id_ok := message_id(arg(args, 0))
		priority := jstr(arg(args, 1))
		if !id_ok || len(priority) == 0 do return "", "setPriority: expected id and priority"
		previous, previous_source, previous_reason, had, perr := store.store_get_priority(h.st, id)
		defer {
			delete(previous)
			delete(previous_source)
			delete(previous_reason)
		}
		if len(perr) > 0 do return "", perr
		if !h.dry_run {
			if aerr := store.store_set_priority(h.st, id, priority, "script", "rule"); len(aerr) > 0 do return "", aerr
		}
		append(&h.actions, Undo_Action{
			kind = .Priority, message_id = id,
			priority = strings.clone(previous), source = strings.clone(previous_source),
			reason = strings.clone(previous_reason), had_previous = had,
		})
		return ok_object(id)
	case "mail.createLabel":
		label := jstr(arg(args, 0))
		if len(label) == 0 do return "", "createLabel: empty name"
		if !h.dry_run {
			if aerr := store.store_create_label(h.st, label); len(aerr) > 0 do return "", aerr
		}
		obj := make(json.Object)
		obj_set(&obj, "ok", json.Boolean(true))
		obj_set(&obj, "name", json.String(strings.clone(label)))
		return marshal_object(obj)
	case "mail.createDraft":
		input, input_ok := arg(args, 0).(json.Object)
		if !input_ok do return "", "createDraft: expected an object"
		thread_id, _ := message_id(jget(input, "thread_id"))
		subject := jstr(jget(input, "subject"))
		body := jstr(jget(input, "body_text"))
		if len(body) == 0 do body = jstr(jget(input, "body"))
		id: i64
		if !h.dry_run {
			derr: string
			id, derr = store.store_create_draft(h.st, h.account_id, thread_id, subject, body, "agent")
			if len(derr) > 0 do return "", derr
		}
		obj := make(json.Object)
		obj_set(&obj, "ok", json.Boolean(true))
		obj_set(&obj, "id", json.Integer(id))
		obj_set(&obj, "status", json.String(strings.clone("draft")))
		return marshal_object(obj)
	case "mail.draftReply":
		thread_id, tid_ok := message_id(arg(args, 0))
		opts, opts_ok := arg(args, 1).(json.Object)
		if !tid_ok || !opts_ok do return "", "draftReply: expected thread id and options"
		info, ierr := store.store_thread_info(h.st, thread_id)
		if len(ierr) > 0 do return "", ierr
		defer store.thread_info_destroy(&info)
		subject := info.found ? fmt.aprintf("Re: %s", info.subject_norm) : "Re:"
		defer delete(subject)
		body := jstr(jget(opts, "body_text"))
		if len(body) == 0 do body = jstr(jget(opts, "body"))
		id: i64
		if !h.dry_run {
			derr: string
			id, derr = store.store_create_draft(h.st, h.account_id, thread_id, subject, body, "agent")
			if len(derr) > 0 do return "", derr
		}
		obj := make(json.Object)
		obj_set(&obj, "ok", json.Boolean(true))
		obj_set(&obj, "id", json.Integer(id))
		obj_set(&obj, "status", json.String(strings.clone("draft")))
		return marshal_object(obj)
	case "mail.saveProgram":
		if !h.allow_meta do return "", "saveProgram is agent-only"
		name := jstr(arg(args, 0))
		source := jstr(arg(args, 1))
		trigger := jstr(arg(args, 2))
		if len(name) == 0 || len(source) == 0 do return "", "saveProgram: name and source are required"
		if len(trigger) == 0 do trigger = "ingest"
		id := slugify(fmt.tprintf("agent-%s", name))
		defer delete(id)
		uerr := store.store_upsert_rule(h.st, store.Rule_Row{
			id = id, name = name, engine = "program", trigger = trigger,
			runtime = "psychoscript", enabled = false, sort_order = 100,
			authority = "floor", source = source, version = 1, author = "agent",
		})
		if len(uerr) > 0 do return "", uerr
		obj := make(json.Object)
		obj_set(&obj, "ok", json.Boolean(true))
		obj_set(&obj, "id", json.String(strings.clone(id)))
		obj_set(&obj, "enabled", json.Boolean(false))
		return marshal_object(obj)
	case "mail.updateProgram":
		if !h.allow_meta do return "", "updateProgram is agent-only"
		id := jstr(arg(args, 0))
		source := jstr(arg(args, 1))
		if len(id) == 0 || len(source) == 0 do return "", "updateProgram: id and source are required"
		existing, found, gerr := store.store_get_rule_by_id(h.st, id)
		if len(gerr) > 0 do return "", gerr
		if !found do return "", "updateProgram: rule not found"
		defer store.rule_row_destroy(&existing)
		existing.source = source
		existing.enabled = false
		existing.author = "agent"
		if uerr := store.store_upsert_rule(h.st, existing); len(uerr) > 0 do return "", uerr
		return ok_object(0)
	case "mail.saveModelPolicy":
		if !h.allow_meta do return "", "saveModelPolicy is agent-only"
		name := jstr(arg(args, 0))
		instruction := jstr(arg(args, 1))
		if len(name) == 0 || len(instruction) == 0 do return "", "saveModelPolicy: name and instruction are required"
		id := slugify(fmt.tprintf("policy-%s", name))
		defer delete(id)
		def_obj := make(json.Object)
		obj_set(&def_obj, "instruction", json.String(strings.clone(instruction)))
		definition, derr := json.marshal(def_obj)
		json.destroy_value(def_obj)
		if derr != nil do return "", "encoding model policy failed"
		defer delete(definition)
		uerr := store.store_upsert_rule(h.st, store.Rule_Row{
			id = id, name = name, engine = "model", trigger = "ingest",
			runtime = "none", enabled = true, sort_order = 100,
			authority = "hint", definition = string(definition), source = "",
			version = 1, author = "agent",
		})
		if len(uerr) > 0 do return "", uerr
		obj := make(json.Object)
		obj_set(&obj, "ok", json.Boolean(true))
		obj_set(&obj, "id", json.String(strings.clone(id)))
		return marshal_object(obj)
	case "mail.enableRule", "mail.disableRule":
		if !h.allow_meta do return "", "rule enable/disable is agent-only"
		id := jstr(arg(args, 0))
		if len(id) == 0 do return "", "enableRule/disableRule: id is required"
		if uerr := store.store_set_rule_enabled(h.st, id, method == "mail.enableRule"); len(uerr) > 0 do return "", uerr
		obj := make(json.Object)
		obj_set(&obj, "ok", json.Boolean(true))
		obj_set(&obj, "id", json.String(strings.clone(id)))
		obj_set(&obj, "enabled", json.Boolean(method == "mail.enableRule"))
		return marshal_object(obj)
	case "mail.runRuleTests":
		if !h.allow_meta do return "", "runRuleTests is agent-only"
		if h.rule_test_cb == nil do return "", "runRuleTests is not configured"
		subject := jstr(arg(args, 0))
		if len(subject) == 0 do return "", "runRuleTests: rule id or source is required"
		limit := int(jint(arg(args, 1)))
		if limit <= 0 do limit = 20
		return h.rule_test_cb(h.rule_test_user_data, subject, limit)
	case "mail.explainRule":
		if !h.allow_meta do return "", "explainRule is agent-only"
		id := jstr(arg(args, 0))
		row, found, gerr := store.store_get_rule_by_id(h.st, id)
		if len(gerr) > 0 do return "", gerr
		if !found do return "", "explainRule: rule not found"
		defer store.rule_row_destroy(&row)
		obj := make(json.Object)
		obj_set(&obj, "id", json.String(strings.clone(row.id)))
		obj_set(&obj, "name", json.String(strings.clone(row.name)))
		obj_set(&obj, "engine", json.String(strings.clone(row.engine)))
		obj_set(&obj, "trigger", json.String(strings.clone(row.trigger)))
		obj_set(&obj, "authority", json.String(strings.clone(row.authority)))
		obj_set(&obj, "enabled", json.Boolean(row.enabled))
		obj_set(&obj, "version", json.Integer(row.version))
		obj_set(&obj, "runs", json.Integer(row.runs))
		obj_set(&obj, "matches", json.Integer(row.matches))
		obj_set(&obj, "errors", json.Integer(row.errors))
		obj_set(&obj, "source", json.String(strings.clone(row.source)))
		obj_set(&obj, "test_summary", json.String(strings.clone(row.test_summary)))
		return marshal_object(obj)
	case "mail.listRules":
		rules, rerr := store.store_list_ingest_rules(h.st)
		if len(rerr) > 0 do return "", rerr
		defer store.rule_rows_destroy(&rules)
		arr := make(json.Array, 0, len(rules))
		for rule in rules {
			obj := make(json.Object)
			obj_set(&obj, "id", json.String(strings.clone(rule.id)))
			obj_set(&obj, "name", json.String(strings.clone(rule.name)))
			obj_set(&obj, "authority", json.String(strings.clone(rule.authority)))
			append(&arr, obj)
		}
		return marshal_array(arr)
	}
	return "", fmt.aprintf("unknown host function %s", method)
}

// host_undo_all reverses the mutations made by one run in reverse order.
host_undo_all :: proc(h: ^Host) -> string {
	for i := len(h.actions) - 1; i >= 0; i -= 1 {
		a := h.actions[i]
		switch a.kind {
		case .Archive:
			if err := store.store_set_archived(h.st, a.message_id, false); len(err) > 0 do return err
		case .Trash:
			if err := store.store_set_trashed(h.st, a.message_id, false); len(err) > 0 do return err
		case .Read:
			if err := store.store_set_read(h.st, a.message_id, a.previous_bool); len(err) > 0 do return err
		case .Label:
			if err := store.store_remove_label(h.st, a.message_id, a.label); len(err) > 0 do return err
		case .Priority:
			if a.had_previous {
				if err := store.store_set_priority(h.st, a.message_id, a.priority, a.source, a.reason); len(err) > 0 do return err
			} else {
				if err := store.store_delete_decision(h.st, a.message_id); len(err) > 0 do return err
			}
		}
		undo_action_destroy(&h.actions[i], h.allocator)
	}
	clear(&h.actions)
	return ""
}

host_calls_json :: proc(h: ^Host) -> string {
	arr := make(json.Array, 0, len(h.calls))
	for call in h.calls {
		obj := make(json.Object)
		obj_set(&obj, "name", json.String(strings.clone(call.name, h.allocator)))
		obj_set(&obj, "args", json.String(strings.clone(call.args, h.allocator)))
		obj_set(&obj, "result", json.String(strings.clone(call.result, h.allocator)))
		append(&arr, obj)
	}
	data, err := json.marshal(arr)
	json.destroy_value(arr)
	if err != nil do return strings.clone("[]")
	defer delete(data)
	return strings.clone(string(data), h.allocator)
}

undo_kind_name :: proc(kind: Undo_Kind) -> string {
	switch kind {
	case .Archive: return "archive"
	case .Trash: return "trash"
	case .Read: return "read"
	case .Priority: return "priority"
	case .Label: return "label"
	}
	return ""
}

host_undo_json :: proc(h: ^Host) -> string {
	arr := make(json.Array, 0, len(h.actions))
	for action in h.actions {
		obj := make(json.Object)
		obj_set(&obj, "kind", json.String(strings.clone(undo_kind_name(action.kind), h.allocator)))
		obj_set(&obj, "message_id", json.Integer(action.message_id))
		if len(action.label) > 0 do obj_set(&obj, "label", json.String(strings.clone(action.label, h.allocator)))
		if len(action.priority) > 0 do obj_set(&obj, "priority", json.String(strings.clone(action.priority, h.allocator)))
		if len(action.source) > 0 do obj_set(&obj, "source", json.String(strings.clone(action.source, h.allocator)))
		if len(action.reason) > 0 do obj_set(&obj, "reason", json.String(strings.clone(action.reason, h.allocator)))
		obj_set(&obj, "had_previous", json.Boolean(action.had_previous))
		obj_set(&obj, "previous_bool", json.Boolean(action.previous_bool))
		append(&arr, obj)
	}
	data, err := json.marshal(arr)
	json.destroy_value(arr)
	if err != nil do return strings.clone("[]", h.allocator)
	defer delete(data)
	return strings.clone(string(data), h.allocator)
}

// apply_undo_json reverses a persisted host_undo_json batch. The actions are
// applied in reverse order, exactly like the in-memory undo log.
apply_undo_json :: proc(st: ^store.Store, data: string) -> string {
	if len(data) == 0 do return ""
	value, err := json.parse_string(data)
	if err != nil do return "invalid undo token"
	defer json.destroy_value(value)
	arr, ok := value.(json.Array)
	if !ok do return "invalid undo token"
	for i := len(arr) - 1; i >= 0; i -= 1 {
		obj, obj_ok := arr[i].(json.Object)
		if !obj_ok do continue
		id, id_ok := message_id(jget(obj, "message_id"))
		if !id_ok do continue
		switch jstr(jget(obj, "kind")) {
		case "archive":
			if e := store.store_set_archived(st, id, false); len(e) > 0 do return e
		case "trash":
			if e := store.store_set_trashed(st, id, false); len(e) > 0 do return e
		case "read":
			if e := store.store_set_read(st, id, jbool(jget(obj, "previous_bool"))); len(e) > 0 do return e
		case "label":
			if e := store.store_remove_label(st, id, jstr(jget(obj, "label"))); len(e) > 0 do return e
		case "priority":
			if jbool(jget(obj, "had_previous")) {
				if e := store.store_set_priority(st, id,
					jstr(jget(obj, "priority")), jstr(jget(obj, "source")), jstr(jget(obj, "reason"))); len(e) > 0 do return e
			} else {
				if e := store.store_delete_decision(st, id); len(e) > 0 do return e
			}
		}
	}
	return ""
}

// --- JSON helpers ----------------------------------------------------------

obj_set :: proc(o: ^json.Object, key: string, value: json.Value) {
	o[strings.clone(key)] = value
}

arg :: proc(args: json.Array, index: int) -> json.Value {
	if index < 0 || index >= len(args) do return nil
	return args[index]
}

jstr :: proc(v: json.Value) -> string {
	#partial switch x in v {
	case json.String: return string(x)
	case: return ""
	}
}

jint :: proc(v: json.Value) -> i64 {
	#partial switch x in v {
	case json.Integer: return i64(x)
	case json.Float: return i64(x)
	case: return 0
	}
}

jfloat :: proc(v: json.Value) -> f32 {
	#partial switch x in v {
	case json.Float: return f32(x)
	case json.Integer: return f32(x)
	case: return 0
	}
}

jbool :: proc(v: json.Value) -> bool {
	#partial switch x in v {
	case json.Boolean: return bool(x)
	case: return false
	}
}

jget :: proc(o: json.Object, key: string) -> json.Value {
	if v, ok := o[key]; ok do return v
	return nil
}

message_id :: proc(v: json.Value) -> (i64, bool) {
	#partial switch x in v {
	case json.Integer: return i64(x), true
	case json.String:
		value, ok := strconv.parse_i64(string(x))
		return value, ok
	case json.Float:
		return i64(x), true
	}
	return 0, false
}

party_object_from_values :: proc(name, address: string) -> json.Object {
	obj := make(json.Object)
	domain := ""
	if at := strings.index(address, "@"); at >= 0 do domain = address[at + 1:]
	obj_set(&obj, "name", json.String(strings.clone(name)))
	obj_set(&obj, "address", json.String(strings.clone(address)))
	obj_set(&obj, "domain", json.String(strings.clone(domain)))
	return obj
}

party_object_from_json :: proc(raw: string) -> json.Object {
	value, err := json.parse_string(raw)
	if err != nil do return party_object_from_values("", "")
	defer json.destroy_value(value)
	arr, ok := value.(json.Array)
	if !ok || len(arr) == 0 do return party_object_from_values("", "")
	obj, obj_ok := arr[0].(json.Object)
	if !obj_ok do return party_object_from_values("", "")
	return party_object_from_values(jstr(jget(obj, "name")), jstr(jget(obj, "address")))
}

parties_object :: proc(raw: string) -> json.Array {
	value, err := json.parse_string(raw)
	arr := make(json.Array, 0, 1)
	if err != nil do return arr
	defer json.destroy_value(value)
	values, ok := value.(json.Array)
	if !ok do return arr
	for v in values {
		obj, obj_ok := v.(json.Object)
		if !obj_ok do continue
		append(&arr, party_object_from_values(jstr(jget(obj, "name")), jstr(jget(obj, "address"))))
	}
	return arr
}

message_object :: proc(row: store.Message_Detail) -> json.Object {
	obj := make(json.Object)
	obj_set(&obj, "id", json.Integer(row.id))
	obj_set(&obj, "thread_id", json.Integer(row.thread_id))
	obj_set(&obj, "subject", json.String(strings.clone(row.subject)))
	obj_set(&obj, "snippet", json.String(strings.clone(row.snippet)))
	obj_set(&obj, "body_text", json.String(strings.clone(row.body_text)))
	obj_set(&obj, "received_at", json.Integer(row.received_at))
	obj_set(&obj, "is_read", json.Boolean(row.is_read))
	obj_set(&obj, "is_archived", json.Boolean(row.is_archived))
	obj_set(&obj, "is_trashed", json.Boolean(row.is_trashed))
	obj_set(&obj, "has_attachments", json.Boolean(row.has_attachments))
	obj_set(&obj, "from", party_object_from_json(row.from_json))
	obj_set(&obj, "to", parties_object(row.to_json))
	obj_set(&obj, "cc", parties_object(row.cc_json))
	return obj
}

row_object :: proc(row: store.Message_Row) -> json.Object {
	obj := make(json.Object)
	obj_set(&obj, "id", json.Integer(row.id))
	obj_set(&obj, "thread_id", json.Integer(row.thread_id))
	obj_set(&obj, "subject", json.String(strings.clone(row.subject)))
	obj_set(&obj, "snippet", json.String(strings.clone(row.snippet)))
	obj_set(&obj, "received_at", json.Integer(row.received_at))
	obj_set(&obj, "is_read", json.Boolean(row.is_read))
	obj_set(&obj, "priority", json.String(strings.clone(row.priority)))
	obj_set(&obj, "from", party_object_from_json(row.from_json))
	return obj
}

ok_object :: proc(id: i64) -> (string, string) {
	obj := make(json.Object)
	obj_set(&obj, "ok", json.Boolean(true))
	obj_set(&obj, "id", json.Integer(id))
	return marshal_object(obj)
}

marshal_object :: proc(obj: json.Object) -> (string, string) {
	data, err := json.marshal(obj)
	json.destroy_value(obj)
	if err != nil do return "", "json marshal failed"
	defer delete(data)
	return strings.clone(string(data)), ""
}

marshal_array :: proc(arr: json.Array) -> (string, string) {
	data, err := json.marshal(arr)
	json.destroy_value(arr)
	if err != nil do return "", "json marshal failed"
	defer delete(data)
	return strings.clone(string(data)), ""
}

slugify :: proc(value: string) -> string {
	b := strings.builder_make()
	last_dash := false
	for c in value {
		alnum := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
		if alnum {
			strings.write_byte(&b, u8(c))
			last_dash = false
		} else if !last_dash && strings.builder_len(b) > 0 {
			strings.write_byte(&b, '-')
			last_dash = true
		}
	}
	out := strings.to_string(b)
	if len(out) == 0 {
		delete(out)
		return strings.clone("agent-rule")
	}
	return out
}

// function_docs is the model-facing signature reference. It is generated from
// the same host surface the callback enforces.
function_docs :: proc() -> string {
	return `mail.search(query, options?) -> {id,subject,from,snippet,received_at,priority}[]
mail.getMessage(messageId) -> {id,thread_id,subject,body_text,from,to,cc,facts...}
mail.getThread(threadId) -> {id,messages[]}
mail.listAccounts() -> {id,address,display_name}[]
mail.listLabels() -> string[]
mail.listRules() -> {id,name,authority}[]
mail.getBrief() -> {body_md}
mail.explainPriority(messageId) -> {found,priority,source,reason}
mail.label(messageId, labels[]) -> {ok,id}
mail.archive(messageId) -> {ok,id}
mail.markRead(messageId) -> {ok,id}
mail.moveToTrash(messageId) -> {ok,id}   // reversible trash only
mail.setPriority(messageId, priority) -> {ok,id}
mail.createLabel(name) -> {ok,name}
mail.createDraft({thread_id?,subject?,body_text?}) -> {ok,id,status}
mail.draftReply(threadId, {body_text?}) -> {ok,id,status}
mail.saveProgram(name, source, trigger?) -> {ok,id,enabled:false}
mail.updateProgram(id, source) -> {ok}
mail.saveModelPolicy(name, instruction) -> {ok,id}
mail.enableRule(id) / mail.disableRule(id) -> {ok,id,enabled}
mail.runRuleTests(ruleIdOrSource, limit?) -> {summary,matched,errors}
mail.explainRule(id) -> {id,name,engine,trigger,authority,enabled,source,...}
No send, purge, shell, HTTP, or file I/O functions exist.`
}
