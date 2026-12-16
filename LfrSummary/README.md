# LfrSummary

Start a new Claude session from an auto summary.

The Claude hook `~/.claude/hooks/auto-summary.py` writes a summary of each
session that is idle for 55 minutes to `~/.cache/claude-auto-summary/`, and
shows a notification. A click on the notification starts the summary in a new
tmux window. `lfrSummary` is for a summary that you did not click in time.

If you write in the old session again, the hook deletes its summary and closes
its notification. Thus the list shows only the sessions that you did not go
back to.

A new session reads only the summary, so the cold cache of the old session does
not matter. Do not continue the old session for this reason.

Loaded as the `lfrSummary` shell function (short alias `lfrsm`) via the root
`lfrTools.sh`.

## Commands

| Command | Effect |
| --- | --- |
| `lfrSummary` | List the newest 20 summaries (time, session title, goal), then pick one by number. |
| `lfrSummary <n>` | Start `claude` with summary `n` of the list. |
| `lfrSummary <file>` | Start `claude` with that summary file. |
| `lfrSummary -l [n]` | Only list the newest `n` summaries (default 20). |

`claude` starts in this terminal, in the folder of the old session. The folder
is the last `cwd` of the transcript of the old session. Your shell stays in its
own folder.

## How it works

The command only calls the hook script: `--list` and `--start`. The click on
the notification calls `--start` too, so both start `claude` in the same way.
The tests are in `~/.claude/hooks/tests/test_auto_summary.py`.
