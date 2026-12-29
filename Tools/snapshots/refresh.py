#!/usr/bin/env python3
"""Refresh the legislator and executive files bundled with the app.

Writes the files as published, records when they were fetched in snapshots.json (the app uses
that to tell whether a cached download is older than the bundle), and lists senators in
StatesData.swift, the last fallback, that no longer match.
"""
import datetime
import json
import re
import urllib.request
from pathlib import Path

APP = Path(__file__).resolve().parents[2] / "CitizenshipTest"
BASE = "https://unitedstates.github.io/congress-legislators/"


def fetch(name: str) -> tuple[bytes, list]:
    with urllib.request.urlopen(BASE + name, timeout=60) as response:
        data = response.read()
    return data, json.loads(data)


def main() -> None:
    now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    legislators, records = fetch("legislators-current.json")
    executive, people = fetch("executive.json")
    if len(records) < 500 or len(people) < 40:
        raise SystemExit("download looks incomplete; nothing written")

    resources = APP / "Resources"
    (resources / "legislators-current.json").write_bytes(legislators)
    (resources / "executive.json").write_bytes(executive)
    (resources / "snapshots.json").write_text(json.dumps({"fetched": now}, indent=2) + "\n")
    print(f"refreshed: {len(records)} legislators, {len(people)} executives")

    senators: dict[str, set[str]] = {}
    for record in records:
        term, name = record["terms"][-1], record["name"]
        if term["type"] == "sen":
            full = name.get("official_full") or f"{name['first']} {name['last']}"
            senators.setdefault(term["state"], set()).add(full)
    source = (APP / "Data" / "StatesData.swift").read_text()
    for code, listed in re.findall(r'id: "(\w\w)".*?senators: \[(.*?)\]', source):
        if code in senators and set(re.findall(r'"(.*?)"', listed)) != senators[code]:
            print(f"update StatesData.swift: {code} senators are now {sorted(senators[code])}")


if __name__ == "__main__":
    main()
