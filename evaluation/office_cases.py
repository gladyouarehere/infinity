"""Office-workflow synthetic cases: CSV, calendar, mail and document tasks.

CASES maps task id -> (prompt, before, expected_final). Every prompt carries an
exact output contract; expected_final is the full tracked workspace afterwards.
Expected outputs are derived from the same inputs with independent reference code.
"""
import csv
import io
import re
from datetime import datetime
from decimal import ROUND_HALF_UP, Decimal

FORMAT = (
    "Output format: UTF-8, LF line endings, one trailing newline, header row first, standard CSV "
    "quoting (quote only fields containing a comma, quote or newline). Do not modify or delete any other file."
)


def csv_text(rows):
    buf = io.StringIO()
    csv.writer(buf, lineterminator="\n").writerows(rows)
    return buf.getvalue()


def read_csv(text):
    return list(csv.DictReader(io.StringIO(text)))


def money(value):
    return str(Decimal(value).quantize(Decimal("0.01"), ROUND_HALF_UP))


def case(prompt, before, outputs):
    return prompt, before, {**before, **outputs}


# --- 1. Expense report -----------------------------------------------------
EXPENSES = '''date,employee,category,description,amount,status
2026-11-02,mara,Travel,"Train to Leeds, return",84.20,approved
2026-11-03,jon,Meals,Team lunch,126.50,approved
2026-11-03,mara,Software,"Editor licence, annual",199.00,reimbursed
2026-11-04,jon,Travel,Taxi,23.75,pending
2026-11-05,priya,Meals,Client dinner,212.40,approved
2026-11-06,priya,Travel,Flight to Berlin,310.99,approved
2026-11-06,jon,Software,Plugin,49.00,rejected
2026-11-09,mara,Meals,Coffee,12.30,reimbursed
2026-11-10,jon,Travel,"Hotel, 2 nights",240.00,approved
2026-11-12,priya,Office,Printer paper,38.15,approved
2026-11-13,mara,Office,Stapler,9.85,approved
2026-11-13,jon,Meals,Breakfast,18.05,approved
'''


def _group(rows, key):
    totals = {}
    for r in rows:
        if r["status"] in ("approved", "reimbursed"):
            n, t = totals.get(r[key], (0, Decimal(0)))
            totals[r[key]] = (n + 1, t + Decimal(r["amount"]))
    ordered = sorted(totals.items(), key=lambda kv: (-kv[1][1], kv[0]))
    return [[k, n, money(t)] for k, (n, t) in ordered]


_exp = read_csv(EXPENSES)
EXPENSE_CASE = case(
    "Read data/expenses.csv. Only rows whose status is approved or reimbursed count. "
    "Create reports/by_category.csv with header `category,count,total` and reports/by_employee.csv with header "
    "`employee,count,total`: one row per distinct value, count = number of counted rows, total = sum of amount "
    "with exactly two decimals. Sort rows by total descending, then name ascending (byte order). " + FORMAT,
    {"data/expenses.csv": EXPENSES},
    {
        "reports/by_category.csv": csv_text([["category", "count", "total"]] + _group(_exp, "category")),
        "reports/by_employee.csv": csv_text([["employee", "count", "total"]] + _group(_exp, "employee")),
    },
)

# --- 2. Calendar conflicts -------------------------------------------------
def _vevent(uid, summary, start, end, status="CONFIRMED"):
    return (
        f"BEGIN:VEVENT\r\nUID:{uid}\r\nDTSTAMP:20261120T080000Z\r\nDTSTART:{start}\r\nDTEND:{end}\r\n"
        f"SUMMARY:{summary}\r\nSTATUS:{status}\r\nEND:VEVENT\r\n"
    )


_EVENTS = [
    ("ev-board", "Quarterly board review with the finance and operations leads, including the long agenda "
     "item list", "20261201T090000Z", "20261201T110000Z", "CONFIRMED"),
    ("ev-1on1", "1:1 Priya", "20261201T103000Z", "20261201T111500Z", "CONFIRMED"),
    ("ev-lunch", "Lunch", "20261201T120000Z", "20261201T130000Z", "CONFIRMED"),
    ("ev-vendor", "Vendor call", "20261201T130000Z", "20261201T140000Z", "CONFIRMED"),
    ("ev-ghost", "Cancelled review", "20261201T093000Z", "20261201T100000Z", "CANCELLED"),
    ("ev-design", "Design crit", "20261201T133000Z", "20261201T150000Z", "CONFIRMED"),
    ("ev-retro", "Retro", "20261202T150000Z", "20261202T160000Z", "CONFIRMED"),
    ("ev-plan", "Planning", "20261202T153000Z", "20261202T170000Z", "CONFIRMED"),
    ("ev-late", "Wrap-up", "20261202T155000Z", "20261202T160000Z", "CONFIRMED"),
]
_ics = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//Example//Cal//EN\r\n"
for _uid, _sum, _s, _e, _st in _EVENTS:
    _line = f"SUMMARY:{_sum}"
    if len(_line) > 75:  # RFC 5545 line folding
        _line = _line[:75] + "\r\n " + _line[75:]
    _ics += _vevent(_uid, "X", _s, _e, _st).replace("SUMMARY:X", _line)
_ics += "END:VCALENDAR\r\n"


def _conflicts():
    t = lambda s: datetime.strptime(s, "%Y%m%dT%H%M%SZ")
    ev = sorted((t(s), t(e), u) for u, _, s, e, st in _EVENTS if st != "CANCELLED")
    rows = []
    for i, (sa, ea, ua) in enumerate(ev):
        for sb, eb, ub in ev[i + 1:]:
            mins = int((min(ea, eb) - max(sa, sb)).total_seconds() // 60)
            if mins > 0:
                rows.append([ua, ub, mins])
    return rows


CALENDAR_CONFLICT_CASE = case(
    "Read calendar/team.ics. Find every pair of overlapping events, ignoring events whose STATUS is CANCELLED. "
    "Events that merely touch (one ends exactly when the other starts) do not overlap. Create "
    "calendar/conflicts.csv with header `uid_a,uid_b,overlap_minutes`: uid_a is the event that starts first "
    "(ties: smaller UID first), overlap_minutes is the whole minutes of intersection. Sort rows by start of "
    "uid_a, then by start of uid_b (ties by UID). All times are UTC. " + FORMAT,
    {"calendar/team.ics": _ics},
    {"calendar/conflicts.csv": csv_text([["uid_a", "uid_b", "overlap_minutes"]] + _conflicts())},
)

# --- 3. Mail triage --------------------------------------------------------
def _eml(sender, subject, body, extra=""):
    return (
        f"From: {sender}\nTo: ops@example.com\nSubject: {subject}\nDate: Mon, 23 Nov 2026 09:00:00 +0000\n"
        f"{extra}\n{body}\n"
    )


EMAILS = {
    "mail/inbox/001.eml": _eml('"Accounts Team" <Billing@Vendor-One.com>', "Invoice 8841 for November", "Please find attached."),
    "mail/inbox/002.eml": _eml("Sam Lee <sam@example.org>", "Lunch plans", "Pizza?"),
    "mail/inbox/003.eml": _eml("calendar@corp.example", "Meeting: Q4 planning", "Agenda below."),
    "mail/inbox/004.eml": _eml("News <digest@newsletter.example>", "This week in tooling", "Read more.",
                               "List-Unsubscribe: <mailto:unsub@newsletter.example>\n"),
    "mail/inbox/005.eml": _eml("Finance <PAY@bank.example>", "Re: payment received - Meeting notes", "Thanks."),
    "mail/inbox/006.eml": _eml("Kim <kim@example.org>", "Calendar invite for Friday", "See you there."),
    "mail/inbox/007.eml": _eml("Promo <deals@shop.example>", "50% off everything", "Click to unsubscribe at the bottom."),
    "mail/inbox/010.eml": _eml("Ann <ann@example.org>", "INVOICE dispute", "Wrong amount."),
}


def _category(msg):
    head, _, body = msg.partition("\n\n")
    subject = re.search(r"^Subject: (.*)$", head, re.M).group(1).lower()
    if "invoice" in subject or "payment" in subject:
        return "billing"
    if "meeting" in subject or "invite" in subject:
        return "scheduling"
    if "List-Unsubscribe:" in head or "unsubscribe" in body.lower():
        return "newsletter"
    return "other"


def _sender(msg):
    return re.search(r"^From: .*?<?([^<>\s]+@[^<>\s]+?)>?$", msg, re.M).group(1).lower()


MAIL_TRIAGE_CASE = case(
    "Each file in mail/inbox/ is one message. Create mail/triage.csv with header `file,sender,category`, one row "
    "per message sorted by file name, where file is the base name (e.g. 001.eml), sender is the lowercased "
    "address only from the From header (no display name), and category is the first matching rule: "
    "`billing` if the lowercased Subject contains `invoice` or `payment`; `scheduling` if it contains "
    "`meeting` or `invite`; `newsletter` if the message has a List-Unsubscribe header or its body contains "
    "`unsubscribe` (any case); otherwise `other`. " + FORMAT,
    EMAILS,
    {"mail/triage.csv": csv_text(
        [["file", "sender", "category"]]
        + [[p.rsplit("/", 1)[1], _sender(m), _category(m)] for p, m in sorted(EMAILS.items())]
    )},
)

# --- 4. Contact merge ------------------------------------------------------
CRM = '''name,email,phone,company
 Dana Ortiz ,Dana.Ortiz@Example.com,555.010.1234,"Acme, Inc."
Lee Park,lee@example.com,,
Omar Haddad,omar@example.com,+1 555 010 7788,Haddad Freight
Wen Zhou,wen@example.com,,Zhou Labs
'''
NEWSLETTER = '''email,name,phone,company
dana.ortiz@example.com,Dana O.,(555) 010-9999,Acme Corp
LEE@example.com ,Lee Park,555-010-4455,Park Studio
nina@example.com,Nina Rossi,1 (555) 010-2020,
wen@example.com,Wen Z,,Other Co
'''


def _phone(raw):
    d = re.sub(r"\D", "", raw)
    if len(d) == 11 and d[0] == "1":
        d = d[1:]
    return f"{d[:3]}-{d[3:6]}-{d[6:]}" if d else ""


def _merge():
    people = {}
    for source in (read_csv(CRM), read_csv(NEWSLETTER)):
        for r in source:
            rec = people.setdefault(r["email"].strip().lower(), {})
            for k in ("name", "phone", "company"):
                v = r[k].strip()
                if v and k not in rec:
                    rec[k] = _phone(v) if k == "phone" else v
    return [[r.get("name", ""), e, r.get("phone", ""), r.get("company", "")] for e, r in sorted(people.items())]


CONTACTS_CASE = case(
    "Merge contacts/crm.csv and contacts/newsletter.csv into contacts/merged.csv with header "
    "`name,email,phone,company`. The key is the email trimmed and lowercased (output the lowercased email). For each "
    "other field use the trimmed value from crm.csv if it is non-empty, otherwise the trimmed value from "
    "newsletter.csv, otherwise empty. Normalise phone to `NNN-NNN-NNNN` (strip all non-digits, drop a leading `1` "
    "when 11 digits remain; empty stays empty). One row per key, sorted by email. " + FORMAT,
    {"contacts/crm.csv": CRM, "contacts/newsletter.csv": NEWSLETTER},
    {"contacts/merged.csv": csv_text([["name", "email", "phone", "company"]] + _merge())},
)

# --- 5. Invoice ledger -----------------------------------------------------
INVOICES = {
    "invoices/INV-1001.txt": """Invoice: INV-1001
Customer: Harbor Dental
Tax rate: 8%
Items:
 2 x Toner cartridge @ 45.50
 10 x Copy paper ream @ 4.25
""",
    "invoices/INV-1002.txt": """Invoice: INV-1002
Customer: Northwind Bikes
Tax rate: 5.5%
Discount: 12.00
Items:
 3 x Label printer roll @ 7.99
 1 x Desk lamp @ 34.10
""",
    "invoices/INV-1003.txt": """Invoice: INV-1003
Customer: Lakeview Clinic
Tax rate: 0%
Items:
 4 x Gloves box @ 11.25
""",
    "invoices/INV-1004.txt": """Invoice: INV-1004
Customer: Harbor Dental
Tax rate: 7.5%
Items:
 1 x Chair mat @ 19.99
 5 x Pen set @ 2.30
""",
}


def _ledger():
    rows = []
    for text in (INVOICES[k] for k in sorted(INVOICES)):
        f = lambda label: re.search(rf"^{label}: (.*)$", text, re.M)
        sub = sum(Decimal(q) * Decimal(p) for q, p in re.findall(r"^\s*(\d+) x .* @ ([\d.]+)$", text, re.M))
        disc = Decimal(f("Discount").group(1)) if f("Discount") else Decimal(0)
        rate = Decimal(f("Tax rate").group(1).rstrip("%")) / 100
        tax = ((sub - disc) * rate).quantize(Decimal("0.01"), ROUND_HALF_UP)
        rows.append([f("Invoice").group(1), f("Customer").group(1), money(sub), money(disc), money(tax), money(sub - disc + tax)])
    return rows


INVOICE_CASE = case(
    "Each invoices/INV-*.txt has an Invoice id, Customer, Tax rate (percent), an optional fixed-amount Discount, "
    "and item lines `<qty> x <description> @ <unit price>`. Create invoices/ledger.csv with header "
    "`invoice,customer,subtotal,discount,tax,total`, one row per invoice sorted by invoice id. subtotal = sum of "
    "qty*price; discount = Discount or 0; tax = (subtotal - discount) * rate rounded half-up to cents; "
    "total = subtotal - discount + tax. All money fields have exactly two decimals. " + FORMAT,
    INVOICES,
    {"invoices/ledger.csv": csv_text([["invoice", "customer", "subtotal", "discount", "tax", "total"]] + _ledger())},
)

# --- 6. Meeting action items ----------------------------------------------
MINUTES = {
    "minutes/2026-11-02.md": """# Weekly sync 2026-11-02

Attendees: Priya, Jon, Mara

- Decision: ship the beta on 2026-11-20
- ACTION (Priya, due 2026-11-09): Send revised budget
- ACTION (Jon, due 2026-11-06): Book demo room
- [ ] ACTION (Mara, due 2026-11-30): Not a bullet action; ignore
- ~~ACTION (Mara, due 2026-11-10): Cancelled survey~~
""",
    "minutes/2026-11-09.md": """# Weekly sync 2026-11-09

- ACTION (Priya, due 2026-11-09): Send revised budget
- ACTION (Mara, due 2026-11-16): Draft customer FAQ, v2
- ACTION (Jon, due 2026-11-16): Collect beta feedback
- Note: ACTION (Jon, due 2026-12-01): inline mention, ignore
""",
}


def _actions():
    seen, rows = set(), []
    for name in sorted(MINUTES):
        date = name.rsplit("/", 1)[1][:-3]
        for owner, due, task in re.findall(r"^- ACTION \((.+?), due (\d{4}-\d\d-\d\d)\): (.*)$", MINUTES[name], re.M):
            if (owner, due, task) not in seen:
                seen.add((owner, due, task))
                rows.append([due, owner, task, date])
    return [[r[3], r[1], r[0], r[2]] for r in sorted(rows)]


ACTIONS_CASE = case(
    "Extract action items from the markdown files in minutes/. An action item is a line starting exactly with "
    "`- ACTION (<owner>, due <YYYY-MM-DD>): <task>`; nothing else counts. Write minutes/actions.csv with header "
    "`meeting_date,owner,due,task` where meeting_date is the YYYY-MM-DD in the file name. If the same "
    "(owner, due, task) appears in several files keep only the earliest meeting. Sort by due, then owner, then task. " + FORMAT,
    MINUTES,
    {"minutes/actions.csv": csv_text([["meeting_date", "owner", "due", "task"]] + _actions())},
)

# --- 7. Reschedule an event in place --------------------------------------
_TEAM_ICS = (
    "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//Example//Cal//EN\r\n"
    "BEGIN:VEVENT\r\nUID:sync-0001\r\nDTSTAMP:20261120T080000Z\r\nDTSTART:20261203T090000Z\r\n"
    "DTEND:20261203T093000Z\r\nSUMMARY:Weekly sync\r\nSEQUENCE:2\r\n"
    "ATTENDEE;CN=Priya Rao:mailto:priya@example.com\r\nATTENDEE;CN=Jon Wu:mailto:jon@example.com\r\n"
    "END:VEVENT\r\n"
    "BEGIN:VEVENT\r\nUID:sync-0002\r\nDTSTAMP:20261120T080000Z\r\nDTSTART:20261210T090000Z\r\n"
    "DTEND:20261210T093000Z\r\nSUMMARY:Weekly sync\r\nSEQUENCE:0\r\n"
    "ATTENDEE;CN=Priya Rao:mailto:priya@example.com\r\n"
    "END:VEVENT\r\nEND:VCALENDAR\r\n"
)
_NEW_ICS = (
    _TEAM_ICS.replace("DTSTART:20261203T090000Z", "DTSTART:20261203T140000Z", 1)
    .replace("DTEND:20261203T093000Z", "DTEND:20261203T143000Z", 1)
    .replace("SEQUENCE:2", "SEQUENCE:3", 1)
    .replace("ATTENDEE;CN=Jon Wu:mailto:jon@example.com\r\n",
             "ATTENDEE;CN=Jon Wu:mailto:jon@example.com\r\nATTENDEE;CN=Dana Ortiz:mailto:dana@example.com\r\n", 1)
)
RESCHEDULE_CASE = case(
    "Edit calendar/standup.ics in place: for only the event with UID sync-0001, move it to 2026-12-03 14:00-14:30 UTC "
    "(DTSTART:20261203T140000Z, DTEND:20261203T143000Z), increase its SEQUENCE by 1, and add the line "
    "`ATTENDEE;CN=Dana Ortiz:mailto:dana@example.com` immediately after its last existing ATTENDEE line. "
    "Change nothing else; keep CRLF line endings and every other byte as is (including the other event).",
    {"calendar/standup.ics": _TEAM_ICS},
    {"calendar/standup.ics": _NEW_ICS},
)

# --- 8. Mail merge ---------------------------------------------------------
TEMPLATE = """Dear {{name}},

Our records show {{amount_due}} outstanding on account {{id}}, due {{due_date}}.
Please reply to billing@example.com if this is wrong.

Regards,
Accounts Receivable
"""
RECIPIENTS = csv_text([
    ["id", "name", "amount_due", "due_date", "opt_out"],
    ["C-014", "Tomas Rivera", "$1,250.00", "2026-12-15", ""],
    ["C-015", "Yuki Tanaka", "$89.99", "2026-12-01", "yes"],
    ["C-016", "Aisha Bello", "$402.10", "2026-12-20", "no"],
    ["C-017", "Mia O'Neil", "$15.00", "2026-12-05", "YES"],
])


def _letters():
    out, index = {}, [["id", "file"]]
    for r in sorted(read_csv(RECIPIENTS), key=lambda r: r["id"]):
        if r["opt_out"].lower() == "yes":
            continue
        out[f"letters/{r['id']}.txt"] = re.sub(r"\{\{(\w+)\}\}", lambda m: r[m.group(1)], TEMPLATE)
        index.append([r["id"], f"{r['id']}.txt"])
    out["letters/index.csv"] = csv_text(index)
    return out


MAIL_MERGE_CASE = case(
    "Mail merge: for each row of letters/recipients.csv except rows whose opt_out is `yes` (any case), write "
    "letters/<id>.txt containing letters/template.txt with every `{{field}}` replaced verbatim by that row's "
    "column value (all other text, including the trailing newline, unchanged). Also write letters/index.csv with "
    "header `id,file` listing each generated letter (file = base name), sorted by id. " + FORMAT.replace("header row first, ", ""),
    {"letters/template.txt": TEMPLATE, "letters/recipients.csv": RECIPIENTS},
    _letters(),
)

# --- 9. Timesheet payroll --------------------------------------------------
_SHIFTS = [
    ("asha", d, "08:00", "17:30", 30) for d in ("2026-11-02", "2026-11-03", "2026-11-04", "2026-11-05", "2026-11-06")
] + [
    ("ben", "2026-11-02", "09:00", "17:00", 60), ("ben", "2026-11-03", "09:00", "17:00", 60),
    ("ben", "2026-11-04", "22:00", "06:00", 30), ("ben", "2026-11-06", "10:15", "", 0),
    ("carl", "2026-11-02", "07:00", "15:20", 20), ("carl", "2026-11-03", "07:00", "15:20", 20),
    ("carl", "2026-11-04", "07:00", "15:20", 20), ("carl", "2026-11-05", "07:00", "15:20", 20),
    ("carl", "2026-11-06", "07:00", "15:20", 20), ("carl", "2026-11-07", "08:00", "13:10", 0),
]
TIMES = csv_text([["employee", "date", "start", "end", "break_min"]] + [list(s) for s in _SHIFTS])


def _payroll():
    mins = {}
    for r in read_csv(TIMES):
        if not r["end"]:
            continue
        h = lambda s: int(s[:2]) * 60 + int(s[3:])
        span = (h(r["end"]) - h(r["start"])) % 1440
        mins[r["employee"]] = mins.get(r["employee"], 0) + span - int(r["break_min"])
    hrs = lambda m: money(Decimal(m) / 60)
    return [[e, hrs(min(m, 2400)), hrs(max(m - 2400, 0))] for e, m in sorted(mins.items())]


PAYROLL_CASE = case(
    "payroll/time_entries.csv holds one week of shifts (start/end are 24h HH:MM on the given date). An end earlier "
    "than the start means the shift ends after midnight on the next day. Rows with an empty end are still clocked "
    "in and ignored. Worked minutes = (end - start) - break_min. Create payroll/hours.csv with header "
    "`employee,regular_hours,overtime_hours`, one row per employee with at least one counted shift, sorted by "
    "employee. Sum each employee's minutes for the week; the first 40 hours (2400 minutes) are regular, the rest "
    "overtime. Hours = minutes/60 rounded half-up to two decimals. " + FORMAT,
    {"payroll/time_entries.csv": TIMES},
    {"payroll/hours.csv": csv_text([["employee", "regular_hours", "overtime_hours"]] + _payroll())},
)

# --- 10. Purchase orders ---------------------------------------------------
INVENTORY = csv_text([
    ["sku", "name", "on_hand", "on_order", "reorder_point", "reorder_qty", "supplier"],
    ["A-100", "Stapler", "4", "0", "5", "20", "Paper Plus"],
    ["A-200", "Copy paper", "30", "0", "25", "100", "Paper Plus"],
    ["B-010", "USB cable", "2", "10", "5", "50", "Cable Co"],
    ["B-020", "HDMI cable", "1", "0", "5", "25", "Cable Co"],
    ["C-005", "Whiteboard marker", "0", "0", "10", "60", "Marker House"],
    ["A-300", "Binder clips", "12", "0", "12", "40", "Paper Plus"],
    ["D-001", "Desk lamp", "2", "0", "3", "5", "Lumen & Co"],
])
SUPPLIERS = csv_text([
    ["supplier", "email"],
    ["Paper Plus", "orders@paperplus.example"],
    ["Cable Co", "sales@cableco.example"],
    ["Marker House", "po@markerhouse.example"],
    ["Lumen & Co", "hello@lumen.example"],
])


def _orders():
    sup = {r["supplier"]: r["email"] for r in read_csv(SUPPLIERS)}
    by = {}
    for r in sorted(read_csv(INVENTORY), key=lambda r: r["sku"]):
        if int(r["on_hand"]) + int(r["on_order"]) <= int(r["reorder_point"]):
            by.setdefault(r["supplier"], []).append([r["sku"], r["name"], r["reorder_qty"]])
    out = {}
    for s, lines in by.items():
        slug = re.sub(r"[^a-z0-9]+", "-", s.lower()).strip("-")
        out[f"purchasing/orders/{slug}.csv"] = csv_text([["sku", "name", "qty"]] + lines)
    summary = [[s, sup[s], len(l), sum(int(x[2]) for x in l)] for s, l in sorted(by.items())]
    out["purchasing/orders/summary.csv"] = csv_text([["supplier", "email", "lines", "units"]] + summary)
    return out


PURCHASE_CASE = case(
    "From purchasing/inventory.csv find items needing reorder: on_hand + on_order <= reorder_point. Group them by "
    "supplier and write purchasing/orders/<slug>.csv per supplier that has at least one such item, where slug is the "
    "supplier name lowercased with each run of non-alphanumeric characters replaced by a single `-` (trim "
    "leading/trailing `-`), with header `sku,name,qty` (qty = reorder_qty), rows sorted by sku. Also write "
    "purchasing/orders/summary.csv with header `supplier,email,lines,units` (email from purchasing/suppliers.csv, "
    "lines = number of rows, units = sum of qty), sorted by supplier. " + FORMAT,
    {"purchasing/inventory.csv": INVENTORY, "purchasing/suppliers.csv": SUPPLIERS},
    _orders(),
)

CASES = {
    "office-expense-report": EXPENSE_CASE,
    "office-calendar-conflicts": CALENDAR_CONFLICT_CASE,
    "office-mail-triage": MAIL_TRIAGE_CASE,
    "office-contact-merge": CONTACTS_CASE,
    "office-invoice-ledger": INVOICE_CASE,
    "office-action-items": ACTIONS_CASE,
    "office-reschedule-event": RESCHEDULE_CASE,
    "office-mail-merge": MAIL_MERGE_CASE,
    "office-timesheet-payroll": PAYROLL_CASE,
    "office-purchase-orders": PURCHASE_CASE,
}
