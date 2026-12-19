# lfr-team.sh - rank the developers of a team (the lfrTeamTops command).
#
# The logic is in tops.py. The team is in team.local.json (gitignored), a copy
# of team.local.json.example.
#
# Usage:
#     lfrTeamTops START..END [--top lpp,fires,tickets,pulls,lines,commits]
#         [--team PATH] [--mirror PATH] [--me NAME]

_lfrTeamDir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

lfrTeamTops() {
	python3 "${_lfrTeamDir}/tops.py" "$@"
}

lfrtt() { lfrTeamTops "$@"; }
