# lfr-summary.sh - start a new Claude session from an auto summary (the
# lfrSummary command).
#
# The Claude hook ~/.claude/hooks/auto-summary.py writes a summary of each
# session that is idle for 55 minutes to ~/.cache/claude-auto-summary/. If
# you write in the old session again, the hook deletes its summary. This
# command only calls that hook script (--list and --start), so the click on
# the notification and this command start claude in the same way.
#
# Usage:
#     lfrSummary          # list the summaries, then pick one by number
#     lfrSummary <n>      # start claude with summary n of the list
#     lfrSummary <file>   # start claude with that summary file
#     lfrSummary -l [n]   # only list the newest n summaries (default 20)

_lfrSummaryScript="${HOME}/.claude/hooks/auto-summary.py"

lfrSummary() {
	case "${1-}" in
	-h | --help)
		cat <<-'EOF'
			lfrSummary - start a new Claude session from an auto summary.

			The new session reads only the summary, so the cold cache of the
			old session does not matter. Claude starts in the folder of the
			old session, in this terminal. If you write in the old session
			again, its summary is deleted, so the list shows only the
			sessions that you did not go back to.

			Usage:
			  lfrSummary          list the summaries, then pick one by number
			  lfrSummary <n>      start claude with summary n of the list
			  lfrSummary <file>   start claude with that summary file
			  lfrSummary -l [n]   only list the newest n summaries (default 20)
		EOF
		return 0
		;;
	esac

	if [ ! -r "${_lfrSummaryScript}" ]; then
		echo "lfrSummary: ${_lfrSummaryScript} is not there." >&2
		return 1
	fi

	if [ "${1-}" = "-l" ] || [ "${1-}" = "--list" ]; then
		python3 "${_lfrSummaryScript}" --list "${2:-20}"
		return 0
	fi

	local key="${1-}"

	if [ -z "${key}" ]; then
		python3 "${_lfrSummaryScript}" --list 20
		read -r -p "Summary number (empty to cancel): " key
		[ -z "${key}" ] && return 0
	fi

	python3 "${_lfrSummaryScript}" --start "${key}"
}

# Short alias. lfrs is lfrShare, so the alias takes the m of summary.
lfrsm() { lfrSummary "$@"; }
