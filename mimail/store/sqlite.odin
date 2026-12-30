// Odin bindings for mimail/sqlite.c. SQLite result strings are copied before
// the statement is stepped/finalized; callers never hold a C pointer.
package store

import "core:strings"

foreign import mimail "../../build/libmimail.a"

Db :: struct {
	ptr: rawptr,
}

Stmt :: struct {
	ptr: rawptr,
}

SQLITE_OK   :: 0
SQLITE_ROW  :: 100
SQLITE_DONE :: 101

foreign mimail {
	mm_open :: proc(path: cstring, errmsg: ^cstring) -> rawptr ---
	mm_close :: proc(db: rawptr) ---
	mm_exec :: proc(db: rawptr, sql: cstring, errmsg: ^cstring) -> i32 ---
	mm_errmsg :: proc(db: rawptr) -> cstring ---
	mm_prepare :: proc(db: rawptr, sql: cstring, stmt: ^rawptr, errmsg: ^cstring) -> i32 ---
	mm_finalize :: proc(stmt: rawptr) -> i32 ---
	mm_stmt_reset :: proc(stmt: rawptr) ---
	mm_bind_text :: proc(stmt: rawptr, index: i32, text: cstring, len: i32) -> i32 ---
	mm_bind_i64 :: proc(stmt: rawptr, index: i32, value: i64) -> i32 ---
	mm_bind_null :: proc(stmt: rawptr, index: i32) -> i32 ---
	mm_bind_double :: proc(stmt: rawptr, index: i32, value: f64) -> i32 ---
	mm_step :: proc(stmt: rawptr) -> i32 ---
	mm_column_text :: proc(stmt: rawptr, column: i32) -> cstring ---
	mm_column_i64 :: proc(stmt: rawptr, column: i32) -> i64 ---
	mm_column_is_null :: proc(stmt: rawptr, column: i32) -> i32 ---
	mm_changes :: proc(db: rawptr) -> i32 ---
	mm_last_insert_rowid :: proc(db: rawptr) -> i64 ---
	mm_free :: proc(p: rawptr) ---
}

take_error :: proc(err: cstring) -> string {
	if err == nil do return ""
	s := strings.clone(string(err))
	mm_free(rawptr(err))
	return s
}

db_open :: proc(path: string) -> (db: Db, err: string) {
	cpath, cerr := strings.clone_to_cstring(path, context.temp_allocator)
	if cerr != nil do return {}, strings.clone("sqlite: could not encode path")
	c_err: cstring
	db.ptr = mm_open(cpath, &c_err)
	if db.ptr == nil {
		return {}, take_error(c_err)
	}
	return db, take_error(c_err)
}

db_close :: proc(db: ^Db) {
	if db.ptr != nil {
		mm_close(db.ptr)
		db.ptr = nil
	}
}

db_exec :: proc(db: Db, sql: string) -> string {
	csql, err := strings.clone_to_cstring(sql, context.temp_allocator)
	if err != nil do return strings.clone("sqlite: could not encode SQL")
	c_err: cstring
	rc := mm_exec(db.ptr, csql, &c_err)
	message := take_error(c_err)
	if rc != SQLITE_OK && len(message) == 0 {
		return strings.clone(string(mm_errmsg(db.ptr)))
	}
	return message
}

stmt_prepare :: proc(db: Db, sql: string) -> (stmt: Stmt, err: string) {
	csql, cerr := strings.clone_to_cstring(sql, context.temp_allocator)
	if cerr != nil do return {}, strings.clone("sqlite: could not encode SQL")
	c_err: cstring
	rc := mm_prepare(db.ptr, csql, &stmt.ptr, &c_err)
	if rc != SQLITE_OK {
		return {}, take_error(c_err)
	}
	return stmt, ""
}

stmt_finalize :: proc(stmt: ^Stmt) {
	if stmt.ptr != nil {
		mm_finalize(stmt.ptr)
		stmt.ptr = nil
	}
}

stmt_bind_text :: proc(stmt: Stmt, index: int, value: string) {
	cvalue, err := strings.clone_to_cstring(value, context.temp_allocator)
	if err != nil do return
	mm_bind_text(stmt.ptr, i32(index), cvalue, i32(len(value)))
}

stmt_bind_i64 :: proc(stmt: Stmt, index: int, value: i64) {
	mm_bind_i64(stmt.ptr, i32(index), value)
}

stmt_bind_null :: proc(stmt: Stmt, index: int) {
	mm_bind_null(stmt.ptr, i32(index))
}

stmt_bind_f64 :: proc(stmt: Stmt, index: int, value: f32) {
	mm_bind_double(stmt.ptr, i32(index), f64(value))
}

stmt_step :: proc(stmt: Stmt) -> i32 {
	return mm_step(stmt.ptr)
}

stmt_column_text :: proc(stmt: Stmt, column: int) -> string {
	if mm_column_is_null(stmt.ptr, i32(column)) != 0 do return ""
	text := mm_column_text(stmt.ptr, i32(column))
	if text == nil do return ""
	return strings.clone(string(text))
}

stmt_column_i64 :: proc(stmt: Stmt, column: int) -> i64 {
	return mm_column_i64(stmt.ptr, i32(column))
}

db_last_insert_rowid :: proc(db: Db) -> i64 {
	return mm_last_insert_rowid(db.ptr)
}

db_changes :: proc(db: Db) -> int {
	return int(mm_changes(db.ptr))
}

db_errmsg :: proc(db: Db) -> string {
	return strings.clone(string(mm_errmsg(db.ptr)))
}
