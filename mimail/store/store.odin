// MiMail's local store: schema application and the small set of operations the
// M1 shell needs. Triage, rules, drafts, and outbox helpers land with their
// milestones; the schema already carries the tables.
package store

import "core:fmt"
import "core:strings"
import "core:time"

Store :: struct {
	db:   Db,
	path: string,
}

time_to_now :: proc() -> i64 {
	return time.to_unix_seconds(time.now())
}

Account_Input :: struct {
	address:      string,
	display_name: string,
	domain:       string,
	color:        string,
	inbox_path:   string,
	archive_path: string,
}

Thread_Input :: struct {
	account_id:      i64,
	subject_norm:    string,
	last_message_at: i64,
	message_count:   int,
	unread_count:    int,
}

Message_Input :: struct {
	account_id:  i64,
	thread_id:   i64,
	raw_sha256:  string,
	raw_path:    string,
	subject:     string,
	from_json:   string,
	to_json:     string,
	received_at: i64,
	snippet:     string,
	body_text:   string,
	body_html:   string,
	has_html:    bool,
	has_attachments: bool,
	parse_error: string,
	from_text:   string, // FTS-only projection of the sender list
	to_text_:    string, // FTS-only projection of the recipient list
	is_read:     bool,
}

Message_Row :: struct {
	id:          i64,
	thread_id:   i64,
	subject:     string,
	from_json:   string,
	received_at: i64,
	snippet:     string,
	body_text:   string,
	is_read:     bool,
}

Account_Row :: struct {
	id:                     i64,
	address:                string,
	display_name:           string,
	inbox_path:             string,
	archive_path:           string,
	archive_max_bytes:      i64,
	archive_min_free_bytes: i64,
}

Sync_File_Row :: struct {
	message_id:    i64,
	state:         string,
	archived_at:   i64,
	archived_path: string,
}

store_open :: proc(path: string) -> (store: Store, err: string) {
	db, open_err := db_open(path)
	if len(open_err) > 0 do return {}, open_err
	store.db = db
	store.path = strings.clone(path)
	if e := db_exec(store.db, SCHEMA_V1); len(e) > 0 {
		store_close(&store)
		return {}, fmt.aprintf("applying schema: %s", e)
	}
	return store, ""
}

store_close :: proc(store: ^Store) {
	db_close(&store.db)
	delete(store.path)
	store.path = ""
}

store_insert_account :: proc(store: ^Store, input: Account_Input) -> (id: i64, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		INSERT INTO accounts
			(address, display_name, domain, color, inbox_path, archive_path,
			 archive_max_bytes, archive_min_free_bytes)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?)`)
	if len(prep_err) > 0 do return 0, prep_err
	defer stmt_finalize(&stmt)

	stmt_bind_text(stmt, 1, input.address)
	stmt_bind_text(stmt, 2, input.display_name)
	stmt_bind_text(stmt, 3, input.domain)
	stmt_bind_text(stmt, 4, input.color)
	stmt_bind_text(stmt, 5, input.inbox_path)
	stmt_bind_text(stmt, 6, input.archive_path)
	stmt_bind_i64(stmt, 7, 250 * 1024 * 1024 * 1024)
	stmt_bind_i64(stmt, 8, 20 * 1024 * 1024 * 1024)
	if rc := stmt_step(stmt); rc != SQLITE_DONE {
		return 0, db_errmsg(store.db)
	}
	return db_last_insert_rowid(store.db), ""
}

store_insert_thread :: proc(store: ^Store, input: Thread_Input) -> (id: i64, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		INSERT INTO threads
			(account_id, subject_norm, last_message_at, message_count, unread_count)
		VALUES (?, ?, ?, ?, ?)`)
	if len(prep_err) > 0 do return 0, prep_err
	defer stmt_finalize(&stmt)

	stmt_bind_i64(stmt, 1, input.account_id)
	stmt_bind_text(stmt, 2, input.subject_norm)
	stmt_bind_i64(stmt, 3, input.last_message_at)
	stmt_bind_i64(stmt, 4, i64(input.message_count))
	stmt_bind_i64(stmt, 5, i64(input.unread_count))
	if rc := stmt_step(stmt); rc != SQLITE_DONE {
		return 0, db_errmsg(store.db)
	}
	return db_last_insert_rowid(store.db), ""
}

// store_insert_message collapses duplicate deliveries on (account, raw_sha256),
// returns the existing id for a duplicate, and indexes new messages into FTS.
store_insert_message :: proc(store: ^Store, input: Message_Input) -> (id: i64, inserted: bool, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		INSERT OR IGNORE INTO messages
			(account_id, thread_id, raw_sha256, raw_path, subject, from_json,
			 to_json, received_at, snippet, body_text, body_html, has_html,
			 has_attachments, parse_error, is_read)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
	if len(prep_err) > 0 do return 0, false, prep_err
	defer stmt_finalize(&stmt)

	stmt_bind_i64(stmt, 1, input.account_id)
	stmt_bind_i64(stmt, 2, input.thread_id)
	stmt_bind_text(stmt, 3, input.raw_sha256)
	stmt_bind_text(stmt, 4, input.raw_path)
	stmt_bind_text(stmt, 5, input.subject)
	stmt_bind_text(stmt, 6, input.from_json)
	stmt_bind_text(stmt, 7, input.to_json)
	stmt_bind_i64(stmt, 8, input.received_at)
	stmt_bind_text(stmt, 9, input.snippet)
	stmt_bind_text(stmt, 10, input.body_text)
	stmt_bind_text(stmt, 11, input.body_html)
	stmt_bind_i64(stmt, 12, input.has_html ? 1 : 0)
	stmt_bind_i64(stmt, 13, input.has_attachments ? 1 : 0)
	stmt_bind_text(stmt, 14, input.parse_error)
	stmt_bind_i64(stmt, 15, input.is_read ? 1 : 0)
	if rc := stmt_step(stmt); rc != SQLITE_DONE {
		return 0, false, db_errmsg(store.db)
	}

	if db_changes(store.db) == 0 {
		existing, lookup_err := store_message_id_by_sha(store, input.account_id, input.raw_sha256)
		return existing, false, lookup_err
	}

	id = db_last_insert_rowid(store.db)
	if index_err := store_index_message(store, id, input); len(index_err) > 0 {
		return id, true, index_err
	}
	return id, true, ""
}

store_message_id_by_sha :: proc(store: ^Store, account_id: i64, sha: string) -> (i64, string) {
	stmt, err := stmt_prepare(store.db, `
		SELECT id FROM messages WHERE account_id = ? AND raw_sha256 = ? LIMIT 1`)
	if len(err) > 0 do return 0, err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, account_id)
	stmt_bind_text(stmt, 2, sha)
	if rc := stmt_step(stmt); rc == SQLITE_ROW {
		return stmt_column_i64(stmt, 0), ""
	} else if rc != SQLITE_DONE {
		return 0, db_errmsg(store.db)
	}
	return 0, "message not found"
}

store_index_message :: proc(store: ^Store, id: i64, input: Message_Input) -> string {
	stmt, err := stmt_prepare(store.db, `
		INSERT INTO message_fts(rowid, subject, body_text, from_text, to_text)
		VALUES (?, ?, ?, ?, ?)`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, id)
	stmt_bind_text(stmt, 2, input.subject)
	stmt_bind_text(stmt, 3, input.body_text)
	stmt_bind_text(stmt, 4, input.from_text)
	stmt_bind_text(stmt, 5, input.to_text_)
	if rc := stmt_step(stmt); rc != SQLITE_DONE {
		return db_errmsg(store.db)
	}
	return ""
}

store_inbox :: proc(store: ^Store, account_id: i64, limit: int = 100) -> (rows: []Message_Row, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT id, thread_id, subject, from_json, received_at, snippet, body_text, is_read
		FROM messages
		WHERE account_id = ? AND is_archived = 0 AND is_trashed = 0
		ORDER BY received_at DESC
		LIMIT ?`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, account_id)
	stmt_bind_i64(stmt, 2, i64(limit))

	out := make([dynamic]Message_Row, 0, 32)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, db_errmsg(store.db)
		append(&out, Message_Row{
			id = stmt_column_i64(stmt, 0),
			thread_id = stmt_column_i64(stmt, 1),
			subject = stmt_column_text(stmt, 2),
			from_json = stmt_column_text(stmt, 3),
			received_at = stmt_column_i64(stmt, 4),
			snippet = stmt_column_text(stmt, 5),
			body_text = stmt_column_text(stmt, 6),
			is_read = stmt_column_i64(stmt, 7) != 0,
		})
	}
	return out[:], ""
}

store_search :: proc(store: ^Store, query: string, limit: int = 100) -> (rows: []Message_Row, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT m.id, m.thread_id, m.subject, m.from_json, m.received_at, m.snippet, m.body_text, m.is_read
		FROM message_fts f
		JOIN messages m ON m.id = f.rowid
		WHERE message_fts MATCH ? AND m.is_trashed = 0
		ORDER BY m.received_at DESC
		LIMIT ?`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_text(stmt, 1, query)
	stmt_bind_i64(stmt, 2, i64(limit))

	out := make([dynamic]Message_Row, 0, 32)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, db_errmsg(store.db)
		append(&out, Message_Row{
			id = stmt_column_i64(stmt, 0),
			thread_id = stmt_column_i64(stmt, 1),
			subject = stmt_column_text(stmt, 2),
			from_json = stmt_column_text(stmt, 3),
			received_at = stmt_column_i64(stmt, 4),
			snippet = stmt_column_text(stmt, 5),
			body_text = stmt_column_text(stmt, 6),
			is_read = stmt_column_i64(stmt, 7) != 0,
		})
	}
	return out[:], ""
}

store_account_count :: proc(store: ^Store) -> (count: i64, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `SELECT COUNT(*) FROM accounts`)
	if len(prep_err) > 0 do return 0, prep_err
	defer stmt_finalize(&stmt)
	if rc := stmt_step(stmt); rc != SQLITE_ROW {
		return 0, db_errmsg(store.db)
	}
	return stmt_column_i64(stmt, 0), ""
}

store_account_id_by_address :: proc(store: ^Store, address: string) -> (id: i64, found: bool, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `SELECT id FROM accounts WHERE address = ? LIMIT 1`)
	if len(prep_err) > 0 do return 0, false, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_text(stmt, 1, address)
	rc := stmt_step(stmt)
	if rc == SQLITE_ROW do return stmt_column_i64(stmt, 0), true, ""
	if rc != SQLITE_DONE do return 0, false, db_errmsg(store.db)
	return 0, false, ""
}

store_first_account :: proc(store: ^Store) -> (id: i64, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `SELECT id FROM accounts ORDER BY id LIMIT 1`)
	if len(prep_err) > 0 do return 0, prep_err
	defer stmt_finalize(&stmt)
	if rc := stmt_step(stmt); rc == SQLITE_ROW {
		return stmt_column_i64(stmt, 0), ""
	} else if rc != SQLITE_DONE {
		return 0, db_errmsg(store.db)
	}
	return 0, "no account"
}

// store_upsert_thread finds an existing thread by normalized subject within an
// account and updates its counters, or creates a new one.
store_upsert_thread :: proc(store: ^Store, account_id: i64, subject_norm: string, received_at: i64, unread: bool) -> (id: i64, err: string) {
	norm := strings.to_lower(strings.trim_space(subject_norm))
	defer delete(norm)
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT id FROM threads WHERE account_id = ? AND subject_norm = ? ORDER BY id LIMIT 1`)
	if len(prep_err) > 0 do return 0, prep_err
	stmt_bind_i64(stmt, 1, account_id)
	stmt_bind_text(stmt, 2, norm)
	rc := stmt_step(stmt)
	if rc == SQLITE_ROW {
		id = stmt_column_i64(stmt, 0)
		stmt_finalize(&stmt)
		update, uerr := stmt_prepare(store.db, `
			UPDATE threads SET
				last_message_at = MAX(last_message_at, ?),
				message_count = message_count + 1,
				unread_count = unread_count + ?
			WHERE id = ?`)
		if len(uerr) > 0 do return id, uerr
		stmt_bind_i64(update, 1, received_at)
		stmt_bind_i64(update, 2, unread ? 1 : 0)
		stmt_bind_i64(update, 3, id)
		if urc := stmt_step(update); urc != SQLITE_DONE {
			stmt_finalize(&update)
			return id, db_errmsg(store.db)
		}
		stmt_finalize(&update)
		return id, ""
	}
	stmt_finalize(&stmt)
	if rc != SQLITE_DONE do return 0, db_errmsg(store.db)
	return store_insert_thread(store, Thread_Input{
		account_id = account_id,
		subject_norm = norm,
		last_message_at = received_at,
		message_count = 1,
		unread_count = unread ? 1 : 0,
	})
}

store_sync_file_known :: proc(store: ^Store, account_id: i64, server_path, sha256: string) -> (known: bool, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT 1 FROM sync_files
		WHERE account_id = ? AND server_path = ? AND sha256 = ? LIMIT 1`)
	if len(prep_err) > 0 do return false, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, account_id)
	stmt_bind_text(stmt, 2, server_path)
	stmt_bind_text(stmt, 3, sha256)
	rc := stmt_step(stmt)
	if rc == SQLITE_ROW do return true, ""
	if rc != SQLITE_DONE do return false, db_errmsg(store.db)
	return false, ""
}

store_record_sync_file :: proc(store: ^Store, account_id, message_id: i64, server_path, filename: string, size, mtime: i64, sha256: string) -> string {
	stmt, err := stmt_prepare(store.db, `
		INSERT INTO sync_files
			(account_id, server_path, filename, size_bytes, mtime, sha256,
			 state, message_id, first_seen_at)
		VALUES (?, ?, ?, ?, ?, ?, 'committed', ?, ?)
		ON CONFLICT(account_id, server_path) DO UPDATE SET
			filename = excluded.filename,
			size_bytes = excluded.size_bytes,
			mtime = excluded.mtime,
			sha256 = excluded.sha256,
			state = excluded.state,
			message_id = excluded.message_id`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, account_id)
	stmt_bind_text(stmt, 2, server_path)
	stmt_bind_text(stmt, 3, filename)
	stmt_bind_i64(stmt, 4, size)
	stmt_bind_i64(stmt, 5, mtime)
	stmt_bind_text(stmt, 6, sha256)
	stmt_bind_i64(stmt, 7, message_id)
	stmt_bind_i64(stmt, 8, mtime)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

store_sync_log_start :: proc(store: ^Store, account_id: i64, started_at: i64) -> (id: i64, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `INSERT INTO sync_log(account_id, started_at) VALUES (?, ?)`)
	if len(prep_err) > 0 do return 0, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, account_id)
	stmt_bind_i64(stmt, 2, started_at)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return 0, db_errmsg(store.db)
	return db_last_insert_rowid(store.db), ""
}

store_sync_log_finish :: proc(store: ^Store, id: i64, listed, fetched, archived, pruned: int, error_text: string) -> string {
	stmt, err := stmt_prepare(store.db, `
		UPDATE sync_log SET
			finished_at = ?, listed = ?, fetched = ?, archived = ?, pruned = ?, error = ?
		WHERE id = ?`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, time_to_now())
	stmt_bind_i64(stmt, 2, i64(listed))
	stmt_bind_i64(stmt, 3, i64(fetched))
	stmt_bind_i64(stmt, 4, i64(archived))
	stmt_bind_i64(stmt, 5, i64(pruned))
	stmt_bind_text(stmt, 6, error_text)
	stmt_bind_i64(stmt, 7, id)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

store_get_account :: proc(store: ^Store, id: i64) -> (row: Account_Row, found: bool, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT id, address, display_name, inbox_path, archive_path,
		       archive_max_bytes, archive_min_free_bytes
		FROM accounts WHERE id = ?`)
	if len(prep_err) > 0 do return {}, false, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, id)
	rc := stmt_step(stmt)
	if rc == SQLITE_DONE do return {}, false, ""
	if rc != SQLITE_ROW do return {}, false, db_errmsg(store.db)
	return Account_Row{
		id = stmt_column_i64(stmt, 0),
		address = stmt_column_text(stmt, 1),
		display_name = stmt_column_text(stmt, 2),
		inbox_path = stmt_column_text(stmt, 3),
		archive_path = stmt_column_text(stmt, 4),
		archive_max_bytes = stmt_column_i64(stmt, 5),
		archive_min_free_bytes = stmt_column_i64(stmt, 6),
	}, true, ""
}

store_sync_file_get :: proc(store: ^Store, account_id: i64, server_path: string) -> (row: Sync_File_Row, found: bool, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT message_id, state, archived_at, archived_path
		FROM sync_files WHERE account_id = ? AND server_path = ? LIMIT 1`)
	if len(prep_err) > 0 do return {}, false, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, account_id)
	stmt_bind_text(stmt, 2, server_path)
	rc := stmt_step(stmt)
	if rc == SQLITE_DONE do return {}, false, ""
	if rc != SQLITE_ROW do return {}, false, db_errmsg(store.db)
	return Sync_File_Row{
		message_id = stmt_column_i64(stmt, 0),
		state = stmt_column_text(stmt, 1),
		archived_at = stmt_column_i64(stmt, 2),
		archived_path = stmt_column_text(stmt, 3),
	}, true, ""
}

store_mark_sync_archived :: proc(store: ^Store, account_id: i64, server_path, archived_path: string, archived_at: i64) -> string {
	stmt, err := stmt_prepare(store.db, `
		UPDATE sync_files
		SET state = 'archived', archived_at = ?, archived_path = ?
		WHERE account_id = ? AND server_path = ?`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, archived_at)
	stmt_bind_text(stmt, 2, archived_path)
	stmt_bind_i64(stmt, 3, account_id)
	stmt_bind_text(stmt, 4, server_path)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

message_row_destroy :: proc(row: ^Message_Row) {
	delete(row.subject)
	delete(row.from_json)
	delete(row.snippet)
	delete(row.body_text)
	row^ = {}
}

message_rows_destroy :: proc(rows: ^[]Message_Row) {
	for &row in rows^ do message_row_destroy(&row)
	delete(rows^)
	rows^ = nil
}

account_row_destroy :: proc(row: ^Account_Row) {
	delete(row.address)
	delete(row.display_name)
	delete(row.inbox_path)
	delete(row.archive_path)
	row^ = {}
}

sync_file_row_destroy :: proc(row: ^Sync_File_Row) {
	delete(row.state)
	delete(row.archived_path)
	row^ = {}
}
