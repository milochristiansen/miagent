package main

import "core:testing"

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
