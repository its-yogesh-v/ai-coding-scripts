# Codex CLI status line

## Live usage bars on Windows

Run `.\codex\statusline\bars.cmd` from the repository root in PowerShell to open Windows Terminal with Codex above a live usage pane. Append `once` for a snapshot in the current terminal. Requires Windows PowerShell, Windows Terminal and codex.exe on PATH. The launcher uses RemoteSigned only for the monitor process.

```text
  5h     █████████████████░░░    88% left     resets Tue 29 Dec 00:59    in 3h 25m
  Week   ███████████████████░    98% left     resets Mon 04 Jan 19:59    in 6d 22h
```

Reset times use your local clock. Green changes to yellow at 40% and red at 15%. Use at least 80 columns for countdowns. Stop the monitor with Ctrl+C in its pane.

The monitor checks recent logs under `CODEX_HOME/sessions` (default `~/.codex/sessions`) every ten seconds. It uses the most recently active log with Codex limit data, which can belong to another session or account. Send a prompt to refresh stale data. The monitor makes no network calls. Codex log formats can change.

## Native footer

This preset uses the built-in Codex footer. It shows the model and reasoning level, current directory, Git branch, percentage of context **used**, and the percentages **remaining** in the five-hour and weekly usage windows. No shell script or extra dependencies are needed.

## Try it in a session

Enter this command in Codex CLI on a single line.

```text
/statusline model-with-reasoning current-dir git-branch context-used five-hour-limit weekly-limit
```

Run `/statusline` without arguments to choose and reorder fields interactively. Confirm the picker to save your selection. On narrow terminals, move the two limits to the front or remove the directory.

## Install from the config file

1. Open `~/.codex/config.toml` (on Windows, `%USERPROFILE%\.codex\config.toml`). If you set `CODEX_HOME`, use the config file there.
2. Copy the [preset](config.toml) to the end of the file. If you already have a `[tui]` section, merge only the `status_line` entry into it, replacing any previous value. Keep your other settings.
3. Restart Codex CLI and open a Git repository to check the branch. After a prompt, compare the limits with `/status`.

Codex omits fields when data is unavailable. Some accounts may have no plan limits to display. The native footer has fixed spacing. Use the separate pane above for bars and reset times.

To undo the change, restore the previous `status_line` value or remove the entry and restart Codex.

See the [Codex CLI command guide](https://developers.openai.com/codex/cli/slash-commands/) and [configuration reference](https://developers.openai.com/codex/config-reference/).
