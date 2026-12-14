package main

import "core:os"
import "core:strings"
import "core:testing"
import store "./store"

@(test)
test_extract_agent_rule_result :: proc(t: ^testing.T) {
	calls := `[
	  {"name":"mail.saveProgram","args":"[\"Alert rule\",\"return null;\",\"ingest\"]",
	   "result":"{\"ok\":true,\"id\":\"agent-alert-rule\",\"enabled\":false}"}
	]`
	r := extract_agent_result(calls)
	defer agent_result_clear(&r)
	testing.expect_value(t, r.kind, "rule")
	testing.expect_value(t, r.id, "agent-alert-rule")
	testing.expect_value(t, r.name, "Alert rule")
}

@(test)
test_extract_agent_policy_result :: proc(t: ^testing.T) {
	calls := `[
	  {"name":"mail.saveModelPolicy","args":"[\"Vendor mail\",\"Treat vendor invoices as high priority\"]",
	   "result":"{\"ok\":true,\"id\":\"policy-vendor-mail\"}"}
	]`
	r := extract_agent_result(calls)
	defer agent_result_clear(&r)
	testing.expect_value(t, r.kind, "policy")
	testing.expect_value(t, r.id, "policy-vendor-mail")
}

@(test)
test_extract_agent_test_result :: proc(t: ^testing.T) {
	calls := `[
	  {"name":"mail.runRuleTests","args":"[\"agent-alert-rule\",20]",
	   "result":"{\"summary\":\"matched 3 of 20\",\"matched\":3,\"errors\":0}"}
	]`
	r := extract_agent_result(calls)
	defer agent_result_clear(&r)
	testing.expect_value(t, r.kind, "test")
	testing.expect_value(t, r.note, "matched 3 of 20")
}

@(test)
test_extract_agent_sources :: proc(t: ^testing.T) {
	calls := `[
	  {"name":"mail.getMessage","args":"[42]",
	   "result":"{\"id\":42,\"subject\":\"Invoice due\"}"},
	  {"name":"mail.search","args":"[\"vendor\"]",
	   "result":"[{\"id\":42,\"subject\":\"Invoice due\"},{\"id\":43,\"subject\":\"Receipt\"}]"}
	]`
	sources := extract_agent_sources(calls)
	defer agent_sources_clear(&sources)
	testing.expect_value(t, len(sources), 2)
	testing.expect_value(t, sources[0].id, i64(42))
	testing.expect_value(t, sources[0].subject, "Invoice due")
	testing.expect_value(t, sources[1].id, i64(43))
}

@(test)
test_compose_recipients_json :: proc(t: ^testing.T) {
	testing.expect_value(t, has_display_addresses(`not-an-address`), false)
	testing.expect_value(t, has_display_addresses(`milo@northstar.dev`), true)
}

has_display_addresses :: proc(input: string) -> bool {
	out, err := compose_recipients_json(input)
	defer delete(out)
	defer delete(err)
	return len(out) > 0
}

@(test)
test_rewrite_cid_images :: proc(t: ^testing.T) {
	path := "/tmp/mimail-cid-test.bin"
	defer os.remove(path)
	if !testing.expect(t, os.write_entire_file(path, "hello") == nil) do return
	atts := []store.Attachment_Row{{
		filename = "pixel.png", mime = "image/png", content_id = "<pixel@example>", blob_path = path,
	}}
	out := rewrite_cid_images(`<p><img src="cid:pixel@example" alt="pixel"></p>`, atts)
	defer delete(out)
	testing.expect(t, strings.contains(out, "data:image/png;base64,aGVsbG8="))
	testing.expect(t, !strings.contains(out, "cid:"))
}

@(test)
test_brief_debounce_window :: proc(t: ^testing.T) {
	a := Mimail_App{}
	brief_mark_dirty(&a, 100)
	testing.expect_value(t, a.brief_due_at, 400.0)
	brief_mark_dirty(&a, 200)
	testing.expect_value(t, a.brief_due_at, 500.0)
	brief_mark_dirty(&a, 1000)
	testing.expect_value(t, a.brief_due_at, 500.0)
}
