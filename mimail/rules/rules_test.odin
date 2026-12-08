package rules

import "core:strings"
import "core:testing"
import mailhost "../mailhost"
import store "../store"

fixture :: proc(t: ^testing.T) -> (store.Store, i64, i64, bool) {
	st, err := store.store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store: %s", err) do return {}, 0, 0, false
	account, aerr := store.store_insert_account(&st, store.Account_Input{
		address = "milo@northstar.dev", display_name = "Milo", domain = "northstar.dev",
		color = "#81a2be", inbox_path = "/tmp/Inbox", archive_path = "/tmp/archive",
	})
	if !testing.expectf(t, len(aerr) == 0, "account: %s", aerr) do return {}, 0, 0, false
	thread, terr := store.store_insert_thread(&st, store.Thread_Input{
		account_id = account, subject_norm = "deploy failed", last_message_at = 10,
		message_count = 1, unread_count = 1,
	})
	if !testing.expectf(t, len(terr) == 0, "thread: %s", terr) do return {}, 0, 0, false
	message, _, merr := store.store_insert_message(&st, store.Message_Input{
		account_id = account, thread_id = thread, raw_sha256 = "rule-1",
		raw_path = "/tmp/raw", subject = "Deploy failed",
		from_json = `[{"name":"Bilal","address":"bilal@uptime.dev"}]`,
		to_json = `[{"name":"Milo","address":"milo@northstar.dev"}]`,
		received_at = 10, snippet = "deploy", body_text = "The production deploy failed.",
		from_text = "Bilal", to_text_ = "Milo",
	})
	if !testing.expectf(t, len(merr) == 0, "message: %s", merr) do return {}, 0, 0, false
	return st, account, message, true
}

@(test)
test_ingest_rule_labels_archives_and_undoes :: proc(t: ^testing.T) {
	st, account, message, ok := fixture(t)
	if !ok do return
	defer store.store_close(&st)

	source := `const m = input;
if (m.from.domain === "uptime.dev") {
  await mail.label(m.id, ["ops"]);
  await mail.archive(m.id);
  return { priority: "high", reason: "Deploy alert" };
}
return null;`
	testing.expect_value(t, store.store_upsert_rule(&st, store.Rule_Row{
		id = "deploy", name = "Deploy alerts", engine = "program", trigger = "ingest",
		authority = "hard", source = source, sort_order = 10, author = "user", enabled = true,
	}), "")

	runs, err := run_ingest_rules(&st, account, message)
	defer rule_runs_destroy(&runs)
	if !testing.expectf(t, len(err) == 0, "run: %s", err) do return
	if !testing.expect_value(t, len(runs), 1) do return
	run := &runs[0]
	testing.expect(t, run.matched)
	testing.expect_value(t, run.priority, "high")
	testing.expect_value(t, run.reason, "Deploy alert")
	testing.expect_value(t, len(run.host.calls), 2)
	testing.expect_value(t, len(run.host.actions), 3)

	row, found, _ := store.store_get_message(&st, message)
	defer store.message_detail_destroy(&row)
	if !testing.expect(t, found) do return
	testing.expect(t, row.is_archived)
	had, _ := store.store_message_has_label(&st, message, "ops")
	testing.expect(t, had)
	priority, psource, preason, pfound, _ := store.store_get_priority(&st, message)
	defer {
		delete(priority)
		delete(psource)
		delete(preason)
	}
	testing.expect(t, pfound)
	testing.expect_value(t, priority, "high")
	testing.expect_value(t, psource, "script")

	testing.expect_value(t, mailhost.host_undo_all(&run.host), "")
	row2, _, _ := store.store_get_message(&st, message)
	defer store.message_detail_destroy(&row2)
	testing.expect(t, !row2.is_archived)
	had2, _ := store.store_message_has_label(&st, message, "ops")
	testing.expect(t, !had2)
	p2, s2, r2, pfound2, _ := store.store_get_priority(&st, message)
	delete(p2)
	delete(s2)
	delete(r2)
	testing.expect(t, !pfound2)
}

@(test)
test_rule_mode_rejects_meta_actions :: proc(t: ^testing.T) {
	st, account, message, ok := fixture(t)
	if !ok do return
	defer store.store_close(&st)

	testing.expect_value(t, store.store_upsert_rule(&st, store.Rule_Row{
		id = "meta", name = "Meta", engine = "program", trigger = "ingest",
		authority = "floor", source = `await mail.saveProgram("x", "return null;"); return null;`,
		sort_order = 10, author = "agent", enabled = true,
	}), "")
	runs, err := run_ingest_rules(&st, account, message)
	defer rule_runs_destroy(&runs)
	if !testing.expectf(t, len(err) == 0, "run: %s", err) do return
	if !testing.expect_value(t, len(runs), 1) do return
	testing.expect(t, len(runs[0].error) > 0)
	testing.expect(t, strings.contains(runs[0].output_json, `"ok":false`))
	testing.expect_value(t, len(runs[0].host.calls), 0)
}

@(test)
test_persisted_undo_event :: proc(t: ^testing.T) {
	st, account, message, ok := fixture(t)
	if !ok do return
	defer store.store_close(&st)

	testing.expect_value(t, store.store_upsert_rule(&st, store.Rule_Row{
		id = "deploy", name = "Deploy alerts", engine = "program", trigger = "ingest",
		authority = "hard",
		source = `const m = input;
if (m.from.domain === "uptime.dev") {
  await mail.label(m.id, ["ops"]);
  await mail.archive(m.id);
  return { priority: "high", reason: "Deploy alert" };
}
return null;`,
		sort_order = 10, author = "user", enabled = true,
	}), "")

	runs, err := run_ingest_rules(&st, account, message)
	defer rule_runs_destroy(&runs)
	if !testing.expectf(t, len(err) == 0, "run: %s", err) do return

	events, eerr := store.store_list_recent_agent_events(&st, 10)
	defer store.agent_event_rows_destroy(&events)
	if !testing.expectf(t, len(eerr) == 0, "events: %s", eerr) do return
	if !testing.expect_value(t, len(events), 1) do return
	event := &events[0]
	testing.expect(t, len(event.undo_token) > 0)
	testing.expect_value(t, event.rule_id, "deploy")

	testing.expect_value(t, undo_agent_event(&st, event.id), "")
	row, _, _ := store.store_get_message(&st, message)
	defer store.message_detail_destroy(&row)
	testing.expect(t, !row.is_archived)
	had, _ := store.store_message_has_label(&st, message, "ops")
	testing.expect(t, !had)
	p, s, r, found, _ := store.store_get_priority(&st, message)
	delete(p)
	delete(s)
	delete(r)
	testing.expect(t, !found)

	testing.expect_value(t, undo_agent_event(&st, event.id), "event has nothing to undo")
}

@(test)
test_rule_dry_run_does_not_mutate :: proc(t: ^testing.T) {
	st, account, message, ok := fixture(t)
	if !ok do return
	defer store.store_close(&st)

	rule := store.Rule_Row{
		id = "deploy", name = "Deploy alerts", engine = "program", trigger = "ingest",
		authority = "hard",
		source = `const m = input;
if (m.from.domain === "uptime.dev") {
  await mail.label(m.id, ["ops"]);
  await mail.archive(m.id);
  return { priority: "high", reason: "Deploy alert" };
}
return null;`,
		sort_order = 10, author = "user", enabled = true,
	}
	testing.expect_value(t, store.store_upsert_rule(&st, rule), "")

	report, err := test_rule(&st, account, rule, 20)
	defer test_report_destroy(&report)
	if !testing.expectf(t, len(err) == 0, "test_rule: %s", err) do return
	testing.expect_value(t, report.tested, 1)
	testing.expect_value(t, report.matched, 1)
	testing.expect_value(t, report.errors, 0)
	testing.expect_value(t, report.calls, 2)
	testing.expect_value(t, report.mutations, 3)
	testing.expect(t, strings.contains(report.summary, "1 matched"))

	// Dry run must leave the message and decision tables untouched.
	row, _, _ := store.store_get_message(&st, message)
	defer store.message_detail_destroy(&row)
	testing.expect(t, !row.is_archived)
	had, _ := store.store_message_has_label(&st, message, "ops")
	testing.expect(t, !had)
	p, s, r, found, _ := store.store_get_priority(&st, message)
	delete(p)
	delete(s)
	delete(r)
	testing.expect(t, !found)

	// The persisted summary is visible on the rule row.
	rules, rerr := store.store_list_all_rules(&st)
	defer store.rule_rows_destroy(&rules)
	testing.expect_value(t, rerr, "")
	if !testing.expect_value(t, len(rules), 1) do return
	testing.expect(t, strings.contains(rules[0].test_summary, "1 matched"))

	// A dry run must not create audit rows.
	events, _ := store.store_list_recent_agent_events(&st, 10)
	defer store.agent_event_rows_destroy(&events)
	testing.expect_value(t, len(events), 0)
}

@(test)
test_rule_auto_disables_after_repeated_errors :: proc(t: ^testing.T) {
	st, account, message, ok := fixture(t)
	if !ok do return
	defer store.store_close(&st)

	rule := store.Rule_Row{
		id = "bad", name = "Bad rule", engine = "program", trigger = "ingest",
		authority = "floor", source = `return {;`, sort_order = 10, author = "user", enabled = true,
	}
	testing.expect_value(t, store.store_upsert_rule(&st, rule), "")

	for _ in 0 ..< 3 {
		run, err := run_rule(&st, rule, account, message)
		testing.expectf(t, len(err) == 0, "run setup error: %s", err)
		testing.expect(t, len(run.error) > 0)
		rule_run_destroy(&run)
	}

	rules, rerr := store.store_list_all_rules(&st)
	defer store.rule_rows_destroy(&rules)
	testing.expect_value(t, rerr, "")
	if !testing.expect_value(t, len(rules), 1) do return
	testing.expect(t, !rules[0].enabled)
	testing.expect_value(t, rules[0].runs, 3)
	testing.expect_value(t, rules[0].errors, 3)
	testing.expect_value(t, rules[0].consecutive_errors, 3)
	testing.expect(t, strings.contains(rules[0].last_run_error, "SyntaxError"))
}

@(test)
test_rule_runtime_limit_holds :: proc(t: ^testing.T) {
	st, account, message, ok := fixture(t)
	if !ok do return
	defer store.store_close(&st)
	rule := store.Rule_Row{
		id = "loop", name = "Runaway", engine = "program", trigger = "ingest",
		authority = "floor", source = `while (true) {}`, sort_order = 10, author = "user", enabled = true,
	}
	testing.expect_value(t, store.store_upsert_rule(&st, rule), "")
	run, err := run_rule(&st, rule, account, message)
	defer rule_run_destroy(&run)
	testing.expectf(t, len(err) == 0, "run setup: %s", err)
	testing.expect(t, len(run.error) > 0)
}
