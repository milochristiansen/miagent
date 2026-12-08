package code_runtime

import "core:strings"
import "core:testing"

Test_Host :: struct {
	calls: int,
}

test_host :: proc "c" (
	ctx: rawptr,
	name: cstring,
	args_json: cstring,
	out: [^]u8,
	out_cap: uintptr,
) -> i64 {
	_ = args_json
	host := cast(^Test_Host)ctx
	if host != nil do host.calls += 1
	payload: string
	switch string(name) {
	case "mail.getThread":
		payload = `{"id":"sarah-contract","messages":3}`
	case "mail.draftReply":
		payload = `{"id":18,"status":"draft"}`
	case:
		payload = `{"ok":true}`
	}
	return host_write(out, out_cap, payload)
}

@(test)
test_abi_version :: proc(t: ^testing.T) {
	testing.expect(t, abi_compatible(), "Odin binding and Rust staticlib ABI versions differ")
}

@(test)
test_stored_rule_without_host :: proc(t: ^testing.T) {
	source := `const m = input;
if (m.subject === "Deploy failed") return { priority: "low", labels: ["ops"] };
return null;`
	res := run(source, `{"subject":"Deploy failed"}`, nil, nil, .Stored_Rule)
	defer run_result_destroy(&res)
	testing.expect_value(t, res.err, Run_Error.None)
	testing.expect(t, strings.contains(res.body, `"ok":true`), res.body)
	testing.expect(t, strings.contains(res.body, `"priority":"low"`), res.body)
}

@(test)
test_code_mode_host_calls :: proc(t: ^testing.T) {
	source := `const t = await mail.getThread("sarah-contract");
const d = await mail.draftReply(t.id, { body: "ok" });
return { thread: t.id, draftId: d.id, messages: t.messages };`
	host := Test_Host{}
	res := run(source, `{}`, test_host, &host, .Agent)
	defer run_result_destroy(&res)
	testing.expect_value(t, res.err, Run_Error.None)
	testing.expect_value(t, host.calls, 2)
	testing.expect(t, strings.contains(res.body, `"thread":"sarah-contract"`), res.body)
	testing.expect(t, strings.contains(res.body, `"draftId":18`), res.body)
}

@(test)
test_output_buffer_is_checked :: proc(t: ^testing.T) {
	res := run(`return { priority: "low" };`, `null`, nil, nil, .Stored_Rule, 2)
	defer run_result_destroy(&res)
	testing.expect_value(t, res.err, Run_Error.Output_Too_Small)
}
