// Deterministic, local triage facts. These are cheap and explainable; the model
// classifier receives them as untrusted data alongside the mail envelope.
package triage

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import store "../store"

Facts :: struct {
	direct_recipient: bool   `json:"direct_recipient"`,
	is_list:          bool   `json:"is_list"`,
	has_attachments:  bool   `json:"has_attachments"`,
	deadline:         string `json:"deadline"`,
	money:            bool   `json:"money"`,
	security:         bool   `json:"security"`,
	shipping:         bool   `json:"shipping"`,
	from_domain:      string `json:"from_domain"`,
}

facts_destroy :: proc(f: ^Facts) {
	delete(f.deadline)
	delete(f.from_domain)
	f^ = {}
}

compute_facts :: proc(message: store.Message_Detail, account_address: string) -> Facts {
	text := strings.to_lower(fmt.tprintf("%s\n%s", message.subject, message.body_text), context.temp_allocator)
	facts := Facts{
		direct_recipient = addresses_contain(message.to_json, account_address),
		has_attachments = message.has_attachments,
		is_list = strings.contains(text, "unsubscribe") || strings.contains(text, "mailing list"),
		money = strings.contains(text, "invoice") || strings.contains(text, "receipt") ||
			strings.contains(text, "payment") || strings.contains(text, "$"),
		security = strings.contains(text, "security alert") || strings.contains(text, "password") ||
			strings.contains(text, "verify your") || strings.contains(text, "suspicious login"),
		shipping = strings.contains(text, "shipped") || strings.contains(text, "tracking number") ||
			strings.contains(text, "out for delivery"),
	}
	facts.from_domain = domain_from_json(message.from_json)
	facts.deadline = find_deadline(text)
	return facts
}

facts_json :: proc(f: Facts) -> string {
	data, err := json.marshal(f)
	if err != nil do return strings.clone("{}")
	defer delete(data)
	return strings.clone(string(data))
}

addresses_contain :: proc(raw, address: string) -> bool {
	if len(raw) == 0 || len(address) == 0 do return false
	value, err := json.parse_string(raw)
	if err != nil do return false
	defer json.destroy_value(value)
	arr, ok := value.(json.Array)
	if !ok do return false
	for v in arr {
		obj, obj_ok := v.(json.Object)
		if !obj_ok do continue
		if a, aok := obj["address"].(json.String); aok && strings.equal_fold(string(a), address) do return true
	}
	return false
}

domain_from_json :: proc(raw: string) -> string {
	if len(raw) == 0 do return ""
	value, err := json.parse_string(raw)
	if err != nil do return ""
	defer json.destroy_value(value)
	arr, ok := value.(json.Array)
	if !ok || len(arr) == 0 do return ""
	obj, obj_ok := arr[0].(json.Object)
	if !obj_ok do return ""
	address, _ := obj["address"].(json.String)
	if at := strings.index(string(address), "@"); at >= 0 do return strings.clone(string(address[at + 1:]))
	return ""
}

find_deadline :: proc(lower: string) -> string {
	if idx := strings.index(lower, "by "); idx >= 0 {
		return take_phrase(lower[idx + 3:])
	}
	if idx := strings.index(lower, "due "); idx >= 0 {
		return take_phrase(lower[idx + 4:])
	}
	if strings.contains(lower, "before eod") || strings.contains(lower, "by eod") {
		return strings.clone("EOD")
	}
	// ISO date YYYY-MM-DD.
	for i in 0 ..= len(lower) - 10 {
		if lower[i] >= '0' && lower[i] <= '9' && lower[i + 4] == '-' && lower[i + 7] == '-' {
			return strings.clone(lower[i:i + 10])
		}
	}
	return ""
}

take_phrase :: proc(s: string) -> string {
	end := len(s)
	for i in 0 ..< len(s) {
		c := s[i]
		if c == '.' || c == ',' || c == ';' || c == '\n' || c == ')' {
			end = i
			break
		}
	}
	phrase := strings.trim_space(s[:end])
	if len(phrase) > 40 do phrase = phrase[:40]
	return strings.clone(phrase)
}
