#!/usr/bin/env python3
"""Logic tests of LfrTeam/tops.py (lfrTeamTops), on fake data only.

No test calls Jira, GitHub, or the network. A fake count gives the Jira
numbers, a fake run gives the gh JSON, and the git counts read a fake repo in a
temporary folder.

The team file test reads LfrTeam/team.local.json, and the filter test reads
~/.claude/skills/pr-pre-check/pull_size.py. Each one skips when its file is
not there.

Run: python3 /media/georgelpop/Data/liferay/repos/lfrTools/tests/test_lfr_team_tops.py
"""

import contextlib
import importlib.util
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
import urllib.error
from unittest import mock

sys.dont_write_bytecode = True

for name in list(os.environ):
	if name.startswith("GIT_"):
		del os.environ[name]

LFRTOOLS = (
	os.environ.get("LFRTOOLS_DIR") or
	"/media/georgelpop/Data/liferay/repos/lfrTools")
TOPS = os.path.join(LFRTOOLS, "LfrTeam", "tops.py")
PULL_SIZE = os.path.expanduser("~/.claude/skills/pr-pre-check/pull_size.py")

spec = importlib.util.spec_from_file_location("team_tops", TOPS)
tops = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tops)

TEAM = {
	"filter": 1,
	"members": [
		{"name": "Ana", "jira": "id-ana", "github": "ana-gh", "git": "ana@example.com"},
		{"name": "Bea", "jira": "id-bea", "github": "bea-gh", "git": "Bea@Example.com"},
	],
	"not_counted": [{"name": "Po", "jira": "id-po", "reason": "a PO"}],
}


def capture(function, *args):
	output = io.StringIO()

	with contextlib.redirect_stdout(output):
		result = function(*args)

	return result, output.getvalue()


class ParseArgsTest(unittest.TestCase):
	def test_window_and_defaults(self):
		opts = tops.parse_args(["x", "2026-01-01..2026-12-31"])

		self.assertEqual(opts["start"], "2026-01-01")
		self.assertEqual(opts["end"], "2026-12-31")
		self.assertEqual(opts["after"], "2027-01-01")
		self.assertEqual(opts["tops"], tops.TOPS)
		self.assertTrue(opts["team"].endswith("LfrTeam/team.local.json"))
		self.assertIsNone(opts["me"])
		self.assertIsNone(opts["mirror"])

	def test_leap_day(self):
		opts = tops.parse_args(["x", "2028-02-01..2028-02-28"])

		self.assertEqual(opts["after"], "2028-02-29")

	def test_some_tops_and_paths(self):
		opts = tops.parse_args([
			"x", "--top", "lpp,lines", "2026-01-01..2026-03-31", "--team", "t.json",
			"--mirror", "/m"])

		self.assertEqual(opts["tops"], ["lpp", "lines"])
		self.assertEqual(opts["team"], "t.json")
		self.assertEqual(opts["mirror"], "/m")

	def test_errors(self):
		for argv, message in [
			(["x"], "START..END"),
			(["x", "2026-01-01"], "START..END"),
			(["x", "2026-02-30..2026-03-01"], "not a date"),
			(["x", "2026-03-01..2026-02-01"], "ends before"),
			(["x", "2026-01-01..2026-02-01", "--top", "lpp,bad"], "unknown top: bad"),
			(["x", "2026-01-01..2026-02-01", "--top", ","], "unknown top"),
			(["x", "2026-01-01..2026-02-01", "--top"], "needs a value"),
			(["x", "2026-01-01..2026-02-01", "extra"], "unexpected argument"),
		]:
			with self.subTest(argv=argv):
				with self.assertRaises(SystemExit) as raised:
					tops.parse_args(argv)

				self.assertIn(message, str(raised.exception))


class JiraTest(unittest.TestCase):
	def test_needs_the_credentials(self):
		with mock.patch.dict(os.environ, {"JIRA_API_USER": "", "JIRA_API_TOKEN": ""}):
			with self.assertRaises(RuntimeError) as raised:
				tops.jira("/rest/api/3/filter/1")

		self.assertIn("not set", str(raised.exception))

	def test_token_stays_in_the_header(self):
		seen = {}

		def urlopen(request, timeout):
			seen["url"] = request.full_url
			seen["auth"] = request.get_header("Authorization")

			raise urllib.error.HTTPError(request.full_url, 401, "no", {}, None)

		environment = {"JIRA_API_USER": "me", "JIRA_API_TOKEN": "FAKE-TOKEN-123"}

		with mock.patch.dict(os.environ, environment), \
				mock.patch.object(tops.urllib.request, "urlopen", urlopen):
			with self.assertRaises(RuntimeError) as raised:
				tops.count("project = LPP")

		self.assertIn("HTTP 401", str(raised.exception))
		self.assertNotIn("FAKE-TOKEN-123", str(raised.exception))
		self.assertNotIn("FAKE-TOKEN-123", seen["url"])
		self.assertTrue(seen["auth"].startswith("Basic "))

	def test_filter_ids_and_drift(self):
		jql = ("(a) OR (project = X AND assignee IN (id-ana, id-new, id-po)) "
			"OR (assignee IN (id-other))")

		with mock.patch.object(tops, "jira", return_value={"jql": jql}):
			self.assertEqual(tops.filter_ids(1),
				{"id-ana", "id-new", "id-po", "id-other"})
			self.assertEqual(tops.team_drift(TEAM), ["id-new", "id-other"])

	def test_queries_of_each_top(self):
		queries = []

		def count(jql):
			queries.append(jql)

			return len(queries)

		opts = tops.parse_args(["x", "2026-01-01..2026-12-31"])

		with mock.patch.object(tops, "count", count):
			rows = tops.jira_top(TEAM, "lpp", opts)
			tops.jira_top(TEAM, "fires", opts)
			tops.jira_top(TEAM, "tickets", opts)

		self.assertEqual(rows, [("Ana", [1]), ("Bea", [2])])
		self.assertEqual(queries[0], "assignee WAS id-ana AND resolved >= "
			"2026-01-01 AND resolved < 2027-01-01 AND project = LPP")
		self.assertTrue(queries[2].endswith("AND priority = Fire"))
		self.assertTrue(queries[4].endswith("resolved < 2027-01-01"))


class PullsTest(unittest.TestCase):
	def test_count_of_each_member(self):
		calls = []

		def run(*args):
			calls.append(args)

			return json.dumps([{"number": 1}] * (3 if "ana" in args[3] else 1)), 0

		opts = tops.parse_args(["x", "2026-01-01..2026-12-31"])

		with mock.patch.object(tops, "run", run):
			rows = tops.pulls_top(TEAM, opts)

		self.assertEqual(rows, [("Ana", [3]), ("Bea", [1])])
		self.assertIn("--author=ana-gh", calls[0])
		self.assertIn("--created=2026-01-01..2026-12-31", calls[0])
		self.assertIn("1000", calls[0])

	def test_failure_and_cap(self):
		opts = tops.parse_args(["x", "2026-01-01..2026-12-31"])

		with mock.patch.object(tops, "run", return_value=("down", 1)):
			with self.assertRaises(RuntimeError) as raised:
				tops.pulls_top(TEAM, opts)

		self.assertIn("failed for ana-gh: down", str(raised.exception))

		with mock.patch.object(tops, "SEARCH_LIMIT", 2), \
				mock.patch.object(tops, "run",
					return_value=(json.dumps([{}, {}]), 0)):
			with self.assertRaises(RuntimeError) as raised:
				tops.pulls_top(TEAM, opts)

		self.assertIn("split the window", str(raised.exception))


class MasterTest(unittest.TestCase):
	def setUp(self):
		self.folder = tempfile.TemporaryDirectory()
		self.addCleanup(self.folder.cleanup)
		self.repo = os.path.join(self.folder.name, "mirror")

		config = os.path.join(self.folder.name, "gitconfig")

		with open(config, "w", encoding="utf-8") as file:
			file.write("[user]\n\tname = T\n\temail = t@example.com\n"
				"[init]\n\tdefaultBranch = master\n[commit]\n\tgpgsign = false\n")

		patcher = mock.patch.dict(os.environ, {
			"GIT_CONFIG_GLOBAL": config, "GIT_CONFIG_NOSYSTEM": "1"})

		patcher.start()
		self.addCleanup(patcher.stop)

		subprocess.run(["git", "init", "-q", self.repo], check=True)

		self.commit("ana@example.com", "2025-12-31 12:00:00", {"old.txt": "o\n"})
		self.commit("ana@example.com", "2026-01-01 00:00:01", {
			"a.txt": "1\n2\n",
			"m/Language_es.properties": "x\n",
			"m/FooModel.java": "// @generated\nclass FooModel {}\n",
		})
		self.commit("bea@example.com", "2026-06-01 12:00:00", {"b.txt": "1\n2\n3\n"})
		self.commit("bea@example.com", "2026-06-02 12:00:00", {})
		self.commit("zed@example.com", "2026-06-03 12:00:00", {"z.txt": "z\n"})
		self.commit("ana@example.com", "2027-01-01 00:00:01", {"late.txt": "l\n"})

		self.git("checkout", "-q", "-b", "side", "HEAD~1")
		self.commit("ana@example.com", "2026-07-01 12:00:00", {"s.txt": "s\n"})
		self.git("checkout", "-q", "master")
		self.git("merge", "-q", "--no-ff", "-m", "merge", "side", env={
			"GIT_AUTHOR_EMAIL": "ana@example.com",
			"GIT_AUTHOR_DATE": "2026-07-02T12:00:00",
			"GIT_COMMITTER_DATE": "2026-07-02T12:00:00"})
		self.git("update-ref", "refs/remotes/upstream/master", "HEAD")

	def git(self, *args, env=None):
		subprocess.run(["git", "-C", self.repo, *args], check=True,
			capture_output=True, env=dict(os.environ, **(env or {})))

	def commit(self, email, when, files):
		for path, text in files.items():
			path = os.path.join(self.repo, path)

			os.makedirs(os.path.dirname(path), exist_ok=True)

			with open(path, "w", encoding="utf-8") as file:
				file.write(text)

		self.git("add", "-A")

		stamp = when.replace(" ", "T")

		self.git("commit", "-q", "--allow-empty", "-m", "c", env={
			"GIT_AUTHOR_DATE": stamp, "GIT_AUTHOR_EMAIL": email,
			"GIT_COMMITTER_DATE": stamp})

	def test_counts_of_the_window(self):
		opts = tops.parse_args(
			["x", "2026-01-01..2026-12-31", "--mirror", self.repo])

		totals = tops.master_counts(TEAM, opts)

		self.assertEqual(totals["Ana"],
			{"commits": 2, "generated": 3, "written": 3})
		self.assertEqual(totals["Bea"],
			{"commits": 2, "generated": 0, "written": 3})


class TableTest(unittest.TestCase):
	def test_order_and_format(self):
		output = tops.table("T", ["Written", "All"], [
			("Bea", [5, 9]), ("Ana", [1200, 1300]), ("Cid", [5, 6])])

		self.assertEqual(output.split("\n")[3:], [
			"| Place | Person | Written | All |",
			"|---|---|---|---|",
			"| 1 | Ana | 1,200 | 1,300 |",
			"| 2 | Bea | 5 | 9 |",
			"| 3 | Cid | 5 | 6 |",
		])


class TeamFileTest(unittest.TestCase):
	def test_real_team_file(self):
		path = os.path.join(LFRTOOLS, "LfrTeam", "team.local.json")

		if not os.path.isfile(path):
			self.skipTest("no team.local.json")

		with open(path, encoding="utf-8") as file:
			team = json.load(file)

		self.assertIsInstance(team["filter"], int)

		for member in team["members"]:
			with self.subTest(member=member["name"]):
				for field in ("name", "jira", "github", "git"):
					self.assertTrue(member.get(field), field)

		for member in team["not_counted"]:
			with self.subTest(member=member["name"]):
				self.assertTrue(member.get("jira"))
				self.assertTrue(member.get("reason"))

		ids = [member["jira"] for member in team["members"] + team["not_counted"]]
		emails = [member["git"].lower() for member in team["members"]]

		self.assertEqual(len(ids), len(set(ids)))
		self.assertEqual(len(emails), len(set(emails)))


class MeTest(unittest.TestCase):
	def test_row_of_me_is_bold(self):
		output = tops.table("T", ["N"], [("Ana", [2]), ("Bea", [1])], "Bea")

		self.assertIn("| 1 | Ana | 2 |", output)
		self.assertIn("| **2** | **Bea** | **1** |", output)

	def test_flag(self):
		self.assertEqual(tops.parse_args(
			["x", "2026-01-01..2026-02-01", "--me", "Ana"])["me"], "Ana")


class FilterTest(unittest.TestCase):
	def test_same_filter_as_pull_size(self):
		if not os.path.isfile(PULL_SIZE):
			self.skipTest("no pull_size.py")

		block = re.compile(
			r"^GENERATED_PATH = re\.compile\(.*?^GENERATED_MARKER = .*?$",
			re.MULTILINE | re.DOTALL)

		with open(PULL_SIZE, encoding="utf-8") as file:
			theirs = block.search(file.read()).group(0)

		with open(TOPS, encoding="utf-8") as file:
			ours = block.search(file.read()).group(0)

		self.assertEqual(ours, theirs, "Change both filters together")

	def test_numstat_path(self):
		self.assertEqual(tops.numstat_path("a/b.java"), "a/b.java")
		self.assertEqual(tops.numstat_path("a/{x => y}/b.java"), "a/y/b.java")
		self.assertEqual(tops.numstat_path("a/{ => y}/b.java"), "a/y/b.java")
		self.assertEqual(tops.numstat_path("old.txt => new.txt"), "new.txt")

	def test_generated_paths(self):
		files = {("s", "m/packageinfo"), ("s", "m/bnd.bnd"),
			("s", "x/Language_es.properties"), ("s", "m/a.js"),
			("s", "m/Language.properties")}

		self.assertEqual(tops.generated_files("/nowhere", files), {
			("s", "m/packageinfo"), ("s", "m/bnd.bnd"),
			("s", "x/Language_es.properties")})


class MainTest(unittest.TestCase):
	def setUp(self):
		self.folder = tempfile.TemporaryDirectory()
		self.addCleanup(self.folder.cleanup)
		self.team = os.path.join(self.folder.name, "team.json")

		with open(self.team, "w", encoding="utf-8") as file:
			json.dump(dict(TEAM, me="Bea", mirror="~/m"), file)

	def main(self, *args):
		return capture(tops.main, ["x", "2026-01-01..2026-12-31", "--team",
			self.team, *args])[1]

	def test_jira_tops_and_drift(self):
		with mock.patch.object(tops, "team_drift", return_value=["id-new"]), \
				mock.patch.object(tops, "count", side_effect=[4, 9]):
			output = self.main("--top", "lpp")

		self.assertIn("1/2 Compare the team filter with the team file: 1 new account",
			output)
		self.assertIn("\tid-new is in filter 1 but not in the team file", output)
		self.assertIn("2/2 LPP tickets resolved: first is Bea with 9", output)
		self.assertIn("| **1** | **Bea** | **9** |", output)
		self.assertIn("Not counted: Po (a PO).", output)
		self.assertIn("- Lines are not a measure of quality.", output)

	def test_drift_failure_does_not_stop_the_run(self):
		with mock.patch.object(tops, "team_drift",
					side_effect=RuntimeError("Jira gave HTTP 401")), \
				mock.patch.object(tops, "pulls_top",
					return_value=[("Ana", [2]), ("Bea", [1])]):
			output = self.main("--top", "pulls")

		self.assertIn("skipped, Jira gave HTTP 401", output)
		self.assertIn("| 1 | Ana | 2 |", output)

	def test_lines_and_commits_read_master_once(self):
		totals = {"Ana": {"commits": 7, "generated": 10, "written": 5},
			"Bea": {"commits": 3, "generated": 0, "written": 8}}

		with mock.patch.object(tops, "team_drift", return_value=[]), \
				mock.patch.object(tops, "git",
					return_value=("2099-01-01", 0)), \
				mock.patch.object(tops, "master_counts",
					return_value=totals) as master:
			output = self.main("--top", "lines,commits")

		self.assertEqual(master.call_count, 1)
		self.assertIn("| **1** | **Bea** | **8** | **0** | **8** |", output)
		self.assertIn("| 2 | Ana | 5 | 10 | 15 |", output)
		self.assertIn("| 1 | Ana | 7 |", output)
		self.assertNotIn("[warning]", output)

	def test_me_and_mirror_from_the_team_file(self):
		seen = []

		def git(repo, *args):
			seen.append(repo)

			return ("2099-01-01", 0)

		with mock.patch.object(tops, "team_drift", return_value=[]), \
				mock.patch.object(tops, "git", git), \
				mock.patch.object(tops, "master_counts", return_value={
					"Ana": {"commits": 1, "generated": 0, "written": 1}}):
			self.main("--top", "commits")
			output = self.main("--top", "commits", "--me", "Ana", "--mirror", "/x")

		self.assertEqual(seen, [os.path.expanduser("~/m"), "/x"])
		self.assertIn("| **1** | **Ana** | **1** |", output)

	def test_missing_team_file(self):
		with self.assertRaises(SystemExit) as raised:
			capture(tops.main, ["x", "2026-01-01..2026-12-31", "--team",
				os.path.join(self.folder.name, "none.json")])

		self.assertIn("copy team.local.json.example", str(raised.exception))

	def test_old_mirror_warns_and_missing_mirror_stops(self):
		with mock.patch.object(tops, "team_drift", return_value=[]), \
				mock.patch.object(tops, "git",
					return_value=("2026-06-01", 0)), \
				mock.patch.object(tops, "master_counts", return_value={
					"Ana": {"commits": 1, "generated": 0, "written": 1}}):
			output = self.main("--top", "commits")

		self.assertIn("[warning] upstream/master ends on 2026-06-01", output)

		with mock.patch.object(tops, "git", return_value=("", 128)):
			with self.assertRaises(SystemExit) as raised:
				self.main("--top", "lines")

		self.assertIn("has no upstream/master", str(raised.exception))


if __name__ == "__main__":
	unittest.main()
