// Safe Odin wrapper around the in-process psychoscript C ABI.
//
// The Rust static library (`../lib/libps_runtime.a`, built by `make
// code-runtime`) owns the VM and exposes exactly two C symbols. Host functions
// cross back into Odin synchronously through Host_Callback; no allocation
// crosses the ABI boundary.
package code_runtime

import "core:strings"

// Must match `ps_abi_version()` in src/lib.rs.
ABI_VERSION :: u32(1)

// The Rust side caps one host-call result at 64 KiB. Callers can ask `run` for
// a larger result buffer, but the host callback itself is still capped there
// until the runtime grows a streaming result protocol.
HOST_RESULT_CAP :: 64 * 1024

// Agent mode exposes rule/session meta-actions; stored-rule mode exposes every
// mail action except those meta-actions.
Mode :: enum u32 {
	Agent        = 0,
	Stored_Rule  = 1,
}

// Negative `ps_run` return codes from the C ABI.
RESULT_INVALID_ARGS     :: -1
RESULT_OUTPUT_TOO_SMALL :: -2

Run_Error :: enum {
	None,
	Abi_Mismatch,
	Invalid_Arguments,
	Output_Too_Small,
	Unknown_Failure,
}

Run_Result :: struct {
	// body is the JSON document `{ok:true,...}` or `{ok:false,error:{...}}`.
	// The caller owns it and must call run_result_destroy.
	body: string,
	err:  Run_Error,
}

// Host_Callback receives `name` (for example "mail.getThread") and a JSON
// array of arguments. It writes a JSON result to `out` and returns the byte
// count, or a negative code. `host_write` implements the common case.
Host_Callback :: proc "c" (
	ctx: rawptr,
	name: cstring,
	args_json: cstring,
	out: [^]u8,
	out_cap: uintptr,
) -> i64

foreign import ps "../lib/libps_runtime.a"

foreign ps {
	ps_run :: proc(
		source: cstring,
		input_json: cstring,
		host_cb: Host_Callback,
		ctx: rawptr,
		mode: u32,
		out: [^]u8,
		out_cap: uintptr,
	) -> i64 ---
	ps_abi_version :: proc() -> u32 ---
}

abi_version :: proc() -> u32 {
	return ps_abi_version()
}

abi_compatible :: proc() -> bool {
	return abi_version() == ABI_VERSION
}

// run compiles and executes `source` with `input` bound as the program's
// `input` global. A nil `host` leaves the `mail` namespace unavailable, which
// is the normal case for stored rules that only use their input.
run :: proc(
	source, input: string,
	host: Host_Callback = nil,
	ctx: rawptr = nil,
	mode := Mode.Agent,
	capacity := HOST_RESULT_CAP,
) -> Run_Result {
	if !abi_compatible() {
		return {err = .Abi_Mismatch}
	}

	cap := capacity
	if cap <= 0 do cap = HOST_RESULT_CAP
	out := make([]u8, cap)
	defer delete(out)

	source_c, source_err := strings.clone_to_cstring(source, context.temp_allocator)
	if source_err != nil do return {err = .Invalid_Arguments}
	input_c, input_err := strings.clone_to_cstring(input, context.temp_allocator)
	if input_err != nil do return {err = .Invalid_Arguments}

	n := ps_run(source_c, input_c, host, ctx, u32(mode), &out[0], uintptr(len(out)))
	switch n {
	case RESULT_INVALID_ARGS:
		return {err = .Invalid_Arguments}
	case RESULT_OUTPUT_TOO_SMALL:
		return {err = .Output_Too_Small}
	}
	if n < 0 do return {err = .Unknown_Failure}
	if n > i64(len(out)) do return {err = .Unknown_Failure}

	body, body_err := strings.clone_from_bytes(out[:int(n)])
	if body_err != nil do return {err = .Unknown_Failure}
	return {body = body, err = .None}
}

run_result_destroy :: proc(r: ^Run_Result) {
	delete(r.body)
	r^ = {}
}

// host_write copies a JSON payload into a host callback's output buffer. Use it
// to implement Host_Callback without duplicating the size check.
host_write :: proc "c" (out: [^]u8, out_cap: uintptr, payload: string) -> i64 {
	if uintptr(len(payload)) > out_cap do return RESULT_OUTPUT_TOO_SMALL
	if len(payload) > 0 {
		copy(out[:len(payload)], payload)
	}
	return i64(len(payload))
}
