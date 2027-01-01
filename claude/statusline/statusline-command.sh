#!/usr/bin/env bash
# Claude Code status line with self-learning local token usage estimation.
# Reads the session JSON on stdin. Local only: no network, no telemetry, no usage.
#   line 1: model │ folder │ git branch (* = uncommitted changes) │ context used (tokens left)
#   line 2: 5h   bar XX% left (YY% used) · ~ZZZ tokens left / Learning… · resets in ... [pace warn]
#   line 3: week bar XX% left (YY% used) · ~ZZZ tokens left / Learning… · resets in ... [pace warn]
#   line 4: Session: X in · Y out · Z cached · Last turn: +W
#   line 5: session length │ lines added/removed │ effort level │ prompt cache time left
# Needs bash and jq. Optional companion: usage-engine.jq (same directory).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE_JQ="${SCRIPT_DIR}/usage-engine.jq"
TRACKER_DIR="${CLAUDE_USAGE_DIR:-${HOME}/.claude/usage-tracker}"

# Normalize Windows paths passed by Git Bash when invoking native jq.exe.
to_jq_path() {
  local p="$1"
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -m "$p" 2>/dev/null || printf '%s' "$p"
  else
    printf '%s' "$p"
  fi
}

input=$(cat)
now="${CLAUDE_USAGE_NOW:-$(date +%s)}"
now=${now%.*}

# Parse display and tracking fields in one jq call. \x1f preserves empty fields.
IFS=$'\x1f' read -r model model_id dir session_id transcript_path ctx ctx_rem ctx_size \
  u5 r5 u7 r7 dur_ms added removed effort cwarm cexp cost_usd \
  tot_in tot_out cu_in cu_out cu_cc cu_cr < <(
  printf '%s' "$input" | jq -r '
  def pct:
    if . == null then ""
    else (try tonumber catch null) | if . == null or isnan or isinfinite then "" elif . < 0 then 0 elif . > 100 then 100 else . end
    end;
  def num:
    if . == null then ""
    else (try tonumber catch null) | if . == null or isnan or isinfinite then "" else . end
    end;
  [
    (.model.display_name // .model.id // "?"),
    (.model.id // .model.display_name // "unknown"),
    (.workspace.current_dir // .workspace.project_dir // .cwd // ""),
    (.session_id // ""),
    (.transcript_path // ""),
    (.context_window.used_percentage | pct),
    (.context_window.remaining_percentage | pct),
    (.context_window.context_window_size | num),
    (.rate_limits.five_hour.used_percentage | pct),
    (.rate_limits.five_hour.resets_at | num),
    (.rate_limits.seven_day.used_percentage | pct),
    (.rate_limits.seven_day.resets_at | num),
    (.cost.total_duration_ms | num),
    (.cost.total_lines_added | num),
    (.cost.total_lines_removed | num),
    (.effort.level // ""),
    (if .prompt_cache.warm == null then "" else .prompt_cache.warm end),
    (.prompt_cache.expires_at | num),
    (.cost.total_cost_usd | num),
    (.context_window.total_input_tokens | num),
    (.context_window.total_output_tokens | num),
    (.context_window.current_usage.input_tokens | num),
    (.context_window.current_usage.output_tokens | num),
    (.context_window.current_usage.cache_creation_input_tokens | num),
    (.context_window.current_usage.cache_read_input_tokens | num)
  ] | map(tostring) | join("\u001f")' 2>/dev/null | tr -d '\r')
[ -z "$dir" ] && dir=$PWD

# colours (ANSI)
dim=$'\e[2m'; rst=$'\e[0m'; cyan=$'\e[36m'; green=$'\e[32m'; yellow=$'\e[33m'; mag=$'\e[35m'; red=$'\e[31m'
sep=" ${dim}│${rst} "

dur() {   # seconds -> "3d 4h" / "2h 13m" / "45m"
  local s=$1; [ "$s" -lt 0 ] && s=0
  local d=$(( s / 86400 )) h=$(( s % 86400 / 3600 )) m=$(( s % 3600 / 60 ))
  if [ "$d" -gt 0 ]; then printf '%dd %dh' "$d" "$h"; elif [ "$h" -gt 0 ]; then printf '%dh %dm' "$h" "$m"; else printf '%dm' "$m"; fi
}

fmt_epoch() {   # portable GNU date / BSD date
  local ts=$1 fmt=$2
  date -d "@$ts" +"$fmt" 2>/dev/null || date -r "$ts" +"$fmt" 2>/dev/null || printf ''
}

fmt_tokens_sh() {   # fallback compact formatter when engine jq is unavailable
  awk -v n="${1:-0}" 'BEGIN {
    if (n < 0) n = 0
    if (n >= 999950000) { v = n / 1e9; s = sprintf("%.1f", v); sub(/\.0$/, "", s); print s "B" }
    else if (n >= 999950) { v = n / 1e6; s = sprintf("%.1f", v); sub(/\.0$/, "", s); print s "M" }
    else if (n >= 1000) { v = n / 1e3; s = sprintf("%.1f", v); sub(/\.0$/, "", s); print s "K" }
    else { printf "%d\n", int(n + 0.5) }
  }'
}

fmt_pct_sh() {   # strip trailing .0, round to 1 decimal
  awk -v p="$1" 'BEGIN {
    s = sprintf("%.1f", p + 0)
    sub(/\.0$/, "", s)
    print s
  }'
}

# Portable atomic directory lock with stale-lock recovery.
LOCK_DIR="${TRACKER_DIR}/.lock"
LOCK_HELD=0
acquire_lock() {
  local tries=0 max_tries=25 lock_mtime age
  mkdir -p "$TRACKER_DIR" 2>/dev/null || return 1
  while [ "$tries" -lt "$max_tries" ]; do
    if mkdir "$LOCK_DIR" 2>/dev/null; then
      LOCK_HELD=1
      printf '%s\n' "$now" > "${LOCK_DIR}/ts" 2>/dev/null || true
      return 0
    fi
    # Recover stale locks older than 10 seconds.
    if [ -f "${LOCK_DIR}/ts" ]; then
      lock_mtime=$(cat "${LOCK_DIR}/ts" 2>/dev/null | tr -d '\r\n ')
      case "$lock_mtime" in
        ''|*[!0-9]*) age=999 ;;
        *) age=$(( now - lock_mtime )) ;;
      esac
      if [ "$age" -gt 10 ] || [ "$age" -lt -10 ]; then
        rm -rf "$LOCK_DIR" 2>/dev/null || true
        continue
      fi
    fi
    tries=$(( tries + 1 ))
    sleep 0.02 2>/dev/null || true
  done
  return 1
}

release_lock() {
  if [ "$LOCK_HELD" -eq 1 ]; then
    rm -rf "$LOCK_DIR" 2>/dev/null || true
    LOCK_HELD=0
  fi
}
trap release_lock EXIT

atomic_write() {   # $1 target path, reads stdin
  local target="$1" tmp
  tmp=$(mktemp "${TRACKER_DIR}/.tmp.XXXXXX" 2>/dev/null) || return 1
  if cat > "$tmp" && [ -s "$tmp" ]; then
    mv -f "$tmp" "$target" 2>/dev/null || { rm -f "$tmp"; return 1; }
  else
    rm -f "$tmp"
    return 1
  fi
}

# Read new complete JSONL lines from a transcript file and emit minimal numeric usage records.
# Never outputs prompts, responses, tool calls, or source code.
extract_transcript_records() {
  local file="$1" prev_off="$2" size chunk new_off records
  [ -f "$file" ] || { printf '0\x1f[]'; return; }
  size=$(wc -c < "$file" 2>/dev/null | tr -d ' \r\n')
  case "$size" in ''|*[!0-9]*) printf '0\x1f[]'; return ;; esac
  case "$prev_off" in ''|*[!0-9]*) prev_off=0 ;; esac
  if [ "$size" -eq "$prev_off" ]; then
    printf '%s\x1f[]' "$prev_off"
    return
  fi
  if [ "$size" -lt "$prev_off" ]; then
    prev_off=0
  fi
  # Cap a single incremental read to 2 MiB so status line stays fast.
  local max_read=2097152
  local read_len=$(( size - prev_off ))
  if [ "$read_len" -gt "$max_read" ]; then
    prev_off=$(( size - max_read ))
  fi
  # Extract only complete lines ending with newline; compute exact new offset.
  local tmp_chunk
  tmp_chunk=$(mktemp "${TRACKER_DIR}/.chunk.XXXXXX" 2>/dev/null) || { printf '%s\x1f[]' "$prev_off"; return; }
  if [ "$prev_off" -gt 0 ]; then
    tail -c "+$(( prev_off + 1 ))" "$file" 2>/dev/null > "$tmp_chunk"
  else
    cat "$file" 2>/dev/null > "$tmp_chunk"
  fi
  local chunk_size last_byte consumed
  chunk_size=$(wc -c < "$tmp_chunk" 2>/dev/null | tr -d ' \r\n')
  case "$chunk_size" in ''|*[!0-9]*) chunk_size=0 ;; esac
  if [ "$chunk_size" -eq 0 ]; then
    rm -f "$tmp_chunk"
    printf '%s\x1f[]' "$prev_off"
    return
  fi
  # If file doesn't end with newline, hold back the trailing partial line.
  last_byte=$(tail -c 1 "$tmp_chunk" 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \r\n')
  if [ "$last_byte" != "0a" ]; then
    local trimmed
    trimmed=$(mktemp "${TRACKER_DIR}/.trim.XXXXXX" 2>/dev/null)
    if [ -n "$trimmed" ]; then
      sed '$d' "$tmp_chunk" > "$trimmed" 2>/dev/null
      mv -f "$trimmed" "$tmp_chunk"
      chunk_size=$(wc -c < "$tmp_chunk" 2>/dev/null | tr -d ' \r\n')
      case "$chunk_size" in ''|*[!0-9]*) chunk_size=0 ;; esac
    fi
  fi
  new_off=$(( prev_off + chunk_size ))
  if [ "$chunk_size" -eq 0 ]; then
    rm -f "$tmp_chunk"
    printf '%s\x1f[]' "$prev_off"
    return
  fi
  records=$(jq -R -s -c '
    split("\n") | map(select(length > 0) | (fromjson? // empty)) |
    map(select(
      (.type == "assistant" or .message.role == "assistant") and
      (.message.usage | type) == "object"
    ) | {
      id: (.message.id // .requestId // (.timestamp // "") + ":" + ((.message.usage.input_tokens // 0) | tostring) + ":" + ((.message.usage.output_tokens // 0) | tostring)),
      ts: (.timestamp // ""),
      model: (.message.model // ""),
      sidechain: (.isSidechain // false),
      input: (.message.usage.input_tokens // 0),
      output: (.message.usage.output_tokens // 0),
      cache_creation: (.message.usage.cache_creation_input_tokens // 0),
      cache_read: (.message.usage.cache_read_input_tokens // 0)
    })
  ' "$tmp_chunk" 2>/dev/null | tr -d '\r')
  rm -f "$tmp_chunk"
  [ -z "$records" ] && records="[]"
  printf '%s\x1f%s' "$new_off" "$records"
}

# ---- Self-learning tracking & estimation --------------------------------------------------
est_5h_text=""
est_7d_text=""
sess_line=""

if [ -f "$ENGINE_JQ" ] && [ -n "$input" ] && acquire_lock; then
  ENGINE_JQ_PATH="$(to_jq_path "$ENGINE_JQ")"
  STATE_FILE="${TRACKER_DIR}/state.json"
  OBS_FILE="${TRACKER_DIR}/observations.jsonl"
  EST_FILE="${TRACKER_DIR}/estimates.json"
  CFG_FILE="${TRACKER_DIR}/config.json"

  # Load config safely.
  cfg_json='{}'
  if [ -f "$CFG_FILE" ]; then
    cfg_json=$(jq -c '.' "$CFG_FILE" 2>/dev/null | tr -d '\r') || cfg_json='{}'
    [ -z "$cfg_json" ] && cfg_json='{}'
  fi

  # Load state safely; rotate corrupt file if needed.
  state_json='{}'
  if [ -f "$STATE_FILE" ]; then
    if ! state_json=$(jq -c '.' "$STATE_FILE" 2>/dev/null | tr -d '\r') || [ -z "$state_json" ]; then
      cp -f "$STATE_FILE" "${STATE_FILE}.corrupt" 2>/dev/null || true
      state_json='{}'
    fi
  fi

  # Load estimates safely.
  est_json='{}'
  if [ -f "$EST_FILE" ]; then
    if ! est_json=$(jq -c '.' "$EST_FILE" 2>/dev/null | tr -d '\r') || [ -z "$est_json" ]; then
      est_json='{}'
    fi
  fi

  # Incrementally read main transcript and any subagent transcripts.
  tx_records='[]'
  tx_offsets='{}'
  if [ -n "$transcript_path" ] && [ -f "$transcript_path" ]; then
    tx_files=("$transcript_path")
    tx_dir="${transcript_path%.jsonl}"
    if [ -d "${tx_dir}/subagents" ]; then
      for sf in "${tx_dir}/subagents"/*.jsonl; do
        [ -f "$sf" ] && tx_files+=("$sf")
      done
    fi
    tx_records_acc='[]'
    tx_offsets_acc='{}'
    for tf in "${tx_files[@]}"; do
      prev_off=$(printf '%s' "$state_json" | jq -r --arg p "$tf" '.transcript_offsets[$p] // 0' 2>/dev/null | tr -d '\r')
      [ -z "$prev_off" ] && prev_off=0
      IFS=$'\x1f' read -r new_off recs < <(extract_transcript_records "$tf" "$prev_off")
      tx_offsets_acc=$(jq -n -c --argjson acc "$tx_offsets_acc" --arg p "$tf" --argjson o "${new_off:-0}" '$acc + {($p): $o}' 2>/dev/null)
      if [ -n "$recs" ] && [ "$recs" != "[]" ]; then
        tx_records_acc=$(jq -n -c --argjson a "$tx_records_acc" --argjson b "$recs" '$a + $b' 2>/dev/null)
      fi
    done
    tx_records="$tx_records_acc"
    [ -z "$tx_records" ] && tx_records='[]'
    tx_offsets="$tx_offsets_acc"
    [ -z "$tx_offsets" ] && tx_offsets='{}'
  fi

  # Run state update + observation emission + estimate lookup in one jq call.
  engine_out=$(jq -n -c \
    -L "$(to_jq_path "$SCRIPT_DIR")" \
    --argjson raw_cfg "$cfg_json" \
    --argjson raw_state "$state_json" \
    --argjson raw_est "$est_json" \
    --argjson tx_records "$tx_records" \
    --argjson tx_offsets "$tx_offsets" \
    --argjson now "$now" \
    --arg session_id "$session_id" \
    --arg model_id "$model_id" \
    --arg model_display "$model" \
    --arg effort_raw "$effort" \
    --arg u5 "$u5" --arg r5 "$r5" \
    --arg u7 "$u7" --arg r7 "$r7" \
    --arg cost_usd "$cost_usd" \
    --arg tot_in "$tot_in" --arg tot_out "$tot_out" \
    --arg cu_in "$cu_in" --arg cu_out "$cu_out" --arg cu_cc "$cu_cc" --arg cu_cr "$cu_cr" \
    '
    include "usage-engine";

    merge_config($raw_cfg) as $cfg |
    ($raw_state | normalize_state) as $st0 |
    (normalize_model($model_id; $model_display)) as $model |
    (normalize_effort($effort_raw)) as $effort |
    (if $session_id != "" then $session_id else "__default__" end) as $sid |
    ($cfg.max_seen_ids_per_session // 500) as $max_seen |
    ($cfg.dominant_share_threshold // 0.80) as $dom_thr |

    # Current session entry
    ($st0.sessions[$sid] // {
      model: $model,
      effort: $effort,
      tokens: tok_zero,
      last_turn_tokens: 0,
      last_turn_sig: "",
      last_tot_in: 0,
      last_tot_out: 0,
      last_cost_usd: 0,
      updated_at: $now
    }) as $sess0 |

    # Seen message IDs for this session (dedup multi-block transcript entries)
    ($st0.seen_ids[$sid] // []) as $seen0 |

    # 1. Process incremental transcript records (if any)
    (reduce $tx_records[] as $r (
      {seen: $seen0, delta: tok_zero, last_turn: 0, count: 0};
      ($r.id // "") as $rid |
      if ($rid != "" and (.seen | index($rid) != null)) then
        .
      else
        {
          input: ($r.input | num_or_zero),
          output: ($r.output | num_or_zero),
          cache_creation: ($r.cache_creation | num_or_zero),
          cache_read: ($r.cache_read | num_or_zero)
        } as $rt |
        {
          seen: (if $rid != "" then (.seen + [$rid]) else .seen end),
          delta: tok_add(.delta; $rt),
          last_turn: (if ($r.sidechain // false) then .last_turn else (($rt.input + $rt.output + $rt.cache_creation) | round) end),
          count: (.count + 1)
        }
      end
    )) as $tx_res |

    # Trim seen IDs to bounded size
    ($tx_res.seen | if length > $max_seen then .[-$max_seen:] else . end) as $seen1 |

    # 2. If no transcript records were processed, fall back to statusline JSON counters
    #    with strict idempotency & compaction handling.
    (if ($tx_records | length) > 0 then
       {
         delta: $tx_res.delta,
         last_turn: (if $tx_res.last_turn > 0 then $tx_res.last_turn else ($sess0.last_turn_tokens // 0) end),
         last_turn_sig: ($sess0.last_turn_sig // ""),
         last_tot_in: (if $tot_in != "" then ($tot_in | num_or_zero) else ($sess0.last_tot_in // 0) end),
         last_tot_out: (if $tot_out != "" then ($tot_out | num_or_zero) else ($sess0.last_tot_out // 0) end)
       }
     else
       (if $cu_in != "" or $cu_out != "" or $cu_cc != "" or $cu_cr != "" then
          {
            input: ($cu_in | num_or_zero),
            output: ($cu_out | num_or_zero),
            cache_creation: ($cu_cc | num_or_zero),
            cache_read: ($cu_cr | num_or_zero)
          }
        else null end) as $cu |
       (if $cu != null then "\($cu.input):\($cu.output):\($cu.cache_creation):\($cu.cache_read)" else "" end) as $cu_sig |
       (if $tot_in != "" then ($tot_in | num_or_zero) else null end) as $cur_tin |
       (if $tot_out != "" then ($tot_out | num_or_zero) else null end) as $cur_tout |
       ($sess0.last_tot_in // 0) as $prev_tin |
       ($sess0.last_tot_out // 0) as $prev_tout |
       (if $cu != null and $cu_sig != ($sess0.last_turn_sig // "") and ($cu | tok_total) > 0 then
          # New API turn reported via current_usage
          {
            delta: $cu,
            last_turn: (($cu.input + $cu.output + $cu.cache_creation) | round),
            last_turn_sig: $cu_sig,
            last_tot_in: (if $cur_tin != null then $cur_tin else $prev_tin end),
            last_tot_out: (if $cur_tout != null then $cur_tout else $prev_tout end)
          }
        elif ($cur_tin != null and $cur_tout != null) and (($cur_tin > $prev_tin) or ($cur_tout > $prev_tout)) and ($cu == null) then
          # Only cumulative total_input/total_output available; use positive delta only.
          # If counters decreased (compaction/reset), reset baseline without negative delta.
          {
            input: (if $cur_tin >= $prev_tin then ($cur_tin - $prev_tin) else 0 end),
            output: (if $cur_tout >= $prev_tout then ($cur_tout - $prev_tout) else 0 end),
            cache_creation: 0,
            cache_read: 0
          } as $d |
          {
            delta: $d,
            last_turn: (($d.input + $d.output) | round),
            last_turn_sig: ($sess0.last_turn_sig // ""),
            last_tot_in: $cur_tin,
            last_tot_out: $cur_tout
          }
        else
          # Repeated refresh or counter decrease (compaction) -> no delta.
          {
            delta: tok_zero,
            last_turn: ($sess0.last_turn_tokens // 0),
            last_turn_sig: (if $cu_sig != "" then $cu_sig else ($sess0.last_turn_sig // "") end),
            last_tot_in: (if $cur_tin != null then $cur_tin else $prev_tin end),
            last_tot_out: (if $cur_tout != null then $cur_tout else $prev_tout end)
          }
        end)
     end) as $src |

    ($src.delta) as $delta |
    ($delta | tok_total) as $delta_total |

    # Cost delta (optional normalization signal)
    (if $cost_usd != "" then ($cost_usd | num_or_zero) else null end) as $cur_cost |
    ($sess0.last_cost_usd // 0) as $prev_cost |
    (if $cur_cost != null and $cur_cost >= $prev_cost then ($cur_cost - $prev_cost) else 0 end) as $delta_cost |

    # Updated session & account totals
    ($sess0 + {
      model: $model,
      effort: $effort,
      tokens: tok_add($sess0.tokens; $delta),
      last_turn_tokens: $src.last_turn,
      last_turn_sig: $src.last_turn_sig,
      last_tot_in: $src.last_tot_in,
      last_tot_out: $src.last_tot_out,
      last_cost_usd: (if $cur_cost != null then $cur_cost else $prev_cost end),
      updated_at: $now
    }) as $sess1 |

    (tok_add($st0.account_totals; $delta) + {
      cost_usd: (($st0.account_totals.cost_usd // 0) + $delta_cost)
    }) as $acct1 |

    # Update rolling recent workload mix (decay 0.9 on each non-empty delta)
    (if $delta_total > 0 then
       {
         input: (($st0.recent_mix.input | num_or_zero) * 0.9 + $delta.input),
         output: (($st0.recent_mix.output | num_or_zero) * 0.9 + $delta.output),
         cache_creation: (($st0.recent_mix.cache_creation | num_or_zero) * 0.9 + $delta.cache_creation),
         cache_read: (($st0.recent_mix.cache_read | num_or_zero) * 0.9 + $delta.cache_read)
       }
     else $st0.recent_mix end) as $mix1 |

    # Update quota window accumulators & emit committed observations
    def step_window($win_name; $raw_u; $raw_r):
      (if $raw_u == "" then null else ($raw_u | clamp_pct) end) as $pct |
      (if $raw_r == "" then null else ($raw_r | num_or_zero) end) as $resets_at |
      ($st0.windows[$win_name] // null) as $acc0 |
      if $pct == null then
        {acc: $acc0, obs: null}
      elif $acc0 == null then
        {acc: (empty_accumulator($pct; $resets_at; $now) |
               .tokens = $delta |
               .cost_usd = $delta_cost |
               .model_tokens = add_to_map(.model_tokens; $model; $delta_total) |
               .effort_tokens = add_to_map(.effort_tokens; $effort; $delta_total)),
         obs: null}
      else
        # Detect window reset or percentage decrease.
        (($resets_at != null and $acc0.resets_at != null and (($resets_at - $acc0.resets_at) | fabs) > 300) or
         ($pct < ($acc0.last_pct // 0))) as $is_reset |
        if $is_reset then
          {acc: (empty_accumulator($pct; $resets_at; $now) |
                 .tokens = $delta |
                 .cost_usd = $delta_cost |
                 .model_tokens = add_to_map(.model_tokens; $model; $delta_total) |
                 .effort_tokens = add_to_map(.effort_tokens; $effort; $delta_total)),
           obs: null}
        else
          ($acc0 + {
            resets_at: (if $resets_at != null then $resets_at else $acc0.resets_at end),
            last_pct: $pct,
            last_ts: $now,
            fractional_seen: (($acc0.fractional_seen // false) or is_fractional_pct($pct)),
            tokens: tok_add($acc0.tokens; $delta),
            cost_usd: (($acc0.cost_usd // 0) + $delta_cost),
            model_tokens: add_to_map($acc0.model_tokens; $model; $delta_total),
            effort_tokens: add_to_map($acc0.effort_tokens; $effort; $delta_total)
          }) as $acc1 |
          ($pct - ($acc1.start_pct // $pct)) as $dp |
          (if $acc1.fractional_seen then ($cfg.min_delta_pct_fractional // 0.5)
           else ($cfg.min_delta_pct_whole // 2.0) end) as $min_dp |
          if $dp >= $min_dp then
            (dominant_key($acc1.model_tokens; $dom_thr)) as $dom_m |
            (dominant_key($acc1.effort_tokens; $dom_thr)) as $dom_e |
            ($acc1.tokens | tok_total) as $seg_raw |
            ($acc1.tokens | tok_weighted($cfg.weights)) as $seg_wt |
            # Detect suspicious / external / contaminated observations.
            (lookup_estimate($raw_est; $win_name; $dom_m; $dom_e)) as $prior |
            (if $seg_raw <= 0 then "external_usage"
             elif ($prior.confidence // "Learning") != "Learning" and ($prior.obs_count // 0) >= 3 and ($prior.weighted_tokens_per_pct // 0) > 0 then
               ($prior.weighted_tokens_per_pct * $dp) as $expected_wt |
               if $seg_wt < ($expected_wt * ($cfg.external_low_ratio // 0.15)) then "external_usage"
               elif $seg_wt > ($expected_wt * ($cfg.outlier_high_ratio // 6.0)) then "outlier_high"
               else null end
             else null end) as $susp |
            {
              acc: empty_accumulator($pct; $acc1.resets_at; $now),
              obs: {
                window: $win_name,
                start_ts: $acc1.start_ts,
                end_ts: $now,
                resets_at: $acc1.resets_at,
                start_pct: ($acc1.start_pct | round2),
                end_pct: ($pct | round2),
                delta_pct: ($dp | round2),
                fractional: $acc1.fractional_seen,
                model: $dom_m,
                effort: $dom_e,
                tokens: $acc1.tokens,
                cost_usd: ($acc1.cost_usd | round2),
                suspicious: $susp
              }
            }
          else
            {acc: $acc1, obs: null}
          end
        end
      end;

    (step_window("five_hour"; $u5; $r5)) as $w5 |
    (step_window("seven_day"; $u7; $r7)) as $w7 |

    # Prune stale sessions if too many accumulate
    (($st0.sessions + {($sid): $sess1}) |
      to_entries | sort_by(.value.updated_at // 0) |
      if length > ($cfg.max_sessions_in_state // 50) then .[-($cfg.max_sessions_in_state // 50):] else . end |
      from_entries) as $sessions1 |

    ($st0 + {
      account_totals: $acct1,
      recent_mix: $mix1,
      windows: (
        $st0.windows
        | (if $w5.acc != null then .five_hour = $w5.acc else . end)
        | (if $w7.acc != null then .seven_day = $w7.acc else . end)
      ),
      sessions: $sessions1,
      transcript_offsets: ($st0.transcript_offsets + $tx_offsets),
      seen_ids: ($st0.seen_ids + {($sid): $seen1})
    }) as $st1 |

    ([$w5.obs, $w7.obs] | map(select(. != null))) as $new_obs |

    # Lookup estimates for display (uses cached estimates.json)
    (lookup_estimate($raw_est; "five_hour"; $model; $effort)) as $e5 |
    (lookup_estimate($raw_est; "seven_day"; $model; $effort)) as $e7 |
    (estimate_remaining($e5; (if $u5 == "" then null else ($u5 | clamp_pct) end); $mix1; $cfg)) as $rem5 |
    (estimate_remaining($e7; (if $u7 == "" then null else ($u7 | clamp_pct) end); $mix1; $cfg)) as $rem7 |

    {
      state: $st1,
      new_obs: $new_obs,
      est_5h: $rem5.text,
      est_7d: $rem7.text,
      sess_in: ($sess1.tokens.input | fmt_tokens),
      sess_out: ($sess1.tokens.output | fmt_tokens),
      sess_cached: ((($sess1.tokens.cache_read // 0) + ($sess1.tokens.cache_creation // 0)) | fmt_tokens),
      sess_last: ($sess1.last_turn_tokens | fmt_tokens),
      sess_has_data: (($sess1.tokens | tok_total) > 0 or ($sess1.last_turn_tokens // 0) > 0),
      retention_days: ($cfg.retention_days // 90),
      max_observations: ($cfg.max_observations // 2000)
    }
    ' 2>/dev/null | tr -d '\r')

  if [ -n "$engine_out" ]; then
    # Save updated state atomically.
    printf '%s' "$engine_out" | jq -c '.state' 2>/dev/null | atomic_write "$STATE_FILE"

    # Append any new observations and refit estimates.json.
    new_obs_count=$(printf '%s' "$engine_out" | jq -r '.new_obs | length' 2>/dev/null | tr -d '\r')
    if [ "${new_obs_count:-0}" -gt 0 ]; then
      printf '%s' "$engine_out" | jq -c '.new_obs[]' 2>/dev/null >> "$OBS_FILE"
      # Prune observations if over max_observations, then refit estimates.json.
      max_obs=$(printf '%s' "$engine_out" | jq -r '.max_observations // 2000' 2>/dev/null | tr -d '\r')
      line_count=$(wc -l < "$OBS_FILE" 2>/dev/null | tr -d ' \r\n')
      if [ "${line_count:-0}" -gt "${max_obs:-2000}" ]; then
        tail -n "${max_obs:-2000}" "$OBS_FILE" 2>/dev/null | atomic_write "$OBS_FILE"
      fi
      # Refit estimates.json from observations.jsonl.
      all_obs=$(jq -R -s -c 'split("\n") | map(select(length > 0) | (fromjson? // empty))' "$OBS_FILE" 2>/dev/null | tr -d '\r')
      [ -z "$all_obs" ] && all_obs='[]'
      jq -n -c \
        -L "$(to_jq_path "$SCRIPT_DIR")" \
        --argjson obs "$all_obs" \
        --argjson raw_cfg "$cfg_json" \
        --argjson now "$now" \
        'include "usage-engine"; fit_all_estimates($obs; merge_config($raw_cfg); $now)' \
        2>/dev/null | tr -d '\r' | atomic_write "$EST_FILE"

      # Re-lookup display estimates from the newly fitted estimates.json.
      est_json=$(jq -c '.' "$EST_FILE" 2>/dev/null | tr -d '\r') || est_json='{}'
      mix_json=$(printf '%s' "$engine_out" | jq -c '.state.recent_mix' 2>/dev/null | tr -d '\r')
      [ -z "$mix_json" ] && mix_json='{}'
      IFS=$'\x1f' read -r est_5h_text est_7d_text < <(
        jq -n -r \
          -L "$(to_jq_path "$SCRIPT_DIR")" \
          --argjson est "$est_json" \
          --argjson raw_cfg "$cfg_json" \
          --argjson mix "$mix_json" \
          --arg model_id "$model_id" --arg model_display "$model" --arg effort_raw "$effort" \
          --arg u5 "$u5" --arg u7 "$u7" \
          'include "usage-engine";
          merge_config($raw_cfg) as $cfg |
          normalize_model($model_id; $model_display) as $m |
          normalize_effort($effort_raw) as $e |
          [
            estimate_remaining(lookup_estimate($est; "five_hour"; $m; $e); (if $u5 == "" then null else ($u5 | clamp_pct) end); $mix; $cfg).text,
            estimate_remaining(lookup_estimate($est; "seven_day"; $m; $e); (if $u7 == "" then null else ($u7 | clamp_pct) end); $mix; $cfg).text
          ] | join("\u001f")' 2>/dev/null | tr -d '\r')
    else
      IFS=$'\x1f' read -r est_5h_text est_7d_text < <(
        printf '%s' "$engine_out" | jq -r '[.est_5h, .est_7d] | join("\u001f")' 2>/dev/null | tr -d '\r')
    fi

    IFS=$'\x1f' read -r sess_has sess_in sess_out sess_cached sess_last < <(
      printf '%s' "$engine_out" | jq -r '[(.sess_has_data | tostring), .sess_in, .sess_out, .sess_cached, .sess_last] | join("\u001f")' 2>/dev/null | tr -d '\r')
    if [ "$sess_has" = "true" ]; then
      sess_line="${dim}Session:${rst} ${sess_in} in ${dim}·${rst} ${sess_out} out ${dim}·${rst} ${sess_cached} cached ${dim}·${rst} Last turn: +${sess_last}"
    fi
  fi
  release_lock
fi

# ---- Line 1: model │ folder │ git branch │ ctx XX% (YYY left) -----------------------------
folder=$(basename "$dir")
line1="${cyan}${model}${rst}${sep}${folder}"
# --no-optional-locks: never take git's index lock, so this can't clash with git commands Claude runs
branch=$(git --no-optional-locks -C "$dir" symbolic-ref --short -q HEAD 2>/dev/null || git --no-optional-locks -C "$dir" rev-parse --short HEAD 2>/dev/null)
if [ -n "$branch" ]; then
  dirty=""; [ -n "$(git --no-optional-locks -C "$dir" status --porcelain 2>/dev/null | head -1)" ] && dirty="*"
  line1+="${sep}${mag}⎇ ${branch}${dirty}${rst}"
fi
if [ -n "$ctx" ]; then
  pct=${ctx%.*}; col=$green
  [ "$pct" -ge 60 ] && col=$yellow
  [ "$pct" -ge 85 ] && col=$red
  ctx_left_tok=""
  if [ -n "$ctx_size" ]; then
    ctx_left_tok=$(awk -v sz="$ctx_size" -v up="$ctx" -v rp="$ctx_rem" 'BEGIN {
      if (sz <= 0) exit
      rem = (rp != "" ? rp : (100 - up))
      if (rem < 0) rem = 0
      if (rem > 100) rem = 100
      printf "%d\n", int(sz * rem / 100 + 0.5)
    }')
  fi
  if [ -n "$ctx_left_tok" ]; then
    line1+="${sep}${col}ctx ${pct}% ($(fmt_tokens_sh "$ctx_left_tok") left)${rst}"
  else
    line1+="${sep}${col}ctx ${pct}%${rst}"
  fi
fi

# ---- Lines 2 & 3: 5h and weekly limits (separate lines) -----------------------------------
bar() {   # 10-cell battery bar for $1 (0-100) left
  local left_int=${1%.*} n i out=""
  [ -z "$left_int" ] && left_int=0
  [ "$left_int" -lt 0 ] && left_int=0
  [ "$left_int" -gt 100 ] && left_int=100
  n=$(( (left_int + 5) / 10 ))
  for i in 1 2 3 4 5 6 7 8 9 10; do [ "$i" -le "$n" ] && out+="█" || out+="░"; done
  printf '%s' "$out"
}

limit_line() {   # $1 padded label, $2 used %, $3 resets_at (epoch s), $4 window length (s), $5 clock format, $6 est text
  local label="$1" raw_used="$2" at="$3" win="$4" clk_fmt="$5" est_txt="$6"
  [ -z "$raw_used" ] && return
  local used_fmt left_raw left_fmt left_int used_int col elapsed out_at
  used_fmt=$(fmt_pct_sh "$raw_used")
  left_raw=$(awk -v u="$raw_used" 'BEGIN { l = 100 - u; if (l < 0) l = 0; if (l > 100) l = 100; printf "%.4f", l }')
  left_fmt=$(fmt_pct_sh "$left_raw")
  left_int=${left_raw%.*}
  used_int=${raw_used%.*}
  col=$green; [ "$left_int" -le 40 ] && col=$yellow; [ "$left_int" -le 15 ] && col=$red
  printf '%s %s%s %s%% left%s %s(%s%% used)%s' "$label" "$col" "$(bar "$left_int")" "$left_fmt" "$rst" "$dim" "$used_fmt" "$rst"
  if [ -n "$est_txt" ]; then
    printf ' %s·%s %s' "$dim" "$rst" "$est_txt"
  elif [ "$used_int" -ge 100 ]; then
    printf ' %s·%s 0 tokens left' "$dim" "$rst"
  else
    printf ' %s·%s %sLearning…%s' "$dim" "$rst" "$dim" "$rst"
  fi
  if [ -n "$at" ]; then
    at=${at%.*}
    local rclk
    rclk=$(fmt_epoch "$at" "$clk_fmt")
    if [ -n "$rclk" ]; then
      printf ' %s· resets in %s (%s)%s' "$dim" "$(dur $(( at - now )))" "$rclk" "$rst"
    else
      printf ' %s· resets in %s%s' "$dim" "$(dur $(( at - now )))" "$rst"
    fi
    # Pace: warn only when projected to exhaust before reset and >= 5% of window elapsed.
    elapsed=$(( win - (at - now) ))
    if [ "$used_int" -gt 0 ] && [ "$used_int" -lt 100 ] && [ "$elapsed" -ge $(( win / 20 )) ]; then
      out_at=$(awk -v n="$now" -v u="$raw_used" -v e="$elapsed" 'BEGIN { printf "%d", n + (100 - u) * e / u }')
      if [ "$out_at" -lt "$at" ]; then
        local oclk
        oclk=$(fmt_epoch "$out_at" "$clk_fmt")
        [ -n "$oclk" ] && printf ' %s⚠ runs out ~%s%s' "$red" "$oclk" "$rst"
      fi
    fi
  fi
}

line_5h=$(limit_line "5h  " "$u5" "$r5" 18000 "%H:%M" "$est_5h_text")
line_7d=$(limit_line "week" "$u7" "$r7" 604800 "%a %H:%M" "$est_7d_text")

# ---- Session footer line ------------------------------------------------------------------
parts=()
[ -n "$dur_ms" ] && parts+=("⏱ $(dur $(( ${dur_ms%.*} / 1000 )))")
[ -n "$added$removed" ] && parts+=("${green}+${added:-0}${rst} ${red}−${removed:-0}${rst}")
[ -n "$effort" ] && parts+=("effort ${effort}")
if [ "$cwarm" = "true" ] && [ -n "$cexp" ] && [ "${cexp%.*}" -gt "$now" ]; then
  cleft=$(( ${cexp%.*} - now )); col=$green; [ "$cleft" -lt 300 ] && col=$yellow
  parts+=("${col}cache $(dur "$cleft")${rst}")
elif [ -n "$cwarm" ]; then
  parts+=("${dim}cache cold${rst}")
fi
line_footer=""
for p in "${parts[@]}"; do line_footer+="${line_footer:+$sep}$p"; done

# ---- Output -------------------------------------------------------------------------------
printf '%s\n' "$line1"
[ -n "$line_5h" ] && printf '%s\n' "$line_5h"
[ -n "$line_7d" ] && printf '%s\n' "$line_7d"
[ -n "$sess_line" ] && printf '%s\n' "$sess_line"
[ -n "$line_footer" ] && printf '%s\n' "$line_footer"
exit 0
