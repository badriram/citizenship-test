#!/usr/bin/env python3
"""Compare every governor in data/governors.json with Open States and Wikidata.

Open States (https://github.com/openstates/people, CC0) is the source for the states, DC and
Puerto Rico. A different person there whose term has started becomes a proposed edit. Wikidata
is slower to drop old governors but often quicker to add new ones, so it is a second opinion,
and the only check for the territories Open States does not cover.

Nothing is published from here. Files written to --out, for publish.sh:
  governors.json, pr-body.md   a proposed edit; absent when there is none
  issue-body.md                what a person should look at; empty when nothing,
                               absent when Wikidata could not be reached
  incomplete                   present when Wikidata could not be reached

Upstream data is untrusted: names must pass valid_name() before they are used or shown.
"""
import argparse
import datetime
import json
import re
import sys
import time
import unicodedata
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path

import yaml

GOVERNORS_FILE = Path(__file__).resolve().parents[2] / "data" / "governors.json"
NOT_IN_OPEN_STATES = {"AS", "GU", "MP", "VI"}
# A change this old should have been made long ago. More likely Open States is behind a
# correction made here by hand, so it needs Wikidata's agreement to be proposed.
RECENT_DAYS = 365
MAX_FILE_BYTES = 256 * 1024
# Fewer readable states than this means Open States changed its layout.
MIN_STATES = 45

# Everyone who has held each state's or territory's "office held by head of government" (P1313),
# from their own "position held" (P39) statements, which are better kept than the state's P6.
QUERY = """
SELECT ?code ?gov ?govLabel ?start ?end WHERE {
  ?state wdt:P300 ?iso; wdt:P1313 ?office.
  FILTER(STRSTARTS(?iso, "US-"))
  BIND(STRAFTER(?iso, "US-") AS ?code)
  ?gov p:P39 ?st. ?st ps:P39 ?office; pq:P580 ?start.
  FILTER(?start > "2010-01-01T00:00:00Z"^^xsd:dateTime)
  OPTIONAL { ?st pq:P582 ?end }
  FILTER NOT EXISTS { ?st wikibase:rank wikibase:DeprecatedRank }
  SERVICE wikibase:label { bd:serviceParam wikibase:language "en,mul". }
}
"""


@dataclass
class Term:
    name: str
    start: str
    end: str | None
    link: str

    def ended(self, today: str) -> bool:
        return self.end is not None and self.end <= today


@dataclass
class StateRecord:
    terms: list[Term] = field(default_factory=list)
    problems: list[str] = field(default_factory=list)


@dataclass
class Result:
    changes: dict[str, tuple[str, Term, str]] = field(default_factory=dict)  # code: old, new, wikidata
    issues: list[tuple[str, str, str]] = field(default_factory=list)         # code, listed, what
    renewals: list[tuple[str, str, str]] = field(default_factory=list)       # same, probably re-elected
    notes: list[str] = field(default_factory=list)


# ---------------------------------------------------------------- untrusted values

def valid_name(value) -> str | None:
    """A cleaned-up personal name, or None. Allows only Latin letters and name punctuation,
    so a name can carry no markup, link, mention or shell syntax."""
    if not isinstance(value, str) or len(value) > 200:
        return None
    name = " ".join(unicodedata.normalize("NFC", value).split()).replace("\u2019", "'")
    if not 4 <= len(name) <= 60 or " " not in name or not name[0].isalpha():
        return None
    for char in name:
        latin = char.isalpha() and unicodedata.name(char, "").startswith("LATIN ")
        if not latin and char not in " -'.,":
            return None
    return name


def valid_day(value) -> str | None:
    if isinstance(value, datetime.date):  # unquoted dates in YAML
        value = value.isoformat()[:10]
    if not isinstance(value, str) or not re.fullmatch(r"\d{4}-\d{2}-\d{2}", value, re.ASCII):
        return None
    try:
        return datetime.date.fromisoformat(value).isoformat()
    except ValueError:
        return None


# ---------------------------------------------------------------- comparing names

SUFFIXES = {"jr", "sr", "ii", "iii", "iv"}
NICKNAMES = {
    "bill": {"william"}, "bob": {"robert"}, "chuck": {"charles"}, "jim": {"james"},
    "joe": {"joseph"}, "kathy": {"katherine", "kathleen"}, "katie": {"katherine", "kathleen"},
    "larry": {"lawrence"}, "liz": {"elizabeth"}, "mike": {"michael"}, "ned": {"edward"},
    "rick": {"richard"}, "steve": {"stephen", "steven"}, "tom": {"thomas"}, "tony": {"anthony"},
}


def name_parts(name: str) -> tuple[list[str], set[str]]:
    folded = unicodedata.normalize("NFKD", name.lower().translate({0xF8: "o", 0x142: "l"}))
    folded = "".join(c for c in folded if not unicodedata.combining(c)).replace("'", "")
    words = re.sub(r"[^a-z]+", " ", folded).split()
    suffix = {w for w in words if w in SUFFIXES}
    words = [w for w in words if w not in SUFFIXES]
    # "J. B. Pritzker" is "JB Pritzker", but a lone initial says nothing.
    joined = re.sub(r"\b(\w) (?=\w\b)", r"\1", " ".join(words)).split()
    return [w for w in joined if len(w) > 1], suffix


def same_person(a: str, b: str) -> bool:
    (words_a, suffix_a), (words_b, suffix_b) = name_parts(a), name_parts(b)
    if suffix_a and suffix_b and suffix_a != suffix_b:
        return False
    if len(words_a) < 2 or len(words_b) < 2:
        return words_a == words_b
    # Either surname may be shortened: González-Colón, González.
    if words_a[-1] not in words_b[1:] and words_b[-1] not in words_a[1:]:
        return False

    def alike(x: str, y: str) -> bool:
        short, long = sorted((x, y), key=len)
        return (x == y or (len(short) >= 3 and long.startswith(short))
                or y in NICKNAMES.get(x, ()) or x in NICKNAMES.get(y, ()))

    return any(alike(x, y) for x in words_a[:-1] for y in words_b[:-1])


# ---------------------------------------------------------------- sources

def read_open_states(root: Path, codes) -> dict[str, StateRecord]:
    records = {}
    for code in codes:
        record = records[code] = StateRecord()
        folder = root / "data" / code.lower() / "executive"
        wanted = {"governor", "mayor"} if code == "DC" else {"governor"}
        for path in sorted(folder.glob("*.yml")):
            relative = urllib.parse.quote(f"data/{code.lower()}/executive/{path.name}")
            # Not a commit link: that would change the report every day.
            link = f"https://github.com/openstates/people/blob/main/{relative}"
            if path.is_symlink() or path.stat().st_size > MAX_FILE_BYTES:
                record.problems.append(f"[file]({link}) skipped: not a normal small file")
                continue
            raw = path.read_bytes()
            try:
                person = yaml.safe_load(raw)
                roles = person.get("roles") or []
                held = [r for r in roles if r.get("type") in wanted]
            except (yaml.YAMLError, AttributeError, TypeError, ValueError, RecursionError):
                if b"governor" in raw or b"mayor" in raw:
                    record.problems.append(f"[file]({link}) could not be read")
                continue
            if not held:
                continue
            name = valid_name(person.get("name"))
            if name is None:
                record.problems.append(f"[file]({link}) has a name that failed validation")
                continue
            for role in held:
                start, end = valid_day(role.get("start_date")), valid_day(role.get("end_date"))
                if start is None or (end is None and role.get("end_date")):
                    record.problems.append(f"[{name}]({link}) has a missing or invalid term date")
                    continue
                record.terms.append(Term(name, start, end, link))
    return records


def fetch_wikidata() -> list:
    url = "https://query.wikidata.org/sparql?" + urllib.parse.urlencode({"query": QUERY})
    request = urllib.request.Request(url, headers={
        "Accept": "application/sparql-results+json",
        "User-Agent": "citizenship-test-governors-check/2.0 (https://github.com/badriram/citizenship-test)",
    })
    for attempt in range(3):
        try:
            with urllib.request.urlopen(request, timeout=90) as response:
                return json.load(response)["results"]["bindings"]
        except (OSError, ValueError, KeyError):
            if attempt == 2:
                raise
            time.sleep(20 * (attempt + 1))


def read_wikidata(rows: list) -> dict[str, list[Term]]:
    terms: dict[str, list[Term]] = {}
    for row in rows:
        entity = row["gov"]["value"].rsplit("/", 1)[-1]
        start = valid_day(row["start"]["value"][:10])
        end = valid_day(row["end"]["value"][:10]) if "end" in row else None
        if not re.fullmatch(r"Q\d+", entity, re.ASCII) or start is None:
            continue
        # Someone without a usable label is still shown, by item number.
        name = valid_name(row["govLabel"]["value"]) or entity
        terms.setdefault(row["code"]["value"], []).append(
            Term(name, start, end, f"https://www.wikidata.org/wiki/{entity}"))
    return terms


def latest(terms: list[Term], today: str) -> Term | None:
    """The last term to have started. None if there is none, or two people share the date."""
    started = [t for t in terms if t.start <= today]
    if not started:
        return None
    newest = max(t.start for t in started)
    found = [t for t in started if t.start == newest]
    if any(not same_person(t.name, found[0].name) for t in found):
        return None
    return max(found, key=lambda t: t.end or "9999")


# ---------------------------------------------------------------- the comparison

def compare(listed: dict[str, str], states: dict[str, StateRecord],
            wikidata: dict[str, list[Term]] | None, today: str) -> Result:
    result = Result()
    recent = (datetime.date.fromisoformat(today) - datetime.timedelta(days=RECENT_DAYS)).isoformat()

    for code, ours in sorted(listed.items()):
        def issue(what: str) -> None:
            result.issues.append((code, ours, what))

        wiki = latest((wikidata or {}).get(code, []), today)
        if wiki and wiki.ended(today):
            wiki = None
        wiki_text = f"[{wiki.name}]({wiki.link}) since {wiki.start}" if wiki else "nobody clearly in office"

        if code in NOT_IN_OPEN_STATES:
            if wikidata is not None and not (wiki and same_person(ours, wiki.name)):
                issue(f"Wikidata has {wiki_text}. Open States does not cover this territory.")
            continue

        record = states[code]
        for problem in record.problems:
            issue(f"Open States {problem}.")
        current = latest(record.terms, today)
        # Already corrected here, ahead of Open States.
        ours_is_newer = (wiki is not None and current is not None and same_person(ours, wiki.name)
                         and wiki.start > current.start and not same_person(ours, current.name))

        if current is None:
            issue(f"Open States has no single current governor. Wikidata has {wiki_text}.")
        elif ours_is_newer:
            result.notes.append(f"{code}: Open States still has {current.name}; Wikidata agrees with {ours}.")
        elif current.ended(today):
            what = (f"Open States: the term of [{current.name}]({current.link}) ended {current.end} and no "
                    f"successor is listed. Wikidata has {wiki_text}.")
            if wiki and same_person(ours, wiki.name):
                result.renewals.append((code, ours, what))
            else:
                issue(what)
        elif same_person(ours, current.name):
            if wiki and wiki.start > current.start and not same_person(ours, wiki.name):
                issue(f"Wikidata has {wiki_text}. Open States still has [{current.name}]({current.link}).")
        elif current.start >= recent or (wiki and same_person(current.name, wiki.name)):
            if wikidata is None:
                opinion = "not reachable"
            elif wiki and same_person(current.name, wiki.name):
                opinion = "agrees"
            else:
                opinion = f"**no**: {wiki_text}"
            result.changes[code] = (ours, current, opinion)
        else:
            issue(f"Open States has [{current.name}]({current.link}) since {current.start}, which is too old "
                  f"to be a new governor, and Wikidata has {wiki_text}.")
    return result


def edited(data: dict, previous: dict | None, result: Result, today: str) -> dict:
    """The proposed file. A spelling a reviewer already corrected on the branch is kept."""
    earlier = (previous or {}).get("governors", {})
    governors = dict(data["governors"])
    for code, (_, new, _) in result.changes.items():
        kept = valid_name(earlier.get(code))
        governors[code] = kept if kept and same_person(kept, new.name) else new.name
    unchanged = governors == earlier and valid_day(previous.get("updated"))
    return {**data, "updated": previous["updated"] if unchanged else today, "governors": governors}


def pr_body(result: Result) -> str:
    rows = [f"| {code} | {old} | {new.name} | {new.start} | [Open States]({new.link}) | {opinion} |"
            for code, (old, new, opinion) in sorted(result.changes.items())]
    return "\n".join([
        "Open States lists a different governor, already in office, for these states.",
        "The iOS app and the web study page read this file from `main`, so merging publishes it.",
        "Check each name against the state's official site first.",
        "",
        "| State | Listed now | New | Term began | Source | Wikidata |",
        "|---|---|---|---|---|---|",
        *rows,
        "",
        "Update the governor in `CitizenshipTest/Data/StatesData.swift`, the app's last fallback, too.",
        "To correct a spelling, edit the file on this branch; later runs keep it.",
        "Closing this pull request stops it from being reopened until the proposal changes.",
        "",
        "Opened by `.github/workflows/governors-check.yml`.",
    ]) + "\n"


def issue_body(result: Result) -> str:
    def table(rows) -> list[str]:
        return ["", "| State | We list | What was found |", "|---|---|---|",
                *(f"| {code} | {ours} | {what} |" for code, ours, what in rows), ""]

    parts = []
    if result.issues:
        parts += ["The daily check found governors it could not settle by itself. Check each against the official",
                  "site and edit `data/governors.json` (and `updated`) if it is wrong.", *table(result.issues)]
    if result.renewals:
        parts += ["**Probably re-elected.** The term Open States has is over, but Wikidata still lists the same person.",
                  "Wikidata can be slow to drop a governor who left, so these need a quick look too.",
                  *table(result.renewals)]
    return "\n".join([*parts, "This issue is updated when the list changes."]) + "\n" if parts else ""


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--open-states", type=Path, required=True, help="checkout of openstates/people")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--governors", type=Path, default=GOVERNORS_FILE)
    parser.add_argument("--previous", type=Path, help="governors.json from the pull request branch, if any")
    parser.add_argument("--wikidata", type=Path, help="saved query rows, instead of asking Wikidata")
    parser.add_argument("--today", default=datetime.datetime.now(datetime.timezone.utc).date().isoformat())
    args = parser.parse_args(argv)
    if not valid_day(args.today):
        parser.error("--today must be YYYY-MM-DD")

    data = json.loads(args.governors.read_text())
    previous = None
    if args.previous and args.previous.exists():
        try:
            previous = json.loads(args.previous.read_text())
        except ValueError:
            print("::warning::the file on the pull request branch is not valid JSON; ignoring it")

    listed = data["governors"]
    states = read_open_states(args.open_states, [c for c in listed if c not in NOT_IN_OPEN_STATES])
    readable = sum(bool(r.terms) for r in states.values())
    if readable < MIN_STATES:
        print(f"::error::only {readable} states readable in Open States; its layout may have changed")
        return 2

    args.out.mkdir(parents=True, exist_ok=True)
    wikidata = None
    try:
        rows = json.loads(args.wikidata.read_text()) if args.wikidata else fetch_wikidata()
        wikidata = read_wikidata(rows)
        if len(wikidata) < MIN_STATES:
            raise ValueError(f"only {len(wikidata)} states in the reply")
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
        wikidata = None
        print(f"::warning::Wikidata was not usable ({type(error).__name__}); comparing with Open States only")
        (args.out / "incomplete").touch()

    result = compare(listed, states, wikidata, args.today)
    if result.changes:
        proposal = edited(data, previous, result, args.today)
        (args.out / "governors.json").write_text(json.dumps(proposal, indent=2, ensure_ascii=False) + "\n")
        (args.out / "pr-body.md").write_text(pr_body(result))
    if wikidata is not None:
        (args.out / "issue-body.md").write_text(issue_body(result))

    print(f"{args.today}: {len(listed)} entries, {readable} read from Open States; "
          f"{len(result.changes)} to change, {len(result.issues) + len(result.renewals)} to look at")
    for line in result.notes:
        print(line)
    print(pr_body(result) if result.changes else "", issue_body(result), sep="\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
