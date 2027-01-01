#!/usr/bin/env bash
# Automated test suite for Claude Code status line and self-learning usage estimator.
# Uses synthetic fixtures only; writes to a temporary directory.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATUSLINE="${SCRIPT_DIR}/statusline-command.sh"
CLI="${SCRIPT_DIR}/claude-usage"
TMP_ROOT=$(mktemp -d 2>/dev/null || mktemp -d -t 'claude-usage-test')
trap 'rm -rf "$TMP_ROOT"' EXIT

PASS=0
FAIL=0
BASE_NOW=1767260000

strip_ansi() {
  sed $'s/\x1b\\[[0-9;]*m//g'
}

assert_contains() {
  local name="$1" haystack="$2" needle="$3"
  if printf '%s' "$haystack" | grep -qF "$needle"; then
    PASS=$(( PASS + 1 ))
    printf '  PASS: %s\n' "$name"
  else
    FAIL=$(( FAIL + 1 ))
    printf '  FAIL: %s\n    expected substring: %s\n    got:\n%s\n' "$name" "$needle" "$haystack"
  fi
}

assert_not_contains() {
  local name="$1" haystack="$2" needle="$3"
  if printf '%s' "$haystack" | grep -qF "$needle"; then
    FAIL=$(( FAIL + 1 ))
    printf '  FAIL: %s\n    unexpected substring: %s\n    got:\n%s\n' "$name" "$needle" "$haystack"
  else
    PASS=$(( PASS + 1 ))
    printf '  PASS: %s\n' "$name"
  fi
}

assert_eq() {
  local name="$1" got="$2" exp="$3"
  if [ "$got" = "$exp" ]; then
    PASS=$(( PASS + 1 ))
    printf '  PASS: %s\n' "$name"
  else
    FAIL=$(( FAIL + 1 ))
    printf '  FAIL: %s (expected "%s", got "%s")\n' "$name" "$exp" "$got"
  fi
}

new_env() {
  local d="${TMP_ROOT}/$1"
  mkdir -p "$d"
  printf '%s' "$d"
}

run_sl() {
  local dir="$1" now="$2" json="$3"
  printf '%s' "$json" | CLAUDE_USAGE_DIR="$dir" CLAUDE_USAGE_NOW="$now" bash "$STATUSLINE" | strip_ansi
}

printf 'Running Claude status line test suite...\n\n'

# 1. Whole and fractional percentages + separate 5h/week lines + context tokens left
echo '[1] Whole & fractional percentages and display layout'
D=$(new_env "t1")
R5=$(( BASE_NOW + 12000 ))
R7=$(( BASE_NOW + 316800 ))
OUT=$(run_sl "$D" "$BASE_NOW" "{\"session_id\":\"s1\",\"model\":{\"id\":\"claude-opus-4-6\",\"display_name\":\"Opus\"},\"workspace\":{\"current_dir\":\"/tmp/project\"},\"context_window\":{\"used_percentage\":35,\"context_window_size\":200000},\"rate_limits\":{\"five_hour\":{\"used_percentage\":20,\"resets_at\":$R5},\"seven_day\":{\"used_percentage\":11.5,\"resets_at\":$R7}},\"cost\":{\"total_duration_ms\":2760000,\"total_lines_added\":56,\"total_lines_removed\":1},\"effort\":{\"level\":\"medium\"},\"prompt_cache\":{\"warm\":true,\"expires_at\":$(( BASE_NOW + 2520 ))}}")
assert_contains "ctx percentage and tokens left" "$OUT" "ctx 35% (130K left)"
assert_contains "5h separate line with left and used" "$OUT" "5h   ████████░░ 80% left (20% used) · Learning…"
assert_contains "week fractional percentage preserved" "$OUT" "week █████████░ 88.5% left (11.5% used) · Learning…"
assert_contains "effort preserved" "$OUT" "effort medium"
assert_contains "cache warm preserved" "$OUT" "cache 42m"
assert_not_contains "no 1,000,000 quota points" "$OUT" "1,000,000"

# 2. Missing rate limit fields (API key mode)
echo '[2] Missing rate limits'
D=$(new_env "t2")
OUT=$(run_sl "$D" "$BASE_NOW" '{"session_id":"s2","model":{"display_name":"Sonnet"},"workspace":{"current_dir":"/tmp/app"},"context_window":{"used_percentage":10,"context_window_size":200000}}')
assert_contains "line 1 still rendered" "$OUT" "Sonnet"
assert_not_contains "5h line omitted" "$OUT" "5h  "
assert_not_contains "week line omitted" "$OUT" "week "

# 3. Zero usage and exhausted limits
echo '[3] Zero usage and exhausted limits'
D=$(new_env "t3")
OUT=$(run_sl "$D" "$BASE_NOW" "{\"session_id\":\"s3\",\"model\":{\"display_name\":\"Opus\"},\"rate_limits\":{\"five_hour\":{\"used_percentage\":0,\"resets_at\":$R5},\"seven_day\":{\"used_percentage\":100,\"resets_at\":$R7}}}")
assert_contains "0% used shows 100% left" "$OUT" "100% left (0% used) · Learning…"
assert_contains "100% used shows exhausted" "$OUT" "0% left (100% used) · 0 tokens left"

# 4. Repeated refreshes do not double-count
echo '[4] Repeated refreshes idempotency'
D=$(new_env "t4")
PAYLOAD="{\"session_id\":\"s4\",\"model\":{\"id\":\"claude-opus-4-6\",\"display_name\":\"Opus\"},\"context_window\":{\"used_percentage\":20,\"context_window_size\":200000,\"current_usage\":{\"input_tokens\":1000,\"output_tokens\":200,\"cache_creation_input_tokens\":500,\"cache_read_input_tokens\":8000}},\"rate_limits\":{\"five_hour\":{\"used_percentage\":5,\"resets_at\":$R5},\"seven_day\":{\"used_percentage\":10,\"resets_at\":$R7}}}"
run_sl "$D" "$BASE_NOW" "$PAYLOAD" >/dev/null
run_sl "$D" "$(( BASE_NOW + 10 ))" "$PAYLOAD" >/dev/null
OUT=$(run_sl "$D" "$(( BASE_NOW + 20 ))" "$PAYLOAD")
IN_TOT=$(jq -r '.account_totals.input' "$D/state.json" | tr -d '\r')
OUT_TOT=$(jq -r '.account_totals.output' "$D/state.json" | tr -d '\r')
assert_eq "input counted once across 3 refreshes" "$IN_TOT" "1000"
assert_eq "output counted once across 3 refreshes" "$OUT_TOT" "200"
assert_contains "session line displays tokens" "$OUT" "Session: 1K in · 200 out · 8.5K cached · Last turn: +1.7K"

# 5. Transcript deduplication + subagent tracking
echo '[5] Transcript deduplication and subagent accounting'
D=$(new_env "t5")
TX_DIR="${TMP_ROOT}/tx5"
mkdir -p "${TX_DIR}/sess5/subagents"
TX_MAIN="${TX_DIR}/sess5.jsonl"
TX_SUB="${TX_DIR}/sess5/subagents/agent-1.jsonl"
cat > "$TX_MAIN" <<'EOF'
{"type":"user","message":{"role":"user","content":"secret prompt must not be stored"}}
{"type":"assistant","timestamp":"2026-01-01T10:00:00Z","message":{"id":"msg_1","role":"assistant","model":"claude-opus-4-6","usage":{"input_tokens":500,"output_tokens":100,"cache_creation_input_tokens":200,"cache_read_input_tokens":3000}}}
{"type":"assistant","timestamp":"2026-01-01T10:00:01Z","message":{"id":"msg_1","role":"assistant","model":"claude-opus-4-6","usage":{"input_tokens":500,"output_tokens":100,"cache_creation_input_tokens":200,"cache_read_input_tokens":3000}}}
EOF
cat > "$TX_SUB" <<'EOF'
{"type":"assistant","isSidechain":true,"timestamp":"2026-01-01T10:00:02Z","message":{"id":"msg_sub_1","role":"assistant","model":"claude-opus-4-6","usage":{"input_tokens":300,"output_tokens":50,"cache_creation_input_tokens":0,"cache_read_input_tokens":1000}}}
EOF
TX_PAYLOAD="{\"session_id\":\"sess5\",\"transcript_path\":\"$TX_MAIN\",\"model\":{\"id\":\"claude-opus-4-6\",\"display_name\":\"Opus\"},\"rate_limits\":{\"seven_day\":{\"used_percentage\":10,\"resets_at\":$R7}}}"
run_sl "$D" "$BASE_NOW" "$TX_PAYLOAD" >/dev/null
run_sl "$D" "$(( BASE_NOW + 5 ))" "$TX_PAYLOAD" >/dev/null
IN_TOT=$(jq -r '.account_totals.input' "$D/state.json" | tr -d '\r')
CR_TOT=$(jq -r '.account_totals.cache_read' "$D/state.json" | tr -d '\r')
assert_eq "deduped main + subagent input" "$IN_TOT" "800"
assert_eq "deduped main + subagent cache_read" "$CR_TOT" "4000"
assert_not_contains "no prompt content stored in state" "$(cat "$D/state.json")" "secret prompt"

# 6. Context compaction (counter decrease does not double count or go negative)
echo '[6] Context compaction handling'
D=$(new_env "t6")
run_sl "$D" "$BASE_NOW" '{"session_id":"s6","model":{"display_name":"Opus"},"context_window":{"total_input_tokens":50000,"total_output_tokens":5000}}' >/dev/null
run_sl "$D" "$(( BASE_NOW + 30 ))" '{"session_id":"s6","model":{"display_name":"Opus"},"context_window":{"total_input_tokens":12000,"total_output_tokens":1000}}' >/dev/null
IN_TOT=$(jq -r '.account_totals.input' "$D/state.json" | tr -d '\r')
assert_eq "compaction does not subtract or duplicate" "$IN_TOT" "50000"

# 7. Concurrent sessions contributing to shared weekly window
echo '[7] Concurrent sessions'
D=$(new_env "t7")
run_sl "$D" "$BASE_NOW" "{\"session_id\":\"a\",\"model\":{\"id\":\"claude-opus-4-6\",\"display_name\":\"Opus\"},\"context_window\":{\"current_usage\":{\"input_tokens\":10000,\"output_tokens\":0,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0}},\"rate_limits\":{\"seven_day\":{\"used_percentage\":10,\"resets_at\":$R7}}}" >/dev/null
run_sl "$D" "$(( BASE_NOW + 5 ))" "{\"session_id\":\"b\",\"model\":{\"id\":\"claude-opus-4-6\",\"display_name\":\"Opus\"},\"context_window\":{\"current_usage\":{\"input_tokens\":15000,\"output_tokens\":0,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0}},\"rate_limits\":{\"seven_day\":{\"used_percentage\":10,\"resets_at\":$R7}}}" >/dev/null
IN_TOT=$(jq -r '.account_totals.input' "$D/state.json" | tr -d '\r')
assert_eq "both sessions summed cleanly" "$IN_TOT" "25000"

# 8. Self-learning accuracy against known synthetic pattern (50K input tokens per 1%)
echo '[8] Self-learning estimation accuracy'
D=$(new_env "t8")
# Start at 10% used
run_sl "$D" "$BASE_NOW" "{\"session_id\":\"s8\",\"model\":{\"id\":\"claude-opus-4-6\",\"display_name\":\"Opus\"},\"effort\":{\"level\":\"medium\"},\"context_window\":{\"current_usage\":{\"input_tokens\":100,\"output_tokens\":0,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0}},\"rate_limits\":{\"seven_day\":{\"used_percentage\":10,\"resets_at\":$R7},\"five_hour\":{\"used_percentage\":10,\"resets_at\":$R5}}}" >/dev/null
# Feed 3 clean observations of +2% each with 100,000 input tokens (= 50,000 tokens per 1%)
for i in 1 2 3; do
  PCT=$(( 10 + i * 2 ))
  TOK=$(( 100000 + i ))
  OUT=$(run_sl "$D" "$(( BASE_NOW + i * 60 ))" "{\"session_id\":\"s8\",\"model\":{\"id\":\"claude-opus-4-6\",\"display_name\":\"Opus\"},\"effort\":{\"level\":\"medium\"},\"context_window\":{\"current_usage\":{\"input_tokens\":$TOK,\"output_tokens\":0,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0}},\"rate_limits\":{\"seven_day\":{\"used_percentage\":$PCT,\"resets_at\":$R7},\"five_hour\":{\"used_percentage\":$PCT,\"resets_at\":$R5}}}")
done
# At 16% used (84% left) * 50K/1% = ~4.2M tokens left!
assert_contains "learned weekly estimate ~4.2M" "$OUT" "week ████████░░ 84% left (16% used) · ~4.2M tokens left"
assert_contains "learned 5h estimate ~4.2M" "$OUT" "5h   ████████░░ 84% left (16% used) · ~4.2M tokens left"

# 9. Window reset (five-hour and weekly) & percentage decrease
echo '[9] Quota window reset'
NEW_R5=$(( R5 + 18000 ))
OUT=$(run_sl "$D" "$(( BASE_NOW + 600 ))" "{\"session_id\":\"s8\",\"model\":{\"id\":\"claude-opus-4-6\",\"display_name\":\"Opus\"},\"effort\":{\"level\":\"medium\"},\"context_window\":{\"current_usage\":{\"input_tokens\":5000,\"output_tokens\":0,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0}},\"rate_limits\":{\"five_hour\":{\"used_percentage\":1,\"resets_at\":$NEW_R5},\"seven_day\":{\"used_percentage\":16,\"resets_at\":$R7}}}")
OBS_LINES=$(wc -l < "$D/observations.jsonl" | tr -d ' \r\n')
assert_eq "reset did not emit bogus observation (still 6 total: 3x5h + 3x7d)" "$OBS_LINES" "6"
assert_contains "after reset shows 99% left with learned est" "$OUT" "5h   ██████████ 99% left (1% used) · ~"

# 10. External / unexplained usage flagged and excluded
echo '[10] External / unexplained usage detection'
run_sl "$D" "$(( BASE_NOW + 700 ))" "{\"session_id\":\"s8\",\"model\":{\"id\":\"claude-opus-4-6\",\"display_name\":\"Opus\"},\"effort\":{\"level\":\"medium\"},\"context_window\":{\"current_usage\":{\"input_tokens\":5000,\"output_tokens\":0,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0}},\"rate_limits\":{\"seven_day\":{\"used_percentage\":25,\"resets_at\":$R7}}}" >/dev/null
EXT_FLAG=$(tail -n 1 "$D/observations.jsonl" | jq -r '.suspicious' | tr -d '\r')
assert_eq "unexplained jump flagged as external_usage" "$EXT_FLAG" "external_usage"
WEEK_RATE=$(jq -r '.windows.seven_day.global.raw_tokens_per_pct' "$D/estimates.json" | tr -d '\r')
assert_eq "external usage excluded from estimate (50018 preserved)" "$WEEK_RATE" "50018"

# 11. Model switching tracked separately
echo '[11] Model switching'
run_sl "$D" "$(( BASE_NOW + 800 ))" "{\"session_id\":\"s8\",\"model\":{\"id\":\"claude-sonnet-4-5\",\"display_name\":\"Sonnet\"},\"effort\":{\"level\":\"low\"},\"context_window\":{\"current_usage\":{\"input_tokens\":2000,\"output_tokens\":0,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0}},\"rate_limits\":{\"seven_day\":{\"used_percentage\":25,\"resets_at\":$R7}}}" >/dev/null
S_MODEL=$(jq -r '.sessions.s8.model' "$D/state.json" | tr -d '\r')
assert_eq "model switched to sonnet in state" "$S_MODEL" "sonnet"

# 12. Corrupted state recovery
echo '[12] Corrupted state recovery'
D=$(new_env "t12")
printf '{not valid json!!!' > "$D/state.json"
OUT=$(run_sl "$D" "$BASE_NOW" "{\"session_id\":\"s12\",\"model\":{\"display_name\":\"Opus\"},\"rate_limits\":{\"five_hour\":{\"used_percentage\":25,\"resets_at\":$R5}}}")
assert_contains "recovers and renders status line" "$OUT" "5h   ████████░░ 75% left (25% used)"
if [ -f "$D/state.json.corrupt" ]; then
  PASS=$(( PASS + 1 )); printf '  PASS: corrupt state backed up\n'
else
  FAIL=$(( FAIL + 1 )); printf '  FAIL: corrupt state backup missing\n'
fi

# 13. Task tracking CLI (start, status, stop, inspect, reset)
echo '[13] Task tracking CLI (claude-usage)'
D=$(new_env "t13")
# Seed learned estimate by copying t8 estimates and state baseline
cp "$TMP_ROOT/t8/estimates.json" "$D/estimates.json"
cp "$TMP_ROOT/t8/observations.jsonl" "$D/observations.jsonl"
run_sl "$D" "$BASE_NOW" "{\"session_id\":\"tk\",\"model\":{\"id\":\"claude-opus-4-6\",\"display_name\":\"Opus\"},\"effort\":{\"level\":\"medium\"},\"context_window\":{\"current_usage\":{\"input_tokens\":1000,\"output_tokens\":100,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0}},\"rate_limits\":{\"five_hour\":{\"used_percentage\":10,\"resets_at\":$R5},\"seven_day\":{\"used_percentage\":20,\"resets_at\":$R7}}}" >/dev/null

START_OUT=$(CLAUDE_USAGE_DIR="$D" CLAUDE_USAGE_NOW="$BASE_NOW" bash "$CLI" start "Implement authentication")
assert_contains "task start" "$START_OUT" "Started task: Implement authentication"

# Simulate token usage during task
run_sl "$D" "$(( BASE_NOW + 600 ))" "{\"session_id\":\"tk\",\"model\":{\"id\":\"claude-opus-4-6\",\"display_name\":\"Opus\"},\"effort\":{\"level\":\"medium\"},\"context_window\":{\"current_usage\":{\"input_tokens\":25000,\"output_tokens\":2000,\"cache_creation_input_tokens\":5000,\"cache_read_input_tokens\":40000}},\"rate_limits\":{\"five_hour\":{\"used_percentage\":11,\"resets_at\":$R5},\"seven_day\":{\"used_percentage\":20,\"resets_at\":$R7}}}" >/dev/null

STATUS_OUT=$(CLAUDE_USAGE_DIR="$D" CLAUDE_USAGE_NOW="$(( BASE_NOW + 1440 ))" bash "$CLI" status)
assert_contains "task status name" "$STATUS_OUT" "Task: Implement authentication"
assert_contains "task status duration" "$STATUS_OUT" "Duration: 24m"
assert_contains "task status input" "$STATUS_OUT" "Input: 25,000"
assert_contains "task status output" "$STATUS_OUT" "Output: 2,000"
assert_contains "task status direct observed 5h" "$STATUS_OUT" "Observed five-hour change: 1% (direct)"
assert_contains "task status model weekly estimate" "$STATUS_OUT" "Estimated weekly consumption: ~"

STOP_OUT=$(CLAUDE_USAGE_DIR="$D" CLAUDE_USAGE_NOW="$(( BASE_NOW + 1500 ))" bash "$CLI" stop)
assert_contains "task stop confirmation" "$STOP_OUT" "Stopped task."

INSPECT_OUT=$(CLAUDE_USAGE_DIR="$D" bash "$CLI" inspect)
assert_contains "inspect shows observations" "$INSPECT_OUT" "Observations stored: 7"

CLAUDE_USAGE_DIR="$D" bash "$CLI" reset --estimates-only --yes >/dev/null
if [ ! -f "$D/estimates.json" ] && [ -f "$D/tasks.jsonl" ]; then
  PASS=$(( PASS + 1 )); printf '  PASS: reset --estimates-only keeps tasks\n'
else
  FAIL=$(( FAIL + 1 )); printf '  FAIL: reset --estimates-only behavior wrong\n'
fi

printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
