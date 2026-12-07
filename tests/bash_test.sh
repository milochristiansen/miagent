#!/bin/sh
# Exercise the bundled bash TGI tool directly: schema shape, multi-line
# scripts, the `script` argument, exit codes, stderr, and attachment output.
# Skips when jq or bwrap is unavailable.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
TOOL="$ROOT/tools/bash"

if ! command -v jq >/dev/null 2>&1; then
    echo "bash_test: skipped (jq not found)" >&2
    exit 0
fi
if ! command -v bwrap >/dev/null 2>&1; then
    echo "bash_test: skipped (bwrap not found)" >&2
    exit 0
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT INT TERM
PROJECT="$TMP/project"
mkdir -p "$PROJECT" "$TMP/home" "$TMP/attach"

export HOME="$TMP/home"
unset MIAGENT_BASH_RW TGI_ATTACHMENT_DIR TGI_TOOL 2>/dev/null || true

fail() {
    echo "bash_test: $*" >&2
    exit 1
}

run() {
    ( cd "$PROJECT" && TGI_METHOD=INVOKE "$TOOL" )
}

run_with_attach() {
    ( cd "$PROJECT" && TGI_ATTACHMENT_DIR="$TMP/attach" TGI_METHOD=INVOKE "$TOOL" )
}

echo "== schema"
SCHEMA=$( cd "$PROJECT" && TGI_METHOD=SCHEMA "$TOOL" )
printf '%s' "$SCHEMA" | jq -e '.name == "bash"' >/dev/null || fail "wrong tool name"
printf '%s' "$SCHEMA" | jq -e '.parameters.properties.script.type == "string"' >/dev/null ||
    fail "missing script parameter"
printf '%s' "$SCHEMA" | jq -e '.parameters.required == ["script"]' >/dev/null ||
    fail "schema should require script"

echo "== multi-line script"
SCRIPT=$(cat <<'SCRIPT_BODY'
set -eu
greet() { printf 'hello %s\n' "$1"; }
greet world
for i in 1 2 3; do
    printf 'n=%s\n' "$i"
done
cat <<'TEXT'
heredoc works
TEXT
SCRIPT_BODY
)
OUT=$(jq -cn --arg script "$SCRIPT" '{script: $script}' | run)
EXPECTED=$(printf 'hello world\nn=1\nn=2\nn=3\nheredoc works')
[ "$OUT" = "$EXPECTED" ] || fail "wrong multi-line output: $OUT"

echo "== command argument is rejected"
set +e
OUT=$(jq -cn --arg command 'echo legacy' '{command: $command}' |
    run 2>"$TMP/command-stderr")
RC=$?
set -e
[ "$RC" -eq 2 ] || fail "expected exit 2 for command argument, got $RC"
[ -z "$OUT" ] || fail "command argument should not execute: $OUT"
grep -q "missing or empty 'script'" "$TMP/command-stderr" ||
    fail "command rejection error missing: $(cat "$TMP/command-stderr")"

echo "== exit code and stderr stay separate"
set +e
OUT=$(jq -cn --arg script 'echo out; echo err >&2; exit 7' '{script: $script}' |
    run 2>"$TMP/stderr")
RC=$?
set -e
[ "$RC" -eq 7 ] || fail "expected exit 7, got $RC"
[ "$OUT" = "out" ] || fail "wrong stdout: $OUT"
[ "$(cat "$TMP/stderr")" = "err" ] || fail "wrong stderr: $(cat "$TMP/stderr")"

echo "== attachments"
OUT=$(jq -cn --arg script 'printf "attached\n" > "$TGI_ATTACHMENT_DIR/result.txt"' \
    '{script: $script}' | run_with_attach)
[ -z "$OUT" ] || fail "unexpected output writing attachment: $OUT"
[ -f "$TMP/attach/result.txt" ] || fail "attachment was not written"
[ "$(cat "$TMP/attach/result.txt")" = "attached" ] || fail "wrong attachment contents"

echo "== missing arguments"
set +e
ERR=$(printf '{}' | run 2>&1 >/dev/null)
RC=$?
set -e
[ "$RC" -eq 2 ] || fail "expected exit 2 for missing args, got $RC"
printf '%s' "$ERR" | grep -q 'script' || fail "missing-argument error should mention script: $ERR"

echo "== malformed JSON"
set +e
ERR=$(printf '{bad' | run 2>&1 >/dev/null)
RC=$?
set -e
[ "$RC" -eq 2 ] || fail "expected exit 2 for malformed JSON, got $RC"
printf '%s' "$ERR" | grep -q 'valid JSON' || fail "malformed-JSON error missing: $ERR"

echo "bash_test: ok"
