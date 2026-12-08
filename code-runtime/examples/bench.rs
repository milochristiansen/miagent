use std::ffi::{c_char, c_void, CString};
use std::time::Instant;

use ps_runtime::{ps_run, HostCallback};

extern "C" fn host(
    _ctx: *mut c_void,
    _name: *const c_char,
    _args_json: *const c_char,
    out: *mut c_char,
    out_cap: usize,
) -> isize {
    let text = r#"{"id":"sarah-contract","messages":3}"#;
    let bytes = text.as_bytes();
    if bytes.len() > out_cap {
        return -2;
    }
    unsafe { std::ptr::copy_nonoverlapping(bytes.as_ptr(), out as *mut u8, bytes.len()) };
    bytes.len() as isize
}

fn run(source: &CString, input: &CString, cb: Option<HostCallback>, mode: u32, out: &mut [u8]) -> isize {
    ps_run(
        source.as_ptr(),
        input.as_ptr(),
        cb,
        std::ptr::null_mut(),
        mode,
        out.as_mut_ptr() as *mut c_char,
        out.len(),
    )
}

fn bench(label: &str, source: &str, input: &str, cb: Option<HostCallback>, mode: u32, iterations: usize) {
    let source = CString::new(source).unwrap();
    let input = CString::new(input).unwrap();
    let mut out = vec![0u8; 1 << 20];
    for _ in 0..100 {
        assert!(run(&source, &input, cb, mode, &mut out) > 0);
    }
    let mut samples = Vec::with_capacity(iterations);
    let start = Instant::now();
    for _ in 0..iterations {
        let t = Instant::now();
        let n = run(&source, &input, cb, mode, &mut out);
        assert!(n > 0);
        samples.push(t.elapsed());
    }
    let total = start.elapsed();
    samples.sort();
    let avg = total / iterations as u32;
    let p50 = samples[samples.len() / 2];
    let p95 = samples[samples.len() * 95 / 100];
    let p99 = samples[samples.len() * 99 / 100];
    println!(
        "{label}: {iterations} runs, avg {:?}, p50 {:?}, p95 {:?}, p99 {:?}, total {:?}",
        avg, p50, p95, p99, total
    );
}

fn main() {
    let rule = r#"
        const m = input;
        if (m.from === "buildkite" && m.subject.includes("Deploy failed")) {
          return { priority: "urgent", labels: ["ops"], notify: true };
        }
        return null;
    "#;
    let code = r#"
        const t = await mail.getThread("sarah-contract");
        return { id: t.id, messages: t.messages };
    "#;
    bench("stored-rule (compile+run)", rule, r#"{"from":"buildkite","subject":"Deploy failed: api"}"#, None, 1, 1000);
    bench("code-mode (1 host call)", code, r#"{}"#, Some(host), 0, 1000);
    let body = "x".repeat(4000);
    let input = serde_json::json!({
        "from": "buildkite",
        "subject": "Deploy failed: api-gateway / prod",
        "body": body
    }).to_string();
    let realistic = r#"
        const m = input;
        if (m.from === "buildkite" && m.subject.includes("Deploy failed")) {
          if (m.body.includes("prod")) {
            return { priority: "urgent", labels: ["ops"], notify: true, reason: "prod deploy" };
          }
          return { priority: "normal", notify: false };
        }
        return null;
    "#;
    bench("stored-rule (4KB input)", realistic, &input, None, 1, 1000);
    let code2 = r#"
        const t = await mail.getThread("sarah-contract");
        const d = await mail.draftReply(t.id, { body: "ok" });
        return { id: t.id, draftId: d.id };
    "#;
    bench("code-mode (2 host calls)", code2, r#"{}"#, Some(host), 0, 1000);
}
