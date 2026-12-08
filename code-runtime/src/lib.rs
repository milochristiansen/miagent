//! Spike: embed psychoscript behind a minimal C ABI and call host functions
//! synchronously back into the embedder.
//!
//! No allocation crosses the boundary. The host callback writes JSON into a
//! caller-provided buffer; `ps_run` writes its JSON result into another
//! caller-provided buffer.

use std::ffi::{c_char, c_void, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};

use psychoscript::{
    Data, DisabledRandom, Failure, FixedClock, HostFunction, HostString, HostValue, Json, Limits,
    Namespace, ProgramOptions, Resolved, Runtime,
};

/// Host callback. `name` and `args_json` are NUL-terminated UTF-8. The callback
/// writes a JSON value into `out` and returns the byte count, or a negative
/// error code (`-2` means the output buffer is too small).
pub type HostCallback = extern "C" fn(
    ctx: *mut c_void,
    name: *const c_char,
    args_json: *const c_char,
    out: *mut c_char,
    out_cap: usize,
) -> isize;

const HOST_RESULT_CAP: usize = 64 * 1024;

const MAIL_METHODS_AGENT: &[&str] = &[
    "search",
    "getThread",
    "getMessage",
    "listAccounts",
    "listLabels",
    "listRules",
    "getBrief",
    "explainPriority",
    "getDraft",
    "label",
    "archive",
    "snooze",
    "markRead",
    "setPriority",
    "moveToTrash",
    "createDraft",
    "draftReply",
    "updateDraft",
    "createLabel",
    "updateLabel",
    "deleteLabel",
    "saveProgram",
    "saveModelPolicy",
    "updateProgram",
    "updateModelPolicy",
    "enableRule",
    "disableRule",
    "runRuleTests",
    "explainRule",
];

// Stored rules share every mail action, but not rule/session meta-actions.
const MAIL_METHODS_RULE: &[&str] = &[
    "search",
    "getThread",
    "getMessage",
    "listAccounts",
    "listLabels",
    "listRules",
    "getBrief",
    "explainPriority",
    "getDraft",
    "label",
    "archive",
    "snooze",
    "markRead",
    "setPriority",
    "moveToTrash",
    "createDraft",
    "draftReply",
    "updateDraft",
    "createLabel",
    "updateLabel",
    "deleteLabel",
];

#[derive(Clone, Copy)]
struct HostBridge {
    ctx: *mut c_void,
    cb: HostCallback,
}

// The bridge is only used on the thread running the program; raw pointers are
// not Send/Sync by default. The embedder guarantees the context outlives the run.
unsafe impl Send for HostBridge {}
unsafe impl Sync for HostBridge {}

impl HostBridge {
    fn call(&self, name: &str, args_json: &str) -> Result<Json, HostValue> {
        let name_c = CString::new(name).map_err(|_| {
            HostValue::from(Failure::new("HostCallError", "host name contains NUL"))
        })?;
        let args_c = CString::new(args_json).map_err(|_| {
            HostValue::from(Failure::new("HostCallError", "args contain NUL"))
        })?;
        let mut out = vec![0u8; HOST_RESULT_CAP];
        let n = (self.cb)(
            self.ctx,
            name_c.as_ptr(),
            args_c.as_ptr(),
            out.as_mut_ptr() as *mut c_char,
            out.len(),
        );
        if n < 0 {
            return Err(HostValue::from(Failure::new(
                "HostCallError",
                format!("host call {name} failed with code {n}"),
            )));
        }
        let n = n as usize;
        if n > out.len() {
            return Err(HostValue::from(Failure::new(
                "HostCallError",
                format!("host call {name} returned an oversized result"),
            )));
        }
        serde_json::from_slice(&out[..n]).map_err(|e| {
            HostValue::from(Failure::new(
                "HostCallError",
                format!("host call {name} returned invalid JSON: {e}"),
            ))
        })
    }
}

fn mail_namespace(bridge: HostBridge, mode: u32) -> Namespace {
    let methods: &'static [&'static str] = if mode == 1 {
        MAIL_METHODS_RULE
    } else {
        MAIL_METHODS_AGENT
    };
    Namespace::new(
        move |_path| {
            Ok(methods
                .iter()
                .map(|m| HostString::from(*m))
                .collect())
        },
        move |path| -> Resolved {
            let name = path
                .last()
                .map(|s| s.to_string_lossy().into_owned())
                .unwrap_or_default();
            if !methods.contains(&name.as_str()) {
                return Resolved::Missing(Failure::missing(format!("mail.{name} is not available")));
            }
            let bridge = bridge;
            let method = name.clone();
            Resolved::Function(HostFunction::new(move |args, _call| {
                let args_json = HostValue::Array(args.into_iter().map(Some).collect())
                    .to_json()
                    .unwrap_or(Json::Null);
                let args_text = serde_json::to_string(&args_json)
                    .unwrap_or_else(|_| "null".to_string());
                match bridge.call(&format!("mail.{method}"), &args_text) {
                    Ok(value) => Ok(HostValue::from_json(&value)),
                    Err(error) => Err(error),
                }
            }))
        },
    )
}

fn diagnostic_json(d: &psychoscript::Diagnostic) -> Json {
    serde_json::json!({
        "kind": d.kind.name(),
        "message": d.message_lossy(),
        "line": d.location.map(|(l, _)| l),
        "column": d.location.map(|(_, c)| c),
        "suggestions": d.suggestions_lossy(),
    })
}

fn run_inner(
    source: &str,
    input: &Json,
    host_cb: Option<HostCallback>,
    ctx: *mut c_void,
    mode: u32,
) -> String {
    let limits = Limits {
        timeout_ms: Some(2_000),
        max_output_bytes: Some(1_000_000),
        max_heap_bytes: Some(64 * 1024 * 1024),
        max_value_depth: Some(32),
        max_source_bytes: Some(128 * 1024),
        slice_ms: Some(50),
        ..Default::default()
    };

    let mut runtime = Runtime::make()
        .limits(limits)
        .clock(FixedClock::utc(0.0))
        .random(DisabledRandom::new("randomness is disabled in this runtime"));
    if let Some(cb) = host_cb {
        let bridge = HostBridge { ctx, cb };
        runtime = runtime.globals(move |_| {
            vec![("mail", HostValue::from(mail_namespace(bridge, mode)))]
        });
    }

    let options = ProgramOptions::new().bindings([("input", Data::from_json(input))]);
    let outcome = runtime.execute_with(source, &options);
    let logs = outcome.log_lines();
    let warnings: Vec<Json> = outcome.warnings.iter().map(diagnostic_json).collect();
    let response = match outcome.result {
        Ok(data) => serde_json::json!({
            "ok": true,
            "value": data.to_json(),
            "logs": logs,
            "warnings": warnings,
            "truncated": outcome.truncated,
        }),
        Err(diag) => serde_json::json!({
            "ok": false,
            "error": diagnostic_json(&diag),
            "logs": logs,
            "warnings": warnings,
        }),
    };
    response.to_string()
}

/// Runs `source` with `input` bound as the `input` global. If `host_cb` is
/// non-null, the `mail` namespace is available and calls `host_cb`.
///
/// Returns the number of bytes written to `out`, or:
/// - `-1` for invalid arguments / a panic at the boundary,
/// - `-2` if `out_cap` is too small.
/// The written JSON is `{"ok":true,...}` or `{"ok":false,"error":{...}}`.
#[unsafe(no_mangle)]
pub extern "C" fn ps_run(
    source: *const c_char,
    input_json: *const c_char,
    host_cb: Option<HostCallback>,
    ctx: *mut c_void,
    mode: u32,
    out: *mut c_char,
    out_cap: usize,
) -> isize {
    if source.is_null() || out.is_null() {
        return -1;
    }
    let source = match unsafe { CStr::from_ptr(source) }.to_str() {
        Ok(s) => s.to_string(),
        Err(_) => return -1,
    };
    let input_text = if input_json.is_null() {
        "null".to_string()
    } else {
        match unsafe { CStr::from_ptr(input_json) }.to_str() {
            Ok(s) => s.to_string(),
            Err(_) => return -1,
        }
    };
    let input: Json = match serde_json::from_str(&input_text) {
        Ok(v) => v,
        Err(e) => {
            let msg = serde_json::json!({
                "ok": false,
                "error": {"kind": "InvalidInput", "message": format!("input JSON: {e}")}
            })
            .to_string();
            return write_out(&msg, out, out_cap);
        }
    };

    let result = catch_unwind(AssertUnwindSafe(|| run_inner(&source, &input, host_cb, ctx, mode)));
    let text = match result {
        Ok(t) => t,
        Err(_) => serde_json::json!({
            "ok": false,
            "error": {"kind": "Panic", "message": "panic at the psychoscript boundary"}
        })
        .to_string(),
    };
    write_out(&text, out, out_cap)
}

fn write_out(text: &str, out: *mut c_char, out_cap: usize) -> isize {
    let bytes = text.as_bytes();
    if bytes.len() > out_cap {
        return -2;
    }
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), out as *mut u8, bytes.len());
    }
    bytes.len() as isize
}

#[unsafe(no_mangle)]
pub extern "C" fn ps_abi_version() -> u32 {
    1
}
