// Mail source abstraction: local Maildir or the non-interactive SSH Maildir on
// the VPS. Ingest only sees list/fetch/archive/remove/prune, so the DB and rule
// path are identical for both.
package source

import "core:crypto/sha2"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strings"
import archive "../archive"
import maildir "../maildir"
import ssh "../ssh"

Kind :: enum {
	Local,
	SSH,
}

Message :: struct {
	path:     string,
	filename: string,
	folder:   string,
	size:     i64,
	mtime:    i64,
	sha256:   string,
}

messages_destroy :: proc(messages: ^[]Message) {
	for &m in messages^ {
		delete(m.path)
		delete(m.filename)
		delete(m.folder)
		delete(m.sha256)
	}
	delete(messages^)
	messages^ = nil
}

Source :: struct {
	kind:                    Kind,
	local_root:              string,
	local_archive_root:      string,
	local_archive_max:       i64,
	local_archive_min_free:  i64,
	local_archive:           archive.Archive,
	local_lock:              archive.Archive_Lock,
	local_archive_enabled:   bool,
	local_lock_active:       bool,
	remote:                  ssh.Client,
	remote_archive:          string,
	remote_archive_max:      i64,
	remote_archive_min_free: i64,
}

open_local :: proc(root, archive_root: string, max_bytes, min_free: i64) -> (s: Source, err: string) {
	s = Source{
		kind = .Local,
		local_root = strings.clone(root),
		local_archive_root = strings.clone(archive_root),
		local_archive_max = max_bytes,
		local_archive_min_free = min_free,
		local_archive_enabled = len(archive_root) > 0,
	}
	if s.local_archive_enabled {
		s.local_archive, err = archive.archive_init(archive_root, max_bytes, min_free)
		if len(err) > 0 {
			close(&s)
			return {}, err
		}
		s.local_lock, err = archive.archive_lock(s.local_archive)
		if len(err) > 0 {
			close(&s)
			return {}, err
		}
		s.local_lock_active = true
	}
	return s, ""
}

open_ssh :: proc(client: ssh.Client, inbox, archive_dir: string, max_bytes, min_free: i64) -> (Source, string) {
	if len(inbox) == 0 do return {}, strings.clone("ssh inbox path is empty")
	if len(archive_dir) == 0 do return {}, strings.clone("ssh archive path is empty")
	return Source{
		kind = .SSH,
		local_root = strings.clone(inbox),
		remote = client,
		remote_archive = strings.clone(archive_dir),
		remote_archive_max = max_bytes,
		remote_archive_min_free = min_free,
	}, ""
}

close :: proc(s: ^Source) {
	if s.local_lock_active {
		archive.archive_unlock(&s.local_lock)
		s.local_lock_active = false
	}
	if s.local_archive_enabled {
		archive.archive_destroy(&s.local_archive)
		s.local_archive_enabled = false
	}
	delete(s.local_root)
	delete(s.local_archive_root)
	ssh.destroy(&s.remote)
	delete(s.remote_archive)
	s^ = {}
}

list :: proc(s: ^Source, scan_new, scan_cur: bool) -> ([]Message, string) {
	switch s.kind {
	case .Local:
		raw, warnings := maildir.scan(s.local_root, scan_new, scan_cur)
		defer maildir.maildir_messages_destroy(&raw)
		out := make([]Message, len(raw))
		for m, i in raw {
			out[i] = Message{
				path = strings.clone(m.path),
				filename = strings.clone(m.filename),
				folder = strings.clone(m.folder),
				size = m.size,
				mtime = m.mtime,
				sha256 = strings.clone(m.sha256),
			}
		}
		return out, warnings
	case .SSH:
		raw, warnings := ssh.list(s.remote, s.local_root, scan_new, scan_cur)
		out := make([]Message, len(raw))
		for f, i in raw {
			out[i] = Message{
				path = strings.clone(f.path),
				filename = strings.clone(f.filename),
				folder = strings.clone(f.folder),
				size = f.size,
				mtime = f.mtime,
			}
		}
		ssh.files_destroy(&raw)
		return out, warnings
	}
	return nil, strings.clone("unknown mail source")
}

fetch :: proc(s: ^Source, m: Message) -> (data: []u8, err: string) {
	switch s.kind {
	case .Local:
		raw, rerr := os.read_entire_file(m.path, context.allocator)
		if rerr != nil do return nil, fmt.aprintf("reading %s: %v", m.path, rerr)
		return raw, ""
	case .SSH:
		return ssh.fetch(s.remote, m.path)
	}
	return nil, strings.clone("unknown mail source")
}

remove :: proc(s: ^Source, m: Message) -> string {
	switch s.kind {
	case .Local:
		if err := os.remove(m.path); err != nil do return fmt.aprintf("removing %s: %v", m.path, err)
		return ""
	case .SSH:
		return ssh.remove(s.remote, m.path)
	}
	return strings.clone("unknown mail source")
}

archive :: proc(s: ^Source, m: Message, sha256: string) -> (archived_path, err: string) {
	switch s.kind {
	case .Local:
		if !s.local_archive_enabled do return "", strings.clone("local archive is disabled")
		file, put_err := archive.archive_put(s.local_archive, m.path, sha256)
		defer archive.archive_file_destroy(&file)
		if len(put_err) > 0 do return "", put_err
		return strings.clone(file.path), ""
	case .SSH:
		return ssh.archive(s.remote, m.path, s.remote_archive, sha256)
	}
	return "", strings.clone("unknown mail source")
}

prune :: proc(s: ^Source) -> (pruned: int, err: string) {
	switch s.kind {
	case .Local:
		if !s.local_archive_enabled do return 0, ""
		stats, perr := archive.archive_prune(s.local_archive)
		return stats.pruned, perr
	case .SSH:
		return ssh.prune(s.remote, s.remote_archive, s.remote_archive_max, s.remote_archive_min_free)
	}
	return 0, strings.clone("unknown mail source")
}

sha256_hex :: proc(data: []u8) -> string {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	digest: [sha2.DIGEST_SIZE_256]u8
	sha2.final(&ctx, digest[:])
	encoded := hex.encode(digest[:])
	out := strings.clone(string(encoded))
	delete(encoded)
	return out
}
