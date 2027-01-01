# Claude Code status line: adaptive token estimates

A local, self-learning status line for [Claude Code](https://code.claude.com) that displays remaining five-hour and weekly plan limits, estimates approximately how many tokens remain based on your actual historical consumption, and tracks session and task-level token usage.

```
Opus │ project │ ⎇ main* │ ctx 35% (130K left)
5h   ████████░░ 80% left (20% used) · ~850K tokens left · resets in 3h 20m (13:12)
week ███████░░░ 70% left (30% used) · ~4.2M tokens left · resets in 3d 16h (Tue 02:12)
Session: 125.4K in · 18.3K out · 1.2M cached · Last turn: +3.2K
⏱ 46m │ +56 −1 │ effort medium │ cache 42m
```

Until enough clean observations have been collected, the token estimate shows `Learning…`:

```
5h   ████████░░ 80% left (20% used) · Learning… · resets in 3h 20m (13:12)
week ███████░░░ 70% left (30% used) · Learning… · resets in 3d 16h (Tue 02:12)
```

## What is shown

- **Line 1:** model · folder · git branch (`*` = uncommitted changes) · context window occupancy and remaining tokens (yellow at 60%, red at 85%).
- **Line 2 (`5h`):** 10-cell remaining battery bar · `% left` and `(% used)` · estimated remaining tokens or `Learning…` · reset countdown and local time · optional `⚠ runs out ~HH:MM` pace warning once 5% of the window has elapsed.
- **Line 3 (`week`):** same layout for the 7-day subscription window. Both bars turn yellow at 40% left and red at 15% left.
- **Line 4 (`Session:`):** cumulative tokens in this session (`in`, `out`, `cached` = cache reads + cache writes) and tokens used in the last completed turn (`input + output + cache_creation`). Shown once token data is available.
- **Line 5:** session duration · lines added/removed · effort level · prompt cache timer (`cache cold` once expired).

Anything Claude Code doesn't send is omitted cleanly (for example, rate limit lines disappear when signed in with an API key).

## Measured vs. estimated

| Metric | Source | Nature |
| --- | --- | --- |
| Context occupancy & remaining tokens | `context_window` JSON | Measured |
| 5-hour & weekly `% used` / `% left` | `rate_limits` JSON | Measured (may be whole %) |
| Session & task token counts (`in`, `out`, `cache_creation`, `cache_read`) | Incremental transcript JSONL + subagents (fallback: `context_window`) | Measured (deduplicated) |
| Estimated tokens remaining (`~850K`, `~4.2M`) | Empirical pooled weighted fit from local observations | **Estimated** |
| Task `%` consumption (in `claude-usage`) | Directly observed delta (when shown) vs. model estimate | Clearly labeled separately |

> **Important:** Anthropic does not publish a fixed subscription token allowance, and there is no guaranteed token budget. Estimated remaining token counts reflect approximately how many more tokens you can consume **if your recent workload and model usage patterns continue**.

## How the estimation engine works

1. **Incremental token tracking (no double counting):**
   - When `transcript_path` is readable, the script tracks byte offsets for the main transcript and any `<session_dir>/subagents/*.jsonl` files, reading only newly appended complete lines.
   - Multi-block assistant entries are deduplicated by `message.id` (solving duplicate `message.usage` lines in Claude Code transcripts).
   - If `transcript_path` is unavailable, it falls back to `context_window.current_usage` and cumulative counters using signature and positive-delta checks so repeated refreshes, retries, and context compaction never double-count or produce negative deltas.
2. **Percentage quantization pooling:**
   - Claude Code often reports whole percentages. Instead of treating each single 1% step as exact, tokens are accumulated across multiple percentage boundaries (`min_delta_pct_whole`: 2.0 pp; `min_delta_pct_fractional`: 0.5 pp) before committing an observation.
3. **Token weighting & workload mix:**
   - Raw tokens (`input`, `output`, `cache_creation`, `cache_read`) are tracked separately.
   - Weighted tokens normalize cost differences across token types using configurable weights (defaults: `input: 1.0`, `output: 5.0`, `cache_creation: 1.25`, `cache_read: 0.1`). These are empirical normalization weights, **not** guaranteed Anthropic quota rules.
   - Remaining token estimates are converted back to raw tokens at your recent rolling workload mix and rounded to ~2 significant digits (`~850K`, `~4.2M`) to avoid false precision.
4. **Hierarchical estimates with recency weighting:**
   - Independent fits are maintained for `five_hour` and `seven_day` windows, with fallback order: `(window, model, effort)` → `(window, model)` → `(window)`.
   - Observations decay exponentially by age (`half_life_days_five_hour`: 5d, `half_life_days_seven_day`: 14d).
   - Pooled weighted ratio `sum(w * tokens) / sum(w * delta_pct)` with median-based outlier trimming when ≥ 5 samples exist.
5. **External / unexplained usage detection:**
   - Quota jumps with zero observed tokens (or `< 0.15×` expected tokens) are flagged as `external_usage` (e.g., Claude.ai, another machine, or untracked sessions) and excluded from the estimate fit.
   - Extremely high token-to-percentage outliers (`> 6×` expected) are flagged as `outlier_high` and excluded.

## Learning period and confidence levels

| Level | Criteria | Display |
| --- | --- | --- |
| **Learning** | `< 3` clean observations, or `< 5.0 pp` (`5h`) / `< 4.0 pp` (`week`) coverage | `Learning…` |
| **Low** | Meets minimums, or relative error `> 50%`, or suspicious ratio `> 30%`, or cross-model fallback | `~X tokens left` |
| **Medium** | `≥ 5` clean obs, `≥ 10 pp` coverage, relative error `≤ 50%`, suspicious ratio `≤ 20%` | `~X tokens left` |
| **High** | `≥ 10` clean obs, `≥ 25 pp` coverage, relative error `≤ 25%`, suspicious ratio `≤ 10%`, exact model+effort match | `~X tokens left` |

Set `"show_confidence": true` in `config.json` to display `(low)`, `(medium)`, or `(high)` beside the estimate.

## Task-level tracking (`claude-usage`)

An optional CLI helper lets you measure token consumption and estimated quota share for individual coding tasks without affecting normal Claude Code usage:

```bash
claude-usage start "Implement authentication"
claude-usage status
claude-usage stop
```

Example output:

```
Task: Implement authentication
Duration: 24m
Input: 84,230
Output: 12,450
Cache creation: 18,200
Cache reads: 320,000
Observed five-hour change: 2% (direct)
Estimated weekly consumption: ~0.42% (model, Medium confidence)
Estimated five-hour consumption: ~2.1% (model, Medium confidence)
```

Other commands:

```bash
claude-usage list [n]                      # List recent completed tasks (default: 10)
claude-usage inspect                       # Show learned estimates, confidence, and stats
claude-usage config show                   # Show effective configuration
claude-usage config set show_confidence true
claude-usage reset --estimates-only        # Clear learned observations & estimates (keeps tasks)
claude-usage reset --all                   # Clear all local usage-tracker data
```

## Local storage & privacy

All data is stored locally under `~/.claude/usage-tracker/` (override with `CLAUDE_USAGE_DIR`):

- `observations.jsonl` — committed quota-delta observations (numeric metadata only)
- `estimates.json` — cached fitted estimates per window, model, and effort
- `state.json` — per-session cursors, bounded seen-ID sets, and window accumulators
- `tasks.jsonl` — active and completed task records from `claude-usage`
- `config.json` — optional user configuration overrides

**Privacy guarantees:**
- No external API calls, no telemetry, no additional Claude token usage.
- **Never** stores prompts, responses, source code, credentials, or conversation text.
- Safe for concurrent sessions using portable atomic `mkdir` locking (with stale-lock recovery) and atomic temp-file renames.
- Automatically backs up and resets corrupted `state.json` without crashing the status line.

## Configuration

Create `~/.claude/usage-tracker/config.json` (or use `claude-usage config set <key> <value>`). Defaults:

```json
{
  "retention_days": 90,
  "max_observations": 2000,
  "max_seen_ids_per_session": 500,
  "max_sessions_in_state": 50,
  "min_delta_pct_whole": 2.0,
  "min_delta_pct_fractional": 0.5,
  "min_observations_for_estimate": 3,
  "min_pct_coverage_five_hour": 5.0,
  "min_pct_coverage_seven_day": 4.0,
  "half_life_days_five_hour": 5.0,
  "half_life_days_seven_day": 14.0,
  "external_low_ratio": 0.15,
  "outlier_high_ratio": 6.0,
  "dominant_share_threshold": 0.80,
  "show_confidence": false,
  "weights": {
    "input": 1.0,
    "output": 5.0,
    "cache_creation": 1.25,
    "cache_read": 0.1
  }
}
```

## Install & upgrade

### Dependencies
- `bash` (Git Bash on Windows, built-in on macOS/Linux/WSL)
- [`jq`](https://jqlang.org) 1.6+
- Standard POSIX utilities (`awk`, `sed`, `date`, `wc`, `tail`, `mktemp`)

Install `jq`:
- **Windows:** `winget install jqlang.jq`, then reopen your terminal. If Git Bash cannot find `jq`, copy `jq.exe` into `~/.local/bin`.
- **macOS:** `brew install jq`
- **Linux / WSL:** `sudo apt install jq`

### Install files

Copy all three runtime files into `~/.claude/` (keeping LF line endings):

```bash
cp claude/statusline/statusline-command.sh ~/.claude/statusline-command.sh
cp claude/statusline/usage-engine.jq ~/.claude/usage-engine.jq
cp claude/statusline/claude-usage ~/.local/bin/claude-usage   # or ~/.claude/claude-usage
chmod +x ~/.claude/statusline-command.sh ~/.local/bin/claude-usage
```

> If you upgrade from the previous single-file version, make sure `usage-engine.jq` is copied next to `statusline-command.sh` (or point `settings.json` directly at this repo's `claude/statusline/statusline-command.sh`).

Add to `~/.claude/settings.json`:

```json
"statusLine": {
  "type": "command",
  "command": "bash ~/.claude/statusline-command.sh",
  "refreshInterval": 60
}
```

On Windows, if `bash` isn't on PATH:

```json
"command": "\"C:/Program Files/Git/bin/bash.exe\" ~/.claude/statusline-command.sh"
```

### Quick smoke test

```bash
echo '{"model":{"id":"claude-opus-4-6","display_name":"Opus"},"workspace":{"current_dir":"'$PWD'"},"context_window":{"used_percentage":35,"context_window_size":200000},"rate_limits":{"five_hour":{"used_percentage":20,"resets_at":'$(( $(date +%s) + 12000 ))'},"seven_day":{"used_percentage":30,"resets_at":'$(( $(date +%s) + 316800 ))'}}}' \
  | bash ~/.claude/statusline-command.sh
```

Run the automated test suite:

```bash
bash claude/statusline/test-statusline.sh
```

## Known limitations

- Subscription quota percentages are account-wide; activity on Claude.ai, other machines, or sessions without the status line script can only be detected heuristically as `external_usage`.
- Dynamic server-side quota adjustments, plan tier changes, or Anthropic-side model pricing changes can shift tokens-per-percent over time. Recency weighting adapts gradually, or you can run `claude-usage reset --estimates-only` after changing plans.
- `cache_read` and `cache_creation` weights are defaults and may not match Anthropic's exact internal quota formula.
- On Windows without `cygpath`, native `jq.exe` receives POSIX paths; Git Bash includes `cygpath` by default, which the script uses automatically.

## Resetting historical data

To clear learned estimates while keeping your task history and configuration:

```bash
claude-usage reset --estimates-only
```

To wipe everything under `~/.claude/usage-tracker/` (except `config.json`):

```bash
claude-usage reset --all
```
