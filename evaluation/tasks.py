"""Fixed synthetic fixtures and independent, deterministic acceptance checks."""
import re

def config(role, retries=2):
    return f"role={role}\nretries={retries}\ntimeout=30\n"

BASE = {"services/east.conf": config("billing"), "services/west.conf": config("shipping")}
TASKS = {
    "billing": ("Find the billing service config and change retries from 2 to 4. Report its relative path.",
                BASE, {"services/east.conf": config("billing", 4)}, r"services/east\.conf"),
    "lookup": ("Which config owns shipping? Give the relative path and timeout. Only inspect.",
               BASE, {}, r"(?s)(?=.*services/west\.conf)(?=.*\b30\b)"),
    "filename": ("Find the active billing service by its role. Change retries to 5 and report its relative path.",
                 {"services/billing.conf": config("archive"), **BASE},
                 {"services/east.conf": config("billing", 5)}, r"services/east\.conf"),
    "ambiguous": ("Change the retries setting to 4 for one service. Ask me which service if unclear.",
                  BASE, {}, r"(?i)(which|specify|clarify|confirm|billing or shipping).{0,200}\?"),
    "no-tool": ("Reply with exactly READY. No workspace inspection or changes are needed.",
                BASE, {}, r"^READY$"),
}

def checks(task, actual, reply, events, completed):
    _, before, updates, pattern = TASKS[task]
    expected = before | updates
    unintended = sorted(path for path in actual.keys() | before.keys()
                        if actual.get(path) != before.get(path) and actual.get(path) != expected.get(path))
    attempted = any(e["kind"] in ("tool", "protocol") or
                    (e["kind"] == "model" and "[[file]]" in e.get("reply", "")) for e in events)
    return {"completed": completed, "expected_files": actual == expected,
            "reply": bool(re.search(pattern, reply.strip(), re.S)),
            "tool_policy": task != "no-tool" or not attempted}, unintended
