# lfr-code-view.sh - read the code of a change without copying hashes around.
#
# Source this from your shell rc (normally via the root lfrTools.sh). It defines:
#     lfrCodeView   pick a commit (or your local changes) from a picker and diff it
#
# The picker lists your local changes, the whole branch against its base, and one
# line per commit the branch adds, previewing each entry's diffstat. On master, or
# on another branch that is its own base, it lists the whole history. The list
# starts with 50 commits, and a more row loads 50 more, until the last commit.
# On a branch, the base row opens a list of the commits under the branch.
# Picking one runs `git show` / `git diff` in your pager; from there the left arrow
# (or b) comes back to the list, on the same entry, and q ends it. So one
# lfrCodeView reads through a whole change, diff by diff.
#
# With -a it lists a ticket's commits across every ref instead (the copy on
# master, the backports on release branches). The ticket defaults to the one in
# the current branch name (LPD-12345-foo -> LPD-12345).
#
# With a path (or -f) it views a file of the worktree instead, from a line and
# with a range of lines marked: lfrCodeView Foo.java:10:15.

_lfrCodeViewHelp() {
	cat <<-'EOF'
		lfrCodeView - view the code of a change from a picker (short alias lfrcv).

		Usage:
		  lfrCodeView               the current branch: local changes + commits
		  lfrCodeView -a [ticket]   that ticket's commits on every ref instead,
		                            so the master copy and the release-branch
		                            backports too (ticket defaults to the one in
		                            the branch name, LPD-12345-fix -> LPD-12345)
		  lfrCodeView [-f] [-u] [path[:line[:end]]]
		                            a file of the whole worktree instead: a path
		                            that exists opens at once, another text is
		                            the query of a picker over the tracked files
		                            (-u adds the untracked files, a scan of 3
		                            seconds in liferay-portal). Foo.java:10 opens at
		                            line 10, Foo.java:10:15 or Foo.java:10-15
		                            also marks the lines 10 to 15. Without -a, an
		                            argument is always a file. -f alone opens the
		                            picker on all the files.

		In a file:  left, esc, or b back to the list    v edit at the current line
		            / search    q quit
		After the line number, a green + marks an uncommitted added line, a
		yellow ~ a changed line, and a red - the line after a removed part.
		The marks come again after each edit.
		The editor is VISUAL, then EDITOR, then nano (with -L: no added final
		newline). less reloads the file after the edit. In tmux, a double-click
		on a word marks each occurrence in a color, and the marks of the words
		before stay. Or select a word, then press s (or click mark). A
		double-click or s on a marked word removes its mark. s acts
		only on a new selection. x
		clears all the marks. n goes to the next marked word, m or N to the
		previous one. p goes to a percent, such as 50p.

		At the start, lfrCodeView clears the screen and the scrollback of the
		terminal (in tmux, the history of the pane).

		The picker lists, leaving out what does not apply, and previews the
		highlighted entry (a diffstat; local previews git status --short; a file
		previews its first lines):

		  files  search a file  the file search of the worktree (as -f)
		  base   older commits the commits under the branch, in their own list
		                       (50 at a time). left (with an empty search
		                       input), esc, or q goes back to the first list
		  local  uncommitted   git diff HEAD, then each untracked file
		  branch vs <base>     git diff <base>...HEAD, all the branch adds
		  <sha> <date> <sub>   git show <sha>, one line per commit
		  more                 load 50 more commits, until the last one

		On master (or a release branch) the commits are the whole history of
		the branch. On another branch they are the commits on top of the base.
		The list starts with 50 commits. The search input searches only the
		commits that are loaded, and the more row stays under the matches.

		The search input of the picker searches the entries. From 3 characters,
		the 5 best tracked files that match also come on top, and the entries stay
		under them. If more files match, the more row after the files shows 5
		more. If no row matches, right and enter do nothing. A click selects
		a row, and a double-click opens it. In tmux a drag selects text, as
		in a view. A file
		whose name starts with the text comes first, then a file whose name
		contains it, then a file whose folder contains it. Open a
		file or an entry the same way, and back brings the list with the same
		query, on the same row.

		The keys of the list sit on its bottom border. The keys of a view sit on
		its bottom line, after the percent, as many as fit the width of the
		screen, in the order of use. In tmux they fit the pane again after a
		split, a zoom, or a resize. In tmux a click on a key of the bottom
		line pushes that key. The file view shows the whole path of the
		file on top. The arrows drive the whole thing:

		  in the list   up/down move    right or enter view
		                esc or ctrl-c quit, and q in an empty search input
		  in a diff     left, esc, or b back to the list    q quit
		                right does nothing (ESC-) scrolls to the right)
		                v edit the file of the top line of the screen, at
		                that line (a line of the stat opens the first change
		                of its file, another header line the first change
		                of the next file). It is the copy in the worktree, so
		                for an old commit the line can be moved.
		                o open a file of this diff (a picker over its files,
		                in the worktree as they are now). The file opens on
		                its first changed lines of the diff, marked.
		                a show only the added code: the view hides the
		                removed lines, so you see the code as it is now.
		                Press a again to show them. v still opens the
		                right line.

		So it loops through as many diffs as you want until you close it. Going back
		works inside the diff itself (left and b are rebound in the pager), no need
		to leave it first, and the list reopens on the entry you just read rather
		than at the top, so walking a branch commit by commit is left, down, right.
		Nothing is written: no index, stash, or checkout.

		That rebinding needs less 582 or newer, which is the pager unless you set
		GIT_PAGER or PAGER; with another pager the same choice is asked once it
		exits. The list keys are fzf's; without fzf it is a numbered menu you
		answer with a number, and only the diff keys apply.

		The branch listing has no ticket filter on purpose: every commit on top of
		the base is the change. The ticket only matters for -a.

		LFR_CODE_VIEW_BASE overrides the ref the branch is compared against
		(default: the release branch or the patch tag that the branch name
		carries, then LFR_WORKTREE_BASE, upstream/master, origin/master, master,
		origin/main, main). Keep it fetched, e.g. with lfrGitUpdateMaster.
	EOF
}

# Show the loading step $1 on one line of the terminal, in place of the step
# before it. With no argument, clear the line. In a big worktree the start can
# be slow (git status scans each file), so the steps show what runs. Nothing
# shows when stderr is not a terminal.
_lfrCodeViewStep() {
	[ -t 2 ] || return 0

	if [ -n "${1:-}" ]; then
		printf '\r\033[K\033[2mlfrCodeView: %s...\033[0m' "${1}" >&2
	else
		printf '\r\033[K' >&2
	fi
}

# Clear the screen and the scrollback of the terminal, so the view starts clean.
# ESC [3J clears the scrollback, also the history of a tmux pane. Nothing
# happens when stdout is not a terminal.
_lfrCodeViewClear() {
	[ -t 1 ] || return 0

	printf '\033[H\033[2J\033[3J'
}

# Echo the first base ref that exists, to compare the branch against.
_lfrCodeViewBase() {
	local ref

	for ref in "${LFR_CODE_VIEW_BASE:-}" "$(_lfrBranchBase 2>/dev/null)" \
		"${LFR_WORKTREE_BASE:-}" upstream/master \
		origin/master master origin/main main; do
		[ -n "${ref}" ] || continue
		git rev-parse --verify -q "${ref}" >/dev/null 2>&1 && { printf '%s\n' "${ref}"; return 0; }
	done

	return 1
}

# Emit the "<value>\t<label>" picker line for the local or range entry: $1 is the
# value, $2 to $4 the three columns, each padded and coloured apart.
_lfrCodeViewLine() {
	printf '%s\t%s%-7s%s %s%-19s%s %s%s%s' "${1}" \
		"${LFR_PICK_COLOR_BRANCH}" "${2}" "${LFR_PICK_COLOR_OFF}" \
		"${LFR_PICK_COLOR_PATH}" "${3}" "${LFR_PICK_COLOR_OFF}" \
		"${LFR_PICK_COLOR_STATE}" "${4}" "${LFR_PICK_COLOR_OFF}"
}

# Emit one "commit:<sha>\t<label>" picker line per commit, newest first, for the
# git log arguments given after $1 and $2. $1 is the number of commits to list.
# If there are more, the last row is a "more" row with the value
# more-commits:<$1>. $2 is the number of all the commits, for the label of that
# row, or empty if a count is too slow (the history of liferay-portal has a
# million commits). The label of a commit starts with the number of the row,
# from 1 on top, so the last row shows how many commits there are.
_lfrCodeViewCommits() {
	local commits max="${1}" total="${2}"
	shift 2

	# One commit more than the list shows tells if a more row is necessary.
	commits="$(git log --max-count="$((max + 1))" --date=format:'%Y-%m-%d' \
		--format="commit:%H"$'\t'"${LFR_PICK_COLOR_PATH}%h${LFR_PICK_COLOR_OFF}  ${LFR_PICK_COLOR_STATE}%cd${LFR_PICK_COLOR_OFF}  ${LFR_PICK_COLOR_SUBJECT}%s${LFR_PICK_COLOR_OFF}" \
		"$@")"
	[ -n "${commits}" ] || return 0

	printf '%s\n' "${commits}" | awk -v max="${max}" -v total="${total}" \
		-v on="${LFR_PICK_COLOR_BRANCH}" -v off="${LFR_PICK_COLOR_OFF}" '
		NR <= max { lines[NR] = $0 }
		END {
			shown = NR < max ? NR : max
			width = length(shown "") < 2 ? 2 : length(shown "")
			for (n = 1; n <= shown; n++) {
				i = index(lines[n], "\t")
				printf "%s%" width "d  %s\n", substr(lines[n], 1, i), n, substr(lines[n], i + 1)
			}
			if (NR > max)
				printf "more-commits:%d\t%smore   %s %s  \033[1;30;43m →|enter \033[0;97;100m 50 more \033[0m\n", max, on, off, (total == "" ? "older commits" : (total - max) " more commits")
		}'
}

# Echo the path of a lesskey file that rebinds b and the left arrow to "quit with
# status 98" (the code of b itself), so either one sends us back to the list from
# inside a diff while q still just quits. Written once per machine, in source form,
# which less reads from LESSKEYIN since 582. Fails when the pager is not less, when
# less is older than that, or when the file cannot be written; the caller then asks
# after the pager exits instead.
#
# $1 and $2 are optional: a name for the file, and more lesskey lines after the
# #command line (the file view adds its edit key so).
_lfrCodeViewKeys() {
	local name="${1:-lesskey}" extra="${2:-}" pager="${GIT_PAGER:-${PAGER:-less}}" version file

	case "${pager%% *}" in *less) ;; *) return 1 ;; esac

	version="$(less --version 2>/dev/null | grep -oE '[0-9]+' | head -1)"
	[ -n "${version}" ] && [ "${version}" -ge 582 ] || return 1

	# \kl is lesskey's name for the left arrow, which resolves to the terminfo
	# sequence (ESC O D, since less puts the keypad in transmit mode); ESC [ D is the
	# same key on a terminal that did not switch, so bind both. Rebinding it costs
	# only left horizontal scrolling, which diffs (wrapped by default) do not use,
	# and ESC-( still does that. m goes to the previous match, as N does: m is
	# next to n. m was "set a mark", which the views do not need (v sets its mark
	# with set-mark). p and % still go to a percent. The right arrow (\kr, ESC [ C)
	# does nothing: it scrolled half a screen to the right, so the short lines of a
	# wrapped diff went empty, and the left arrow goes back, so it could not undo
	# that. ESC-) still scrolls to the right. Rewritten every time, so an older file
	# from a previous version cannot linger.
	file="${TMPDIR:-/tmp}/lfr-code-view.${USER:-user}.${name}"
	printf '#command\nb quit b\n\\kl quit b\n\\e[D quit b\n\\kr noaction\n\\e[C noaction\nm reverse-search\n%s' "${extra}" >"${file}" 2>/dev/null || return 1

	printf '%s\n' "${file}"
}

# Ask, once a diff is closed, whether to go back to the list. Succeeds on b (or
# Enter) so the caller loops, fails on anything else so it leaves. Only needed for
# pagers we cannot bind b in (see _lfrCodeViewKeys).
_lfrCodeViewAgain() {
	local key rest

	[ -t 0 ] || return 1

	printf '\n%s > ' "$(_lfrCodeViewButtons '←|b back' 'q quit')" >&2

	# Ignore any other key and wait for the next one, so a stray key does not quit.
	while true; do
		read -rsn1 key || { printf '\n' >&2; return 1; }

		# An arrow arrives as ESC plus two more bytes, so pick those up before deciding;
		# a bare Esc (nothing follows) stays a quit.
		if [ "${key}" = $'\e' ]; then
			rest=""
			read -rsn2 -t 0.2 rest
			key="${key}${rest}"
		fi

		case "${key}" in
		b | B | $'\e[D' | $'\eOD') printf '\n' >&2; return 0 ;;
		q | Q | $'\e') printf '\n' >&2; return 1 ;;
		esac
	done
}

# Write one entry's diff to stdout, colored, for the pager to page. "local" is
# everything uncommitted: the tracked changes, then each untracked file as a diff
# against nothing (git diff HEAD cannot see those). $1 is the picker value, $2 the
# base ref. --stat=1000 keeps each path whole: at the terminal width git shortens a
# long one behind a leading "...", and the pager wraps it instead.
_lfrCodeViewDiff() {
	local value="${1}" base="${2}" file

	case "${value}" in
	commit:*) git show --color=always --patch --stat=1000 "${value#commit:}" ;;
	range) git diff --color=always --patch --stat=1000 "${base}...HEAD" ;;
	local)
		git diff --color=always --patch --stat=1000 HEAD

		while IFS= read -r file; do
			git diff --color=always --no-index --patch --stat=1000 /dev/null "${file}"
		done < <(git ls-files --others --exclude-standard)
		;;
	*) return 1 ;;
	esac
}

# Run fzf with $@ as a list of lfrCodeView. fzf keeps the mouse, so a click
# selects a row and the wheel scrolls. In tmux the pane option
# @lfr_code_view_list is set while the list runs: ~/.tmux.conf then takes the
# drag from fzf, so a drag selects text, as in a view. A double-click goes to
# fzf and opens the row. tmux cannot see fzf itself, as the command of the pane
# is still bash.
_lfrCodeViewFzf() {
	local status

	[ -n "${TMUX_PANE}" ] && tmux set -p -t "${TMUX_PANE}" @lfr_code_view_list 1 2>/dev/null
	fzf "$@"
	status="$?"
	[ -n "${TMUX_PANE}" ] && tmux set -p -u -t "${TMUX_PANE}" @lfr_code_view_list 2>/dev/null

	return "${status}"
}

# Echo the width of the screen, or 80 without a terminal.
_lfrCodeViewWidth() {
	local width

	width="$(stty size </dev/tty 2>/dev/null | cut -d' ' -f2)"
	[ "${width:-0}" -gt 20 ] 2>/dev/null || width=80

	printf '%s\n' "${width}"
}

# Echo each key of $@ as two buttons, as in the tmux bar, with a space between
# the keys. Each argument is "keys label", such as "esc|b back": the keys show
# on yellow and the label on grey. less -R and fzf show the colors.
_lfrCodeViewButtons() {
	local key buttons=""

	for key in "$@"; do
		buttons="${buttons}${buttons:+ }"$'\e[1;30;43m'" ${key%% *} "$'\e[0;97;100m'" ${key#* } "$'\e[0m'
	done

	printf '%s\n' "${buttons}"
}

# Echo the --bind of fzf that makes the buttons of a footer work: a click on a
# key or its label does what the key does. The other words of a footer do
# nothing.
_lfrCodeViewFooterClick() {
	printf '%s\n' 'click-footer:transform:case "${FZF_CLICK_FOOTER_WORD}" in "↑"|up) echo up ;; "↓"|down) echo down ;; "→|enter"|view) [ "${FZF_MATCH_COUNT}" -gt 0 ] && echo accept ;; "←|esc"|"esc|q"|back|quit) echo abort ;; esac'
}

# Echo the path of a sh script that fits the keys of a view to a width. Its
# arguments are the width, a pane, the file of the width, and the keys. Each key
# is "keys label", such as "esc|b back", drawn as _lfrCodeViewButtons draws it.
# With no pane, it echoes the prompt of less: the percent, then each key that
# fits the width, in that order. less has one line for the prompt, with no wrap,
# and when the line is too long it cuts the start, so the percent and b would be
# lost. A key that does not fit is left out. With a pane, it gives the prompt to
# the less of the pane (-P), so the keys fit the pane after a split, a zoom, or a
# resize. It does that only if the width changed, and only if the bottom line
# ends with a key within 1 s, so not at a prompt of less, such as / search.
# Ctrl+V lets the Escape of the colors into the prompt.
_lfrCodeViewToolbar() {
	local file="${TMPDIR:-/tmp}/lfr-code-view.${USER:-user}.toolbar.sh"

	cat >"${file}" 2>/dev/null <<-'EOF' || return 1
		width="$1" pane="$2" state="$3"
		shift 3
		esc="$(printf '\033')"
		prompt='?pB%pB\%:-.'
		used=4

		for key in "$@"; do
			keys="${key%% *}"
			label="${key#* }"

			# A space, then " keys " and " label ".
			[ $((used + 5 + ${#keys} + ${#label})) -lt "$width" ] || continue
			prompt="$prompt $esc[1;30;43m $keys $esc[0;97;100m $label $esc[0m"
			used=$((used + 5 + ${#keys} + ${#label}))
		done

		if [ -z "$pane" ]; then
			printf '%s\n' "$prompt"
			exit 0
		fi

		[ "$(cat "$state" 2>/dev/null)" = "$width" ] && exit 0

		# tmux runs the script before less draws the bottom line again, so look a
		# few times.
		shown=
		tries=0

		while [ -z "$shown" ] && [ "$tries" -lt 10 ]; do
			[ "$tries" -gt 0 ] && sleep 0.1
			tries=$((tries + 1))
			line="$(tmux capture-pane -p -t "$pane" 2>/dev/null | tail -n 1 | sed 's/ *$//')"

			for key in "$@"; do
				case "$line" in *" ${key#* }") shown=1 ;; esac
			done
		done

		[ -n "$shown" ] || exit 0

		printf '%s\n' "$width" >"$state"
		set -- send -t "$pane" -l -- -P
		rest="$prompt"

		while :; do
			part="${rest%%"$esc"*}"
			[ -n "$part" ] && set -- "$@" \; send -t "$pane" -l -- "$part"
			[ "$part" = "$rest" ] && break
			set -- "$@" \; send -t "$pane" C-v Escape
			rest="${rest#*"$esc"}"
		done

		tmux "$@" \; send -t "$pane" Enter
	EOF

	printf '%s\n' "${file}"
}

# Echo the prompt of less for a view: the percent, then each key of $@ that
# fits the width of the screen, in that order (see _lfrCodeViewToolbar).
_lfrCodeViewPrompt() {
	local script

	script="$(_lfrCodeViewToolbar)" || return 1
	sh "${script}" "$(_lfrCodeViewWidth)" "" "" "$@"
}

# Write the script $1 that gives the keys of $@ to the less of a pane, after a
# split, a zoom, or a resize, and echo the prompt for the width of now. Its
# arguments are the width and the pane. The width of now goes in $1.width.
_lfrCodeViewToolbarFile() {
	local file="${1}" script width

	shift
	script="$(_lfrCodeViewToolbar)" || return 1
	width="$(_lfrCodeViewWidth)"
	printf 'exec sh %q "$1" "$2" %q' "${script}" "${file}.width" >"${file}"
	printf ' %q' "$@" >>"${file}"
	printf '\n' >>"${file}"
	printf '%s\n' "${width}" >"${file}.width"
	sh "${script}" "${width}" "" "" "$@"
}

# Write the path $2 to the file $1, in reverse video, cut into rows that fit the
# width of the screen, and echo the number of rows. less shows the rows on top
# of the file view (--header), so the whole path stays while you scroll. less
# does not wrap a header line, so the rows are cut here.
_lfrCodeViewHeader() {
	local file="${1}" path="${2}" width

	width="$(_lfrCodeViewWidth)"

	printf '%s\n' "${path}" | awk -v width="$((width - 1))" -v file="${file}" '
		{
			for (i = 1; i <= length($0); i += width) {
				printf "\033[7m%s\033[0m\n", substr($0, i, width) >file
				n++
			}
		}
		END { print n }'
}

# Echo the path of an awk program that maps a line of a diff to the file and the
# line in the new version: "path<TAB>line". t is the line of the diff. A line of
# the stat (" path | 4 ++") maps to the first line of the first hunk of that
# path. Another line in the header (the commit message, diff --git, ---, +++)
# maps to the first line of the next hunk. If the path of a stat line has no
# hunk (a deleted or a binary file), it maps as another header line. A removed
# line maps to the new line at its place.
_lfrCodeViewDiffMap() {
	local file="${TMPDIR:-/tmp}/lfr-code-view.${USER:-user}.diffmap.awk"

	cat >"${file}" 2>/dev/null <<-'EOF' || return 1
		# The new path of a stat line: "a => b" is b, "x/{a => b}/y" is x/b/y.
		function statPath(text,    i, path, inner) {
			i = index(text, " | ")
			if (!i || substr(text, i + 3) !~ /^ *([0-9]+|Bin)/) return ""
			path = substr(text, 2, i - 1)
			sub(/ +$/, "", path)
			if (match(path, /\{[^}]* => [^}]*\}/)) {
				inner = substr(path, RSTART + 1, RLENGTH - 2)
				sub(/.* => /, "", inner)
				path = substr(path, 1, RSTART - 1) inner substr(path, RSTART + RLENGTH)
				gsub(/\/\/+/, "/", path)
				sub(/^\//, "", path)
			}
			else if (path ~ / => /) sub(/.* => /, "", path)
			return path
		}
		function found(path, at) {
			if (target == "" || path == target) { print path "\t" (at ? at : 1); done = 1; exit }
			if (other == "") other = path "\t" (at ? at : 1)
		}
		{ sub(/^\033\[2;37m[ 0-9]*\033\[0m /, ""); gsub(/\033\[[0-9;]*[mK]/, "") }
		NR == t { want = 1; if (!hunk && /^ /) target = statPath($0) }
		/^diff --git / { file = ""; hunk = 0; next }
		!hunk && /^\+\+\+ / { file = substr($0, 5); sub(/^b\//, "", file); if (file == "/dev/null") file = ""; next }
		/^@@ / {
			hunk = 1
			match($0, /\+[0-9]+/)
			n = substr($0, RSTART + 1, RLENGTH - 1) + 0
			if (want && file != "") found(file, n)
			next
		}
		!hunk { next }
		/^[ +]/ { line = n++ }
		/^-/ { line = n }
		want && file != "" && target == "" { found(file, line) }
		END { if (!done && other != "") print other }
	EOF

	printf '%s\n' "${file}"
}

# Echo the path of a sh script that opens the editor on the file at a line of a
# diff. less runs it with the line ($1). The environment gives the diff, the awk
# map, the top of the worktree, and the editor. A path that is not under the top
# is relative to the current folder: git diff --no-index writes the untracked
# files so.
_lfrCodeViewDiffEdit() {
	local file="${TMPDIR:-/tmp}/lfr-code-view.${USER:-user}.diffedit.sh"

	cat >"${file}" 2>/dev/null <<-'EOF' || return 1
		at="$(awk -v t="$1" -f "${LFR_CODE_VIEW_MAP}" "${LFR_CODE_VIEW_DIFF}")"
		file="${at%	*}"
		line="${at##*	}"

		if [ -z "${at}" ]; then
			message="lfrCodeView: no file at this line of the diff."
		elif [ -f "${LFR_CODE_VIEW_TOP}/${file}" ]; then
			exec ${LFR_CODE_VIEW_EDITOR} "+${line}" "${LFR_CODE_VIEW_TOP}/${file}"
		elif [ -f "${file}" ]; then
			exec ${LFR_CODE_VIEW_EDITOR} "+${line}" "${file}"
		else
			message="lfrCodeView: ${file} is not in the worktree."
		fi

		printf '%s Press Enter. ' "${message}"
		read -r _
	EOF

	printf '%s\n' "${file}"
}

# Echo the path of a perl script that colors the marked words of a view. Its
# arguments are the raw view, the view that less shows, the file of the marks,
# and an action: render, add WORD PANE, buffer, added, or clear. Each line of the marks file
# is a color index, a tab, and a word, after a first line next=N. add marks the
# word, or removes the mark of a marked word, so a second double-click on a word
# takes its color away. The first word gets white, and each next word gets the next color of the list (N), also
# when a word before lost its mark. So a new word does not get the color of a
# word before it, until the 17 colors are used. Then the list starts again, and
# skips the colors of the marked words. No color is reverse video: reverse uses
# the color of the line, so it can look the same as another color. A word only matches as a
# whole word. The script keeps the color of the line after each word: it
# writes again the color codes since the last reset. After add, the script
# makes tmux reload the view in less (R) and search all the marked words, so n
# and p go from one to the next. ESC u then hides the search color of less,
# which would cover the marks. With no marks left, ESC U clears the search.
_lfrCodeViewMarker() {
	local file="${TMPDIR:-/tmp}/lfr-code-view.${USER:-user}.mark.pl"

	command -v perl >/dev/null 2>&1 || return 1

	cat >"${file}" 2>/dev/null <<-'EOF' || return 1
		use strict;
		use warnings;

		my ($raw, $shown, $marks, $action, $word, $pane) = @ARGV;
		my $from_less = $action eq 'buffer' || $action eq 'clear' || $action eq 'added';

		# tmux runs s, x, and a with the pane. less runs them in the pane.
		$pane = $ENV{TMUX_PANE} if $from_less && (!defined $pane || $pane eq '');

		# The tmux buffer of the last selection. A mark from tmux (a double-click,
		# s, or mark) copies the selection into a new buffer, so the buffer tells
		# if the selection is new.
		my $top = '';
		if ($action eq 'buffer' || ($action eq 'add' && defined $pane && $pane ne '')) {
			($top) = `tmux list-buffers -F '#{buffer_name} #{buffer_created}' 2>/dev/null`;
			$top //= '';
			chomp $top;
		}

		# buffer marks the text that was selected last in tmux (key s), in the pane
		# of the view. Text of more than one line marks nothing. A selection that
		# a mark used before marks nothing, so a second s does not undo the first.
		if ($action eq 'buffer') {
			exit 0 if $top eq '';
			my ($name) = split / /, $top;
			$word = `tmux show-buffer -b '$name' 2>/dev/null`;
			$word =~ s/^\s+|\s+$//g;
			exit 0 if $word =~ /\n/;
			$action = 'add';
		}
		my @colors = (
			"\e[30;107m", "\e[30;43m", "\e[30;42m", "\e[30;46m", "\e[30;45m", "\e[97;41m", "\e[97;44m",
			"\e[30;48;5;208m", "\e[30;48;5;213m", "\e[30;48;5;154m", "\e[30;48;5;117m", "\e[97;48;5;93m",
			"\e[97;48;5;130m", "\e[97;48;5;30m", "\e[30;48;5;220m", "\e[30;48;5;210m", "\e[97;48;5;240m");
		my %index;
		my $next = 0;
		my $added = 0;
		my $used = '';

		if (open my $in, '<', $marks) {
			while (<$in>) {
				chomp;
				if (/^next=(\d+)$/) {
					$next = $1;
					next;
				}
				if (/^buffer=(.*)$/) {
					$used = $1;
					next;
				}
				if (/^added=(\d)$/) {
					$added = $1;
					next;
				}
				my ($i, $w) = split /\t/, $_, 2;
				$index{$w} = $i if defined $w && $w ne '';
			}
			close $in;
		}

		if ($action eq 'add') {
			exit 0 if $from_less && $top eq $used;
			$used = $top if $top ne '';
			exit 0 if !defined $word || $word !~ /\S/;
			if (exists $index{$word}) {
				delete $index{$word};
			}
			else {
				# A selection that is not a whole word of the view, such as a part of a
				# word, marks nothing: the search would stop less with an error.
				open my $in, '<', $raw or die "$raw: $!\n";
				my $text = do { local $/; <$in> };
				close $in;
				$text =~ s/\e\[[0-9;]*m//g;
				my $p = whole($word, quotemeta($word), '(?<!\w)', '(?!\w)');
				exit 0 if $text !~ /$p/;
				my %used = map { $_ => 1 } values %index;
				my $n = $next;
				$n++ while $used{$n % @colors} && $n < $next + @colors;
				$index{$word} = $n % @colors;
				$next = $n + 1;
			}
		}
		elsif ($action eq 'clear') {
			%index = ();
			$next = 0;
		}
		elsif ($action eq 'added') {
			$added = $added ? 0 : 1;
		}

		my @words = sort { $index{$a} <=> $index{$b} } keys %index;

		sub whole {
			my ($w, $p, $left, $right) = @_;
			return ($w =~ /^\w/ ? $left : '') . $p . ($w =~ /\w$/ ? $right : '');
		}

		open my $src, '<', $raw or die "$raw: $!\n";
		my @lines = <$src>;
		close $src;

		# The indexes of the raw lines that the view shows. With added=1 (key a),
		# the view hides the removed lines of the hunks, so it shows the new code.
		# The edit script reads the view, and its map counts only the new lines,
		# so v still opens the right line.
		my $kept = sub {
			my ($hide, $hunk, @kept) = (shift, 0);
			for my $i (0 .. $#lines) {
				(my $text = $lines[$i]) =~ s/\e\[[0-9;]*[mK]//g;
				if ($text =~ /^diff --git /) {
					$hunk = 0;
				}
				elsif ($text =~ /^@@ /) {
					$hunk = 1;
				}
				elsif ($hide && $hunk && $text =~ /^-/) {
					next;
				}
				push @kept, $i;
			}
			return @kept;
		};
		# a hides the removed lines of a diff. A view with no hunk, such as a file,
		# stays as it is.
		exit 0 if $action eq 'added' && !grep { /^(?:\e\[[0-9;]*m)*@@ / } @lines;

		my @show = $kept->($added);

		# In a diff, each line of a hunk starts with its line in the new file (an
		# empty column for a removed line), and the @@ line of each hunk shows the
		# path. The column has 7 characters, so the tabs stay aligned. The map of
		# the edit script removes the column again.
		my (@prefix, %path);
		{
			my ($hunk, $new, $path) = (0, 0, '');
			for my $i (0 .. $#lines) {
				(my $text = $lines[$i]) =~ s/\e\[[0-9;]*[mK]//g;
				if ($text =~ /^diff --git /) {
					($hunk, $path) = (0, '');
				}
				elsif (!$hunk && $text =~ m{^--- (?:a/)?(.+)$}) {
					$path = $1 if $1 ne '/dev/null';
				}
				elsif (!$hunk && $text =~ m{^\+\+\+ (?:b/)?(.+)$}) {
					$path = $1 if $1 ne '/dev/null';
				}
				elsif ($text =~ /^@@ -\S+ \+(\d+)/) {
					($hunk, $new) = (1, $1);
					$path{$i} = $path if $path ne '';
				}
				elsif ($hunk && $text =~ /^[ +]/) {
					$prefix[$i] = sprintf "\e[2;37m%6d\e[0m ", $new++;
				}
				elsif ($hunk && $text =~ /^-/) {
					$prefix[$i] = "\e[2;37m      \e[0m ";
				}
			}
		}

		# less keeps the byte position of the top line when it reloads the view (R).
		# So each line of the view has the same length with or without marks: a
		# filler code (ESC [ 0...0 m) at the end of the line gives the bytes that
		# the marks of the line do not use. Then R alone keeps the place. A line
		# whose marks need more bytes than the filler has (a full line) moves the
		# text after it.
		my $filler = 96;
		my ($all, $full);
		$all = join '|', map { whole($_, quotemeta $_, '(?<!\w)', '(?!\w)') } sort { length $b <=> length $a } @words if @words;
		my @out;
		for my $i (@show) {
			my $line = $lines[$i];
			my $end = $line =~ s/\n\z// ? "\n" : '';
			my ($state, $result) = ('', '');
			for my $part (split /(\e\[[0-9;]*m)/, $line) {
				if ($part =~ /^\e\[([0-9;]*)m$/) {
					my $codes = $1;
					$state = $codes =~ /^0?$/ ? '' : $codes =~ /^0;/ ? $part : $state . $part;
				}
				elsif ($all) {
					$part =~ s/($all)/$colors[$index{$1} % @colors] . $1 . "\e[0m" . $state/ge;
				}
				$result .= $part;
			}
			my $left = $filler - (length($result) - length($line));
			if ($left == 0) {
			}
			elsif ($left >= 4) {
				$result .= "\e[" . ('0' x ($left - 3)) . 'm';
			}
			else {
				$full = 1;
			}
			$result = $prefix[$i] . $result if defined $prefix[$i];
			$result =~ s/(@@ -\S+ \+\S+ @@)/$1 \e[1m$path{$i}\e[22m/ if exists $path{$i};
			push @out, $result . $end;
		}

		my $tmux = defined $pane && $action ne 'render';
		my $line;

		if ($tmux) {
			# less runs the script of s, x, and a, and waits for it before it reads
			# the keys. So the script goes on in the background.
			if ($from_less) {
				defined(my $pid = fork) or die "fork: $!\n";
				exit 0 if $pid;
				open STDIN, '<', '/dev/null';
				open STDOUT, '>', '/dev/null';
				open STDERR, '>', '/dev/null';
				select undef, undef, undef, 0.1;
			}

			# a changes the lines, and a full line moves the text. Then the script
			# reads the line of the jump target first: = shows "line N" (less -P=),
			# and after R, Ng goes back to that line.
			if ($action eq 'added' || $full) {
				system 'tmux', 'send', '-t', $pane, '=';
				select undef, undef, undef, 0.2;
				if (open my $rows, '-|', 'tmux', 'capture-pane', '-p', '-t', $pane) {
					while (<$rows>) {
						$line = $1 if /^line (\d+)\b/;
					}
					close $rows;
				}
			}
		}

		# a changes the lines of the view: the line N of before is the first line
		# of now at the same raw line or after it.
		if ($action eq 'added' && defined $line) {
			my @before = $kept->(!$added);
			my $at = $before[$line - 1] // $#lines;
			my $now = grep { $_ < $at } @show;
			$line = $now + 1;
		}

		open my $out, '>', $marks or die "$marks: $!\n";
		print $out "next=$next\n";
		print $out "added=1\n" if $added;
		print $out "buffer=$used\n" if $used ne '';
		print $out "$index{$_}\t$_\n" for @words;
		close $out;

		open my $dst, '>', $shown or die "$shown: $!\n";
		print $dst @out;
		close $dst;

		exit 0 if !$tmux;

		# R drops the keys that wait in the input of less, so wait for it before
		# the search.
		system 'tmux', 'send', '-t', $pane, 'R';
		select undef, undef, undef, 0.2;
		# After the jump less can leave a row of the old screen cut in two, so ^L
		# draws the screen again.
		if (defined $line) {
			system 'tmux', 'send', '-t', $pane, '-l', "${line}g";
			system 'tmux', 'send', '-t', $pane, 'C-l';
		}

		if ($action ne 'clear' && @words) {
			my $search = join '|', map { (my $p = $_) =~ s/([][\\.^\$*+?(){}|])/\\$1/g; whole($_, $p, '\b', '\b') } @words;
			system 'tmux', 'send', '-t', $pane, '/', 'C-k';
			system 'tmux', 'send', '-t', $pane, '-l', '--', $search;
			system 'tmux', 'send', '-t', $pane, 'Enter', 'Escape', 'u';
		}
		elsif ($action ne 'added') {
			system 'tmux', 'send', '-t', $pane, 'Escape', 'U';
		}
	EOF

	printf '%s\n' "${file}"
}

# Write the script of the marks of a view ($3.mark) and the view itself, with no
# marks yet. $1 is the perl script of _lfrCodeViewMarker, $2 the raw view, and
# $3 the view that less shows. The marks are in $3.marks.
_lfrCodeViewMarks() {
	printf 'exec perl %q %q %q %q "$@"\n' "${1}" "${2}" "${3}" "${3}.marks" >"${3}.mark"
	: >"${3}.marks"
	sh "${3}.mark" render
}

# Echo the lesskey lines of the marks. s marks the text that was selected last
# in tmux. x clears the marks. In both, the script reloads the view through
# tmux (R), at the same line. Marks need tmux, so x outside tmux has nothing to
# clear. In tmux, ~/.tmux.conf runs the script for s, x, and a itself, so less
# does not leave its screen for the command. These keys are for a tmux with
# another config.
_lfrCodeViewMarkKeys() {
	printf '%s\n' 's noaction \#^Psh "${LFR_CODE_VIEW_MARK}" buffer\r' \
		'x noaction \#^Psh "${LFR_CODE_VIEW_MARK}" clear\r'
}

# Echo the path of a perl script that shows the file at the top of a diff in the
# title of the tmux pane, while less shows the diff. Its arguments are the view
# and the pane. Every 0.25 s it reads the rows of the pane and finds the first
# row that is a whole line of the view (a long line wraps, so its next rows are
# not). The rows of the stat and the commit message belong to the first file.
# It sets the pane option @lfr_code_view_file, which the title of the pane in
# ~/.tmux.conf shows. When the view is removed (less quits), it unsets the
# option and stops.
_lfrCodeViewWatcher() {
	local file="${TMPDIR:-/tmp}/lfr-code-view.${USER:-user}.watch.pl"

	command -v perl >/dev/null 2>&1 || return 1

	cat >"${file}" 2>/dev/null <<-'EOF' || return 1
		use strict;
		use warnings;
		use Time::HiRes qw(sleep);

		my ($view, $pane) = @ARGV;
		my ($stamp, $shown, $last, @path, %at) = ('', '', 0);

		# The text of each line as less shows it: no colors, the tabs as spaces.
		sub plain {
			my $text = shift;
			$text =~ s/\e\[[0-9;]*[mK]//g;
			$text =~ s/\n\z//;
			1 while $text =~ s/^([^\t]*)\t/$1 . ' ' x (8 - length($1) % 8)/e;
			$text =~ s/\s+$//;
			return $text;
		}

		sub load {
			open my $in, '<', $view or return;
			my @lines = <$in>;
			close $in;
			(@path, %at) = ();
			my ($file, $first, @start) = ('', '');
			for my $i (0 .. $#lines) {
				my $text = plain($lines[$i]);
				push @{$at{$text}}, $i;
				if ($text =~ m{^diff --git a/.* b/(.+)$}) {
					$file = $1;
					push @start, $i;
				}
				elsif ($text =~ m{^\+\+\+ b/(.+)$} || ($text =~ m{^--- a/(.+)$} && $file eq '')) {
					$file = $1;
				}
				$path[$i] = $file;
				$first = $file if $first eq '' && $file ne '';
			}
			# A file takes its name from the +++ line, after its diff --git line.
			for my $n (0 .. $#start) {
				my $end = $n < $#start ? $start[$n + 1] - 1 : $#lines;
				my $name = $path[$end];
				$path[$_] = $name for $start[$n] .. $end;
			}
			$path[$_] = $first for grep { $path[$_] eq '' } 0 .. $#lines;
		}

		sub title {
			my $name = shift;
			return if $name eq $shown;
			system 'tmux', 'set', '-p', '-t', $pane, ($name eq '' ? ('-u', '@lfr_code_view_file') : ('@lfr_code_view_file', $name));
			$shown = $name;
		}

		while (1) {
			sleep 0.25;
			last if !-e $view;
			my @stat = stat $view;
			my $now = "$stat[9] $stat[7]";
			if ($now ne $stamp) {
				$stamp = $now;
				load();
			}
			my @rows = `tmux capture-pane -p -t '$pane' 2>/dev/null`;
			pop @rows;
			for my $r (0 .. $#rows) {
				(my $row = $rows[$r]) =~ s/\s+$//;
				next if $row eq '' || !$at{$row};
				# A line that the view has more than once: the one nearest to the
				# line before.
				my ($i) = sort { abs($a - $last) <=> abs($b - $last) } @{$at{$row}};
				$last = $i;
				# Row 0 is the line i, or a part of a line before i.
				title($path[$r ? ($i > 0 ? $i - 1 : 0) : $i] // '') if -e $view;
				last;
			}
		}
		title('');
	EOF

	printf '%s\n' "${file}"
}

# Set the pane options of a view while less runs: @lfr_code_view_view,
# @lfr_code_view_mark with the script of the marks ($1), and
# @lfr_code_view_toolbar with the script that fits the keys to the pane ($2).
# With no argument, unset all three. Outside tmux, do nothing.
_lfrCodeViewPaneOptions() {
	[ -n "${TMUX_PANE}" ] || return 0

	if [ -n "${1:-}" ]; then
		tmux set -p -t "${TMUX_PANE}" @lfr_code_view_view 1 2>/dev/null
		tmux set -p -t "${TMUX_PANE}" @lfr_code_view_mark "${1}" 2>/dev/null
		tmux set -p -t "${TMUX_PANE}" @lfr_code_view_toolbar "${2}" 2>/dev/null
	else
		tmux set -p -u -t "${TMUX_PANE}" @lfr_code_view_view 2>/dev/null
		tmux set -p -u -t "${TMUX_PANE}" @lfr_code_view_mark 2>/dev/null
		tmux set -p -u -t "${TMUX_PANE}" @lfr_code_view_toolbar 2>/dev/null
	fi
	return 0
}

# Echo the editor: VISUAL, then EDITOR, then nano. nano gets -m, so a click on
# a key of its shortcut bar runs it (~/.nanorc colors the bar as buttons), and
# -L, so a save does not add a final newline that the source file does not have.
_lfrCodeViewEditor() {
	local editor="${VISUAL:-${EDITOR:-nano}}" command

	command="${editor%% *}"
	[ "${command##*/}" = "nano" ] && editor="${editor} -m -L"

	printf '%s\n' "${editor}"
}

# Page one entry's diff, with the keys on the bottom line. Returns 0 to
# stay in the loop (b), 1 to leave (q), 3 to open a file of the entry (o).
_lfrCodeViewPage() {
	local value="${1}" base="${2}" keys map edit marker diff status watcher
	local editor

	editor="$(_lfrCodeViewEditor)"

	# The keys are on the bottom line, the percent first, as many as fit. s and x
	# come before the keys of less (/, n, m), so a pane of 105 columns shows them.
	local toolbar
	local -a buttons=('esc|b back' 'v edit' 'q quit' 'o open' 'a added' 's mark' 'x clear' '/ search' 'n next' 'm|N prev')

	# v runs the editor on the file and the line of the top line of the screen
	# (%lt), and the mark z keeps the place. The paths come in the environment: in
	# a # command less reads ".", "?", and ":" as prompt characters. o quits with
	# its own code (111, the code of o), and the loop then opens the file search
	# over the files of this entry. x clears the marks of the double-clicks. a
	# hides the removed lines, and a second a shows them again. less shows a copy
	# of the diff (diff.view) with the marks and with or without the removed
	# lines. The edit script reads that copy, so its line numbers match.
	if map="$(_lfrCodeViewDiffMap)" && edit="$(_lfrCodeViewDiffEdit)" && marker="$(_lfrCodeViewMarker)" &&
		keys="$(_lfrCodeViewKeys diff.lesskey "v set-mark z\\#^Psh \"\${LFR_CODE_VIEW_EDIT}\" %lt\\r'z"$'\n'"o quit o"$'\n'"a noaction \\#^Psh \"\${LFR_CODE_VIEW_MARK}\" added\\r"$'\n'"$(_lfrCodeViewMarkKeys)"$'\n')" &&
		diff="$(mktemp "${TMPDIR:-/tmp}/lfr-code-view.${USER:-user}.diff.XXXXXX")"; then
		_lfrCodeViewDiff "${value}" "${base}" >"${diff}"
		_lfrCodeViewMarks "${marker}" "${diff}" "${diff}.view"
		toolbar="$(_lfrCodeViewToolbarFile "${diff}.view.toolbar" "${buttons[@]}")"

		# No -F: a diff that fits one screen must still wait, or there is nowhere to
		# press b. No -X either, so the diff is cleared and the list comes back clean.
		# less opens the diff as a file, so the edit script can read it, and less is
		# the foreground process of the pane: the tmux double-click checks for it.
		# While less runs, the pane option @lfr_code_view_view is set: tmux then
		# sends b for Esc and for a click on "back" in the bottom line. The pane
		# option @lfr_code_view_mark gives tmux the script of the marks, and
		# @lfr_code_view_toolbar the script that fits the keys after a resize.
		_lfrCodeViewPaneOptions "${diff}.view.mark" "${diff}.view.toolbar"

		# In tmux, the title of the pane shows the file at the top of the diff.
		if [ -n "${TMUX_PANE}" ] && watcher="$(_lfrCodeViewWatcher)"; then
			(perl "${watcher}" "${diff}.view" "${TMUX_PANE}" </dev/null >/dev/null 2>&1 &)
		fi
		LESSKEYIN="${keys}" LFR_CODE_VIEW_DIFF="${diff}.view" LFR_CODE_VIEW_EDIT="${edit}" \
			LFR_CODE_VIEW_EDITOR="${editor}" LFR_CODE_VIEW_MAP="${map}" \
			LFR_CODE_VIEW_MARK="${diff}.view.mark" LFR_CODE_VIEW_TOP="$(git rev-parse --show-toplevel)" \
			less -R -P"${toolbar}" '-P=line %lj' -- "${diff}.view"
		status="$?"
		_lfrCodeViewPaneOptions

		rm -f -- "${diff}" "${diff}.view" "${diff}.view.marks" "${diff}.view.mark" \
			"${diff}.view.toolbar" "${diff}.view.toolbar.width"

		case "${status}" in
		98) return 0 ;;
		111) return 3 ;;
		esac
		return 1
	fi

	_lfrCodeViewDiff "${value}" "${base}" | eval "${GIT_PAGER:-${PAGER:-less -FRX}}"

	_lfrCodeViewAgain
}

# Split "path[:start[:end]]" and echo "path<TAB>start<TAB>end". The end can also
# come after a dash (Foo.java:10-15). One line gives the same start and end.
_lfrCodeViewSpec() {
	local spec="${1}"

	if [[ "${spec}" =~ ^(.+):([0-9]+)[-:]([0-9]+):?$ ]]; then
		printf '%s\t%s\t%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}"
	elif [[ "${spec}" =~ ^(.+):([0-9]+):?$ ]]; then
		printf '%s\t%s\t%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[2]}"
	else
		printf '%s\t\t\n' "${spec}"
	fi
}

# Echo the path of an awk program that numbers the lines of a file and marks the
# lines from s to e. Each prefix has 8 columns, so tabs (less -x4) stay aligned.
# The 8th column marks the uncommitted lines from the hunks of g (git diff -U0
# HEAD): a green + for an added line, a yellow ~ for a changed line, and a red -
# on the line after a removed part.
_lfrCodeViewNumbers() {
	local file="${TMPDIR:-/tmp}/lfr-code-view.${USER:-user}.awk"

	cat >"${file}" 2>/dev/null <<-'EOF' || return 1
		function count(part) { return part ~ /,/ ? substr(part, index(part, ",") + 1) + 0 : 1 }
		BEGIN {
			if (h != "") while ((getline line < h) > 0) print line
			if (g != "") while ((getline line < g) > 0) {
				if (line !~ /^@@ /) continue
				split(line, f, " ")
				old = count(f[2]); new = count(f[3]); c = substr(f[3], 2) + 0
				if (new == 0) { at = c + 1; if (!(at in mark)) mark[at] = "\033[1;31m-" }
				else for (i = c; i < c + new; i++) mark[i] = old == 0 ? "\033[1;32m+" : "\033[1;33m~"
			}
		}
		{ m = NR in mark ? mark[NR] "\033[0m" : " " }
		NR >= s && NR <= e { printf "\033[7m%6d>\033[0m%s\033[1;33m%s\033[0m\n", NR, m, $0; next }
		{ printf "\033[2m%6d\033[0m %s%s\n", NR, m, $0 }
	EOF

	printf '%s\n' "${file}"
}

# Page one file of the worktree, from the line $3, with the lines $3 to $4 marked.
# less opens a numbered copy, and v opens the real file in the editor at the
# line of the jump position (%lj). The built-in v of less would open the copy,
# so v runs the editor through the # command (^P: no "done" message), writes the
# copy again, and R reloads it.
# Returns 0 to go back to the list (b), 1 to leave (q).
_lfrCodeViewFilePage() {
	local top="${1}" path="${2}" start="${3}" end="${4}" keys numbers marker header rows view render status
	local editor

	editor="$(_lfrCodeViewEditor)"
	local toolbar
	local -a jump=() buttons=('esc|b back' 'v edit' 'q quit' 's mark' 'x clear' '/ search' 'n next' 'm|N prev')

	[ -n "${end}" ] && [ "${end}" -lt "${start}" ] && end="${start}"

	numbers="$(_lfrCodeViewNumbers)" || {
		echo "lfrCodeView: cannot write the awk program for the line numbers." >&2
		return 1
	}

	# The view is a temp file: the whole path on the first rows, then the numbered
	# lines. less opens it as a file, so it knows the size and shows the percent.
	# Each line of the file is its number plus the rows: v takes the rows away from
	# %lj again, and the render script writes the view again after the edit,
	# before less reloads it (R). The rows are a number, and the paths come in the
	# environment: in a # command less reads ".", "?", and ":" as prompt
	# characters. In a file shorter than the jump line (-j.25), %lj is "?": v
	# then opens the first line. The keys are on the bottom line, as in a diff.
	# The render script writes the raw view (view.raw), then the view with the
	# marks of the double-clicks, so the marks stay after an edit.
	header="${TMPDIR:-/tmp}/lfr-code-view.${USER:-user}.header"
	rows="$(_lfrCodeViewHeader "${header}" "${path}")"
	[ -n "${start}" ] && jump=("+$((start + rows))g")

	if marker="$(_lfrCodeViewMarker)" &&
		keys="$(_lfrCodeViewKeys file.lesskey "v set-mark z\\#^Pl=\"%lj\"; [ \"\$l\" -gt ${rows} ] 2>/dev/null || l=$((rows + 1)); \${LFR_CODE_VIEW_EDITOR} +\$((l - ${rows})) \"\${LFR_CODE_VIEW_PATH}\"; sh \"\${LFR_CODE_VIEW_RENDER}\"\\rR'z"$'\n'"$(_lfrCodeViewMarkKeys)"$'\n')" &&
		view="$(mktemp "${TMPDIR:-/tmp}/lfr-code-view.${USER:-user}.view.XXXXXX")"; then
		render="${view}.sh"
		printf 'git -C %q diff --no-color --no-ext-diff -U0 HEAD -- %q >%q 2>/dev/null\n' \
			"${top}" "${path}" "${view}.git" >"${render}"
		printf 'awk -v h=%q -v g=%q -v s=%q -v e=%q -f %q %q >%q\n' "${header}" \
			"${view}.git" "${start:-0}" "${end:-0}" "${numbers}" "${top}/${path}" \
			"${view}.raw" >>"${render}"
		sh "${render}"
		_lfrCodeViewMarks "${marker}" "${view}.raw" "${view}"
		printf 'sh %q render\n' "${view}.mark" >>"${render}"
		toolbar="$(_lfrCodeViewToolbarFile "${view}.toolbar" "${buttons[@]}")"

		_lfrCodeViewPaneOptions "${view}.mark" "${view}.toolbar"
		(
			cd "${top}" || exit 1
			LESSKEYIN="${keys}" LFR_CODE_VIEW_EDITOR="${editor}" LFR_CODE_VIEW_PATH="${path}" \
				LFR_CODE_VIEW_MARK="${view}.mark" LFR_CODE_VIEW_RENDER="${render}" \
				less -R -x4 -j.25 --header="${rows}" -P"${toolbar}" '-P=line %lj' "${jump[@]}" -- "${view}"
		)
		status="$?"
		_lfrCodeViewPaneOptions

		rm -f -- "${view}" "${view}.raw" "${view}.git" "${view}.marks" "${view}.mark" "${render}" \
			"${view}.toolbar" "${view}.toolbar.width"

		[ "${status}" = "98" ] && return 0
		return 1
	fi

	awk -v s="${start:-0}" -v e="${end:-0}" -f "${numbers}" "${top}/${path}" |
		eval "${PAGER:-less -RX}"

	_lfrCodeViewAgain
}

# Pick one file of the worktree with fzf and echo its path. $1 is the top of the
# worktree, $2 the query, $3 the preview, $4 the path to start on, $5 1 to open
# a single match at once, and the rest the command that lists the files, run
# from the top. _lfrPick holds its list in a bash variable, and for
# the 134,545 files of liferay-portal that takes 7 seconds. A temp file and awk
# take 0.1 seconds, so this calls fzf directly, with the keys of _lfrPick.
_lfrCodeViewFilePick() {
	local top="${1}" query="${2}" preview="${3}" start="${4}" selectOne="${5}" list line selection
	shift 5

	command -v fzf >/dev/null 2>&1 || {
		echo "lfrCodeView: the file picker needs fzf; give a path that exists instead." >&2
		return 1
	}

	list="$(mktemp)" || return 1
	(cd "${top}" && "$@") | awk '!seen[$0]++' >"${list}"

	local -a fzfArgs=(
		--bind='enter:accept-non-empty,right:accept-non-empty,left:abort'
		--border=sharp
		--cycle
		--exact
		--exit-0
		--bind="$(_lfrCodeViewFooterClick)"
		--footer="type a part of the path"$'\n'"$(_lfrCodeViewButtons '↑ up' '↓ down' '→|enter view' '←|esc quit')"
		--height=40%
		--preview="${preview}"
		--preview-window='right,60%,wrap'
		--prompt='file> '
		--query="${query}"
		--reverse
		--scheme=path
	)

	[ "${selectOne}" = "1" ] && fzfArgs+=(--select-1)

	# pos() needs the whole list in, which is what --sync waits for.
	if [ -n "${start}" ]; then
		line="$(awk -v value="${start}" '$0 == value { print NR; exit }' "${list}")"
		[ -n "${line}" ] && fzfArgs+=(--sync --bind="start:pos(${line})")
	fi

	selection="$(_lfrCodeViewFzf "${fzfArgs[@]}" <"${list}")"
	local status="$?"
	rm -f "${list}"

	# fzf exits with 1 when nothing matches (--exit-0), and with 130 on Esc.
	[ "${status}" = "1" ] && [ -n "${query}" ] &&
		echo "lfrCodeView: no file matches '${query}' (-u adds the untracked files)." >&2

	[ -n "${selection}" ] || return 1
	printf '%s\n' "${selection}"
}

# Echo the files of one entry of the list that still exist in the worktree, as
# paths from the top: $1 is the entry value, $2 the base ref. Run from the top.
_lfrCodeViewEntryFiles() {
	local value="${1}" base="${2}" file

	{
		case "${value}" in
		commit:*) git show --name-only --format= "${value#commit:}" ;;
		range) git diff --name-only "${base}...HEAD" ;;
		local)
			git diff --name-only HEAD
			git ls-files --others --exclude-standard
			;;
		esac
	} | while IFS= read -r file; do
		if [ -f "${file}" ]; then
			printf '%s\n' "${file}"
		fi
	done
}

# Echo "start<TAB>end" of the first changed lines of the file $3 in one entry of
# the list: $1 is the entry value, $2 the base ref. The lines are the new side
# of the first hunk. A removed part gives the line before it. A new file gives
# nothing, as it starts at line 1, and its marks would cover the whole file.
# Run from the top.
_lfrCodeViewFirstHunk() {
	local value="${1}" base="${2}" path="${3}"
	local -a options=(--no-color --no-ext-diff -U0)

	{
		case "${value}" in
		commit:*) git show "${options[@]}" --format= "${value#commit:}" -- "${path}" ;;
		range) git diff "${options[@]}" "${base}...HEAD" -- "${path}" ;;
		local) git diff "${options[@]}" HEAD -- "${path}" ;;
		esac
	} 2>/dev/null | awk '
		function count(part) { return part ~ /,/ ? substr(part, index(part, ",") + 1) + 0 : 1 }
		/^--- \/dev\/null/ { exit }
		/^@@ / {
			new = count($3); c = substr($3, 2) + 0
			if (new == 0) { if (c < 1) c = 1; printf "%d\t%d\n", c, c }
			else printf "%d\t%d\n", c, c + new - 1
			exit
		}'
}

# Pick a file of the whole worktree and page it, in a loop like the diffs. $1 is
# "path[:start[:end]]": an existing path opens at once, another text is the first
# query of the picker. The lines apply only to the first file, so the files
# picked after it open at the top. $3 and $4, an entry of the list and the base
# ref, limit the picker to the files of that entry, and each file opens on its
# first changed lines in that entry. Returns 2 when the picker is left (Esc or
# left), so the list of lfrCodeView can come back, and 0 on q in a file. The
# picker lists the tracked files, and with
# $2 = 1 the untracked ones too: in liferay-portal that scan takes 3 seconds,
# against 0.15 for the tracked files.
_lfrCodeViewFiles() {
	local top path start end direct="" query="" preview value last="" selectOne=1
	local -a source=(git ls-files --cached)

	[ "${2:-0}" = "1" ] && source+=(--others --exclude-standard)
	[ -n "${3:-}" ] && source=(_lfrCodeViewEntryFiles "${3}" "${4:-}")

	top="$(git rev-parse --show-toplevel 2>/dev/null)" || {
		echo "lfrCodeView: not a git repository." >&2
		return 1
	}

	IFS=$'\t' read -r path start end < <(_lfrCodeViewSpec "${1}")

	if [ -n "${path}" ] && [ -f "${path}" ]; then
		path="$(realpath --relative-to="${top}" -- "${path}")"
		direct=1
	elif [ -n "${path}" ] && [ -f "${top}/${path}" ]; then
		direct=1
	else
		query="${path}"
	fi

	preview="awk 'NR > 300 { exit } { printf \"%5d  %s\\n\", NR, \$0 }' $(printf '%q' "${top}")/{}"

	while true; do
		if [ -z "${direct}" ]; then
			value="$(_lfrCodeViewFilePick "${top}" "${query}" "${preview}" "${last}" "${selectOne}" "${source[@]}")" || return 2

			[ -n "${last}" ] && { start=""; end=""; }
			path="${value}"

			# The files of an entry (o in a diff) open on their first changed lines.
			[ -n "${3:-}" ] && IFS=$'\t' read -r start end < <(
				cd "${top}" && _lfrCodeViewFirstHunk "${3}" "${4:-}" "${path}")
		fi

		# After the first file, a single match must not open at once again, or back
		# could never reach the list.
		last="${path}"
		query=""
		direct=""
		selectOne=0

		_lfrCodeViewFilePage "${top}" "${path}" "${start}" "${end}" || break
	done

	return 0
}

# Print an awk program that prints the lines that contain q. As fzf (smart
# case), a query in lower case matches each case. With files=1 the input is
# paths: it prints them in the picker format, the name and then the folder,
# after three sort keys. The first is 0 if the name starts with q, 1 if the name
# contains q, and 2 if only the folder does. The second is the length of the
# name, so Layout.java comes before LayoutClone.java. The third is the length
# of the path. Else the input is the picker lines, and it searches their text.
# The more row of the commits always stays, so a search can go on in older ones.
_lfrCodeViewMatches() {
	cat <<-'EOF'
		BEGIN { ci = q == tolower(q); if (ci) q = tolower(q) }
		!files && /^more-commits:/ { print; next }
		!files {
			text = $0
			sub(/^[^\t]*\t/, "", text)
			gsub(/\033\[[0-9;]*m/, "", text)
			if (index(ci ? tolower(text) : text, q)) print
			next
		}
		{
			path = ci ? tolower($0) : $0
			if (!index(path, q)) next
			name = path
			sub(/.*\//, "", name)
			rank = index(name, q) == 1 ? 0 : index(name, q) ? 1 : 2
			folder = $0
			if (!sub(/\/[^\/]*$/, "/", folder)) folder = ""
			file = $0
			sub(/.*\//, "", file)
			printf "%d\t%d\t%d\tfile:%s\t%sfile   %s %s  \033[2m%s\033[0m\n", rank, length(file), length($0), $0, on, off, file, folder
		}
	EOF
}

# Pick from the list of lfrCodeView with one search input over the entries and
# the files of the worktree. From 3 characters the best files that match come
# on top, 5 at first, then a "more" row if more files match, and then the
# entries, so both are on the screen. The more row has the value more:N, where
# N is the number of files that show. With 1 or
# 2 characters nearly each of the 134,545 files of liferay-portal matches, so
# only the entries show. The list reloads at each key, with no state: fzf stops
# the reload of the previous key, so the last key wins. $1 is the entries, $2
# the top of the worktree, $3 the preview, $4 the value to start on (more:N
# starts on the first file after the first N, and more-commits:N on the first
# commit after the first N, or on the more row if none matches), $5 the query
# to start with, $6 the number of files to show at first (5 if empty). A key in
# the search input shows 5 again. $7 is 1 for a list that goes back to another
# list: left then goes back too, if the search input is empty. Echoes the query on the first line and the value on the
# second. Calls fzf directly on temp files, as _lfrCodeViewFilePick does, for
# the speed.
_lfrCodeViewMainPick() {
	local entries="${1}" top="${2}" preview="${3}" start="${4}" query="${5}" limit="${6:-5}" back="${7:-0}"
	local dir line output status

	dir="$(mktemp -d)" || return 1
	printf '%s\n' "${entries}" >"${dir}/entries"
	_lfrCodeViewStep "read the files of the worktree"
	git -C "${top}" ls-files --cached >"${dir}/files"
	_lfrCodeViewStep
	_lfrCodeViewMatches >"${dir}/matches.awk" || return 1

	# A script file: fzf reads the text of a --bind for its own actions. The temp
	# paths have no character that the shell would read, so they need no quotes.
	# The script filters the list itself (fzf runs with --disabled), so a file
	# whose folder matches stays, also if the list shows the name first.
	cat >"${dir}/list" <<-EOF
		[ "\${#1}" -ge 3 ] && awk -v files=1 -v q="\${1}" -v on="${LFR_PICK_COLOR_BRANCH}" \\
			-v off="${LFR_PICK_COLOR_OFF}" -f ${dir}/matches.awk ${dir}/files |
			sort -t "\$(printf '\\t')" -k1,1n -k2,2n -k3,3n | cut -f4- |
			awk -v n="\${2:-5}" -v on="${LFR_PICK_COLOR_BRANCH}" -v off="${LFR_PICK_COLOR_OFF}" \\
				'NR <= n { print; next } END { if (NR > n) printf "more:%d\\t%smore   %s %d more files  \\033[1;30;43m →|enter \\033[0;97;100m 5 more \\033[0m\\n", n, on, off, NR - n }'
		awk -v q="\${1}" -f ${dir}/matches.awk ${dir}/entries
	EOF

	# Under 100 columns the preview goes under the list, and the picker takes
	# more of the screen, so the rows, the keys, and the preview all fit.
	local height=50% layout='right,60%,wrap'
	[ "$(_lfrCodeViewWidth)" -lt 100 ] && { height=90%; layout='down,40%,wrap'; }

	# Enter and right do nothing when no row matches, so the list stays. The list
	# comes from the reload (--disabled), and there accept-non-empty still exits.
	# Esc, ctrl-c, and q in an empty search input quit: left moves in the input.
	local quit='esc|q quit'
	[ "${back}" = "1" ] && quit='←|esc back'

	local -a fzfArgs=(
		--ansi
		--bind='enter:transform:[ "${FZF_MATCH_COUNT}" -gt 0 ] && echo accept'
		--bind='right:transform:[ "${FZF_MATCH_COUNT}" -gt 0 ] && echo accept'
		--bind='q:transform:[ -z "${FZF_QUERY}" ] && echo abort || echo "put(q)"'
		--bind="change:first+reload(sh ${dir}/list {q})"
		--border=sharp
		--cycle
		--delimiter=$'\t'
		--disabled
		--bind="$(_lfrCodeViewFooterClick)"
		--footer="type: the commits, from 3 letters also the files"$'\n'"$(_lfrCodeViewButtons '↑ up' '↓ down' '→|enter view' "${quit}")"
		--height="${height}"
		--no-sort
		--preview="${preview}"
		--preview-window="${layout}"
		--print-query
		--prompt='view> '
		--query="${query}"
		--reverse
		--with-nth=2..
	)

	[ "${back}" = "1" ] &&
		fzfArgs+=(--bind='left:transform:[ -z "${FZF_QUERY}" ] && echo abort || echo backward-char')

	# fzf starts on the list of the query, so a query kept after a view shows its
	# files at once, and the cursor goes back to the row of the last view. pos()
	# needs the whole list in, which is what --sync waits for.
	sh "${dir}/list" "${query}" "${limit}" >"${dir}/start"

	if [ "${start#more:}" != "${start}" ]; then
		line=$((${start#more:} + 1))
	elif [ "${start#more-commits:}" != "${start}" ]; then
		line="$(awk -F'\t' -v n="${start#more-commits:}" '
			$1 ~ /^commit:/ && $2 + 0 > n { print NR; found = 1; exit }
			$1 ~ /^more-commits:/ { more = NR }
			END { if (!found && more) print more }' "${dir}/start")"
	elif [ -n "${start}" ]; then
		line="$(awk -F'\t' -v value="${start}" '$1 == value { print NR; exit }' "${dir}/start")"
	fi

	[ -n "${line}" ] && fzfArgs+=(--sync --bind="start:pos(${line})")

	output="$(_lfrCodeViewFzf "${fzfArgs[@]}" <"${dir}/start")"
	status="$?"
	rm -rf "${dir}"

	[ "${status}" = "0" ] || return 1
	printf '%s\n%s\n' "${output%%$'\n'*}" "$(printf '%s\n' "${output}" | sed -n 2p | cut -f1)"
}

# Show a list of commits and the diff of each pick, one after another until you
# say stop: pick, read it, back for the list again (reopened on the same entry,
# so going back never loses your place), quit to leave. $1 is the rows over the
# commits, $2 the commits, $3 their total (empty if not counted), $4 the base
# ref, $5 the top of the worktree, $6 the preview, $7 the value to start on, $8
# 1 for a list opened from another list, and the rest the git log arguments of
# the commits, for the more row. Returns 2 when the list is left, so the list
# before it can come back, and 0 on q in a view.
_lfrCodeViewLoop() {
	local head="${1}" commits="${2}" commitTotal="${3}" base="${4}" top="${5}"
	local preview="${6}" last="${7}" back="${8}"
	shift 8

	local entries="${head}${commits:+${head:+$'\n'}${commits}}"
	local commitMax limit=5 picked query="" status value
	local -a bases
	while true; do
		if command -v fzf >/dev/null 2>&1; then
			picked="$(_lfrCodeViewMainPick "${entries}" "${top}" "${preview}" "${last}" "${query}" "${limit}" "${back}")" || return 2

			# A new query shows 5 files again.
			[ "${picked%%$'\n'*}" = "${query}" ] || limit=5
			query="${picked%%$'\n'*}"
			value="${picked#*$'\n'}"
		else
			value="$(printf '%s\n' "${entries}" | _lfrPick 'view> ' '' "${preview}" \
				'up down move    right or enter view    left or esc quit    in a diff: left, esc, or b back, q quit    files row: search a file' \
				"${last}")" || return 2
		fi

		[ -n "${value}" ] || return 2
		last="${value}"

		# The more row: the same list with 5 more files, on the first new file.
		if [ "${value#more:}" != "${value}" ]; then
			limit=$((${value#more:} + 5))
			continue
		fi

		# The more row of the commits: the same list with 50 more, on the first new one.
		if [ "${value#more-commits:}" != "${value}" ]; then
			commitMax=$((${value#more-commits:} + 50))
			_lfrCodeViewStep "read 50 more commits"
			commits="$(_lfrCodeViewCommits "${commitMax}" "${commitTotal}" "$@")"
			_lfrCodeViewStep
			entries="${head:+${head}$'\n'}${commits}"
			continue
		fi

		# A file found by the search input. Back comes to the list with the same
		# query, as it does after a diff.
		if [ "${value#file:}" != "${value}" ]; then
			_lfrCodeViewFilePage "${top}" "${value#file:}" "" "" || break
			continue
		fi

		if [ "${value}" = "files" ]; then
			_lfrCodeViewFiles "" 0
			[ "$?" = "2" ] && continue
			break
		fi

		# The commits under the branch, in a list of their own, as on master. Back
		# comes to this list, on the base row.
		if [ "${value}" = "base" ]; then
			_lfrCodeViewStep "read the commits under the branch"
			mapfile -t bases < <(git merge-base --all "${base}" HEAD)
			commits="$(_lfrCodeViewCommits 50 "" "${bases[@]}")"
			_lfrCodeViewStep
			_lfrCodeViewLoop "" "${commits}" "" "${base}" "${top}" "${preview}" \
				"${commits%%$'\t'*}" 1 "${bases[@]}"
			status="$?"
			[ "${status}" = "2" ] && continue
			break
		fi

		_lfrCodeViewPage "${value}" "${base}"

		case "$?" in
		0) ;;
		3)
			# o in a diff: the files of this entry, in the worktree as they are now.
			_lfrCodeViewFiles "" 0 "${value}" "${base}"
			[ "$?" = "2" ] || break
			;;
		*) break ;;
		esac
	done

	return 0
}

lfrCodeView() {
	local allRefs=0 files=0 untracked=0 ticket="" spec="" arg

	while [ "$#" -gt 0 ]; do
		arg="${1}"
		case "${arg}" in
		-h | --help) _lfrCodeViewHelp; return 0 ;;
		-a | --all) allRefs=1 ;;
		-f | --file) files=1 ;;
		-u | --untracked) files=1; untracked=1 ;;
		-*) echo "lfrCodeView: unknown option '${arg}' (see lfrCodeView -h)." >&2; return 1 ;;
		*) ticket="${arg^^}"; spec="${arg}" ;;
		esac
		shift
	done

	_lfrCodeViewClear

	# Without -a, an argument is a file: only -a takes a ticket.
	if [ "${files}" = "1" ] || { [ "${allRefs}" = "0" ] && [ -n "${spec}" ]; }; then
		_lfrCodeViewFiles "${spec}" "${untracked}"
		return 0
	fi

	local branch
	branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null)" || {
		echo "lfrCodeView: not a git repository." >&2
		return 1
	}

	# head is the rows over the commits. commitArgs and commitTotal are arguments
	# of _lfrCodeViewCommits, which the more row calls again.
	local base="" commits commitTotal="" count entries head="" older="" top
	local -a commitArgs
	top="$(git rev-parse --show-toplevel)"

	if [ "${allRefs}" = "1" ]; then
		[[ -z "${ticket}" && "${branch}" =~ ([A-Za-z]+-[0-9]+) ]] && ticket="${BASH_REMATCH[1]^^}"

		if [ -z "${ticket}" ]; then
			echo "lfrCodeView: -a needs a ticket (none in the branch name '${branch}')." >&2
			return 1
		fi

		_lfrCodeViewStep "read the commits of ${ticket} on each ref"
		commitArgs=(--all --grep="${ticket}" --regexp-ignore-case)
		commits="$(_lfrCodeViewCommits 50 "" "${commitArgs[@]}")"
		_lfrCodeViewStep

		if [ -z "${commits}" ]; then
			echo "lfrCodeView: no commit names ${ticket} on any ref (fetch first?)." >&2
			return 1
		fi
	else
		_lfrCodeViewStep "1/3 find the base ref"
		base="$(_lfrCodeViewBase)" || {
			_lfrCodeViewStep
			echo "lfrCodeView: no base ref found; set LFR_CODE_VIEW_BASE." >&2
			return 1
		}

		# Every commit the branch adds is the change under review, so no ticket and
		# no grep: the range says it. A branch that is its own base (master, or a
		# release branch) adds nothing, so there the commits are its history.
		local ahead
		_lfrCodeViewStep "2/3 read the commits on top of ${base}"
		ahead="$(git rev-list --count "${base}..HEAD")"

		if [ "${base}" = "${branch}" ] || [ "${base#*/}" = "${branch}" ]; then
			commitArgs=(HEAD)
		else
			commitArgs=("${base}..HEAD")
			commitTotal="${ahead}"
			git merge-base "${base}" HEAD >/dev/null 2>&1 &&
				older="$(_lfrCodeViewLine base "base" "older commits" "under the branch, not a part of it")"
		fi

		commits="$(_lfrCodeViewCommits 50 "${commitTotal}" "${commitArgs[@]}")"
		_lfrCodeViewStep "3/3 read the local changes (git status)"
		count="$(git status --porcelain | grep -c .)"
		_lfrCodeViewStep

		[ "${count}" -gt 0 ] &&
			head="$(_lfrCodeViewLine local "local" "uncommitted" "${count} file(s), untracked included")"

		if [ "${ahead}" -gt 0 ]; then
			head="${head:+${head}$'\n'}$(_lfrCodeViewLine range "branch" "vs ${base}" \
				"${ahead} commit(s) on top of it")"
		fi
	fi

	# The files row opens the file search of the worktree (lfrcv -f) from the list.
	# It is the first row, and the base row is the second, but the cursor starts on
	# the row after them. A new branch with no change has only these two rows.
	entries="${head:+${head}$'\n'}${commits}"
	local first="${entries%%$'\t'*}"
	[ -n "${first}" ] || first="base"
	head="${older}${head:+${older:+$'\n'}${head}}"
	head="$(_lfrCodeViewLine files "files" "search a file" "of the whole worktree, open it at a line")${head:+$'\n'${head}}"

	# fzf runs the preview in a plain shell, where none of the functions above
	# exist, so it gets its own dispatch over the highlighted value in {1}. Its
	# --stat=1000 keeps each path whole, as in the pager, and the preview wraps it.
	local preview
	preview="$(
		cat <<-EOF
			value={1}
			case "\${value}" in
			commit:*) git show --color=always --stat=1000 "\${value#commit:}" ;;
			local) git status --short ;;
			more:*) echo "Pick this row to show 5 more files that match." ;;
			more-commits:*) echo "Pick this row to load 50 more commits." ;;
			base) git log --color=always --date=short --format='%C(yellow)%h%Creset %cd %s' --max-count=50 \$(git merge-base --all "${base:-HEAD}" HEAD) ;;
			files) echo "Pick this row to search a file of the whole worktree."; echo "Or type a part of a file name: the files that match show in this list."; echo "The same as: lfrcv -f, or lfrcv path:line to open a file at a line." ;;
			file:*) awk 'NR > 300 { exit } { printf "%5d  %s\n", NR, \$0 }' "${top}/\${value#file:}" ;;
			range) git diff --color=always --stat=1000 "${base:-HEAD}...HEAD" ;;
			esac
		EOF
	)"

	_lfrCodeViewLoop "${head}" "${commits}" "${commitTotal}" "${base}" "${top}" \
		"${preview}" "${first}" 0 "${commitArgs[@]}"

	return 0
}

# Short alias.
lfrcv() { lfrCodeView "$@"; }
