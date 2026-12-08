package main

import "core:fmt"
import "core:os"
import "core:strings"

foreign import ps "../ps-runtime/target/release/libps_runtime.a"

Host_Cb :: proc "c" (
	ctx: rawptr,
	name: cstring,
	args_json: cstring,
	out: [^]u8,
	out_cap: uintptr,
) -> i64

foreign ps {
	ps_run :: proc(
		source: cstring,
		input_json: cstring,
		host_cb: Host_Cb,
		ctx: rawptr,
		mode: u32,
		out: [^]u8,
		out_cap: uintptr,
	) -> i64 ---
	ps_abi_version :: proc() -> u32 ---
}

host :: proc "c" (
	ctx: rawptr,
	name: cstring,
	args_json: cstring,
	out: [^]u8,
	out_cap: uintptr,
) -> i64 {
	_ = ctx
	_ = args_json
	payload: string
	switch string(name) {
	case "mail.getThread":
		payload = `{"id":"sarah-contract","messages":3}`
	case "mail.draftReply":
		payload = `{"id":18,"status":"draft"}`
	case "mail.label":
		payload = `{"ok":true,"label":"oss"}`
	case "mail.archive":
		payload = `{"ok":true,"archived":1}`
	case:
		payload = `{"ok":true}`
	}
	if uintptr(len(payload)) > out_cap do return -2
	for i in 0 ..< len(payload) {
		out[i] = payload[i]
	}
	return i64(len(payload))
}

run :: proc(label, source, input: string, with_host: bool, mode: u32) -> bool {
	out := make([]u8, 1 << 20)
	defer delete(out)
	cb: Host_Cb
	if with_host do cb = host
	n := ps_run(
		cstring(raw_data(source)),
		cstring(raw_data(input)),
		cb,
		nil,
		mode,
		&out[0],
		uintptr(len(out) - 1),
	)
	if n < 0 {
		fmt.eprintln(label, ": ps_run failed:", n)
		return false
	}
	out[int(n)] = 0
	result := string(cstring(&out[0]))
	fmt.println(label, ": ", result)
	return strings.contains(result, `"ok":true`)
}

main :: proc() {
	if ps_abi_version() != 1 {
		fmt.eprintln("unexpected ABI version")
		os.exit(1)
	}
	ok := true
	ok = run(
		"stored-rule-no-host",
		`const m = input;
if (m.subject === "Deploy failed") return { priority: "low", labels: ["ops"] };
return null;`,
		`{"subject":"Deploy failed"}`,
		false,
		1,
	) && ok
	ok = run(
		"code-mode",
		`const t = await mail.getThread("sarah-contract");
const d = await mail.draftReply(t.id, { body: "ok" });
return { thread: t.id, draftId: d.id, messages: t.messages };`,
		`{}`,
		true,
		0,
	) && ok
	ok = run(
		"stored-rule-same-api",
		`const m = input;
await mail.label(m.id, ["oss"]);
await mail.archive(m.id);
return { priority: "low" };`,
		`{"id":"msg-1"}`,
		true,
		1,
	) && ok
	if !ok do os.exit(1)
}
