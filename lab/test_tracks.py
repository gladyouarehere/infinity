import csv
from datetime import datetime
import json
from pathlib import Path
import re
import tempfile
import unittest

from tracks import TRACKS, track_spec, track_stages


def level(name):
    return next(level for level in TRACKS["data"] if level.name == name)


class TrackTests(unittest.TestCase):
    def make(self, name, variant):
        work = Path(self.enterContext(tempfile.TemporaryDirectory()))
        return work, level(name).make(work, variant)

    def test_every_level_is_reproducible_fresh_and_writes_the_inputs_it_declares(self):
        for item in TRACKS["data"]:
            with self.subTest(level=item.name):
                specs = []
                for variant in (1, 1, 2):
                    work, spec = self.make(item.name, variant)
                    for relative, text in spec["files"].items():
                        self.assertEqual((work / relative).read_bytes(), text.encode("utf-8"))
                    json.dumps(spec["expected"])
                    self.assertTrue(spec["prompt"].endswith("Change nothing else."))
                    specs.append(spec)
                self.assertEqual(specs[0], specs[1])
                self.assertNotEqual(specs[0]["files"], specs[2]["files"])
        turn, expected = track_stages("data")["sessions"](Path(self.enterContext(tempfile.TemporaryDirectory())), 3)
        self.assertEqual((turn[2], expected["__task__"]), ("sessions.json", "sessions"))

    def test_subscription_track_spec_has_distinct_provider_and_efficiency_units(self):
        legacy = track_spec("data", 2)
        spec = track_spec("data", 2, backend="codex")
        self.assertEqual((spec["provider"], spec["model"], spec["reasoning"], spec["efficiency_metric"]),
                         ("codex", "gpt-6.1-terra", "low", "total_tokens"))
        self.assertEqual((spec["levels"], spec["trials"], spec["timeout"]),
                         (legacy["levels"], legacy["trials"], legacy["timeout"]))
        self.assertNotIn("pin", spec)
        self.assertNotIn("max_usd", spec)
        self.assertIn("max_usd", legacy)

    def test_dirty_csv_answer_follows_its_prompt(self):
        digits = re.compile(r"[0-9]+")
        for variant in range(40):
            work, spec = self.make("csv-dirty", variant)
            totals, rejected = {}, []
            for number, line in enumerate((work / "data/sales.csv").read_text().split("\n")[1:-1], start=2):
                if not line.strip():
                    continue
                region, _, units, price = (field.strip() for field in line.split(","))
                if not (digits.fullmatch(units) and digits.fullmatch(price)):
                    rejected.append(number)
                    continue
                total = totals.setdefault(region.lower(), {"orders": 0, "units": 0, "revenue_cents": 0})
                total["orders"] += 1
                total["units"] += int(units)
                total["revenue_cents"] += int(units) * int(price)
            self.assertTrue(rejected)
            self.assertEqual(spec["expected"]["totals.json"], {"totals": totals, "rejected_lines": rejected})

    def test_sessions_split_only_on_gaps_longer_than_thirty_minutes(self):
        for variant in range(40):
            work, spec = self.make("sessions", variant)
            times = {}
            for line in (work / "data/events.jsonl").read_text().splitlines():
                event = json.loads(line)
                times.setdefault(event["user"], []).append(datetime.fromisoformat(event["ts"].replace("Z", "+00:00")))
            expected = {}
            for user, moments in times.items():
                moments.sort()
                groups = [[moments[0]]]
                for previous, current in zip(moments, moments[1:]):
                    (groups.append([current]) if (current - previous).total_seconds() > 1800
                     else groups[-1].append(current))
                expected[user] = {"events": len(moments), "sessions": len(groups),
                                  "longest_seconds": max(int((g[-1] - g[0]).total_seconds()) for g in groups)}
            self.assertEqual(spec["expected"]["sessions.json"], expected)

    def test_validation_answer_follows_its_rules(self):
        def email_ok(email):
            local, at, domain = email.partition("@")
            return (email.count("@") == 1 and local and
                    any(char == "." and 0 < index < len(domain) - 1 for index, char in enumerate(domain)))

        for variant in range(40):
            work, spec = self.make("validate-users", variant)
            allowed = set((work / "data/countries.txt").read_text().split())
            valid, errors = [], {}
            for row in csv.DictReader((work / "data/users.csv").read_text().splitlines()):
                broken = sorted(rule for rule, ok in (
                    ("email", email_ok(row["email"])),
                    ("age", re.fullmatch(r"[0-9]+", row["age"]) and 13 <= int(row["age"]) <= 120),
                    ("country", row["country"] in allowed)) if not ok)
                if broken:
                    errors[row["id"]] = broken
                else:
                    valid.append(int(row["id"]))
            self.assertEqual(spec["expected"]["validation.json"], {"valid_ids": sorted(valid), "errors": errors})

    def test_contact_merge_answer_follows_its_override_rule(self):
        for variant in range(40):
            work, spec = self.make("merge-contacts", variant)
            merged = {}
            for name in ("crm", "signup"):
                for row in csv.DictReader((work / f"data/{name}.csv").read_text().splitlines()):
                    email = row["email"].strip().lower()
                    record = merged.setdefault(email, {"email": email, "name": "", "phone": "", "city": ""})
                    for field in ("name", "phone", "city"):
                        if row[field].strip():
                            record[field] = row[field].strip()
            self.assertEqual(spec["expected"]["contacts.json"], {"contacts": [merged[e] for e in sorted(merged)]})


if __name__ == "__main__":
    unittest.main()
