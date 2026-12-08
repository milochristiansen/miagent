package triage

import "core:testing"
import store "../store"

@(test)
test_compute_facts :: proc(t: ^testing.T) {
	msg := store.Message_Detail{
		subject = "Invoice overdue",
		body_text = "Please review the invoice by 3pm. This is a security alert; verify your login. Unsubscribe here.",
		from_json = `[{"name":"Billing","address":"billing@example.com"}]`,
		to_json = `[{"name":"Milo","address":"milo@northstar.dev"}]`,
		has_attachments = true,
	}
	facts := compute_facts(msg, "milo@northstar.dev")
	defer facts_destroy(&facts)
	testing.expect(t, facts.direct_recipient)
	testing.expect(t, facts.is_list)
	testing.expect(t, facts.has_attachments)
	testing.expect(t, facts.money)
	testing.expect(t, facts.security)
	testing.expect_value(t, facts.from_domain, "example.com")
	testing.expect_value(t, facts.deadline, "3pm")
}

@(test)
test_deadline_variants :: proc(t: ^testing.T) {
	a := find_deadline("due friday")
	defer delete(a)
	testing.expect_value(t, a, "friday")
	b := find_deadline("before eod")
	defer delete(b)
	testing.expect_value(t, b, "EOD")
	c := find_deadline("ship by 2026-12-12")
	defer delete(c)
	testing.expect_value(t, c, "2026-12-12")
}

@(test)
test_facts_json :: proc(t: ^testing.T) {
	f := Facts{direct_recipient = true, deadline = "3pm", from_domain = "example.com"}
	text := facts_json(f)
	defer delete(text)
	testing.expect(t, len(text) > 0)
}
