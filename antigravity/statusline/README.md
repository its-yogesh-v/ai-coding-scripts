# Antigravity CLI status line

Status line setup for [Antigravity CLI](https://antigravity.google) (`agy`): a custom script showing your remaining 5-hour and weekly quotas, reset countdowns, pace warnings, Git status, context used, and session details, plus a zero-script built-in preset.

```text
Gemini Neon (Medium) │ ai-coding-scripts │ ⎇ main* │ ctx 35%
5h ████░░░░░░ 40/100 left · resets in 3h 0m (13:12) ⚠ runs out ~11:32 │ week █████████░ 89/100 left · resets in 3d 16h (Tue 02:12)
effort medium │ Pro
```

**Line 1:** model · current folder · Git branch, with `*` when there are uncommitted changes · how full the context window is (green, yellow at 60%, red at 85%).

**Line 2:** your 5-hour and weekly quota limits for the active model group (`gemini-5h` / `gemini-weekly` for Gemini models, `3p-5h` / `3p-weekly` for Claude/GPT models, falling back to whichever non-disabled bucket pair is present). The bar works like a battery: full means everything is left. The number is how much is left out of 100, then a countdown to the reset and the reset time on your local clock. Green, then yellow at 40 or less left, red at 15 or less.
**⚠ runs out ~11:32** appears when, at the rate you've used the limit so far in this window, you'd hit 0% before it resets. It waits until 5% of the window has passed, since earlier guesses are noise. Unused buckets without an active reset window show the bar and omit the countdown.

**Line 3:** effort level · plan tier · estimated cost. Line 3 only appears when Antigravity sends at least one of those fields.

All of it comes from the session JSON Antigravity CLI pipes to `statusLine.command` on `stdin` (`model`, `workspace`, `cwd`, `context_window`, `quota`, `plan_tier`, `cost`), plus a local `git status`. The script runs locally, makes no network calls and uses none of your quota.

This applies to Antigravity CLI (`agy`), which reads `~/.gemini/antigravity-cli/settings.json`. The desktop app and IDE extensions do not use CLI status lines.

## Option 1: Built-in preset (no script)

To enable Antigravity's built-in context, quota, and reset indicators without installing a script, merge [`settings.json`](settings.json) into `~/.gemini/antigravity-cli/settings.json` (on Windows, `%USERPROFILE%\.gemini\antigravity-cli\settings.json`):

```json
{
  "usageIndicators": [
    "context",
    "quota",
    "reset"
  ]
}
```

You can also toggle these interactively with `/config` under **Usage Indicators**.

## Option 2: Custom status line (Windows, PowerShell)

No `bash` or `jq` needed — uses PowerShell 5.1+ directly.

1. Copy `statusline.ps1` and `statusline.cmd` into `%USERPROFILE%\.gemini\antigravity-cli\`.
2. Add this to `%USERPROFILE%\.gemini\antigravity-cli\settings.json` (replace `YOU` with your Windows username; `statusline.cmd` avoids `cmd /c` quoting issues with paths containing spaces):
   ```json
   "statusLine": {
     "type": "command",
     "command": "C:/Users/YOU/.gemini/antigravity-cli/statusline.cmd"
   }
   ```
   Set `"stack_with_default": true` inside `"statusLine"` if you want to keep the built-in status line above it, or `"enabled": false` to pause it.
3. Test it in PowerShell:
   ```powershell
   '{"model":{"id":"gemini-4-neon-medium","display_name":"Gemini Neon (Medium)","effort":"medium"},"workspace":{"current_dir":"' + ($PWD.Path -replace '\\','/') + '"},"context_window":{"used_percentage":35},"quota":{"gemini-5h":{"remaining_fraction":0.4,"reset_in_seconds":10800},"gemini-weekly":{"remaining_fraction":0.89,"reset_in_seconds":316800}},"plan_tier":"Pro"}' | & "$HOME\.gemini\antigravity-cli\statusline.cmd"
   ```

Use Windows Terminal rather than the old cmd window so the bar characters and colours show correctly.

## Option 3: Custom status line (macOS / Linux / Git Bash)

Needs `bash` and [`jq`](https://jqlang.org).

1. Install `jq`:
   - macOS: `brew install jq`
   - Linux / WSL: `sudo apt install jq`
   - Windows: `winget install jqlang.jq`, then reopen the terminal
2. Copy `statusline-command.sh` to `~/.gemini/antigravity-cli/statusline-command.sh`. It must have LF line endings. If you see `$'\r': command not found`, run `sed -i 's/\r$//' ~/.gemini/antigravity-cli/statusline-command.sh`.
3. Add this to `~/.gemini/antigravity-cli/settings.json`:
   ```json
   "statusLine": {
     "type": "command",
     "command": "bash ~/.gemini/antigravity-cli/statusline-command.sh"
   }
   ```
4. Test it:
   ```bash
   echo '{"model":{"id":"gemini-4-neon-medium","display_name":"Gemini Neon (Medium)","effort":"medium"},"workspace":{"current_dir":"'"$PWD"'"},"context_window":{"used_percentage":35},"quota":{"gemini-5h":{"remaining_fraction":0.4,"reset_in_seconds":10800},"gemini-weekly":{"remaining_fraction":0.89,"reset_in_seconds":316800}},"plan_tier":"Pro"}' \
     | bash ~/.gemini/antigravity-cli/statusline-command.sh
   ```

## Undo

Run `/statusline off` in `agy`, or remove the `"statusLine"` block (and `"usageIndicators"` if added) from `~/.gemini/antigravity-cli/settings.json`.

See the [Antigravity CLI reference](https://antigravity.google/docs/cli/reference) and [features guide](https://antigravity.google/docs/features).
