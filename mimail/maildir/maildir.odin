// Local Maildir source. The sync ledger keys files by (account, server_path)
// and collapses duplicate deliveries by the SHA-256 of the raw RFC822 bytes.
// SSHMaildirSource will implement the same shape over a remote listing later.
package maildir

import "core:crypto/sha2"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

Maildir_Message :: struct {
	// path is the absolute file path at first sight.
	path:     string,
	filename: string,
	// folder is "new" or "cur".
	folder:   string,
	size:     i64,
	mtime:    i64, // Unix seconds
	sha256:   string,
}

maildir_message_destroy :: proc(m: ^Maildir_Message) {
	delete(m.path)
	delete(m.filename)
	delete(m.folder)
	delete(m.sha256)
	m^ = {}
}

maildir_messages_destroy :: proc(messages: ^[]Maildir_Message) {
	for &m in messages^ do maildir_message_destroy(&m)
	delete(messages^)
	messages^ = nil
}

// scan enumerates regular files in <root>/new and <root>/cur. It never follows
// subdirectories and silently skips Maildir's tmp/ directory.
scan :: proc(root: string, scan_new := true, scan_cur := true) -> (messages: []Maildir_Message, warnings: string) {
	out := make([dynamic]Maildir_Message, 0, 64)
	add_folder :: proc(out: ^[dynamic]Maildir_Message, root, folder: string, warnings: ^string) {
		dir := fmt.tprintf("%s/%s", root, folder)
		infos, err := os.read_all_directory_by_path(dir, context.temp_allocator)
		if err != nil {
			if os.exists(dir) {
				warnings^ = join_warning(warnings^, fmt.tprintf("reading %s: %v", dir, err))
			}
			return
		}
		defer os.file_info_slice_delete(infos, context.temp_allocator)
		for info in infos {
			if info.type != .Regular do continue
			sha, hash_err := hash_file(info.fullpath)
			if len(hash_err) > 0 {
				warnings^ = join_warning(warnings^, hash_err)
				delete(hash_err)
				continue
			}
			append(out, Maildir_Message{
				path = strings.clone(info.fullpath),
				filename = strings.clone(info.name),
				folder = strings.clone(folder),
				size = info.size,
				mtime = time.to_unix_seconds(info.modification_time),
				sha256 = sha,
			})
		}
	}

	if scan_new do add_folder(&out, root, "new", &warnings)
	if scan_cur do add_folder(&out, root, "cur", &warnings)

	// Directory order is filesystem-dependent; sort by path so ingest and
	// tests see the same order on every run.
	for i in 1 ..< len(out) {
		j := i
		for j > 0 && out[j].path < out[j - 1].path {
			out[j], out[j - 1] = out[j - 1], out[j]
			j -= 1
		}
	}
	return out[:], warnings
}

hash_file :: proc(path: string) -> (digest_hex: string, err: string) {
	data, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil do return "", fmt.aprintf("reading %s: %v", path, read_err)
	defer delete(data)

	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	digest: [sha2.DIGEST_SIZE_256]u8
	sha2.final(&ctx, digest[:])
	encoded := hex.encode(digest[:])
	digest_hex = strings.clone(string(encoded))
	delete(encoded)
	return digest_hex, ""
}

join_warning :: proc(existing, message: string) -> string {
	if len(existing) == 0 do return strings.clone(message)
	return fmt.aprintf("%s\n%s", existing, message)
}
