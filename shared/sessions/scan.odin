// Shared JSONL session discovery for both frontends. MiMail wants newest-first
// by modification time; MiAgent follows the CLI's natural session-N order.
package sessions

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

SESSION_EXT :: ".jsonl"

Scan_Order :: enum {
	Path_Numeric,
	Mtime_Newest,
}

Session_File :: struct {
	path:  string,
	name:  string,
	mtime: i64,
}

files_destroy :: proc(files: ^[]Session_File) {
	for &f in files^ {
		delete(f.path)
		delete(f.name)
	}
	delete(files^)
	files^ = nil
}

scan_jsonl :: proc(dir: string, order: Scan_Order) -> (files: []Session_File, err: string) {
	entries, derr := os.read_all_directory_by_path(dir, context.allocator)
	if derr != nil {
		if !os.exists(dir) do return nil, ""
		return nil, fmt.aprintf("reading %s: %v", dir, derr)
	}
	defer os.file_info_slice_delete(entries, context.allocator)

	out := make([dynamic]Session_File, 0, 8)
	for entry in entries {
		if entry.type != .Regular || !strings.has_suffix(entry.name, SESSION_EXT) do continue
		append(&out, Session_File{
			path = strings.clone(entry.fullpath),
			name = strings.clone(entry.name[:len(entry.name) - len(SESSION_EXT)]),
			mtime = time.to_unix_nanoseconds(entry.modification_time),
		})
	}
	for i in 1 ..< len(out) {
		j := i
		for j > 0 && file_less(out[j], out[j - 1], order) {
			out[j], out[j - 1] = out[j - 1], out[j]
			j -= 1
		}
	}
	return out[:], ""
}

file_less :: proc(a, b: Session_File, order: Scan_Order) -> bool {
	switch order {
	case .Mtime_Newest:
		return a.mtime > b.mtime
	case .Path_Numeric:
		return path_less(a.path, b.path)
	}
	return false
}

is_digit :: proc(b: u8) -> bool {
	return b >= '0' && b <= '9'
}

// path_less compares paths with embedded decimal runs numerically, so
// session-2.jsonl sorts before session-10.jsonl.
path_less :: proc(a, b: string) -> bool {
	an := os.base(a)
	bn := os.base(b)
	i, j := 0, 0
	for i < len(an) && j < len(bn) {
		ca, cb := an[i], bn[j]
		if is_digit(ca) && is_digit(cb) {
			ai, bj := i, j
			for ai < len(an) && is_digit(an[ai]) do ai += 1
			for bj < len(bn) && is_digit(bn[bj]) do bj += 1
			as, bs := i, j
			for as < ai && an[as] == '0' do as += 1
			for bs < bj && bn[bs] == '0' do bs += 1
			al, bl := ai - as, bj - bs
			if al != bl do return al < bl
			for k in 0 ..< al {
				if an[as + k] != bn[bs + k] do return an[as + k] < bn[bs + k]
			}
			i, j = ai, bj
			continue
		}
		if ca != cb do return ca < cb
		i += 1
		j += 1
	}
	return len(an) < len(bn)
}
