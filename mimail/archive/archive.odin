// Local archive: compressed content-addressed originals, a manifest, advisory
// locking, restore, and storage-cap pruning. The inbox copy is removed by the
// caller only after archive_put returns success.
package archive

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

foreign import mimail "../../build/libmimail.a"

ARCHIVE_SUFFIX :: ".eml.zst"
LOCK_FILE :: ".mimail.lock"
MANIFEST_FILE :: "manifest.jsonl"

foreign mimail {
	mm_zstd_compress_bound :: proc(src_len: uintptr) -> uintptr ---
	mm_zstd_compress :: proc(dst: rawptr, dst_cap: uintptr, src: rawptr, src_len: uintptr, level: i32) -> uintptr ---
	mm_zstd_content_size :: proc(src: rawptr, src_len: uintptr) -> i64 ---
	mm_zstd_decompress :: proc(dst: rawptr, dst_cap: uintptr, src: rawptr, src_len: uintptr) -> uintptr ---
	mm_zstd_error :: proc() -> cstring ---
	mm_lock_exclusive :: proc(path: cstring) -> i32 ---
	mm_unlock :: proc(fd: i32) ---
}

Archive :: struct {
	root:          string,
	manifest_path: string,
	max_bytes:     i64,
	min_free:      i64,
}

Archive_File :: struct {
	path:            string,
	original_size:   i64,
	compressed_size: i64,
}

Archive_Lock :: struct {
	fd: i32,
}

Prune_Stats :: struct {
	pruned:    int,
	bytes:     i64,
	remaining: i64,
	free:      i64,
}

Manifest_Entry :: struct {
	sha256:        string `json:"sha256"`,
	original_path: string `json:"original_path"`,
	filename:      string `json:"filename"`,
	size:          i64    `json:"size"`,
	mtime:         i64    `json:"mtime"`,
	archived_at:   i64    `json:"archived_at"`,
}

archive_init :: proc(root: string, max_bytes, min_free: i64) -> (Archive, string) {
	if err := os.make_directory_all(root); err != nil && !os.exists(root) {
		return {}, fmt.aprintf("creating archive %s: %v", root, err)
	}
	return Archive{
		root = strings.clone(root),
		manifest_path = fmt.aprintf("%s/%s", root, MANIFEST_FILE),
		max_bytes = max_bytes,
		min_free = min_free,
	}, ""
}

archive_destroy :: proc(a: ^Archive) {
	delete(a.root)
	delete(a.manifest_path)
	a^ = {}
}

archive_file_destroy :: proc(f: ^Archive_File) {
	delete(f.path)
	f^ = {}
}

archive_path :: proc(a: Archive, sha256: string) -> string {
	return fmt.aprintf("%s/%s%s", a.root, sha256, ARCHIVE_SUFFIX)
}

// archive_put writes <sha>.eml.zst through a temp file, fsyncs it, renames it
// into place, and only then appends the manifest. It never removes the source.
archive_put :: proc(a: Archive, source_path, sha256: string) -> (out: Archive_File, err: string) {
	dest := archive_path(a, sha256)
	out.path = dest
	out.original_size = 0
	out.compressed_size = 0
	if os.exists(dest) {
		if info, ierr := os.stat(dest, context.temp_allocator); ierr == nil {
			out.compressed_size = info.size
		}
		return out, ""
	}

	data, read_err := os.read_entire_file(source_path, context.allocator)
	if read_err != nil do return out, fmt.aprintf("reading %s: %v", source_path, read_err)
	defer delete(data)
	out.original_size = i64(len(data))

	bound := int(mm_zstd_compress_bound(uintptr(len(data))))
	if bound <= 0 do return out, "zstd: invalid compression bound"
	compressed := make([]u8, bound)
	defer delete(compressed)
	n := int(mm_zstd_compress(raw_data(compressed), uintptr(len(compressed)), raw_data(data), uintptr(len(data)), 9))
	if n <= 0 do return out, strings.clone(string(mm_zstd_error()))
	out.compressed_size = i64(n)

	tmp := fmt.aprintf("%s/.tmp-%s-%d", a.root, sha256, os.get_pid())
	defer delete(tmp)
	f, create_err := os.create(tmp)
	if create_err != nil do return out, fmt.aprintf("creating %s: %v", tmp, create_err)
	_, write_err := os.write(f, compressed[:n])
	if write_err != nil {
		os.close(f)
		os.remove(tmp)
		return out, fmt.aprintf("writing %s: %v", tmp, write_err)
	}
	if sync_err := os.sync(f); sync_err != nil {
		os.close(f)
		os.remove(tmp)
		return out, fmt.aprintf("syncing %s: %v", tmp, sync_err)
	}
	os.close(f)
	if rename_err := os.rename(tmp, dest); rename_err != nil {
		os.remove(tmp)
		return out, fmt.aprintf("renaming %s: %v", dest, rename_err)
	}
	_ = os.chmod(dest, os.Permissions{.Read_User, .Read_Group, .Read_Other})

	entry := Manifest_Entry{
		sha256 = sha256,
		original_path = source_path,
		filename = source_path,
		size = i64(len(data)),
		mtime = time.to_unix_seconds(time.now()),
		archived_at = time.to_unix_seconds(time.now()),
	}
	line, json_err := json.marshal(entry)
	if json_err == nil {
		defer delete(line)
		if mf, open_err := os.open(a.manifest_path, {.Write, .Append, .Create}, os.Permissions_Default_File); open_err == nil {
			_, _ = os.write(mf, line)
			_, _ = os.write(mf, []byte{'\n'})
			_ = os.sync(mf)
			os.close(mf)
		}
	}
	return out, ""
}

archive_restore :: proc(a: Archive, sha256, dest_path: string) -> string {
	src_path := archive_path(a, sha256)
	defer delete(src_path)
	compressed, read_err := os.read_entire_file(src_path, context.allocator)
	if read_err != nil do return fmt.aprintf("reading %s: %v", src_path, read_err)
	defer delete(compressed)

	size := mm_zstd_content_size(raw_data(compressed), uintptr(len(compressed)))
	if size < 0 do return "zstd: unknown frame content size"
	out := make([]u8, int(size))
	defer delete(out)
	n := int(mm_zstd_decompress(raw_data(out), uintptr(len(out)), raw_data(compressed), uintptr(len(compressed))))
	if n <= 0 do return strings.clone(string(mm_zstd_error()))
	if err := os.write_entire_file(dest_path, out[:n]); err != nil {
		return fmt.aprintf("writing %s: %v", dest_path, err)
	}
	return ""
}

archive_lock :: proc(a: Archive) -> (lock: Archive_Lock, err: string) {
	path := fmt.aprintf("%s/%s", a.root, LOCK_FILE)
	defer delete(path)
	cpath, cerr := strings.clone_to_cstring(path, context.temp_allocator)
	if cerr != nil do return {}, "archive: could not encode lock path"
	fd := mm_lock_exclusive(cpath)
	if fd < 0 do return Archive_Lock{fd = -1}, fmt.aprintf("locking %s", path)
	return Archive_Lock{fd = fd}, ""
}

archive_unlock :: proc(lock: ^Archive_Lock) {
	if lock.fd >= 0 {
		mm_unlock(lock.fd)
		lock.fd = -1
	}
}

disk_free_bytes :: proc(path: string) -> (free: i64, err: string) {
	cpath, cerr := strings.clone_to_cstring(path, context.temp_allocator)
	if cerr != nil do return 0, "statvfs: could not encode path"
	vfs: posix.statvfs_t
	if rc := posix.statvfs(cpath, &vfs); rc != .OK {
		return 0, fmt.aprintf("statvfs %s failed", path)
	}
	return i64(vfs.f_bavail) * i64(vfs.f_frsize), ""
}

// archive_prune removes oldest-by-mtime .eml.zst files until the byte cap and
// the free-space floor are both satisfied. Pins and a manifest-aware policy
// can be layered on later; the manifest is never pruned.
archive_prune :: proc(a: Archive) -> (stats: Prune_Stats, err: string) {
	infos, derr := os.read_all_directory_by_path(a.root, context.allocator)
	if derr != nil {
		if os.exists(a.root) do return {}, fmt.aprintf("reading archive %s: %v", a.root, derr)
		return {}, ""
	}
	defer os.file_info_slice_delete(infos, context.allocator)

	files := make([dynamic]os.File_Info, 0, len(infos))
	defer {
		for &f in files do os.file_info_delete(f, context.allocator)
		delete(files)
	}
	for info in infos {
		if info.type != .Regular do continue
		if !strings.has_suffix(info.name, ARCHIVE_SUFFIX) do continue
		cloned, clone_err := os.file_info_clone(info, context.allocator)
		if clone_err == nil do append(&files, cloned)
	}
	for i in 1 ..< len(files) {
		j := i
		for j > 0 && time.to_unix_nanoseconds(files[j].modification_time) < time.to_unix_nanoseconds(files[j - 1].modification_time) {
			files[j], files[j - 1] = files[j - 1], files[j]
			j -= 1
		}
	}
	for f in files do stats.remaining += f.size

	free, ferr := disk_free_bytes(a.root)
	stats.free = free
	if len(ferr) > 0 {
		// A missing statvfs is not fatal; the byte cap still applies.
		delete(ferr)
		free = -1
	}

	for f in files {
		if stats.remaining <= a.max_bytes && (a.min_free <= 0 || free < 0 || free >= a.min_free) do break
		if rm_err := os.remove(f.fullpath); rm_err != nil {
			return stats, fmt.aprintf("pruning %s: %v", f.fullpath, rm_err)
		}
		stats.pruned += 1
		stats.bytes += f.size
		stats.remaining -= f.size
		if free >= 0 do free += f.size
	}
	stats.free = free
	return stats, ""
}

archive_list_count :: proc(a: Archive) -> (count: int, bytes: i64, err: string) {
	infos, derr := os.read_all_directory_by_path(a.root, context.allocator)
	if derr != nil {
		if !os.exists(a.root) do return 0, 0, ""
		return 0, 0, fmt.aprintf("reading archive %s: %v", a.root, derr)
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	for info in infos {
		if info.type == .Regular && strings.has_suffix(info.name, ARCHIVE_SUFFIX) {
			count += 1
			bytes += info.size
		}
	}
	return count, bytes, ""
}
