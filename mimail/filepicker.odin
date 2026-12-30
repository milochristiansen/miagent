// Async multi-file picker for MiMail. The dialog runs in a hidden child mode of
// the same binary and talks to the XDG portal; the UI thread only polls.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import ui "../shared/ui"

MIMAIL_FILES_FLAG :: "--mimail-pick-files"

foreign import mimail_portal "../build/libmiagent.a"

@(default_calling_convention = "c")
foreign mimail_portal {
	mi_portal_pick_files :: proc(title: cstring, out: [^]u8, out_size: uint) -> i32 ---
}

// mimail_picker_helper_path resolves the binary to re-execute for the picker.
// get_executable_path reads /proc/self/exe, which turns into "<path> (deleted)"
// once the installer replaces the binary; that path cannot be executed, so fall
// back to /proc/self/exe, which always names the running image.
mimail_picker_helper_path :: proc() -> string {
	exe, err := os.get_executable_path(context.temp_allocator)
	if err == nil && len(exe) > 0 && !strings.has_suffix(exe, " (deleted)") && os.exists(exe) do return exe
	if os.exists("/proc/self/exe") do return "/proc/self/exe"
	if len(os.args) > 0 do return os.args[0]
	return ""
}

Mimail_File_Picker :: struct {
	running: bool,
	process: os.Process,
	stdout:  ^os.File,
	stderr:  ^os.File,
	thread:  ^thread.Thread,
	mutex:   sync.Mutex,
	done:    bool,
	cancelled: bool,
	paths:   []string,
	error:   string,
}

Picker_Reader :: struct {
	file: ^os.File,
	buf:  ^strings.Builder,
}

mimail_file_picker_helper :: proc(args: []string) {
	title := len(args) >= 3 ? args[2] : "Attach files"
	buf: [65536]u8
	rc := mi_portal_pick_files(ui.zstr(title), &buf[0], uint(len(buf)))
	switch rc {
	case 0:
		paths := string(cstring(&buf[0]))
		if len(paths) == 0 do os.exit(2)
		fmt.printf("%s\n", paths)
		os.exit(0)
	case 1:
		os.exit(1)
	case:
		os.exit(2)
	}
}

picker_read :: proc(r: ^Picker_Reader) {
	tmp: [8192]u8
	for {
		n, err := os.read(r.file, tmp[:])
		if n > 0 do strings.write_bytes(r.buf, tmp[:n])
		if err != nil || n == 0 do break
	}
}

picker_worker :: proc(fp: ^Mimail_File_Picker) {
	out_buf := strings.builder_make()
	err_buf := strings.builder_make()
	out_ctx := Picker_Reader{file = fp.stdout, buf = &out_buf}
	err_ctx := Picker_Reader{file = fp.stderr, buf = &err_buf}
	out_thread := thread.create_and_start_with_poly_data(&out_ctx, picker_read)
	err_thread := thread.create_and_start_with_poly_data(&err_ctx, picker_read)

	state: os.Process_State
	wait_error: os.Error
	for {
		s, err := os.process_wait(fp.process, 100 * time.Millisecond)
		if err == nil && s.exited {
			state = s
			break
		}
		if err != nil {
			if ge, is_general := err.(os.General_Error); is_general && ge == .Timeout do continue
			wait_error = err
			break
		}
	}
	if out_thread != nil do thread.destroy(out_thread)
	if err_thread != nil do thread.destroy(err_thread)
	if fp.stdout != nil do os.close(fp.stdout)
	if fp.stderr != nil do os.close(fp.stderr)

	out_text := strings.trim_right(strings.to_string(out_buf), "\r\n")
	err_text := strings.trim_space(strings.to_string(err_buf))
	paths := make([dynamic]string, 0, 8)
	if state.exit_code == 0 {
		lines := strings.split(out_text, "\n")
		for line in lines {
			p := strings.trim_space(line)
			if len(p) > 0 do append(&paths, strings.clone(p))
		}
		delete(lines)
	}

	keep := false
	sync.mutex_lock(&fp.mutex)
	fp.done = true
	switch {
	case wait_error != nil:
		fp.error = fmt.aprintf("file picker: %v", wait_error)
	case state.exit_code == 0 && len(paths) > 0:
		fp.paths = paths[:]
		keep = true
	case state.exit_code == 1:
		fp.cancelled = true
	case len(err_text) > 0:
		fp.error = strings.clone(err_text)
	case state.exit_code == 0:
		fp.error = strings.clone("file picker returned no files")
	case:
		fp.error = fmt.aprintf("file picker exited %d without files", state.exit_code)
	}
	sync.mutex_unlock(&fp.mutex)
	if !keep {
		for p in paths do delete(p)
		delete(paths)
	}
	delete(out_buf.buf)
	delete(err_buf.buf)
}

mimail_file_picker_start :: proc(app: ^Mimail_App, title: string, target: Picker_Target) -> bool {
	fp := &app.file_picker
	if fp.running do return false
	for p in fp.paths do delete(p)
	delete(fp.paths)
	fp.paths = nil
	delete(fp.error)
	fp.error = ""
	fp.done = false
	fp.cancelled = false
	app.file_picker_target = target

	stdout_r, stdout_w, stdout_err := os.pipe()
	if stdout_err != nil do return false
	stderr_r, stderr_w, stderr_err := os.pipe()
	if stderr_err != nil {
		os.close(stdout_r)
		os.close(stdout_w)
		return false
	}
	exe := mimail_picker_helper_path()
	if len(exe) == 0 {
		os.close(stdout_r); os.close(stdout_w); os.close(stderr_r); os.close(stderr_w)
		return false
	}
	process, perr := os.process_start({
		command = []string{exe, MIMAIL_FILES_FLAG, title},
		stdout = stdout_w,
		stderr = stderr_w,
	})
	os.close(stdout_w)
	os.close(stderr_w)
	if perr != nil {
		os.close(stdout_r)
		os.close(stderr_r)
		return false
	}
	fp.process = process
	fp.stdout = stdout_r
	fp.stderr = stderr_r
	fp.running = true
	fp.thread = thread.create_and_start_with_poly_data(fp, picker_worker)
	if fp.thread == nil {
		fp.running = false
		_ = os.process_kill(process)
		os.close(stdout_r)
		os.close(stderr_r)
		return false
	}
	return true
}

mimail_file_picker_poll :: proc(app: ^Mimail_App) {
	fp := &app.file_picker
	if !fp.running do return
	sync.mutex_lock(&fp.mutex)
	if !fp.done {
		sync.mutex_unlock(&fp.mutex)
		return
	}
	paths := fp.paths
	fp.paths = nil
	err := fp.error
	fp.error = ""
	cancelled := fp.cancelled
	fp.cancelled = false
	fp.done = false
	sync.mutex_unlock(&fp.mutex)
	fp.running = false
	if fp.thread != nil {
		thread.destroy(fp.thread)
		fp.thread = nil
	}
	for path in paths {
		switch app.file_picker_target {
		case .Compose: append(&app.draft_attachments, path)
		case .Agent: append(&app.agent_attachments, path)
		}
	}
	if paths != nil do delete(paths)
	if len(err) > 0 && !cancelled {
		delete(app.agent_note)
		app.agent_note = fmt.aprintf("attachments: %s", err)
	}
	delete(err)
}

mimail_file_picker_destroy :: proc(fp: ^Mimail_File_Picker) {
	if fp.running {
		_ = os.process_kill(fp.process)
		if fp.thread != nil do thread.destroy(fp.thread)
		fp.thread = nil
		if fp.stdout != nil do os.close(fp.stdout)
		if fp.stderr != nil do os.close(fp.stderr)
	}
	for p in fp.paths do delete(p)
	delete(fp.paths)
	delete(fp.error)
	fp^ = {}
}
