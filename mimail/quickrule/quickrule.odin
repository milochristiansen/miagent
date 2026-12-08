// Quick rules are a small UI vocabulary that compiles to the same psychoscript
// programs stored rules use. The compiled source is the canonical form.
package quickrule

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import store "../store"

Quick_Rule_Input :: struct {
	id:         string,
	name:       string,
	definition: string, // JSON: {"when": {...}, "then": {...}}
	enabled:    bool,
	order:      int,
	authority:  string,
	author:     string,
}

compile :: proc(definition, rule_name: string) -> (source: string, err: string) {
	value, parse_err := json.parse_string(definition)
	if parse_err != nil do return "", "definition is not valid JSON"
	defer json.destroy_value(value)
	root, ok := value.(json.Object)
	if !ok do return "", "definition must be an object"
	when_obj, when_ok := jget(root, "when").(json.Object)
	if !when_ok do return "", "definition.when must be an object"
	then_obj, then_ok := jget(root, "then").(json.Object)
	if !then_ok do return "", "definition.then must be an object"

	expr, expr_err := compile_condition(when_obj)
	if len(expr_err) > 0 do return "", expr_err

	b := strings.builder_make()
	strings.write_string(&b, "const m = input;\n")
	strings.write_string(&b, "if (")
	strings.write_string(&b, expr)
	strings.write_string(&b, ") {\n")
	delete(expr)

	labels_value, has_labels := jget(then_obj, "labels").(json.Array)
	if has_labels && len(labels_value) > 0 {
		labels_json, lerr := json.marshal(labels_value)
		if lerr != nil do return "", "labels could not be encoded"
		defer delete(labels_json)
		strings.write_string(&b, fmt.aprintf("  await mail.label(m.id, %s);\n", string(labels_json)))
	}
	if jbool(jget(then_obj, "archive")) {
		strings.write_string(&b, "  await mail.archive(m.id);\n")
	}

	priority := jstr(jget(then_obj, "priority"))
	category := jstr(jget(then_obj, "category"))
	notify := jbool(jget(then_obj, "notify"))
	archive := jbool(jget(then_obj, "archive"))
	reason := fmt.tprintf("Quick rule: %s", rule_name)
	reason_json, rerr := json.marshal(reason)
	if rerr != nil do return "", "reason could not be encoded"
	defer delete(reason_json)
	priority_json, _ := json.marshal(priority)
	defer delete(priority_json)
	category_json, _ := json.marshal(category)
	defer delete(category_json)
	labels_out := "[]"
	if has_labels {
		labels_json, _ := json.marshal(labels_value)
		defer delete(labels_json)
		labels_out = string(labels_json)
	}
	strings.write_string(&b, "  return { priority: ")
	strings.write_string(&b, string(priority_json))
	strings.write_string(&b, ", labels: ")
	strings.write_string(&b, labels_out)
	strings.write_string(&b, ", notify: ")
	strings.write_string(&b, notify ? "true" : "false")
	strings.write_string(&b, ", archive: ")
	strings.write_string(&b, archive ? "true" : "false")
	strings.write_string(&b, ", category: ")
	strings.write_string(&b, string(category_json))
	strings.write_string(&b, ", reason: ")
	strings.write_string(&b, string(reason_json))
	strings.write_string(&b, " };\n}\nreturn null;\n")
	return strings.to_string(b), ""
}

compile_condition :: proc(cond: json.Object) -> (expr: string, err: string) {
	if all_value, ok := jget(cond, "all").(json.Array); ok {
		parts := make([dynamic]string, 0, len(all_value))
		defer delete(parts)
		for v in all_value {
			obj, obj_ok := v.(json.Object)
			if !obj_ok do return "", "all entries must be objects"
			part, perr := compile_condition(obj)
			if len(perr) > 0 do return "", perr
			append(&parts, part)
		}
		if len(parts) == 0 do return "true", ""
		out := join_expr(parts[:], "&&")
		for part in parts do delete(part)
		return out, ""
	}
	if any_value, ok := jget(cond, "any").(json.Array); ok {
		parts := make([dynamic]string, 0, len(any_value))
		defer delete(parts)
		for v in any_value {
			obj, obj_ok := v.(json.Object)
			if !obj_ok do return "", "any entries must be objects"
			part, perr := compile_condition(obj)
			if len(perr) > 0 do return "", perr
			append(&parts, part)
		}
		if len(parts) == 0 do return "false", ""
		out := join_expr(parts[:], "||")
		for part in parts do delete(part)
		return out, ""
	}
	if not_value, ok := jget(cond, "not").(json.Object); ok {
		part, perr := compile_condition(not_value)
		if len(perr) > 0 do return "", perr
		out := fmt.aprintf("!(%s)", part)
		delete(part)
		return out, ""
	}

	field := jstr(jget(cond, "field"))
	op := jstr(jget(cond, "op"))
	value := jget(cond, "value")
	if len(field) == 0 || len(op) == 0 do return "", "condition needs field and op"
	field_expr, field_ok := field_path(field)
	if !field_ok do return "", fmt.aprintf("unsupported field %q", field)
	value_expr := js_value(value)
	if len(value_expr) == 0 && op != "exists" && op != "is_null" {
		return "", fmt.aprintf("unsupported value for %s", field)
	}

	array_field := field_expr == "m.to" || field_expr == "m.cc"
	defer delete(value_expr)
	switch op {
	case "is":
		if array_field do return fmt.aprintf("(%s.some(p => p.address === %s || p.name === %s))", field_expr, value_expr, value_expr), ""
		return fmt.aprintf("(%s === %s)", field_expr, value_expr), ""
	case "is_not":
		if array_field do return fmt.aprintf("!(%s.some(p => p.address === %s || p.name === %s))", field_expr, value_expr, value_expr), ""
		return fmt.aprintf("(%s !== %s)", field_expr, value_expr), ""
	case "contains":
		if array_field do return fmt.aprintf("(%s.some(p => String(p.address).includes(%s) || String(p.name).includes(%s)))", field_expr, value_expr, value_expr), ""
		return fmt.aprintf("(String(%s).includes(%s))", field_expr, value_expr), ""
	case "starts_with":
		return fmt.aprintf("(String(%s).startsWith(%s))", field_expr, value_expr), ""
	case "ends_with":
		return fmt.aprintf("(String(%s).endsWith(%s))", field_expr, value_expr), ""
	case "in":
		if array_field do return fmt.aprintf("(%s.some(p => p.address === %s || p.name === %s))", field_expr, value_expr, value_expr), ""
		return fmt.aprintf("(%s.includes(%s))", value_expr, field_expr), ""
	case "not_in":
		if array_field do return fmt.aprintf("!(%s.some(p => p.address === %s || p.name === %s))", field_expr, value_expr, value_expr), ""
		return fmt.aprintf("(!%s.includes(%s))", value_expr, field_expr), ""
	case "exists":
		return fmt.aprintf("(%s !== null && %s !== undefined && %s !== \"\")", field_expr, field_expr, field_expr), ""
	case "is_null":
		return fmt.aprintf("(%s === null || %s === undefined || %s === \"\")", field_expr, field_expr, field_expr), ""
	case "gt":
		return fmt.aprintf("(%s > %s)", field_expr, value_expr), ""
	case "lt":
		return fmt.aprintf("(%s < %s)", field_expr, value_expr), ""
	}
	return "", fmt.aprintf("unsupported op %q", op)
}

join_expr :: proc(parts: []string, op: string) -> string {
	b := strings.builder_make()
	strings.write_byte(&b, '(')
	for part, i in parts {
		if i > 0 {
			strings.write_byte(&b, ' ')
			strings.write_string(&b, op)
			strings.write_byte(&b, ' ')
		}
		strings.write_string(&b, part)
	}
	strings.write_byte(&b, ')')
	return strings.to_string(b)
}

field_path :: proc(field: string) -> (string, bool) {
	switch field {
	case "from.address": return "m.from.address", true
	case "from.domain": return "m.from.domain", true
	case "from.name": return "m.from.name", true
	case "to.any": return "m.to", true
	case "cc.any": return "m.cc", true
	case "subject": return "m.subject", true
	case "body_text": return "m.body_text", true
	case "list_id": return "m.list_id", true
	case "has_attachments": return "m.has_attachments", true
	case "account.address": return "m.account.address", true
	case "account.domain": return "m.account.domain", true
	case "thread.message_count": return "m.thread.message_count", true
	}
	return "", false
}

// js_value returns an owned string; the caller frees it.
js_value :: proc(v: json.Value) -> string {
	if v == nil do return ""
	data, err := json.marshal(v)
	if err != nil do return ""
	defer delete(data)
	return fmt.aprintf("%s", string(data))
}

save :: proc(st: ^store.Store, input: Quick_Rule_Input) -> (id, source: string, err: string) {
	compiled, cerr := compile(input.definition, input.name)
	if len(cerr) > 0 do return "", "", cerr
	id = len(input.id) > 0 ? strings.clone(input.id) : slugify(input.name)
	authority := input.authority
	if len(authority) == 0 do authority = "floor"
	author := input.author
	if len(author) == 0 do author = "user"
	uerr := store.store_upsert_rule(st, store.Rule_Row{
		id = id,
		name = input.name,
		engine = "quick",
		trigger = "ingest",
		runtime = "psychoscript",
		enabled = input.enabled,
		sort_order = input.order,
		authority = authority,
		definition = input.definition,
		source = compiled,
		version = 1,
		author = author,
	})
	if len(uerr) > 0 do return "", "", uerr
	return id, compiled, ""
}

slugify :: proc(name: string) -> string {
	b := strings.builder_make()
	last_dash := false
	for c in name {
		is_alnum := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
		if is_alnum {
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
		return strings.clone("quick-rule")
	}
	return out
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
