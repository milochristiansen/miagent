// Repair helpers for rows whose derived text was produced by an older parser.
//
// Raw mail stays authoritative (PLAN.md §5), but a committed message is not
// visited again by ingest: sync_files records it as archived and the inbox copy
// is gone. When the parser itself was wrong, the derivation has to be fixed in
// place from what the row still carries — for an undecoded RFC 2047 header that
// is enough, no fetch from the server archive is needed.
package store

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import jsonutil "../../shared/jsonutil"

// --- messages ---------------------------------------------------------------

// Encoded_Message is a message row whose stored subject or address lists still
// hold an RFC 2047 encoded-word.
Encoded_Message :: struct {
	id:         i64,
	account_id: i64,
	thread_id:  i64,
	subject:    string,
	from_json:  string,
	to_json:    string,
	cc_json:    string,
}

encoded_message_destroy :: proc(row: ^Encoded_Message) {
	delete(row.subject)
	delete(row.from_json)
	delete(row.to_json)
	delete(row.cc_json)
	row^ = {}
}

encoded_messages_destroy :: proc(rows: ^[]Encoded_Message) {
	for &row in rows^ do encoded_message_destroy(&row)
	delete(rows^)
	rows^ = nil
}

// store_list_encoded_messages returns messages whose subject or address lists
// still hold encoded-words, oldest first so a repair pass is deterministic.
store_list_encoded_messages :: proc(store: ^Store) -> (rows: []Encoded_Message, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT id, account_id, thread_id, subject,
		       COALESCE(from_json, ''), COALESCE(to_json, ''), COALESCE(cc_json, '')
		FROM messages
		WHERE subject LIKE '%?=%'
		   OR COALESCE(from_json, '') LIKE '%?=%'
		   OR COALESCE(to_json, '') LIKE '%?=%'
		   OR COALESCE(cc_json, '') LIKE '%?=%'
		ORDER BY id`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)

	out := make([dynamic]Encoded_Message, 0, 4)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW {
			for &row in out do encoded_message_destroy(&row)
			delete(out)
			return nil, db_errmsg(store.db)
		}
		append(&out, Encoded_Message{
			id = stmt_column_i64(stmt, 0),
			account_id = stmt_column_i64(stmt, 1),
			thread_id = stmt_column_i64(stmt, 2),
			subject = stmt_column_text(stmt, 3),
			from_json = stmt_column_text(stmt, 4),
			to_json = stmt_column_text(stmt, 5),
			cc_json = stmt_column_text(stmt, 6),
		})
	}
	return out[:], ""
}

Message_Header_Fix :: struct {
	id:        i64,
	account_id: i64,
	thread_id:  i64,
	subject:   string,
	from_json: string,
	to_json:   string,
	cc_json:   string,
}

// store_rewrite_message_headers writes decoded header text back and repairs the
// thread key derived from the subject. A thread is looked up by normalized
// subject within an account, so the corrected subject can collide with an
// existing thread; those are merged and the counters rebuild.
store_rewrite_message_headers :: proc(store: ^Store, fix: Message_Header_Fix) -> string {
	stmt, err := stmt_prepare(store.db, `
		UPDATE messages SET subject = ?, from_json = ?, to_json = ?, cc_json = ? WHERE id = ?`)
	if len(err) > 0 do return err
	stmt_bind_text(stmt, 1, fix.subject)
	stmt_bind_text(stmt, 2, fix.from_json)
	stmt_bind_text(stmt, 3, fix.to_json)
	stmt_bind_text(stmt, 4, fix.cc_json)
	stmt_bind_i64(stmt, 5, fix.id)
	rc := stmt_step(stmt)
	stmt_finalize(&stmt)
	if rc != SQLITE_DONE do return db_errmsg(store.db)
	return store_repair_thread_subject(store, fix.account_id, fix.thread_id, fix.subject)
}

// store_repair_thread_subject re-derives threads.subject_norm from the repaired
// subject, merging into an existing thread that already holds the same
// normalized subject.
store_repair_thread_subject :: proc(store: ^Store, account_id, thread_id: i64, subject: string) -> string {
	if thread_id <= 0 do return ""
	norm := strings.to_lower(strings.trim_space(subject))
	defer delete(norm)

	other: i64
	found_other := false
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT id FROM threads
		WHERE account_id = ? AND subject_norm = ? AND id <> ?
		ORDER BY id LIMIT 1`)
	if len(prep_err) > 0 do return prep_err
	stmt_bind_i64(stmt, 1, account_id)
	stmt_bind_text(stmt, 2, norm)
	stmt_bind_i64(stmt, 3, thread_id)
	rc := stmt_step(stmt)
	if rc == SQLITE_ROW {
		other = stmt_column_i64(stmt, 0)
		found_other = true
	} else if rc != SQLITE_DONE {
		stmt_finalize(&stmt)
		return db_errmsg(store.db)
	}
	stmt_finalize(&stmt)

	if found_other {
		if merr := repoint_thread_references(store, "messages", thread_id, other); len(merr) > 0 do return merr
		// Drafts reference threads too, and the merged thread is about to go.
		// Rehomes them onto the surviving thread so the foreign key holds.
		if derr := repoint_thread_references(store, "drafts", thread_id, other); len(derr) > 0 do return derr
		if cerr := store_recount_thread(store, other); len(cerr) > 0 do return cerr
		return store_delete_empty_thread(store, thread_id)
	}

	upd, uerr := stmt_prepare(store.db, `
		UPDATE threads SET subject_norm = ? WHERE id = ? AND subject_norm <> ?`)
	if len(uerr) > 0 do return uerr
	stmt_bind_text(upd, 1, norm)
	stmt_bind_i64(upd, 2, thread_id)
	stmt_bind_text(upd, 3, norm)
	urc := stmt_step(upd)
	stmt_finalize(&upd)
	if urc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

// store_recount_thread recomputes a thread's counters from its messages. Ingest
// increments them as it inserts, so a repair that moves messages between
// threads has to rebuild them rather than adjust deltas.
store_recount_thread :: proc(store: ^Store, thread_id: i64) -> string {
	stmt, err := stmt_prepare(store.db, `
		UPDATE threads SET
			message_count = (SELECT COUNT(*) FROM messages WHERE thread_id = threads.id),
			unread_count = (SELECT COUNT(*) FROM messages WHERE thread_id = threads.id AND is_read = 0),
			last_message_at = COALESCE(
				(SELECT MAX(received_at) FROM messages WHERE thread_id = threads.id), last_message_at)
		WHERE id = ?`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, thread_id)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

repoint_thread_references :: proc(store: ^Store, table: string, from, to: i64) -> string {
	sql := fmt.tprintf("UPDATE %s SET thread_id = ? WHERE thread_id = ?", table)
	stmt, err := stmt_prepare(store.db, sql)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, to)
	stmt_bind_i64(stmt, 2, from)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

store_delete_empty_thread :: proc(store: ^Store, thread_id: i64) -> string {
	stmt, err := stmt_prepare(store.db, `
		DELETE FROM threads
		WHERE id = ?
		  AND NOT EXISTS (SELECT 1 FROM messages WHERE thread_id = ?)
		  AND NOT EXISTS (SELECT 1 FROM drafts WHERE thread_id = ?)`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, thread_id)
	stmt_bind_i64(stmt, 2, thread_id)
	stmt_bind_i64(stmt, 3, thread_id)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

// --- derived text columns ---------------------------------------------------

// Encoded_Text is one derived text value that still holds an encoded-word.
//
// The callers pass table/column names as literal identifiers; nothing here
// touches user input, so the identifiers are interpolated straight into SQL.
Encoded_Text :: struct {
	key:  i64,
	text: string,
}

encoded_texts_destroy :: proc(rows: ^[]Encoded_Text) {
	for &row in rows^ do delete(row.text)
	delete(rows^)
	rows^ = nil
}

// Derived text that echoed a subject or filename through the broken decoder:
//   decisions.summary       the classifier stores the subject as the summary
//   notifications.body      a rule notification with no reason quotes it
//   briefs.body_md          the daily brief prints each item's subject
//   attachments.filename    MIME filename parameter, decoded by the same code
//   drafts.subject          a reply draft built from the thread subject
DERIVED_TEXT_COLUMNS := [?][3]string{
	{"decisions", "message_id", "summary"},
	{"notifications", "id", "body"},
	{"briefs", "id", "body_md"},
	{"attachments", "id", "filename"},
	{"drafts", "id", "subject"},
}

store_list_encoded_text :: proc(store: ^Store, table, key_column, text_column: string) -> (rows: []Encoded_Text, err: string) {
	sql := fmt.tprintf(
		"SELECT %s, %s FROM %s WHERE %s LIKE '%%?=%%' ORDER BY %s",
		key_column, text_column, table, text_column, key_column)
	stmt, prep_err := stmt_prepare(store.db, sql)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)

	out := make([dynamic]Encoded_Text, 0, 4)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW {
			for &row in out do delete(row.text)
			delete(out)
			return nil, db_errmsg(store.db)
		}
		append(&out, Encoded_Text{
			key = stmt_column_i64(stmt, 0),
			text = stmt_column_text(stmt, 1),
		})
	}
	return out[:], ""
}

store_set_encoded_text :: proc(store: ^Store, table, key_column, text_column: string, key: i64, text: string) -> string {
	sql := fmt.tprintf("UPDATE %s SET %s = ? WHERE %s = ?", table, text_column, key_column)
	stmt, err := stmt_prepare(store.db, sql)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_text(stmt, 1, text)
	stmt_bind_i64(stmt, 2, key)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

// --- full-text index --------------------------------------------------------

Fts_Source_Row :: struct {
	id:        i64,
	subject:   string,
	body_text: string,
	from_json: string,
	to_json:   string,
}

fts_source_row_destroy :: proc(row: ^Fts_Source_Row) {
	delete(row.subject)
	delete(row.body_text)
	delete(row.from_json)
	delete(row.to_json)
	row^ = {}
}

fts_source_rows_destroy :: proc(rows: ^[]Fts_Source_Row) {
	for &row in rows^ do fts_source_row_destroy(&row)
	delete(rows^)
	rows^ = nil
}

store_list_fts_source :: proc(store: ^Store) -> (rows: []Fts_Source_Row, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT id, subject, COALESCE(body_text, ''), COALESCE(from_json, ''), COALESCE(to_json, '')
		FROM messages ORDER BY id`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	out := make([dynamic]Fts_Source_Row, 0, 64)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW {
			for &row in out do fts_source_row_destroy(&row)
			delete(out)
			return nil, db_errmsg(store.db)
		}
		append(&out, Fts_Source_Row{
			id = stmt_column_i64(stmt, 0),
			subject = stmt_column_text(stmt, 1),
			body_text = stmt_column_text(stmt, 2),
			from_json = stmt_column_text(stmt, 3),
			to_json = stmt_column_text(stmt, 4),
		})
	}
	return out[:], ""
}

// store_fts_reset empties the index. message_fts is contentless (content=''),
// so a row cannot be deleted or updated by rowid without replaying exactly the
// text it was indexed from — and wrongly decoded text is precisely what a
// repair cannot replay. Rebuilding from the messages table is the only faithful
// option.
store_fts_reset :: proc(store: ^Store) -> string {
	return db_exec(store.db, `INSERT INTO message_fts(message_fts) VALUES('delete-all')`)
}

// party_list_text renders a stored address list as "Name <address>, ...". Both
// the FTS projection and the agent workspace print this, so it lives here where
// the index rebuild can reach it.
party_list_text :: proc(raw_json: string) -> string {
	value, err := json.parse_string(raw_json)
	if err != nil do return strings.clone("")
	defer json.destroy_value(value)
	arr, ok := value.(json.Array)
	if !ok do return strings.clone("")
	b := strings.builder_make()
	for item in arr {
		obj, obj_ok := jsonutil.object(item)
		if !obj_ok do continue
		name := jsonutil.str(jsonutil.get(obj, "name"))
		address := jsonutil.str(jsonutil.get(obj, "address"))
		if len(name) == 0 && len(address) == 0 do continue
		if strings.builder_len(b) > 0 do strings.write_string(&b, ", ")
		if len(name) > 0 && len(address) > 0 {
			fmt.sbprintf(&b, "%s <%s>", name, address)
		} else if len(address) > 0 {
			strings.write_string(&b, address)
		} else {
			strings.write_string(&b, name)
		}
	}
	return strings.to_string(b)
}

// --- maintenance markers ----------------------------------------------------

// store_meta_get reads a maintenance marker. Markers record that a one-off
// repair has already run, so an open does not rescan whole tables on every
// launch.
store_meta_get :: proc(store: ^Store, key: string) -> (value: string, found: bool, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `SELECT value FROM meta WHERE key = ?`)
	if len(prep_err) > 0 do return "", false, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_text(stmt, 1, key)
	rc := stmt_step(stmt)
	if rc == SQLITE_DONE do return "", false, ""
	if rc != SQLITE_ROW do return "", false, db_errmsg(store.db)
	return stmt_column_text(stmt, 0), true, ""
}

store_meta_set :: proc(store: ^Store, key, value: string) -> string {
	stmt, err := stmt_prepare(store.db, `
		INSERT INTO meta(key, value) VALUES (?, ?)
		ON CONFLICT(key) DO UPDATE SET value = excluded.value`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_text(stmt, 1, key)
	stmt_bind_text(stmt, 2, value)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}
