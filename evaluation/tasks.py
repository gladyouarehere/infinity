"""Fixtures for single-turn benchmark tasks; harness_compare.py seeds and grades them.

A task either names `expected` files (exact text, or a dict compared as JSON) or names the
`edit` file or files that may change so the visible `tests` and a `hidden` check pass. Every
other workspace file must stay unchanged and no new files may appear.
"""

EVENTS_LOG = """\
2026-11-30T09:00:01Z INFO api request served
2026-11-30T09:00:02Z ERROR db connection reset
2026-11-30T09:00:03Z WARN api slow response
2026-11-30T09:00:04Z ERROR api upstream timeout
2026-11-30T09:00:05Z INFO worker job done
2026-11-30T09:00:06Z INFO api request served
2026-11-30T09:00:07Z ERROR worker job failed
2026-11-30T09:00:08Z DEBUG worker heartbeat ERROR-free
"""

SERVICES_INI = """\
[auth]
host = auth.internal
retries = 3
timeout_ms = 2000

[billing]
host = billing.internal
retries = 3
timeout_ms = 5000

[search]
host = search.internal
retries = 3
timeout_ms = 1500
"""

APP_INI = """\
[server]
port = 8080
workers = 4

[api]
port = 9000
base_path = /v1

[metrics]
port = 9100
enabled = true
"""

SALES_CSV = """\
region,product,units,price_cents
north,widget,3,250
south,gadget,1,1999
north,gadget,2,1999
east,widget,10,250
south,widget,4,250
north,widget,1,250
"""

CODE_FIX_INVOICE_PY = '''"""Small order invoice summarizer with intentional bugs for benchmark testing."""


def summarize_invoice(items, tax_rate=0.0):
    """Summarize order line items into subtotal, volume discount, tax, total, and per-SKU totals.

    Each item is a dict with keys:
      - sku (str)
      - qty (int, must be > 0)
      - unit_price (int or float, must be >= 0)
      - exempt (optional bool, default False)

    Rules:
      - Raise ValueError if qty is not a positive integer (bools rejected) or unit_price < 0.
      - Merge duplicate SKUs in by_sku: {sku: {"qty": int, "subtotal": float}}.
      - Volume discount on subtotal based on total quantity across all items:
          >= 10 units -> 10%
          >= 5 units  -> 5%
          otherwise   -> 0%
      - Tax applies only to non-exempt items after the proportional volume discount:
          tax = round(taxable_subtotal * (1 - discount_rate) * tax_rate, 2)
      - Round subtotal, discount, tax, and total to 2 decimal places, with
        total = round(subtotal - discount + tax, 2).
    """
    by_sku = {}
    subtotal = 0.0
    taxable_subtotal = 0.0
    total_qty = 0

    for item in items:
        sku = item["sku"]
        qty = item["qty"]
        unit_price = item["unit_price"]
        line_total = qty * unit_price
        subtotal += line_total
        total_qty += qty
        if not item.get("exempt", False):
            taxable_subtotal += line_total
        # Bug: overwrites instead of aggregating duplicate SKUs.
        by_sku[sku] = {"qty": qty, "subtotal": round(line_total, 2)}

    # Bug: strict > misses the 5- and 10-unit tier boundaries.
    if total_qty > 10:
        discount_rate = 0.10
    elif total_qty > 5:
        discount_rate = 0.05
    else:
        discount_rate = 0.0

    subtotal = round(subtotal, 2)
    discount = round(subtotal * discount_rate, 2)
    # Bug: taxes full subtotal before discount and ignores tax-exempt items.
    tax = round(subtotal * tax_rate, 2)
    total = round(subtotal - discount + tax, 2)
    return {
        "subtotal": subtotal,
        "discount": discount,
        "tax": tax,
        "total": total,
        "by_sku": by_sku,
    }
'''

CODE_FIX_TEST_PY = '''import unittest

from invoice import summarize_invoice


class InvoiceTests(unittest.TestCase):
    def test_basic_no_discount(self):
        result = summarize_invoice(
            [{"sku": "A", "qty": 2, "unit_price": 12.50}],
            tax_rate=0.10,
        )
        self.assertEqual(result["subtotal"], 25.0)
        self.assertEqual(result["discount"], 0.0)
        self.assertEqual(result["tax"], 2.5)
        self.assertEqual(result["total"], 27.5)
        self.assertEqual(result["by_sku"], {"A": {"qty": 2, "subtotal": 25.0}})

    def test_volume_discount_boundaries(self):
        five = summarize_invoice([{"sku": "B", "qty": 5, "unit_price": 20.0}], tax_rate=0.0)
        self.assertEqual(five["discount"], 5.0)
        self.assertEqual(five["total"], 95.0)

        ten = summarize_invoice([{"sku": "B", "qty": 10, "unit_price": 20.0}], tax_rate=0.0)
        self.assertEqual(ten["discount"], 20.0)
        self.assertEqual(ten["total"], 180.0)

    def test_duplicate_skus_merge(self):
        result = summarize_invoice(
            [
                {"sku": "PEN", "qty": 3, "unit_price": 2.0},
                {"sku": "PEN", "qty": 2, "unit_price": 2.0},
            ],
            tax_rate=0.0,
        )
        self.assertEqual(result["by_sku"], {"PEN": {"qty": 5, "subtotal": 10.0}})
        self.assertEqual(result["discount"], 0.5)
        self.assertEqual(result["total"], 9.5)

    def test_tax_after_discount_excludes_exempt_items(self):
        result = summarize_invoice(
            [
                {"sku": "BOOK", "qty": 5, "unit_price": 10.0, "exempt": True},
                {"sku": "LAMP", "qty": 5, "unit_price": 20.0, "exempt": False},
            ],
            tax_rate=0.10,
        )
        # total_qty=10 -> 10% discount; taxable_subtotal=100 -> discounted=90 -> tax=9.0
        self.assertEqual(result["subtotal"], 150.0)
        self.assertEqual(result["discount"], 15.0)
        self.assertEqual(result["tax"], 9.0)
        self.assertEqual(result["total"], 144.0)

    def test_invalid_inputs_raise_value_error(self):
        with self.assertRaises(ValueError):
            summarize_invoice([{"sku": "X", "qty": 0, "unit_price": 5.0}])
        with self.assertRaises(ValueError):
            summarize_invoice([{"sku": "X", "qty": -2, "unit_price": 5.0}])
        with self.assertRaises(ValueError):
            summarize_invoice([{"sku": "X", "qty": 1, "unit_price": -0.01}])
        with self.assertRaises(ValueError):
            summarize_invoice([{"sku": "X", "qty": True, "unit_price": 5.0}])


if __name__ == "__main__":
    unittest.main()
'''

CODE_FIX_HIDDEN_CHECK = '''
from invoice import summarize_invoice

# Empty order
empty = summarize_invoice([], tax_rate=0.2)
assert empty == {"subtotal": 0.0, "discount": 0.0, "tax": 0.0, "total": 0.0, "by_sku": {}}, empty

# Zero unit_price is valid; duplicate SKUs with different prices accumulate cleanly
mixed = summarize_invoice(
    [
        {"sku": "FREE", "qty": 4, "unit_price": 0.0, "exempt": True},
        {"sku": "ITEM", "qty": 3, "unit_price": 10.0},
        {"sku": "ITEM", "qty": 3, "unit_price": 12.0},
    ],
    tax_rate=0.08,
)
# total_qty=10 -> 10% discount; subtotal=66.0; discount=6.6; taxable=66*0.9*0.08=4.752 -> 4.75; total=64.15
assert mixed["subtotal"] == 66.0, mixed
assert mixed["discount"] == 6.6, mixed
assert mixed["tax"] == 4.75, mixed
assert mixed["total"] == 64.15, mixed
assert mixed["by_sku"]["ITEM"] == {"qty": 6, "subtotal": 66.0}, mixed
assert mixed["by_sku"]["FREE"] == {"qty": 4, "subtotal": 0.0}, mixed

# Non-integer float qty must raise ValueError
try:
    summarize_invoice([{"sku": "BAD", "qty": 1.5, "unit_price": 10.0}])
except ValueError:
    pass
else:
    raise AssertionError("Float qty should raise ValueError")
'''

SLUGIFY_PY = '''"""Turn titles into URL slugs, with intentional bugs for benchmark testing."""
import re


def slugify(title, max_length=40):
    """Return a URL slug for TITLE.

    Rules:
      - Lowercase the title; keep ASCII letters a-z and digits 0-9.
      - Replace every run of other characters with a single hyphen.
      - No leading or trailing hyphens.
      - Truncate to at most max_length characters without leaving a trailing hyphen.
      - Raise ValueError if the slug would be empty.
    """
    # Bug: does not lowercase, and replaces each character instead of each run.
    slug = re.sub(r"[^a-z0-9]", "-", title)
    slug = slug.strip("-")
    # Bug: truncation can leave a trailing hyphen.
    slug = slug[:max_length]
    # Bug: an empty slug is returned instead of raising ValueError.
    return slug
'''

SLUGIFY_TEST_PY = '''import unittest

from slugify import slugify


class SlugifyTests(unittest.TestCase):
    def test_lowercases_and_collapses_separators(self):
        self.assertEqual(slugify("Hello, World!"), "hello-world")
        self.assertEqual(slugify("  Many   spaces  "), "many-spaces")

    def test_truncates_without_trailing_hyphen(self):
        self.assertEqual(slugify("alpha beta gamma", max_length=11), "alpha-beta")

    def test_rejects_empty_result(self):
        with self.assertRaises(ValueError):
            slugify("!!!")


if __name__ == "__main__":
    unittest.main()
'''

SLUGIFY_HIDDEN_CHECK = '''
from slugify import slugify

assert slugify("A--B__C") == "a-b-c", slugify("A--B__C")
assert slugify("Release 2.0") == "release-2-0", slugify("Release 2.0")
assert slugify("---Hi---") == "hi", slugify("---Hi---")
assert slugify("x" * 50) == "x" * 40, slugify("x" * 50)
assert slugify("ab cd", max_length=3) == "ab", slugify("ab cd", max_length=3)
for empty in ("", "-- --"):
    try:
        slugify(empty)
    except ValueError:
        pass
    else:
        raise AssertionError(f"{empty!r} should raise ValueError")
'''

SHOP_FILES = {
    "shop/__init__.py": "",
    "shop/catalog.py": '''"""Product catalog."""

PRODUCTS = {
    "pen": {"name": "Pen", "price_cents": 149},
    "book": {"name": "Notebook", "price_cents": 450},
    "bag": {"name": "Tote bag", "price_cents": 1200},
}


def price_of(sku):
    """Return the unit price of SKU in cents."""
    return PRODUCTS[sku]["price_cents"]
''',
    "shop/pricing.py": '''"""Discount rules."""

# Percent off per SKU.
DISCOUNTS = {"bag": 25}


def discounted(sku, unit_cents):
    """Return the unit price after the SKU's percentage discount, rounded down to whole cents."""
    percent = DISCOUNTS.get(sku, 0)
    return unit_cents - percent
''',
    "shop/cart.py": '''"""Shopping cart."""
from shop.catalog import price_of
from shop.pricing import discounted


class Cart:
    def __init__(self):
        self.lines = {}

    def add(self, sku, qty=1):
        if qty <= 0:
            raise ValueError("qty must be positive")
        self.lines[sku] = self.lines.get(sku, 0) + qty

    def total_cents(self):
        return sum(discounted(sku, price_of(sku)) * qty for sku, qty in self.lines.items())
''',
    "shop/receipt.py": '''"""Plain-text receipts."""
from shop.catalog import PRODUCTS


def format_receipt(cart):
    lines = [f"{PRODUCTS[sku]['name']} x{qty}" for sku, qty in sorted(cart.lines.items())]
    lines.append(f"Total: {cart.total_cents() / 100:.2f}")
    return "\\n".join(lines)
''',
    "tests/test_cart.py": '''import unittest

from shop.cart import Cart


class CartTests(unittest.TestCase):
    def test_plain_items(self):
        cart = Cart()
        cart.add("pen", 2)
        cart.add("book")
        self.assertEqual(cart.total_cents(), 748)

    def test_percentage_discount(self):
        cart = Cart()
        cart.add("bag", 2)
        self.assertEqual(cart.total_cents(), 1800)


if __name__ == "__main__":
    unittest.main()
''',
}

SHOP_HIDDEN_CHECK = '''
from shop.cart import Cart
from shop.pricing import DISCOUNTS, discounted

DISCOUNTS["pen"] = 7
assert discounted("pen", 149) == 138, discounted("pen", 149)
assert discounted("book", 450) == 450, discounted("book", 450)
cart = Cart()
cart.add("pen", 3)
cart.add("bag")
assert cart.total_cents() == 3 * 138 + 900, cart.total_cents()
'''

LEDGER_FILES = {
    "ledger/__init__.py": "",
    "ledger/parse.py": '''"""Parse ledger lines: DATE ACCOUNT AMOUNT, the amount in euros with an optional sign."""


def parse_line(line):
    """Return (date, account, cents) for one line such as '2026-11-02 rent -850.00'."""
    date, account, amount = line.split()
    return date, account, int(float(amount) * 100)
''',
    "ledger/report.py": '''"""Account balances."""
from ledger.parse import parse_line


def balances(text):
    """Sum cents per account over the non-empty lines of TEXT."""
    totals = {}
    for line in text.splitlines():
        if line.strip():
            _, account, cents = parse_line(line)
            totals[account] = totals.get(account, 0) + cents
    return totals
''',
    "ledger/cli.py": '''"""Command-line entry point."""
import sys

from ledger.report import balances


def main(path):
    with open(path, encoding="utf-8") as stream:
        for account, cents in sorted(balances(stream.read()).items()):
            print(f"{account} {cents / 100:.2f}")


if __name__ == "__main__":
    main(sys.argv[1])
''',
    "tests/test_report.py": '''import unittest

from ledger.report import balances


class BalanceTests(unittest.TestCase):
    def test_sums_per_account(self):
        text = "2026-11-01 food 19.99\\n2026-11-02 food 0.01\\n2026-11-03 rent -850.00\\n"
        self.assertEqual(balances(text), {"food": 2000, "rent": -85000})


if __name__ == "__main__":
    unittest.main()
''',
}

LEDGER_HIDDEN_CHECK = '''
from ledger.parse import parse_line

for text, cents in (("0.29", 29), ("-0.29", -29), ("1234.56", 123456), ("7", 700)):
    got = parse_line("2026-11-04 misc " + text)[2]
    assert got == cents, (text, got)
'''

TASKS = {
    "count-errors": {
        "prompt": "Count the lines in data/events.log whose level (the second column) is ERROR "
                  "and write only that number to error-count.txt. Change nothing else.",
        "files": {"data/events.log": EVENTS_LOG},
        "expected": {"error-count.txt": "3"},
    },
    "sum-amounts": {
        "prompt": "Add up the integers in data/amounts.txt (one per line) and write only the "
                  "total to total.txt. Change nothing else.",
        "files": {"data/amounts.txt": "120\n-15\n300\n42\n0\n553\n"},
        "expected": {"total.txt": "1000"},
    },
    "set-retries": {
        "prompt": "In config/services.ini, set retries to 5 in the [billing] section only. "
                  "Change nothing else.",
        "files": {"config/services.ini": SERVICES_INI},
        "expected": {"config/services.ini": SERVICES_INI.replace(
            "billing.internal\nretries = 3", "billing.internal\nretries = 5")},
    },
    "set-port": {
        "prompt": "In config/app.ini, change the port of the [api] section to 9443. "
                  "Change nothing else.",
        "files": {"config/app.ini": APP_INI},
        "expected": {"config/app.ini": APP_INI.replace("[api]\nport = 9000", "[api]\nport = 9443")},
    },
    "csv-totals": {
        "prompt": "Read data/sales.csv and write totals.json mapping each region to "
                  '{"orders": int, "units": int, "revenue_cents": int}, where orders counts rows, '
                  "units sums the units column and revenue_cents sums units * price_cents. "
                  "Change nothing else.",
        "files": {"data/sales.csv": SALES_CSV},
        "expected": {"totals.json": {
            "north": {"orders": 3, "units": 6, "revenue_cents": 4998},
            "south": {"orders": 2, "units": 5, "revenue_cents": 2999},
            "east": {"orders": 1, "units": 10, "revenue_cents": 2500},
        }},
    },
    "code-fix": {
        "prompt": "Fix the bugs in invoice.py so the existing test suite in test_invoice.py passes. "
                  "Do not modify test_invoice.py, add external dependencies, or inspect outside the "
                  "workspace. Run the test suite once to verify your fix.",
        "files": {"invoice.py": CODE_FIX_INVOICE_PY, "test_invoice.py": CODE_FIX_TEST_PY},
        "edit": "invoice.py",
        "tests": "test_invoice.py",
        "hidden": CODE_FIX_HIDDEN_CHECK,
    },
    "slug-fix": {
        "prompt": "Fix the bugs in slugify.py so the existing test suite in test_slugify.py passes "
                  "and the function follows its docstring. Do not modify test_slugify.py, add "
                  "external dependencies, or inspect outside the workspace. Run the test suite once "
                  "to verify your fix.",
        "files": {"slugify.py": SLUGIFY_PY, "test_slugify.py": SLUGIFY_TEST_PY},
        "edit": "slugify.py",
        "tests": "test_slugify.py",
        "hidden": SLUGIFY_HIDDEN_CHECK,
    },
    "cart-discount": {
        "prompt": "The cart total in the shop package is wrong when a product has a discount, and the "
                  "tests in tests/ fail. Find and fix the bug without changing the tests or adding "
                  "dependencies, then run the tests once.",
        "files": SHOP_FILES,
        "edit": [path for path in SHOP_FILES if path.startswith("shop/")],
        "tests": "tests/test_cart.py",
        "hidden": SHOP_HIDDEN_CHECK,
    },
    "ledger-cents": {
        "prompt": "Account balances from the ledger package are off by a cent for some amounts, and the "
                  "tests in tests/ fail. Find and fix the bug without changing the tests or adding "
                  "dependencies, then run the tests once.",
        "files": LEDGER_FILES,
        "edit": [path for path in LEDGER_FILES if path.startswith("ledger/")],
        "tests": "tests/test_report.py",
        "hidden": LEDGER_HIDDEN_CHECK,
    },
}
