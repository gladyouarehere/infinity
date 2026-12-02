"""Task tracks: ordered levels that each add a requirement. Every instance is generated fresh and graded exactly.

A level is a generator `make(work, variant)` that writes small input files into WORK and returns a task spec
({"prompt", "files", "expected"}) for `observe_task`. Prompts name the result, never the method.
"""
from collections import namedtuple
from datetime import date, datetime, timedelta, timezone
from fractions import Fraction
from functools import partial
import heapq
import json
from pathlib import PurePosixPath
import random
from zoneinfo import ZoneInfo

if __package__:
    from .measurement import LOG_GOAL, csv_fixture, grading_settings, log_fixture, spec_turn, stage_fixture, stage_spec
else:
    from measurement import LOG_GOAL, csv_fixture, grading_settings, log_fixture, spec_turn, stage_fixture, stage_spec

TRACK_TIMEOUT = 60  # seconds per trial: levels grow in complexity, not in waiting time
# Hidden tasks of other kinds than any track: an answer, a config edit, a bug fix and a bug hunt in a small repo.
# No organism sees them; a body promoted with them must beat the champion there, paired on the same inputs.
HOLDOUT_TASKS = ("sum-amounts", "set-port", "slug-fix", "ledger-cents")
HOLDOUT_TIMEOUT = 120
UNCHANGED = " Change nothing else."
Level = namedtuple("Level", "name title make")


def _spec(work, prompt, files, expected):
    return stage_spec(work, {"prompt": prompt + UNCHANGED, "files": files, "expected": expected})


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


class _Rejected(Exception):
    """An expression line that the task's rules reject, with the error kind as its message."""


class _TooBig(Exception):
    """A generated expression whose values would leave the small range the generator keeps to."""


_FUNCTION_NAMES = ("f", "g", "sq", "mix", "h", "avg")


def _expression_tokens(rng, known, names, depth, functions=None):
    """Tokens of one expression from the grammar the prompt states; unary minus never follows ^. With FUNCTIONS
    (name to parameter count), some atoms are calls, a few of them to undefined names or with a wrong count."""
    def atom(level):
        roll = rng.random()
        if functions and level > 0 and roll < .18:
            name = rng.choice(sorted(functions)) if rng.random() < .9 else rng.choice(_FUNCTION_NAMES)
            count = functions.get(name, rng.randint(0, 2))
            count = max(0, count + rng.choice((-1, 1))) if rng.random() < .1 else count
            arguments = [expr(level - 1) for _ in range(count)]
            return [name, "(", *[token for index, argument in enumerate(arguments)
                                 for token in ([","] if index else []) + argument], ")"]
        if level > 0 and roll < .35:
            return ["(", *expr(level - 1), ")"]
        if roll < .7 or not known:
            return [str(rng.choice((0, 1, 2, 2, 3, 3, 4, 5, 7, 9, 10, 12)))]
        return [rng.choice(sorted(known) if rng.random() < .93 else names)]

    def power(level):
        tokens = atom(level)
        return tokens + ["^", *power(level - 1)] if rng.random() < .15 else tokens

    def unary(level):
        return ["-", *power(level)] if rng.random() < .2 else power(level)

    def term(level):
        tokens = unary(level)
        for _ in range(rng.choice((0, 0, 1, 1, 2))):
            tokens += [rng.choice("*/%"), *unary(level)]
        return tokens

    def expr(level):
        tokens = term(level)
        for _ in range(rng.choice((0, 1, 1, 2))):
            tokens += [rng.choice("+-"), *term(level)]
        return tokens
    return expr(depth)


def _evaluate(tokens, values, functions=None, lenient=False):
    """Parse TOKENS by the stated precedence and evaluate left operands first. Raises _Rejected with the error kind;
    LENIENT evaluates past every error instead, so the generator can keep all intermediate values small."""
    position = 0

    def fail(kind, value):
        if not lenient:
            raise _Rejected(kind)
        return value

    def peek():
        return tokens[position] if position < len(tokens) else None

    def take():
        nonlocal position
        position += 1
        return tokens[position - 1]

    def check(value):
        if abs(value) > 10 ** 12:
            raise _TooBig
        return value

    def atom():
        token = take()
        if token == "(":
            value = expr()
            take()
            return value
        if token.isdigit():
            return int(token)
        if peek() != "(":
            return values[token] if token in values else fail("unknown name", 1)
        take()
        depth, count = 0, 0 if peek() == ")" else 1
        for later in tokens[position:]:
            depth += (later == "(") - (later == ")")
            if depth < 0:
                break
            count += later == "," and depth == 0
        parameters, body = (functions or {}).get(token, ((), None))
        problem = "unknown function" if body is None else "wrong argument count" if count != len(parameters) else None
        if problem:
            fail(problem, 1)
        arguments = [] if peek() == ")" else [expr()]
        while peek() == ",":
            take()
            arguments.append(expr())
        take()
        return 1 if problem else check(_evaluate(body, {**values, **dict(zip(parameters, arguments))}, None, lenient))

    def power():
        base = atom()
        if peek() != "^":
            return base
        take()
        exponent = power()
        if exponent < 0:
            return fail("negative exponent", 0)
        if exponent > 40:
            raise _TooBig
        return check(base ** exponent)

    def unary():
        if peek() == "-":
            take()
            return -power()
        return power()

    def term():
        value = unary()
        while peek() in ("*", "/", "%"):
            operator, right = take(), unary()
            if operator == "*":
                value = check(value * right)
                continue
            if right == 0:
                value = fail("division by zero", 0)
                continue
            quotient = abs(value) // abs(right) * (1 if (value < 0) == (right < 0) else -1)
            value = quotient if operator == "/" else value - right * quotient
        return value

    def expr():
        value = term()
        while peek() in ("+", "-"):
            value = check(value + term() if take() == "+" else value - term())
        return value
    return expr()


def expressions(work, variant):
    rng = random.Random(variant)
    names = rng.sample(("a", "b", "c", "n", "x", "y", "z", "total", "rate_2", "q1"), 7)
    lines, values, functions, errors, count = [], {}, {}, [], rng.randint(16, 22)

    def spaced(tokens):
        return "".join((rng.choice(("", " ", " ", "  ")) + token) for token in tokens).strip()

    while len(lines) < count:
        if rng.random() < .1:
            lines.append(rng.choice(("", "   ", "# " + rng.choice(("totals", "next step", "x = 1/0")))))
            continue
        if rng.random() < .2:
            name = rng.choice(_FUNCTION_NAMES[:4])
            parameters = rng.sample(("p", "q", "x", "n", "a"), rng.choice((0, 1, 1, 2, 2, 3)))
            body = _expression_tokens(rng, set(parameters) | set(values), [*parameters, *names], 1)
            functions[name] = (parameters, body)
            lines.append(f"fn {name}({', '.join(parameters)}){rng.choice(('=', ' = '))}{spaced(body)}")
            continue
        target = rng.choice(names)
        for _ in range(50):
            tokens = _expression_tokens(rng, values, names, rng.choice((1, 2)),
                                        {name: len(parameters) for name, (parameters, _) in functions.items()})
            try:
                _evaluate(tokens, values, functions, lenient=True)
                result = _evaluate(tokens, values, functions)
            except _TooBig:
                continue
            except _Rejected as error:
                result = error
            break
        else:
            continue
        lines.append(f"{rng.choice(('', ' '))}{target}{rng.choice(('=', ' = ', ' ='))}{spaced(tokens)}")
        if isinstance(result, _Rejected):
            errors.append({"line": len(lines), "error": str(result)})
        else:
            values[target] = result
    prompt = ('Read data/program.txt and write results.json. Every line that is not empty, not only whitespace and '
              'whose first non-space character is not # is either an assignment "name = expression" or a function '
              'definition "fn name(parameter, ...) = expression" with zero or more distinct parameter names. Names '
              'consist of lowercase letters, digits and underscores and start with a letter; numbers are '
              'non-negative integers written in digits; spaces may appear between any tokens. Expressions contain '
              'numbers, names, calls "name(expression, ...)", parentheses and these operators, from loosest to '
              'tightest binding: binary + and - (left-associative); *, / and % (left-associative); unary - (only at '
              'the start of an expression, after an opening parenthesis or comma, or after a binary operator other '
              'than ^); ^ for powers (right-associative). So -2^2 is -4, 2^3^2 is 512, 7-2-1 is 4, and 0^0 is 1. / '
              'divides integers and truncates toward zero; % is the matching remainder, so that (a / b) * b + a % b '
              'equals a: -7 / 2 is -3 and -7 % 2 is -1. Execute the lines from top to bottom. An assignment gives '
              'the name a new value. A definition defines or replaces the function of that name; it evaluates '
              'nothing and never fails. Function names are separate from variable names, and function expressions '
              'contain no calls. Evaluating left operands before right operands, an assignment fails at the first '
              'variable that has no value yet ("unknown name"), the first / or % by zero ("division by zero"), the '
              'first ^ with a negative exponent ("negative exponent"), or the first call of a function not defined '
              'on an earlier line ("unknown function") or with a number of arguments other than its number of '
              'parameters ("wrong argument count"). A call checks those two conditions before evaluating its '
              'arguments from left to right; its value is the function\'s expression with each parameter standing '
              'for its argument and every other name for that variable\'s value at the time of the call. A failed '
              'assignment assigns nothing. results.json has "variables", mapping each variable that holds a value at '
              'the end to that value, and "errors", the list of {"line": int, "error": kind} of failed assignments in '
              'file order, where line is the 1-based line number in the file.')
    return _spec(work, prompt, {"data/program.txt": "\n".join(lines) + "\n"},
                 {"results.json": {"variables": values, "errors": errors}})


def rate_limit(work, variant):
    rng = random.Random(variant)
    plans = {"free": {"capacity": rng.randint(2, 4), "refill_per_minute": rng.choice((3, 6, 7, 9))},
             "pro": {"capacity": rng.randint(5, 9), "refill_per_minute": rng.choice((12, 18, 25, 40))},
             "team": {"capacity": rng.randint(3, 12), "refill_per_minute": rng.choice((11, 20, 30))}}
    people = rng.sample(("ana", "ben", "chen", "dara", "eli", "fay", "gus"), rng.randint(4, 6))
    requests, changes = [], {}
    for person in people:
        moment, times = rng.randint(0, 5000), []
        for _ in range(rng.randint(5, 10)):
            times.append(moment)
            moment += rng.choice((0, rng.randint(200, 20000), rng.randint(200, 20000), rng.randint(60000, 400000)))
        requests += [[when, person, rng.choice((1, 1, 1, 2, 2, 3))] for when in times]
        if person != people[-1]:  # the last person has no plan at all
            first = rng.choice((times[0], max(0, times[0] - rng.randint(1, 3000)), times[1]))
            later = rng.sample(range(times[0] + 1, times[-1] + 2), min(rng.choice((1, 1, 2, 2)), times[-1] - times[0]))
            later += [rng.choice(times[1:])] if rng.random() < .4 else []  # takes effect at a request's moment
            starts = sorted({first, *later})
            changes[person] = [(start, rng.choice(sorted(plans))) for start in starts]
    for request in rng.sample(requests, len(requests) // 6):  # ties across users: file order decides
        request[0] = rng.choice(requests)[0]
    shared = {"capacity": rng.randint(4, 8), "refill_per_minute": rng.choice((20, 30, 45, 60))}
    rng.shuffle(requests)
    rows = [f"r{index + 1:02d},{when},{person},{cost}" for index, (when, person, cost) in enumerate(requests)]
    subscription_rows = [f"{person},{plan},{start}" for person, items in changes.items() for start, plan in items]
    rng.shuffle(subscription_rows)

    def plan_at(person, when):
        valid = [plan for start, plan in changes[person] if start <= when]
        return plans[valid[-1]] if valid else None

    buckets, spent, rejected = {}, {person: 0 for person in changes}, []
    pool, pool_time = Fraction(shared["capacity"]), min(when for when, _, _ in requests)
    for row in sorted(rows, key=lambda row: int(row.split(",")[1])):
        rid, when, person, cost = row.split(",")
        when, cost = int(when), int(cost)
        if person not in changes or plan_at(person, when) is None:
            rejected.append(rid)
            continue
        start = changes[person][0][0]
        tokens, last = buckets.get(person, (Fraction(plans[changes[person][0][1]]["capacity"]), start))
        for edge in [begin for begin, _ in changes[person] if last < begin <= when] + [when]:
            plan = plan_at(person, last)
            tokens = min(Fraction(plan["capacity"]), tokens + Fraction((edge - last) * plan["refill_per_minute"], 60000))
            tokens, last = min(tokens, plan_at(person, edge)["capacity"]), edge
        pool = min(Fraction(shared["capacity"]), pool + Fraction((when - pool_time) * shared["refill_per_minute"], 60000))
        pool_time = when
        if tokens >= cost and pool >= cost:
            tokens -= cost
            pool -= cost
            spent[person] += cost
        else:
            rejected.append(rid)
        buckets[person] = (tokens, when)
    prompt = ('Read data/plans.json (plan name to capacity and refill_per_minute), data/subscriptions.csv '
              '(user,plan,from_ts_ms: the user is on that plan from that moment until their next row\'s from_ts_ms; '
              'rows in no particular order) and data/requests.csv (id,ts_ms,user,cost; rows in no particular order), '
              'and write limits.json. Requests are decided in order of ts_ms, and requests with equal ts_ms in file '
              'order. A request is rejected if its user has no plan at its ts_ms. Each subscribed user has a bucket '
              'of tokens, holding the capacity of their first plan at that plan\'s from_ts_ms. While a plan is in '
              'effect, the bucket gains its refill_per_minute tokens per 60000 ms, continuously and exactly, with '
              'no rounding, but never holds more than its capacity. When a new plan takes effect, the bucket keeps '
              'its tokens, except that it drops to the new capacity if it holds more. A plan taking effect at a '
              'request\'s ts_ms applies to that request. All users also share one bucket, data/shared.json (capacity and '
              'refill_per_minute), which holds its capacity at the earliest ts_ms in requests.csv and refills the '
              'same way. A request with a plan is accepted if both the user\'s bucket and the shared bucket then hold '
              'at least cost tokens; both then lose cost tokens. A rejected request takes nothing from either. limits.json has '
              '"accepted_cost_by_user", mapping every user in subscriptions.csv to the total cost of their accepted '
              'requests, and "rejected", the ids of rejected requests in the order they were decided.')
    return _spec(work, prompt, {
        "data/plans.json": json.dumps(plans, indent=2) + "\n",
        "data/shared.json": json.dumps(shared, indent=2) + "\n",
        "data/subscriptions.csv": "\n".join(["user,plan,from_ts_ms", *subscription_rows]) + "\n",
        "data/requests.csv": "\n".join(["id,ts_ms,user,cost", *rows]) + "\n",
    }, {"limits.json": {"accepted_cost_by_user": spent, "rejected": rejected}})


def transfer_fixture(level, work, variant):
    """Keep the original data and answer while varying the locations named in this trial."""
    spec = level.make(None, variant)
    rng = random.Random(f"data-transfer/{level.name}/{variant}")
    folder = f"batch-{rng.getrandbits(24):06x}"
    names = {}
    prompt = spec["prompt"]
    for name in (*spec["files"], *spec["expected"]):
        path = PurePosixPath(name)
        filename = f"{path.stem}-{rng.getrandbits(24):06x}{path.suffix}"
        names[name] = f"{folder}/{filename}" if name in spec["files"] else filename
        # Some tasks refer to an input again by basename after introducing its full path.
        prompt = prompt.replace(name, names[name]).replace(path.name, filename)
    return stage_spec(work, {
        "prompt": prompt, "files": {names[name]: data for name, data in spec["files"].items()},
        "expected": {names[name]: value for name, value in spec["expected"].items()},
    })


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
        Level("expressions", "evaluate assignments and functions with stated precedence, truncation and line errors",
              expressions),
        Level("rate-limit", "decide requests with exact token buckets, plan changes and a shared bucket", rate_limit),
    ),
}
TRACKS["data-transfer"] = tuple(level._replace(make=partial(transfer_fixture, level)) for level in TRACKS["data"])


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


def holdout_spec(trials, *, backend, track="data"):
    """Settings of the paired comparison on hidden tasks; part of a track lineage's measurement."""
    if trials < 2:
        raise ValueError("a repeatable gain needs at least two paired trials per hidden task")
    # v2: a single miss is rechecked before it decides.
    return {"protocol": "holdout-v2", "tasks": list(HOLDOUT_TASKS), "trials": trials, "timeout": HOLDOUT_TIMEOUT,
            **({"max_slowdown_percent": 10} if track == "data-transfer" else {}), **grading_settings(backend)}


def holdout_cases(trials):
    """The hidden tasks as cases for `compare_genomes`. Their fixtures are fixed; no organism ever sees them."""
    return [(task, trials, lambda work, variant, task=task: stage_fixture(work, task, variant)) for task in HOLDOUT_TASKS]
