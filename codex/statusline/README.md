# Codex CLI status line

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

Codex omits fields when data is unavailable. Some accounts may have no plan limits to display. This preset does not provide Claude’s custom bars, reset countdowns, pace warnings or cache timer.

To undo the change, restore the previous `status_line` value or remove the entry and restart Codex.

See the [Codex CLI command guide](https://developers.openai.com/codex/cli/slash-commands/) and [configuration reference](https://developers.openai.com/codex/config-reference/).
