// MiMail's local schema. Raw mail and attachment blobs are authoritative;
// parsed rows, search indexes, and other derived state can be rebuilt from them.
package store

SCHEMA_VERSION :: 8

SCHEMA_V1 :: `
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS accounts (
  id                     INTEGER PRIMARY KEY,
  address                TEXT NOT NULL UNIQUE,
  display_name           TEXT NOT NULL,
  source                 TEXT NOT NULL DEFAULT 'local',
  ssh_host               TEXT,
  ssh_user               TEXT,
  inbox_path             TEXT NOT NULL,
  archive_path           TEXT NOT NULL,
  scan_new               INTEGER NOT NULL DEFAULT 1,
  scan_cur               INTEGER NOT NULL DEFAULT 1,
  archive_max_bytes      INTEGER NOT NULL,
  archive_min_free_bytes INTEGER NOT NULL,
  enabled                INTEGER NOT NULL DEFAULT 1
);

CREATE TABLE IF NOT EXISTS identities (
  id             INTEGER PRIMARY KEY,
  account_id     INTEGER REFERENCES accounts(id),
  address        TEXT NOT NULL,
  display_name   TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS threads (
  id              INTEGER PRIMARY KEY,
  account_id      INTEGER NOT NULL REFERENCES accounts(id),
  subject_norm    TEXT NOT NULL,
  last_message_at INTEGER NOT NULL,
  message_count   INTEGER NOT NULL DEFAULT 0,
  unread_count    INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS messages (
  id              INTEGER PRIMARY KEY,
  account_id      INTEGER NOT NULL REFERENCES accounts(id),
  thread_id       INTEGER REFERENCES threads(id),
  raw_sha256      TEXT NOT NULL,
  raw_path        TEXT NOT NULL,
  message_id      TEXT,
  in_reply_to     TEXT,
  references_     TEXT,
  subject         TEXT NOT NULL,
  from_json       TEXT NOT NULL,
  to_json         TEXT NOT NULL,
  cc_json         TEXT,
  received_at     INTEGER NOT NULL,
  snippet         TEXT,
  body_text       TEXT,
  body_html       TEXT,
  has_html        INTEGER NOT NULL DEFAULT 0,
  parse_error     TEXT,
  has_attachments INTEGER NOT NULL DEFAULT 0,
  is_read         INTEGER NOT NULL DEFAULT 0,
  is_archived     INTEGER NOT NULL DEFAULT 0,
  is_trashed      INTEGER NOT NULL DEFAULT 0,
  trashed_at      INTEGER,
  UNIQUE(account_id, raw_sha256)
);
CREATE INDEX IF NOT EXISTS messages_thread ON messages(thread_id, received_at);
CREATE INDEX IF NOT EXISTS messages_inbox ON messages(account_id, is_archived, is_trashed, received_at DESC);

CREATE TABLE IF NOT EXISTS sync_files (
  id            INTEGER PRIMARY KEY,
  account_id    INTEGER NOT NULL REFERENCES accounts(id),
  server_path   TEXT NOT NULL,
  filename      TEXT NOT NULL,
  size_bytes    INTEGER NOT NULL,
  mtime         INTEGER NOT NULL,
  sha256        TEXT NOT NULL,
  state         TEXT NOT NULL,
  message_id    INTEGER REFERENCES messages(id),
  first_seen_at INTEGER NOT NULL,
  archived_at   INTEGER,
  archived_path TEXT,
  UNIQUE(account_id, server_path)
);
CREATE INDEX IF NOT EXISTS sync_files_hash ON sync_files(account_id, sha256);

CREATE TABLE IF NOT EXISTS attachments (
  id         INTEGER PRIMARY KEY,
  message_id INTEGER NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
  sha256     TEXT NOT NULL,
  filename   TEXT NOT NULL,
  mime       TEXT NOT NULL,
  size_bytes INTEGER NOT NULL,
  is_inline  INTEGER NOT NULL DEFAULT 0,
  blob_path  TEXT
);

CREATE TABLE IF NOT EXISTS labels (id INTEGER PRIMARY KEY, name TEXT UNIQUE);
CREATE TABLE IF NOT EXISTS message_labels (
  message_id INTEGER NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
  label_id   INTEGER NOT NULL REFERENCES labels(id),
  PRIMARY KEY(message_id, label_id)
);

CREATE TABLE IF NOT EXISTS rules (
  id           TEXT PRIMARY KEY,
  name         TEXT NOT NULL,
  engine       TEXT NOT NULL,
  trigger      TEXT NOT NULL DEFAULT 'ingest',
  runtime      TEXT NOT NULL DEFAULT 'psychoscript',
  capabilities TEXT,
  enabled      INTEGER NOT NULL DEFAULT 1,
  sort_order   INTEGER NOT NULL,
  authority    TEXT NOT NULL,
  definition   TEXT,
  source       TEXT,
  version      INTEGER NOT NULL DEFAULT 1,
  author       TEXT NOT NULL,
  test_summary TEXT,
  last_error   TEXT,
  created_at   INTEGER NOT NULL,
  updated_at   INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS drafts (
  id          INTEGER PRIMARY KEY,
  account_id  INTEGER NOT NULL REFERENCES accounts(id),
  thread_id   INTEGER REFERENCES threads(id),
  subject     TEXT,
  body_text   TEXT NOT NULL,
  created_by  TEXT NOT NULL,
  status      TEXT NOT NULL,
  created_at  INTEGER NOT NULL,
  updated_at  INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS decisions (
  message_id     INTEGER PRIMARY KEY REFERENCES messages(id) ON DELETE CASCADE,
  priority       TEXT NOT NULL,
  category       TEXT,
  needs_action   INTEGER NOT NULL DEFAULT 0,
  summary        TEXT,
  reason         TEXT,
  confidence     REAL,
  source         TEXT NOT NULL,
  model          TEXT,
  input_hash     TEXT NOT NULL,
  decided_at     INTEGER NOT NULL,
  user_locked    INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS briefs (
  id           INTEGER PRIMARY KEY,
  local_date   TEXT NOT NULL,
  scope        TEXT NOT NULL,
  body_md      TEXT NOT NULL,
  model        TEXT,
  input_hash   TEXT NOT NULL,
  generated_at INTEGER NOT NULL,
  UNIQUE(local_date, scope)
);

CREATE TABLE IF NOT EXISTS outbox (
  id               INTEGER PRIMARY KEY,
  identity_id      INTEGER NOT NULL REFERENCES identities(id),
  to_json          TEXT NOT NULL,
  cc_json          TEXT,
  bcc_json         TEXT,
  subject          TEXT NOT NULL,
  body_text        TEXT NOT NULL,
  body_html        TEXT,
  in_reply_to      TEXT,
  references_      TEXT,
  message_id       TEXT NOT NULL,
  attachments_json TEXT,
  status           TEXT NOT NULL,
  attempts         INTEGER NOT NULL DEFAULT 0,
  last_error       TEXT,
  provider_id      TEXT,
  created_at       INTEGER NOT NULL,
  sent_at          INTEGER
);

CREATE TABLE IF NOT EXISTS agent_sessions (
  id INTEGER PRIMARY KEY,
  title TEXT,
  model TEXT,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS agent_events (
  id            INTEGER PRIMARY KEY,
  session_id    INTEGER REFERENCES agent_sessions(id),
  at            INTEGER NOT NULL,
  kind          TEXT NOT NULL,
  trigger       TEXT NOT NULL DEFAULT 'agent',
  rule_id       TEXT REFERENCES rules(id),
  run_id        TEXT,
  tool          TEXT,
  source        TEXT,
  args_json     TEXT,
  result_json   TEXT,
  host_calls_json TEXT,
  undo_token    TEXT,
  content_sha256 TEXT
);

CREATE TABLE IF NOT EXISTS sync_log (
  id          INTEGER PRIMARY KEY,
  account_id  INTEGER NOT NULL,
  started_at  INTEGER NOT NULL,
  finished_at INTEGER,
  listed      INTEGER DEFAULT 0,
  fetched     INTEGER DEFAULT 0,
  archived    INTEGER DEFAULT 0,
  pruned      INTEGER DEFAULT 0,
  error       TEXT
);

CREATE VIRTUAL TABLE IF NOT EXISTS message_fts USING fts5(
  subject, body_text, from_text, to_text,
  content='', tokenize='unicode61'
);

PRAGMA user_version = 1;
`

// V2 adds persisted in-app notifications for rule results with notify=true.
SCHEMA_V2 :: `
CREATE TABLE IF NOT EXISTS notifications (
  id         INTEGER PRIMARY KEY,
  account_id INTEGER NOT NULL,
  message_id INTEGER,
  rule_id    TEXT,
  at         INTEGER NOT NULL,
  title      TEXT NOT NULL,
  body       TEXT NOT NULL,
  read       INTEGER NOT NULL DEFAULT 0,
  UNIQUE(message_id, rule_id, title)
);
CREATE INDEX IF NOT EXISTS notifications_unread ON notifications(read, at DESC);

PRAGMA user_version = 2;
`

// V3 tracks per-rule run statistics and auto-disable state.
SCHEMA_V3 :: `
CREATE TABLE IF NOT EXISTS rule_stats (
  rule_id            TEXT PRIMARY KEY,
  runs               INTEGER NOT NULL DEFAULT 0,
  matches            INTEGER NOT NULL DEFAULT 0,
  errors             INTEGER NOT NULL DEFAULT 0,
  consecutive_errors INTEGER NOT NULL DEFAULT 0,
  last_run_at        INTEGER,
  last_error         TEXT
);
PRAGMA user_version = 3;
`

// V4 keeps an immutable snapshot of every rule version so the UI can inspect
// and restore earlier programs.
SCHEMA_V4 :: `
CREATE TABLE IF NOT EXISTS rule_versions (
  id            INTEGER PRIMARY KEY,
  rule_id       TEXT NOT NULL,
  version       INTEGER NOT NULL,
  name          TEXT NOT NULL,
  engine        TEXT NOT NULL,
  trigger       TEXT NOT NULL,
  runtime       TEXT NOT NULL,
  capabilities  TEXT,
  enabled       INTEGER NOT NULL,
  sort_order    INTEGER NOT NULL,
  authority     TEXT NOT NULL,
  definition    TEXT,
  source        TEXT,
  author        TEXT NOT NULL,
  test_summary  TEXT,
  last_error    TEXT,
  created_at    INTEGER NOT NULL,
  updated_at    INTEGER NOT NULL,
  UNIQUE(rule_id, version)
);
CREATE INDEX IF NOT EXISTS rule_versions_rule ON rule_versions(rule_id, version DESC);
PRAGMA user_version = 4;
`

// V5 stores deterministic triage facts alongside the model decision.
SCHEMA_V5 :: `
CREATE TABLE IF NOT EXISTS decision_facts (
  message_id  INTEGER PRIMARY KEY REFERENCES messages(id) ON DELETE CASCADE,
  facts_json  TEXT NOT NULL,
  computed_at INTEGER NOT NULL
);
PRAGMA user_version = 5;
`

// V6 records model token usage for daily budgets and observability.
SCHEMA_V6 :: `
CREATE TABLE IF NOT EXISTS model_usage (
  id            INTEGER PRIMARY KEY,
  at            INTEGER NOT NULL,
  purpose       TEXT NOT NULL,
  model         TEXT,
  input_tokens  INTEGER NOT NULL DEFAULT 0,
  output_tokens INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS model_usage_at ON model_usage(at);
PRAGMA user_version = 6;
`

// V7 stores the MIME Content-ID for inline attachments so HTML hand-off can
// rewrite cid: image references to data URIs.
SCHEMA_V7 :: `
CREATE TABLE IF NOT EXISTS attachment_content_ids (
  attachment_id INTEGER PRIMARY KEY REFERENCES attachments(id) ON DELETE CASCADE,
  content_id    TEXT NOT NULL
);
PRAGMA user_version = 7;
`

// The V8 step also adds a small key/value table for one-off maintenance
// markers, so work that already ran (the header-decoder repair) is not
// re-scanned on every open. It shares user_version 8 with the column drops
// below; both are guarded and safe on every open.
SCHEMA_V8_META :: `
CREATE TABLE IF NOT EXISTS meta (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
);
PRAGMA user_version = 8;
`

// V8 drops columns that were never read or written: they only cost storage
// and misled readers into thinking the feature existed. Dropping is
// conditional in store_open because SQLite has no DROP COLUMN IF EXISTS.
//   accounts:       last_sync_at, last_error, domain, color
//   identities:     smtp2go_key_id, signature_md
//   threads:        priority, category, needs_action, muted
//   messages:       server_path, archived_path, sent_at, size_bytes, is_starred
//   sync_files:     error
//   labels:         color
//   drafts:         in_reply_to, to_json, cc_json, body_html
//   decisions:      deadline_at, rule_ids, model_rules, prompt_version
//   agent_events:   confirmed_by
Dropped_Column :: struct {
	table:  string,
	column: string,
}

DROPPED_COLUMNS_V8 := [?]Dropped_Column{
	{"accounts", "last_sync_at"},
	{"accounts", "last_error"},
	{"accounts", "domain"},
	{"accounts", "color"},
	{"identities", "smtp2go_key_id"},
	{"identities", "signature_md"},
	{"threads", "priority"},
	{"threads", "category"},
	{"threads", "needs_action"},
	{"threads", "muted"},
	{"messages", "server_path"},
	{"messages", "archived_path"},
	{"messages", "sent_at"},
	{"messages", "size_bytes"},
	{"messages", "is_starred"},
	{"sync_files", "error"},
	{"labels", "color"},
	{"drafts", "in_reply_to"},
	{"drafts", "to_json"},
	{"drafts", "cc_json"},
	{"drafts", "body_html"},
	{"decisions", "deadline_at"},
	{"decisions", "rule_ids"},
	{"decisions", "model_rules"},
	{"decisions", "prompt_version"},
	{"agent_events", "confirmed_by"},
}
