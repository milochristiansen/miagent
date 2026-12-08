// Local Maildir ingest: list, hash, parse, commit raw, record the sync ledger,
// then archive the original and remove it from the inbox. The ordering is the
// crash-safety invariant: an inbox file is unacknowledged until the DB commit
// succeeds; archive failure leaves it in place for the next pass.
package ingest

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import archive "../archive"
import maildir "../maildir"
import mime "../mime"
import rules "../rules"
import store "../store"

Stats :: struct {
	listed:     int,
	inserted:   int,
	duplicates: int,
	archived:   int,
	pruned:     int,
	rules_run:  int,
	rules_matched: int,
	notifications: int,
	failed:     int,
}

Ingest_Options :: struct {
	maildir_root:           string,
	raw_dir:                string,
	archive_root:           string,
	archive_max_bytes:      i64,
	archive_min_free_bytes: i64,
}

Address_Json :: struct {
	name:    string `json:"name"`,
	address: string `json:"address"`,
}

Ingest_Outcome :: enum {
	Inserted,
	Duplicate,
	Failed,
}

ingest_maildir :: proc(st: ^store.Store, account_id: i64, opts: Ingest_Options) -> (Stats, string) {
	warnings := ""
	messages, scan_warnings := maildir.scan(opts.maildir_root)
	defer maildir.maildir_messages_destroy(&messages)
	if len(scan_warnings) > 0 {
		warnings = append_warning(warnings, scan_warnings)
		delete(scan_warnings)
	}
	if !os.exists(opts.raw_dir) {
		if err := os.make_directory_all(opts.raw_dir); err != nil {
			return {}, append_warning(warnings, fmt.aprintf("creating raw dir %s: %v", opts.raw_dir, err))
		}
	}

	archive_enabled := len(opts.archive_root) > 0
	arc: archive.Archive
	lock: archive.Archive_Lock
	if archive_enabled {
		init_err: string
		arc, init_err = archive.archive_init(opts.archive_root, opts.archive_max_bytes, opts.archive_min_free_bytes)
		if len(init_err) > 0 {
			return {}, append_warning(warnings, init_err)
		}
		lock_err: string
		lock, lock_err = archive.archive_lock(arc)
		if len(lock_err) > 0 {
			archive.archive_destroy(&arc)
			return {}, append_warning(warnings, lock_err)
		}
	}
	// These must be function-scope defers: registering them inside the if
	// block would run them before the ingest loop.
	defer {
		if archive_enabled {
			archive.archive_unlock(&lock)
			archive.archive_destroy(&arc)
		}
	}

	stats := Stats{listed = len(messages)}
	log_id, log_err := store.store_sync_log_start(st, account_id, time.to_unix_seconds(time.now()))
	if len(log_err) > 0 {
		warnings = append_warning(warnings, log_err)
	}
	defer {
		if log_id > 0 {
			if lerr := store.store_sync_log_finish(st, log_id, stats.listed, stats.inserted, stats.archived, stats.pruned, warnings); len(lerr) > 0 {
				delete(lerr)
			}
		}
	}

	for m in messages {
		outcome, archived, warning, rules_run, rules_matched, notifications := ingest_one(st, account_id, opts, arc, archive_enabled, m)
		if len(warning) > 0 {
			warnings = append_warning(warnings, warning)
		}
		switch outcome {
		case .Inserted: stats.inserted += 1
		case .Duplicate: stats.duplicates += 1
		case .Failed: stats.failed += 1
		}
		if archived do stats.archived += 1
		stats.rules_run += rules_run
		stats.rules_matched += rules_matched
		stats.notifications += notifications
	}

	if archive_enabled {
		prune_stats, prune_err := archive.archive_prune(arc)
		stats.pruned = prune_stats.pruned
		if len(prune_err) > 0 {
			warnings = append_warning(warnings, prune_err)
		}
	}
	return stats, warnings
}

// ingest_one owns all per-message allocations, so a large scan never defers
// hundreds of raw buffers until the end of the loop.
ingest_one :: proc(
	st: ^store.Store,
	account_id: i64,
	opts: Ingest_Options,
	arc: archive.Archive,
	archive_enabled: bool,
	m: maildir.Maildir_Message,
) -> (outcome: Ingest_Outcome, archived: bool, warning: string, rules_run: int, rules_matched: int, notifications: int) {
	sync_row, known, serr := store.store_sync_file_get(st, account_id, m.path)
	if len(serr) > 0 do return .Failed, false, serr, 0, 0, 0
	if known {
		defer store.sync_file_row_destroy(&sync_row)
		if len(sync_row.state) > 0 && sync_row.state == "archived" {
			// Duplicate delivery after acknowledgement. The archive already has
			// the bytes; clear the duplicate from the inbox.
			if remove_err := os.remove(m.path); remove_err != nil {
				return .Failed, false, fmt.aprintf("removing duplicate %s: %v", m.path, remove_err), 0, 0, 0
			}
			return .Duplicate, false, "", 0, 0, 0
		}
		// Commit succeeded but the archive move did not. Retry it now.
		if archive_enabled {
			ok, warning := archive_and_remove(st, account_id, arc, m.path, m.sha256)
			return .Duplicate, ok, warning, 0, 0, 0
		}
		return .Duplicate, false, "", 0, 0, 0
	}

	raw, read_err := os.read_entire_file(m.path, context.allocator)
	if read_err != nil {
		return .Failed, false, fmt.aprintf("reading %s: %v", m.path, read_err), 0, 0, 0
	}
	defer delete(raw)

	parsed := mime.parse(string(raw))
	defer mime.mime_message_destroy(&parsed)

	raw_path := fmt.tprintf("%s/%s.eml", opts.raw_dir, m.sha256)
	if !os.exists(raw_path) {
		if err := os.write_entire_file(raw_path, raw); err != nil {
			return .Failed, false, fmt.aprintf("writing %s: %v", raw_path, err), 0, 0, 0
		}
	}

	unread := m.folder == "new"
	thread_id, terr := store.store_upsert_thread(st, account_id, parsed.subject, m.mtime, unread)
	if len(terr) > 0 do return .Failed, false, terr, 0, 0, 0

	from_json := address_json(parsed.from)
	to_json := address_json(parsed.to)
	cc_json := address_json(parsed.cc)
	snippet := make_snippet(parsed.body_text)
	msg_id, inserted, ierr := store.store_insert_message(st, store.Message_Input{
		account_id = account_id,
		thread_id = thread_id,
		raw_sha256 = m.sha256,
		raw_path = raw_path,
		subject = parsed.subject,
		from_json = from_json,
		to_json = to_json,
		received_at = m.mtime,
		snippet = snippet,
		body_text = parsed.body_text,
		body_html = parsed.body_html,
		has_html = parsed.has_html,
		has_attachments = parsed.has_attachments,
		parse_error = parsed.parse_error,
		from_text = parsed.from,
		to_text_ = parsed.to,
		is_read = !unread,
	})
	delete(from_json)
	delete(to_json)
	delete(cc_json)
	delete(snippet)
	if len(ierr) > 0 do return .Failed, false, ierr, 0, 0, 0
	if !inserted do return .Duplicate, false, "", 0, 0, 0
	if lerr := store.store_record_sync_file(st, account_id, msg_id, m.path, m.filename, m.size, m.mtime, m.sha256); len(lerr) > 0 {
		return .Failed, false, lerr, 0, 0, 0
	}

	// Run ingest rules after the commit. Rule mutations never re-enter ingest,
	// so this is a single pass over the stored rule list.
	runs, rerr := rules.run_ingest_rules(st, account_id, msg_id)
	if len(rerr) > 0 {
		warning = append_warning(warning, rerr)
	} else {
		for &run in runs {
			rules_run += 1
			if run.matched {
				rules_matched += 1
				if run.notify do notifications += 1
			}
			if len(run.error) > 0 {
				warning = append_warning(warning, fmt.aprintf("rule %s: %s", run.rule_id, run.error))
			}
		}
		rules.rule_runs_destroy(&runs)
	}

	if archive_enabled {
		ok, warning := archive_and_remove(st, account_id, arc, m.path, m.sha256)
		return .Inserted, ok, warning, rules_run, rules_matched, notifications
	}
	return .Inserted, false, "", rules_run, rules_matched, notifications
}

archive_and_remove :: proc(
	st: ^store.Store,
	account_id: i64,
	arc: archive.Archive,
	source_path, sha256: string,
) -> (archived: bool, warning: string) {
	file, put_err := archive.archive_put(arc, source_path, sha256)
	defer archive.archive_file_destroy(&file)
	if len(put_err) > 0 do return false, put_err

	archived_at := time.to_unix_seconds(time.now())
	if merr := store.store_mark_sync_archived(st, account_id, source_path, file.path, archived_at); len(merr) > 0 {
		return false, merr
	}
	if rm_err := os.remove(source_path); rm_err != nil {
		// The archive is durable; leave state archived so the next pass can
		// retry the inbox cleanup without re-inserting or re-archiving.
		return true, fmt.aprintf("archived %s but could not remove inbox copy: %v", source_path, rm_err)
	}
	return true, ""
}

address_json :: proc(raw: string) -> string {
	name, address := parse_address(raw)
	addrs := []Address_Json{{name = name, address = address}}
	data, err := json.marshal(addrs)
	if err != nil do return strings.clone(`[{"name":"","address":""}]`)
	defer delete(data)
	return strings.clone(string(data))
}

// parse_address handles the common single-address forms: "Name <addr>",
// bare addr, and a display name with no address. Full RFC 5322 groups and
// quoted commas are a follow-up.
parse_address :: proc(raw: string) -> (name, address: string) {
	value := strings.trim_space(raw)
	if lt := strings.index(value, "<"); lt >= 0 {
		if gt := strings.index(value[lt:], ">"); gt >= 0 {
			name = strings.trim_space(value[:lt])
			address = strings.trim_space(value[lt + 1:lt + gt])
			return
		}
	}
	if strings.contains(value, "@") do return "", value
	return value, ""
}

make_snippet :: proc(body: string) -> string {
	b := strings.builder_make()
	space := false
	for c in body {
		if c == '\n' || c == '\r' || c == '\t' || c == ' ' {
			if !space && strings.builder_len(b) > 0 do strings.write_byte(&b, ' ')
			space = true
			continue
		}
		space = false
		strings.write_rune(&b, c)
		if strings.builder_len(b) >= 180 do break
	}
	return strings.to_string(b)
}

append_warning :: proc(existing, message: string) -> string {
	if len(existing) == 0 {
		out := strings.clone(message)
		delete(message)
		return out
	}
	out := fmt.aprintf("%s\n%s", existing, message)
	delete(existing)
	delete(message)
	return out
}
