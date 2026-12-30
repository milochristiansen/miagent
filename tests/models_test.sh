#!/bin/sh
# End-to-end smoke test for models.json, the OpenAI-compatible adapter, and the
# OpenCode Go adapter (discovery, session header, User-Agent). Requires python3
# and a built build/miagent.
set -eu

cd "$(dirname "$0")/.."
CLI="$PWD/build/miagent"
if [ ! -x "$CLI" ]; then
    echo "build the CLI first: make build/miagent" >&2
    exit 1
fi

TMP=$(mktemp -d)
SERVER_PID=""
cleanup() {
    [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
    rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

mkdir -p "$TMP/local/prompts" "$TMP/go/prompts"
cp -r prompts/. "$TMP/local/prompts/"
cp -r prompts/. "$TMP/go/prompts/"

python3 tests/mock_models_server.py "$TMP/port" "$TMP/calls.jsonl" &
SERVER_PID=$!
i=0
while [ ! -s "$TMP/port" ]; do
    i=$((i + 1))
    [ "$i" -gt 50 ] && { echo "mock provider did not start" >&2; exit 1; }
    sleep 0.1
done
PORT=$(cat "$TMP/port")

cat > "$TMP/local/models.json" <<JSON
{
  "version": 1,
  "providers": [{
    "id": "local",
    "label": "Local",
    "adapter": "openai-compatible",
    "endpoint": "http://127.0.0.1:$PORT/v1",
    "api_key_env": "TEST_LOCAL_KEY",
    "models": [{"id": "m1", "context_max": 10000, "efforts": ["low", "high"]}]
  }]
}
JSON

cat > "$TMP/go/models.json" <<JSON
{
  "version": 1,
  "providers": [{
    "id": "opencode-go",
    "label": "OpenCode Go",
    "adapter": "opencode-go",
    "endpoint": "http://127.0.0.1:$PORT/inference/go",
    "api_key_env": "TEST_GO_KEY",
    "user_agent": "TestClient/9.9"
  }]
}
JSON

# 1. OpenAI-compatible Responses turn.
export XDG_CACHE_HOME="$TMP/cache"
out=$(cd "$TMP/local" && MIAGENT_CONFIG_DIR="$TMP/local" TEST_LOCAL_KEY=sk-local \
    "$CLI" --model local/m1 --effort high "say hi" 2>&1)
printf '%s\n' "$out" | grep -q "Hello from responses" || { echo "responses turn failed: $out" >&2; exit 1; }
printf '%s\n' "$out" | grep -q "context: 5 / 10,000 tokens" || { echo "context max not applied: $out" >&2; exit 1; }

# 2. OpenCode Go discovery refresh.
out=$(cd "$TMP/go" && MIAGENT_CONFIG_DIR="$TMP/go" TEST_GO_KEY=sk-go "$CLI" "/models refresh" 2>&1)
printf '%s\n' "$out" | grep -q "gpt-5.6-luna" || { echo "discovery missing Luna: $out" >&2; exit 1; }
printf '%s\n' "$out" | grep -q "glm-5.3" || { echo "discovery missing GLM: $out" >&2; exit 1; }
printf '%s\n' "$out" | grep -q "decision-1" && { echo "decision model leaked into catalog" >&2; exit 1; }
[ -f "$XDG_CACHE_HOME/miagent/models/opencode-go.json" ] || { echo "discovery cache not written" >&2; exit 1; }

# 3. OpenCode Go inference goes to the Responses endpoint for every model,
# including one whose catalog api map only advertises chat-completions, plus
# the required headers.
out=$(cd "$TMP/go" && MIAGENT_CONFIG_DIR="$TMP/go" TEST_GO_KEY=sk-go \
    "$CLI" --model opencode-go/glm-5.3 "hi" 2>&1)
printf '%s\n' "$out" | grep -q "Hello from responses" || { echo "go responses turn (chat-only model) failed: $out" >&2; exit 1; }
out=$(cd "$TMP/go" && MIAGENT_CONFIG_DIR="$TMP/go" TEST_GO_KEY=sk-go \
    "$CLI" --model opencode-go/gpt-5.6-luna --effort high "hi" 2>&1)
printf '%s\n' "$out" | grep -q "Hello from responses" || { echo "go responses turn failed: $out" >&2; exit 1; }

python3 - "$TMP/calls.jsonl" <<'PY'
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
local = [c for c in calls if c["path"] == "/v1/responses"]
assert local, "no local responses request"
h = local[0]["headers"]
assert h.get("authorization") == "Bearer sk-local", h
assert h.get("content-type") == "application/json", h
body = json.loads(local[0]["body"])
assert body["model"] == "m1" and body["stream"] is True, body
assert body.get("reasoning", {}).get("effort") == "high", body
# The system prompt must ride along: the Responses API carries it as
# `instructions`, which is the only way SYSTEM.md reaches the model.
assert body.get("instructions"), body

models = [c for c in calls if c["path"] == "/inference/go/v1/models"]
assert models, "no go model list request"
for c in models:
    assert c["headers"].get("authorization") == "Bearer sk-go", c["headers"]
    assert c["headers"].get("user-agent") == "TestClient/9.9", c["headers"]
    assert "x-opencode-session" not in c["headers"], c["headers"]

inference = [c for c in calls if c["path"].startswith("/inference/go/openai/v1/")]
assert {c["path"] for c in inference} == {"/inference/go/openai/v1/responses"}, inference
sessions = set()
for c in inference:
    h = c["headers"]
    assert h.get("user-agent") == "TestClient/9.9", h
    assert h.get("authorization") == "Bearer sk-go", h
    sess = h.get("x-opencode-session")
    assert sess and sess.startswith("ms-"), h
    sessions.add(sess)
assert len(sessions) == 1, sessions  # stable session id within one conversation
PY

echo "models_test: ok"
