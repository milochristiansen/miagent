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
	address:                string,
	display_name:           string,
	source:                 string, // local | ssh
	ssh_host:               string,
	ssh_user:               string,
	inbox_path:             string,
	archive_path:           string,
	scan_new:               bool,
	scan_cur:               bool,
	archive_max_bytes:      i64,
	archive_min_free_bytes: i64,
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
	cc_json:     string,
	message_id:  string,
	in_reply_to: string,
	references:  string,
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
	account_id:  i64,
	thread_id:   i64,
	subject:     string,
	from_json:   string,
	received_at: i64,
	snippet:     string,
	body_text:   string,
	has_html:    bool,
	is_read:     bool,
	priority:    string,
	priority_source: string,
	priority_reason: string,
}

Account_Row :: struct {
	id:                     i64,
	address:                string,
	display_name:           string,
	source:                 string,
	ssh_host:               string,
	ssh_user:               string,
	inbox_path:             string,
	archive_path:           string,
	scan_new:               bool,
	scan_cur:               bool,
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
	if e := db_exec(store.db, SCHEMA_V2); len(e) > 0 {
		store_close(&store)
		return {}, fmt.aprintf("applying schema v2: %s", e)
	}
	if e := db_exec(store.db, SCHEMA_V3); len(e) > 0 {
		store_close(&store)
		return {}, fmt.aprintf("applying schema v3: %s", e)
	}
	if e := db_exec(store.db, SCHEMA_V4); len(e) > 0 {
		store_close(&store)
		return {}, fmt.aprintf("applying schema v4: %s", e)
	}
	if e := db_exec(store.db, SCHEMA_V5); len(e) > 0 {
		store_close(&store)
		return {}, fmt.aprintf("applying schema v5: %s", e)
	}
	if e := db_exec(store.db, SCHEMA_V6); len(e) > 0 {
		store_close(&store)
		return {}, fmt.aprintf("applying schema v6: %s", e)
	}
	if e := db_exec(store.db, SCHEMA_V7); len(e) > 0 {
		store_close(&store)
		return {}, fmt.aprintf("applying schema v7: %s", e)
	}
	if e := db_exec(store.db, SCHEMA_V8_META); len(e) > 0 {
		store_close(&store)
		return {}, fmt.aprintf("applying schema v8 meta: %s", e)
	}
	if e := migrate_v8(&store); len(e) > 0 {
		store_close(&store)
		return {}, fmt.aprintf("applying schema v8 drops: %s", e)
	}
	return store, ""
}

// migrate_v8 drops the columns removed from SCHEMA_V1 for databases created
// before V8. SQLite has no DROP COLUMN IF EXISTS, so each drop is guarded by a
// pragma_table_info lookup; the step is idempotent and safe on every open.
migrate_v8 :: proc(store: ^Store) -> string {
	for drop in DROPPED_COLUMNS_V8 {
		exists, err := column_exists(store, drop.table, drop.column)
		if len(err) > 0 do return err
		if !exists do continue
		stmt, prep_err := stmt_prepare(store.db, fmt.tprintf("ALTER TABLE %s DROP COLUMN %s", drop.table, drop.column))
		if len(prep_err) > 0 do return prep_err
		defer stmt_finalize(&stmt)
		if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	}
	return ""
}

column_exists :: proc(store: ^Store, table, column: string) -> (exists: bool, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `SELECT 1 FROM pragma_table_info(?) WHERE name = ? LIMIT 1`)
	if len(prep_err) > 0 do return false, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_text(stmt, 1, table)
	stmt_bind_text(stmt, 2, column)
	rc := stmt_step(stmt)
	if rc == SQLITE_ROW do return true, ""
	if rc != SQLITE_DONE do return false, db_errmsg(store.db)
	return false, ""
}

store_close :: proc(store: ^Store) {
	db_close(&store.db)
	delete(store.path)
	store.path = ""
}

store_insert_account :: proc(store: ^Store, input: Account_Input) -> (id: i64, err: string) {
	source := len(input.source) > 0 ? input.source : "local"
	max_bytes := input.archive_max_bytes
	if max_bytes <= 0 do max_bytes = 250 * 1024 * 1024 * 1024
	min_free := input.archive_min_free_bytes
	if min_free <= 0 do min_free = 20 * 1024 * 1024 * 1024
	scan_new := input.scan_new
	scan_cur := input.scan_cur
	if !scan_new && !scan_cur {
		scan_new = true
		scan_cur = true
	}
	stmt, prep_err := stmt_prepare(store.db, `
		INSERT INTO accounts
			(address, display_name, source, ssh_host, ssh_user,
			 inbox_path, archive_path, scan_new, scan_cur,
			 archive_max_bytes, archive_min_free_bytes)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
	if len(prep_err) > 0 do return 0, prep_err
	defer stmt_finalize(&stmt)

	stmt_bind_text(stmt, 1, input.address)
	stmt_bind_text(stmt, 2, input.display_name)
	stmt_bind_text(stmt, 3, source)
	stmt_bind_text(stmt, 4, input.ssh_host)
	stmt_bind_text(stmt, 5, input.ssh_user)
	stmt_bind_text(stmt, 6, input.inbox_path)
	stmt_bind_text(stmt, 7, input.archive_path)
	stmt_bind_i64(stmt, 8, scan_new ? 1 : 0)
	stmt_bind_i64(stmt, 9, scan_cur ? 1 : 0)
	stmt_bind_i64(stmt, 10, max_bytes)
	stmt_bind_i64(stmt, 11, min_free)
	if rc := stmt_step(stmt); rc != SQLITE_DONE {
		return 0, db_errmsg(store.db)
	}
	return db_last_insert_rowid(store.db), ""
}

// store_upsert_account keeps the DB row in sync with accounts.json. Existing
// accounts are updated in place so message/rule foreign keys stay stable.
store_upsert_account :: proc(store: ^Store, input: Account_Input) -> (id: i64, err: string) {
	existing_id, found, ferr := store_account_id_by_address(store, input.address)
	if len(ferr) > 0 do return 0, ferr
	if !found do return store_insert_account(store, input)
	source := len(input.source) > 0 ? input.source : "local"
	max_bytes := input.archive_max_bytes
	if max_bytes <= 0 do max_bytes = 250 * 1024 * 1024 * 1024
	min_free := input.archive_min_free_bytes
	if min_free <= 0 do min_free = 20 * 1024 * 1024 * 1024
	scan_new := input.scan_new
	scan_cur := input.scan_cur
	if !scan_new && !scan_cur {
		scan_new = true
		scan_cur = true
	}
	stmt, prep_err := stmt_prepare(store.db, `
		UPDATE accounts SET display_name = ?, source = ?,
		       ssh_host = ?, ssh_user = ?, inbox_path = ?, archive_path = ?,
		       scan_new = ?, scan_cur = ?, archive_max_bytes = ?,
		       archive_min_free_bytes = ?, enabled = 1
		WHERE id = ?`)
	if len(prep_err) > 0 do return 0, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_text(stmt, 1, input.display_name)
	stmt_bind_text(stmt, 2, source)
	stmt_bind_text(stmt, 3, input.ssh_host)
	stmt_bind_text(stmt, 4, input.ssh_user)
	stmt_bind_text(stmt, 5, input.inbox_path)
	stmt_bind_text(stmt, 6, input.archive_path)
	stmt_bind_i64(stmt, 7, scan_new ? 1 : 0)
	stmt_bind_i64(stmt, 8, scan_cur ? 1 : 0)
	stmt_bind_i64(stmt, 9, max_bytes)
	stmt_bind_i64(stmt, 10, min_free)
	stmt_bind_i64(stmt, 11, existing_id)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return 0, db_errmsg(store.db)
	return existing_id, ""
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
			 to_json, cc_json, message_id, in_reply_to, references_,
			 received_at, snippet, body_text, body_html, has_html,
			 has_attachments, parse_error, is_read)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
	if len(prep_err) > 0 do return 0, false, prep_err
	defer stmt_finalize(&stmt)

	stmt_bind_i64(stmt, 1, input.account_id)
	stmt_bind_i64(stmt, 2, input.thread_id)
	stmt_bind_text(stmt, 3, input.raw_sha256)
	stmt_bind_text(stmt, 4, input.raw_path)
	stmt_bind_text(stmt, 5, input.subject)
	stmt_bind_text(stmt, 6, input.from_json)
	stmt_bind_text(stmt, 7, input.to_json)
	stmt_bind_text(stmt, 8, input.cc_json)
	stmt_bind_text(stmt, 9, input.message_id)
	stmt_bind_text(stmt, 10, input.in_reply_to)
	stmt_bind_text(stmt, 11, input.references)
	stmt_bind_i64(stmt, 12, input.received_at)
	stmt_bind_text(stmt, 13, input.snippet)
	stmt_bind_text(stmt, 14, input.body_text)
	stmt_bind_text(stmt, 15, input.body_html)
	stmt_bind_i64(stmt, 16, input.has_html ? 1 : 0)
	stmt_bind_i64(stmt, 17, input.has_attachments ? 1 : 0)
	stmt_bind_text(stmt, 18, input.parse_error)
	stmt_bind_i64(stmt, 19, input.is_read ? 1 : 0)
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
	return 0, strings.clone("message not found")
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
		SELECT m.id, m.account_id, m.thread_id, m.subject, m.from_json, m.received_at, m.snippet,
		       m.body_text, m.has_html, m.is_read, d.priority, d.source, d.reason
		FROM messages m
		LEFT JOIN decisions d ON d.message_id = m.id
		WHERE (? = 0 OR m.account_id = ?) AND m.is_archived = 0 AND m.is_trashed = 0
		ORDER BY m.received_at DESC
		LIMIT ?`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, account_id)
	stmt_bind_i64(stmt, 2, account_id)
	stmt_bind_i64(stmt, 3, i64(limit))

	out := make([dynamic]Message_Row, 0, 32)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, db_errmsg(store.db)
		append(&out, Message_Row{
			id = stmt_column_i64(stmt, 0),
			account_id = stmt_column_i64(stmt, 1),
			thread_id = stmt_column_i64(stmt, 2),
			subject = stmt_column_text(stmt, 3),
			from_json = stmt_column_text(stmt, 4),
			received_at = stmt_column_i64(stmt, 5),
			snippet = stmt_column_text(stmt, 6),
			body_text = stmt_column_text(stmt, 7),
			has_html = stmt_column_i64(stmt, 8) != 0,
			is_read = stmt_column_i64(stmt, 9) != 0,
			priority = stmt_column_text(stmt, 10),
			priority_source = stmt_column_text(stmt, 11),
			priority_reason = stmt_column_text(stmt, 12),
		})
	}
	return out[:], ""
}

fts_query :: proc(query: string) -> string {
	parts := strings.split(query, " ")
	defer delete(parts)
	b := strings.builder_make()
	for part in parts {
		token := strings.trim_space(part)
		if len(token) == 0 do continue
		if strings.builder_len(b) > 0 do strings.write_byte(&b, ' ')
		strings.write_byte(&b, '"')
		for c in token {
			if c == '"' do strings.write_byte(&b, '"')
			strings.write_rune(&b, c)
		}
		strings.write_byte(&b, '"')
	}
	return strings.to_string(b)
}

store_search :: proc(store: ^Store, query: string, limit: int = 100) -> (rows: []Message_Row, err: string) {
	safe := fts_query(query)
	defer delete(safe)
	if len(safe) == 0 do return nil, ""
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT m.id, m.account_id, m.thread_id, m.subject, m.from_json, m.received_at, m.snippet,
		       m.body_text, m.has_html, m.is_read, d.priority, d.source, d.reason
		FROM message_fts f
		JOIN messages m ON m.id = f.rowid
		LEFT JOIN decisions d ON d.message_id = m.id
		WHERE message_fts MATCH ? AND m.is_trashed = 0
		ORDER BY m.received_at DESC
		LIMIT ?`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_text(stmt, 1, safe)
	stmt_bind_i64(stmt, 2, i64(limit))

	out := make([dynamic]Message_Row, 0, 32)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, db_errmsg(store.db)
		append(&out, Message_Row{
			id = stmt_column_i64(stmt, 0),
			account_id = stmt_column_i64(stmt, 1),
			thread_id = stmt_column_i64(stmt, 2),
			subject = stmt_column_text(stmt, 3),
			from_json = stmt_column_text(stmt, 4),
			received_at = stmt_column_i64(stmt, 5),
			snippet = stmt_column_text(stmt, 6),
			body_text = stmt_column_text(stmt, 7),
			has_html = stmt_column_i64(stmt, 8) != 0,
			is_read = stmt_column_i64(stmt, 9) != 0,
			priority = stmt_column_text(stmt, 10),
			priority_source = stmt_column_text(stmt, 11),
			priority_reason = stmt_column_text(stmt, 12),
		})
	}
	return out[:], ""
}

store_messages_for_label :: proc(store: ^Store, account_id: i64, label: string, limit: int = 100) -> (rows: []Message_Row, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT m.id, m.account_id, m.thread_id, m.subject, m.from_json, m.received_at, m.snippet,
		       m.body_text, m.has_html, m.is_read, d.priority, d.source, d.reason
		FROM messages m
		JOIN message_labels ml ON ml.message_id = m.id
		JOIN labels l ON l.id = ml.label_id
		LEFT JOIN decisions d ON d.message_id = m.id
		WHERE (? = 0 OR m.account_id = ?) AND l.name = ? AND m.is_archived = 0 AND m.is_trashed = 0
		ORDER BY m.received_at DESC
		LIMIT ?`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, account_id)
	stmt_bind_i64(stmt, 2, account_id)
	stmt_bind_text(stmt, 3, label)
	stmt_bind_i64(stmt, 4, i64(limit))
	out := make([dynamic]Message_Row, 0, 32)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, db_errmsg(store.db)
		append(&out, Message_Row{
			id = stmt_column_i64(stmt, 0),
			account_id = stmt_column_i64(stmt, 1),
			thread_id = stmt_column_i64(stmt, 2),
			subject = stmt_column_text(stmt, 3),
			from_json = stmt_column_text(stmt, 4),
			received_at = stmt_column_i64(stmt, 5),
			snippet = stmt_column_text(stmt, 6),
			body_text = stmt_column_text(stmt, 7),
			has_html = stmt_column_i64(stmt, 8) != 0,
			is_read = stmt_column_i64(stmt, 9) != 0,
			priority = stmt_column_text(stmt, 10),
			priority_source = stmt_column_text(stmt, 11),
			priority_reason = stmt_column_text(stmt, 12),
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
	return 0, strings.clone("no account")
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
	id = db_last_insert_rowid(store.db)
	return id, ""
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
		SELECT id, address, display_name, source, ssh_host, ssh_user,
		       inbox_path, archive_path, scan_new, scan_cur,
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
		source = stmt_column_text(stmt, 3),
		ssh_host = stmt_column_text(stmt, 4),
		ssh_user = stmt_column_text(stmt, 5),
		inbox_path = stmt_column_text(stmt, 6),
		archive_path = stmt_column_text(stmt, 7),
		scan_new = stmt_column_i64(stmt, 8) != 0,
		scan_cur = stmt_column_i64(stmt, 9) != 0,
		archive_max_bytes = stmt_column_i64(stmt, 10),
		archive_min_free_bytes = stmt_column_i64(stmt, 11),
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
	delete(row.priority)
	delete(row.priority_source)
	delete(row.priority_reason)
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
	delete(row.source)
	delete(row.ssh_host)
	delete(row.ssh_user)
	delete(row.inbox_path)
	delete(row.archive_path)
	row^ = {}
}

sync_file_row_destroy :: proc(row: ^Sync_File_Row) {
	delete(row.state)
	delete(row.archived_path)
	row^ = {}
}

// --- M3 mail host support --------------------------------------------------

Message_Detail :: struct {
	id:              i64,
	thread_id:       i64,
	account_id:      i64,
	subject:         string,
	from_json:       string,
	to_json:         string,
	cc_json:         string,
	received_at:     i64,
	snippet:         string,
	body_text:       string,
	body_html:       string,
	has_html:        bool,
	is_read:         bool,
	is_archived:     bool,
	is_trashed:      bool,
	has_attachments: bool,
	message_id:       string,
	in_reply_to:      string,
	references:       string,
	// raw_path is the archived original message (.eml) when one was kept.
	raw_path: string,
}

message_detail_destroy :: proc(m: ^Message_Detail) {
	delete(m.subject)
	delete(m.from_json)
	delete(m.to_json)
	delete(m.cc_json)
	delete(m.snippet)
	delete(m.body_text)
	delete(m.body_html)
	delete(m.message_id)
	delete(m.in_reply_to)
	delete(m.references)
	delete(m.raw_path)
	m^ = {}
}

store_get_message :: proc(store: ^Store, id: i64) -> (row: Message_Detail, found: bool, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT id, thread_id, account_id, subject, from_json, to_json, cc_json,
		       received_at, snippet, body_text, COALESCE(body_html, ''), has_html,
		       is_read, is_archived, is_trashed, has_attachments,
		       COALESCE(message_id, ''), COALESCE(in_reply_to, ''), COALESCE(references_, ''),
		       COALESCE(raw_path, '')
		FROM messages WHERE id = ?`)
	if len(prep_err) > 0 do return {}, false, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, id)
	rc := stmt_step(stmt)
	if rc == SQLITE_DONE do return {}, false, ""
	if rc != SQLITE_ROW do return {}, false, db_errmsg(store.db)
	return Message_Detail{
		id = stmt_column_i64(stmt, 0),
		thread_id = stmt_column_i64(stmt, 1),
		account_id = stmt_column_i64(stmt, 2),
		subject = stmt_column_text(stmt, 3),
		from_json = stmt_column_text(stmt, 4),
		to_json = stmt_column_text(stmt, 5),
		cc_json = stmt_column_text(stmt, 6),
		received_at = stmt_column_i64(stmt, 7),
		snippet = stmt_column_text(stmt, 8),
		body_text = stmt_column_text(stmt, 9),
		body_html = stmt_column_text(stmt, 10),
		has_html = stmt_column_i64(stmt, 11) != 0,
		is_read = stmt_column_i64(stmt, 12) != 0,
		is_archived = stmt_column_i64(stmt, 13) != 0,
		is_trashed = stmt_column_i64(stmt, 14) != 0,
		has_attachments = stmt_column_i64(stmt, 15) != 0,
		message_id = stmt_column_text(stmt, 16),
		in_reply_to = stmt_column_text(stmt, 17),
		references = stmt_column_text(stmt, 18),
		raw_path = stmt_column_text(stmt, 19),
	}, true, ""
}

store_thread_message_ids :: proc(store: ^Store, thread_id: i64) -> (ids: []i64, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `SELECT id FROM messages WHERE thread_id = ? ORDER BY received_at, id`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, thread_id)
	out := make([dynamic]i64, 0, 16)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, db_errmsg(store.db)
		append(&out, stmt_column_i64(stmt, 0))
	}
	return out[:], ""
}

store_thread_messages :: proc(store: ^Store, thread_id: i64) -> (rows: []Message_Detail, err: string) {
	ids, ierr := store_thread_message_ids(store, thread_id)
	if len(ierr) > 0 do return nil, ierr
	defer delete(ids)
	out := make([dynamic]Message_Detail, 0, len(ids))
	for id in ids {
		row, found, rerr := store_get_message(store, id)
		if len(rerr) > 0 {
			for &r in out do message_detail_destroy(&r)
			delete(out)
			return nil, rerr
		}
		if found do append(&out, row)
	}
	return out[:], ""
}

message_details_destroy :: proc(rows: []Message_Detail) {
	for i in 0 ..< len(rows) {
		message_detail_destroy(&rows[i])
	}
	delete(rows)
}

store_set_read :: proc(store: ^Store, id: i64, read: bool) -> string {
	stmt, err := stmt_prepare(store.db, `UPDATE messages SET is_read = ? WHERE id = ?`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, read ? 1 : 0)
	stmt_bind_i64(stmt, 2, id)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

store_set_archived :: proc(store: ^Store, id: i64, archived: bool) -> string {
	stmt, err := stmt_prepare(store.db, `UPDATE messages SET is_archived = ? WHERE id = ?`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, archived ? 1 : 0)
	stmt_bind_i64(stmt, 2, id)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

store_set_trashed :: proc(store: ^Store, id: i64, trashed: bool) -> string {
	stmt, err := stmt_prepare(store.db, `UPDATE messages SET is_trashed = ?, trashed_at = ? WHERE id = ?`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, trashed ? 1 : 0)
	if trashed {
		stmt_bind_i64(stmt, 2, time_to_now())
	} else {
		stmt_bind_null(stmt, 2)
	}
	stmt_bind_i64(stmt, 3, id)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

store_apply_label :: proc(store: ^Store, message_id: i64, label: string) -> string {
	name := strings.trim_space(label)
	if len(name) == 0 do return ""
	{
		stmt, prep_err := stmt_prepare(store.db, `INSERT OR IGNORE INTO labels(name) VALUES (?)`)
		if len(prep_err) > 0 do return prep_err
		stmt_bind_text(stmt, 1, name)
		rc := stmt_step(stmt)
		stmt_finalize(&stmt)
		if rc != SQLITE_DONE do return db_errmsg(store.db)
	}
	label_id: i64
	{
		stmt, prep_err := stmt_prepare(store.db, `SELECT id FROM labels WHERE name = ?`)
		if len(prep_err) > 0 do return prep_err
		defer stmt_finalize(&stmt)
		stmt_bind_text(stmt, 1, name)
		if rc := stmt_step(stmt); rc == SQLITE_ROW {
			label_id = stmt_column_i64(stmt, 0)
		} else if rc != SQLITE_DONE {
			return db_errmsg(store.db)
		}
	}
	if label_id == 0 do return strings.clone("label not found")
	stmt, err := stmt_prepare(store.db, `INSERT OR IGNORE INTO message_labels(message_id, label_id) VALUES (?, ?)`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, message_id)
	stmt_bind_i64(stmt, 2, label_id)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

store_remove_label :: proc(store: ^Store, message_id: i64, label: string) -> string {
	stmt, err := stmt_prepare(store.db, `
		DELETE FROM message_labels
		WHERE message_id = ? AND label_id = (SELECT id FROM labels WHERE name = ?)`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, message_id)
	stmt_bind_text(stmt, 2, label)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

store_list_labels :: proc(store: ^Store) -> (labels: []string, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `SELECT name FROM labels ORDER BY name`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	out := make([dynamic]string, 0, 16)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, db_errmsg(store.db)
		append(&out, stmt_column_text(stmt, 0))
	}
	return out[:], ""
}

store_set_priority :: proc(store: ^Store, message_id: i64, priority, source, reason: string) -> string {
	stmt, err := stmt_prepare(store.db, `
		INSERT INTO decisions(message_id, priority, source, reason, input_hash, decided_at)
		VALUES (?, ?, ?, ?, ?, ?)
		ON CONFLICT(message_id) DO UPDATE SET
			priority = excluded.priority,
			source = excluded.source,
			reason = excluded.reason,
			decided_at = excluded.decided_at`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, message_id)
	stmt_bind_text(stmt, 2, priority)
	stmt_bind_text(stmt, 3, source)
	stmt_bind_text(stmt, 4, reason)
	stmt_bind_text(stmt, 5, fmt.tprintf("msg:%d", message_id))
	stmt_bind_i64(stmt, 6, time_to_now())
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

store_get_priority :: proc(store: ^Store, message_id: i64) -> (priority, source, reason: string, found: bool, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `SELECT priority, source, reason FROM decisions WHERE message_id = ?`)
	if len(prep_err) > 0 do return "", "", "", false, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, message_id)
	rc := stmt_step(stmt)
	if rc == SQLITE_DONE do return "", "", "", false, ""
	if rc != SQLITE_ROW do return "", "", "", false, db_errmsg(store.db)
	return stmt_column_text(stmt, 0), stmt_column_text(stmt, 1), stmt_column_text(stmt, 2), true, ""
}

Rule_Row :: struct {
	id:           string,
	name:         string,
	engine:       string,
	trigger:      string,
	runtime:      string,
	capabilities: string,
	enabled:      bool,
	sort_order:   int,
	authority:    string,
	definition:   string,
	source:       string,
	version:      int,
	author:       string,
	test_summary: string,
	last_error:   string,
	created_at:   i64,
	updated_at:   i64,
	runs:         int,
	matches:      int,
	errors:       int,
	consecutive_errors: int,
	last_run_at:  i64,
	last_run_error: string,
}

rule_row_destroy :: proc(r: ^Rule_Row) {
	delete(r.id)
	delete(r.name)
	delete(r.engine)
	delete(r.trigger)
	delete(r.runtime)
	delete(r.capabilities)
	delete(r.authority)
	delete(r.definition)
	delete(r.source)
	delete(r.author)
	delete(r.test_summary)
	delete(r.last_error)
	delete(r.last_run_error)
	r^ = {}
}

store_upsert_rule :: proc(store: ^Store, r: Rule_Row) -> string {
	if existing, found, eerr := store_get_rule_by_id(store, r.id); len(eerr) > 0 {
		return eerr
	} else if found {
		defer rule_row_destroy(&existing)
		if serr := store_snapshot_rule(store, existing); len(serr) > 0 do return serr
	}
	stmt, err := stmt_prepare(store.db, `
		INSERT INTO rules
			(id, name, engine, trigger, runtime, capabilities, enabled, sort_order,
			 authority, definition, source, version, author, test_summary, last_error,
			 created_at, updated_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(id) DO UPDATE SET
			name = excluded.name,
			engine = excluded.engine,
			trigger = excluded.trigger,
			runtime = excluded.runtime,
			capabilities = excluded.capabilities,
			enabled = excluded.enabled,
			sort_order = excluded.sort_order,
			authority = excluded.authority,
			definition = excluded.definition,
			source = excluded.source,
			version = rules.version + 1,
			author = excluded.author,
			test_summary = excluded.test_summary,
			last_error = excluded.last_error,
			updated_at = excluded.updated_at`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_text(stmt, 1, r.id)
	stmt_bind_text(stmt, 2, r.name)
	stmt_bind_text(stmt, 3, len(r.engine) > 0 ? r.engine : "program")
	stmt_bind_text(stmt, 4, len(r.trigger) > 0 ? r.trigger : "ingest")
	stmt_bind_text(stmt, 5, len(r.runtime) > 0 ? r.runtime : "psychoscript")
	stmt_bind_text(stmt, 6, r.capabilities)
	stmt_bind_i64(stmt, 7, r.enabled ? 1 : 0)
	stmt_bind_i64(stmt, 8, i64(r.sort_order))
	stmt_bind_text(stmt, 9, len(r.authority) > 0 ? r.authority : "floor")
	stmt_bind_text(stmt, 10, r.definition)
	stmt_bind_text(stmt, 11, r.source)
	stmt_bind_i64(stmt, 12, i64(max(r.version, 1)))
	stmt_bind_text(stmt, 13, len(r.author) > 0 ? r.author : "user")
	stmt_bind_text(stmt, 14, r.test_summary)
	stmt_bind_text(stmt, 15, r.last_error)
	now := time_to_now()
	stmt_bind_i64(stmt, 16, r.created_at > 0 ? r.created_at : now)
	stmt_bind_i64(stmt, 17, now)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

store_list_ingest_rules :: proc(store: ^Store) -> (rules: []Rule_Row, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT r.id, r.name, r.engine, r.trigger, r.runtime, r.capabilities, r.enabled, r.sort_order,
		       r.authority, r.definition, r.source, r.version, r.author, r.test_summary, r.last_error,
		       r.created_at, r.updated_at,
		       COALESCE(s.runs, 0), COALESCE(s.matches, 0), COALESCE(s.errors, 0),
		       COALESCE(s.consecutive_errors, 0), COALESCE(s.last_run_at, 0), s.last_error
		FROM rules r
		LEFT JOIN rule_stats s ON s.rule_id = r.id
		WHERE r.enabled = 1 AND r.trigger = 'ingest'
		ORDER BY r.sort_order, r.id`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	out := make([dynamic]Rule_Row, 0, 8)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, db_errmsg(store.db)
		append(&out, Rule_Row{
			id = stmt_column_text(stmt, 0),
			name = stmt_column_text(stmt, 1),
			engine = stmt_column_text(stmt, 2),
			trigger = stmt_column_text(stmt, 3),
			runtime = stmt_column_text(stmt, 4),
			capabilities = stmt_column_text(stmt, 5),
			enabled = stmt_column_i64(stmt, 6) != 0,
			sort_order = int(stmt_column_i64(stmt, 7)),
			authority = stmt_column_text(stmt, 8),
			definition = stmt_column_text(stmt, 9),
			source = stmt_column_text(stmt, 10),
			version = int(stmt_column_i64(stmt, 11)),
			author = stmt_column_text(stmt, 12),
			test_summary = stmt_column_text(stmt, 13),
			last_error = stmt_column_text(stmt, 14),
			created_at = stmt_column_i64(stmt, 15),
			updated_at = stmt_column_i64(stmt, 16),
			runs = int(stmt_column_i64(stmt, 17)),
			matches = int(stmt_column_i64(stmt, 18)),
			errors = int(stmt_column_i64(stmt, 19)),
			consecutive_errors = int(stmt_column_i64(stmt, 20)),
			last_run_at = stmt_column_i64(stmt, 21),
			last_run_error = stmt_column_text(stmt, 22),
		})
	}
	return out[:], ""
}

store_list_all_rules :: proc(store: ^Store) -> (rules: []Rule_Row, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT r.id, r.name, r.engine, r.trigger, r.runtime, r.capabilities, r.enabled, r.sort_order,
		       r.authority, r.definition, r.source, r.version, r.author, r.test_summary, r.last_error,
		       r.created_at, r.updated_at,
		       COALESCE(s.runs, 0), COALESCE(s.matches, 0), COALESCE(s.errors, 0),
		       COALESCE(s.consecutive_errors, 0), COALESCE(s.last_run_at, 0), s.last_error
		FROM rules r
		LEFT JOIN rule_stats s ON s.rule_id = r.id
		ORDER BY r.sort_order, r.id`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	out := make([dynamic]Rule_Row, 0, 8)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, db_errmsg(store.db)
		append(&out, Rule_Row{
			id = stmt_column_text(stmt, 0),
			name = stmt_column_text(stmt, 1),
			engine = stmt_column_text(stmt, 2),
			trigger = stmt_column_text(stmt, 3),
			runtime = stmt_column_text(stmt, 4),
			capabilities = stmt_column_text(stmt, 5),
			enabled = stmt_column_i64(stmt, 6) != 0,
			sort_order = int(stmt_column_i64(stmt, 7)),
			authority = stmt_column_text(stmt, 8),
			definition = stmt_column_text(stmt, 9),
			source = stmt_column_text(stmt, 10),
			version = int(stmt_column_i64(stmt, 11)),
			author = stmt_column_text(stmt, 12),
			test_summary = stmt_column_text(stmt, 13),
			last_error = stmt_column_text(stmt, 14),
			created_at = stmt_column_i64(stmt, 15),
			updated_at = stmt_column_i64(stmt, 16),
			runs = int(stmt_column_i64(stmt, 17)),
			matches = int(stmt_column_i64(stmt, 18)),
			errors = int(stmt_column_i64(stmt, 19)),
			consecutive_errors = int(stmt_column_i64(stmt, 20)),
			last_run_at = stmt_column_i64(stmt, 21),
			last_run_error = stmt_column_text(stmt, 22),
		})
	}
	return out[:], ""
}

rule_rows_destroy :: proc(rules: ^[]Rule_Row) {
	for &r in rules^ do rule_row_destroy(&r)
	delete(rules^)
	rules^ = nil
}

store_set_rule_enabled :: proc(store: ^Store, id: string, enabled: bool) -> string {
	stmt, err := stmt_prepare(store.db, `UPDATE rules SET enabled = ?, updated_at = ? WHERE id = ?`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, enabled ? 1 : 0)
	stmt_bind_i64(stmt, 2, time_to_now())
	stmt_bind_text(stmt, 3, id)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

Agent_Event_Input :: struct {
	session_id:     i64,
	at:             i64,
	kind:           string,
	trigger:        string,
	rule_id:        string,
	run_id:         string,
	tool:           string,
	source:         string,
	args_json:      string,
	result_json:    string,
	host_calls_json: string,
	undo_token:     string,
	content_sha256: string,
}

store_record_agent_event :: proc(store: ^Store, ev: Agent_Event_Input) -> (id: i64, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		INSERT INTO agent_events
			(session_id, at, kind, trigger, rule_id, run_id, tool, source,
			 args_json, result_json, host_calls_json, undo_token, content_sha256)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
	if len(prep_err) > 0 do return 0, prep_err
	defer stmt_finalize(&stmt)
	if ev.session_id > 0 {
		stmt_bind_i64(stmt, 1, ev.session_id)
	} else {
		stmt_bind_null(stmt, 1)
	}
	stmt_bind_i64(stmt, 2, ev.at > 0 ? ev.at : time_to_now())
	stmt_bind_text(stmt, 3, ev.kind)
	stmt_bind_text(stmt, 4, len(ev.trigger) > 0 ? ev.trigger : "agent")
	if len(ev.rule_id) > 0 {
		stmt_bind_text(stmt, 5, ev.rule_id)
	} else {
		stmt_bind_null(stmt, 5)
	}
	stmt_bind_text(stmt, 6, ev.run_id)
	stmt_bind_text(stmt, 7, ev.tool)
	stmt_bind_text(stmt, 8, ev.source)
	stmt_bind_text(stmt, 9, ev.args_json)
	stmt_bind_text(stmt, 10, ev.result_json)
	stmt_bind_text(stmt, 11, ev.host_calls_json)
	stmt_bind_text(stmt, 12, ev.undo_token)
	stmt_bind_text(stmt, 13, ev.content_sha256)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return 0, db_errmsg(store.db)
	return db_last_insert_rowid(store.db), ""
}

store_message_labels :: proc(store: ^Store, message_id: i64) -> (labels: []string, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT l.name
		FROM message_labels ml JOIN labels l ON l.id = ml.label_id
		WHERE ml.message_id = ? ORDER BY l.name`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, message_id)
	out := make([dynamic]string, 0, 4)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, db_errmsg(store.db)
		append(&out, stmt_column_text(stmt, 0))
	}
	return out[:], ""
}

store_message_has_label :: proc(store: ^Store, message_id: i64, label: string) -> (bool, string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT 1 FROM message_labels ml JOIN labels l ON l.id = ml.label_id
		WHERE ml.message_id = ? AND l.name = ? LIMIT 1`)
	if len(prep_err) > 0 do return false, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, message_id)
	stmt_bind_text(stmt, 2, label)
	rc := stmt_step(stmt)
	if rc == SQLITE_ROW do return true, ""
	if rc != SQLITE_DONE do return false, db_errmsg(store.db)
	return false, ""
}

store_delete_decision :: proc(store: ^Store, message_id: i64) -> string {
	stmt, err := stmt_prepare(store.db, `DELETE FROM decisions WHERE message_id = ?`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, message_id)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

Thread_Info :: struct {
	subject_norm:  string,
	message_count: int,
	unread_count:  int,
	found:         bool,
}

store_thread_info :: proc(store: ^Store, thread_id: i64) -> (info: Thread_Info, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT subject_norm, message_count, unread_count FROM threads WHERE id = ?`)
	if len(prep_err) > 0 do return {}, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, thread_id)
	rc := stmt_step(stmt)
	if rc == SQLITE_DONE do return {}, ""
	if rc != SQLITE_ROW do return {}, db_errmsg(store.db)
	return Thread_Info{
		subject_norm = stmt_column_text(stmt, 0),
		message_count = int(stmt_column_i64(stmt, 1)),
		unread_count = int(stmt_column_i64(stmt, 2)),
		found = true,
	}, ""
}

thread_info_destroy :: proc(info: ^Thread_Info) {
	delete(info.subject_norm)
	info^ = {}
}

store_create_draft :: proc(store: ^Store, account_id, thread_id: i64, subject, body_text, created_by: string) -> (id: i64, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		INSERT INTO drafts(account_id, thread_id, subject, body_text, created_by, status, created_at, updated_at)
		VALUES (?, ?, ?, ?, ?, 'draft', ?, ?)`)
	if len(prep_err) > 0 do return 0, prep_err
	defer stmt_finalize(&stmt)
	now := time_to_now()
	stmt_bind_i64(stmt, 1, account_id)
	if thread_id > 0 {
		stmt_bind_i64(stmt, 2, thread_id)
	} else {
		stmt_bind_null(stmt, 2)
	}
	stmt_bind_text(stmt, 3, subject)
	stmt_bind_text(stmt, 4, body_text)
	stmt_bind_text(stmt, 5, created_by)
	stmt_bind_i64(stmt, 6, now)
	stmt_bind_i64(stmt, 7, now)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return 0, db_errmsg(store.db)
	return db_last_insert_rowid(store.db), ""
}

store_create_label :: proc(store: ^Store, name: string) -> string {
	stmt, err := stmt_prepare(store.db, `INSERT OR IGNORE INTO labels(name) VALUES (?)`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_text(stmt, 1, strings.trim_space(name))
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

Agent_Event_Row :: struct {
	id:           i64,
	at:           i64,
	kind:         string,
	trigger:      string,
	rule_id:      string,
	run_id:       string,
	tool:         string,
	result_json:  string,
	undo_token:   string,
	source:       string,
	host_calls_json: string,
	args_json:    string,
}

agent_event_row_destroy :: proc(row: ^Agent_Event_Row) {
	delete(row.kind)
	delete(row.trigger)
	delete(row.rule_id)
	delete(row.run_id)
	delete(row.tool)
	delete(row.result_json)
	delete(row.undo_token)
	delete(row.source)
	delete(row.host_calls_json)
	delete(row.args_json)
	row^ = {}
}

store_get_agent_event :: proc(store: ^Store, id: i64) -> (row: Agent_Event_Row, found: bool, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT id, at, kind, trigger, rule_id, run_id, tool, result_json, undo_token, source, host_calls_json, args_json
		FROM agent_events WHERE id = ?`)
	if len(prep_err) > 0 do return {}, false, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, id)
	rc := stmt_step(stmt)
	if rc == SQLITE_DONE do return {}, false, ""
	if rc != SQLITE_ROW do return {}, false, db_errmsg(store.db)
	return Agent_Event_Row{
		id = stmt_column_i64(stmt, 0),
		at = stmt_column_i64(stmt, 1),
		kind = stmt_column_text(stmt, 2),
		trigger = stmt_column_text(stmt, 3),
		rule_id = stmt_column_text(stmt, 4),
		run_id = stmt_column_text(stmt, 5),
		tool = stmt_column_text(stmt, 6),
		result_json = stmt_column_text(stmt, 7),
		undo_token = stmt_column_text(stmt, 8),
		source = stmt_column_text(stmt, 9),
		host_calls_json = stmt_column_text(stmt, 10),
		args_json = stmt_column_text(stmt, 11),
	}, true, ""
}

store_list_recent_agent_events :: proc(store: ^Store, limit: int = 100) -> (rows: []Agent_Event_Row, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT id, at, kind, trigger, rule_id, run_id, tool, result_json, undo_token, source, host_calls_json, args_json
		FROM agent_events ORDER BY id DESC LIMIT ?`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, i64(limit))
	out := make([dynamic]Agent_Event_Row, 0, 32)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, db_errmsg(store.db)
		append(&out, Agent_Event_Row{
			id = stmt_column_i64(stmt, 0),
			at = stmt_column_i64(stmt, 1),
			kind = stmt_column_text(stmt, 2),
			trigger = stmt_column_text(stmt, 3),
			rule_id = stmt_column_text(stmt, 4),
			run_id = stmt_column_text(stmt, 5),
			tool = stmt_column_text(stmt, 6),
			result_json = stmt_column_text(stmt, 7),
			undo_token = stmt_column_text(stmt, 8),
			source = stmt_column_text(stmt, 9),
			host_calls_json = stmt_column_text(stmt, 10),
			args_json = stmt_column_text(stmt, 11),
		})
	}
	return out[:], ""
}

agent_event_rows_destroy :: proc(rows: ^[]Agent_Event_Row) {
	for &row in rows^ do agent_event_row_destroy(&row)
	delete(rows^)
	rows^ = nil
}

store_clear_agent_event_undo :: proc(store: ^Store, id: i64) -> string {
	stmt, err := stmt_prepare(store.db, `UPDATE agent_events SET undo_token = '' WHERE id = ?`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, id)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

store_update_rule_test :: proc(store: ^Store, id, summary, last_error: string) -> string {
	stmt, err := stmt_prepare(store.db, `UPDATE rules SET test_summary = ?, last_error = ?, updated_at = ? WHERE id = ?`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_text(stmt, 1, summary)
	stmt_bind_text(stmt, 2, last_error)
	stmt_bind_i64(stmt, 3, time_to_now())
	stmt_bind_text(stmt, 4, id)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

Notification_Row :: struct {
	id:         i64,
	account_id: i64,
	message_id: i64,
	rule_id:    string,
	at:         i64,
	title:      string,
	body:       string,
}

notification_row_destroy :: proc(n: ^Notification_Row) {
	delete(n.rule_id)
	delete(n.title)
	delete(n.body)
	n^ = {}
}

notification_rows_destroy :: proc(rows: ^[]Notification_Row) {
	for &row in rows^ do notification_row_destroy(&row)
	delete(rows^)
	rows^ = nil
}

store_add_notification :: proc(store: ^Store, account_id, message_id: i64, rule_id, title, body: string, at: i64) -> (id: i64, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		INSERT OR IGNORE INTO notifications(account_id, message_id, rule_id, at, title, body)
		VALUES (?, ?, ?, ?, ?, ?)`)
	if len(prep_err) > 0 do return 0, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, account_id)
	stmt_bind_i64(stmt, 2, message_id)
	stmt_bind_text(stmt, 3, rule_id)
	stmt_bind_i64(stmt, 4, at)
	stmt_bind_text(stmt, 5, title)
	stmt_bind_text(stmt, 6, body)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return 0, db_errmsg(store.db)
	if db_changes(store.db) == 0 do return 0, ""
	return db_last_insert_rowid(store.db), ""
}

store_list_unread_notifications :: proc(store: ^Store, limit: int = 20) -> (rows: []Notification_Row, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT id, account_id, COALESCE(message_id, 0), rule_id, at, title, body
		FROM notifications WHERE read = 0 ORDER BY at DESC LIMIT ?`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, i64(limit))
	out := make([dynamic]Notification_Row, 0, 8)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, db_errmsg(store.db)
		append(&out, Notification_Row{
			id = stmt_column_i64(stmt, 0),
			account_id = stmt_column_i64(stmt, 1),
			message_id = stmt_column_i64(stmt, 2),
			rule_id = stmt_column_text(stmt, 3),
			at = stmt_column_i64(stmt, 4),
			title = stmt_column_text(stmt, 5),
			body = stmt_column_text(stmt, 6),
		})
	}
	return out[:], ""
}

store_mark_notification_read :: proc(store: ^Store, id: i64) -> string {
	stmt, err := stmt_prepare(store.db, `UPDATE notifications SET read = 1 WHERE id = ?`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, id)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

Rule_Stats_Row :: struct {
	rule_id:            string,
	runs:               int,
	matches:            int,
	errors:             int,
	consecutive_errors: int,
	last_run_at:        i64,
	last_error:         string,
}

rule_stats_row_destroy :: proc(r: ^Rule_Stats_Row) {
	delete(r.rule_id)
	delete(r.last_error)
	r^ = {}
}

// store_rule_stat_record increments run/match/error counters and resets the
// consecutive-error streak on a clean run. Three consecutive errors disables
// the rule so a bad program cannot keep burning cycles.
store_rule_stat_record :: proc(store: ^Store, rule_id: string, matched: bool, run_error: string, at: i64) -> (row: Rule_Stats_Row, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		INSERT INTO rule_stats(rule_id, runs, matches, errors, consecutive_errors, last_run_at, last_error)
		VALUES (?, 1, ?, ?, ?, ?, ?)
		ON CONFLICT(rule_id) DO UPDATE SET
			runs = rule_stats.runs + 1,
			matches = rule_stats.matches + excluded.matches,
			errors = rule_stats.errors + excluded.errors,
			consecutive_errors = CASE WHEN excluded.last_error <> '' THEN rule_stats.consecutive_errors + 1 ELSE 0 END,
			last_run_at = excluded.last_run_at,
			last_error = excluded.last_error`)
	if len(prep_err) > 0 do return {}, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_text(stmt, 1, rule_id)
	stmt_bind_i64(stmt, 2, matched ? 1 : 0)
	stmt_bind_i64(stmt, 3, len(run_error) > 0 ? 1 : 0)
	stmt_bind_i64(stmt, 4, len(run_error) > 0 ? 1 : 0)
	stmt_bind_i64(stmt, 5, at)
	stmt_bind_text(stmt, 6, run_error)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return {}, db_errmsg(store.db)

	get, gerr := stmt_prepare(store.db, `
		SELECT rule_id, runs, matches, errors, consecutive_errors, COALESCE(last_run_at, 0), last_error
		FROM rule_stats WHERE rule_id = ?`)
	if len(gerr) > 0 do return {}, gerr
	defer stmt_finalize(&get)
	stmt_bind_text(get, 1, rule_id)
	if rc := stmt_step(get); rc != SQLITE_ROW do return {}, db_errmsg(store.db)
	row = Rule_Stats_Row{
		rule_id = stmt_column_text(get, 0),
		runs = int(stmt_column_i64(get, 1)),
		matches = int(stmt_column_i64(get, 2)),
		errors = int(stmt_column_i64(get, 3)),
		consecutive_errors = int(stmt_column_i64(get, 4)),
		last_run_at = stmt_column_i64(get, 5),
		last_error = stmt_column_text(get, 6),
	}
	if row.consecutive_errors >= 3 {
		disable, derr := stmt_prepare(store.db, `UPDATE rules SET enabled = 0, last_error = ?, updated_at = ? WHERE id = ?`)
		if len(derr) > 0 do return row, derr
		stmt_bind_text(disable, 1, "auto-disabled after 3 consecutive errors")
		stmt_bind_i64(disable, 2, at)
		stmt_bind_text(disable, 3, rule_id)
		rc := stmt_step(disable)
		stmt_finalize(&disable)
		if rc != SQLITE_DONE do return row, db_errmsg(store.db)
	}
	return row, ""
}

store_unread_notification_count :: proc(store: ^Store) -> (count: i64, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `SELECT COUNT(*) FROM notifications WHERE read = 0`)
	if len(prep_err) > 0 do return 0, prep_err
	defer stmt_finalize(&stmt)
	if rc := stmt_step(stmt); rc != SQLITE_ROW do return 0, db_errmsg(store.db)
	return stmt_column_i64(stmt, 0), ""
}

// store_get_rule_by_id returns the full rule plus current stats.
store_get_rule_by_id :: proc(store: ^Store, id: string) -> (row: Rule_Row, found: bool, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT r.id, r.name, r.engine, r.trigger, r.runtime, r.capabilities, r.enabled, r.sort_order,
		       r.authority, r.definition, r.source, r.version, r.author, r.test_summary, r.last_error,
		       r.created_at, r.updated_at,
		       COALESCE(s.runs, 0), COALESCE(s.matches, 0), COALESCE(s.errors, 0),
		       COALESCE(s.consecutive_errors, 0), COALESCE(s.last_run_at, 0), s.last_error
		FROM rules r LEFT JOIN rule_stats s ON s.rule_id = r.id
		WHERE r.id = ?`)
	if len(prep_err) > 0 do return {}, false, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_text(stmt, 1, id)
	rc := stmt_step(stmt)
	if rc == SQLITE_DONE do return {}, false, ""
	if rc != SQLITE_ROW do return {}, false, db_errmsg(store.db)
	return Rule_Row{
		id = stmt_column_text(stmt, 0),
		name = stmt_column_text(stmt, 1),
		engine = stmt_column_text(stmt, 2),
		trigger = stmt_column_text(stmt, 3),
		runtime = stmt_column_text(stmt, 4),
		capabilities = stmt_column_text(stmt, 5),
		enabled = stmt_column_i64(stmt, 6) != 0,
		sort_order = int(stmt_column_i64(stmt, 7)),
		authority = stmt_column_text(stmt, 8),
		definition = stmt_column_text(stmt, 9),
		source = stmt_column_text(stmt, 10),
		version = int(stmt_column_i64(stmt, 11)),
		author = stmt_column_text(stmt, 12),
		test_summary = stmt_column_text(stmt, 13),
		last_error = stmt_column_text(stmt, 14),
		created_at = stmt_column_i64(stmt, 15),
		updated_at = stmt_column_i64(stmt, 16),
		runs = int(stmt_column_i64(stmt, 17)),
		matches = int(stmt_column_i64(stmt, 18)),
		errors = int(stmt_column_i64(stmt, 19)),
		consecutive_errors = int(stmt_column_i64(stmt, 20)),
		last_run_at = stmt_column_i64(stmt, 21),
		last_run_error = stmt_column_text(stmt, 22),
	}, true, ""
}

store_snapshot_rule :: proc(store: ^Store, r: Rule_Row) -> string {
	stmt, err := stmt_prepare(store.db, `
		INSERT OR IGNORE INTO rule_versions
			(rule_id, version, name, engine, trigger, runtime, capabilities, enabled,
			 sort_order, authority, definition, source, author, test_summary, last_error,
			 created_at, updated_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_text(stmt, 1, r.id)
	stmt_bind_i64(stmt, 2, i64(r.version))
	stmt_bind_text(stmt, 3, r.name)
	stmt_bind_text(stmt, 4, r.engine)
	stmt_bind_text(stmt, 5, r.trigger)
	stmt_bind_text(stmt, 6, r.runtime)
	stmt_bind_text(stmt, 7, r.capabilities)
	stmt_bind_i64(stmt, 8, r.enabled ? 1 : 0)
	stmt_bind_i64(stmt, 9, i64(r.sort_order))
	stmt_bind_text(stmt, 10, r.authority)
	stmt_bind_text(stmt, 11, r.definition)
	stmt_bind_text(stmt, 12, r.source)
	stmt_bind_text(stmt, 13, r.author)
	stmt_bind_text(stmt, 14, r.test_summary)
	stmt_bind_text(stmt, 15, r.last_error)
	stmt_bind_i64(stmt, 16, r.created_at)
	stmt_bind_i64(stmt, 17, r.updated_at)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

Rule_Version_Row :: struct {
	id:           i64,
	rule_id:      string,
	version:      int,
	name:         string,
	engine:       string,
	trigger:      string,
	runtime:      string,
	capabilities: string,
	enabled:      bool,
	sort_order:   int,
	authority:    string,
	definition:   string,
	source:       string,
	author:       string,
	test_summary: string,
	last_error:   string,
	created_at:   i64,
	updated_at:   i64,
}

rule_version_row_destroy :: proc(r: ^Rule_Version_Row) {
	delete(r.rule_id)
	delete(r.name)
	delete(r.engine)
	delete(r.trigger)
	delete(r.runtime)
	delete(r.capabilities)
	delete(r.authority)
	delete(r.definition)
	delete(r.source)
	delete(r.author)
	delete(r.test_summary)
	delete(r.last_error)
	r^ = {}
}

rule_version_rows_destroy :: proc(rows: ^[]Rule_Version_Row) {
	for &r in rows^ do rule_version_row_destroy(&r)
	delete(rows^)
	rows^ = nil
}

store_list_rule_versions :: proc(store: ^Store, rule_id: string) -> (rows: []Rule_Version_Row, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT id, rule_id, version, name, engine, trigger, runtime, capabilities, enabled,
		       sort_order, authority, definition, source, author, test_summary, last_error,
		       created_at, updated_at
		FROM rule_versions WHERE rule_id = ? ORDER BY version DESC`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_text(stmt, 1, rule_id)
	out := make([dynamic]Rule_Version_Row, 0, 16)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, db_errmsg(store.db)
		append(&out, Rule_Version_Row{
			id = stmt_column_i64(stmt, 0),
			rule_id = stmt_column_text(stmt, 1),
			version = int(stmt_column_i64(stmt, 2)),
			name = stmt_column_text(stmt, 3),
			engine = stmt_column_text(stmt, 4),
			trigger = stmt_column_text(stmt, 5),
			runtime = stmt_column_text(stmt, 6),
			capabilities = stmt_column_text(stmt, 7),
			enabled = stmt_column_i64(stmt, 8) != 0,
			sort_order = int(stmt_column_i64(stmt, 9)),
			authority = stmt_column_text(stmt, 10),
			definition = stmt_column_text(stmt, 11),
			source = stmt_column_text(stmt, 12),
			author = stmt_column_text(stmt, 13),
			test_summary = stmt_column_text(stmt, 14),
			last_error = stmt_column_text(stmt, 15),
			created_at = stmt_column_i64(stmt, 16),
			updated_at = stmt_column_i64(stmt, 17),
		})
	}
	return out[:], ""
}

store_restore_rule_version :: proc(store: ^Store, rule_id: string, version: int) -> string {
	versions, err := store_list_rule_versions(store, rule_id)
	if len(err) > 0 do return err
	defer rule_version_rows_destroy(&versions)
	for v in versions {
		if v.version != version do continue
		row := Rule_Row{
			id = v.rule_id,
			name = v.name,
			engine = v.engine,
			trigger = v.trigger,
			runtime = v.runtime,
			capabilities = v.capabilities,
			enabled = v.enabled,
			sort_order = v.sort_order,
			authority = v.authority,
			definition = v.definition,
			source = v.source,
			author = v.author,
			test_summary = v.test_summary,
			last_error = v.last_error,
			created_at = v.created_at,
			updated_at = v.updated_at,
		}
		return store_upsert_rule(store, row)
	}
	return "rule version not found"
}

store_save_facts :: proc(store: ^Store, message_id: i64, facts_json: string, at: i64) -> string {
	stmt, err := stmt_prepare(store.db, `
		INSERT INTO decision_facts(message_id, facts_json, computed_at) VALUES (?, ?, ?)
		ON CONFLICT(message_id) DO UPDATE SET facts_json = excluded.facts_json, computed_at = excluded.computed_at`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, message_id)
	stmt_bind_text(stmt, 2, facts_json)
	stmt_bind_i64(stmt, 3, at)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

store_get_facts :: proc(store: ^Store, message_id: i64) -> (facts_json: string, found: bool, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `SELECT facts_json FROM decision_facts WHERE message_id = ?`)
	if len(prep_err) > 0 do return "", false, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, message_id)
	rc := stmt_step(stmt)
	if rc == SQLITE_DONE do return "", false, ""
	if rc != SQLITE_ROW do return "", false, db_errmsg(store.db)
	return stmt_column_text(stmt, 0), true, ""
}

// store_set_model_decision writes the full classifier result. User-locked and
// script-sourced decisions are preserved by the caller's merge check.
store_set_model_decision :: proc(
	store: ^Store,
	message_id: i64,
	priority, category: string,
	needs_action: bool,
	summary, reason, model: string,
	confidence: f32,
) -> string {
	stmt, err := stmt_prepare(store.db, `
		INSERT INTO decisions
			(message_id, priority, category, needs_action, summary, reason, confidence,
			 source, model, input_hash, decided_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, 'model', ?, ?, ?)
		ON CONFLICT(message_id) DO UPDATE SET
			priority = excluded.priority,
			category = excluded.category,
			needs_action = excluded.needs_action,
			summary = excluded.summary,
			reason = excluded.reason,
			confidence = excluded.confidence,
			source = 'model',
			model = excluded.model,
			input_hash = excluded.input_hash,
			decided_at = excluded.decided_at
		WHERE decisions.user_locked = 0 AND decisions.source <> 'script'`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, message_id)
	stmt_bind_text(stmt, 2, priority)
	stmt_bind_text(stmt, 3, category)
	stmt_bind_i64(stmt, 4, needs_action ? 1 : 0)
	stmt_bind_text(stmt, 5, summary)
	stmt_bind_text(stmt, 6, reason)
	stmt_bind_f64(stmt, 7, confidence)
	stmt_bind_text(stmt, 8, model)
	stmt_bind_text(stmt, 9, fmt.tprintf("msg:%d", message_id))
	stmt_bind_i64(stmt, 10, time_to_now())
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

store_decision_source :: proc(store: ^Store, message_id: i64) -> (source: string, found: bool, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `SELECT source FROM decisions WHERE message_id = ?`)
	if len(prep_err) > 0 do return "", false, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, message_id)
	rc := stmt_step(stmt)
	if rc == SQLITE_DONE do return "", false, ""
	if rc != SQLITE_ROW do return "", false, db_errmsg(store.db)
	return stmt_column_text(stmt, 0), true, ""
}

store_unclassified_inbox_ids :: proc(store: ^Store, account_id: i64, limit: int = 0) -> (ids: []i64, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT m.id FROM messages m
		LEFT JOIN decisions d ON d.message_id = m.id
		WHERE m.account_id = ? AND m.is_archived = 0 AND m.is_trashed = 0
		  AND d.message_id IS NULL
		ORDER BY m.received_at ASC, m.id ASC
		LIMIT ?`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, account_id)
	stmt_bind_i64(stmt, 2, limit > 0 ? i64(limit) : i64(-1))
	out := make([dynamic]i64, 0, 16)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, db_errmsg(store.db)
		append(&out, stmt_column_i64(stmt, 0))
	}
	return out[:], ""
}

Brief_Item :: struct {
	id:          i64,
	subject:     string,
	priority:    string,
	summary:     string,
	reason:      string,
	received_at: i64,
	needs_action: bool,
}

brief_item_destroy :: proc(b: ^Brief_Item) {
	delete(b.subject)
	delete(b.priority)
	delete(b.summary)
	delete(b.reason)
	b^ = {}
}

brief_items_destroy :: proc(items: ^[]Brief_Item) {
	for &b in items^ do brief_item_destroy(&b)
	delete(items^)
	items^ = nil
}

store_brief_items :: proc(store: ^Store, account_id: i64, day_start, day_end: i64) -> (items: []Brief_Item, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT m.id, m.subject, COALESCE(d.priority, ''), COALESCE(d.summary, ''), COALESCE(d.reason, ''),
		       m.received_at, COALESCE(d.needs_action, 0)
		FROM messages m LEFT JOIN decisions d ON d.message_id = m.id
		WHERE (? = 0 OR m.account_id = ?) AND m.is_trashed = 0
		  AND (d.priority IS NULL OR d.priority <> 'noise')
		  AND m.received_at >= ? AND m.received_at < ?
		ORDER BY m.received_at ASC, m.id ASC`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, account_id)
	stmt_bind_i64(stmt, 2, account_id)
	stmt_bind_i64(stmt, 3, day_start)
	stmt_bind_i64(stmt, 4, day_end)
	out := make([dynamic]Brief_Item, 0, 16)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, db_errmsg(store.db)
		append(&out, Brief_Item{
			id = stmt_column_i64(stmt, 0),
			subject = stmt_column_text(stmt, 1),
			priority = stmt_column_text(stmt, 2),
			summary = stmt_column_text(stmt, 3),
			reason = stmt_column_text(stmt, 4),
			received_at = stmt_column_i64(stmt, 5),
			needs_action = stmt_column_i64(stmt, 6) != 0,
		})
	}
	return out[:], ""
}

store_get_brief :: proc(store: ^Store, local_date, scope: string) -> (body_md, model: string, found: bool, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `SELECT body_md, COALESCE(model, '') FROM briefs WHERE local_date = ? AND scope = ?`)
	if len(prep_err) > 0 do return "", "", false, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_text(stmt, 1, local_date)
	stmt_bind_text(stmt, 2, scope)
	rc := stmt_step(stmt)
	if rc == SQLITE_DONE do return "", "", false, ""
	if rc != SQLITE_ROW do return "", "", false, db_errmsg(store.db)
	return stmt_column_text(stmt, 0), stmt_column_text(stmt, 1), true, ""
}

store_save_brief :: proc(store: ^Store, local_date, scope, body_md, model, input_hash: string) -> string {
	stmt, err := stmt_prepare(store.db, `
		INSERT INTO briefs(local_date, scope, body_md, model, input_hash, generated_at)
		VALUES (?, ?, ?, ?, ?, ?)
		ON CONFLICT(local_date, scope) DO UPDATE SET
			body_md = excluded.body_md, model = excluded.model,
			input_hash = excluded.input_hash, generated_at = excluded.generated_at`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_text(stmt, 1, local_date)
	stmt_bind_text(stmt, 2, scope)
	stmt_bind_text(stmt, 3, body_md)
	stmt_bind_text(stmt, 4, model)
	stmt_bind_text(stmt, 5, input_hash)
	stmt_bind_i64(stmt, 6, time_to_now())
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

store_set_user_priority :: proc(store: ^Store, message_id: i64, priority, reason: string) -> string {
	stmt, err := stmt_prepare(store.db, `
		INSERT INTO decisions(message_id, priority, source, reason, input_hash, decided_at, user_locked)
		VALUES (?, ?, 'user', ?, ?, ?, 1)
		ON CONFLICT(message_id) DO UPDATE SET
			priority = excluded.priority,
			source = 'user',
			reason = excluded.reason,
			decided_at = excluded.decided_at,
			user_locked = 1`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, message_id)
	stmt_bind_text(stmt, 2, priority)
	stmt_bind_text(stmt, 3, reason)
	stmt_bind_text(stmt, 4, fmt.tprintf("msg:%d", message_id))
	stmt_bind_i64(stmt, 5, time_to_now())
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

store_list_model_rules :: proc(store: ^Store) -> (rules: []Rule_Row, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT id, name, engine, trigger, runtime, capabilities, enabled, sort_order,
		       authority, definition, source, version, author, test_summary, last_error,
		       created_at, updated_at, 0, 0, 0, 0, 0, ''
		FROM rules WHERE engine = 'model' AND enabled = 1 ORDER BY sort_order, id`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	out := make([dynamic]Rule_Row, 0, 8)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, db_errmsg(store.db)
		append(&out, Rule_Row{
			id = stmt_column_text(stmt, 0),
			name = stmt_column_text(stmt, 1),
			engine = stmt_column_text(stmt, 2),
			trigger = stmt_column_text(stmt, 3),
			runtime = stmt_column_text(stmt, 4),
			capabilities = stmt_column_text(stmt, 5),
			enabled = stmt_column_i64(stmt, 6) != 0,
			sort_order = int(stmt_column_i64(stmt, 7)),
			authority = stmt_column_text(stmt, 8),
			definition = stmt_column_text(stmt, 9),
			source = stmt_column_text(stmt, 10),
			version = int(stmt_column_i64(stmt, 11)),
			author = stmt_column_text(stmt, 12),
			test_summary = stmt_column_text(stmt, 13),
			last_error = stmt_column_text(stmt, 14),
			created_at = stmt_column_i64(stmt, 15),
			updated_at = stmt_column_i64(stmt, 16),
			last_run_error = stmt_column_text(stmt, 22),
		})
	}
	return out[:], ""
}

store_record_model_usage :: proc(store: ^Store, purpose, model: string, input_tokens, output_tokens: int, at: i64) -> string {
	stmt, err := stmt_prepare(store.db, `
		INSERT INTO model_usage(at, purpose, model, input_tokens, output_tokens)
		VALUES (?, ?, ?, ?, ?)`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, at)
	stmt_bind_text(stmt, 2, purpose)
	stmt_bind_text(stmt, 3, model)
	stmt_bind_i64(stmt, 4, i64(input_tokens))
	stmt_bind_i64(stmt, 5, i64(output_tokens))
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

store_model_tokens_since :: proc(store: ^Store, since: i64) -> (tokens: i64, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT COALESCE(SUM(input_tokens + output_tokens), 0) FROM model_usage WHERE at >= ?`)
	if len(prep_err) > 0 do return 0, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, since)
	if rc := stmt_step(stmt); rc != SQLITE_ROW do return 0, db_errmsg(store.db)
	return stmt_column_i64(stmt, 0), ""
}

Agent_Session_Row :: struct {
	id:         i64,
	title:      string,
	model:      string,
	created_at: i64,
	updated_at: i64,
}

agent_session_row_destroy :: proc(r: ^Agent_Session_Row) {
	delete(r.title)
	delete(r.model)
	r^ = {}
}

agent_session_rows_destroy :: proc(rows: ^[]Agent_Session_Row) {
	for &r in rows^ do agent_session_row_destroy(&r)
	delete(rows^)
	rows^ = nil
}

store_create_agent_session :: proc(store: ^Store, title, model: string) -> (id: i64, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `INSERT INTO agent_sessions(title, model, created_at, updated_at) VALUES (?, ?, ?, ?)`)
	if len(prep_err) > 0 do return 0, prep_err
	defer stmt_finalize(&stmt)
	now := time_to_now()
	stmt_bind_text(stmt, 1, title)
	stmt_bind_text(stmt, 2, model)
	stmt_bind_i64(stmt, 3, now)
	stmt_bind_i64(stmt, 4, now)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return 0, db_errmsg(store.db)
	return db_last_insert_rowid(store.db), ""
}

store_list_agent_sessions :: proc(store: ^Store, limit := 50) -> (rows: []Agent_Session_Row, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT id, COALESCE(title, ''), COALESCE(model, ''), created_at, updated_at
		FROM agent_sessions ORDER BY updated_at DESC, id DESC LIMIT ?`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, i64(limit))
	out := make([dynamic]Agent_Session_Row, 0, 8)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, db_errmsg(store.db)
		append(&out, Agent_Session_Row{
			id = stmt_column_i64(stmt, 0),
			title = stmt_column_text(stmt, 1),
			model = stmt_column_text(stmt, 2),
			created_at = stmt_column_i64(stmt, 3),
			updated_at = stmt_column_i64(stmt, 4),
		})
	}
	return out[:], ""
}

store_rename_agent_session :: proc(store: ^Store, id: i64, title: string) -> string {
	stmt, err := stmt_prepare(store.db, `UPDATE agent_sessions SET title = ?, updated_at = ? WHERE id = ?`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_text(stmt, 1, title)
	stmt_bind_i64(stmt, 2, time_to_now())
	stmt_bind_i64(stmt, 3, id)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

store_agent_events_for_session :: proc(store: ^Store, session_id: i64) -> (rows: []Agent_Event_Row, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT id, at, kind, trigger, rule_id, run_id, tool, result_json, undo_token, source, host_calls_json, args_json
		FROM agent_events WHERE session_id = ? ORDER BY id`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, session_id)
	out := make([dynamic]Agent_Event_Row, 0, 16)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, db_errmsg(store.db)
		append(&out, Agent_Event_Row{
			id = stmt_column_i64(stmt, 0),
			at = stmt_column_i64(stmt, 1),
			kind = stmt_column_text(stmt, 2),
			trigger = stmt_column_text(stmt, 3),
			rule_id = stmt_column_text(stmt, 4),
			run_id = stmt_column_text(stmt, 5),
			tool = stmt_column_text(stmt, 6),
			result_json = stmt_column_text(stmt, 7),
			undo_token = stmt_column_text(stmt, 8),
			source = stmt_column_text(stmt, 9),
			host_calls_json = stmt_column_text(stmt, 10),
			args_json = stmt_column_text(stmt, 11),
		})
	}
	return out[:], ""
}

Draft_Row :: struct {
	id:          i64,
	account_id:  i64,
	thread_id:   i64,
	subject:     string,
	body_text:   string,
	status:      string,
	created_by:  string,
	updated_at:  i64,
}

draft_row_destroy :: proc(d: ^Draft_Row) {
	delete(d.subject)
	delete(d.body_text)
	delete(d.status)
	delete(d.created_by)
	d^ = {}
}

store_get_draft :: proc(store: ^Store, id: i64) -> (row: Draft_Row, found: bool, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT id, account_id, COALESCE(thread_id, 0), COALESCE(subject, ''),
		       body_text, status, created_by, updated_at
		FROM drafts WHERE id = ?`)
	if len(prep_err) > 0 do return {}, false, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, id)
	rc := stmt_step(stmt)
	if rc == SQLITE_DONE do return {}, false, ""
	if rc != SQLITE_ROW do return {}, false, db_errmsg(store.db)
	return Draft_Row{
		id = stmt_column_i64(stmt, 0),
		account_id = stmt_column_i64(stmt, 1),
		thread_id = stmt_column_i64(stmt, 2),
		subject = stmt_column_text(stmt, 3),
		body_text = stmt_column_text(stmt, 4),
		status = stmt_column_text(stmt, 5),
		created_by = stmt_column_text(stmt, 6),
		updated_at = stmt_column_i64(stmt, 7),
	}, true, ""
}

store_update_draft :: proc(store: ^Store, id: i64, body_text: string) -> string {
	return store_update_draft_content(store, id, "", body_text)
}

store_update_draft_content :: proc(store: ^Store, id: i64, subject, body_text: string) -> string {
	stmt, err := stmt_prepare(store.db, `UPDATE drafts SET subject = CASE WHEN ? != '' THEN ? ELSE subject END, body_text = ?, updated_at = ? WHERE id = ?`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_text(stmt, 1, subject)
	stmt_bind_text(stmt, 2, subject)
	stmt_bind_text(stmt, 3, body_text)
	stmt_bind_i64(stmt, 4, time_to_now())
	stmt_bind_i64(stmt, 5, id)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

store_list_accounts :: proc(store: ^Store) -> (rows: []Account_Row, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT id, address, display_name, source, ssh_host, ssh_user,
		       inbox_path, archive_path, scan_new, scan_cur,
		       archive_max_bytes, archive_min_free_bytes
		FROM accounts ORDER BY id`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	out := make([dynamic]Account_Row, 0, 4)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, db_errmsg(store.db)
		append(&out, Account_Row{
			id = stmt_column_i64(stmt, 0),
			address = stmt_column_text(stmt, 1),
			display_name = stmt_column_text(stmt, 2),
			source = stmt_column_text(stmt, 3),
			ssh_host = stmt_column_text(stmt, 4),
			ssh_user = stmt_column_text(stmt, 5),
			inbox_path = stmt_column_text(stmt, 6),
			archive_path = stmt_column_text(stmt, 7),
			scan_new = stmt_column_i64(stmt, 8) != 0,
			scan_cur = stmt_column_i64(stmt, 9) != 0,
			archive_max_bytes = stmt_column_i64(stmt, 10),
			archive_min_free_bytes = stmt_column_i64(stmt, 11),
		})
	}
	return out[:], ""
}

account_rows_destroy :: proc(rows: []Account_Row) {
	for i in 0 ..< len(rows) do account_row_destroy(&rows[i])
	delete(rows)
}

// --- attachments -----------------------------------------------------------

Attachment_Input :: struct {
	message_id: i64,
	sha256:     string,
	filename:   string,
	mime:       string,
	size_bytes: int,
	is_inline:  bool,
	blob_path:  string,
	content_id: string,
}

Attachment_Row :: struct {
	id:         i64,
	message_id: i64,
	sha256:     string,
	filename:   string,
	mime:       string,
	size_bytes: int,
	is_inline:  bool,
	blob_path:  string,
	content_id: string,
}

attachment_row_destroy :: proc(row: ^Attachment_Row) {
	delete(row.sha256)
	delete(row.filename)
	delete(row.mime)
	delete(row.blob_path)
	delete(row.content_id)
	row^ = {}
}

attachment_rows_destroy :: proc(rows: ^[]Attachment_Row) {
	for &row in rows^ do attachment_row_destroy(&row)
	delete(rows^)
	rows^ = nil
}

store_insert_attachment :: proc(store: ^Store, input: Attachment_Input) -> (id: i64, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		INSERT INTO attachments
			(message_id, sha256, filename, mime, size_bytes, is_inline, blob_path)
		VALUES (?, ?, ?, ?, ?, ?, ?)`)
	if len(prep_err) > 0 do return 0, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, input.message_id)
	stmt_bind_text(stmt, 2, input.sha256)
	stmt_bind_text(stmt, 3, input.filename)
	stmt_bind_text(stmt, 4, input.mime)
	stmt_bind_i64(stmt, 5, i64(input.size_bytes))
	stmt_bind_i64(stmt, 6, input.is_inline ? 1 : 0)
	stmt_bind_text(stmt, 7, input.blob_path)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return 0, db_errmsg(store.db)
	id = db_last_insert_rowid(store.db)
	if len(input.content_id) > 0 {
		cid_stmt, cid_err := stmt_prepare(store.db, `INSERT OR REPLACE INTO attachment_content_ids (attachment_id, content_id) VALUES (?, ?)`)
		if len(cid_err) > 0 do return id, cid_err
		defer stmt_finalize(&cid_stmt)
		stmt_bind_i64(cid_stmt, 1, id)
		stmt_bind_text(cid_stmt, 2, input.content_id)
		if rc := stmt_step(cid_stmt); rc != SQLITE_DONE do return id, db_errmsg(store.db)
	}
	return id, ""
}

store_list_attachments :: proc(store: ^Store, message_id: i64) -> (rows: []Attachment_Row, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT a.id, a.message_id, a.sha256, a.filename, a.mime, a.size_bytes, a.is_inline, a.blob_path,
		       COALESCE(c.content_id, '')
		FROM attachments a LEFT JOIN attachment_content_ids c ON c.attachment_id = a.id
		WHERE a.message_id = ? ORDER BY a.id`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, message_id)
	out := make([dynamic]Attachment_Row, 0, 4)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW {
			for &row in out do attachment_row_destroy(&row)
			delete(out)
			return nil, db_errmsg(store.db)
		}
		append(&out, Attachment_Row{
			id = stmt_column_i64(stmt, 0),
			message_id = stmt_column_i64(stmt, 1),
			sha256 = stmt_column_text(stmt, 2),
			filename = stmt_column_text(stmt, 3),
			mime = stmt_column_text(stmt, 4),
			size_bytes = int(stmt_column_i64(stmt, 5)),
			is_inline = stmt_column_i64(stmt, 6) != 0,
			blob_path = stmt_column_text(stmt, 7),
			content_id = stmt_column_text(stmt, 8),
		})
	}
	return out[:], ""
}

// --- identities and outbox ------------------------------------------------

Identity_Row :: struct {
	id:           i64,
	account_id:   i64,
	address:      string,
	display_name: string,
}

identity_row_destroy :: proc(row: ^Identity_Row) {
	delete(row.address)
	delete(row.display_name)
	row^ = {}
}

identity_rows_destroy :: proc(rows: ^[]Identity_Row) {
	for &row in rows^ do identity_row_destroy(&row)
	delete(rows^)
	rows^ = nil
}

store_ensure_identity :: proc(store: ^Store, account_id: i64, address, display_name: string) -> (id: i64, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT id FROM identities WHERE account_id = ? AND address = ? LIMIT 1`)
	if len(prep_err) > 0 do return 0, prep_err
	stmt_bind_i64(stmt, 1, account_id)
	stmt_bind_text(stmt, 2, address)
	rc := stmt_step(stmt)
	if rc == SQLITE_ROW {
		id = stmt_column_i64(stmt, 0)
		stmt_finalize(&stmt)
		update, uerr := stmt_prepare(store.db, `
			UPDATE identities SET
				display_name = CASE WHEN ? != '' THEN ? ELSE display_name END
			WHERE id = ?`)
		if len(uerr) > 0 do return id, uerr
		defer stmt_finalize(&update)
		stmt_bind_text(update, 1, display_name)
		stmt_bind_text(update, 2, display_name)
		stmt_bind_i64(update, 3, id)
		if rc := stmt_step(update); rc != SQLITE_DONE do return id, db_errmsg(store.db)
		return id, ""
	}
	stmt_finalize(&stmt)
	insert, ierr := stmt_prepare(store.db, `
		INSERT INTO identities (account_id, address, display_name)
		VALUES (?, ?, ?)`)
	if len(ierr) > 0 do return 0, ierr
	defer stmt_finalize(&insert)
	stmt_bind_i64(insert, 1, account_id)
	stmt_bind_text(insert, 2, address)
	stmt_bind_text(insert, 3, display_name)
	if rc := stmt_step(insert); rc != SQLITE_DONE do return 0, db_errmsg(store.db)
	return db_last_insert_rowid(store.db), ""
}

store_list_all_identities :: proc(store: ^Store) -> (rows: []Identity_Row, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT id, COALESCE(account_id, 0), address, display_name
		FROM identities ORDER BY account_id, id`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	out := make([dynamic]Identity_Row, 0, 8)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW {
			for &row in out do identity_row_destroy(&row)
			delete(out)
			return nil, db_errmsg(store.db)
		}
		append(&out, Identity_Row{
			id = stmt_column_i64(stmt, 0),
			account_id = stmt_column_i64(stmt, 1),
			address = stmt_column_text(stmt, 2),
			display_name = stmt_column_text(stmt, 3),
		})
	}
	return out[:], ""
}

store_list_identities :: proc(store: ^Store, account_id: i64) -> (rows: []Identity_Row, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT id, COALESCE(account_id, 0), address, display_name
		FROM identities WHERE account_id = ? OR account_id IS NULL ORDER BY id`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, account_id)
	out := make([dynamic]Identity_Row, 0, 4)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW {
			for &row in out do identity_row_destroy(&row)
			delete(out)
			return nil, db_errmsg(store.db)
		}
		append(&out, Identity_Row{
			id = stmt_column_i64(stmt, 0),
			account_id = stmt_column_i64(stmt, 1),
			address = stmt_column_text(stmt, 2),
			display_name = stmt_column_text(stmt, 3),
		})
	}
	return out[:], ""
}

Outbox_Input :: struct {
	identity_id:      i64,
	to_json:          string,
	cc_json:          string,
	bcc_json:         string,
	subject:          string,
	body_text:        string,
	body_html:        string,
	in_reply_to:      string,
	references:       string,
	message_id:       string,
	attachments_json: string,
}

Outbox_Row :: struct {
	id:               i64,
	identity_id:      i64,
	identity_address: string,
	identity_name:    string,
	to_json:          string,
	cc_json:          string,
	bcc_json:         string,
	subject:          string,
	body_text:        string,
	body_html:        string,
	in_reply_to:      string,
	references:       string,
	message_id:       string,
	attachments_json: string,
	status:           string,
	attempts:         int,
	last_error:       string,
	provider_id:      string,
	created_at:       i64,
	sent_at:          i64,
}

outbox_row_destroy :: proc(row: ^Outbox_Row) {
	delete(row.identity_address)
	delete(row.identity_name)
	delete(row.to_json)
	delete(row.cc_json)
	delete(row.bcc_json)
	delete(row.subject)
	delete(row.body_text)
	delete(row.body_html)
	delete(row.in_reply_to)
	delete(row.references)
	delete(row.message_id)
	delete(row.attachments_json)
	delete(row.status)
	delete(row.last_error)
	delete(row.provider_id)
	row^ = {}
}

outbox_rows_destroy :: proc(rows: ^[]Outbox_Row) {
	for &row in rows^ do outbox_row_destroy(&row)
	delete(rows^)
	rows^ = nil
}

store_enqueue_outbox :: proc(store: ^Store, input: Outbox_Input) -> (id: i64, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		INSERT INTO outbox
			(identity_id, to_json, cc_json, bcc_json, subject, body_text, body_html,
			 in_reply_to, references_, message_id, attachments_json, status, attempts,
			 last_error, provider_id, created_at, sent_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'queued', 0, '', '', ?, 0)`)
	if len(prep_err) > 0 do return 0, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, input.identity_id)
	stmt_bind_text(stmt, 2, input.to_json)
	stmt_bind_text(stmt, 3, input.cc_json)
	stmt_bind_text(stmt, 4, input.bcc_json)
	stmt_bind_text(stmt, 5, input.subject)
	stmt_bind_text(stmt, 6, input.body_text)
	stmt_bind_text(stmt, 7, input.body_html)
	stmt_bind_text(stmt, 8, input.in_reply_to)
	stmt_bind_text(stmt, 9, input.references)
	stmt_bind_text(stmt, 10, input.message_id)
	stmt_bind_text(stmt, 11, input.attachments_json)
	stmt_bind_i64(stmt, 12, time_to_now())
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return 0, db_errmsg(store.db)
	return db_last_insert_rowid(store.db), ""
}

outbox_scan :: proc(stmt: Stmt, store: ^Store) -> (row: Outbox_Row, ok: bool, err: string) {
	rc := stmt_step(stmt)
	if rc == SQLITE_DONE do return {}, false, ""
	if rc != SQLITE_ROW do return {}, false, db_errmsg(store.db)
	return Outbox_Row{
		id = stmt_column_i64(stmt, 0),
		identity_id = stmt_column_i64(stmt, 1),
		identity_address = stmt_column_text(stmt, 2),
		identity_name = stmt_column_text(stmt, 3),
		to_json = stmt_column_text(stmt, 4),
		cc_json = stmt_column_text(stmt, 5),
		bcc_json = stmt_column_text(stmt, 6),
		subject = stmt_column_text(stmt, 7),
		body_text = stmt_column_text(stmt, 8),
		body_html = stmt_column_text(stmt, 9),
		in_reply_to = stmt_column_text(stmt, 10),
		references = stmt_column_text(stmt, 11),
		message_id = stmt_column_text(stmt, 12),
		attachments_json = stmt_column_text(stmt, 13),
		status = stmt_column_text(stmt, 14),
		attempts = int(stmt_column_i64(stmt, 15)),
		last_error = stmt_column_text(stmt, 16),
		provider_id = stmt_column_text(stmt, 17),
		created_at = stmt_column_i64(stmt, 18),
		sent_at = stmt_column_i64(stmt, 19),
	}, true, ""
}

OUTBOX_SELECT :: `
	SELECT o.id, o.identity_id, COALESCE(i.address, ''), COALESCE(i.display_name, ''),
	       o.to_json, o.cc_json, o.bcc_json,
	       o.subject, o.body_text, COALESCE(o.body_html, ''), COALESCE(o.in_reply_to, ''),
	       COALESCE(o.references_, ''), o.message_id, COALESCE(o.attachments_json, ''),
	       o.status, o.attempts, COALESCE(o.last_error, ''), COALESCE(o.provider_id, ''),
	       o.created_at, COALESCE(o.sent_at, 0)
	FROM outbox o LEFT JOIN identities i ON i.id = o.identity_id
`

store_get_outbox :: proc(store: ^Store, id: i64) -> (row: Outbox_Row, found: bool, err: string) {
	stmt, prep_err := stmt_prepare(store.db, OUTBOX_SELECT + ` WHERE o.id = ?`)
	if len(prep_err) > 0 do return {}, false, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, id)
	return outbox_scan(stmt, store)
}

store_list_outbox :: proc(store: ^Store, limit: int = 50) -> (rows: []Outbox_Row, err: string) {
	stmt, prep_err := stmt_prepare(store.db, OUTBOX_SELECT + ` ORDER BY o.created_at DESC, o.id DESC LIMIT ?`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, i64(limit))
	out := make([dynamic]Outbox_Row, 0, 16)
	for {
		row, ok, serr := outbox_scan(stmt, store)
		if len(serr) > 0 {
			for &row in out do outbox_row_destroy(&row)
			delete(out)
			return nil, serr
		}
		if !ok do break
		append(&out, row)
	}
	return out[:], ""
}

store_set_outbox_state :: proc(store: ^Store, id: i64, status, last_error, provider_id: string, attempts: int, sent_at: i64) -> string {
	stmt, err := stmt_prepare(store.db, `
		UPDATE outbox SET status = ?, last_error = ?, provider_id = ?, attempts = ?, sent_at = ?
		WHERE id = ?`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_text(stmt, 1, status)
	stmt_bind_text(stmt, 2, last_error)
	stmt_bind_text(stmt, 3, provider_id)
	stmt_bind_i64(stmt, 4, i64(attempts))
	stmt_bind_i64(stmt, 5, sent_at)
	stmt_bind_i64(stmt, 6, id)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

store_list_drafts :: proc(store: ^Store, limit: int = 100) -> (rows: []Draft_Row, err: string) {
	stmt, prep_err := stmt_prepare(store.db, `
		SELECT id, account_id, COALESCE(thread_id, 0), COALESCE(subject, ''),
		       body_text, status, created_by, updated_at
		FROM drafts WHERE status = 'draft'
		ORDER BY updated_at DESC, id DESC LIMIT ?`)
	if len(prep_err) > 0 do return nil, prep_err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, i64(limit))
	out := make([dynamic]Draft_Row, 0, 16)
	for {
		rc := stmt_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW {
			for &row in out do draft_row_destroy(&row)
			delete(out)
			return nil, db_errmsg(store.db)
		}
		append(&out, Draft_Row{
			id = stmt_column_i64(stmt, 0),
			account_id = stmt_column_i64(stmt, 1),
			thread_id = stmt_column_i64(stmt, 2),
			subject = stmt_column_text(stmt, 3),
			body_text = stmt_column_text(stmt, 4),
			status = stmt_column_text(stmt, 5),
			created_by = stmt_column_text(stmt, 6),
			updated_at = stmt_column_i64(stmt, 7),
		})
	}
	return out[:], ""
}

store_set_draft_status :: proc(store: ^Store, id: i64, status: string) -> string {
	stmt, err := stmt_prepare(store.db, `UPDATE drafts SET status = ?, updated_at = ? WHERE id = ?`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_text(stmt, 1, status)
	stmt_bind_i64(stmt, 2, time_to_now())
	stmt_bind_i64(stmt, 3, id)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

store_delete_draft :: proc(store: ^Store, id: i64) -> string {
	stmt, err := stmt_prepare(store.db, `DELETE FROM drafts WHERE id = ?`)
	if len(err) > 0 do return err
	defer stmt_finalize(&stmt)
	stmt_bind_i64(stmt, 1, id)
	if rc := stmt_step(stmt); rc != SQLITE_DONE do return db_errmsg(store.db)
	return ""
}

draft_rows_destroy :: proc(rows: ^[]Draft_Row) {
	for &row in rows^ do draft_row_destroy(&row)
	delete(rows^)
	rows^ = nil
}
