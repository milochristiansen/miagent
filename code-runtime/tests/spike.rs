use std::ffi::{c_char, c_void, CStr, CString};
use std::sync::Mutex;

use serde_json::{json, Value};

use ps_runtime::{ps_run, HostCallback};

struct Ctx {
    calls: Mutex<Vec<String>>,
}

extern "C" fn host(
    ctx: *mut c_void,
    name: *const c_char,
    args_json: *const c_char,
    out: *mut c_char,
    out_cap: usize,
) -> isize {
    let name = unsafe { CStr::from_ptr(name) }.to_string_lossy().into_owned();
    let args = unsafe { CStr::from_ptr(args_json) }
        .to_string_lossy()
        .into_owned();
    let ctx = unsafe { &*(ctx as *const Ctx) };
    ctx.calls.lock().unwrap().push(name.clone());
    eprintln!("HOST CALL {name} args={args}");

    let value = match name.as_str() {
        "mail.getThread" if args.contains("boom") => return -3,
        "mail.getThread" => json!({"id": "sarah-contract", "messages": 3, "priority": "urgent"}),
        "mail.draftReply" => json!({"id": 18, "status": "draft"}),
        "mail.label" => json!({"ok": true, "label": "oss"}),
        "mail.archive" => json!({"ok": true, "archived": 1}),
        "mail.fail" => return -3,
        _ => json!({"ok": true, "echo": args}),
    };
    let text = value.to_string();
    let bytes = text.as_bytes();
    if bytes.len() > out_cap {
        return -2;
    }
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), out as *mut u8, bytes.len());
    }
    bytes.len() as isize
}

fn run_mode(source: &str, input: &Value, with_host: bool, mode: u32) -> Value {
    let source = CString::new(source).unwrap();
    let input = CString::new(input.to_string()).unwrap();
    let ctx = Ctx {
        calls: Mutex::new(Vec::new()),
    };
    let mut out = vec![0u8; 1 << 20];
    let cb: Option<HostCallback> = if with_host { Some(host) } else { None };
    let n = ps_run(
        source.as_ptr(),
        input.as_ptr(),
        cb,
        &ctx as *const _ as *mut c_void,
        mode,
        out.as_mut_ptr() as *mut c_char,
        out.len(),
    );
    assert!(n >= 0, "ps_run failed with {n}");
    serde_json::from_slice(&out[..n as usize]).expect("valid JSON result")
}

fn run(source: &str, input: &Value, with_host: bool) -> Value {
    run_mode(source, input, with_host, 0)
}

fn run_rule(source: &str, input: &Value, with_host: bool) -> Value {
    run_mode(source, input, with_host, 1)
}

fn run_with_calls(source: &str, input: &Value, mode: u32) -> (Value, Vec<String>) {
    let source_c = CString::new(source).unwrap();
    let input_c = CString::new(input.to_string()).unwrap();
    let ctx = Ctx { calls: Mutex::new(Vec::new()) };
    let mut out = vec![0u8; 1 << 20];
    let n = ps_run(
        source_c.as_ptr(),
        input_c.as_ptr(),
        Some(host),
        &ctx as *const _ as *mut c_void,
        mode,
        out.as_mut_ptr() as *mut c_char,
        out.len(),
    );
    assert!(n >= 0, "ps_run failed with {n}");
    let result = serde_json::from_slice(&out[..n as usize]).expect("valid JSON result");
    let calls = ctx.calls.lock().unwrap().clone();
    (result, calls)
}

#[test]
fn stored_rule_runs_without_host_calls() {
    let result = run_rule(
        r#"
        const m = input;
        if (m.subject === "Deploy failed" && m.from === "buildkite") {
          return { priority: "low", labels: ["ops"], notify: false };
        }
        return null;
        "#,
        &json!({"subject": "Deploy failed", "from": "buildkite"}),
        false,
    );
    assert_eq!(result["ok"], true);
    assert_eq!(result["value"]["priority"], "low");
    assert_eq!(result["value"]["labels"][0], "ops");
}

#[test]
fn code_mode_calls_host_functions_in_order() {
    let (result, calls) = run_with_calls(
        r#"
        const t = await mail.getThread("sarah-contract");
        const d = await mail.draftReply(t.id, { body: "Section 4.2 is fine." });
        return { thread: t.id, draftId: d.id, messages: t.messages };
        "#,
        &json!({}),
        0,
    );
    eprintln!("code_mode result: {result}");
    assert_eq!(result["ok"], true);
    assert_eq!(calls, vec!["mail.getThread", "mail.draftReply"]);
    assert_eq!(result["value"]["thread"], "sarah-contract");
    assert_eq!(result["value"]["draftId"], 18);
    assert_eq!(result["value"]["messages"], 3);
}

#[test]
fn debug_host_result_shape() {
    let result = run(
        r#"
        const t = mail.getThread("sarah-contract");
        return {
          ttype: typeof t,
          id: t && t.id,
          keys: t ? Object.keys(t) : [],
          json: t ? JSON.stringify(t) : null,
          t: t
        };
        "#,
        &json!({}),
        true,
    );
    eprintln!("shape result: {result}");
    assert_eq!(result["ok"], true);
}

#[test]
fn stored_rule_can_use_the_same_mail_api() {
    let result = run_rule(
        r#"
        const m = input;
        await mail.label(m.id, ["oss"]);
        await mail.archive(m.id);
        return { priority: "low", notify: false };
        "#,
        &json!({"id": "msg-1"}),
        true,
    );
    assert_eq!(result["ok"], true);
    assert_eq!(result["value"]["priority"], "low");
}

#[test]
fn host_failure_is_catchable() {
    let result = run(
        r#"
        try {
          await mail.getThread("boom");
          return { caught: "" };
        } catch (e) {
          return { caught: String(e) };
        }
        "#,
        &json!({}),
        true,
    );
    assert_eq!(result["ok"], true);
    assert!(
        result["value"]["caught"]
            .as_str()
            .unwrap_or("")
            .contains("host call mail.getThread failed"),
        "unexpected catch value: {result}"
    );
}

#[test]
fn rule_cannot_call_meta_actions() {
    let result = run_rule(
        r#"
        try {
          await mail.saveProgram("x", "return 1;", "ingest", {});
          return { blocked: false };
        } catch (e) {
          return { blocked: true, caught: String(e) };
        }
        "#,
        &json!({}),
        true,
    );
    assert_eq!(result["ok"], true);
    assert_eq!(result["value"]["blocked"], true);
    assert!(
        result["value"]["caught"]
            .as_str()
            .unwrap_or("")
            .contains("mail.saveProgram is not available"),
        "unexpected: {result}"
    );
}

#[test]
fn agent_can_call_meta_actions() {
    let result = run(
        r#"
        await mail.saveProgram("x", "return 1;", "ingest", {});
        return { saved: true };
        "#,
        &json!({}),
        true,
    );
    assert_eq!(result["ok"], true);
    assert_eq!(result["value"]["saved"], true);
}

#[test]
fn require_cannot_reach_the_host() {
    let result = run_rule(
        r#"
        try {
          const fs = require("fs");
          return { got: typeof fs, loaded: true };
        } catch (e) {
          return { loaded: false, caught: String(e) };
        }
        "#,
        &json!({}),
        false,
    );
    eprintln!("require result: {result}");
    assert_eq!(result["ok"], true);
    assert_eq!(result["value"]["loaded"], false);
}

#[test]
fn ambient_io_is_absent() {
    let result = run_rule(
        r#"
        return {
          fetch: typeof fetch,
          process: typeof process,
          require: typeof require,
          evalType: typeof eval,
          fs: typeof fs
        };
        "#,
        &json!({}),
        false,
    );
    assert_eq!(result["ok"], true);
    for key in ["fetch", "process", "evalType", "fs"] {
        assert_eq!(result["value"][key], "undefined", "{key} leaked");
    }
    // `require` exists as a language module loader, but no host modules are
    // registered; require_cannot_reach_the_host proves it cannot load `fs`.
    assert_eq!(result["value"]["require"], "function");
}

#[test]
fn infinite_loop_hits_the_slice_limit() {
    let result = run_rule("while (true) {}", &json!({}), false);
    assert_eq!(result["ok"], false);
    let kind = result["error"]["kind"].as_str().unwrap_or("");
    assert!(
        kind == "SliceExceeded" || kind == "TimeoutExceeded",
        "unexpected limit kind: {kind}"
    );
}

#[test]
fn clock_is_fixed_and_randomness_is_disabled() {
    let result = run_rule(
        r#"
        let randomness = "ok";
        try { Math.random(); } catch (e) { randomness = "disabled"; }
        return { now: Date.now(), randomness };
        "#,
        &json!({}),
        false,
    );
    assert_eq!(result["ok"], true);
    assert_eq!(result["value"]["now"], 0.0);
    assert_eq!(result["value"]["randomness"], "disabled");
}

#[test]
fn output_limit_is_enforced() {
    let result = run_rule(r#"return "x".repeat(2000000);"#, &json!({}), false);
    // Either the run fails or the retained result is marked truncated.
    assert!(
        result["ok"] == false || result["truncated"] == true,
        "output limit did not engage: {result}"
    );
}

#[test]
fn heap_limit_or_slice_limit_stops_allocation() {
    let result = run_rule(
        r#"
        const a = [];
        while (true) { a.push("x".repeat(4096)); }
        "#,
        &json!({}),
        false,
    );
    assert_eq!(result["ok"], false);
    let kind = result["error"]["kind"].as_str().unwrap_or("");
    assert!(
        kind == "MemoryLimitExceeded" || kind == "SliceExceeded" || kind == "TimeoutExceeded",
        "unexpected limit kind: {kind}"
    );
}

#[test]
fn source_limit_is_enforced() {
    let huge = format!("return \"{}\";", "x".repeat(200 * 1024));
    let result = run_rule(&huge, &json!({}), false);
    assert_eq!(result["ok"], false);
}
