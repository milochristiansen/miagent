// Repair of rows committed by an older header decoder.
//
// Raw mail is the source of truth and parsed rows are derived, but a committed
// message is not visited again by ingest: sync_files marks it archived and the
// inbox copy is gone. When the parser itself was wrong, the derivation has to
// be corrected in place from what the row still carries. An undecoded RFC 2047
// encoded-word is one such case: the raw header text survives in the row, so
// re-decoding it is enough — no fetch from the server archive is needed.
package ingest

import "core:encoding/json"
import "core:strings"
import mime "../mime"
import store "../store"

Repair_Stats :: struct {
	messages:      int,
	derived_texts: int,
	fts_rebuilt:   bool,
}

// REPAIR_ENCODED_HEADERS_KEY marks the header-decoder repair as done. The
// repair scans every message and derived-text row, so it runs once per
// database rather than on every open. Bumping the value re-runs it if a later
// decoder change ever needs another sweep.
REPAIR_ENCODED_HEADERS_KEY :: "repair.encoded_headers"
REPAIR_ENCODED_HEADERS_VERSION :: "1"

// repair_encoded_headers re-decodes stored header text that still holds RFC
// 2047 encoded-words, then rebuilds the full-text index so search covers the
// decoded text. It is idempotent: rows with nothing left to decode are skipped
// and the index is only rebuilt when something changed.
repair_encoded_headers :: proc(st: ^store.Store) -> (stats: Repair_Stats, err: string) {
	done, found, merr := store.store_meta_get(st, REPAIR_ENCODED_HEADERS_KEY)
	if len(merr) > 0 do return stats, merr
	defer delete(done)
	if found && done == REPAIR_ENCODED_HEADERS_VERSION do return stats, ""

	rows, lerr := store.store_list_encoded_messages(st)
	if len(lerr) > 0 do return stats, lerr
	defer store.encoded_messages_destroy(&rows)

	for row in rows {
		subject := mime.decode_header(row.subject)
		defer delete(subject)
		from_json := decode_party_json(row.from_json)
		defer delete(from_json)
		to_json := decode_party_json(row.to_json)
		defer delete(to_json)
		cc_json := decode_party_json(row.cc_json)
		defer delete(cc_json)

		if subject == row.subject && from_json == row.from_json &&
		   to_json == row.to_json && cc_json == row.cc_json {
			continue
		}
		if werr := store.store_rewrite_message_headers(st, store.Message_Header_Fix{
			id = row.id,
			account_id = row.account_id,
			thread_id = row.thread_id,
			subject = subject,
			from_json = from_json,
			to_json = to_json,
			cc_json = cc_json,
		}); len(werr) > 0 {
			return stats, werr
		}
		stats.messages += 1
	}

	// Text the store derived from a subject or filename echoes the same
	// encoded-word: the classifier's decision summary, a rule notification that
	// quotes the subject as its body, the daily brief, and attachment
	// filenames. Decoding the stored text in place is safe because the decoder
	// leaves non-encoded text alone.
	for column in store.DERIVED_TEXT_COLUMNS {
		texts, terr := store.store_list_encoded_text(st, column[0], column[1], column[2])
		if len(terr) > 0 do return stats, terr
		for item in texts {
			decoded := mime.decode_header(item.text)
			if decoded == item.text {
				delete(decoded)
				continue
			}
			if serr := store.store_set_encoded_text(st, column[0], column[1], column[2], item.key, decoded); len(serr) > 0 {
				delete(decoded)
				store.encoded_texts_destroy(&texts)
				return stats, serr
			}
			delete(decoded)
			stats.derived_texts += 1
		}
		store.encoded_texts_destroy(&texts)
	}

	if stats.messages > 0 {
		if rerr := rebuild_fts(st); len(rerr) > 0 do return stats, rerr
		stats.fts_rebuilt = true
	}

	// Record the sweep even when nothing matched: an empty inbox is still
	// clean, and the marker is what keeps later opens from rescanning.
	if serr := store.store_meta_set(st, REPAIR_ENCODED_HEADERS_KEY, REPAIR_ENCODED_HEADERS_VERSION); len(serr) > 0 {
		return stats, serr
	}
	return stats, ""
}

// decode_party_json decodes encoded-words inside a stored address list. The
// list is JSON (name/address per party), so each value is decoded and the list
// is re-marshalled rather than decoded as one header string.
decode_party_json :: proc(raw_json: string) -> string {
	if !strings.contains(raw_json, "=?") do return strings.clone(raw_json)
	value, perr := json.parse_string(raw_json)
	if perr != nil do return strings.clone(raw_json)
	defer json.destroy_value(value)
	arr, ok := value.(json.Array)
	if !ok do return strings.clone(raw_json)

	parties := make([dynamic]Address_Json, 0, len(arr))
	defer {
		for &party in parties {
			delete(party.name)
			delete(party.address)
		}
		delete(parties)
	}
	changed := false
	for item in arr {
		obj, obj_ok := item.(json.Object)
		if !obj_ok do continue
		name := json_string(obj, "name")
		address := json_string(obj, "address")
		if strings.contains(name, "=?") {
			decoded := mime.decode_header(name)
			delete(name)
			name = decoded
			changed = true
		}
		if strings.contains(address, "=?") {
			decoded := mime.decode_header(address)
			delete(address)
			address = decoded
			changed = true
		}
		append(&parties, Address_Json{name = name, address = address})
	}
	if !changed do return strings.clone(raw_json)

	data, merr := json.marshal(parties[:])
	if merr != nil do return strings.clone(raw_json)
	defer delete(data)
	return strings.clone(string(data))
}

json_string :: proc(obj: json.Object, key: string) -> string {
	if v, ok := obj[key].(json.String); ok do return strings.clone(string(v))
	return strings.clone("")
}

// rebuild_fts reindexes every message from the messages table. message_fts is
// contentless, so its rows cannot be updated in place; a wrong index can only
// be dropped and replayed.
rebuild_fts :: proc(st: ^store.Store) -> string {
	if rerr := store.store_fts_reset(st); len(rerr) > 0 do return rerr
	rows, lerr := store.store_list_fts_source(st)
	if len(lerr) > 0 do return lerr
	defer store.fts_source_rows_destroy(&rows)
	for row in rows {
		from_text := store.party_list_text(row.from_json)
		defer delete(from_text)
		to_text := store.party_list_text(row.to_json)
		defer delete(to_text)
		if ierr := store.store_index_message(st, row.id, store.Message_Input{
			subject = row.subject,
			body_text = row.body_text,
			from_text = from_text,
			to_text_ = to_text,
		}); len(ierr) > 0 {
			return ierr
		}
	}
	return ""
}
