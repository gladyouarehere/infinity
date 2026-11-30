import csv
from datetime import date, datetime, time, timedelta
from decimal import Decimal, ROUND_HALF_EVEN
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

    def test_ledger_answer_follows_its_rate_rounding_and_refund_rules(self):
        halves = 0
        for variant in range(60):
            work, spec = self.make("fx-ledger", variant)
            rates = {}
            for row in csv.DictReader((work / "data/rates.csv").read_text().splitlines()):
                rates.setdefault(row["currency"], []).append((row["date"], int(row["eur_micros_per_unit"])))
            balances, rejected, payments, refunded = {}, [], {}, {}
            for row in csv.DictReader((work / "data/transactions.csv").read_text().splitlines()):
                amount, ref = int(row["amount_cents"]), row["ref"]
                valid = [rate for rate in rates.get(row["currency"], []) if rate[0] <= row["date"]]
                micros = 1000000 if row["currency"] == "EUR" else max(valid)[1] if valid else None
                pay = payments.get(ref)
                if micros is None or row["type"] == "refund" and not (
                        pay and (pay["account"], pay["currency"]) == (row["account"], row["currency"])
                        and refunded.get(ref, 0) + amount <= pay["amount"]):
                    rejected.append(row["id"])
                    continue
                exact = Decimal(amount * micros) / 1000000
                halves += exact % 1 == Decimal("0.5")
                value = int(exact.quantize(Decimal(1), rounding=ROUND_HALF_EVEN))
                if row["type"] == "payment":
                    payments[row["id"]] = {"account": row["account"], "currency": row["currency"], "amount": amount}
                else:
                    refunded[ref] = refunded.get(ref, 0) + amount
                    value = -value
                balances[row["account"]] = balances.get(row["account"], 0) + value
            self.assertEqual(spec["expected"]["ledger.json"], {"balances_eur_cents": balances, "rejected": rejected})
        self.assertGreater(halves, 10)  # the rounding rule is exercised, not only stated

    def test_build_plan_follows_its_order_finish_and_blocking_rules(self):
        cycles = 0
        for variant in range(60):
            work, spec = self.make("build-order", variant)
            tasks = {task["name"]: task for task in json.loads((work / "data/tasks.json").read_text())}
            state = {}

            def runnable(name):
                if name not in tasks or state.get(name) == "visiting":
                    return False
                if name not in state:
                    state[name] = "visiting"
                    state[name] = all(runnable(dep) for dep in tasks[name]["after"])
                return state[name]

            can = sorted(name for name in tasks if runnable(name))
            order = []
            while len(order) < len(can):
                order.append(next(name for name in can if name not in order
                                  and all(dep in order for dep in tasks[name]["after"])))
            finish = {}
            for name in order:
                finish[name] = tasks[name]["minutes"] + max((finish[dep] for dep in tasks[name]["after"]), default=0)
            blocked = sorted(set(tasks) - set(can))
            cycles += any(all(dep in tasks for dep in tasks[name]["after"]) for name in blocked)
            self.assertEqual(spec["expected"]["plan.json"], {"order": order, "finish_minutes": finish,
                                                            "total_minutes": max(finish.values(), default=0),
                                                            "blocked": blocked})
        self.assertGreater(cycles, 10)

    def test_shift_minutes_follow_the_stated_daylight_saving_rule(self):
        def utc(text):
            local = datetime.strptime(text, "%Y-%m-%d %H:%M")
            switches = []
            for month, hour in ((3, 2), (10, 3)):
                day = date(local.year, month, 31)
                switches.append(datetime.combine(day - timedelta(days=(day.weekday() + 1) % 7), time(hour)))
            return local - timedelta(hours=2 if switches[0] <= local < switches[1] else 1)

        shifted = 0
        for variant in range(60):
            work, spec = self.make("dst-shifts", variant)
            expected = {}
            for row in csv.DictReader((work / "data/shifts.csv").read_text().splitlines()):
                minutes = int((utc(row["end"]) - utc(row["start"])).total_seconds()) // 60
                wall = int((datetime.fromisoformat(row["end"]) - datetime.fromisoformat(row["start"])).total_seconds()) // 60
                shifted += minutes != wall
                year, week, _ = date.fromisoformat(row["start"][:10]).isocalendar()
                totals = expected.setdefault(row["employee"], {})
                totals[f"{year}-W{week:02d}"] = totals.get(f"{year}-W{week:02d}", 0) + minutes
            self.assertEqual(spec["expected"]["hours.json"], expected)
        self.assertGreater(shifted, 20)  # shifts really cross the switches


if __name__ == "__main__":
    unittest.main()
