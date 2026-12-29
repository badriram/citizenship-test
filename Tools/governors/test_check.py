#!/usr/bin/env python3
"""Tests for check.py and publish.sh. Offline: python3 Tools/governors/test_check.py"""
import contextlib
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import check

TODAY = "2027-01-15"
STATES = [f"{a}{b}" for a in "ABCDE" for b in "KLMNOPQRST"]
TOOLS = Path(__file__).resolve().parent


def person(name, *terms, kind="governor") -> str:
    lines = [f"name: {json.dumps(name)}", "roles:"]
    for start, end in terms:
        lines += [f"- type: {kind}", f"  start_date: {start}", f"  end_date: {end}"]
    return "\n".join(lines) + "\n"


def wiki(code, name, start, end=None, entity="Q1") -> dict:
    row = {"code": code, "gov": f"http://www.wikidata.org/entity/{entity}", "govLabel": name,
           "start": f"{start}T00:00:00Z"}
    if end:
        row["end"] = f"{end}T00:00:00Z"
    return {key: {"value": value} for key, value in row.items()}


class Case(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.out = self.root / "out"
        self.listed = {code: "Olivia Oldham" for code in STATES} | {"GU": "Gus Guam"}
        self.wiki = [wiki(code, "Olivia Oldham", "2023-01-05") for code in STATES]
        self.wiki.append(wiki("GU", "Gus Guam", "2023-01-05"))
        for code in STATES:
            self.put(code, "old", person("Olivia Oldham", ("2023-01-05", "2028-01-05")))

    def put(self, code, name, text):
        path = self.root / "os" / "data" / code.lower() / "executive" / f"{name}.yml"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def successor(self, code, name="Nora Newman", start="2027-01-11", ended=True):
        if ended:
            self.put(code, "old", person("Olivia Oldham", ("2023-01-05", start)))
        self.put(code, "new", person(name, (start, "2031-01-05")))

    def run_check(self, previous=None, wikidata=True, expect=0):
        for old in self.out.glob("*"):
            old.unlink()
        source = {"updated": "2026-12-29", "note": "kept", "governors": self.listed}
        (self.root / "governors.json").write_text(json.dumps(source))
        (self.root / "wiki.json").write_text(json.dumps(self.wiki) if wikidata else "down")
        args = ["--open-states", str(self.root / "os"), "--out", str(self.out), "--today", TODAY,
                "--governors", str(self.root / "governors.json"), "--wikidata", str(self.root / "wiki.json")]
        if previous:
            (self.root / "previous.json").write_text(json.dumps(previous))
            args += ["--previous", str(self.root / "previous.json")]
        with open(os.devnull, "w") as quiet, contextlib.redirect_stdout(quiet):
            self.assertEqual(check.main(args), expect)

    def proposal(self):
        path = self.out / "governors.json"
        return json.loads(path.read_text()) if path.exists() else None

    def text(self, name):
        path = self.out / name
        return path.read_text() if path.exists() else None


class CheckTests(Case):
    def test_nothing_to_do(self):
        self.run_check()
        self.assertIsNone(self.proposal())
        self.assertEqual(self.text("issue-body.md"), "")

    def test_changed_governor(self):
        self.successor("AK")
        self.wiki.append(wiki("AK", "Nora Q. Newman", "2027-01-11"))
        self.run_check()
        new = self.proposal()
        self.assertEqual(new["governors"], self.listed | {"AK": "Nora Newman"})
        self.assertEqual((new["updated"], new["note"]), (TODAY, "kept"))
        self.assertIn("| AK | Olivia Oldham | Nora Newman | 2027-01-11 |", self.text("pr-body.md"))
        self.assertIn("| agrees |", self.text("pr-body.md"))
        self.assertEqual(self.text("issue-body.md"), "")

    def test_a_missed_change_is_found_whatever_the_updated_date(self):
        # Took office before `updated`: the old check compared the two and stayed silent.
        self.successor("AK", start="2026-12-07")
        self.run_check()
        self.assertEqual(self.proposal()["governors"]["AK"], "Nora Newman")
        self.assertIn("**no**", self.text("pr-body.md"))

    def test_future_governor_is_never_proposed(self):
        self.put("AK", "old", person("Olivia Oldham", ("2023-01-05", "2027-01-19")))
        self.put("AK", "new", person("Nora Newman", ("2027-01-19", "2031-01-05")))
        self.wiki.append(wiki("AK", "Nora Newman", "2027-01-19"))
        self.run_check()
        self.assertIsNone(self.proposal())
        self.assertEqual(self.text("issue-body.md"), "")

    def test_predecessor_without_an_end_date(self):
        self.put("AK", "old", "name: Olivia Oldham\nroles:\n- type: governor\n  start_date: 2023-01-05\n")
        self.successor("AK", ended=False)
        self.run_check()
        self.assertEqual(self.proposal()["governors"]["AK"], "Nora Newman")

    def test_wikidata_ahead_of_open_states(self):
        self.wiki.append(wiki("AK", "Nora Newman", "2027-01-11"))
        self.run_check()
        self.assertIsNone(self.proposal())
        self.assertIn("| AK | Olivia Oldham | Wikidata has [Nora Newman]", self.text("issue-body.md"))

    def test_correction_made_here_first_is_not_reverted(self):
        self.listed["AK"] = "Nora Newman"
        self.wiki.append(wiki("AK", "Nora Newman", "2027-01-11"))
        self.run_check()
        self.assertIsNone(self.proposal())
        self.assertEqual(self.text("issue-body.md"), "")
        self.run_check(wikidata=False)
        self.assertIsNone(self.proposal())

    def test_term_ended_without_successor(self):
        self.put("AK", "old", person("Olivia Oldham", ("2023-01-05", "2027-01-11")))
        self.run_check()
        self.assertIsNone(self.proposal())
        self.assertIn("ended 2027-01-11 and no successor", self.text("issue-body.md"))
        self.assertIn("Probably re-elected", self.text("issue-body.md"))
        self.wiki.append(wiki("AK", "Nora Newman", "2027-01-11"))
        self.run_check()
        self.assertNotIn("Probably re-elected", self.text("issue-body.md"))
        self.assertIn("Wikidata has [Nora Newman]", self.text("issue-body.md"))

    def test_missing_state(self):
        (self.root / "os/data/ak/executive/old.yml").unlink()
        self.run_check()
        self.assertIn("| AK | Olivia Oldham | Open States has no single current governor", self.text("issue-body.md"))

    def test_malformed_and_hostile_files(self):
        self.put("AK", "bad", "type: governor\nroles: [unclosed")
        self.put("AL", "bad", person("Eve $(touch pwned) `id`", ("2027-01-11", "2031-01-05")))
        self.put("AM", "bad", person("Eve [x](http://evil.example) @someone", ("2027-01-11", "2031-01-05")))
        self.put("AN", "bad", person("Nora Newman", ("soon", "2031-01-05")))
        self.put("AO", "bad", "- just\n- a list\n")
        self.put("AP", "bad", "roles: governor\nname: 7\n")
        self.run_check()
        self.assertIsNone(self.proposal())
        issue = self.text("issue-body.md")
        for code in ("AK", "AL", "AM", "AN", "AP"):
            self.assertIn(f"| {code} |", issue)
        self.assertNotRegex(issue, r"pwned|evil|@someone|soon")

    def test_symlink_is_not_followed(self):
        (self.root / "secret").write_text(person("Nora Newman", ("2027-01-11", "2031-01-05")))
        (self.root / "os/data/ak/executive/link.yml").symlink_to(self.root / "secret")
        self.run_check()
        self.assertIsNone(self.proposal())

    def test_changed_layout_stops_the_run(self):
        for code in STATES[:10]:
            (self.root / f"os/data/{code.lower()}/executive/old.yml").unlink()
        self.run_check(expect=2)
        self.assertIsNone(self.text("issue-body.md"))

    def test_wikidata_down(self):
        self.successor("AK")
        self.run_check(wikidata=False)
        self.assertEqual(self.proposal()["governors"]["AK"], "Nora Newman")
        self.assertIn("not reachable", self.text("pr-body.md"))
        self.assertIsNone(self.text("issue-body.md"))
        self.assertTrue((self.out / "incomplete").exists())

    def test_territory_uses_wikidata(self):
        self.wiki[-1] = wiki("GU", "Gus Guam", "2023-01-05", "2027-01-04")
        self.wiki.append(wiki("GU", "Q99", "2027-01-04", entity="Q99"))
        self.run_check()
        self.assertIsNone(self.proposal())
        self.assertIn("| GU | Gus Guam | Wikidata has [Q99](https://www.wikidata.org/wiki/Q99)", self.text("issue-body.md"))

    def test_reviewer_spelling_and_date_are_kept(self):
        self.successor("AK", name="Eleanor J. Newman Jr.")
        reviewed = {"updated": "2027-01-12", "governors": self.listed | {"AK": "Eleanor Newman"}}
        self.run_check(previous=reviewed)
        self.assertEqual(self.proposal()["governors"]["AK"], "Eleanor Newman")
        self.assertEqual(self.proposal()["updated"], "2027-01-12")
        self.successor("AL")
        self.run_check(previous=reviewed)
        self.assertEqual(self.proposal()["governors"]["AK"], "Eleanor Newman")
        self.assertEqual(self.proposal()["updated"], TODAY)

    def test_same_person(self):
        for a, b in [("JB Pritzker", "J. B. Pritzker"), ("Albert Bryan Jr.", "Albert Bryan"),
                     ("Jenniffer González-Colón", "Jenniffer Gonzalez"), ("Dan McKee", "Daniel J. McKee"),
                     ("Mike DeWine", "Richard Michael DeWine"), ("Kevin Stitt", "J. Kevin Stitt"),
                     ("Michelle Lujan Grisham", "Michelle Grisham"), ("Joe Lombardo", "Joseph Lombardo, III")]:
            self.assertTrue(check.same_person(a, b) and check.same_person(b, a), (a, b))
        for a, b in [("John Sununu", "Chris Sununu"), ("Mike Johnson", "Dusty Johnson"),
                     ("Andy Beshear", "Steve Beshear"), ("Pat Brown Jr.", "Pat Brown III"), ("Ann Lee", "Q123")]:
            self.assertFalse(check.same_person(a, b) or check.same_person(b, a), (a, b))

    def test_valid_name(self):
        for good in ["Jenniffer González-Colón", "Beto O'Rourke", "Albert Bryan Jr.", "J. B. Pritzker"]:
            self.assertEqual(check.valid_name(good), good)
        for bad in [None, 7, "", "Cher", "Ann Lee; rm -rf", "Ann | Lee", "Ann\u202eLee Roe", "Аnn Lee",
                    "Ann Lee <b>", "$HOME Lee", "-n Lee", "Ann Lee" * 20]:
            self.assertIsNone(check.valid_name(bad), bad)


FAKE_GH = r'''#!/usr/bin/env python3
"""Stands in for `gh api`: keeps pulls and issues in a JSON file and filters with jq."""
import json, os, subprocess, sys
state_path = os.environ["FAKE_STATE"]; state = json.load(open(state_path))
args = sys.argv[1:]; assert args.pop(0) == "api", args
method, jq, fields, path = "GET", ".", {}, None
while args:
    a = args.pop(0)
    if a == "-X": method = args.pop(0)
    elif a == "--jq": jq = args.pop(0)
    elif a == "--silent": jq = "empty"
    elif a in ("-f", "-F"):
        k, v = args.pop(0).split("=", 1)
        fields[k] = open(v[1:]).read() if a == "-F" and v.startswith("@") else v
    else: path = a
route, _, query = path.partition("?"); parts = route.split("/")[3:]
kind = parts[0]; items = state[kind]
state["log"].append(f"{method} {'/'.join(parts)}")
if method == "POST" and len(parts) == 1:
    if kind == "pulls" and not state["may_open"]:
        print("gh: GitHub Actions is not permitted to create or approve pull requests (HTTP 403)", file=sys.stderr)
        json.dump(state, open(state_path, "w")); sys.exit(1)
    reply = {"number": len(state["pulls"]) + len(state["issues"]) + 1, "state": "open", "html_url": "URL",
             "merged_at": None, "pull_request": None, **fields}
    items.append(reply)
elif method == "POST": reply = {}
elif len(parts) == 2:
    reply = next(i for i in items if str(i["number"]) == parts[1])
    if method == "PATCH": reply.update(fields)
else: reply = [i for i in reversed(items) if f"state={i['state']}" in query]
json.dump(state, open(state_path, "w"))
sys.exit(subprocess.run(["jq", "-r", jq], input=json.dumps(reply), text=True).returncode)
'''


class PublishTests(Case):
    def setUp(self):
        super().setUp()
        self.state = self.root / "state.json"
        self.save({"pulls": [], "issues": [], "log": [], "may_open": True})
        (self.root / "bin").mkdir()
        (self.root / "bin/gh").write_text(FAKE_GH)
        (self.root / "bin/gh").chmod(0o755)
        self.origin, self.work = self.root / "origin.git", self.root / "work"
        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", self.origin], check=True)
        subprocess.run(["git", "clone", "-q", self.origin, self.work], check=True, stderr=subprocess.DEVNULL)
        self.commit_main()

    def git(self, *args):
        identity = ["-c", "user.name=t", "-c", "user.email=t@example.invalid"]
        return subprocess.run(["git", *identity, *args], cwd=self.work, check=True, capture_output=True, text=True).stdout.strip()

    def commit_main(self):
        (self.work / "data").mkdir(exist_ok=True)
        source = {"updated": "2026-12-29", "note": "kept", "governors": self.listed}
        (self.work / "data/governors.json").write_text(json.dumps(source, indent=2) + "\n")
        self.git("add", ".")
        self.git("commit", "-q", "-m", "main")
        self.git("push", "-q", "origin", "main")

    def load(self):
        return json.loads(self.state.read_text())

    def save(self, state):
        self.state.write_text(json.dumps(state))

    def day(self):
        """One run of the workflow. Returns the writes it made."""
        self.git("checkout", "-q", "main")
        self.git("fetch", "-q", "--prune", "origin")
        try:
            previous = json.loads(self.git("show", "origin/governors-update:data/governors.json"))
        except subprocess.CalledProcessError:
            previous = None
        self.run_check(previous=previous)
        self.save(self.load() | {"log": []})
        env = os.environ | {"PATH": f"{self.root / 'bin'}:{os.environ['PATH']}", "FAKE_STATE": str(self.state),
                            "GITHUB_REPOSITORY": "o/r", "GH_TOKEN": "x"}
        done = subprocess.run([TOOLS / "publish.sh", self.out], cwd=self.work, env=env, capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        return [line for line in self.load()["log"] if not line.startswith("GET")]

    def tip(self):
        return self.git("ls-remote", "origin", "refs/heads/governors-update")[:40]

    def on_branch(self):
        self.git("fetch", "-q", "origin")
        return json.loads(self.git("show", "origin/governors-update:data/governors.json"))["governors"]

    def test_quiet_day_writes_nothing(self):
        self.assertEqual(self.day(), [])
        self.assertEqual(self.tip(), "")

    def test_one_pull_request_is_opened_then_updated(self):
        self.successor("AK")
        self.assertEqual(self.day(), ["POST pulls"])
        first = self.tip()
        self.assertEqual(self.on_branch()["AK"], "Nora Newman")
        self.assertEqual(self.day(), [])
        self.assertEqual(self.tip(), first)

        # A reviewer corrects a spelling and main moves; the next change keeps both.
        self.git("checkout", "-q", "-B", "review", first)
        path = self.work / "data/governors.json"
        path.write_text(path.read_text().replace("Nora Newman", "Nora P. Newman"))
        self.git("commit", "-q", "-am", "spelling")
        self.git("push", "-q", "origin", "HEAD:governors-update")
        self.git("checkout", "-q", "main")
        self.listed["AM"] = "Olivia P. Oldham"
        self.commit_main()
        self.successor("AL")
        self.assertEqual(self.day(), ["PATCH pulls/1"])
        branch = self.on_branch()
        self.assertEqual((branch["AK"], branch["AL"], branch["AM"]), ("Nora P. Newman", "Nora Newman", "Olivia P. Oldham"))
        self.git("merge-base", "--is-ancestor", first, self.tip())  # never force-pushed
        self.git("merge-base", "--is-ancestor", "main", self.tip())
        self.assertEqual(len(self.load()["pulls"]), 1)

    def test_closed_pull_request_stays_closed_until_something_changes(self):
        self.successor("AK")
        self.day()
        state = self.load()
        state["pulls"][0] |= {"state": "closed", "head": {"sha": self.tip()}}
        self.save(state)
        self.assertEqual(self.day(), [])
        self.successor("AL")
        self.assertEqual(self.day(), ["POST pulls"])

    def test_falls_back_to_an_issue_when_not_allowed_to_open_one(self):
        self.save(self.load() | {"may_open": False})
        self.successor("AK")
        self.wiki.append(wiki("AL", "Nora Newman", "2027-01-11"))
        self.assertEqual(self.day(), ["POST pulls", "POST issues"])
        body = self.load()["issues"][0]["body"]
        self.assertIn("https://github.com/o/r/compare/main...governors-update?expand=1", body)
        self.assertIn("| AK | Olivia Oldham | Nora Newman |", body)
        self.assertIn("| AL | Olivia Oldham | Wikidata has", body)
        self.assertEqual(self.on_branch()["AK"], "Nora Newman")
        self.assertEqual(self.day(), ["POST pulls"])  # tries again, but the issue is unchanged

    def test_issue_is_updated_then_cleared(self):
        self.wiki.append(wiki("AK", "Nora Newman", "2027-01-11"))
        self.assertEqual(self.day(), ["POST issues"])
        self.assertEqual(self.day(), [])
        self.wiki.append(wiki("AL", "Nora Newman", "2027-01-11"))
        self.assertEqual(self.day(), ["PATCH issues/1", "POST issues/1/comments"])
        del self.wiki[-2:]
        self.assertEqual(self.day(), ["PATCH issues/1", "POST issues/1/comments"])
        self.assertIn("can be closed", self.load()["issues"][0]["body"])
        self.assertEqual(self.load()["issues"][0]["state"], "open")
        self.assertEqual(self.day(), [])


if __name__ == "__main__":
    unittest.main()
