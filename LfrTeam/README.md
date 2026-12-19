# LfrTeam

Rank the developers of a team in a window of dates.

Loaded as the `lfrTeamTops` shell function (short alias `lfrtt`) via the root
`lfrTools.sh`. The logic is in `tops.py`.

## Setup

Copy `team.local.json.example` to `team.local.json` (gitignored), and fill it:

| Key | Value |
| --- | --- |
| `me` | The name whose row is bold. |
| `mirror` | A clone with `upstream/master`, for the lines and the commits. |
| `filter` | The Jira filter of the team. The command prints each assignee of the filter that the file does not have. |
| `members` | One entry for each person: `name`, `jira` (account id), `github` (login), `git` (commit email), and an optional `role`. |
| `not_counted` | The accounts of the filter that do not count: `name`, `jira`, and `reason`. |

Jira needs `JIRA_API_USER` and `JIRA_API_TOKEN`. The token goes in a header,
never in a command argument. GitHub needs `gh`.

## Commands

| Command | Effect |
| --- | --- |
| `lfrTeamTops START..END` | Print each top as a Markdown table, with a place for each person. |
| `lfrTeamTops START..END --top lpp,lines` | Print only these tops. |
| `--team PATH`, `--mirror PATH`, `--me NAME` | Use another team file, clone, or bold row. |

The tops:

| Top | What it counts |
| --- | --- |
| `lpp` | LPP tickets resolved in the window. The person was the assignee at any time (`assignee WAS`). |
| `fires` | Tickets with the priority Fire resolved, same rule. |
| `tickets` | All the tickets resolved, same rule. |
| `pulls` | The pulls that the person opened on GitHub, in all the repos. A `ci:forward` copy to Brian has the CI bot as its author, so it does not count. |
| `lines` | The lines added in `upstream/master`, written, generated, and all. The table is in the order of the written lines. |
| `commits` | The commits in `upstream/master`, with no merge commits. |

A year takes about 10 minutes, most of it in the GitHub search. The command
prints one progress line for each top (`n/total title: result`).

## Limits

- `assignee WAS` also counts a ticket that a person had for a short time. It
  is the rule because a closed ticket can go back to a shared team account.
- A generated file is a path of the generated list, or a Java file with the
  `@generated` marker at that commit. The filter is the same as
  `GENERATED_PATH` and `GENERATED_MARKER` of the `pr-pre-check` skill
  (`pull_size.py`). The test fails if the two are different.
- The command warns if `upstream/master` of the mirror is older than the end of
  the window. Fetch it first.
- Lines are not a measure of quality.

## Tests

`tests/test_lfr_team_tops.py`, on fake data only.
