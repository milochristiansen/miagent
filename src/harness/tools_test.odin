package harness

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// A tool can declare valid schemas and still report warnings on stderr. Those
// warnings must reach the user instead of being discarded with the schema
// process's output.
@(test)
test_fetch_tool_metas_returns_success_stderr_as_warnings :: proc(t: ^testing.T) {
	root := fmt.aprintf("/tmp/miagent-tool-warning-test-%d", time.to_unix_nanoseconds(time.now()))
	defer delete(root)
	if !testing.expectf(t, os.make_directory_all(root) == nil, "creating %s", root) do return
	defer os.remove_all(root)

	tool_path := join_path(root, "warning-tool")
	defer delete(tool_path)
	script := `#!/bin/sh
printf '%s\n' '{"name":"warning-tool","description":"declares one tool","parameters":{"type":"object"}}'
printf '%s\n' 'shadowed skill warning' >&2
exit 0
`
	if err := os.write_entire_file_from_string(tool_path, script,
		os.Permissions_Read_All + {.Write_User, .Execute_User}); err != nil {
		testing.fail_now(t, fmt.aprintf("writing %s: %v", tool_path, err))
	}

	cfg := Config{
		project_dir = strings.clone(root),
		config_dir = strings.clone(root),
		state_dir = join_path(root, STATE_DIR),
		env = make(map[string]string, 0),
	}
	defer config_destroy(&cfg)

	tools, warnings, err := fetch_tool_metas(&cfg, tool_path)
	defer tools_destroy(&tools)
	defer delete(warnings)
	if !testing.expect_value(t, err, "") do return
	if !testing.expect_value(t, len(tools), 1) do return
	testing.expect_value(t, tools[0].name, "warning-tool")
	testing.expect(t, strings.contains(warnings, "shadowed skill warning"))
}

// Tool_Result error strings are owned: h_run_prompt frees res.err after every
// tool call (`if len(res.err) > 0 do delete(res.err)`). These error paths used
// to assign .rodata string literals, so freeing one aborted the process with
// "free(): invalid pointer" the moment a model called a tool with bad
// arguments. A dedicated tracking allocator turns such a bad free into an
// assertable event instead of a warning.
@(test)
test_tool_result_err_is_heap_owned :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	original_allocator := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer {
		context.allocator = original_allocator
		mem.tracking_allocator_destroy(&track)
	}

	h: Harness
	h.config.session_path = strings.clone("/tmp/miagent-unused-session.jsonl")
	defer delete(h.config.session_path)

	// recall_attachment with a non-hash blob id -> the
	// "blob must be a 64-character lowercase SHA-256 id" error path.
	tool := Tool{name = strings.clone(RECALL_ATTACHMENT_TOOL), kind = .Recall_Attachment}
	defer delete(tool.name)
	res := run_internal_tool(&h, &h.config, &tool, "call_bad_blob", `{"blob":"bhawk.png"}`)
	if !testing.expectf(t, len(res.err) > 0, "expected an error for a non-hash blob id") do return
	if !testing.expect(t, strings.contains(res.err, "64-character")) do return
	delete(res.err)
	if !testing.expectf(t, len(track.bad_free_array) == 0,
		"res.err is not heap-owned: freeing it would abort the app") {
		return
	}

	// recall_output without a call_id -> the "call_id is required" error path.
	tool2 := Tool{name = strings.clone(RECALL_OUTPUT_TOOL), kind = .Recall_Output}
	defer delete(tool2.name)
	res2 := run_internal_tool(&h, &h.config, &tool2, "call_missing_id", `{}`)
	if !testing.expectf(t, len(res2.err) > 0, "expected an error for a missing call_id") do return
	if !testing.expect(t, strings.contains(res2.err, "call_id is required")) do return
	delete(res2.err)
	if !testing.expectf(t, len(track.bad_free_array) == 0,
		"res.err is not heap-owned: freeing it would abort the app") {
		return
	}
}

// A cancelled tool returns the "interrupted" literal as res.err. Two of the
// three 2026-12-27 crashes came through this path.
@(test)
test_run_tool_cancelled_err_is_heap_owned :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	original_allocator := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer {
		context.allocator = original_allocator
		mem.tracking_allocator_destroy(&track)
	}

	h: Harness
	sync.atomic_store(&h.cancel, 1)

	tool := Tool{name = strings.clone("some-tool"), kind = .TGI}
	defer delete(tool.name)
	res := run_tool(&h, &h.config, &tool, "call_cancelled", `{}`)
	if !testing.expectf(t, len(res.err) > 0, "expected an error for a cancelled tool") do return
	if !testing.expect(t, strings.contains(res.err, "interrupted")) do return
	delete(res.err)
	if !testing.expectf(t, len(track.bad_free_array) == 0,
		"res.err is not heap-owned: freeing it would abort the app") {
		return
	}
}
