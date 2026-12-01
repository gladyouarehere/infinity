"""Read-only live view of a lab state directory for the dashboard's Evolution tab.

Everything here reads files the lab already writes: state.json, track.json, archive metas and each organism's
journal and src/ tree. Nothing is sent to an organism, and only 127.0.0.1 is served.
"""
import difflib
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import re
import threading
from urllib.parse import parse_qs, urlparse

HERE = Path(__file__).resolve().parent
ORGANISM_ID = re.compile(r"g[0-9]{1,6}-[a-z]")
JOURNAL_TAIL = 3 * 1024 * 1024
FEED_ITEMS = 250
DIFF_LINES = 400
DIFF_BYTES = 256 * 1024


def _read_json(path, default=None):
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return default


def _short(value, limit):
    text = value if isinstance(value, str) else json.dumps(value, ensure_ascii=False) if value is not None else ""
    return text if len(text) <= limit else text[:limit] + "…"


def _journal_events(path):
    try:
        with open(path, "rb") as handle:
            handle.seek(0, 2)
            size = handle.tell()
            handle.seek(max(0, size - JOURNAL_TAIL))
            data = handle.read()
    except OSError:
        return []
    lines = data.split(b"\n")[:-1]  # LF commits an event, including while the journal is being written
    if size > JOURNAL_TAIL:
        lines = lines[1:]  # the first line is cut
    events = []
    for line in lines:
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if isinstance(event, dict):
            events.append(event)
    return events


_USAGE_CACHE = {}  # journal path -> (inode, offset, totals): reads only what was appended since the last poll
_USAGE_LOCK = threading.Lock()


def _number(value):
    return value if type(value) in (int, float) and value >= 0 else 0


def usage_totals(workspace):
    """Model calls and tokens an organism used so far, with OpenCode's list price and what its subscription paid."""
    path = Path(workspace) / ".infinity" / "journal.jsonl"
    try:
        stat = path.stat()
    except OSError:
        return None
    with _USAGE_LOCK:
        inode, offset, totals = _USAGE_CACHE.get(path, (None, 0, None))
        if inode != stat.st_ino or stat.st_size < offset or totals is None:
            offset, totals = 0, {"calls": 0, "input": 0, "cached": 0, "output": 0, "reasoning": 0, "total": 0,
                                 "list_usd": 0.0, "paid_usd": 0.0, "priced": False}
        try:
            with open(path, "rb") as handle:
                handle.seek(offset)
                data = handle.read()
        except OSError:
            return totals
        end = data.rfind(b"\n") + 1  # a line still being written is read next time
        for line in data[:end].split(b"\n"):
            if b'"model.usage"' not in line:
                continue
            try:
                event = json.loads(line)
            except ValueError:
                continue
            if not isinstance(event, dict) or event.get("event") != "model.usage":
                continue
            usage = event.get("usage")
            if not isinstance(usage, dict):
                continue
            details = usage.get("prompt_tokens_details") or {}
            reasoning = usage.get("completion_tokens_details") or {}
            totals["calls"] += 1
            totals["input"] += _number(usage.get("prompt_tokens"))
            totals["cached"] += _number(details.get("cached_tokens") if isinstance(details, dict) else 0)
            totals["output"] += _number(usage.get("completion_tokens"))
            totals["reasoning"] += _number(reasoning.get("reasoning_tokens") if isinstance(reasoning, dict) else 0)
            totals["total"] += _number(usage.get("total_tokens"))
            billing = usage.get("opencode")
            if isinstance(billing, dict):
                totals["list_usd"] += _number(billing.get("list_cost"))
                totals["paid_usd"] += _number(billing.get("allowance"))
                totals["priced"] = True
            elif type(usage.get("cost")) in (int, float):
                totals["list_usd"] += _number(usage.get("cost"))
                totals["paid_usd"] += _number(usage.get("cost"))
                totals["priced"] = True
        _USAGE_CACHE[path] = (stat.st_ino, offset + end, totals)
        return dict(totals)


def feed(workspace):
    """What an organism did, as display items: tool calls (started and finished merged), replies, turn ends."""
    items, calls, typing, decided = [], {}, {}, {}
    for event in _journal_events(Path(workspace) / ".infinity" / "journal.jsonl"):
        kind, at, status = event.get("event"), event.get("timestamp"), event.get("status")
        scope = (event.get("session_id"), event.get("turn_id"), event.get("task_id") or "foreground")
        if kind == "model.usage":
            usage = event.get("usage")
            if not isinstance(usage, dict):
                continue
            billing = usage.get("opencode") if isinstance(usage.get("opencode"), dict) else {}
            details = usage.get("prompt_tokens_details") if isinstance(usage.get("prompt_tokens_details"), dict) else {}
            price = billing.get("list_cost") if billing else usage.get("cost")
            decided[scope] = {"usd": price if type(price) in (int, float) else None,
                              "input": _number(usage.get("prompt_tokens")), "cached": _number(details.get("cached_tokens")),
                              "output": _number(usage.get("completion_tokens"))}
        elif kind == "assistant.delta":
            typing.setdefault(scope, []).append(event.get("text") or "")
        elif kind == "assistant.reset":
            typing.pop(scope, None)
        elif kind == "command.started":
            typing.pop(scope, None)
            model = decided.get(scope)
            item = {"kind": "call", "at": at, "tool": event.get("command") or "?", "op": event.get("op") or "",
                    "summary": _short(event.get("summary") or event.get("arguments") or "", 240), "status": "running",
                    "model": model}
            if model:
                decided[scope] = {"shared": True}
            calls[scope, event.get("call_id")] = item
            items.append(item)
        elif kind == "command.finished":
            item = calls.pop((scope, event.get("call_id")), None)
            if item is not None:
                item["status"] = status or "ok"
                item["ms"] = event.get("elapsed_ms")
                if item["status"] != "ok":
                    item["error"] = _short(event.get("result"), 300)
        elif kind == "assistant.completed" or (kind == "task.status" and status not in (None, "running")):
            model = None
            if kind == "assistant.completed" or status in ("completed", "failed", "cancelled"):
                typing.pop(scope, None)
                pending = decided.pop(scope, None)
                if pending and not pending.get("shared"):
                    model = pending
            if kind == "assistant.completed":
                items.append({"kind": "say", "at": at, "text": _short(event.get("text"), 4000), "model": model})
            else:
                items.append({"kind": "turn", "at": at, "status": status,
                              "error": _short(event.get("error"), 300), "model": model})
        elif kind == "prompt.accepted":
            items.append({"kind": "goal", "at": at, "text": _short(event.get("text"), 6000)})
        elif kind == "watcher.observation":
            items.append({"kind": "note", "at": at, "text": _short(event.get("text"), 300)})
        elif kind in ("session.opened", "process.revived", "bootstrap.restored"):
            typing.clear()
            decided.clear()
            items.append({"kind": "note", "at": at, "text": kind})
    return {"items": items[-FEED_ITEMS:], "typing": _short("".join(next(reversed(typing.values()), [])), 3000),
            "usage": usage_totals(workspace)}


def _text_files(root):
    files = {}
    if root.is_dir():
        for path in sorted(root.rglob("*")):
            if path.is_file() and not path.is_symlink():
                try:
                    files[path.relative_to(root).as_posix()] = path.read_text(encoding="utf-8")
                except (OSError, UnicodeDecodeError):
                    files[path.relative_to(root).as_posix()] = None
    return files


def source_changes(old_src, new_src, with_diff=False):
    """Files of NEW_SRC that differ from OLD_SRC, with added and removed line counts and optionally the diff."""
    old, new = _text_files(Path(old_src)), _text_files(Path(new_src))
    changes, budget = [], DIFF_BYTES
    for name in sorted(set(old) | set(new)):
        before, after = old.get(name), new.get(name)
        if before == after:
            continue
        status = "added" if name not in old else "deleted" if name not in new else "modified"
        a, b = (before or "").splitlines(), (after or "").splitlines()
        lines = list(difflib.unified_diff(a, b, f"a/{name}", f"b/{name}", lineterm="", n=2))
        added = sum(1 for line in lines if line.startswith("+") and not line.startswith("+++"))
        removed = sum(1 for line in lines if line.startswith("-") and not line.startswith("---"))
        change = {"path": name, "status": status, "added": added, "removed": removed,
                  "core": not name.startswith("extensions/") and name != "notes.md"}
        if with_diff:
            text = "\n".join(lines[:DIFF_LINES]) + ("\n… (diff cut)" if len(lines) > DIFF_LINES else "")
            change["diff"] = text[:budget]
            budget = max(0, budget - len(text))
        changes.append(change)
    return changes


def _verdict(meta):
    if not meta:
        return None
    result = {"qualified": meta.get("qualified"), "duplicate_of": meta.get("duplicate_of"),
              "measure_error": _short(meta.get("measure_error"), 300) if meta.get("measure_error") else None}
    score = meta.get("score")
    if score:
        result["check"] = {task: [stats["solved"], stats["trials"]] for task, stats in score["tasks"].items()}
    hidden = meta.get("holdout")
    if hidden:
        metric = "total_tokens" if "total_tokens" in hidden["score"] else "usd"
        result["hidden"] = {"improves": hidden["improves"], "metric": metric, "reason": hidden.get("reason"),
                            "rechecked": sorted((hidden.get("retry") or {}).get("score", {}).get("tasks", {})),
                            **{side: {"solved": hidden[key]["solved"], "trials": hidden[key]["trials"],
                                      "used": hidden[key].get(metric), "seconds": hidden[key].get("seconds")}
                               for side, key in (("body", "score"), ("champion", "champion"))}}
    return result


def evolution(state_dir, snapshot):
    """Everything the Evolution tab shows, from the lab's own files."""
    state_dir = Path(state_dir)
    track = _read_json(state_dir / "track.json", {}) or {}
    organisms = list(snapshot.get("organisms") or [])
    if not organisms:  # between growth phases: the latest generation's organisms from disk
        found = [path.name for path in (state_dir / "organisms").glob("g*-*") if ORGANISM_ID.fullmatch(path.name)]
        latest = max((int(name[1:].split("-")[0]) for name in found), default=None)
        for name in sorted(found):
            if int(name[1:].split("-")[0]) == latest:
                meta = _read_json(state_dir / "archive" / name / "meta.json", {}) or {}
                organisms.append({"id": name, "parent": meta.get("parent"), "generation": latest,
                                  "status": meta.get("status") or "done", "calls": meta.get("calls"),
                                  "errors": meta.get("errors"), "deaths": meta.get("deaths")})
    growing = snapshot.get("phase") in ("growing", "subscription paused: no new goals")
    view = []
    for organism in organisms:
        if not growing and organism.get("status") in ("working", "starting", "idle", "hung", "quota"):
            organism = {**organism, "status": "stopped"}  # its growth phase is over; nothing runs any more
        oid = organism.get("id")
        if not isinstance(oid, str) or not ORGANISM_ID.fullmatch(oid):
            continue
        workspace = state_dir / "organisms" / oid / "workspace"
        parent = organism.get("parent")
        changes = (source_changes(state_dir / "archive" / parent / "src", workspace / "src")
                   if isinstance(parent, str) and (ORGANISM_ID.fullmatch(parent) or parent == "seed") else [])
        view.append({key: organism.get(key) for key in ("id", "parent", "generation", "status", "calls", "errors",
                                                        "deaths", "quiet_seconds", "model", "usage", "stats")}
                    | {"changes": changes, "verdict": _verdict(_read_json(state_dir / "archive" / oid / "meta.json"))})
    try:
        from tracks import TRACKS  # noqa: PLC0415  (the lab directory is on the path)
        levels = [{"name": level.name, "title": level.title} for level in TRACKS.get(track.get("track"), ())]
    except ImportError:
        levels = []
    return {"phase": snapshot.get("phase"), "generation": snapshot.get("generation"),
            "champion": snapshot.get("champion"), "settings": snapshot.get("settings"),
            "subscription": snapshot.get("subscription"), "updated": snapshot.get("updated"),
            "minutes": snapshot.get("minutes"), "grown_seconds": snapshot.get("grown_seconds"),
            "track": {"name": track.get("track"), "levels": levels, "level": track.get("level"),
                      "mastered": track.get("mastered") or [], "contest": track.get("contest"),
                      "start": track.get("start"), "history": (track.get("history") or [])[-40:]},
            "organisms": view}


def serve(state_dir, port, snapshot):
    """The dashboard and its JSON on 127.0.0.1. SNAPSHOT returns the lab's current state as a dict."""
    page = (HERE / "dashboard.html").read_bytes()
    state_dir = Path(state_dir)

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            url = urlparse(self.path)
            query = {key: values[0] for key, values in parse_qs(url.query).items()}
            oid = query.get("id", "")
            body, kind = None, "application/json"
            if url.path in ("/", "/index.html"):
                body, kind = page, "text/html; charset=utf-8"
            elif url.path == "/api/lab":
                body = json.dumps(snapshot()).encode()
            elif url.path == "/api/evolution":
                body = json.dumps(evolution(state_dir, snapshot())).encode()
            elif url.path == "/api/feed" and ORGANISM_ID.fullmatch(oid):
                body = json.dumps(feed(state_dir / "organisms" / oid / "workspace")).encode()
            elif url.path == "/api/diff" and ORGANISM_ID.fullmatch(oid):
                meta = _read_json(state_dir / "archive" / oid / "meta.json", {}) or {}
                parent = query.get("parent") or meta.get("parent") or ""
                if ORGANISM_ID.fullmatch(parent) or parent == "seed":
                    body = json.dumps(source_changes(state_dir / "archive" / parent / "src",
                                                     state_dir / "organisms" / oid / "workspace" / "src",
                                                     with_diff=True)).encode()
            if body is None:
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server
