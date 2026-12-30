# LfrCodeView

Read the code of a change without copying hashes around: `lfrCodeView` lists what
there is to look at in a picker and diffs whatever you select.

Loaded as the `lfrCodeView` shell function (short alias `lfrcv`) via the root
`lfrTools.sh`.

## Commands

| Command | Effect |
| --- | --- |
| `lfrCodeView` | Everything about the current branch: your uncommitted changes, the branch against its base, and one line per commit it adds. On master or a release branch: the whole history, 50 commits at a time. |
| `lfrCodeView -a [ticket]` | That ticket's commits on **every** ref instead: the copy on master, the backports on release branches. The ticket defaults to the one in the branch name (`LPD-12345-fix` -> `LPD-12345`). `--all` is the long form; `-h`/`--help` prints usage. |
| `lfrCodeView [-f] [-u] [path[:line[:end]]]` | A file of the whole worktree instead. See [View a file](#view-a-file). |

On a ticket branch that is what you want by default:

```
$ lfrcv
view> local   uncommitted         2 file(s), untracked included
      branch  vs upstream/master  4 commit(s) on top of it
       1  57a2c45  2026-07-29  LPD-99541 Baseline
       2  a41e18c  2026-07-29  LPD-99541 Test the language selector renders localized URLs
       3  3d170e7  2026-07-29  LPD-99541 Link the language selector to final localized URLs
       4  edd7a01  2026-07-29  LPD-99541 Add a getAlternateURLs overload that keeps the i18n path
```

At the start, `lfrCodeView` clears the screen and the scrollback of the terminal,
so the list starts on a clean view. In tmux, `ESC [3J` also clears the history of
the pane. Nothing is cleared when the output is not a terminal.

## What the picker offers

Before the list opens, one line shows each loading step: the base ref, the
commits, the local changes (`git status`), and the files of the worktree. In
liferay-portal, `git status` is the slow step: 2 seconds, and 9 seconds or more
when the files are not in the disk cache.

The same picker `lfrRepos` uses (`fzf`, or a numbered menu when `fzf` is missing),
with the highlighted entry previewed in the side pane: a diffstat for a commit
or the branch range, `git status --short` for the local entry. With exactly one
entry, `fzf` auto-selects it and its diff opens without showing the list:

| Entry | Shows |
| --- | --- |
| `files search a file` | The file search of the worktree, as `lfrcv -f`. `←` or `Esc` in it comes back to the list. The cursor starts after this row and the `base` row. |
| `base older commits` | The commits under the branch, in a list of their own. See [More commits](#more-commits). |
| `local uncommitted` | `git diff HEAD`, then each untracked file as a diff against nothing (`git diff HEAD` cannot see those) |
| `branch vs <base>` | `git diff <base>...HEAD`: everything the branch adds |
| `<n> <sha> <date> <subject>` | `git show <sha>` for one commit |
| `more <n> more commits` | Loads 50 more commits. See [More commits](#more-commits). |

Rows that do not apply are left out, so on a clean worktree you get just the
commits. Each commit starts with its number, from 1 on top (the newest). The
number of the last commit tells how many commits there are.

In a diff, each line of a hunk starts with its line number in the new file. A
removed line has no number. The `@@` line of each hunk shows the path of the
file, so you see the file of the hunk that you read. The number column has 7
characters, so the tabs stay aligned.

In tmux, the title of the pane shows the name of the file at the top of the
diff, also in a long file. While less shows the diff, a small script reads the
rows of the pane every 0.25 s. It finds the first row that is a whole line of
the diff, and sets the pane option `@lfr_code_view_file` to the file of that
line. The title of the pane in `~/.tmux.conf` shows that option. The rows of
the commit message and the stat show the first file.

### More commits

The list starts with 50 commits. If there are more, the last row is a `more`
row. `→` or `enter` on it loads 50 more, with the cursor on the first new
commit. The row stays until the last commit is loaded.

- On a branch, the commits are the ones on top of the base. The row tells how
  many are left.
- On master, or on another branch that is its own base (`release-2026.q1`), the
  commits are the whole history. The row shows `older commits` with no number,
  because a count of the million commits of liferay-portal takes 1 second.
- On a branch, the `base` row opens a list of the commits under the branch (the
  history of the merge base), 50 at a time, as on master. `←` (with an empty
  search input), `Esc`, or `q` goes back to the first list, on the `base` row. A
  diff opened there comes back to the list of the older commits. A new branch
  with no change also shows the `base` row.
- With `-a`, there is no `base` row, the `more` row has no number either, and each load reads all the refs again
  (14 seconds in liferay-portal).
- The search input searches only the commits that are loaded. The `more` row stays
  under the matches, so you can load older commits with the same text. If none
  of the new commits matches, the cursor stays on the `more` row.

### The search input

The search input of the picker searches the entries. From 3 characters, the 5
best tracked files that match also come on top, and the entries stay under
them, so you see both. If more files match, a `more` row after the files tells
how many are left, and `→` or `enter` on it shows 5 more, with the cursor on
the first new file. With 1 or 2 characters nearly each file of liferay-portal
matches, so only the entries show.

```
view> Playwright
      file    PlaywrightTestReport.java  modules/test/jenkins-results-parser/src/...
      file    PlaywrightTestBatch.java  modules/test/jenkins-results-parser/src/...
      ea92cc513fe88  2026-10-28  LPD-106813 Run Playwright from its own directory
```

- A file shows its name first, then its folder in dim text.
- A file whose name starts with the text comes first, then a file whose name
  contains it, then a file whose folder contains it. In each group a shorter
  name comes first, so `Layout.java` comes before `LayoutClone.java`.
- The text matches the whole path, so `admin/web/internal/portlet/action/Add`
  also works.
- A text in lower case matches each case. A text with a capital letter matches
  the case (the smart case of `fzf`).
- The side pane previews the file. `→` or `enter` opens it, as for an entry.
- Back from a file or a diff brings the list with the same text, on the same row.
  A new text shows 5 files again.
- Each key puts the cursor on the first row. `↑` on the first row goes to the
  last row, and `↓` on the last row goes to the first (`fzf --cycle`).
- If no row matches, `→` and `enter` do nothing, and the list stays open. If only
  the `more` row of the commits is left, they load 50 more commits.
- In the lists a click selects a row and the wheel moves the cursor (the mouse
  of `fzf`), and a double-click opens the row. In tmux a drag selects text and
  copies it, as in a view. While a list runs, lfrCodeView sets the pane option
  `@lfr_code_view_list`, and `~/.tmux.conf` then takes the drag from `fzf`. The
  double-click highlight works only in a view.

## The loop and its toolbar

Each view carries its keys, so there is nothing to remember. The keys of a diff
or a file sit on the bottom line of the view, after the percent of the view.
less has only one line for its prompt and does not wrap it, so the view shows
only the keys that fit the width of the screen, in the order of use (`b`, `v`,
`q` first). The width is read when the view opens. In tmux, after a split, a zoom,
or a resize, the keys change to fit the new width of the pane (pane option
`@lfr_code_view_toolbar`, and the `window-layout-changed` hook of `~/.tmux.conf`).

The keys of the lists (their footers and the more row) show the same buttons.
A click on a button of a footer does what its key does (`fzf` `click-footer`).
Each key shows as two buttons, as in the tmux bar: the keys on yellow, such as
`esc|b`, then the label on grey, such as `back` (`less -R` shows the colors of
the prompt).

In tmux the keys of the bottom line are clickable: a click on a key pushes it
(`back`, `edit`, `quit`, `open`, `added`, `mark`, `clear`, `search`, `next`, `prev`). `Esc` also goes
back to the list. tmux does both while a view of lfrCodeView runs (pane option
`@lfr_code_view_view`), and only when the bottom line shows the keys: at a
prompt of less, such as `/` search, `Esc` stays `Esc`. In the same way, tmux
runs the script of the marks for `s`, `x`, and `a`, and for a click on `mark`,
`clear`, and `added`. A lesskey command would make less leave its screen
to run the script, so the shell screen would show for a moment. A lesskey binding cannot
give `Esc` alone, because the arrow keys also start with `Esc`.

| Where | Toolbar | Keys |
| --- | --- | --- |
| the list | on the picker's bottom border | `↑` `↓` move, `→` or `enter` view the highlighted entry, `esc`, `ctrl-c`, or `q` in an empty search input quit (`←` moves in the input) |
| a diff | the bottom line of the view | `←`, `esc`, or `b` back to the list, `v` edit the file of the top line of the screen at that line (a line of the stat, such as ` a.txt | 4 ++`, opens the first change of that file; another header line opens the first change of the next file; the worktree copy, so for an old commit the line can be moved), `o` open a file of this diff (a picker over its files; one file opens at once; the worktree copy, not the copy of the commit; the file opens on its first changed lines of this diff, marked, so for an old commit the lines can be moved), `a` show only the added code (see [Only the added code](#only-the-added-code)), a double-click on a word marks it in a color (see [Highlight a word](#highlight-a-word)), `s` mark the selected word, `x` clear the marks, `n` next match, `m` or `N` previous match (`m` is next to `n`), `p` or `%` go to a percent, such as `50p`, `q` quit |

The arrows drive the whole thing (right goes in, left comes back out) and the
letters still work, so use whichever you reach for. One `lfrCodeView` reads as
many diffs as you want, in a loop, until you close it. Nothing is written: no
index, stash, or checkout is touched.

Coming back does not lose your place: the list reopens with the cursor on the
entry you just read, not at the top (`fzf --sync --bind start:pos(N)`, with the
line resolved from the entry's value; the numbered fallback has no cursor to
restore). So reading a branch commit by commit is just left, down, right.

Going back works inside the diff itself, without leaving the pager first: `less`
is started with a `LESSKEYIN` file that rebinds `b` and the left arrow to quit
with an exit status of their own (98), which the loop reads as "back to the list"
while `q` still means quit. That needs `less` 582 or newer (`LESSKEYIN` in source
form), which is the pager unless `GIT_PAGER` or `PAGER` says otherwise; with any
other pager the same choice is asked as a one-key prompt right after it exits
(`←`, `b`, or a bare Enter go back; anything else quits; with no interactive
stdin the loop just ends).

Rebinding the left arrow costs only left horizontal scrolling, which wrapped
diffs do not use, and `ESC-(` still does it. The right arrow does nothing in a
view: its scroll to the right left the short lines of a wrapped diff empty, and
the left arrow could not undo it. `ESC-)` still scrolls to the right.

On the `less`-582 path the pager runs without `-F` on purpose, so a diff that
fits on one screen still waits, and without `-X`, so closing it clears the diff
and the list comes back on a clean screen. The fallback default is `less -FRX`,
where a one-screen diff exits immediately and stays on screen.

The list keys and the preview are `fzf`'s. Without `fzf` the list is the numbered
menu `lfrRepos` falls back to, answered with a number; the diff keys work either
way.

There is no ticket filter on the branch listing, on purpose: every commit the
branch adds on top of its base is the change, so the range already says it. The
ticket only matters for `-a`, which has to search all of history.

## View a file

`lfrCodeView` with a path views a file of the worktree, not a diff. Without `-a`,
an argument is always a file. `-f` alone opens the picker on all the files.
`-u` adds the untracked files to the picker. It is not the default: in
liferay-portal the scan of the untracked files takes about 3 seconds, and the
list of the tracked files (134,545) takes 0.15 seconds.

| Argument | Effect |
| --- | --- |
| `Foo.java` | A path that exists (from the current folder or the top of the worktree) opens at once, also an untracked one. Other text is the query of a picker over each tracked file of the worktree. |
| `Foo.java:10` | Opens at line 10, and marks it. |
| `Foo.java:10:15` or `Foo.java:10-15` | Opens at line 10, and marks the lines 10 to 15. |

The line applies only to the first file. If one file matches the query, it opens
at once (`fzf --select-1`). The file picker needs `fzf`. It calls `fzf` directly on a
temp file, not through `_lfrPick`: `_lfrPick` holds the list in a bash variable,
and for liferay-portal that takes 7 seconds, against 0.3 seconds with the file. The file view shows the line numbers, the whole path of
the file on top (folded to the width), and the keys with the percent on the
bottom line:

| Key | Effect |
| --- | --- |
| `←`, `esc`, or `b` | Back to the list, on the same file. |
| `v` | Edit the file at the current line, in `VISUAL`, then `EDITOR`, then `nano`. nano starts with `-L`, so a save does not add a final newline that the file does not have. less reloads the file after the edit, and keeps the place. |
| `/` | Search. |
| `q` | Quit. |

The column after the line number marks the lines that are not committed, from
`git diff -U0 HEAD`: a green `+` for an added line, a yellow `~` for a changed
line, and a red `-` on the line after a removed part. The view is written again
after each edit, so the marks show the edit at once.

less opens the file itself, and `LESSOPEN` adds the line numbers and the marks.
The built-in `v` of less stops on a warning for a `LESSOPEN` file. So `v` runs the
editor through the `#` command of less, with `%lj` (the line at the jump
position). Tabs show 4 columns wide (`less -x4`).

### Highlight a word

In tmux, a double-click on a word in a view of lfrCodeView marks each
occurrence of the word in a color. The marks of the words before stay, so you
can follow some variables at the same time. The first word gets white. Each
next word gets a color that no word before it had:
yellow, green, cyan, magenta, red, blue, orange, pink, lime, sky blue,
purple, brown, teal, gold, salmon, and dark grey. No word gets reverse video:
reverse uses the color of the line, so on a red or a green line it looked the
same as another color. After these 17 colors, the list
starts again, but it skips the colors of the marked words. Only whole words
match:
`alpha` does not mark `alphaBeta`.

- If a double-click is hard, select the word with a drag, then press `s` or
  click `mark`. The script marks the text that was selected last in tmux (`tmux
  show-buffer`). Text of more than one line marks nothing, and so does text
  that is not a whole word of the view, such as a part of a word.
- A double-click, `s`, or `mark` on a marked word removes its mark. The next new word does
  not take its color: it gets the next color of the list.
- `s` acts only on a new selection. If a mark used the selection before, `s`
  does nothing. So a second `s` does not undo the first one. To remove the
  mark, select the word again, then press `s`.
- `n` goes to the next marked word, and `m` or `N` to the previous one, from
  each of the words.
- `x` (or a click on `clear`) removes all the marks.
- The marks stay after an edit with `v`. Each new view starts with no marks.

less here uses GNU regex, so one search cannot give each word its own color.
So the script of `_lfrCodeViewMarker` (perl) writes the marks into a copy of
the view, and less reloads it (`R`). After `R` the script searches all the
marked words (`/`, `^K`), so `n` and `m` work, and `ESC u` hides the search
color, which would cover the marks. less keeps the byte position of the top
line on `R`. So each line of the view ends with an invisible filler code
(`ESC [0...0m`, 96 bytes), and the marks of a line use bytes of its filler.
The lines keep their length, and `R` alone keeps the place, with no jump. If
the marks of a line need more bytes than its filler has, or after `a`, the
script types `=` before `R`. `=` shows `line N` (less `-P=line %lj`). After
`R` the script goes back to line N, and `^L` draws the screen again. While a view runs, the pane option
`@lfr_code_view_mark` gives tmux the path of the script.

In another less, such as `man`, a double-click searches the word as plain text
(`/`, `^K`, and `^R`). less then highlights each occurrence, and the view stays
where it is (`^K`). `n` goes to the next one, `N` to the previous one,
and `Esc` `u` clears the highlight. The word also goes to the clipboard, as
before. The binding is `DoubleClick1Pane` in `~/.tmux.conf`
(dev-config). It acts only when the program of the pane is `less` or `man`. So
the diff view starts less with a process substitution, not a pipe: with a pipe,
tmux sees `bash`.

The mouse wheel scrolls less 3 lines a step, through `WheelUpPane` and
`WheelDownPane` in the same file. less does not ask for the mouse, so tmux
would drop the wheel event. `less --mouse` is not used: with it, the clicks go to
less, and the double-click stops working.

## Only the added code

In a diff, press `a` (or click `added`) to hide the removed lines (`-`).
The view then shows the code as it is now. Press `a` again to show the removed
lines. The view stays at the same line. A removed line at the top goes to the
line after it. The marks stay. `v` still opens the right line: the edit script
reads the view, and its map counts only the new lines. Only the lines in the
hunks go: the `--- a/` header lines stay.

## Base ref

The branch is compared against the first of these that exists:
`LFR_CODE_VIEW_BASE`, `LFR_WORKTREE_BASE` (from `LfrCommon/repos.local.conf`),
`upstream/master`, `origin/master`, `master`, `origin/main`, `main`. Keep it
fetched (for example with `lfrGitUpdateMaster`) or the commit list drifts.
