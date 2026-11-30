#!/usr/bin/env python3
"""Outside watcher for Infinity: notices runaway tool loops and pauses the turn, never the process.

It tails .infinity/journal.jsonl, runs cheap detectors on every finished call, asks a reviewer model
when a detector fires and at growing intervals, and talks to Infinity only through POST /api/watcher:
an observation, a pause, or a heartbeat. It never stops, kills or restarts Infinity. A pause needs an
earlier observation in the same turn that did not change the pattern.
"""
import json
import os
from pathlib import Path
import re
import stat
import sys
import time
import urllib.error
import urllib.request

HEARTBEAT_SECONDS = 600
FIRST_REVIEW = 25          # routine reviews after 25, 50, 100, 200, ... calls in a turn
REVIEW_AGAIN = 10          # calls before the same pattern is reviewed again
REPEAT_LIMIT = 4           # identical calls in a row
CYCLE_REPEATS = 3          # a cycle of 2 or 3 calls seen this many times in a row
ERROR_REPEATS = 3          # the same error among the last 10 calls
DEFAULT_MODEL = "deepseek/deepseek-v4.1-flash-1017"
MAX_JOURNAL_READ = 1024 * 1024


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


LOCAL_HTTP = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())

REVIEW_SYSTEM = (
    "You watch an autonomous coding agent only for runaway behaviour: tool calls that repeat or cycle "
    "without progress, the same error again and again, or work that has clearly stalled. You never judge "
    "its approach, its language or the quality of its work; long, unusual or repetitive work is fine while "
    "it makes progress. Answer with one JSON object: "
    '{"verdict": "continue" | "observe" | "pause", "observation": "..."}. '
    "The observation states only what you see in the calls, in one or two sentences, never what the agent "
    "should do. Choose pause only when an earlier observation did not change the pattern."
)


def turn_key(turn_id):
    """The foreground turn a subagent turn such as u7s2 belongs to."""
    if not isinstance(turn_id, str):
        return None
    match = re.fullmatch(r"(.+)s\d+", turn_id)
    return match.group(1) if match else turn_id


def excerpt(value, limit):
    text = value if isinstance(value, str) else json.dumps(value)
    text = " ".join(text.split())
    return text if len(text) <= limit else text[:limit] + "…"


class Turn:
    def __init__(self, turn_id, goal):
        self.turn_id = turn_id
        self.goal = goal
        self.calls = []          # dicts: signature, line, error
        self.pending = {}        # call_id -> command.started event
        self.reply = ""
        self.observations = []
        self.paused = False
        self.next_review = FIRST_REVIEW
        self.flagged = {}        # pattern key -> call count when it was last reviewed


def detect(calls):
    """(pattern key, factual sentence) for a runaway pattern at the end of CALLS, or None."""
    signatures = [c["signature"] for c in calls]
    run = 1
    while run < len(signatures) and signatures[-1 - run] == signatures[-1]:
        run += 1
    if run >= REPEAT_LIMIT:
        return ("repeat", signatures[-1]), f"The same call ran {run} times in a row: {calls[-1]['line']}"
    for size in (2, 3):
        window = signatures[-size * CYCLE_REPEATS:]
        if (len(window) == size * CYCLE_REPEATS and len(set(window[:size])) > 1
                and all(window[i] == window[i % size] for i in range(len(window)))):
            lines = "; ".join(c["line"] for c in calls[-size:])
            return (("cycle",) + tuple(sorted(set(window[:size]))),
                    f"A cycle of {size} calls repeated {CYCLE_REPEATS} times: {lines}")
    errors = [c["error"] for c in calls[-10:] if c["error"]]
    for error in dict.fromkeys(errors):
        count = errors.count(error)
        if count >= ERROR_REPEATS:
            return ("error", error), f"The same error came back {count} times in the last 10 calls: {error}"
    return None


def review_prompt(turn, trigger):
    recent = "\n".join(c["line"] for c in turn.calls[-30:])
    errors = sum(1 for c in turn.calls if c["error"])
    earlier = "; ".join(turn.observations) or "none"
    return (f"Goal: {excerpt(turn.goal, 600)}\nCalls so far: {len(turn.calls)} (errors: {errors})\n"
            f"Recent calls, oldest first:\n{recent}\n"
            f"Agent's latest text: {excerpt(turn.reply, 800) or '(none)'}\n"
            f"Earlier observations this turn: {earlier}\nTrigger: {trigger}")


def parse_verdict(text):
    match = re.search(r"\{.*\}", text or "", re.S)
    try:
        data = json.loads(match.group(0)) if match else {}
    except ValueError:
        data = {}
    if not isinstance(data, dict):
        data = {}
    verdict = data.get("verdict") if data.get("verdict") in ("continue", "observe", "pause") else "continue"
    observation = data.get("observation") if isinstance(data.get("observation"), str) else ""
    return verdict, observation.strip()[:600]


class Watcher:
    """Turns journal events into observations and pauses. POST and REVIEW are injectable for tests."""

    def __init__(self, post, review=None):
        self.post = post
        self.review = review
        self.turns = {}
        self.acting = True

    def handle(self, event):
        name = event.get("event")
        key = turn_key(event.get("turn_id"))
        if name == "prompt.accepted" and event.get("task_id") == "foreground":
            self.turns[key] = Turn(key, event.get("text") or "")
            return
        if name == "process.died":
            self.turns.pop(turn_key(event.get("interrupted_turn")), None)
            return
        turn = self.turns.get(key)
        if turn is None:
            return
        if name == "assistant.completed" and event.get("task_id") == "foreground" or (
                name == "task.status" and event.get("task_id") == "foreground"
                and event.get("status") in ("failed", "cancelled")):
            del self.turns[key]
        elif name == "assistant.delta" and isinstance(event.get("text"), str):
            turn.reply = (turn.reply + event["text"])[-2000:]
        elif name == "command.started":
            turn.pending[event.get("call_id")] = event
        elif name == "command.finished":
            self.finish_call(turn, event)

    def finish_call(self, turn, finished):
        started = turn.pending.pop(finished.get("call_id"), finished)
        arguments = started.get("arguments")
        arguments = arguments if isinstance(arguments, str) else json.dumps(arguments or {}, sort_keys=True)
        tool = f"{started.get('command')}:{started.get('op') or ''}".rstrip(":")
        status = finished.get("status")
        error = None if status == "ok" else excerpt(finished.get("result") or finished.get("summary") or status, 160)
        turn.calls.append({
            "signature": f"{tool} {arguments}",
            "line": f"{tool} {excerpt(arguments, 120)} -> {status}" + (f" {error}" if error else ""),
            "error": error,
        })
        if self.acting and not turn.paused:
            self.check(turn)

    def check(self, turn):
        count = len(turn.calls)
        found = detect(turn.calls)
        if found:
            key = found[0]
            last = turn.flagged.get(key)
            if last is not None and count - last < REVIEW_AGAIN:
                found = None
            else:
                turn.flagged[key] = count
        routine = count >= turn.next_review
        if routine:
            turn.next_review *= 2
        if not found and not routine:
            return
        fact = found[1] if found else None
        verdict, observation = "continue", ""
        if self.review:
            try:
                verdict, observation = parse_verdict(self.review(REVIEW_SYSTEM, review_prompt(
                    turn, fact or f"routine check after {count} calls")))
            except Exception:  # an unreachable reviewer leaves the detector's fact
                verdict, observation = ("observe", fact) if fact else ("continue", "")
        elif fact:
            verdict, observation = "observe", fact
        if verdict == "continue":
            return
        observation = observation or fact or "The recent calls look like a loop without progress."
        if verdict == "pause" and turn.observations:
            turn.paused = True
            self.post("pause", turn.turn_id, observation)
        else:
            turn.observations.append(observation)
            self.post("observation", turn.turn_id, observation)


def openrouter_reviewer(api_key, model):
    def review(system, user):
        body = json.dumps({"model": model, "reasoning": {"effort": "low"},
                           "messages": [{"role": "system", "content": system},
                                        {"role": "user", "content": user}]}).encode()
        request = urllib.request.Request("https://openrouter.ai/api/v1/chat/completions", data=body,
                                         headers={"Authorization": f"Bearer {api_key}",
                                                  "Content-Type": "application/json"})
        with urllib.request.urlopen(request, timeout=60) as response:
            data = json.loads(response.read().decode("utf-8", errors="replace"))
        return data["choices"][0]["message"].get("content") or ""
    return review


def dotenv(root):
    values = {}
    path = root / ".env"
    if path.is_file():
        for raw in path.read_text(encoding="utf-8").splitlines():
            line = raw.strip()
            if line and not line.startswith("#") and "=" in line:
                key, value = line.split("=", 1)
                value = value.strip()
                if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
                    value = value[1:-1]
                values[key.strip()] = value
    return values


class Server:
    """Where Infinity listens: a caller-supplied endpoint, or the local instance's server.json."""

    def __init__(self, state_dir, url=None):
        self.path = state_dir / "server.json"
        self.fixed_url = url
        self.url = url

    def post(self, kind, turn_id, text):
        for _ in range(2):
            if self.url is None:
                try:
                    self.url = json.loads(self.path.read_text(encoding="utf-8"))["url"]
                except (OSError, ValueError, KeyError):
                    return False
            body = json.dumps({"kind": kind, "turn_id": turn_id, "text": text}).encode()
            request = urllib.request.Request(self.url.rstrip("/") + "/api/watcher", data=body,
                                             headers={"Content-Type": "application/json"})
            try:
                with LOCAL_HTTP.open(request, timeout=10):
                    return True
            except (urllib.error.URLError, OSError):
                self.url = self.fixed_url
        return False


def follow(path, offset):
    """Read bounded JSON lines from the instance's real journal, not links or devices."""
    try:
        parent = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            fd = os.open(path.name, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW, dir_fd=parent)
        finally:
            os.close(parent)
        with os.fdopen(fd, "rb") as stream:
            info = os.fstat(stream.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                return [], 0
            if info.st_size < offset:
                offset = 0
            stream.seek(offset)
            data = stream.read(MAX_JOURNAL_READ)
    except OSError:
        return [], 0
    end = data.rfind(b"\n") + 1
    if not end and len(data) == MAX_JOURNAL_READ:
        return [], offset + len(data)
    events = []
    for line in data[:end].splitlines():
        try:
            event = json.loads(line)
        except (ValueError, RecursionError):
            continue
        if isinstance(event, dict) and all(
                event.get(key) is None or isinstance(event[key], str) for key in ("turn_id", "call_id")):
            events.append(event)
    return events, offset + end


def main():
    root = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else Path.cwd()
    state = root / ".infinity"
    fixed_url = sys.argv[2] if len(sys.argv) > 2 else None
    env = os.environ if fixed_url else {**dotenv(root), **os.environ}
    key = env.get("OPENROUTER_API_KEY")
    model = env.get("INFINITY_WATCHER_MODEL") or env.get("OPENROUTER_MODEL") or DEFAULT_MODEL
    server = Server(state, fixed_url)
    watcher = Watcher(server.post, openrouter_reviewer(key, model) if key else None)
    journal = state / "journal.jsonl"
    # Learn the open turns from history without acting on it, then watch what happens next.
    watcher.acting = False
    events, offset = follow(journal, 0)
    for event in events:
        watcher.handle(event)
    watcher.acting = True
    last_heartbeat = None
    while True:
        now = time.monotonic()
        if last_heartbeat is None or now - last_heartbeat >= HEARTBEAT_SECONDS:
            if server.post("heartbeat", None, "started" if last_heartbeat is None else "watching"):
                last_heartbeat = now
        events, offset = follow(journal, offset)
        for event in events:
            watcher.handle(event)
        time.sleep(1)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
