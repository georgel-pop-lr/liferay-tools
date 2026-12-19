#!/usr/bin/env python3
"""Rank the developers of a team in a window of dates (lfrTeamTops).

The tops:

	lpp      LPP tickets resolved, the person was the assignee at any time
	fires    tickets with the priority Fire resolved, same assignee rule
	tickets  all the tickets resolved, same assignee rule
	pulls    the pulls that the person opened on GitHub, in all the repos
	lines    the lines added in upstream/master: written, generated, and all
	commits  the commits in upstream/master, with no merge commits

"Assignee at any time" (assignee WAS) is the rule, because a closed ticket can
go back to a shared team account. A pull that ci:forward sends to Brian is a
copy of a team fork pull, so the pulls top does not count it. The generated
lines use the filter of the pr-pre-check skill (pull_size.py).

Usage:
	lfrTeamTops START..END [--top lpp,fires,tickets,pulls,lines,commits]
		[--team PATH] [--mirror PATH] [--me NAME]

The team, the Jira filter, the mirror, and "me" are in team.local.json, next
to this script (copy team.local.json.example). --mirror and --me override the
file. --me bolds the row of that person.

Example:
	lfrTeamTops 2026-01-01..2026-12-31

The script also reads the assignee list of the Jira filter of the team, and
prints each account that is not in the team file, so that a change of the team
shows. Jira needs JIRA_API_USER and JIRA_API_TOKEN, and GitHub needs gh.
"""

import base64
import datetime
import subprocess
import json
import os
import re
import sys
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.realpath(__file__))

JIRA = "https://liferay.atlassian.net"

TOPS = ["lpp", "fires", "tickets", "pulls", "lines", "commits"]

JQL = {
	"fires": "priority = Fire",
	"lpp": "project = LPP",
	"tickets": None,
}

TITLES = {
	"commits": "Commits in upstream/master",
	"fires": "Fires resolved (priority Fire)",
	"lines": "Lines added in upstream/master, by written lines",
	"lpp": "LPP tickets resolved",
	"pulls": "Pulls opened on GitHub",
	"tickets": "All tickets resolved",
}

MIRROR_REF = "upstream/master"

SEARCH_LIMIT = 1000

# The same filter as GENERATED_PATH and GENERATED_MARKER of
# ~/.claude/skills/pr-pre-check/pull_size.py. Change both together.
GENERATED_PATH = re.compile(
	r"(Language_[A-Za-z_]+\.properties|/packageinfo|/bnd\.bnd|/module-hbm\.xml|"
	r"/portlet-model-hints\.xml|/sql/[^/]+\.sql|/OSGI-INF/[^/]+|/yarn\.lock|"
	r"/package-lock\.json|\.snap)$")
GENERATED_MARKER = re.compile(r'@generated|@Generated\(""\)')


def run(*args):
	result = subprocess.run(
		list(args), capture_output=True, text=True, errors="replace")

	return result.stdout.rstrip("\n"), result.returncode


def git(repo, *args):
	return run("git", "-C", repo, *args)


def git_lines(repo, *args):
	out, code = git(repo, *args)

	if code != 0 or not out:
		return []

	return out.split("\n")


def midnight(date):
	# Git reads a bare date at the current time of day. Give the time, so that
	# the window starts and ends at midnight.

	return date + " 00:00:00"


def numstat_path(path):
	"""The new path of a numstat path, also of a rename ("a/{x => y}/b")."""

	path = re.sub(r"\{[^{}]* => ([^{}]*)\}", r"\1", path).replace("//", "/")

	return path.split(" => ")[-1]


def generated_files(repo, files):
	"""The (sha, path) items of files that a build tool wrote: the generated
	paths, and each Java file with the @generated marker in that commit."""

	generated = {key for key in files if GENERATED_PATH.search(key[1])}
	java = sorted(
		key for key in files if key[1].endswith(".java") and key not in generated)

	if not java:
		return generated

	result = subprocess.run(
		["git", "-C", repo, "cat-file", "--batch"],
		input="".join("%s:%s\n" % key for key in java).encode(),
		capture_output=True)

	if result.returncode != 0:
		return generated

	out, position = result.stdout, 0

	for key in java:
		end = out.index(b"\n", position)
		header = out[position:end].split()
		position = end + 1

		if header[-1] == b"missing":
			continue

		size = int(header[2])
		text = out[position:position + min(size, 4000)].decode("utf-8", "replace")
		position += size + 1

		if GENERATED_MARKER.search(text):
			generated.add(key)

	return generated


def parse_args(argv):
	opts = {
		"me": None,
		"mirror": None,
		"team": os.path.join(HERE, "team.local.json"),
		"tops": list(TOPS),
	}
	rest = list(argv[1:])
	window = None

	while rest:
		arg = rest.pop(0)

		if arg in ("--top", "--team", "--mirror", "--me"):
			if not rest:
				raise SystemExit("%s needs a value" % arg)

			value = rest.pop(0)

			if arg == "--top":
				opts["tops"] = [top for top in value.split(",") if top]
				unknown = [top for top in opts["tops"] if top not in TOPS]

				if unknown or not opts["tops"]:
					raise SystemExit("unknown top: %s. The tops: %s" % (
						", ".join(unknown) or "(none)", ", ".join(TOPS)))
			else:
				opts[arg[2:]] = value
		elif arg in ("-h", "--help"):
			print(__doc__)

			raise SystemExit(0)
		elif window is None:
			window = arg
		else:
			raise SystemExit("unexpected argument: %s" % arg)

	match = re.fullmatch(r"(\d{4}-\d{2}-\d{2})\.\.(\d{4}-\d{2}-\d{2})", window or "")

	if not match:
		raise SystemExit("give the window as START..END, for example "
			"2026-01-01..2026-12-31")

	try:
		start, end = (datetime.date.fromisoformat(day) for day in match.groups())
	except ValueError as error:
		raise SystemExit("not a date: %s" % error)

	if end < start:
		raise SystemExit("the window ends before it starts")

	opts["start"], opts["end"] = str(start), str(end)
	opts["after"] = str(end + datetime.timedelta(days=1))

	return opts


def jira(path, body=None):
	"""A Jira REST call. The token goes in a header, never in an argument."""

	user = os.environ.get("JIRA_API_USER")
	token = os.environ.get("JIRA_API_TOKEN")

	if not user or not token:
		raise RuntimeError("JIRA_API_USER and JIRA_API_TOKEN are not set")

	request = urllib.request.Request(
		JIRA + path, data=json.dumps(body).encode() if body is not None else None,
		headers={
			"Accept": "application/json",
			"Authorization": "Basic " + base64.b64encode(
				("%s:%s" % (user, token)).encode()).decode(),
			"Content-Type": "application/json",
		},
		method="POST" if body is not None else "GET")

	try:
		with urllib.request.urlopen(request, timeout=60) as response:
			return json.load(response)
	except urllib.error.HTTPError as error:
		raise RuntimeError("Jira gave HTTP %d for %s" % (
			error.code, path.split("?")[0]))
	except urllib.error.URLError as error:
		raise RuntimeError("Jira is not reachable: %s" % error.reason)


def count(jql):
	return jira("/rest/api/3/search/approximate-count", {"jql": jql})["count"]


def filter_ids(filter_id):
	jql = jira("/rest/api/3/filter/%d" % filter_id)["jql"]
	ids = set()

	for group in re.findall(r"assignee IN \(([^)]*)\)", jql):
		ids |= {value.strip() for value in group.split(",") if value.strip()}

	return ids


def team_drift(team):
	"""The accounts of the filter that the team file does not have."""

	known = {member["jira"] for member in team["members"]}
	known |= {member["jira"] for member in team["not_counted"]}

	return sorted(filter_ids(team["filter"]) - known)


def jira_top(team, top, opts):
	window = "resolved >= %s AND resolved < %s" % (opts["start"], opts["after"])
	rows = []

	for member in team["members"]:
		jql = "assignee WAS %s AND %s" % (member["jira"], window)

		if JQL[top]:
			jql += " AND " + JQL[top]

		rows.append((member["name"], [count(jql)]))

	return rows


def pulls_top(team, opts):
	rows = []

	for member in team["members"]:
		out, code = run(
			"gh", "search", "prs", "--author=" + member["github"],
			"--created=%s..%s" % (opts["start"], opts["end"]),
			"--limit", str(SEARCH_LIMIT), "--json", "number")

		if code != 0:
			raise RuntimeError("gh search prs failed for %s: %s" % (
				member["github"], out[:200]))

		found = len(json.loads(out or "[]"))

		if found >= SEARCH_LIMIT:
			raise RuntimeError("%s has %d pulls or more: split the window" % (
				member["name"], SEARCH_LIMIT))

		rows.append((member["name"], [found]))

	return rows


def master_counts(team, opts):
	"""The commits and the written and generated lines of each member."""

	mirror = opts["mirror"]
	names = {member["git"].lower(): member["name"] for member in team["members"]}
	authors = ["--author=" + re.escape(email) for email in names]

	out = git_lines(
		mirror, "log", MIRROR_REF, "--no-merges", *authors,
		"--since=" + midnight(opts["start"]),
		"--until=" + midnight(opts["after"]),
		"--numstat", "--format=%x00%H %ae")

	totals = {name: {"commits": 0, "generated": 0, "written": 0}
		for name in names.values()}
	rows, name, sha = [], None, None

	for line in out:
		if line.startswith("\0"):
			sha, email = (line[1:].split(" ", 1) + [""])[:2]
			name = names.get(email.lower())

			if name:
				totals[name]["commits"] += 1
		elif name and line.strip():
			parts = line.split("\t")

			if len(parts) == 3 and parts[0].isdigit():
				rows.append((name, (sha, numstat_path(parts[2])),
					int(parts[0])))

	generated = generated_files(mirror, {key for _, key, _ in rows})

	for name, key, added in rows:
		totals[name]["generated" if key in generated else "written"] += added

	return totals


def ranked(rows):
	return sorted(rows, key=lambda row: (-row[1][0], row[0]))


LIMITS = [
	"\"Assignee at any time\" also counts a ticket that a person had for a "
	"short time.",
	"A ci:forward pull to Brian copies a team fork pull, so it does not count.",
	"Lines are not a measure of quality.",
]


def table(title, header, rows, me=None):
	lines = ["", "## " + title, "",
		"| Place | Person | " + " | ".join(header) + " |",
		"|---|---|" + "---|" * len(header)]

	for place, (name, values) in enumerate(ranked(rows), 1):
		cells = [str(place), name] + ["{:,}".format(value) for value in values]

		if name == me:
			cells = ["**%s**" % cell for cell in cells]

		lines.append("| %s |" % " | ".join(cells))

	return "\n".join(lines)


def progress(step, total, title, result):
	print("%d/%d %s: %s" % (step, total, title, result), flush=True)


def main(argv=sys.argv):
	opts = parse_args(argv)

	if not os.path.isfile(opts["team"]):
		raise SystemExit("%s is not there: copy team.local.json.example" % (
			opts["team"]))

	with open(opts["team"], encoding="utf-8") as file:
		team = json.load(file)

	opts["me"] = opts["me"] or team.get("me")
	opts["mirror"] = os.path.expanduser(opts["mirror"] or team.get("mirror", ""))

	steps = ["drift"] + [top for top in TOPS if top in opts["tops"]]
	tables = []
	master = None

	if "lines" in opts["tops"] or "commits" in opts["tops"]:
		tip, code = git(
			opts["mirror"], "log", MIRROR_REF, "-1", "--format=%cs")

		if code != 0:
			raise SystemExit("%s has no %s" % (opts["mirror"], MIRROR_REF))

		if tip < min(opts["end"], str(datetime.date.today())):
			print("[warning] %s ends on %s: fetch upstream first" % (
				MIRROR_REF, tip), flush=True)

	for step, top in enumerate(steps, 1):
		if top == "drift":
			try:
				drift = team_drift(team)
			except RuntimeError as error:
				progress(step, len(steps), "Compare the team filter with the team file",
					"skipped, %s" % error)

				continue

			progress(step, len(steps), "Compare the team filter with the team file",
				"%d new account(s)" % len(drift) if drift else "no change")

			for account in drift:
				print("\t%s is in filter %d but not in the team file" % (
					account, team["filter"]))

			continue

		title = TITLES[top]

		if top in JQL:
			rows = jira_top(team, top, opts)
			tables.append(table(title, ["Count"], rows, opts["me"]))
		elif top == "pulls":
			rows = pulls_top(team, opts)
			tables.append(table(title, ["Pulls"], rows, opts["me"]))
		else:
			if master is None:
				master = master_counts(team, opts)

			if top == "lines":
				rows = [(name, [data["written"], data["generated"],
					data["written"] + data["generated"]])
					for name, data in master.items()]
				tables.append(table(
					title, ["Written", "Generated", "All"], rows, opts["me"]))
			else:
				rows = [(name, [data["commits"]]) for name, data in master.items()]
				tables.append(table(title, ["Commits"], rows, opts["me"]))

		leader = ranked(rows)[0]

		progress(step, len(steps), title, "first is %s with %s" % (
			leader[0], "{:,}".format(leader[1][0])))

	print("\n# Team tops, %s..%s" % (opts["start"], opts["end"]))
	print("\n".join(tables))
	print("\n" + "\n".join("- " + limit for limit in LIMITS))
	print("\nNot counted: %s." % ", ".join(
		"%s (%s)" % (member["name"], member["reason"])
		for member in team["not_counted"]))


if __name__ == "__main__":
	try:
		main()
	except RuntimeError as error:
		raise SystemExit("[error] %s" % error)
