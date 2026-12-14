# lfr-code-view.sh - read the code of a change without copying hashes around.
#
# Source this from your shell rc (normally via the root lfrTools.sh). It defines:
#     lfrCodeView   pick a commit (or your local changes) from a picker and diff it
#
# The picker lists your local changes, the whole branch against its base, and one
# line per commit the branch adds (up to 50), previewing each entry's diffstat.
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

		In a file:  left or b back to the list    v edit at the current line
		            / search    q quit
		The editor is VISUAL, then EDITOR, then nano. less reloads the file after
		the edit. In tmux, a double-click on a word in less searches that word,
		so less highlights each occurrence: n and N go to the next and the
		previous one, and Esc u clears the highlight.

		The picker lists, leaving out what does not apply, and previews the
		highlighted entry (a diffstat; local previews git status --short):

		  files  search a file  the file search of the worktree (as -f)
		  local  uncommitted   git diff HEAD, then each untracked file
		  branch vs <base>     git diff <base>...HEAD, all the branch adds
		  <sha> <date> <sub>   git show <sha>, one line per commit, 50 at most

		A toolbar of the keys sits on the bottom line of both views, and the arrows
		drive the whole thing:

		  in the list   up/down move    right or enter view    left or esc quit
		  in a diff     left or b back to the list    q quit
		                v edit a file of this diff (a picker over its files,
		                in the worktree as they are now)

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
# git log arguments given.
_lfrCodeViewCommits() {
	git log --max-count=50 --date=format:'%Y-%m-%d' \
		--format="commit:%H"$'\t'"${LFR_PICK_COLOR_PATH}%h${LFR_PICK_COLOR_OFF}  ${LFR_PICK_COLOR_STATE}%cd${LFR_PICK_COLOR_OFF}  ${LFR_PICK_COLOR_SUBJECT}%s${LFR_PICK_COLOR_OFF}" \
		"$@"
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
	# and ESC-( still does that. Rewritten every time, so an older file from a
	# previous version cannot linger.
	file="${TMPDIR:-/tmp}/lfr-code-view.${USER:-user}.${name}"
	printf '#command\nb quit b\n\\kl quit b\n\\e[D quit b\n%s' "${extra}" >"${file}" 2>/dev/null || return 1

	printf '%s\n' "${file}"
}

# Ask, once a diff is closed, whether to go back to the list. Succeeds on b (or
# Enter) so the caller loops, fails on anything else so it leaves. Only needed for
# pagers we cannot bind b in (see _lfrCodeViewKeys).
_lfrCodeViewAgain() {
	local key rest

	[ -t 0 ] || return 1

	printf '\n[<- or b] back to the list   [q] quit > ' >&2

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

# Page one entry's diff, with the keys on the pager's bottom line. Returns 0 to
# stay in the loop (b), 1 to leave (q), 3 to edit a file of the entry (v).
_lfrCodeViewPage() {
	local value="${1}" base="${2}" keys
	local toolbar='  <- or b  back to the list     v  edit a file of this diff     double-click  highlight word     n N  next previous     q  quit     ?pB%pB\%..'

	# v quits with its own code (118, the code of v), and the loop then opens the
	# file search over the files of this entry.
	if keys="$(_lfrCodeViewKeys diff.lesskey "v quit v"$'\n')"; then
		# No -F: a diff that fits one screen must still wait, or there is nowhere to
		# press b. No -X either, so the diff is cleared and the list comes back clean.
		# The diff comes in through a process substitution, not a pipe, so less is
		# the foreground process of the pane: the tmux double-click checks for it.
		LESSKEYIN="${keys}" less -R -P"${toolbar}" < <(_lfrCodeViewDiff "${value}" "${base}")

		case "$?" in
		98) return 0 ;;
		118) return 3 ;;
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
_lfrCodeViewNumbers() {
	local file="${TMPDIR:-/tmp}/lfr-code-view.${USER:-user}.awk"

	cat >"${file}" 2>/dev/null <<-'EOF' || return 1
		NR >= s && NR <= e { printf "\033[7m%6d>\033[0m \033[1;33m%s\033[0m\n", NR, $0; next }
		{ printf "\033[2m%6d\033[0m  %s\n", NR, $0 }
	EOF

	printf '%s\n' "${file}"
}

# Page one file of the worktree, from the line $3, with the lines $3 to $4 marked.
# less opens the file itself (LESSOPEN adds the numbers), and v opens the real
# file in the editor at the line of the jump position (%lj). The built-in v of
# less stops on a warning for a LESSOPEN file, so v runs the editor through the
# # command (^P: no "done" message), and R reloads the file after the edit.
# Returns 0 to go back to the list (b), 1 to leave (q).
_lfrCodeViewFilePage() {
	local top="${1}" path="${2}" start="${3}" end="${4}" keys numbers
	local editor="${VISUAL:-${EDITOR:-nano}}"
	local toolbar='  %f     <- or b  back     v  edit     / search     double-click  highlight word     n N  next previous     q  quit     ?pB%pB\%..'
	local -a jump=()

	[ -n "${start}" ] && jump=("+${start}g")
	[ -n "${end}" ] && [ "${end}" -lt "${start}" ] && end="${start}"

	numbers="$(_lfrCodeViewNumbers)" || {
		echo "lfrCodeView: cannot write the awk program for the line numbers." >&2
		return 1
	}

	if keys="$(_lfrCodeViewKeys file.lesskey "v set-mark z\\#^P${editor} +%lj %f\\rR'z"$'\n')"; then
		(
			cd "${top}" || exit 1
			LESSKEYIN="${keys}" \
				LESSOPEN="|awk -v s=${start:-0} -v e=${end:-0} -f ${numbers} %s" \
				less -R -x4 -j.25 -P"${toolbar}" "${jump[@]}" -- "${path}"
		)

		[ "$?" = "98" ] && return 0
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
		--bind='right:accept,left:abort'
		--border=sharp
		--exact
		--exit-0
		--footer='type a part of the path    up down move    right or enter view    left or esc quit'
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

	selection="$(fzf "${fzfArgs[@]}" <"${list}")"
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
		[ -f "${file}" ] && printf '%s\n' "${file}"
	done
}

# Pick a file of the whole worktree and page it, in a loop like the diffs. $1 is
# "path[:start[:end]]": an existing path opens at once, another text is the first
# query of the picker. The lines apply only to the first file, so the files
# picked after it open at the top. $3 and $4, an entry of the list and the base
# ref, limit the picker to the files of that entry. Returns 2 when the picker is left (Esc or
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

	local base="" entries="" count

	if [ "${allRefs}" = "1" ]; then
		[[ -z "${ticket}" && "${branch}" =~ ([A-Za-z]+-[0-9]+) ]] && ticket="${BASH_REMATCH[1]^^}"

		if [ -z "${ticket}" ]; then
			echo "lfrCodeView: -a needs a ticket (none in the branch name '${branch}')." >&2
			return 1
		fi

		entries="$(_lfrCodeViewCommits --all --grep="${ticket}" --regexp-ignore-case)"

		if [ -z "${entries}" ]; then
			echo "lfrCodeView: no commit names ${ticket} on any ref (fetch first?)." >&2
			return 1
		fi
	else
		base="$(_lfrCodeViewBase)" || {
			echo "lfrCodeView: no base ref found; set LFR_CODE_VIEW_BASE." >&2
			return 1
		}

		# Every commit the branch adds is the change under review, so no ticket and
		# no grep: the range says it.
		local commits
		commits="$(_lfrCodeViewCommits "${base}..HEAD")"
		count="$(git status --porcelain | grep -c .)"

		[ "${count}" -gt 0 ] &&
			entries="$(_lfrCodeViewLine local "local" "uncommitted" "${count} file(s), untracked included")"

		if [ -n "${commits}" ]; then
			entries="$(printf '%s\n%s\n%s' "${entries}" "$(_lfrCodeViewLine range "branch" "vs ${base}" \
				"$(printf '%s\n' "${commits}" | grep -c .) commit(s) on top of it")" "${commits}")"
		fi

		# grep drops the blank line left when the worktree is clean.
		entries="$(printf '%s\n' "${entries}" | grep .)"

		if [ -z "${entries}" ]; then
			echo "lfrCodeView: nothing to view; ${branch} is clean and matches ${base}."
			return 0
		fi
	fi

	# The files row opens the file search of the worktree (lfrcv -f) from the list.
	# It is the first row, but the cursor starts on the row after it.
	local first="${entries%%$'\t'*}"
	entries="$(printf '%s\n%s' "$(_lfrCodeViewLine files "files" "search a file" "of the whole worktree, open it at a line")" "${entries}")"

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
			files) echo "Pick this row to search a file of the whole worktree."; echo "The same as: lfrcv -f, or lfrcv path:line to open a file at a line." ;;
			range) git diff --color=always --stat=1000 "${base:-HEAD}...HEAD" ;;
			esac
		EOF
	)"

	# One diff after another until you say stop: pick, read it, back for the list
	# again (reopened on the same entry, so going back never loses your place),
	# quit to leave.
	local value last="${first}"
	while true; do
		value="$(printf '%s\n' "${entries}" | _lfrPick 'view> ' '' "${preview}" \
			'up down move    right or enter view    left or esc quit    in a diff: left or b back, q quit    files row: search a file' \
			"${last}")" || break

		last="${value}"

		if [ "${value}" = "files" ]; then
			_lfrCodeViewFiles "" 0
			[ "$?" = "2" ] && continue
			break
		fi

		_lfrCodeViewPage "${value}" "${base}"

		case "$?" in
		0) ;;
		3)
			# v in a diff: the files of this entry, in the worktree as they are now.
			_lfrCodeViewFiles "" 0 "${value}" "${base}"
			[ "$?" = "2" ] || break
			;;
		*) break ;;
		esac
	done

	return 0
}

# Short alias.
lfrcv() { lfrCodeView "$@"; }
