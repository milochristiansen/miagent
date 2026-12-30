#!/bin/sh
# End-to-end test for rate-limit backoff in the agent loop.
#
# A provider that answers 429 is telling the client to come back later. Before
# the backoff existed, the retry loop resent immediately: six attempts inside
# 24 ms, which only extends the penalty window, and the Retry-After the server
# named was never even read. These cases pin both behaviors down.
#
# Requires python3 and a built build/miagent.
set -eu

cd "$(dirname "$0")/.."
CLI="$PWD/build/miagent"
if [ ! -x "$CLI" ]; then
    echo "build the CLI first: make build/miagent" >&2
    exit 1
fi

TMP=$(mktemp -d)
SERVER_PIDS=""
cleanup() {
    for pid in $SERVER_PIDS; do kill "$pid" 2>/dev/null || true; done
    rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

# Mock servers must not hold this script's stdout open, or a caller reading the
# output through a pipe never sees EOF.
spawn_server() {
    MOCK_LIMIT_HITS="$1" MOCK_RETRY_AFTER="$2" \
        python3 tests/mock_models_server.py "$3" "$4" >/dev/null 2>&1 &
    SERVER_PIDS="$SERVER_PIDS $!"
}

fail() { echo "ratelimit_test: $*" >&2; exit 1; }

# start_server <name> <MOCK_LIMIT_HITS> <MOCK_RETRY_AFTER>
# Starts a mock provider whose /limited/ routes 429 until MOCK_LIMIT_HITS
# requests have been served. Sets PORT_<name> and LOG_<name>.
start_server() {
    name="$1"; hits="$2"; retry_after="$3"
    dir="$TMP/$name"
    mkdir -p "$dir/prompts"
    cp -r prompts/. "$dir/prompts/"
    log="$dir/calls.jsonl"
    portfile="$dir/port"
    spawn_server "$hits" "$retry_after" "$portfile" "$log"
    i=0
    while [ ! -s "$portfile" ]; do
        i=$((i + 1))
        [ "$i" -gt 100 ] && fail "mock provider ($name) did not start"
        sleep 0.1
    done
    port=$(cat "$portfile")
    cat > "$dir/models.json" <<JSON
{
  "version": 1,
  "providers": [{
    "id": "limited",
    "label": "Limited",
    "adapter": "openai-compatible",
    "endpoint": "http://127.0.0.1:$port/limited/v1",
    "api_key_env": "TEST_KEY",
    "models": [{"id": "m1", "context_max": 100000}]
  }]
}
JSON
    eval "DIR_$name=$dir LOG_$name=$log PORT_$name=$port"
}

# 1. A transient rate limit is survived: the turn waits, then succeeds.
start_server recover 2 1
dir="$DIR_recover"; log="$LOG_recover"
out=$(cd "$dir" && MIAGENT_CONFIG_DIR="$dir" TEST_KEY=k "$CLI" --model limited/m1 "hi" 2>&1) \
    || fail "turn should have survived two 429s: $out"
printf '%s\n' "$out" | grep -q "Hello after backoff" \
    || fail "turn did not complete after backoff: $out"
printf '%s\n' "$out" | grep -q "rate limited; retrying" \
    || fail "no retry note shown to the user: $out"

python3 - "$log" <<'PY' || exit 1
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
posts = [r for r in rows if r["path"].endswith("/responses")]
assert len(posts) == 3, f"expected 3 requests (2 failures + success), got {len(posts)}"
gaps = [posts[i + 1]["t"] - posts[i]["t"] for i in range(len(posts) - 1)]
# Retry-After: 1 means the gap is at least a second. Without the backoff both
# attempts landed in the same millisecond.
for g in gaps:
    assert g >= 0.9, f"retried after {g:.3f}s; Retry-After: 1 was not honored"
print(f"  recover: gaps {[round(g, 2) for g in gaps]}")
PY

# 2. A request the provider rejected outright is not retried. Resending the
# same bytes produces the same rejection, and a rate-limited provider is not
# the reason for it.
dir="$TMP/reject"
mkdir -p "$dir/prompts"
cp -r prompts/. "$dir/prompts/"
log="$dir/calls.jsonl"
spawn_server 1000 1 "$dir/port" "$log"
i=0
while [ ! -s "$dir/port" ]; do i=$((i + 1)); [ "$i" -gt 100 ] && fail "reject server did not start"; sleep 0.1; done
port=$(cat "$dir/port")
cat > "$dir/models.json" <<JSON
{
  "version": 1,
  "providers": [{
    "id": "rejecting",
    "label": "Rejecting",
    "adapter": "openai-compatible",
    "endpoint": "http://127.0.0.1:$port/reject/v1",
    "api_key_env": "TEST_KEY",
    "models": [{"id": "m1", "context_max": 100000}]
  }]
}
JSON
out=$(cd "$dir" && MIAGENT_CONFIG_DIR="$dir" TEST_KEY=k "$CLI" --model rejecting/m1 "hi" 2>&1) || true
printf '%s\n' "$out" | grep -q "model not found" || fail "rejection message was lost: $out"
python3 - "$log" <<'PY' || exit 1
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
posts = [r for r in rows if r["path"].endswith("/responses")]
assert len(posts) == 1, f"a rejected request must not be retried, saw {len(posts)} attempts"
PY

# 3. A rate limit that never clears gives up at the retry ceiling instead of
# hammering, and says so.
start_server forever 1000 1
dir="$DIR_forever"; log="$LOG_forever"
out=$(cd "$dir" && MIAGENT_CONFIG_DIR="$dir" TEST_KEY=k "$CLI" --model limited/m1 "hi" 2>&1) || true
printf '%s\n' "$out" | grep -q "retrying" || fail "no retry notes on a permanent 429: $out"

python3 - "$log" <<'PY' || exit 1
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
posts = [r for r in rows if r["path"].endswith("/responses")]
# The version this test was written to guard against sent six requests in
# 24 ms. Spacing them out is the fix; the count is unchanged by design.
assert len(posts) == 6, f"expected 6 attempts (1 + MAX_MODEL_RETRIES), got {len(posts)}"
span = posts[-1]["t"] - posts[0]["t"]
assert span >= 4.0, f"6 attempts spanned only {span:.3f}s; backoff is not being applied"
print(f"  forever: {len(posts)} attempts over {span:.1f}s")
PY

# 4. A server asking for an hour out is telling us the quota is spent, not that
# a retry will land. The turn reports it instead of sitting through five
# backoffs.
start_server hour 1000 3600
dir="$DIR_hour"; log="$LOG_hour"
out=$(cd "$dir" && MIAGENT_CONFIG_DIR="$dir" TEST_KEY=k "$CLI" --model limited/m1 "hi" 2>&1) || true
printf '%s\n' "$out" | grep -q "provider asked to retry in 1h" \
    || fail "long Retry-After should give up with the wait named: $out"
python3 - "$log" <<'PY' || exit 1
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
posts = [r for r in rows if r["path"].endswith("/responses")]
assert len(posts) == 1, f"expected a single attempt, got {len(posts)}"
PY

echo "ratelimit_test: ok"
