// Stored-rule execution. A rule is a psychoscript program with the same
// mail.* host surface as the agent, minus rule/session meta-actions. Runs are
// audited and their result is merged into the decision record.
package rules

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"
import code_runtime "../../code-runtime/odin"
import mailhost "../mailhost"
import store "../store"

Party :: struct {
	name:   string `json:"name"`,
	email:  string `json:"address"`,
	domain: string `json:"domain"`,
}

Thread_Input :: struct {
	id:            i64 `json:"id"`,
	message_count: int `json:"message_count"`,
	unread_count:  int `json:"unread_count"`,
	subject_norm:  string `json:"subject_norm"`,
}

Account_Input :: struct {
	email:        string `json:"address"`,
	domain:       string `json:"domain"`,
	display_name: string `json:"display_name"`,
}

Rule_Input :: struct {
	id:              string        `json:"id"`,
	subject:         string        `json:"subject"`,
	body_text:       string        `json:"body_text"`,
	snippet:         string        `json:"snippet"`,
	from:            Party         `json:"from"`,
	to:              []Party       `json:"to"`,
	cc:              []Party       `json:"cc"`,
	list_id:         string        `json:"list_id"`,
	has_attachments: bool          `json:"has_attachments"`,
	received_at:     i64           `json:"received_at"`,
	thread:          Thread_Input  `json:"thread"`,
	account:         Account_Input `json:"account"`,
}

Rule_Run :: struct {
	rule_id:        string,
	matched:        bool,
	priority:       string,
	category:       string,
	reason:         string,
	notify:         bool,
	mute:           bool,
	error:          string,
	input_json:     string,
	output_json:    string,
	host_calls_json: string,
	host:           mailhost.Host,
}

rule_run_destroy :: proc(run: ^Rule_Run) {
	delete(run.rule_id)
	delete(run.priority)
	delete(run.category)
	delete(run.reason)
	delete(run.error)
	delete(run.input_json)
	delete(run.output_json)
	delete(run.host_calls_json)
	mailhost.host_destroy(&run.host)
	run^ = {}
}

rule_runs_destroy :: proc(runs: ^[]Rule_Run) {
	for &run in runs^ do rule_run_destroy(&run)
	delete(runs^)
	runs^ = nil
}

run_ingest_rules :: proc(st: ^store.Store, account_id, message_id: i64) -> (runs: []Rule_Run, err: string) {
	rows, rerr := store.store_list_ingest_rules(st)
	if len(rerr) > 0 do return nil, rerr
	defer store.rule_rows_destroy(&rows)

	out := make([dynamic]Rule_Run, 0, len(rows))
	for rule in rows {
		if len(rule.source) == 0 do continue
		if rule.engine != "program" && rule.engine != "quick" do continue
		run, run_err := run_rule(st, rule, account_id, message_id)
		if len(run_err) > 0 {
			run.error = run_err
		}
		append(&out, run)
	}
	return out[:], ""
}

// undo_agent_event reverses one persisted rule/agent run and clears its token so
// the same event cannot be undone twice.
undo_agent_event :: proc(st: ^store.Store, event_id: i64) -> string {
	row, found, err := store.store_get_agent_event(st, event_id)
	if len(err) > 0 do return err
	if !found do return "agent event not found"
	defer store.agent_event_row_destroy(&row)
	if len(row.undo_token) == 0 do return "event has nothing to undo"
	if uerr := mailhost.apply_undo_json(st, row.undo_token); len(uerr) > 0 do return uerr
	if cerr := store.store_clear_agent_event_undo(st, event_id); len(cerr) > 0 do return cerr
	return ""
}

run_rule :: proc(st: ^store.Store, rule: store.Rule_Row, account_id, message_id: i64) -> (run: Rule_Run, err: string) {
	message, found, merr := store.store_get_message(st, message_id)
	if len(merr) > 0 do return {}, merr
	if !found do return {}, "message not found"
	defer store.message_detail_destroy(&message)

	account, account_found, aerr := store.store_get_account(st, account_id)
	if len(aerr) > 0 do return {}, aerr
	if !account_found do return {}, "account not found"
	defer store.account_row_destroy(&account)

	thread, terr := store.store_thread_info(st, message.thread_id)
	if len(terr) > 0 do return {}, terr
	defer store.thread_info_destroy(&thread)

	input := Rule_Input{
		id = fmt.tprintf("%d", message.id),
		subject = message.subject,
		body_text = message.body_text,
		snippet = message.snippet,
		from = first_party(message.from_json),
		to = parties(message.to_json),
		cc = parties(message.cc_json),
		list_id = "",
		has_attachments = message.has_attachments,
		received_at = message.received_at,
		thread = Thread_Input{
			id = message.thread_id,
			message_count = thread.message_count,
			unread_count = thread.unread_count,
			subject_norm = thread.subject_norm,
		},
		account = Account_Input{
			email = account.address,
			domain = domain_of(account.address),
			display_name = account.display_name,
		},
	}
	defer destroy_input(&input)

	input_bytes, json_err := json.marshal(input)
	if json_err != nil do return {}, "building rule input failed"
	defer delete(input_bytes)

	run_id := fmt.tprintf("rule-%s-%d", rule.id, time.to_unix_nanoseconds(time.now()))
	run.rule_id = strings.clone(rule.id)
	run.input_json = strings.clone(string(input_bytes))
	run.host = mailhost.host_init(st, account_id, run_id, rule.id)

	vm := code_runtime.run(rule.source, run.input_json, mailhost.callback, &run.host, .Stored_Rule)
	defer code_runtime.run_result_destroy(&vm)
	if vm.err != code_runtime.Run_Error.None {
		run.error = fmt.aprintf("runtime error: %v", vm.err)
		run.output_json = strings.clone(vm.body)
		return run, ""
	}
	run.output_json = strings.clone(vm.body)
	if !parse_output(run.output_json, &run) {
		run.error = strings.clone("invalid rule result")
	}

	if run.matched && len(run.error) == 0 {
		if len(run.priority) > 0 {
			previous, previous_source, previous_reason, had_previous, _ := store.store_get_priority(st, message_id)
			if perr := store.store_set_priority(st, message_id, run.priority, "script", run.reason); len(perr) > 0 {
				run.error = perr
			} else {
				append(&run.host.actions, mailhost.Undo_Action{
					kind = .Priority,
					message_id = message_id,
					priority = previous,
					source = previous_source,
					reason = previous_reason,
					had_previous = had_previous,
				})
			}
		}
	}

	run.host_calls_json = mailhost.host_calls_json(&run.host)
	undo_token := mailhost.host_undo_json(&run.host)
	defer delete(undo_token, run.host.allocator)
	_, _ = store.store_record_agent_event(st, store.Agent_Event_Input{
		at = time.to_unix_seconds(time.now()),
		kind = "code_run",
		trigger = "ingest",
		rule_id = rule.id,
		run_id = run_id,
		source = rule.source,
		result_json = run.output_json,
		host_calls_json = run.host_calls_json,
		undo_token = undo_token,
		content_sha256 = "",
	})
	return run, ""
}

parse_output :: proc(body: string, run: ^Rule_Run) -> bool {
	value, err := json.parse_string(body)
	if err != nil do return false
	defer json.destroy_value(value)
	root, ok := value.(json.Object)
	if !ok do return false
	if ok_value, ok_ok := root["ok"].(json.Boolean); ok_ok && !bool(ok_value) {
		if error_obj, error_ok := root["error"].(json.Object); error_ok {
			run.error = strings.clone(jstr(jget(error_obj, "message")))
		}
		run.matched = false
		return true
	}
	result, result_ok := root["value"].(json.Object)
	if !result_ok {
		run.matched = false
		return true
	}
	run.matched = true
	run.priority = strings.clone(jstr(jget(result, "priority")))
	run.category = strings.clone(jstr(jget(result, "category")))
	run.reason = strings.clone(jstr(jget(result, "reason")))
	run.notify = jbool(jget(result, "notify"))
	run.mute = jbool(jget(result, "mute"))
	return true
}

domain_of :: proc(address: string) -> string {
	if at := strings.index(address, "@"); at >= 0 do return address[at + 1:]
	return ""
}

first_party :: proc(raw: string) -> Party {
	parts := parties(raw)
	if len(parts) == 0 {
		delete(parts)
		return {}
	}
	first := parts[0]
	for i in 1 ..< len(parts) do destroy_party(&parts[i])
	delete(parts)
	return first
}

parties :: proc(raw: string) -> []Party {
	if len(raw) == 0 do return nil
	value, err := json.parse_string(raw)
	if err != nil do return nil
	defer json.destroy_value(value)
	arr, ok := value.(json.Array)
	if !ok do return nil
	out := make([dynamic]Party, 0, len(arr))
	for v in arr {
		obj, obj_ok := v.(json.Object)
		if !obj_ok do continue
		p := Party{
			name = strings.clone(jstr(jget(obj, "name"))),
			email = strings.clone(jstr(jget(obj, "address"))),
		}
		if at := strings.index(p.email, "@"); at >= 0 do p.domain = strings.clone(p.email[at + 1:])
		append(&out, p)
	}
	return out[:]
}

destroy_party :: proc(p: ^Party) {
	delete(p.name)
	delete(p.email)
	delete(p.domain)
	p^ = {}
}

destroy_parties :: proc(parts: []Party) {
	for i in 0 ..< len(parts) do destroy_party(&parts[i])
	delete(parts)
}

destroy_input :: proc(input: ^Rule_Input) {
	delete(input.from.name)
	delete(input.from.email)
	delete(input.from.domain)
	destroy_parties(input.to)
	destroy_parties(input.cc)
	input^ = {}
}

jstr :: proc(v: json.Value) -> string {
	#partial switch x in v {
	case json.String: return string(x)
	case: return ""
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
