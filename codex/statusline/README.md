# Codex CLI status line & usage monitor

Two complementary ways to see your Codex CLI usage limits:

1. **Live usage bars & reset countdowns (`usage.ps1` + `bars.cmd`)** — a local Windows PowerShell monitor that reads Codex session logs and shows bar gauges, `% left`, **time left until each limit window refreshes** (`resets in ...`), local reset timestamps, and burn-rate pace warnings.
2. **Native Codex footer (`config.toml`)** — the built-in Codex CLI status line (percentages only; Codex does not natively expose reset countdowns in `tui.status_line`).

```text
  5h     █████████████████░░░    88% left   resets in 3h 25m (Tue 29 Dec 00:59)
  Week   ███████████████████░    98% left   resets in 6d 22h (Mon 04 Jan 19:59)
```

With a pace warning when your current burn rate would exhaust the window early:

```text
  5h     ████████░░░░░░░░░░░░    40% left   resets in 3h 24m (Sat 02 Jan 15:02)  ⚠ runs out ~12:41
  Week   █████████████████░░░    88% left   resets in 5d 3h (Thu 07 Jan 15:37)
```

---

## Quick start (Windows)

Run from the repository root in PowerShell or `cmd`:

```powershell
# Open Windows Terminal with Codex on top and the live usage pane below
.\codex\statusline\bars.cmd

# Print a single snapshot in the current terminal (no Windows Terminal needed)
.\codex\statusline\bars.cmd once
```

You can also invoke `usage.ps1` directly:

```powershell
# Snapshot using default CODEX_HOME/sessions (or ~/.codex/sessions)
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\codex\statusline\usage.ps1 -Once

# Snapshot pointing at a custom sessions directory (useful for testing)
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\codex\statusline\usage.ps1 -Once -Sessions C:\path\to\sessions
```

### Requirements

- Windows PowerShell 5.1+ (or PowerShell 7+)
- Windows Terminal (`wt.exe`) — only for the split-pane launcher; `-Once` works in any terminal
- `codex.exe` on `PATH` — only for `bars.cmd` without `once`
- UTF-8-capable terminal font for block characters (`█`, `░`) and `⚠`

Stop the live monitor with `Ctrl+C` in the monitor pane.

---

## How the display works

Each row represents one rate-limit window reported by Codex (`primary` and `secondary`):

| Element | Meaning |
| --- | --- |
| `5h` / `Week` / `<N>m` | Window duration derived from `window_minutes` (`300` → `5h`, `10080` → `Week`, other positive integers → `<N>m`) |
| `████░░░░` | Remaining quota bar (5–20 cells, scaled to terminal width) |
| `88% left` | Remaining percentage (`clamp(0, 100, 100 - used_percent)`) |
| `resets in 3h 25m` | **Time left until the limit window refreshes** (always displayed) |
| `(Tue 29 Dec 00:59)` | Local wall-clock time when the window resets (omitted when space is tight) |
| `⚠ runs out ~12:41` | Red pace warning shown when projected exhaustion is before the reset time |

### Color thresholds

- **Green:** `> 40%` remaining
- **Yellow:** `16% – 40%` remaining
- **Red:** `<= 15%` remaining (and the `⚠ runs out ~...` segment is always red)
- **Gray:** `Unavailable`, `Reset passed`, or waiting for Codex usage data

### Duration formatting

- `>= 1 day`: `<d>d <h>h` (e.g., `6d 22h`)
- `>= 1 hour`: `<h>h <m>m` (e.g., `3h 25m`)
- `< 1 hour`: `<m>m` rounded up with `Ceiling` (e.g., `1m` when 15s remain, never `0m`)
- `<= 0 seconds`: displays `Reset passed    Waiting for fresh usage`

### Responsive width behavior

`Format-CodexWindow` targets `$width - 1` columns (minimum 20) and **always preserves the refresh countdown**:

1. **Wide:** bar (up to 20 cells) + `% left` + `resets in <until>` + `(<local clock>)` + optional `⚠ runs out ~<time>`
2. **Medium:** drops `(<local clock>)` before dropping the pace warning or countdown
3. **Narrow:** shrinks the bar down to a minimum of 5 cells while keeping `resets in <until>`
4. **Very narrow** (when `resets in <until>` + `% left` + 5-cell bar would overflow): compacts to `40%  in 3h 24m`

### Pace warning math

The warning is only shown after at least **5% of the window has elapsed** (to avoid noisy projections right after a reset) and when `0 < used_percent < 100`:

```text
elapsed = window_seconds - remaining_seconds
out_in  = ((100 - used_percent) * elapsed) / used_percent
show warning if elapsed >= window_seconds / 20 and out_in < remaining_seconds
```

Projection clock format is `HH:mm` for windows `<= 24h` and `ddd HH:mm` for longer windows.

---

## Native Codex CLI footer

To enable the built-in footer (no script required):

1. Open `~/.codex/config.toml` (on Windows, `%USERPROFILE%\.codex\config.toml`, or `$CODEX_HOME\config.toml` if `CODEX_HOME` is set).
2. Merge the contents of [`config.toml`](config.toml) into your `[tui]` section:

```toml
[tui]
status_line = [
  "model-with-reasoning",
  "current-dir",
  "git-branch",
  "context-used",
  "five-hour-limit",
  "weekly-limit",
]
```

Or configure it interactively inside Codex CLI:

```text
/statusline model-with-reasoning current-dir git-branch context-used five-hour-limit weekly-limit
```

Run `/statusline` without arguments to pick and reorder fields. Restart Codex CLI after manual edits to `config.toml`. Compare limits with `/status`.

To undo, remove the `status_line` key (or restore your previous value) and restart Codex CLI.

> **Note:** Codex CLI's native `status_line` currently shows remaining **percentages** only (`five-hour-limit`, `weekly-limit`). Use `usage.ps1` / `bars.cmd` above for bar gauges, refresh countdowns, and pace warnings.

See the [Codex CLI command guide](https://developers.openai.com/codex/cli/slash-commands/) and [configuration reference](https://developers.openai.com/codex/config-reference/).

---

## Agent & automation reference

This section documents exact contracts, file layouts, schemas, and invariants so automated agents can inspect, modify, or test these scripts without guesswork.

### Files in `codex/statusline/`

| File | Role |
| --- | --- |
| `usage.ps1` | Core monitor script. Reads local `rollout-*.jsonl` files, extracts rate-limit windows, renders colored rows every 10s (or once with `-Once`). |
| `bars.cmd` | Windows Terminal launcher (`wt.exe`). Launches `codex.exe` with `usage.ps1` in a 20% bottom split pane, or runs `-Once` when passed `once`. |
| `config.toml` | Reference `[tui].status_line` preset for Codex CLI. |
| `README.md` | This document. |

### CLI parameters (`usage.ps1`)

| Parameter | Type | Default | Behavior |
| --- | --- | --- | --- |
| `-Once` | `[switch]` | `$false` | Prints plain lines to stdout (width fixed at `100`) and exits immediately. Does not call `Clear-Host` or `SetCursorPosition`. |
| `-Sessions` | `[string]` | `$env:CODEX_HOME\sessions` if `CODEX_HOME` is set, else `$HOME\.codex\sessions` | Root directory scanned recursively for `rollout-*.jsonl`. |

### Input data contract

`Read-CodexLimits` inspects the **8 most recently modified** `rollout-*.jsonl` files (sorted by `LastWriteTimeUtc` descending), reading up to the **last 300 lines** of each file in UTF-8, scanning backwards for the newest matching JSONL line:

```json
{
  "payload": {
    "type": "token_count",
    "rate_limits": {
      "limit_id": "codex",
      "primary": {
        "window_minutes": 300,
        "used_percent": 60,
        "resets_at": 1798882320
      },
      "secondary": {
        "window_minutes": 10080,
        "used_percent": 12,
        "resets_at": 1799316420
      }
    }
  }
}
```

Filtering rules:

- Line must match regex `"rate_limits"\s*:\s*\{` before JSON parsing.
- `payload.type` must equal `'token_count'`.
- `payload.rate_limits` must be truthy.
- If `payload.rate_limits.limit_id` is present, it must equal `'codex'`.
- Non-numeric `window_minutes`, `used_percent`, or `resets_at` values are ignored/skipped safely.
- `resets_at` must be a Unix epoch integer in `1..253402300799` (`DateTimeOffset.MaxValue`).
- `window_minutes` is floored to a positive integer before building the display label.

### Caching & polling

- Polls every **10 seconds** in live mode.
- Caches the last parsed event keyed by the comma-joined `LastWriteTimeUtc.Ticks` of the top 8 files (`$script:lastStamp`). Note: it still recalculates countdowns and pace warnings against `[DateTimeOffset]::Now` on every tick.

### Known limitations

- **Shared/stale logs:** Because Codex writes limits per session log, the monitor uses the most recently written log containing `codex` rate-limit data, which may belong to another session or account. Send a prompt in Codex to emit a fresh `token_count` event.
- **No direct API calls:** The monitor never contacts OpenAI endpoints; if Codex changes the `rollout-*.jsonl` format, parsing rules in `Read-CodexLimits` must be updated.
- **Same-tick updates:** Cache key uses `LastWriteTimeUtc.Ticks` without file size; if two writes occur within the same timestamp tick, the next tick that changes mtime picks up the update.
- **Live mode renders 2 rows:** The interactive loop writes rows `0` and `1` only.
- **Windows only:** `bars.cmd` requires Windows Terminal (`wt.exe`). `usage.ps1` targets Windows PowerShell 5.1+ / `pwsh`.

### Smoke test recipe

Run a self-contained test without touching real Codex sessions:

```powershell
$tmp = Join-Path $env:TEMP 'codex-statusline-test'
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
$now = [DateTimeOffset]::UtcNow
$line = @{
  payload = @{
    type = 'token_count'
    rate_limits = @{
      limit_id = 'codex'
      primary = @{ window_minutes = 300; used_percent = 60; resets_at = $now.AddMinutes(205).ToUnixTimeSeconds() }
      secondary = @{ window_minutes = 10080; used_percent = 12; resets_at = $now.AddDays(5).AddHours(4).ToUnixTimeSeconds() }
    }
  }
} | ConvertTo-Json -Compress -Depth 6
[IO.File]::WriteAllText((Join-Path $tmp 'rollout-test.jsonl'), $line + "`n")
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\codex\statusline\usage.ps1 -Once -Sessions $tmp
Remove-Item -Recurse -Force $tmp
```

---

## Security & privacy audit

Summary of static review across `usage.ps1`, `bars.cmd`, and `config.toml`:

| Check | Status | Notes |
| --- | --- | --- |
| Network calls / telemetry | **None** | Purely local read-only file inspection. |
| File writes / persistence | **None** | Never writes, modifies, or deletes files. |
| Transcript / prompt leakage | **Safe** | Reads only `token_count` events and formats numeric `window_minutes`, `used_percent`, and `resets_at`. Never prints message content. |
| Dynamic code execution | **None** | No `Invoke-Expression`, `Start-Process`, or eval patterns. |
| Wildcard / path injection | **Mitigated** | Uses `-LiteralPath` in `Get-ChildItem` and `Get-Content`. |
| Terminal / ANSI escape injection | **Hardened** | `window_minutes` is validated as a numeric `[ValueType]` and cast to `[int]` before formatting `${mins}m`, preventing crafted log strings from injecting escape sequences. |
| Malformed JSON / out-of-range numbers | **Hardened** | JSON parse errors are caught; `used_percent`, `window_minutes`, and `resets_at` are type-checked (`-is [ValueType]`) and `resets_at` is bounded to `1..253402300799` before `FromUnixTimeSeconds`. |
| ReDoS | **Safe** | Uses simple linear-time regexes (`"rate_limits"\s*:\s*\{` and `(\d+)%(?: left)?`). |
| Execution policy (`bars.cmd`) | **Low risk / expected** | Uses `-NoProfile -ExecutionPolicy RemoteSigned`, which avoids loading user profiles and still honors Mark-of-the-Web signatures on downloaded scripts. |
| `wt.exe` command separator (`bars.cmd`) | **Low risk** | `%CD%` is quoted with trailing `\.` to handle drive roots like `C:\`, but a working directory whose name contains a literal `;` could be interpreted as a `wt.exe` subcommand separator. Avoid running `bars.cmd` from directories containing `;`. |
| Symlink / reparse traversal (`-Sessions`) | **Low risk** | `Get-ChildItem -Recurse` follows normal filesystem layout under `$Sessions`. Only point `-Sessions` at trusted directories. |
| Large single JSONL line memory usage | **Low risk** | `ConvertFrom-Json` runs on up to 300 tail lines per file; extremely large single lines could spike memory in PowerShell 5.1, though parse exceptions are caught safely. |
| `config.toml` | **No risk** | Static list of built-in Codex CLI field identifiers. |

---

## Troubleshooting

- **`Waiting for Codex usage data. Send a prompt in Codex.`** — No recent `rollout-*.jsonl` under `$Sessions` contained a `token_count` event with `limit_id: "codex"`. Run a prompt in Codex, or verify `CODEX_HOME`.
- **`Reset passed    Waiting for fresh usage`** — The last logged `resets_at` is in the past. Codex writes a new limit snapshot on your next prompt.
- **Garbled bar characters or `⚠`** — Switch to Windows Terminal with a Unicode/Nerd font; legacy `conhost.exe` (`cmd`) may not render UTF-8 symbols properly.
- **Script blocked by execution policy** — Use `.\codex\statusline\bars.cmd` (which passes `-ExecutionPolicy RemoteSigned` only to the monitor process), or unblock downloaded files with `Unblock-File .\codex\statusline\usage.ps1`.
