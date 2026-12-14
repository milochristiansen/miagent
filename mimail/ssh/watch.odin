// Minimal server-side Maildir watcher. The C source is embedded in the client
// and compiled on the server for each watch connection, so there is no
// separately versioned watcher binary to deploy or maintain.
package ssh

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

WATCHER_SOURCE :: string(#load("watcher.c"))

Watch :: struct {
	process:    os.Process,
	stdout:     ^os.File,
	stderr:     ^os.File,
	out_thread: ^thread.Thread,
	err_thread: ^thread.Thread,
	mutex:      sync.Mutex,
	dirty:      bool,
	running:    bool,
	error:      string,
}

watch_command :: proc(inboxes: []string) -> string {
	b := strings.builder_make()
	strings.write_string(&b, `set -eu
d=$(mktemp -d "${TMPDIR:-/tmp}/mimail-watch.XXXXXX")
trap 'rm -rf "$d"' EXIT HUP INT TERM
cat > "$d/watch.c" <<'MIMAIL_WATCH_SOURCE'
`)
	strings.write_string(&b, WATCHER_SOURCE)
	strings.write_string(&b, `
MIMAIL_WATCH_SOURCE
CC=cc
command -v "$CC" >/dev/null 2>&1 || CC=gcc
command -v "$CC" >/dev/null 2>&1 || CC=clang
command -v "$CC" >/dev/null 2>&1 || { echo "mimail-watch: no C compiler on server" >&2; exit 127; }
"$CC" -O2 -std=c11 -o "$d/watch" "$d/watch.c"
"$d/watch"`)
	for inbox in inboxes {
		q := shell_quote(inbox)
		strings.write_byte(&b, ' ')
		strings.write_string(&b, q)
		delete(q)
	}
	return strings.to_string(b)
}

watch_start :: proc(c: Client, inboxes: []string) -> (watch: ^Watch, err: string) {
	if len(inboxes) == 0 do return nil, "no inboxes to watch"
	command := watch_command(inboxes)
	defer delete(command)

	args := make([dynamic]string, 0, 24)
	defer {
		for arg in args do delete(arg)
		delete(args)
	}
	append(&args, strings.clone("ssh"))
	append(&args, strings.clone("-F"), strings.clone(c.config))
	append(&args, strings.clone("-i"), strings.clone(c.key))
	append(&args, strings.clone("-o"), strings.clone("IdentitiesOnly=yes"))
	append(&args, strings.clone("-o"), strings.clone("BatchMode=yes"))
	append(&args, strings.clone("-o"), strings.clone("PasswordAuthentication=no"))
	append(&args, strings.clone("-o"), strings.clone("KbdInteractiveAuthentication=no"))
	append(&args, strings.clone("-o"), strings.clone("StrictHostKeyChecking=yes"))
	append(&args, strings.clone("-o"), strings.clone("ConnectTimeout=15"))
	append(&args, strings.clone("-o"), strings.clone("ServerAliveInterval=15"))
	append(&args, strings.clone("-o"), strings.clone("ServerAliveCountMax=2"))
	append(&args, strings.clone("-o"), strings.clone("LogLevel=ERROR"))
	if c.port > 0 {
		append(&args, strings.clone("-p"))
		append(&args, fmt.aprintf("%d", c.port))
	}
	append(&args, fmt.aprintf("%s@%s", c.user, c.host))
	append(&args, strings.clone(command))

	stdout_r, stdout_w, stdout_err := os.pipe()
	if stdout_err != nil do return {}, fmt.aprintf("watch stdout pipe: %v", stdout_err)
	stderr_r, stderr_w, stderr_err := os.pipe()
	if stderr_err != nil {
		os.close(stdout_r)
		os.close(stdout_w)
		return {}, fmt.aprintf("watch stderr pipe: %v", stderr_err)
	}
	process, perr := os.process_start({
		command = args[:],
		stdout = stdout_w,
		stderr = stderr_w,
	})
	os.close(stdout_w)
	os.close(stderr_w)
	if perr != nil {
		os.close(stdout_r)
		os.close(stderr_r)
		return nil, fmt.aprintf("starting SSH watcher: %v", perr)
	}
	watch = new(Watch)
	watch.process = process
	watch.stdout = stdout_r
	watch.stderr = stderr_r
	watch.running = true
	watch.out_thread = thread.create_and_start_with_poly_data(watch, watch_stdout)
	if watch.out_thread == nil {
		_ = os.process_kill(process)
		os.close(stdout_r)
		os.close(stderr_r)
		free(watch)
		return nil, "could not start watcher stdout reader"
	}
	watch.err_thread = thread.create_and_start_with_poly_data(watch, watch_stderr)
	if watch.err_thread == nil {
		_ = os.process_kill(process)
		thread.destroy(watch.out_thread)
		watch.out_thread = nil
		os.close(stdout_r)
		os.close(stderr_r)
		free(watch)
		return nil, "could not start watcher stderr reader"
	}
	return watch, ""
}

watch_stdout :: proc(watch: ^Watch) {
	pending := strings.builder_make()
	defer delete(pending.buf)
	buf: [4096]u8
	for {
		n, read_err := os.read(watch.stdout, buf[:])
		if n > 0 {
			strings.write_bytes(&pending, buf[:n])
			for {
				text := strings.to_string(pending)
				nl := strings.index_byte(text, '\n')
				if nl < 0 do break
				line := strings.trim_space(text[:nl])
				if line == "DIRTY" {
					sync.mutex_lock(&watch.mutex)
					watch.dirty = true
					sync.mutex_unlock(&watch.mutex)
				}
				rest := strings.clone(text[nl + 1:])
				delete(pending.buf)
				pending = strings.builder_make()
				strings.write_string(&pending, rest)
				delete(rest)
			}
		}
		if read_err != nil || n == 0 do break
	}
	// Reap the SSH process; the stream ends when the remote watcher exits.
	for {
		state, wait_err := os.process_wait(watch.process, 100 * time.Millisecond)
		if wait_err == nil && state.exited do break
		if wait_err != nil {
			if ge, is_general := wait_err.(os.General_Error); is_general && ge == .Timeout do continue
			break
		}
	}
	sync.mutex_lock(&watch.mutex)
	watch.running = false
	sync.mutex_unlock(&watch.mutex)
}

watch_stderr :: proc(watch: ^Watch) {
	buf: [4096]u8
	for {
		n, read_err := os.read(watch.stderr, buf[:])
		if n > 0 {
			text := strings.trim_space(string(buf[:n]))
			if len(text) > 0 {
				sync.mutex_lock(&watch.mutex)
				old := watch.error
				if len(old) == 0 {
					watch.error = strings.clone(text)
				} else if len(old) + len(text) < 8192 {
					watch.error = fmt.aprintf("%s %s", old, text)
					delete(old)
				}
				sync.mutex_unlock(&watch.mutex)
			}
		}
		if read_err != nil || n == 0 do break
	}
}

// watch_poll consumes a dirty notification. The caller should sync whenever
// dirty is true. A false running value means the stream ended and the app
// should destroy/restart the watch.
watch_poll :: proc(watch: ^Watch) -> (dirty, running: bool, err: string) {
	sync.mutex_lock(&watch.mutex)
	defer sync.mutex_unlock(&watch.mutex)
	dirty = watch.dirty
	watch.dirty = false
	running = watch.running
	err = strings.clone(watch.error)
	return
}

watch_destroy :: proc(watch: ^Watch) {
	if watch.running {
		_ = os.process_kill(watch.process)
	}
	if watch.out_thread != nil {
		thread.destroy(watch.out_thread)
		watch.out_thread = nil
	}
	if watch.err_thread != nil {
		thread.destroy(watch.err_thread)
		watch.err_thread = nil
	}
	if watch.stdout != nil do os.close(watch.stdout)
	if watch.stderr != nil do os.close(watch.stderr)
	delete(watch.error)
	free(watch)
}
