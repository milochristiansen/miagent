// Maildir ingest: list, parse, commit raw, record the sync ledger, then
// archive the original and remove it from the inbox. The ordering is the
// crash-safety invariant: an inbox file is unacknowledged until the DB commit
// succeeds; archive failure leaves it in place for the next pass. Both local
// and SSH sources share this loop.
package ingest

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import mime "../mime"
import rules "../rules"
import source "../source"
import ssh "../ssh"
import store "../store"

Stats :: struct {
	listed:        int,
	inserted:      int,
	duplicates:    int,
	archived:      int,
	pruned:        int,
	rules_run:     int,
	rules_matched: int,
	notifications: int,
	failed:        int,
}

Ingest_Options :: struct {
	source_kind:             source.Kind,
	maildir_root:            string,
	raw_dir:                 string,
	attachment_dir:          string,
	archive_root:            string,
	archive_max_bytes:       i64,
	archive_min_free_bytes:  i64,
	scan_new:                bool,
	scan_cur:                bool,
	ssh_host:                string,
	ssh_user:                string,
	ssh_key:                 string,
	ssh_config:              string,
	ssh_port:                int,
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

ingest_account :: proc(st: ^store.Store, account_id: i64, opts: Ingest_Options) -> (Stats, string) {
	if opts.source_kind == .SSH do return ingest_ssh_maildir(st, account_id, opts)
	return ingest_maildir(st, account_id, opts)
}

ingest_maildir :: proc(st: ^store.Store, account_id: i64, opts: Ingest_Options) -> (Stats, string) {
	local := opts
	local.scan_new = true
	local.scan_cur = true
	src, open_err := source.open_local(local.maildir_root, local.archive_root,
		local.archive_max_bytes, local.archive_min_free_bytes)
	if len(open_err) > 0 do return {}, open_err
	defer source.close(&src)
	return ingest_source(st, account_id, local, &src)
}

ingest_ssh_maildir :: proc(st: ^store.Store, account_id: i64, opts: Ingest_Options) -> (Stats, string) {
	client, client_err := ssh.open(opts.ssh_host, opts.ssh_user, opts.ssh_key, opts.ssh_config, opts.ssh_port)
	if len(client_err) > 0 do return {}, client_err
	src, open_err := source.open_ssh(client, opts.maildir_root, opts.archive_root,
		opts.archive_max_bytes, opts.archive_min_free_bytes)
	if len(open_err) > 0 {
		ssh.destroy(&client)
		return {}, open_err
	}
	defer source.close(&src)
	return ingest_source(st, account_id, opts, &src)
}

ingest_source :: proc(st: ^store.Store, account_id: i64, opts: Ingest_Options, src: ^source.Source) -> (Stats, string) {
	warnings := ""
	messages, scan_warnings := source.list(src, opts.scan_new, opts.scan_cur)
	defer source.messages_destroy(&messages)
	if len(scan_warnings) > 0 {
		warnings = append_warning(warnings, scan_warnings)
	}
	if src.kind == .Local && !os.exists(opts.raw_dir) {
		if err := os.make_directory_all(opts.raw_dir); err != nil {
			return {}, append_warning(warnings, fmt.aprintf("creating raw dir %s: %v", opts.raw_dir, err))
		}
	}

	archive_enabled := src.kind == .SSH || len(opts.archive_root) > 0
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
		outcome, archived, warning, rules_run, rules_matched, notifications := ingest_one(st, account_id, opts, src, archive_enabled, m)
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
		prune_count, prune_err := source.prune(src)
		stats.pruned = prune_count
		if len(prune_err) > 0 {
			warnings = append_warning(warnings, prune_err)
		}
	}
	return stats, warnings
}

ingest_one :: proc(
	st: ^store.Store,
	account_id: i64,
	opts: Ingest_Options,
	src: ^source.Source,
	archive_enabled: bool,
	m: source.Message,
) -> (outcome: Ingest_Outcome, archived: bool, warning: string, rules_run: int, rules_matched: int, notifications: int) {
	sync_row, known, serr := store.store_sync_file_get(st, account_id, m.path)
	if len(serr) > 0 do return .Failed, false, serr, 0, 0, 0
	if known {
		defer store.sync_file_row_destroy(&sync_row)
		if len(sync_row.state) > 0 && sync_row.state == "archived" {
			// Duplicate delivery after acknowledgement. The archive already has
			// the bytes; clear the duplicate from the inbox.
			if remove_err := source.remove(src, m); len(remove_err) > 0 {
				return .Failed, false, remove_err, 0, 0, 0
			}
			return .Duplicate, false, "", 0, 0, 0
		}
		// Commit succeeded but the archive move did not. Retry it now. Remote
		// listings do not carry a SHA, so recover it from the raw message once.
		if archive_enabled {
			retry_sha := m.sha256
			owned_sha := false
			if len(retry_sha) == 0 {
				raw, ferr := source.fetch(src, m)
				if len(ferr) > 0 do return .Failed, false, ferr, 0, 0, 0
				retry_sha = source.sha256_hex(raw)
				owned_sha = true
				delete(raw)
			}
			defer if owned_sha do delete(retry_sha)
			ok, warn := archive_and_remove(st, account_id, src, m, retry_sha)
			return .Duplicate, ok, warn, 0, 0, 0
		}
		return .Duplicate, false, "", 0, 0, 0
	}

	raw, read_err := source.fetch(src, m)
	if len(read_err) > 0 do return .Failed, false, read_err, 0, 0, 0
	defer delete(raw)

	sha := m.sha256
	owned_sha := false
	if len(sha) == 0 {
		sha = source.sha256_hex(raw)
		owned_sha = true
	}
	defer if owned_sha do delete(sha)

	parsed := mime.parse(string(raw))
	defer mime.mime_message_destroy(&parsed)

	// Local Maildir keeps a raw copy for offline rebuilds. SSH accounts rely on
	// the server archive plus the parsed DB row; the user explicitly does not
	// want a second local archive tree.
	raw_path := ""
	if src.kind == .Local {
		raw_path = fmt.tprintf("%s/%s.eml", opts.raw_dir, sha)
		if !os.exists(raw_path) {
			if err := os.write_entire_file(raw_path, raw); err != nil {
				return .Failed, false, fmt.aprintf("writing %s: %v", raw_path, err), 0, 0, 0
			}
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
		raw_sha256 = sha,
		raw_path = raw_path,
		subject = parsed.subject,
		from_json = from_json,
		to_json = to_json,
		cc_json = cc_json,
		message_id = parsed.message_id,
		in_reply_to = parsed.in_reply_to,
		references = parsed.references_,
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
	if lerr := store.store_record_sync_file(st, account_id, msg_id, m.path, m.filename, m.size, m.mtime, sha); len(lerr) > 0 {
		return .Failed, false, lerr, 0, 0, 0
	}

	if len(opts.attachment_dir) > 0 {
		if derr := os.make_directory_all(opts.attachment_dir); derr != nil && !os.exists(opts.attachment_dir) {
			warning = append_warning(warning, fmt.aprintf("creating attachment dir %s: %v", opts.attachment_dir, derr))
		} else {
			for &part in parsed.attachments {
				part_sha := source.sha256_hex(transmute([]u8)part.data)
				defer delete(part_sha)
				blob_path := fmt.aprintf("%s/%s", opts.attachment_dir, part_sha)
				defer delete(blob_path)
				if !os.exists(blob_path) {
					if werr := os.write_entire_file(blob_path, part.data); werr != nil {
						warning = append_warning(warning, fmt.aprintf("writing attachment %s: %v", part.filename, werr))
						continue
					}
				}
				if _, aerr := store.store_insert_attachment(st, store.Attachment_Input{
					message_id = msg_id,
					sha256 = part_sha,
					filename = part.filename,
					mime = part.mime,
					size_bytes = len(part.data),
					is_inline = part.is_inline,
					blob_path = blob_path,
					content_id = part.content_id,
				}); len(aerr) > 0 {
					warning = append_warning(warning, aerr)
				}
			}
		}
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
		ok, warn := archive_and_remove(st, account_id, src, m, sha)
		return .Inserted, ok, warn, rules_run, rules_matched, notifications
	}
	return .Inserted, false, "", rules_run, rules_matched, notifications
}

archive_and_remove :: proc(
	st: ^store.Store,
	account_id: i64,
	src: ^source.Source,
	m: source.Message,
	sha256: string,
) -> (archived: bool, warning: string) {
	archived_path, archive_err := source.archive(src, m, sha256)
	if len(archive_err) > 0 do return false, archive_err
	defer delete(archived_path)

	archived_at := time.to_unix_seconds(time.now())
	if merr := store.store_mark_sync_archived(st, account_id, m.path, archived_path, archived_at); len(merr) > 0 {
		return false, merr
	}
	if rm_err := source.remove(src, m); len(rm_err) > 0 {
		// The archive is durable; leave state archived so the next pass can
		// retry the inbox cleanup without re-inserting or re-archiving.
		return true, rm_err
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
