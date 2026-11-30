"""Task tracks: ordered levels that each add a requirement. Every instance is generated fresh and graded exactly.

A level is a generator `make(work, variant)` that writes small input files into WORK and returns a task spec
({"prompt", "files", "expected"}) for `observe_task`. Prompts name the result, never the method.
"""
from collections import namedtuple
from datetime import date, datetime, timedelta, timezone
import heapq
import json
import random
from zoneinfo import ZoneInfo

if __package__:
    from .measurement import LOG_GOAL, csv_fixture, grading_settings, log_fixture, spec_turn
else:
    from measurement import LOG_GOAL, csv_fixture, grading_settings, log_fixture, spec_turn

TRACK_TIMEOUT = 60  # seconds per trial: levels grow in complexity, not in waiting time
UNCHANGED = " Change nothing else."
Level = namedtuple("Level", "name title make")


def _spec(work, prompt, files, expected):
    for relative, text in files.items():
        (work / relative).parent.mkdir(parents=True, exist_ok=True)
        (work / relative).write_bytes(text.encode("utf-8"))
    return {"prompt": prompt + UNCHANGED, "files": files, "expected": expected}


def log_counts(work, variant):
    text, expected = log_fixture(variant)
    return _spec(work, LOG_GOAL.format(input="logs/app.log", output="stats.json"), {"logs/app.log": text},
                 {"stats.json": expected})


def csv_dirty(work, variant):
    rng = random.Random(variant)
    kinds = ["blank", "bad", "bad"] + ["good"] * rng.randint(10, 20)
    rng.shuffle(kinds)
    lines, totals, rejected = ["region,product,units,price_cents"], {}, []
    for kind in kinds:
        if kind == "blank":
            lines.append(rng.choice(("", "   ")))
            continue
        region = rng.choice(("north", "south", "east", "west"))
        shown = rng.choice((region, region.upper(), region.title(), f" {region}", f"{region.title()}  "))
        units, price = rng.randint(0, 20), rng.randint(50, 2500)
        fields = [str(units) if rng.random() < .7 else f" {units} ", str(price)]
        if kind == "bad":
            fields[rng.randrange(2)] = rng.choice(("", "n/a", "-3", "2.5", "1e2", "seven"))
            rejected.append(len(lines) + 1)
        else:
            total = totals.setdefault(region, {"orders": 0, "units": 0, "revenue_cents": 0})
            total["orders"] += 1
            total["units"] += units
            total["revenue_cents"] += units * price
        lines.append(f"{shown},{rng.choice(('widget', 'gadget'))},{fields[0]},{fields[1]}")
    prompt = ('Read data/sales.csv and write totals.json with two keys. "totals" maps each region to '
              '{"orders": int, "units": int, "revenue_cents": int}; regions are compared and reported after '
              'trimming surrounding whitespace and lowercasing; orders counts accepted rows, units sums units and '
              'revenue_cents sums units * price_cents. "rejected_lines" lists in ascending order the 1-based line '
              'numbers (the header is line 1) of data rows whose units or price_cents is not a whole number of zero '
              'or more written in digits, ignoring surrounding whitespace; such rows are not counted. Lines that are '
              'empty or contain only whitespace are neither counted nor rejected.')
    return _spec(work, prompt, {"data/sales.csv": "\n".join(lines) + "\n"},
                 {"totals.json": {"totals": totals, "rejected_lines": rejected}})


def join_orders(work, variant):
    rng = random.Random(variant)
    customers = [f"C{n:03d}" for n in rng.sample(range(1, 200), rng.randint(5, 9))]
    country = {c: rng.choice(("DE", "FR", "IT", "ES", "PL")) for c in customers}
    names = ("Ada Ruiz", "Bo Kim", "Cy Okafor", "Di Ng", "Ed Weiss", "Flo Berg", "Gus Lund", "Hal Diaz", "Ivy Sato")
    people = [f"{c},{rng.choice(names)},{country[c]}" for c in customers]
    rng.shuffle(people)
    count = rng.randint(14, 28)
    unknown_at = set(rng.sample(range(count), rng.randint(1, 3)))
    orders, revenue, counts, unknown = [], {}, {}, []
    for index, order_id in enumerate(rng.sample(range(1000, 9999), count)):
        amount = rng.randint(100, 50000)
        if index in unknown_at:
            customer = f"C{rng.randint(200, 299):03d}"
            unknown.append(order_id)
        else:
            customer = rng.choice(customers)
            revenue[country[customer]] = revenue.get(country[customer], 0) + amount
            counts[country[customer]] = counts.get(country[customer], 0) + 1
        orders.append(f"{order_id},{customer},{amount}")
    prompt = ('Read data/customers.csv (customer_id,name,country) and data/orders.csv (order_id,customer_id,'
              'amount_cents) and write report.json with "revenue_cents_by_country" (the sum of amount_cents per '
              'country of the ordering customer), "orders_by_country" (the number of orders per country) and '
              '"unknown_customer_orders" (the ascending list of integer order_ids whose customer_id is not in '
              'customers.csv; these orders are not counted by country). Include only countries with at least one '
              'counted order.')
    return _spec(work, prompt, {"data/customers.csv": "\n".join(["customer_id,name,country", *people]) + "\n",
                                "data/orders.csv": "\n".join(["order_id,customer_id,amount_cents", *orders]) + "\n"},
                 {"report.json": {"revenue_cents_by_country": revenue, "orders_by_country": counts,
                                  "unknown_customer_orders": sorted(unknown)}})


def nested_orders(work, variant):
    rng = random.Random(variant)
    orders, revenue, units = [], {}, {}
    for order_id in range(1, rng.randint(8, 16) + 1):
        status = "paid" if order_id == 1 else rng.choice(("paid", "paid", "paid", "refunded", "pending"))
        tier = rng.choice(("gold", "silver", "basic"))
        items = []
        for _ in range(rng.randint(1, 4)):
            item = {"sku": rng.choice(("A-100", "B-220", "C-310", "D-404", "E-555")),
                    "qty": rng.randint(1, 9), "unit_cents": rng.randint(99, 9999)}
            if rng.random() < .5:
                item["discount_pct"] = rng.choice((5, 10, 15, 25, 33))
            items.append(item)
            if status == "paid":
                gross = item["qty"] * item["unit_cents"]
                revenue[tier] = revenue.get(tier, 0) + gross - gross * item.get("discount_pct", 0) // 100
                units[item["sku"]] = units.get(item["sku"], 0) + item["qty"]
        orders.append({"id": order_id, "status": status,
                       "customer": {"id": f"U{rng.randint(1, 50):02d}", "tier": tier}, "items": items})
    prompt = ('Read data/orders.json, a list of orders. Each has a status, a customer with a tier, and items with '
              'sku, qty, unit_cents and an optional discount_pct. Considering only orders with status "paid", write '
              'summary.json with "paid_revenue_cents_by_tier" (per customer tier, the sum of item totals) and '
              '"paid_units_by_sku" (per sku, the sum of qty). An item total is qty * unit_cents minus its discount, '
              'where the discount is qty * unit_cents * discount_pct / 100 rounded down to a whole cent; a missing '
              'discount_pct means no discount. Include only tiers and skus that occur in a paid order.')
    return _spec(work, prompt, {"data/orders.json": json.dumps(orders, indent=2) + "\n"},
                 {"summary.json": {"paid_revenue_cents_by_tier": revenue, "paid_units_by_sku": units}})


def sessions(work, variant):
    rng = random.Random(variant)
    start = datetime(2026, 11, 19, 8, 0, tzinfo=timezone.utc)
    events, expected = [], {}
    for user in rng.sample(("ana", "ben", "chen", "dara", "eli", "fay"), rng.randint(3, 5)):
        moment, times = start + timedelta(seconds=rng.randint(0, 3600)), []
        for _ in range(rng.randint(3, 9)):
            times.append(moment)
            moment += timedelta(seconds=rng.choice((rng.randint(10, 1500), 1800, rng.randint(1801, 7200))))
        groups = [[times[0]]]
        for previous, current in zip(times, times[1:]):
            if (current - previous).total_seconds() > 1800:
                groups.append([current])
            else:
                groups[-1].append(current)
        expected[user] = {"events": len(times), "sessions": len(groups),
                          "longest_seconds": max(int((g[-1] - g[0]).total_seconds()) for g in groups)}
        events += [{"user": user, "ts": t.strftime("%Y-%m-%dT%H:%M:%SZ"), "type": rng.choice(("view", "click", "buy"))}
                   for t in times]
    rng.shuffle(events)
    prompt = ('Read data/events.jsonl: one JSON event per line with user, ts (UTC, ISO 8601) and type, in no '
              'particular order. For each user, order the events by time; a new session starts whenever the gap '
              "since the user's previous event is more than 30 minutes (a gap of exactly 30 minutes stays in the "
              'same session). Write sessions.json mapping each user to {"events": int, "sessions": int, '
              '"longest_seconds": int}, where longest_seconds is the largest time between the first and last event '
              'of one session.')
    return _spec(work, prompt, {"data/events.jsonl": "".join(json.dumps(e) + "\n" for e in events)},
                 {"sessions.json": expected})


def validate_users(work, variant):
    rng = random.Random(variant)
    allowed = sorted(rng.sample(("DE", "FR", "IT", "ES", "PL", "NL", "AT", "CH"), 5))
    others = [c for c in ("DE", "FR", "IT", "ES", "PL", "NL", "AT", "CH") if c not in allowed]
    rows, valid, errors = ["id,email,age,country"], [], {}
    for user in rng.sample(range(100, 999), rng.randint(12, 22)):
        broken = set(rng.sample(("email", "age", "country"), rng.choice((0, 0, 0, 1, 1, 2))))
        email = (rng.choice(("noat.example.org", "a@@b.org", "@x.org", "user@nodot", "user@.org", "user@org."))
                 if "email" in broken else f"user{user}@{rng.choice(('mail.example', 'a.b.org', 'x.io'))}")
        age = rng.choice(("12", "121", "abc", "", "-5", "30.5")) if "age" in broken else str(rng.randint(13, 120))
        code = (rng.choice((*others, rng.choice(allowed).lower(), "")) if "country" in broken
                else rng.choice(allowed))
        rows.append(f"{user},{email},{age},{code}")
        if broken:
            errors[str(user)] = sorted(broken)
        else:
            valid.append(user)
    prompt = ('Read data/users.csv (id,email,age,country) and data/countries.txt (one allowed country code per line) '
              'and write validation.json with "valid_ids", the ascending list of integer ids of rows that break no '
              'rule, and "errors", mapping each other row\'s id (as a string) to the alphabetically sorted list of '
              'the rules it breaks. Rules: "email": exactly one @, at least one character before it, and after it a '
              'domain containing a dot that is neither its first nor its last character; "age": a whole number from '
              '13 to 120 written in digits; "country": exactly one of the allowed codes.')
    return _spec(work, prompt, {"data/users.csv": "\n".join(rows) + "\n", "data/countries.txt": "\n".join(allowed) + "\n"},
                 {"validation.json": {"valid_ids": sorted(valid), "errors": errors}})


def merge_contacts(work, variant):
    rng = random.Random(variant)
    files = {"data/crm.csv": ["email,name,phone,city"], "data/signup.csv": ["email,name,phone,city"]}
    merged = {}
    for person in rng.sample(("ada", "bo", "cy", "di", "ed", "flo", "gus", "hal", "ivy", "jo"), rng.randint(6, 9)):
        email = f"{person}@example.org"
        record = merged[email] = {"email": email, "name": "", "phone": "", "city": ""}
        sources = rng.choice((("crm",), ("signup",), ("crm", "signup"), ("crm", "crm", "signup"), ("crm", "signup")))
        for source in sources:
            shown = rng.choice((email, email.upper(), f"  {email} ", person.title() + "@Example.org"))
            values = {"name": f"{person.title()} {rng.choice(('Ng', 'Ruiz', 'Kim', 'Okafor'))}",
                      "phone": f"+49 30 {rng.randint(1000000, 9999999)}",
                      "city": rng.choice(("Berlin", "Köln", "Graz", "Basel"))}
            fields = []
            for field in ("name", "phone", "city"):
                value = "" if rng.random() < .3 else values[field]
                if value:
                    record[field] = value
                fields.append(rng.choice((value, f" {value} ")) if value else rng.choice(("", "  ")))
            files[f"data/{source}.csv"].append(",".join([shown, *fields]))
    prompt = ('Read data/crm.csv and data/signup.csv (both email,name,phone,city) and write contacts.json with '
              '"contacts": one object per person with the keys email, name, phone and city, sorted by email. People '
              'are identified by email after trimming whitespace and lowercasing, and the output uses that '
              'normalized email. Go through crm.csv and then signup.csv, each from top to bottom; every non-empty '
              'field value (after trimming) replaces the value collected so far for that person. Fields never given '
              'a value are empty strings.')
    return _spec(work, prompt, {name: "\n".join(lines) + "\n" for name, lines in files.items()},
                 {"contacts.json": {"contacts": [merged[email] for email in sorted(merged)]}})


def _half_even(numerator, denominator):
    quotient, remainder = divmod(numerator, denominator)
    return quotient + (2 * remainder > denominator or 2 * remainder == denominator and quotient % 2)


def fx_ledger(work, variant):
    rng = random.Random(variant)
    start = date(2026, 3, 1)
    # Rates are multiples of 5000 micro-euros, so crafted amounts can land exactly on half a cent.
    base = {"USD": 915000, "GBP": 1165000, "CHF": 1035000}
    rates, rate_rows = {}, []
    for currency, value in base.items():
        day = start + timedelta(days=rng.randint(0, 4))
        for _ in range(rng.randint(3, 5)):
            micros = value + 10000 * rng.randint(-6, 6)
            rates.setdefault(currency, []).append((day, micros))
            rate_rows.append(f"{day.isoformat()},{currency},{micros}")
            day += timedelta(days=rng.randint(2, 6))
    rng.shuffle(rate_rows)

    def rate(currency, day):
        valid = [micros for since, micros in rates[currency] if since <= day]
        return valid[-1] if valid else None

    accounts = ("acme", "birch", "cobalt", "delta")
    rows, balances, rejected, payments, refunded = [], {}, [], {}, {}
    day = start - timedelta(days=2)
    for number in range(1, rng.randint(16, 26) + 1):
        tid, day = f"T{number:03d}", day + timedelta(days=rng.choice((0, 0, 1, 1, 2)))
        account = rng.choice(accounts)
        earlier = [(pid, pay) for pid, pay in payments.items()]
        if earlier and rng.random() < .35:
            kind = "refund"
            pid, pay = rng.choice(earlier)
            choice = rng.random()
            if choice < .6:
                account, currency, ref = pay["account"], pay["currency"], pid
            elif choice < .8:
                account, currency, ref = rng.choice([a for a in accounts if a != pay["account"]]), pay["currency"], pid
            else:
                currency, ref = pay["currency"], f"T{rng.randint(number + 1, number + 9):03d}"
            left = pay["amount"] - refunded.get(ref, 0)
            amount = rng.choice((max(1, left), left + rng.randint(1, 900), rng.randint(1, max(1, left))))
        else:
            kind, ref = "payment", ""
            currency = rng.choice(("EUR", "USD", "GBP", "CHF"))
            amount = rng.randint(500, 250000)
        micros = 1000000 if currency == "EUR" else rate(currency, day)
        factor = micros // 5000 if micros else 0
        if micros != 1000000 and factor % 2 and factor % 5 and rng.random() < .25:  # coprime to 200: a half is reachable
            amount = (100 * pow(factor, -1, 200)) % 200 + 200 * rng.randint(3, 900)
        rows.append(f"{tid},{day.isoformat()},{account},{kind},{currency},{amount},{ref}")
        pay = payments.get(ref) if kind == "refund" else None
        valid = micros is not None and (kind == "payment" or (
            pay is not None and pay["account"] == account and pay["currency"] == currency
            and refunded.get(ref, 0) + amount <= pay["amount"]))
        if not valid:
            rejected.append(tid)
            continue
        value = _half_even(amount * micros, 1000000)
        if kind == "payment":
            payments[tid] = {"account": account, "currency": currency, "amount": amount}
        else:
            refunded[ref] = refunded.get(ref, 0) + amount
            value = -value
        balances[account] = balances.get(account, 0) + value
    prompt = ('Read data/rates.csv (date, currency, eur_micros_per_unit: the millionths of a euro that one unit of '
              'the currency is worth from that date on; rows in no particular order) and data/transactions.csv (id, '
              'date, account, type, currency, amount_cents, ref) and write ledger.json. Process transactions in file '
              'order. A transaction in EUR needs no rate; any other currency uses its rate row with the latest date on '
              'or before the transaction date, and a transaction without such a row is rejected. A transaction\'s '
              'value in euro cents is amount_cents * eur_micros_per_unit / 1000000 rounded to the nearest whole cent, '
              'with exact halves rounded to the even cent. A payment adds its value to its account. A refund names in '
              'ref an earlier accepted payment of the same account and currency; it is rejected if there is no such '
              'payment or if its amount_cents together with that payment\'s already accepted refunds would exceed the '
              'payment\'s amount_cents. An accepted refund subtracts its own value, at the rate of its own date, from '
              'its account. ledger.json has "balances_eur_cents", mapping every account with at least one accepted '
              'transaction to its integer balance, and "rejected", the ids of rejected transactions in file order.')
    return _spec(work, prompt, {
        "data/rates.csv": "\n".join(["date,currency,eur_micros_per_unit", *rate_rows]) + "\n",
        "data/transactions.csv": "\n".join(["id,date,account,type,currency,amount_cents,ref", *rows]) + "\n",
    }, {"ledger.json": {"balances_eur_cents": balances, "rejected": rejected}})


def build_order(work, variant):
    rng = random.Random(variant)
    names = rng.sample(("api", "auth", "build", "cache", "cli", "core", "db", "docs", "lint", "log", "net", "pkg",
                        "sdk", "test", "ui", "web"), rng.randint(9, 13))
    after = {name: rng.sample(names[:index], min(index, rng.choice((0, 1, 1, 2, 3)))) for index, name in enumerate(names)}
    loop = rng.sample(names[len(names) // 2:], rng.choice((0, 2, 3)))
    for index, name in enumerate(loop):  # each waits on the next one, closing a cycle
        after[name].append(loop[(index + 1) % len(loop)])
    if rng.random() < .5:
        after[rng.choice(names)].append("ghost")
    minutes = {name: rng.randint(1, 30) for name in names}
    tasks = [{"name": name, "minutes": minutes[name], "after": sorted(set(after[name]))} for name in names]
    rng.shuffle(tasks)

    waiting = {task["name"]: set(task["after"]) for task in tasks}
    ready = [name for name, needs in waiting.items() if not needs]
    heapq.heapify(ready)
    order, finish = [], {}
    while ready:
        name = heapq.heappop(ready)
        order.append(name)
        finish[name] = minutes[name] + max((finish[dep] for dep in after[name]), default=0)
        for other, needs in waiting.items():
            if name in needs:
                needs.discard(name)
                if not needs:
                    heapq.heappush(ready, other)
    prompt = ('Read data/tasks.json, a list of tasks with name, minutes and after (the names of tasks that must '
              'finish before it starts). Any number of tasks can run at once. A task that names a missing task, lies '
              'on a dependency cycle, or waits on such a task can never run. Write plan.json with "order", every task '
              'that can run, in the sequence obtained by repeatedly taking the alphabetically smallest task whose '
              'after tasks have all been taken; "finish_minutes", mapping each of these tasks to its earliest finish '
              'time when everything starts at minute 0 and each task starts as soon as its after tasks finish; '
              '"total_minutes", the latest of those finish times or 0 if none; and "blocked", the alphabetically '
              'sorted names of the tasks that can never run.')
    return _spec(work, prompt, {"data/tasks.json": json.dumps(tasks, indent=2) + "\n"},
                 {"plan.json": {"order": order, "finish_minutes": finish, "total_minutes": max(finish.values(), default=0),
                                "blocked": sorted(set(names) - set(order))}})


def dst_shifts(work, variant):
    rng = random.Random(variant)
    berlin = ZoneInfo("Europe/Berlin")
    switch = rng.choice((date(2026, 3, 29), date(2026, 10, 25)))

    def local(day, minute):
        moment = datetime(day.year, day.month, day.day, tzinfo=berlin) + timedelta(minutes=minute)
        return moment.replace(tzinfo=None)

    def inside_switch(moment):
        return moment.date() == switch and moment.hour == 2

    rows, expected = [], {}
    for person in rng.sample(("ana", "ben", "chen", "dara", "eli", "fay"), rng.randint(3, 5)):
        for _ in range(rng.randint(3, 6)):
            if rng.random() < .4:  # overnight across the switch
                begin = local(switch - timedelta(days=1), rng.randrange(19 * 60, 23 * 60 + 31, 15))
            else:
                begin = local(switch + timedelta(days=rng.randint(-6, 6)), rng.randrange(5 * 60, 20 * 60, 15))
            end = begin + timedelta(minutes=rng.randrange(4 * 60, 12 * 60 + 1, 15))
            if inside_switch(begin) or inside_switch(end):
                continue
            elapsed = (end.replace(tzinfo=berlin).astimezone(timezone.utc)
                       - begin.replace(tzinfo=berlin).astimezone(timezone.utc))
            year, week, _ = begin.date().isocalendar()
            totals = expected.setdefault(person, {})
            totals[f"{year}-W{week:02d}"] = totals.get(f"{year}-W{week:02d}", 0) + int(elapsed.total_seconds()) // 60
            rows.append(f"{person},{begin:%Y-%m-%d %H:%M},{end:%Y-%m-%d %H:%M}")
    rng.shuffle(rows)
    prompt = ('Read data/shifts.csv (employee, start, end). Times are wall-clock times in Berlin written '
              '"YYYY-MM-DD HH:MM": UTC+1, except UTC+2 from 02:00 local time on the last Sunday of March until 03:00 '
              'local time on the last Sunday of October (clocks jump from 02:00 to 03:00 in March and from 03:00 back '
              'to 02:00 in October). No start or end falls inside a switched hour. Write hours.json mapping each '
              'employee to an object that maps the ISO week of a shift\'s start date, written like "2026-W09", to the '
              'total minutes that actually elapsed during that employee\'s shifts starting in that week.')
    return _spec(work, prompt, {"data/shifts.csv": "\n".join(["employee,start,end", *rows]) + "\n"},
                 {"hours.json": expected})


TRACKS = {
    "data": (
        Level("log-counts", "count log levels and error users", log_counts),
        Level("csv-totals", "aggregate a quoted CSV with any column order", csv_fixture),
        Level("csv-dirty", "aggregate a CSV with dirty rows and report rejected lines", csv_dirty),
        Level("join-orders", "join two CSV files and report unmatched rows", join_orders),
        Level("nested-orders", "aggregate nested JSON with discounts", nested_orders),
        Level("sessions", "split unordered JSON Lines events into time sessions", sessions),
        Level("validate-users", "validate records against stated rules", validate_users),
        Level("merge-contacts", "merge two sources with normalized keys and override rules", merge_contacts),
        Level("fx-ledger", "convert a multi-currency ledger with dated rates, refunds and half-even rounding", fx_ledger),
        Level("build-order", "order dependent tasks, find blocked ones and compute finish times", build_order),
        Level("dst-shifts", "total worked minutes per ISO week across daylight-saving switches", dst_shifts),
    ),
}


def track_spec(track, trials, *, backend="openrouter"):
    """Canonical settings for comparable track scores. Progress through the levels is lineage state, not part of it."""
    if track not in TRACKS or trials < 1:
        raise ValueError(f"Invalid track settings: track={track!r}, trials={trials}")
    return {"protocol": "track-v2", "track": track, "levels": [level.name for level in TRACKS[track]],
            "trials": trials, "timeout": TRACK_TIMEOUT, **grading_settings(backend)}


def track_stages(track):
    """Map each level name to a fixture stage for `compare_genomes`."""
    return {level.name: lambda work, variant, level=level: spec_turn(level.name, level.make(work, variant))
            for level in TRACKS[track]}
