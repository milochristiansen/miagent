// Minimal SQLite C shim for MiMail. Odin has no standard SQLite binding, so
// this mirrors the project's existing http.c/archive.c pattern: keep the ABI
// small, copy result text on the Odin side, and let Odin own all SQL strings.
#include <sqlite3.h>
#include <stddef.h>
#include <string.h>

typedef sqlite3 mm_db;
typedef sqlite3_stmt mm_stmt;

static char *mm_strdup(const char *s) {
  if (s == NULL) {
    return NULL;
  }
  return sqlite3_mprintf("%s", s);
}

mm_db *mm_open(const char *path, char **errmsg) {
  sqlite3 *db = NULL;
  if (errmsg != NULL) {
    *errmsg = NULL;
  }
  int rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, NULL);
  if (rc != SQLITE_OK) {
    if (errmsg != NULL) {
      *errmsg = mm_strdup(db != NULL ? sqlite3_errmsg(db) : sqlite3_errstr(rc));
    }
    if (db != NULL) {
      sqlite3_close(db);
    }
    return NULL;
  }
  return db;
}

void mm_close(mm_db *db) {
  if (db != NULL) {
    sqlite3_close(db);
  }
}

int mm_exec(mm_db *db, const char *sql, char **errmsg) {
  if (errmsg != NULL) {
    *errmsg = NULL;
  }
  char *message = NULL;
  int rc = sqlite3_exec(db, sql, NULL, NULL, &message);
  if (rc != SQLITE_OK && errmsg != NULL) {
    *errmsg = message != NULL ? message : mm_strdup(sqlite3_errmsg(db));
  } else if (message != NULL) {
    sqlite3_free(message);
  }
  return rc;
}

const char *mm_errmsg(mm_db *db) {
  return db != NULL ? sqlite3_errmsg(db) : "sqlite: no database";
}

int mm_prepare(mm_db *db, const char *sql, mm_stmt **stmt, char **errmsg) {
  if (errmsg != NULL) {
    *errmsg = NULL;
  }
  int rc = sqlite3_prepare_v2(db, sql, -1, stmt, NULL);
  if (rc != SQLITE_OK && errmsg != NULL) {
    *errmsg = mm_strdup(sqlite3_errmsg(db));
  }
  return rc;
}

int mm_finalize(mm_stmt *stmt) {
  return stmt != NULL ? sqlite3_finalize(stmt) : SQLITE_OK;
}

void mm_stmt_reset(mm_stmt *stmt) {
  if (stmt != NULL) {
    sqlite3_reset(stmt);
    sqlite3_clear_bindings(stmt);
  }
}

int mm_bind_text(mm_stmt *stmt, int index, const char *text, int len) {
  return sqlite3_bind_text(stmt, index, text, len, SQLITE_TRANSIENT);
}

int mm_bind_i64(mm_stmt *stmt, int index, long long value) {
  return sqlite3_bind_int64(stmt, index, (sqlite3_int64)value);
}

int mm_bind_null(mm_stmt *stmt, int index) {
  return sqlite3_bind_null(stmt, index);
}

int mm_bind_double(mm_stmt *stmt, int index, double value) {
  return sqlite3_bind_double(stmt, index, value);
}

int mm_step(mm_stmt *stmt) {
  return sqlite3_step(stmt);
}

const char *mm_column_text(mm_stmt *stmt, int column) {
  return (const char *)sqlite3_column_text(stmt, column);
}

long long mm_column_i64(mm_stmt *stmt, int column) {
  return (long long)sqlite3_column_int64(stmt, column);
}

int mm_column_is_null(mm_stmt *stmt, int column) {
  return sqlite3_column_type(stmt, column) == SQLITE_NULL;
}

int mm_changes(mm_db *db) {
  return sqlite3_changes(db);
}

long long mm_last_insert_rowid(mm_db *db) {
  return (long long)sqlite3_last_insert_rowid(db);
}

void mm_free(void *p) {
  sqlite3_free(p);
}
