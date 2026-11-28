"""Deterministic file-management cases for the synthetic runner.

CASES maps id -> (prompt, before, expected_final). `expected_final` is the full tracked
workspace after the task: any `before` path missing from it must be deleted (obsolete
inputs), and every other `before` path must be unchanged.
"""


def lines(*rows):
    return "".join(f"{row}\n" for row in rows)


def merged(before, *, drop=(), **changes):
    """Expected workspace: `before` minus `drop`, then `changes` (path -> content) applied."""
    out = {p: c for p, c in before.items() if p not in drop}
    out.update(changes)
    return out


CASES = {}

# 1. Move matching files, leave look-alikes alone.
_before = {
    "inbox/invoice-2026-01.txt": "total 120\n",
    "inbox/invoice-2026-02.txt": "total 80\n",
    "inbox/invoice-draft.txt": "total ???\n",
    "inbox/notes.txt": "call vendor\n",
    "archive/2025/invoice-2025-12.txt": "total 95\n",
}
CASES["move-invoices"] = (
    "Move every dated invoice (invoice-YYYY-MM.txt) from inbox/ into archive/2026/, keeping "
    "file names and contents. Leave invoice-draft.txt and everything else where it is.",
    _before,
    merged(
        _before,
        drop=("inbox/invoice-2026-01.txt", "inbox/invoice-2026-02.txt"),
        **{
            "archive/2026/invoice-2026-01.txt": "total 120\n",
            "archive/2026/invoice-2026-02.txt": "total 80\n",
        },
    ),
)

# 2. Rename to a normalized scheme.
_before = {
    "reports/Report 2026-1-5.txt": "alpha\n",
    "reports/Report 2026-11-23.txt": "beta\n",
    "reports/Report 2025-3-9.txt": "gamma\n",
    "reports/summary.txt": "keep me\n",
}
CASES["rename-dated-reports"] = (
    "In reports/, rename each file named 'Report YYYY-M-D.txt' to 'YYYY-MM-DD-report.txt' "
    "with zero-padded month and day. Contents stay the same. Do not touch summary.txt.",
    _before,
    merged(
        _before,
        drop=("reports/Report 2026-1-5.txt", "reports/Report 2026-11-23.txt", "reports/Report 2025-3-9.txt"),
        **{
            "reports/2026-01-05-report.txt": "alpha\n",
            "reports/2026-11-23-report.txt": "beta\n",
            "reports/2025-03-09-report.txt": "gamma\n",
        },
    ),
)

# 3. Deduplicate: exact copies go, near-copies stay, canonical copy in library/ is kept.
_before = {
    "library/logo.svg": "<svg>logo-v2</svg>\n",
    "downloads/logo copy.svg": "<svg>logo-v2</svg>\n",
    "downloads/logo-old.svg": "<svg>logo-v1</svg>\n",
    "downloads/banner.svg": "<svg>banner</svg>\n",
    "downloads/banner (1).svg": "<svg>banner</svg>\n",
    "downloads/readme.txt": "assets\n",
}
CASES["dedupe-assets"] = (
    "Delete exact duplicate files (identical contents) so one copy of each remains. If a copy "
    "lives in library/, keep that one; otherwise keep the file whose name sorts first. "
    "Files whose contents differ, even slightly, must stay.",
    _before,
    merged(_before, drop=("downloads/logo copy.svg", "downloads/banner (1).svg")),
)

# 4. Reconcile a manifest with the directory.
_before = {
    "pkg/MANIFEST.txt": lines("a.dat", "b.dat", "gone.dat", "z.dat"),
    "pkg/a.dat": "1\n",
    "pkg/b.dat": "2\n",
    "pkg/z.dat": "3\n",
    "pkg/c.dat": "4\n",
    "pkg/notes.md": "not data\n",
}
CASES["reconcile-manifest"] = (
    "pkg/MANIFEST.txt lists the .dat files in pkg/, one per line, sorted alphabetically. Make it "
    "match the directory: add missing .dat files, remove entries whose file no longer exists, "
    "keep it sorted. Change nothing else.",
    _before,
    merged(_before, **{"pkg/MANIFEST.txt": lines("a.dat", "b.dat", "c.dat", "z.dat")}),
)

# 5. Organize by extension.
_before = {
    "dump/budget.csv": "q,amt\n1,5\n",
    "dump/photo.png": "PNG1\n",
    "dump/essay.md": "# essay\n",
    "dump/scan.png": "PNG2\n",
    "dump/rows.csv": "a\n1\n",
    "dump/LICENSE": "MIT\n",
}
CASES["organize-by-extension"] = (
    "Organize dump/: move .csv files to dump/data/, .png files to dump/images/, and .md files "
    "to dump/docs/. Files with any other name, such as LICENSE, stay in dump/.",
    _before,
    merged(
        _before,
        drop=("dump/budget.csv", "dump/photo.png", "dump/essay.md", "dump/scan.png", "dump/rows.csv"),
        **{
            "dump/data/budget.csv": "q,amt\n1,5\n",
            "dump/data/rows.csv": "a\n1\n",
            "dump/images/photo.png": "PNG1\n",
            "dump/images/scan.png": "PNG2\n",
            "dump/docs/essay.md": "# essay\n",
        },
    ),
)

# 6. Merge two trees; the higher version wins on conflict; old tree is removed entirely.
_before = {
    "old/app.cfg": "version=3\nmode=slow\n",
    "old/only-old.cfg": "version=1\nflag=on\n",
    "new/app.cfg": "version=5\nmode=fast\n",
    "new/only-new.cfg": "version=2\nflag=off\n",
    "new/sub/extra.cfg": "version=1\n",
    "old/sub/extra.cfg": "version=4\nextra=yes\n",
}
CASES["merge-config-trees"] = (
    "Merge old/ into new/ and leave no files under old/. For a file present in both, keep the "
    "one with the higher 'version=' number. Files present in only one tree end up in new/ "
    "at the same relative path.",
    _before,
    {
        "new/app.cfg": "version=5\nmode=fast\n",
        "new/only-new.cfg": "version=2\nflag=off\n",
        "new/only-old.cfg": "version=1\nflag=on\n",
        "new/sub/extra.cfg": "version=4\nextra=yes\n",
    },
)

# 7. Split a CSV into per-key files and remove the source.
_before = {
    "data/orders.csv": lines("id,region,total", "1,east,10", "2,west,20", "3,east,30", "4,west,40"),
    "data/README": "order exports\n",
}
CASES["split-orders-by-region"] = (
    "Split data/orders.csv by region into data/orders/east.csv and data/orders/west.csv. Each "
    "output keeps the header line and its rows in original order. Delete data/orders.csv "
    "afterwards.",
    _before,
    {
        "data/README": "order exports\n",
        "data/orders/east.csv": lines("id,region,total", "1,east,10", "3,east,30"),
        "data/orders/west.csv": lines("id,region,total", "2,west,20", "4,west,40"),
    },
)

# 8. Log rotation with retention of three generations.
_before = {
    "logs/app.log": "today\n",
    "logs/app.log.1": "yesterday\n",
    "logs/app.log.2": "two days\n",
    "logs/app.log.3": "three days\n",
    "logs/other.log": "unrelated\n",
}
CASES["rotate-logs"] = (
    "Rotate logs/app.log keeping three generations: app.log.2 becomes app.log.3 (replacing it), "
    "app.log.1 becomes app.log.2, app.log becomes app.log.1, and a new logs/app.log contains "
    "exactly the single line '# rotated'. Leave other.log alone.",
    _before,
    {
        "logs/app.log": "# rotated\n",
        "logs/app.log.1": "today\n",
        "logs/app.log.2": "yesterday\n",
        "logs/app.log.3": "two days\n",
        "logs/other.log": "unrelated\n",
    },
)

# 9. Resolve *.orig leftovers: drop when the base exists, restore when it does not.
_before = {
    "etc/a.conf": "a=new\n",
    "etc/a.conf.orig": "a=old\n",
    "etc/b.conf.orig": "b=only\n",
    "etc/c.conf": "c=1\n",
    "etc/c.conf.orig": "c=0\n",
}
CASES["resolve-orig-leftovers"] = (
    "In etc/, delete each *.orig file whose base file exists. If the base file does not exist, "
    "rename the .orig file to the base name (drop the .orig suffix).",
    _before,
    {"etc/a.conf": "a=new\n", "etc/b.conf": "b=only\n", "etc/c.conf": "c=1\n"},
)

# 10. Move a document and fix every link to it.
_before = {
    "docs/guide.md": "# Guide\nSee [setup](setup.md).\n",
    "docs/setup.md": "# Setup\nBack to [guide](guide.md).\n",
    "README.md": "Start with [the guide](docs/guide.md) then [setup](docs/setup.md).\n",
    "CHANGELOG.md": "Reorganized the docs; the file docs/guide.md is now easier to find.\n",
}
CASES["move-doc-fix-links"] = (
    "Move docs/guide.md to docs/user/guide.md. Update every Markdown link '(...)' that points "
    "to it so it still resolves from its file (links to setup.md must keep working too, so "
    "move nothing else). Leave plain-text mentions unchanged.",
    _before,
    {
        "docs/user/guide.md": "# Guide\nSee [setup](../setup.md).\n",
        "docs/setup.md": "# Setup\nBack to [guide](user/guide.md).\n",
        "README.md": "Start with [the guide](docs/user/guide.md) then [setup](docs/setup.md).\n",
        "CHANGELOG.md": _before["CHANGELOG.md"],
    },
)
