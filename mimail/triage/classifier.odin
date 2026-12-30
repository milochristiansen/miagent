// Tool-less batch classifier backed by Cloudflare Clef. Clef returns typed
// probabilities rather than free text, so priority/category/action are chosen
// from allow-lists and summary/reason are derived deterministically.
package triage

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import clef "../clef"
import jsonutil "../../shared/jsonutil"
import store "../store"

TOKEN_BUDGET_DEFAULT :: 500_000

PRIORITIES := [?]string{"urgent", "high", "normal", "low", "noise"}
CATEGORIES := [?]string{"person", "work", "finance", "ops", "security", "notification", "marketing", "travel", "other"}

// CONFIDENCE_FLOOR applies to the probability of the chosen priority option
// (probabilities[choice]), not to Clef's confidence field. For a choice
// question Clef reports concentration of the returned distribution, which is a
// different quantity: with five priority options an evenly spread distribution
// scores 0 and a one-hot scores 1, so a decisive 0.85 for one option still
// reports about 0.68. Priority has five options, so an evenly split answer
// gives 0.2; a floor of 0.4 demands the chosen option carry twice that share.
CONFIDENCE_FLOOR :: f32(0.4)

Report :: struct {
	candidates:     int,
	applied:        int,
	low_confidence: int,
	skipped:        int,
	invalid:        int,
	input_tokens:   int,
	output_tokens:  int,
	model:          string,
	err:            string,
}

Model_Rule_Json :: struct {
	id:         string `json:"id"`,
	name:       string `json:"name"`,
	definition: string `json:"definition"`,
}

Classifier_Input :: struct {
	id:          string `json:"id"`,
	subject:     string `json:"subject"`,
	from_json:   string `json:"from"`,
	to_json:     string `json:"to"`,
	received_at: i64    `json:"received_at"`,
	body_text:   string `json:"body_text"`,
	facts:       Facts  `json:"facts"`,
}

Classifier_State :: struct {
	messages:     []Classifier_Input `json:"messages"`,
	policy_hints: []Model_Rule_Json  `json:"policy_hints"`,
}

budget_limit :: proc() -> int {
	if v := os.get_env("MIMAIL_DAILY_TOKEN_BUDGET", context.temp_allocator); len(v) > 0 {
		if n, ok := strconv.parse_int(v); ok && n >= 0 do return n
	}
	return TOKEN_BUDGET_DEFAULT
}

classify :: proc(st: ^store.Store, account_id: i64, project_dir: string, limit := 20) -> Report {
	return classify_with(st, account_id, project_dir, clef.run, nil, limit)
}

classify_with :: proc(
	st: ^store.Store,
	account_id: i64,
	project_dir: string,
	run: clef.Run,
	user_data: rawptr,
	limit := 20,
) -> Report {
	ids, ierr := store.store_unclassified_inbox_ids(st, account_id, limit)
	if len(ierr) > 0 do return Report{err = ierr}
	defer delete(ids)
	return classify_ids_with(st, account_id, project_dir, ids, run, user_data)
}

// classify_unclassified processes every currently unclassified inbox message
// in one sync pass, in deterministic (received_at, id) order. Work is chunked
// so each Clef request stays small; messages that receive a low-confidence
// answer are not retried in the same pass.
classify_unclassified :: proc(
	st: ^store.Store,
	account_id: i64,
	project_dir: string,
	run: clef.Run = clef.run,
	user_data: rawptr = nil,
) -> Report {
	ids, ierr := store.store_unclassified_inbox_ids(st, account_id, 0)
	if len(ierr) > 0 do return Report{err = ierr}
	defer delete(ids)
	out := Report{}
	for i := 0; i < len(ids); i += 20 {
		end := min(i + 20, len(ids))
		part := classify_ids_with(st, account_id, project_dir, ids[i:end], run, user_data)
		out.candidates += part.candidates
		out.applied += part.applied
		out.low_confidence += part.low_confidence
		out.skipped += part.skipped
		out.invalid += part.invalid
		out.input_tokens += part.input_tokens
		out.output_tokens += part.output_tokens
		if len(part.model) > 0 && len(out.model) == 0 {
			out.model = part.model
		} else {
			delete(part.model)
		}
		if len(part.err) > 0 {
			out.err = part.err
			break
		}
	}
	return out
}

classify_ids_with :: proc(
	st: ^store.Store,
	account_id: i64,
	project_dir: string,
	ids: []i64,
	run: clef.Run,
	user_data: rawptr,
) -> Report {
	report := Report{}
	account := account_address(st, account_id)
	defer delete(account)
	inputs := make([dynamic]Classifier_Input, 0, len(ids))
	defer {
		for &inp in inputs do destroy_input(&inp)
		delete(inputs)
	}
	for message_id in ids {
		source, has_decision, serr := store.store_decision_source(st, message_id)
		if len(serr) > 0 do return Report{err = serr}
		if has_decision {
			delete(source)
			if source == "script" || source == "user" {
				report.skipped += 1
				continue
			}
		} else {
			delete(source)
		}
		detail, found, derr := store.store_get_message(st, message_id)
		if len(derr) > 0 do return Report{err = derr}
		if !found do continue
		facts := compute_facts(detail, account)
		facts_text := facts_json(facts)
		if ferr := store.store_save_facts(st, detail.id, facts_text, time.to_unix_seconds(time.now())); len(ferr) > 0 {
			delete(facts_text)
			store.message_detail_destroy(&detail)
			facts_destroy(&facts)
			return Report{err = ferr}
		}
		delete(facts_text)
		body := detail.body_text
		if len(body) > 1500 do body = body[:1500]
		append(&inputs, Classifier_Input{
			id = strings.clone(fmt.tprintf("%d", detail.id)),
			subject = strings.clone(detail.subject),
			from_json = strings.clone(detail.from_json),
			to_json = strings.clone(detail.to_json),
			received_at = detail.received_at,
			body_text = strings.clone(body),
			facts = facts,
		})
		store.message_detail_destroy(&detail)
	}

	report.candidates = len(inputs)
	if len(inputs) == 0 do return report
	since := time.to_unix_seconds(time.now()) - 86400
	used, uerr := store.store_model_tokens_since(st, since)
	if len(uerr) > 0 {
		report.err = uerr
		return report
	}
	limit_tokens := budget_limit()
	if limit_tokens > 0 && used >= i64(limit_tokens) {
		report.err = strings.clone("daily token budget exhausted")
		return report
	}

	model_rules, mrerr := store.store_list_model_rules(st)
	if len(mrerr) > 0 {
		report.err = mrerr
		return report
	}
	defer store.rule_rows_destroy(&model_rules)
	state := Classifier_State{messages = inputs[:]}
	state.policy_hints = make([]Model_Rule_Json, len(model_rules))
	defer delete(state.policy_hints)
	for rule, i in model_rules {
		state.policy_hints[i] = Model_Rule_Json{id = rule.id, name = rule.name, definition = rule.definition}
	}
	state_bytes, serr := json.marshal(state)
	if serr != nil {
		report.err = strings.clone("encoding classifier state failed")
		return report
	}
	defer delete(state_bytes)
	questions, qerr := build_questions(inputs[:])
	if len(qerr) > 0 {
		report.err = qerr
		return report
	}
	defer delete(questions)

	body, cerr := run(project_dir, string(state_bytes), questions, user_data)
	if len(cerr) > 0 {
		report.err = cerr
		return report
	}
	defer delete(body)
	apply_answers(st, inputs[:], body, &report)
	return report
}

build_questions :: proc(inputs: []Classifier_Input) -> (text, err: string) {
	questions := make(json.Object)
	defer json.destroy_value(questions)
	for input in inputs {
		priority := make(json.Object)
		obj_set(&priority, "type", json.String(strings.clone("choice")))
		obj_set(&priority, "instructions", json.String(strings.clone("What is this message's priority for the user?")))
		criteria := make(json.Object)
		obj_set(&criteria, "urgent", json.String(strings.clone("Requires immediate attention; production outage, security, or hard deadline today.")))
		obj_set(&criteria, "high", json.String(strings.clone("Important and time-sensitive, but not immediately destructive.")))
		obj_set(&criteria, "normal", json.String(strings.clone("Legitimate mail that can wait for normal review.")))
		obj_set(&criteria, "low", json.String(strings.clone("Low-value notification or FYI.")))
		obj_set(&criteria, "noise", json.String(strings.clone("Marketing, spam, or irrelevant.")))
		obj_set(&priority, "criteria", criteria)
		obj_set(&questions, fmt.tprintf("m%s_priority", input.id), priority)

		category := make(json.Object)
		obj_set(&category, "type", json.String(strings.clone("choice")))
		obj_set(&category, "instructions", json.String(strings.clone("Which category best describes this message?")))
		cat_criteria := make(json.Object)
		for cat in CATEGORIES do obj_set(&cat_criteria, cat, json.String(strings.clone(cat)))
		obj_set(&category, "criteria", cat_criteria)
		obj_set(&questions, fmt.tprintf("m%s_category", input.id), category)

		action := make(json.Object)
		obj_set(&action, "type", json.String(strings.clone("noul")))
		obj_set(&action, "instructions", json.String(strings.clone("Does this message require a reply or other action from the user?")))
		obj_set(&questions, fmt.tprintf("m%s_action", input.id), action)
	}
	data, jerr := json.marshal(questions)
	if jerr != nil do return "", strings.clone("encoding Clef questions failed")
	defer delete(data)
	return strings.clone(string(data)), ""
}

apply_answers :: proc(st: ^store.Store, inputs: []Classifier_Input, body: string, report: ^Report) {
	value, err := json.parse_string(body)
	if err != nil {
		report.err = fmt.aprintf("invalid Clef JSON: %v", err)
		return
	}
	defer json.destroy_value(value)
	root, ok := value.(json.Object)
	if !ok {
		report.invalid += 1
		return
	}
	report.model = strings.clone(jstr(root["model"]))
	answers, ans_ok := root["answers"].(json.Object)
	if !ans_ok {
		report.invalid += 1
		return
	}
	if usage, uok := root["usage"].(json.Object); uok {
		report.input_tokens = int(jint(usage["input_tokens"]))
		report.output_tokens = int(jint(usage["output_tokens"]))
		if uerr2 := store.store_record_model_usage(st, "triage", report.model,
			report.input_tokens, report.output_tokens, time.to_unix_seconds(time.now())); len(uerr2) > 0 {
			delete(uerr2)
		}
	}

	for input in inputs {
		message_id, id_ok := strconv.parse_i64(input.id)
		if !id_ok {
			report.invalid += 1
			continue
		}
		priority_ans, p_ok := answers[fmt.tprintf("m%s_priority", input.id)].(json.Object)
		category_ans, c_ok := answers[fmt.tprintf("m%s_category", input.id)].(json.Object)
		action_ans, a_ok := answers[fmt.tprintf("m%s_action", input.id)].(json.Object)
		if !p_ok || !c_ok || !a_ok {
			report.invalid += 1
			continue
		}
		priority := jstr(priority_ans["choice"])
		if !valid_choice(priority, PRIORITIES[:]) {
			report.invalid += 1
			continue
		}
		confidence := choice_probability(priority_ans)
		if confidence < CONFIDENCE_FLOOR {
			report.low_confidence += 1
			continue
		}
		category := jstr(category_ans["choice"])
		if !valid_choice(category, CATEGORIES[:]) {
			report.invalid += 1
			continue
		}
		source, has_decision, serr := store.store_decision_source(st, message_id)
		if len(serr) > 0 {
			report.err = serr
			return
		}
		if has_decision && (source == "script" || source == "user") {
			delete(source)
			report.skipped += 1
			continue
		}
		delete(source)
		needs_action := jfloat(action_ans["noul"]) >= 0.5
		summary := truncate(input.subject, 140)
		reason := fmt.aprintf("Clef: %s (%.2f), category %s, action %.2f",
			priority, confidence, category, jfloat(action_ans["noul"]))
		aerr := store.store_set_model_decision(st, message_id, priority, category, needs_action,
			summary, reason, report.model, confidence)
		delete(summary)
		delete(reason)
		if len(aerr) > 0 {
			report.err = aerr
			return
		}
		report.applied += 1
	}
}

// choice_probability returns how likely the answer's chosen option is. Clef's
// own "confidence" field for a choice answer is a statistic of the shape of
// the whole distribution, not the chance that the chosen option is right, so
// the gate has to read the chosen option's probability instead. If a reply
// omits the distribution, fall back to the reported confidence: it never
// exceeds the top probability, so the fallback is conservative.
choice_probability :: proc(ans: json.Object) -> f32 {
	if probs, ok := ans["probabilities"].(json.Object); ok {
		if v, vok := probs[jstr(ans["choice"])]; vok {
			#partial switch x in v {
			case json.Float:   return f32(x)
			case json.Integer: return f32(x)
			}
		}
	}
	return jfloat(ans["confidence"])
}

valid_choice :: proc(value: string, options: []string) -> bool {
	for option in options do if value == option do return true
	return false
}

destroy_input :: proc(inp: ^Classifier_Input) {
	delete(inp.id)
	delete(inp.subject)
	delete(inp.from_json)
	delete(inp.to_json)
	delete(inp.body_text)
	facts_destroy(&inp.facts)
	inp^ = {}
}

account_address :: proc(st: ^store.Store, account_id: i64) -> string {
	row, found, err := store.store_get_account(st, account_id)
	if len(err) > 0 {
		delete(err)
		return ""
	}
	if !found do return ""
	defer store.account_row_destroy(&row)
	return strings.clone(row.address)
}

truncate :: proc(value: string, max: int) -> string {
	v := strings.trim_space(value)
	if len(v) > max do v = v[:max]
	return strings.clone(v)
}

obj_set :: jsonutil.set
jstr :: jsonutil.str
jint :: jsonutil.integer
jfloat :: jsonutil.number_f32
