// Dedicated non-interactive SSH transport for the MiMail mail source. The app
// uses its own key under the miagent config and an empty ssh config by default,
// so system SSH config cannot change host/user/identity semantics.
package ssh

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

Client :: struct {
	host:   string,
	user:   string,
	key:    string,
	config: string, // empty -> /dev/null
	port:   int,    // 0 -> default 22
}

File :: struct {
	path:     string,
	filename: string,
	folder:   string,
	size:     i64,
	mtime:    i64,
}

File_Destroy :: proc(f: ^File) {
	delete(f.path)
	delete(f.filename)
	delete(f.folder)
	f^ = {}
}

files_destroy :: proc(files: ^[]File) {
	for &f in files^ do File_Destroy(&f)
	delete(files^)
	files^ = nil
}

MAX_MESSAGE_BYTES :: 128 * 1024 * 1024

open :: proc(host, user, key, config: string, port := 0) -> (Client, string) {
	if len(host) == 0 do return {}, strings.clone("ssh host is empty")
	use_user := len(user) > 0 ? user : "mimail"
	if len(key) == 0 do return {}, strings.clone("ssh key path is empty")
	if !os.exists(key) do return {}, fmt.aprintf("ssh key not found: %s", key)
	use_config := len(config) > 0 ? config : "/dev/null"
	return Client{host = strings.clone(host), user = strings.clone(use_user),
		key = strings.clone(key), config = strings.clone(use_config), port = port}, ""
}

destroy :: proc(c: ^Client) {
	delete(c.host)
	delete(c.user)
	delete(c.key)
	delete(c.config)
	c^ = {}
}

run :: proc(c: Client, command: string, timeout_seconds := 60) -> (stdout, stderr: string, exit_code: int, err: string) {
	args := make([dynamic]string, 0, 24)
	defer delete(args)
	append(&args, "timeout", fmt.tprintf("%d", timeout_seconds), "ssh")
	append(&args, "-F", c.config)
	append(&args, "-i", c.key)
	append(&args, "-o", "IdentitiesOnly=yes")
	append(&args, "-o", "BatchMode=yes")
	append(&args, "-o", "PasswordAuthentication=no")
	append(&args, "-o", "KbdInteractiveAuthentication=no")
	append(&args, "-o", "StrictHostKeyChecking=yes")
	append(&args, "-o", "ConnectTimeout=15")
	append(&args, "-o", "ServerAliveInterval=15")
	append(&args, "-o", "ServerAliveCountMax=2")
	append(&args, "-o", "LogLevel=ERROR")
	if c.port > 0 do append(&args, "-p", fmt.tprintf("%d", c.port))
	append(&args, fmt.tprintf("%s@%s", c.user, c.host))
	append(&args, command)

	state, out, errout, perr := os.process_exec({command = args[:]}, context.allocator)
	defer {
		delete(out)
		delete(errout)
	}
	if perr != nil do return "", "", -1, fmt.aprintf("ssh: %v", perr)
	stdout = strings.clone(string(out))
	stderr = strings.clone(string(errout))
	return stdout, stderr, state.exit_code, ""
}

list :: proc(c: Client, inbox: string, scan_new, scan_cur: bool) -> (files: []File, err: string) {
	out := make([dynamic]File, 0, 32)
	errs := ""
	add_folder :: proc(c: Client, out: ^[dynamic]File, inbox, folder: string, errs: ^string) {
		dir := fmt.aprintf("%s/%s", inbox, folder)
		defer delete(dir)
		qdir := shell_quote(dir)
		defer delete(qdir)
		command := fmt.aprintf(
			"if [ -d %s ]; then find %s -maxdepth 1 -type f -printf '%%f\\0%%s\\0%%T@\\0'; fi",
			qdir, qdir)
		defer delete(command)
		stdout, stderr, code, rerr := run(c, command, 60)
		defer delete(stdout)
		defer delete(stderr)
		if len(rerr) > 0 {
			errs^ = append_warning(errs^, rerr)
			return
		}
		if code != 0 {
			if len(stderr) > 0 do errs^ = append_warning(errs^, fmt.aprintf("listing %s: %s", dir, strings.trim_space(stderr)))
			else do errs^ = append_warning(errs^, fmt.aprintf("listing %s: ssh exit %d", dir, code))
			return
		}
		parts := strings.split(stdout, "\x00")
		defer delete(parts)
		i := 0
		for i + 2 < len(parts) {
			name := parts[i]
			if len(name) == 0 do break
			size, _ := strconv.parse_i64(parts[i + 1])
			stamp := parts[i + 2]
			sec_text := stamp
			if dot := strings.index_byte(stamp, '.'); dot >= 0 do sec_text = stamp[:dot]
			mtime, _ := strconv.parse_i64(sec_text)
			append(out, File{
				path = fmt.aprintf("%s/%s/%s", inbox, folder, name),
				filename = strings.clone(name),
				folder = strings.clone(folder),
				size = size,
				mtime = mtime,
			})
			i += 3
		}
	}
	if scan_new do add_folder(c, &out, inbox, "new", &errs)
	if scan_cur do add_folder(c, &out, inbox, "cur", &errs)
	for i in 1 ..< len(out) {
		j := i
		for j > 0 && out[j].path < out[j - 1].path {
			out[j], out[j - 1] = out[j - 1], out[j]
			j -= 1
		}
	}
	return out[:], errs
}

fetch :: proc(c: Client, path: string, max_bytes := MAX_MESSAGE_BYTES) -> (data: []u8, err: string) {
	qpath := shell_quote(path)
	defer delete(qpath)
	command := fmt.aprintf("head -c %d -- %s", max_bytes + 1, qpath)
	defer delete(command)
	stdout, stderr, code, rerr := run(c, command, 120)
	defer delete(stderr)
	if len(rerr) > 0 {
		delete(stdout)
		return nil, rerr
	}
	if code != 0 {
		defer delete(stdout)
		return nil, fmt.aprintf("reading %s: %s", path, strings.trim_space(stderr))
	}
	if len(stdout) > max_bytes {
		delete(stdout)
		return nil, fmt.aprintf("message %s exceeds %d bytes", path, max_bytes)
	}
	data = make([]u8, len(stdout))
	copy(data, transmute([]u8)stdout)
	delete(stdout)
	return data, ""
}

remove :: proc(c: Client, path: string) -> string {
	qpath := shell_quote(path)
	defer delete(qpath)
	command := fmt.aprintf("rm -f -- %s", qpath)
	defer delete(command)
	_, stderr, code, rerr := run(c, command, 30)
	defer delete(stderr)
	if len(rerr) > 0 do return rerr
	if code != 0 do return fmt.aprintf("removing %s: %s", path, strings.trim_space(stderr))
	return ""
}

archive :: proc(c: Client, source_path, archive_dir, sha256: string) -> (archived_path, err: string) {
	if !valid_sha256(sha256) do return "", strings.clone("invalid sha256")
	dest := fmt.aprintf("%s/%s.eml.zst", archive_dir, sha256)
	q_arc := shell_quote(archive_dir)
	defer delete(q_arc)
	q_src := shell_quote(source_path)
	defer delete(q_src)
	q_dest := shell_quote(dest)
	defer delete(q_dest)
	script := fmt.aprintf(
		"set -eu; arc=%s; src=%s; dest=%s; tmp=\"$dest.tmp.$$\"; " +
		"[ -d \"$arc\" ] || {{ echo \"archive directory missing: $arc\" >&2; exit 1; }}; " +
		"exec 9>\"$arc/.mimail.lock\"; flock -n 9 || {{ echo \"archive is locked\" >&2; exit 75; }}; " +
		"if [ -f \"$dest\" ]; then rm -f -- \"$src\"; exit 0; fi; " +
		"trap 'rm -f -- \"$tmp\"' EXIT HUP INT TERM; " +
		"zstd -q -T0 -o \"$tmp\" -- \"$src\"; " +
		"zstd -t -q \"$tmp\"; " +
		"mv -f -- \"$tmp\" \"$dest\"; " +
		"trap - EXIT HUP INT TERM; " +
		"rm -f -- \"$src\"",
		q_arc, q_src, q_dest)
	defer delete(script)
	_, stderr, code, rerr := run(c, script, 120)
	defer delete(stderr)
	if len(rerr) > 0 {
		delete(dest)
		return "", rerr
	}
	if code != 0 {
		delete(dest)
		return "", fmt.aprintf("archiving %s: %s", source_path, strings.trim_space(stderr))
	}
	return dest, ""
}

prune :: proc(c: Client, archive_dir: string, max_bytes, min_free_bytes: i64) -> (pruned: int, err: string) {
	if max_bytes <= 0 && min_free_bytes <= 0 do return 0, ""
	q_arc := shell_quote(archive_dir)
	defer delete(q_arc)
	script := fmt.aprintf(
		"set -eu; arc=%s; cap=%d; floor=%d; " +
		"[ -d \"$arc\" ] || {{ echo 0; exit 0; }}; exec 9>\"$arc/.mimail.lock\"; flock -n 9 || {{ echo \"archive is locked\" >&2; exit 75; }}; count=0; " +
		"while :; do " +
		"bytes=$(du -sb -- \"$arc\" | cut -f1); " +
		"avail=$(df -B1 --output=avail \"$arc\" | tail -n 1 | tr -d ' '); " +
		"if [ \"$bytes\" -le \"$cap\" ] && [ \"$avail\" -ge \"$floor\" ]; then break; fi; " +
		"oldest=$(find \"$arc\" -maxdepth 1 -type f -name '*.eml.zst' -printf '%%T@ %%p\\n' | sort -n | head -n 1 | cut -d' ' -f2-); " +
		"[ -n \"$oldest\" ] || break; rm -f -- \"$oldest\"; count=$((count+1)); " +
		"done; echo \"$count\"",
		q_arc, max_bytes, min_free_bytes)
	defer delete(script)
	stdout, stderr, code, rerr := run(c, script, 120)
	defer delete(stdout)
	defer delete(stderr)
	if len(rerr) > 0 do return 0, rerr
	if code != 0 do return 0, fmt.aprintf("pruning archive: %s", strings.trim_space(stderr))
	n, _ := strconv.parse_int(strings.trim_space(stdout))
	return n, ""
}

shell_quote :: proc(value: string) -> string {
	b := strings.builder_make()
	strings.write_byte(&b, '\'')
	for c in value {
		if c == '\'' {
			strings.write_string(&b, "'\\''")
		} else {
			strings.write_byte(&b, u8(c))
		}
	}
	strings.write_byte(&b, '\'')
	return strings.to_string(b)
}

valid_sha256 :: proc(value: string) -> bool {
	if len(value) != 64 do return false
	for c in value {
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) do return false
	}
	return true
}

append_warning :: proc(existing, message: string) -> string {
	if len(message) == 0 {
		delete(message)
		return existing
	}
	if len(existing) == 0 do return message
	out := fmt.aprintf("%s\n%s", existing, message)
	delete(existing)
	delete(message)
	return out
}
