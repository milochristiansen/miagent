// MiMail-specific agent helpers. Turn execution lives in the shared harness;
// this package supplies the mail tool, prompt, session paths, and small result
// helpers used by the mail UI.
package agent

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import harness "../../src/harness"
import jsonutil "../../shared/jsonutil"
import rules "../rules"
import store "../store"

Complete :: proc(project_dir, model, system, prompt: string, max_tokens: int, user_data: rawptr) -> (text, err: string, usage: harness.Usage)

default_complete :: proc(project_dir, model, system, prompt: string, max_tokens: int, user_data: rawptr) -> (string, string, harness.Usage) {
	_ = user_data
	res := harness.harness_complete_in(project_dir, model, system, prompt, max_tokens)
	return res.text, res.err, res.usage
}

Rule_Test_State :: struct {
	st:         ^store.Store,
	account_id: i64,
}

test_rule_cb :: proc(user_data: rawptr, rule_source: string, limit: int) -> (body, err: string) {
	state := cast(^Rule_Test_State)user_data
	if state == nil do return "", "rule test context missing"
	rule: store.Rule_Row
	if existing, found, gerr := store.store_get_rule_by_id(state.st, rule_source); len(gerr) == 0 && found {
		rule = existing
	} else {
		if len(gerr) > 0 do delete(gerr)
		rule = store.Rule_Row{
			id = "agent-preview", name = "Agent preview", engine = "program",
			trigger = "ingest", authority = "floor", source = rule_source,
			author = "agent", enabled = true,
		}
	}
	report, rerr := rules.test_rule(state.st, state.account_id, rule, limit)
	if len(rerr) > 0 do return "", rerr
	defer rules.test_report_destroy(&report)
	if len(rule.id) > 0 && rule.id != "agent-preview" do store.rule_row_destroy(&rule)
	obj := make(json.Object)
	obj_set(&obj, "summary", json.String(strings.clone(report.summary)))
	obj_set(&obj, "tested", json.Integer(report.tested))
	obj_set(&obj, "matched", json.Integer(report.matched))
	obj_set(&obj, "errors", json.Integer(report.errors))
	obj_set(&obj, "calls", json.Integer(report.calls))
	obj_set(&obj, "mutations", json.Integer(report.mutations))
	data, jerr := json.marshal(obj)
	json.destroy_value(obj)
	if jerr != nil do return "", "encoding rule test result failed"
	defer delete(data)
	return strings.clone(string(data)), ""
}

result_ok :: proc(body: string) -> bool {
	value, err := json.parse_string(body)
	if err != nil do return false
	defer json.destroy_value(value)
	root, ok := value.(json.Object)
	if !ok do return false
	v, vok := root["ok"].(json.Boolean)
	return vok && bool(v)
}

result_error :: proc(body: string) -> string {
	value, err := json.parse_string(body)
	if err != nil do return strings.clone("agent program failed")
	defer json.destroy_value(value)
	root, ok := value.(json.Object)
	if !ok do return strings.clone("agent program failed")
	if error_obj, eok := root["error"].(json.Object); eok {
		if msg, mok := error_obj["message"].(json.String); mok do return strings.clone(string(msg))
	}
	return strings.clone("agent program failed")
}

obj_set :: jsonutil.set

// proofread performs the non-code completion used by the draft editor. It
// deliberately returns plain text: the caller shows it as a suggestion and the
// user decides whether to apply it.
proofread :: proc(project_dir, subject, body_text: string, complete: Complete = default_complete, user_data: rawptr = nil) -> (suggestion, err: string) {
	model := os.get_env("MIMAIL_AGENT_MODEL", context.temp_allocator)
	system := "You are a concise copy editor for a personal email client. " +
		"Return only the revised email body, with no preamble, labels, markdown fences, or commentary. " +
		"Preserve the author's meaning and links; fix spelling, grammar, punctuation, and clarity."
	prompt := fmt.aprintf("Subject: %s\n\nDraft body:\n%s", subject, body_text)
	defer delete(prompt)
	res_text, res_err, _ := complete(project_dir, model, system, prompt, 1200, user_data)
	if len(res_err) > 0 {
		if len(res_text) > 0 do delete(res_text)
		return "", res_err
	}
	out := strings.clone(strings.trim_space(res_text))
	delete(res_text)
	return out, ""
}
