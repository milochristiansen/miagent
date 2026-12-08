// Local Maildir ingest: list, hash, parse, commit raw, and record the sync
// ledger. Moving the original to the server archive is M2; this pass leaves the
// Maildir untouched and is therefore safe to run repeatedly.
package ingest

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import maildir "../maildir"
import mime "../mime"
import store "../store"

Stats :: struct {
	listed:     int,
	inserted:   int,
	duplicates: int,
	failed:     int,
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

ingest_maildir :: proc(st: ^store.Store, account_id: i64, maildir_root, raw_dir: string) -> (Stats, string) {
	warnings := ""
	messages, scan_warnings := maildir.scan(maildir_root)
	defer maildir.maildir_messages_destroy(&messages)
	if len(scan_warnings) > 0 {
		warnings = append_warning(warnings, scan_warnings)
		delete(scan_warnings)
	}
	if !os.exists(raw_dir) {
		if err := os.make_directory_all(raw_dir); err != nil {
			return {}, append_warning(warnings, fmt.aprintf("creating raw dir %s: %v", raw_dir, err))
		}
	}

	stats := Stats{listed = len(messages)}
	for m in messages {
		outcome, warning := ingest_one(st, account_id, raw_dir, m)
		if len(warning) > 0 {
			warnings = append_warning(warnings, warning)
		}
		switch outcome {
		case .Inserted: stats.inserted += 1
		case .Duplicate: stats.duplicates += 1
		case .Failed: stats.failed += 1
		}
	}
	return stats, warnings
}

// ingest_one owns all per-message allocations, so a large scan never defers
// hundreds of raw buffers until the end of the loop.
ingest_one :: proc(
	st: ^store.Store,
	account_id: i64,
	raw_dir: string,
	m: maildir.Maildir_Message,
) -> (outcome: Ingest_Outcome, warning: string) {
	known, kerr := store.store_sync_file_known(st, account_id, m.path, m.sha256)
	if len(kerr) > 0 do return .Failed, kerr
	if known do return .Duplicate, ""

	raw, read_err := os.read_entire_file(m.path, context.allocator)
	if read_err != nil {
		return .Failed, fmt.aprintf("reading %s: %v", m.path, read_err)
	}
	defer delete(raw)

	parsed := mime.parse(string(raw))
	defer mime.mime_message_destroy(&parsed)

	raw_path := fmt.tprintf("%s/%s.eml", raw_dir, m.sha256)
	if !os.exists(raw_path) {
		if err := os.write_entire_file(raw_path, raw); err != nil {
			return .Failed, fmt.aprintf("writing %s: %v", raw_path, err)
		}
	}

	unread := m.folder == "new"
	thread_id, terr := store.store_upsert_thread(st, account_id, parsed.subject, m.mtime, unread)
	if len(terr) > 0 do return .Failed, terr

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
	if len(ierr) > 0 do return .Failed, ierr
	if !inserted do return .Duplicate, ""
	if lerr := store.store_record_sync_file(st, account_id, msg_id, m.path, m.filename, m.size, m.mtime, m.sha256); len(lerr) > 0 {
		return .Failed, lerr
	}
	return .Inserted, ""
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

// append_warning takes ownership of message and frees it.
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
