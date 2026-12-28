#!/usr/bin/env bash
# Antigravity CLI (agy) status line (up to three lines). Reads the session JSON on stdin.
# Local only: no network, no usage.
#   line 1: model · folder · git branch (* = uncommitted changes) · context used
#   line 2: quota limits left out of 100 (5-hour and weekly), like a battery, when each window resets,
#           and a warning when your current pace would run a limit out before it resets
#   line 3: effort level · plan tier · estimated cost (only shown when Antigravity sends them)
# Needs jq. Parts Antigravity doesn't send are left out.

input=$(cat)
now=$(date +%s)

# Pick the quota bucket pair matching the active model (gemini-* vs 3p-*), then parse every field
# in one jq call. \x1f separates fields so empty ones survive `read`.
IFS=$'\x1f' read -r model dir ctx f5 r5 a5 fw rw aw effort tier cost < <(
  printf '%s' "$input" | jq -r --argjson now "$now" '
    def parse_iso:
      if (. == null or . == "") then null
      else (sub("\\.[0-9]+Z$"; "Z") | try fromdateiso8601 catch null)
      end;
    def bucket($q; $id):
      $q[$id] as $b
      | if ($b | type) == "object" and ($b.disabled != true) then $b else empty end;
    def pick_bucket($q; $ids; $suffix):
      first(
        ($ids[] | bucket($q; .)),
        ($q | to_entries[] | select((.key | endswith($suffix)) and (.value | type) == "object" and (.value.disabled != true)) | .value),
        null
      );
    def rem_secs($b):
      if ($b == null) then ""
      elif ($b.reset_in_seconds != null and ($b.reset_in_seconds | type) == "number" and $b.reset_in_seconds > 0) then
        ($b.reset_in_seconds | floor)
      else
        ($b.reset_time | parse_iso) as $ts
        | if $ts != null and $ts > 0 and $ts > $now then ($ts - $now) else "" end
      end;
    def frac($b):
      if $b != null and $b.remaining_fraction != null and ($b.remaining_fraction | type) == "number" then
        $b.remaining_fraction
      else "" end;
    def amt($b):
      if $b != null and $b.remaining_amount != null and ($b.remaining_amount | type) == "number" then
        $b.remaining_amount
      else "" end;

    (.quota // {}) as $q
    | ((.model.id // "") + " " + (.model.display_name // "") | ascii_downcase) as $mstr
    | ($mstr | test("claude|opus|sonnet|haiku|gpt|(^|[^a-z])o[134]([^0-9]|$)")) as $is3p
    | (if $is3p then ["3p-5h", "gemini-5h"] else ["gemini-5h", "3p-5h"] end) as $ids5
    | (if $is3p then ["3p-weekly", "gemini-weekly"] else ["gemini-weekly", "3p-weekly"] end) as $idsw
    | pick_bucket($q; $ids5; "-5h") as $b5
    | pick_bucket($q; $idsw; "-weekly") as $bw
    | [
        (.model.display_name // .model.id // "?"),
        (.workspace.current_dir // .workspace.project_dir // .cwd // ""),
        (if .context_window.used_percentage != null then .context_window.used_percentage
         elif .context_window.remaining_percentage != null then (100 - .context_window.remaining_percentage)
         else "" end),
        frac($b5), rem_secs($b5), amt($b5),
        frac($bw), rem_secs($bw), amt($bw),
        (.model.effort // ""),
        (.plan_tier // ""),
        (if (.cost.estimated | type) == "number" then .cost.estimated else "" end)
      ]
    | map(tostring) | join("\u001f")
  ' 2>/dev/null | tr -d '\r')   # Windows jq ends lines with \r\n
[ -z "$dir" ] && dir=$PWD

# colours (ANSI)
dim=$'\e[2m'; rst=$'\e[0m'; cyan=$'\e[36m'; green=$'\e[32m'; yellow=$'\e[33m'; mag=$'\e[35m'; red=$'\e[31m'
sep=" ${dim}│${rst} "

dur() {   # seconds -> "3d 4h" / "2h 13m" / "45m"
  local s=$1; [ "$s" -lt 0 ] && s=0
  local d=$(( s / 86400 )) h=$(( s % 86400 / 3600 )) m=$(( s % 3600 / 60 ))
  if [ "$d" -gt 0 ]; then printf '%dd %dh' "$d" "$h"; elif [ "$h" -gt 0 ]; then printf '%dh %dm' "$h" "$m"; else printf '%dm' "$m"; fi
}

fmt_time() {   # epoch seconds, strftime format (GNU date or BSD date)
  date -d "@$1" +"$2" 2>/dev/null || date -r "$1" +"$2" 2>/dev/null
}

# ---- line 1 -------------------------------------------------------------------------------
folder=$(basename "$dir")
line1="${cyan}${model}${rst}${sep}${folder}"
# --no-optional-locks: never take git's index lock, so this can't clash with git commands agy runs
branch=$(git --no-optional-locks -C "$dir" symbolic-ref --short -q HEAD 2>/dev/null || git --no-optional-locks -C "$dir" rev-parse --short HEAD 2>/dev/null)
if [ -n "$branch" ]; then
  dirty=""; [ -n "$(git --no-optional-locks -C "$dir" status --porcelain 2>/dev/null | head -1)" ] && dirty="*"
  line1+="${sep}${mag}⎇ ${branch}${dirty}${rst}"
fi
if [ -n "$ctx" ]; then
  pct=$(awk -v v="$ctx" 'BEGIN { p = int(v + 0.5); if (p < 0) p = 0; if (p > 100) p = 100; print p }')
  col=$green
  [ "$pct" -ge 60 ] && col=$yellow
  [ "$pct" -ge 85 ] && col=$red
  line1+="${sep}${col}ctx ${pct}%${rst}"
fi

# ---- line 2: plan quotas ------------------------------------------------------------------
bar() {   # 10-cell battery bar for $1 (0-100) left
  local n=$(( ($1 + 5) / 10 )) i out=""
  for i in 1 2 3 4 5 6 7 8 9 10; do [ "$i" -le "$n" ] && out+="█" || out+="░"; done
  printf '%s' "$out"
}
limit() {   # $1 label, $2 remaining_fraction, $3 reset_in_seconds, $4 remaining_amount, $5 window (s), $6 clock fmt
  local label=$1 rf=$2 rem=$3 amt=$4 win=$5 fmt=$6 left col at elapsed out_at
  if [ -n "$rf" ]; then
    left=$(awk -v f="$rf" 'BEGIN { p = int(f * 100 + 0.5); if (p < 0) p = 0; if (p > 100) p = 100; print p }')
    col=$green; [ "$left" -le 40 ] && col=$yellow; [ "$left" -le 15 ] && col=$red
    printf '%s %s%s %d/100 left%s' "$label" "$col" "$(bar "$left")" "$left" "$rst"
  elif [ -n "$amt" ]; then
    printf '%s %s left' "$label" "$amt"
  else
    return
  fi
  [ -z "$rem" ] && return
  [ "$rem" -le 0 ] 2>/dev/null && return
  at=$(( now + rem ))
  printf ' %s· resets in %s (%s)%s' "$dim" "$(dur "$rem")" "$(fmt_time "$at" "$fmt")" "$rst"
  # Pace: at the rate used so far this window, when would it hit 0%? Warn only if that's before
  # the reset, and only once 5% of the window has passed (earlier guesses are noise).
  [ -z "$rf" ] && return
  elapsed=$(( win - rem ))
  if [ "$elapsed" -ge $(( win / 20 )) ]; then
    out_at=$(awk -v f="$rf" -v el="$elapsed" -v now="$now" -v at="$at" '
      BEGIN {
        if (f > 0 && f < 1) {
          o = int(now + f * el / (1 - f))
          if (o < at) print o
        }
      }')
    [ -n "$out_at" ] && printf ' %s⚠ runs out ~%s%s' "$red" "$(fmt_time "$out_at" "$fmt")" "$rst"
  fi
}
five=$(limit "5h" "$f5" "$r5" "$a5" 18000 "%H:%M")
week=$(limit "week" "$fw" "$rw" "$aw" 604800 "%a %H:%M")
line2="$five"
[ -n "$week" ] && line2+="${line2:+$sep}$week"

# ---- line 3: session details --------------------------------------------------------------
parts=()
[ -n "$effort" ] && parts+=("effort ${effort}")
[ -n "$tier" ] && parts+=("${tier}")
if [ -n "$cost" ]; then
  cstr=$(awk -v c="$cost" 'BEGIN { printf "$%.2f", c }')
  parts+=("$cstr")
fi
line3=""
for p in "${parts[@]}"; do line3+="${line3:+$sep}$p"; done

printf '%s\n' "$line1"
[ -n "$line2" ] && printf '%s\n' "$line2"
[ -n "$line3" ] && printf '%s\n' "$line3"
exit 0
