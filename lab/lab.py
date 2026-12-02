#!/usr/bin/env python3
"""Grow Infinity bodies in containers and challenge the last verified champion.

Only src/ is inherited. Journals and other workspace files start fresh. This program
dispatches goals, watches progress and runs isolated, paired grading trials.

    python3 lab/lab.py --state-dir .lab/haiku run --track data --generations 20   # Claude subscription, Haiku 5.5
    python3 lab/lab.py run [--population 2] [--minutes 30]    # manual suite mode; dashboard on http://127.0.0.1:8199/
    python3 lab/lab.py status                                 # the dashboard's JSON
    python3 lab/lab.py stop                                   # remove leftover lab containers
"""
import argparse
from contextlib import ExitStack
import fcntl
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import secrets
import shutil
from socketserver import BaseRequestHandler, ThreadingTCPServer
import signal
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(ROOT / "evaluation"))
sys.path.insert(0, str(ROOT / "watcher"))
from claude_relay import GROWTH_LIMITS, SUBSCRIPTION, ClaudeLogin, ClaudeQuotaError, ClaudeRelayError, claude_socket
from codex_relay import CodexQuotaError, CodexRelayError, codex_socket, quota_reset
from sandbox import GROWTH_RELAY, RELAY_SOCKET, _relay as provider_relay
from genome import checked_id, copy_genome, copy_verified, export_genome, import_genome, read_record, snapshot_workspace
from measurement import (compare_genomes, csv_fixture, failure_note, measurement_spec, meets, seed_growth_goal,
                         suite_cases)
from track_measure import measure_track
import live
from tracks import TRACKS, holdout_cases, holdout_spec, track_spec, track_stages
from watcher import LOCAL_HTTP, dotenv, excerpt, follow, turn_key

LAB = ROOT / ".lab"
BACKUPS = HERE / "genomes"
IMAGE = "infinity-organism"
LABEL = "infinity-lab"
FIRST_PORT = 8200
CONTAINER_PORT = 9000
NOT_INHERITED = (".tickets", "evaluation", "lab", "watcher")  # the grader, tickets and the lab stay out of the organisms' world
QUOTA_TEXT = re.compile(r"usage limit|rate limit|limit reached|hit your limit|out of (extra )?usage", re.I)
QUOTA_FALLBACK_SECONDS = 900
MAX_QUOTA_WAIT_MINUTES = 300  # sleep through the short subscription window; a longer one belongs to the user too
TRACK_TRIALS = 5              # inputs of the current level; failures end a check early, so passing is the costly case
TRACK_MINUTES = 5             # active growth time shared by the cohort, independent of the level
REGRESSION_TRIALS = 2         # inputs of each mastered level; one must pass, the second only runs after a failure
INHERITANCE_FACT = "In this lab your children inherit only your src/ tree. They start with a fresh workspace and journal."
CLAUDE_GROWTH = ("claude-sonnet-5-5", "medium")  # organisms change the body; grading keeps the measured preset
CLAUDE_EFFORTS = ("low", "medium", "high", "xhigh", "max")
CODEX_GROWTH = ("gpt-6-luna", "max")  # organisms change the body; grading keeps the measured preset
CODEX_EFFORTS = ("low", "medium", "high", "xhigh", "max", "ultra")
OPENCODE_GROWTH = ("deepseek-v4.1-flash", "max")  # the OpenCode Go subscription
OPENCODE_EFFORTS = ("low", "medium", "high", "max")
OPENCODE_KEY = "OPENCODE_GO_API_KEY"  # in the environment or the repository's git-ignored .env; stays on the host
FAILURE_CASES = 4  # unsolved check inputs handed to the next generation as reproducible cases


def atomic_write_json(path, value):
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(value, indent=1), encoding="utf-8")
    tmp.replace(path)


def docker(*args, check=False, timeout=120):
    return subprocess.run(["docker", *args], capture_output=True, text=True, check=check, timeout=timeout)


def lab_label(directory):
    return LABEL if directory == LAB else f"{LABEL}-{sha256(os.fsencode(directory)).hexdigest()[:12]}"


def prepare_state(directory):
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    if directory == LAB:  # Existing lineages predate the ownership marker.
        return
    marker = directory / ".infinity-lab-state"
    if marker.is_file() and not marker.is_symlink():
        return
    if any(directory.iterdir()):
        raise ValueError(f"refusing to use a nonempty directory that is not lab state: {directory}")
    marker.touch(exist_ok=True)


def open_organism_proxy(stack, container):
    """Expose the container's local viewer without giving it a network interface."""
    class Forward(BaseRequestHandler):
        def handle(self):
            subprocess.run(
                ["docker", "exec", "-i", container, "/usr/bin/socat", "-", f"TCP:127.0.0.1:{CONTAINER_PORT}"],
                stdin=self.request, stdout=self.request, stderr=subprocess.DEVNULL)

    server = stack.enter_context(ThreadingTCPServer(("127.0.0.1", 0), Forward))
    server.daemon_threads = True
    thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True)
    thread.start()
    stack.callback(server.shutdown)
    return server.server_address[1]


# ---------------------------------------------------------------- journal

class JournalView:
    """What one organism's journal says about it, read incrementally."""

    def __init__(self, path):
        self.path, self.offset = path, 0
        self.turn = None        # open foreground turn
        self.last_turn = None   # last finished foreground turn, with ok, error and ended (Unix seconds)
        self.usage = {"answers": 0, "prompt_tokens": 0, "cached_tokens": 0, "completion_tokens": 0, "cost": 0.0}
        self.window = None      # latest subscription window state reported by the provider
        self.window_seen = 0.0
        self.model = None
        self.calls = self.errors = self.deaths = self.observations = 0
        self.recent = []
        self.pending = {}
        self.last_activity = 0.0  # generation time, excluding quota pauses
        self.accepted = 0       # foreground turns accepted so far; a goal belongs to a later one

    def poll(self):
        events, self.offset = follow(self.path, self.offset)
        for event in events:
            self.handle(event)
        return any(event.get("event") not in ("watcher.heartbeat", "watcher.observation", "watcher.pause")
                   for event in events)

    def handle(self, e):
        name, foreground = e.get("event"), e.get("task_id") == "foreground"
        if name == "prompt.accepted" and foreground:
            self.accepted += 1
            timestamp, text = e.get("timestamp"), e.get("text")
            self.turn = {"id": e.get("turn_id"), "text": text if isinstance(text, str) else "",
                         "calls": 0, "errors": 0,
                         "started": timestamp if type(timestamp) in (int, float)
                         and 0 < timestamp <= time.time() else None, "seq": self.accepted}
            if isinstance(e.get("model"), str):
                self.model = e["model"]
        elif self.turn and foreground and e.get("turn_id") == self.turn["id"] and (
                name == "assistant.completed"
                or name == "task.status" and e.get("status") in ("failed", "cancelled")):
            ok = name == "assistant.completed"
            self.last_turn = dict(self.turn, ok=ok, ended=time.time(),
                                  error=None if ok else str(e.get("error") or e.get("reason") or e.get("status")))
            self.turn = None
        elif name == "command.started":
            self.pending[e.get("call_id")] = (f"{e.get('command')}:{e.get('op') or ''}".rstrip(":")
                                              + " " + excerpt(e.get("arguments") or "", 160))
        elif name == "command.finished":
            ok = e.get("status") == "ok"
            self.calls += 1
            self.errors += not ok
            if self.turn and turn_key(e.get("turn_id")) == self.turn["id"]:
                self.turn["calls"] += 1
                self.turn["errors"] += not ok
            self.recent = (self.recent + [{
                "turn": e.get("turn_id"), "line": self.pending.pop(e.get("call_id"), e.get("command")),
                "status": e.get("status"), "result": excerpt(e.get("summary") or e.get("result") or "", 240),
            }])[-15:]
        elif name == "model.usage":
            usage = e.get("usage") if isinstance(e.get("usage"), dict) else {}
            details = usage.get("prompt_tokens_details") if isinstance(usage.get("prompt_tokens_details"), dict) else {}
            self.usage["answers"] += 1
            for key, value in (("prompt_tokens", usage.get("prompt_tokens")), ("cached_tokens", details.get("cached_tokens")),
                               ("completion_tokens", usage.get("completion_tokens")), ("cost", usage.get("cost"))):
                if type(value) in (int, float) and 0 <= value <= 2 ** 53:
                    self.usage[key] += value
            if isinstance(usage.get("rate_limit"), dict):
                self.window = usage["rate_limit"]
                self.window_seen = time.time()
        elif name == "process.died":
            self.deaths += 1
            self.turn = None  # the interrupted turn ended with the process; a revival turn may follow
        elif name == "watcher.observation":
            self.observations += 1


def quota_block(view, now):
    """Unix second until which the subscription refuses this organism's work, or None."""
    window = view.window if isinstance(view.window, dict) else {}
    grouped = window.get("unifiedWindows")
    windows = [window]
    if isinstance(grouped, dict):
        windows.extend(w for w in grouped.values() if isinstance(w, dict))
    rejected = [w for w in windows if w.get("status") == "rejected"]
    if rejected:
        resets = (w.get("resetsAt") for w in rejected)
        until = max(r if type(r) in (int, float) and 0 < r < float("inf")
                    else view.window_seen + QUOTA_FALLBACK_SECONDS for r in resets)
        return until if until > now else None
    last = view.last_turn
    if last and not last["ok"] and QUOTA_TEXT.search(last["error"] or ""):
        until = (last["ended"] or now) + QUOTA_FALLBACK_SECONDS
        if until > now:
            return until
    return None


def window_utilization(window):
    """{'five_hour': 0.63, 'seven_day': 0.39} from a provider window report."""
    windows = (window or {}).get("unifiedWindows") if isinstance(window, dict) else None
    if not isinstance(windows, dict):
        return {}
    return {name: w["utilization"] for name, w in windows.items() if isinstance(w, dict)
            and type(w.get("utilization")) in (int, float) and 0 <= w["utilization"] <= 1}


# ---------------------------------------------------------------- organisms

class Organism:
    def __init__(self, oid, parent, generation, port, orgdir):
        self.id, self.parent, self.generation, self.port = oid, parent, generation, port
        self.orgdir, self.workspace = orgdir, orgdir / "workspace"
        self.container = f"infinity-lab-{oid}"
        self.view = JournalView(self.workspace / ".infinity" / "journal.jsonl")
        self.goal_index = 0
        self.pending_goal = None   # text posted but not yet accepted
        self.goal_turn = None      # turn id working on the current goal
        self.status = "starting"
        self.exit_code = None
        self.stats = {}
        self.watcher = None
        self.relay = None
        self.created = self.started = False
        self.seen_deaths = 0
        self.pending_seq = 0       # accepted-turn count when the pending goal was posted

    def step(self, goals, now, blocked, post):
        """Hand out the next goal once the observed foreground turn has ended."""
        view = self.view
        if view.deaths > self.seen_deaths:
            # The revival prompt hands an interrupted goal back to the organism itself.
            self.seen_deaths = view.deaths
            if self.goal_turn:  # an accepted goal; one only queued died with the process and is posted again
                self.goal_index += 1
            self.goal_turn = self.pending_goal = None
        for turn in (view.turn, view.last_turn):  # a short turn can start and end between two ticks
            if self.pending_goal and turn and turn["seq"] > self.pending_seq and turn["text"] == self.pending_goal:
                self.goal_turn, self.pending_goal = turn["id"], None
        if self.goal_turn and view.last_turn and view.last_turn["id"] == self.goal_turn:
            refused = not self.relay and not view.last_turn["ok"] and quota_block(view, now)
            self.goal_index += 0 if refused else 1
            self.goal_turn = None
        idle = view.turn is None and not self.pending_goal and not self.goal_turn
        if idle and not blocked and self.goal_index < len(goals) and post(self, goals[self.goal_index]):
            self.pending_goal, self.pending_seq = goals[self.goal_index], view.accepted
            idle = False
        self.status = ("done" if idle and self.goal_index >= len(goals) else "quota" if blocked and idle
                       else "idle" if idle else "working")

    def usage(self):
        if self.relay is None:
            return self.view.usage
        if hasattr(self.relay, "spent"):  # Claude and OpenCode report growth cost in dollars.
            return {**self.view.usage, "cost": self.relay.spent()}
        return {"total_tokens": self.relay.metrics()[0]}

    def snapshot(self, goals, now, grown_seconds):
        view = self.view
        turn = view.turn
        return {
            "id": self.id, "parent": self.parent, "generation": self.generation, "status": self.status,
            "url": f"http://127.0.0.1:{self.port}/", "exit_code": self.exit_code,
            "goal": {"index": self.goal_index, "total": len(goals),
                     "text": goals[self.goal_index] if self.goal_index < len(goals) else None},
            "turn": turn and {"id": turn["id"], "text": excerpt(turn["text"], 300), "calls": turn["calls"],
                              "errors": turn["errors"], "seconds": round(now - (turn["started"] or now), 1)},
            "last_turn": view.last_turn and {"id": view.last_turn["id"], "ok": view.last_turn["ok"],
                                             "error": excerpt(view.last_turn["error"] or "", 300)},
            "calls": view.calls, "errors": view.errors, "deaths": view.deaths,
            "observations": view.observations, "model": view.model,
            "quiet_seconds": int(grown_seconds - view.last_activity),
            "usage": self.usage(), "window": window_utilization(view.window),
            "recent_calls": view.recent, "stats": self.stats,
        }


# ---------------------------------------------------------------- genomes and selection

def efficiency_metric(score):
    return "total_tokens" if "total_tokens" in score else "usd"


def improves(candidate, baseline):
    """Require all configured trials to pass, then a solve gain or a material efficiency gain."""
    if candidate["tasks"].keys() != baseline["tasks"].keys() or any(
            candidate["tasks"][task]["trials"] != old["trials"]
            or candidate["tasks"][task]["solved"] != old["trials"]
            for task, old in baseline["tasks"].items()):
        return False
    if candidate["solved"] > baseline["solved"]:
        return True
    metric = efficiency_metric(candidate)
    used, old = candidate[metric], baseline.get(metric)
    if not candidate["solved"] or used is None or old is None:
        return False
    repeated = candidate["repeatable"]
    return (repeated.get(metric, False) and old > 0 and used <= 0.9 * old
            or repeated["seconds"] and baseline["seconds"] > 0
            and candidate["seconds"] <= 0.9 * baseline["seconds"] and used <= old)


def hidden_verdict(champion, body, retry=None, *, max_slowdown_percent=None):
    """Decide a paired comparison on the hidden tasks. A task where either side left an input unsolved ran a second
    time (RETRY: champion and body scores of that round). A side fails a task only if it left more than one of all
    its inputs unsolved, so a single flaky miss decides nothing. The body qualifies if it fails no task the champion
    passes and either passes a task the champion fails, or is cheaper or faster with the gain repeated."""
    def failed(side, again, task):
        misses = side["tasks"][task]["trials"] - side["tasks"][task]["solved"]
        if again and task in again["tasks"]:
            misses += again["tasks"][task]["trials"] - again["tasks"][task]["solved"]
        return misses > 1

    retry_champion, retry_body = retry or (None, None)
    tasks = sorted(champion["tasks"])
    lost = [task for task in tasks if failed(body, retry_body, task) and not failed(champion, retry_champion, task)]
    won = [task for task in tasks if failed(champion, retry_champion, task) and not failed(body, retry_body, task)]
    if lost:
        return {"qualified": False, "reason": "fails " + ", ".join(lost)}
    if max_slowdown_percent is not None:
        for task in tasks:
            threshold = max(2, champion["tasks"][task]["trials"] // 2 + 1)
            pairs = body["latency_pairs"][task]
            if pairs["slower"] >= threshold:
                return {"qualified": False, "reason": f"more than {max_slowdown_percent}% slower on "
                        f"{pairs['slower']} pairs of {task}",
                        "timing_feedback": f"over {max_slowdown_percent}% slower on {pairs['slower']} "
                                           "paired inputs of one hidden task"}
            if pairs["both_solved"] < threshold and not failed(champion, retry_champion, task):
                return {"qualified": False, "reason": f"insufficient paired solves on {task} for timing",
                        "timing_feedback": f"only {pairs['both_solved']} of {threshold} needed timing pairs "
                                           "on one hidden task"}
    if won:
        return {"qualified": True, "reason": "passes " + ", ".join(won) + ", which the champion fails"}
    metric = efficiency_metric(body)
    paired, previous, repeated = body["paired"], champion["paired"], body["repeatable"]
    used, old = paired[metric], previous[metric]
    cheaper = repeated[metric] and old > 0 and used <= 0.9 * old
    faster = (repeated["seconds"] and previous["seconds"] > 0
              and paired["seconds"] <= 0.9 * previous["seconds"] and used <= old)
    if cheaper or faster:
        return {"qualified": True, "reason": "repeatably " + ("cheaper" if cheaper else "faster")}
    return {"qualified": False, "reason": "not repeatably cheaper or faster"}


def _budget(value, metric):
    return "no budget figure" if value is None else f"{value:,.0f} tokens" if metric == "total_tokens" else f"${value:.5f}"


def _hidden_entry(holdout):
    """One body's hidden-task result next to the champion's, without task names or inputs."""
    score, champion = holdout["score"], holdout["champion"]
    metric = efficiency_metric(score)
    paired, previous = score["paired"], champion["paired"]
    return {"solved": score["solved"], "trials": score["trials"], "metric": metric, "used": paired[metric],
            "seconds": paired["seconds"], "champion_solved": champion["solved"], "champion_used": previous[metric],
            "champion_seconds": previous["seconds"], "paired_trials": paired["trials"],
            **({"timing_feedback": holdout["timing_feedback"]} if "timing_feedback" in holdout else {})}


def rank_key(meta):
    # Challengers of one generation share fixtures; ratios against separate, noisy incumbent runs mislead.
    score = meta["score"]
    used = score[efficiency_metric(score)]
    return -score["solved"], used if used is not None else float("inf"), score["seconds"]


def snapshot_base(target, *, track=False):
    """Track growth gets the runtime and its tests. Research notes describe hidden grading cases."""
    paths = (["--", "boot.lisp", "start.sh", "stop.sh", "gui-socket.sh", "src", "web", "desktop", "desktop.lisp",
              "infinity-live.asd", "test", "tests", "benchmark", "benchmarks"] if track else [])
    listed = subprocess.run(["git", "ls-files", "-z", *paths], cwd=ROOT, capture_output=True, check=True).stdout
    for raw in listed.split(b"\0"):
        rel = raw.decode()
        if not rel or rel.split("/", 1)[0] in NOT_INHERITED:
            continue
        source = ROOT / rel
        if source.is_file() and not source.is_symlink():
            (target / rel).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source, target / rel)


def claude_binary():
    """The real claude executable; mise puts a wrapper on PATH."""
    try:
        found = subprocess.run(["mise", "which", "claude"], capture_output=True, text=True, check=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        found = shutil.which("claude")
    if not found:
        raise SystemExit("claude was not found; log in with the Claude CLI on this machine first.")
    return str(Path(found).resolve())


# ---------------------------------------------------------------- the lab

class Lab:
    login = None  # the host's Claude Code login, for the Claude backend only
    opencode_key = None  # the OpenCode Go key, for the OpenCode backend only; stays on the host

    def __init__(self, args):
        self.args = args
        self.track = TRACKS[args.track] if args.track else None
        self.backend = args.backend
        self.state_dir = args.state_dir
        self.label = lab_label(self.state_dir)
        self.levels = [name for name in args.levels.split(",") if name] if args.levels else []
        if self.track:
            self.goals = []  # each generation's goal is written from the last measurement
            self.measurement = track_spec(args.track, args.trials, backend=self.backend)
            if args.track == "data-transfer" and not getattr(args, "holdout", False):
                raise ValueError("data-transfer requires --holdout for its paired response-time check")
            if getattr(args, "holdout", False):
                if self.backend == "openrouter":
                    raise ValueError("hidden-task comparisons require a subscription backend")
                self.measurement["holdout"] = holdout_spec(args.holdout_trials, backend=self.backend, track=args.track)
        else:
            self.goals = [line.strip() for line in Path(args.goals).read_text(encoding="utf-8").splitlines()
                          if line.strip() and not line.lstrip().startswith("#")]
            if not self.goals:
                raise ValueError("the lab needs at least one goal")
            self.goals[0] = f"{INHERITANCE_FACT}\n\n{self.goals[0]}"
            self.measurement = measurement_spec(self.levels, args.trials, csv_holdout=args.csv_holdout,
                                                backend=self.backend)
        if self.backend == "codex":
            # Growth may use another model; every child is graded with the fixed preset of the measurement.
            self.model, self.effort = args.model or CODEX_GROWTH[0], args.effort or CODEX_GROWTH[1]
            if not re.fullmatch(r"gpt-[a-z0-9.-]{1,64}", self.model) or self.effort not in CODEX_EFFORTS:
                raise ValueError(f"growth needs a full Codex model ID and one of the efforts {', '.join(CODEX_EFFORTS)}")
        elif self.backend == "opencode":
            self.model, self.effort = args.model or OPENCODE_GROWTH[0], args.effort or OPENCODE_GROWTH[1]
            if not re.fullmatch(r"[a-z0-9][a-z0-9.-]{0,63}", self.model) or self.effort not in OPENCODE_EFFORTS:
                raise ValueError(f"growth needs an OpenCode Go model ID and one of the efforts {', '.join(OPENCODE_EFFORTS)}")
        elif self.backend == "claude":
            # Growth may use a stronger model; every child is graded with the fixed preset of the measurement.
            self.model, self.effort = args.model or CLAUDE_GROWTH[0], args.effort or CLAUDE_GROWTH[1]
            if not re.fullmatch(r"claude-[a-z0-9.-]{1,64}", self.model) or self.effort not in CLAUDE_EFFORTS:
                raise ValueError(f"growth needs a full Claude model ID and one of the efforts {', '.join(CLAUDE_EFFORTS)}")
        else:
            self.model, self.effort = args.model or "sonnet", args.effort or "low"
        # Claude: the host's own login; containers get only a socket to the official binary on the host.
        self.login = (ClaudeLogin(claude_binary(), self.measurement["model"], self.measurement["reasoning"])
                      if self.backend == "claude" else None)
        SUBSCRIPTION.reserve = getattr(args, "reserve", 10) / 100
        self.track_state = None
        self.level = None
        self.archive_dir = self.state_dir / "archive"
        self.backups = BACKUPS
        self.champion = None
        self.claude_bin = None
        self.organisms = []
        self.generation = 0
        self.bred = 0  # generations grown by this process, across waits for the subscription
        self.phase = "starting"
        self.grown_seconds = 0.0
        self.blocked_until = None
        self.lock = threading.Lock()
        self.snapshot = {}
        # A subscription run's watcher uses only local detectors, never an OpenRouter reviewer.
        self.env = ({key: value for key, value in os.environ.items() if key not in ("OPENROUTER_API_KEY", OPENCODE_KEY)}
                    if self.backend in ("codex", "claude", "opencode") else {**dotenv(ROOT), **os.environ})
        # OpenCode Go: the key goes only to the host relay, never into a container or the watcher's environment.
        self.opencode_key = ((os.environ.get(OPENCODE_KEY) or dotenv(ROOT).get(OPENCODE_KEY) or "").strip()
                             if self.backend == "opencode" else None)
        if self.backend == "opencode" and not self.opencode_key:
            raise ValueError(f"the OpenCode Go backend needs {OPENCODE_KEY} in the environment or in .env")

    # archive
    def archive(self):
        metas = []
        for meta_path in sorted(self.archive_dir.glob("*/meta.json")):
            if not meta_path.parent.name.startswith("."):
                metas.append(json.loads(meta_path.read_text(encoding="utf-8")))
        return metas

    def save_meta(self, meta):
        atomic_write_json(self.archive_dir / meta["id"] / "meta.json", meta)

    @property
    def pending_grade(self):
        return self.archive_dir.parent / "pending-grade.json"

    def archived_genome(self, name):
        name = checked_id(name)
        directory = self.archive_dir / name
        if not directory.exists():
            import_genome(self.backups, self.archive_dir, name)
        meta = read_record(directory / "meta.json", name)
        copy_verified(directory / "src", meta)
        return meta

    def save_champion(self, meta):
        atomic_write_json(self.archive_dir.parent / "champion.json",
                          {"id": meta["id"], "digest": meta["digest"], "measurement": self.measurement})
        self.champion = meta

    def load_champion(self, seed):
        path = self.archive_dir.parent / "champion.json"
        if self.args.from_genome:
            meta = self.archived_genome(self.args.from_genome)
            score = meta.get("score") if meta.get("measurement") == self.measurement else None
            already_verified = (meta.get("restore_measurement") == self.measurement
                                or score and 0 < score["trials"] == score["solved"])
            if meta["digest"] != seed["digest"] and not already_verified and not self.track:
                self.phase = f"verifying archived genome {meta['id']}"
                self.publish()
                _, candidate = self.measure("seed", meta["id"], self.case_plan())
                if not candidate["trials"] or candidate["solved"] != candidate["trials"]:
                    raise ValueError(f"archived genome {meta['id']} did not pass the current grading suite")
                meta["restore_measurement"] = self.measurement
                self.save_meta(meta)
            self.save_champion(meta)
            return
        if self.args.from_seed or not path.exists():
            self.save_champion(seed)
            return
        saved = json.loads(path.read_text(encoding="utf-8"))
        old_csv = {key: value for key, value in self.measurement.items() if key != "csv_format"}
        no_csv = {key: value for key, value in old_csv.items() if key != "csv_holdout"}
        widen_csv = self.measurement.get("csv_holdout") and saved["measurement"] in (old_csv, no_csv)
        if saved["measurement"] != self.measurement and not widen_csv:
            raise ValueError("champion was verified under different grading settings; use the same settings, --from-genome, or --from-seed")
        meta = self.archived_genome(saved["id"])
        if meta["digest"] != saved["digest"]:
            raise ValueError(f"archived champion does not match its saved digest: {saved['id']}")
        if widen_csv and saved["measurement"] != self.measurement:
            self.save_champion(meta)
        else:
            self.champion = meta

    def case_plan(self, level=None):
        """[task, trials] to grade: the whole suite, or in a track LEVEL plus spares for each mastered level."""
        if self.track:
            return [[level.name, self.args.trials]] + [[name, REGRESSION_TRIALS] for name in self.track_state["mastered"]]
        return [[task, count] for task, count, _ in
                suite_cases(self.levels, self.args.trials, self.measurement.get("csv_holdout", False))]

    def required(self, plan):
        """Track mode: every trial of the current level and one per mastered level. Suite mode compares instead."""
        if not self.track:
            return None
        (level, count), *mastered = plan
        return {level: count, **{name: 1 for name, _ in mastered}}

    def measure(self, incumbent, candidate, plan, variants=None, *, report=None, required=None):
        key = self.opencode_key
        if self.backend == "openrouter":
            key = self.env.get("OPENROUTER_API_KEY")
            if not key:
                raise ValueError("lab grading needs OPENROUTER_API_KEY; growth uses your Claude subscription")
        stages = (track_stages(self.args.track) if self.track else {task: stage for task, _, stage in suite_cases(
            self.levels, self.args.trials, self.measurement.get("csv_holdout", False))})
        out = self.archive_dir.parent / "measure" / (report or f"{candidate}-{time.time_ns()}")
        return compare_genomes(
            self.archive_dir / incumbent if incumbent else None, self.archive_dir / candidate, out,
            key=key, cases=[(task, count, stages[task]) for task, count in plan],
            spec=self.measurement, memory=self.args.grade_memory, cpus=self.args.grade_cpus, variants=variants,
            resume=report is not None, parallel=self.args.parallel, required=required, login=self.login)

    def measure_holdout(self, incumbent, candidate, report, tasks=None):
        """Pair two bodies on the hidden tasks (or TASKS of them). Fixed fixtures, so an interrupted comparison
        resumes by report name."""
        spec = self.measurement["holdout"]
        cases = [case for case in holdout_cases(spec["trials"]) if tasks is None or case[0] in tasks]
        return compare_genomes(
            self.archive_dir / incumbent, self.archive_dir / candidate, self.archive_dir.parent / "measure" / report,
            key=self.opencode_key, cases=cases, spec=spec, memory=self.args.grade_memory,
            cpus=self.args.grade_cpus,
            variants=[0] * spec["trials"], resume=True, parallel=self.args.parallel, login=self.login)

    def hidden_comparison(self, incumbent, candidate, report):
        """Both bodies on the hidden tasks; undecided tasks with a miss run once more on both."""
        champion, body = self.measure_holdout(incumbent, candidate, report)
        max_slowdown = self.measurement["holdout"].get("max_slowdown_percent")
        already_slow = max_slowdown is not None and any(
            body["latency_pairs"][task]["slower"] >= max(2, champion["tasks"][task]["trials"] // 2 + 1)
            for task in champion["tasks"])
        again = [] if already_slow else [
            task for task in sorted(champion["tasks"])
            if any(side["tasks"][task]["solved"] < side["tasks"][task]["trials"] for side in (champion, body))
            and not all(side["tasks"][task]["trials"] - side["tasks"][task]["solved"] > 1 for side in (champion, body))]
        retry = self.measure_holdout(incumbent, candidate, f"{report}-retry", again) if again else None
        return {"champion": champion, "score": body, **({"retry": {"champion": retry[0], "score": retry[1]}} if retry else {}),
                **hidden_verdict(champion, body, retry, max_slowdown_percent=max_slowdown)}

    def measure_generation(self, plan=None, pending=None):
        """Grade this generation's distinct bodies. Suite mode pairs each with the champion; a track grades each
        alone against its required solves. Return the winner, the champion's paired score and every graded body."""
        if pending is None:
            plan = plan or self.case_plan()
            pending = {
                "generation": self.generation, "run": time.time_ns(), "measurement": self.measurement,
                "incumbent": self.champion["id"], "incumbent_digest": self.champion["digest"], "cases": plan,
                "variants": [secrets.randbits(64) for _ in range(max(count for _, count in plan))],
                "bodies": {m["id"]: m["digest"] for m in self.archive()
                           if m["generation"] == self.generation and m.get("digest")},
            }
            atomic_write_json(self.pending_grade, pending)
        self.generation = pending["generation"]
        incumbent = pending["incumbent"]
        champion = self.champion
        if champion["id"] == pending.get("winner") and champion["digest"] == pending["bodies"][champion["id"]]:
            if not self.track:
                self.pending_grade.unlink()
            return {"winner": champion, "baseline": None, "tested": [], "run": pending["run"]}
        if (champion["id"], champion["digest"]) != (incumbent, pending["incumbent_digest"]):
            raise ValueError("saved champion changed during pending grading")
        cohort = [self.archived_genome(name) for name in sorted(pending["bodies"])]
        if any(meta["digest"] != pending["bodies"][meta["id"]] for meta in cohort):
            raise ValueError("archived body changed during pending grading")
        seen = {champion["digest"]: incumbent}
        # A repair must change its draft before it gets another draw of grading inputs.
        if self.track:
            for parent in {meta["parent"] for meta in cohort if meta.get("parent") not in (None, incumbent)}:
                seen[self.archived_genome(parent)["digest"]] = parent
        eligible, champion_score, tested = [], None, []
        required = self.required(pending["cases"])
        opponent = None if required else incumbent
        for meta in cohort:
            digest = meta["digest"]
            if digest in seen:
                meta["duplicate_of"] = seen[digest]
                self.save_meta(meta)
                continue
            seen[digest] = meta["id"]
            report = f"{meta['id']}-{pending['run']}"
            meta.update(baseline_id=incumbent, measurement=self.measurement, report=report)
            self.phase = f"measuring {meta['id']}" + (f" against {incumbent}" if opponent else "")
            self.publish()
            try:
                baseline, candidate = self.measure(opponent, meta["id"], pending["cases"], pending["variants"],
                                                   report=report, required=required)
                qualified = meets(candidate, required) if required else improves(candidate, baseline)
                if qualified and required and self.measurement.get("holdout"):
                    self.phase = f"comparing {meta['id']} with {incumbent} on hidden tasks"
                    self.publish()
                    meta["holdout"] = self.hidden_comparison(incumbent, meta["id"], f"{report}-hidden")
                    meta["holdout"]["improves"] = qualified = meta["holdout"]["qualified"]
            except (Exception, KeyboardInterrupt) as error:
                meta.update(qualified=None, measure_error=excerpt(str(error) or "interrupted", 500))
                self.save_meta(meta)
                self.phase = f"grading paused: {meta['id']}"
                self.publish()
                raise
            champion_score = champion_score or baseline
            meta.update(score=candidate, baseline=baseline, qualified=qualified)
            meta.pop("measure_error", None)
            self.save_meta(meta)
            tested.append(meta)
            if qualified:
                eligible.append(meta)
        # Track qualifiers passed the same gate; skipped spares make their solve counts incomparable.
        if required and self.measurement.get("holdout"):
            rank = lambda meta: rank_key({"score": meta["holdout"]["score"]})  # noqa: E731
        else:
            rank = (lambda meta: rank_key(meta)[1:]) if required else rank_key
        winner = min(eligible, key=rank) if eligible else None
        if winner:
            atomic_write_json(self.pending_grade, {**pending, "winner": winner["id"]})
            self.save_champion(winner)
        if not self.track:
            self.pending_grade.unlink()
        return {"winner": winner, "baseline": champion_score, "tested": tested, "run": pending["run"]}

    # tracks
    @property
    def track_path(self):
        return self.archive_dir.parent / "track.json"

    def load_track_state(self):
        if self.args.from_seed or self.args.from_genome or not self.track_path.exists():
            self.track_state = {"track": self.args.track, "start": self.champion["id"], "level": 0, "mastered": [],
                                "report": None, "stall": 0, "history": []}
            self.save_track_state()
        else:
            self.track_state = json.loads(self.track_path.read_text(encoding="utf-8"))
            if self.track_state["track"] != self.args.track:
                raise ValueError("the saved lineage follows another track; use --from-genome or --from-seed")

    def save_track_state(self):
        atomic_write_json(self.track_path, self.track_state)

    def failed_cases(self, report):
        """Unsolved trials of a saved report. Their inputs regenerate from the variant; the body's outputs are kept."""
        root = self.archive_dir.parent / "measure" / report if report else None
        cases = []
        for trial in sorted(root.glob("*/trial-*")) if root and root.is_dir() else ():
            try:
                saved = json.loads((trial / "pair.json").read_text(encoding="utf-8"))
                attempt = trial / saved["complete"] / "candidate"
                outcome = json.loads((attempt / "outcome.json").read_text(encoding="utf-8"))
            except (OSError, ValueError, KeyError, TypeError):
                continue
            if not outcome.get("solved") and not outcome.get("skipped"):
                cases.append({"task": trial.parent.name, "variant": saved["variant"], "note": failure_note(outcome),
                              "outputs": (attempt / "single").relative_to(self.archive_dir.parent).as_posix()})
        return cases[:FAILURE_CASES]

    def failure_cases(self):
        """The current champion's unsolved check inputs on this level, its own first, then its last children's."""
        state, level = self.track_state or {}, self.level
        cases = list((state.get("report") or {}).get("cases") or [])
        last = state.get("last_generation")
        if last and last["level"] == level.name and last["champion"] == self.champion["id"]:
            cases += last.get("cases") or []
        return cases[:FAILURE_CASES]

    def write_failures(self, workspace):
        """Reproducible cases for growth: inputs, the prompt, the result line and the body's output, no answers."""
        levels = {level.name: level for level in self.track}
        for number, case in enumerate(self.failure_cases(), 1):
            target = workspace / "lab-failures" / f"{number}-{case['task']}"
            target.mkdir(parents=True)
            spec = levels[case["task"]].make(target, case["variant"])
            outputs = self.archive_dir.parent / case["outputs"]
            if outputs.is_dir():
                (target / "body-output").mkdir()
                for item in outputs.iterdir():
                    if item.is_file() and not item.is_symlink():
                        shutil.copyfile(item, target / "body-output" / item.name)
            (target / "lab-failure.txt").write_text(
                f"Prompt the fresh instance got, run in this directory:\n{spec['prompt']}\n\nResult: {case['note']}\n"
                "body-output/ holds what it wrote, if anything. The expected result is not given.\n", encoding="utf-8")

    def note(self, level, score, source, plan, cases=()):
        """Advance only when the champion passes the whole check: this level and every mastered one."""
        state, tasks, required = self.track_state, score["tasks"], self.required(plan)
        task = tasks[level.name]
        metric = efficiency_metric(task)
        regressions = {name: [stats["solved"], stats["trials"]] for name, stats in tasks.items()
                       if name != level.name and stats["trials"] and stats["solved"] < required[name]}
        state["report"] = {
            "level": level.name, "champion": self.champion["id"], "solved": task["solved"], "trials": task["trials"],
            "planned": required[level.name], "seconds": task["seconds"], metric: task[metric],
            "regressions": regressions,
            "failures": [f"{name}: {note}" for name, stats in tasks.items() for note in stats["failures"]][:6],
            "cases": list(cases),
        }
        mastered = meets(score, required)
        state["history"].append({"generation": self.generation, "champion": self.champion["id"], "level": level.name,
                                 "solved": task["solved"], "trials": task["trials"], "source": source,
                                 "regressions": regressions,
                                 "event": "mastered" if mastered else "not yet"})
        if mastered:
            if source == "check" and self.measurement.get("holdout") and self.args.contest_mastered:
                state["contest"] = {"level": level.name, "plan": plan, "solved": task["solved"], "trials": task["trials"],
                                    "seconds": task["seconds"], "metric": metric, "used": task[metric]}
            state["mastered"].append(level.name)
            state.update(level=state["level"] + 1, report=None, stall=0, last_generation=None)
        self.save_track_state()

    def track_goal(self, level, example):
        """Facts about the task, the next check and the last result. Never how to reach it."""
        state, report = self.track_state, self.track_state["report"]
        mastered = ", ".join(state["mastered"]) or "none yet"
        used = report.get(efficiency_metric(report))
        budget = ("" if used is None else f" and {used:,.0f} tokens" if "total_tokens" in report
                  else f" and ${used:.5f}")
        lines = [
            *self.check_facts(level, example, mastered),
            f"Last check of the current body on this level: {report['solved']} of {report['trials']} inputs solved"
            + (f" ({report['planned'] - report['trials']} not run after the outcome was decided)"
               if report.get("planned", report["trials"]) > report["trials"] else "")
            + (f", median {report['seconds']:.0f} s{budget} per solved input." if report["solved"] else "."),
        ]
        last = state.get("last_generation")
        if last and last["level"] == level.name and last["champion"] == self.champion["id"]:
            lines.append(
                f"Previous generation: {last['bodies']} changed bodies took the same check and "
                f"none qualified for promotion; the best solved {last['best']} of the {self.args.trials} inputs of this level before its "
                "check was decided." + (" Their unsolved inputs: " + "; ".join(last["failures"]) + "."
                                        if last["failures"] else "")
                if last["bodies"] else "Previous generation: no grown body differed from this one.")
        if report.get("regressions"):
            lines.append("Regressions on mastered levels: " + "; ".join(
                f"{name}: {solved} of {trials} solved" for name, (solved, trials) in report["regressions"].items()) + ".")
        if report["failures"]:
            lines.append("Unsolved: " + "; ".join(report["failures"]) + ".")
        cases = self.failure_cases()
        if cases:
            lines.append(f"lab-failures/ in this workspace holds {len(cases)} of these unsolved inputs, one directory each: "
                         "the inputs, the prompt the fresh instance got, its result line and what it wrote in "
                         "body-output/. The expected results are not given.")
        if self.measurement.get("holdout") and last and last["level"] == level.name and last["champion"] == self.champion["id"] and last.get("holdout"):
            lines.append(f"{len(last['holdout'])} of them passed the check but did not beat the champion on the hidden "
                         "tasks: " + "; ".join(
                             f"{entry['solved']} of {entry['trials']} solved, {_budget(entry['used'], entry['metric'])} "
                             f"and {entry['seconds']:.0f} s against the champion's {entry['champion_solved']} of "
                             f"{entry['trials']}, {_budget(entry['champion_used'], entry['metric'])} and "
                             f"{entry['champion_seconds']:.0f} s"
                             + (f" (budget and time on {entry['paired_trials']} inputs both solved)"
                                if "paired_trials" in entry and entry["paired_trials"] < entry["trials"] else "")
                             + (f", {entry['timing_feedback']}" if "timing_feedback" in entry else "")
                             for entry in last["holdout"]) + ".")
        return "\n".join(lines + self.competition_facts())

    def check_facts(self, level, example, mastered):
        return [
            f'Lab track "{self.args.track}", level {[item.name for item in self.track].index(level.name) + 1} of '
            f"{len(self.track)}: {level.title}.",
            f"Example task with its inputs in this workspace: {example}",
            f"Next check: fresh instances of your saved body get up to {self.args.trials} new inputs of this kind and "
            f"up to {REGRESSION_TRIALS} new inputs of each mastered level ({mastered}). It passes by solving every input "
            f"of this level and at least one of each mastered level, each within {self.measurement['timeout']} seconds "
            "with the exact result and no other changes. The check stops as soon as its outcome is decided."]

    def contest_goal(self, level, example, contest):
        """A level the champion already passes: facts about its result and the competition, nothing else."""
        mastered = ", ".join(name for name, _ in contest["plan"][1:]) or "none yet"
        return "\n".join(self.check_facts(level, example, mastered) + [
            f"The current champion passed this check: {contest['solved']} of {contest['trials']} inputs solved, median "
            f"{contest['seconds']:.0f} s and {_budget(contest['used'], contest['metric'])} per solved input."]
            + self.competition_facts())

    def competition_facts(self):
        hidden, lines = self.measurement.get("holdout"), []
        draft = self.repair_parent()
        parents = "all start from the champion"
        if draft:
            parents = f"one starts from the measured draft {draft}"
            if self.args.population > 1:
                parents += ", the others from the champion"
        lines.append(
            f"This generation grows {self.args.population} organisms; {parents}. "
            f"The growth model is {self.model} at {self.effort} effort. The growth window is "
            f"{self.args.minutes:g} minutes. At most one of their saved bodies becomes the next champion. Checks run "
            f"fresh instances of a saved body with {self.measurement['model']} at {self.measurement['reasoning']} "
            "effort, the same for every body.")
        if hidden:
            lines.append(
                "A body that passes the check is then compared with the current champion on hidden tasks of other kinds "
                f"than this track, which no organism sees: both get the same {len(hidden['tasks']) * hidden['trials']} "
                f"inputs, each within {hidden['timeout']} seconds. Every hidden task on which either body leaves an input "
                "unsolved runs once more on both; a body fails a task only if it leaves more than one of these inputs "
                "unsolved. The body qualifies if it fails no hidden task the champion passes and either passes one the "
                "champion fails, uses at least 10% less model budget, or takes at least 10% less time without more "
                "budget. Efficiency uses first-round inputs both bodies solved, with the gain repeated on most inputs "
                "of one task. Qualifying bodies rank by first-round solves, then model budget, then time. If none qualifies, the "
                "champion stays.")
            if "max_slowdown_percent" in hidden:
                needed = max(2, hidden["trials"] // 2 + 1)
                lines.append(f"The time comparison needs {needed} first-round pairs solved by both bodies on each "
                             f"hidden task the champion passes. Taking more than {hidden['max_slowdown_percent']}% "
                             f"longer on {needed} such pairs of any one hidden task prevents promotion.")
            lines.append("Leave behind a body that passes the next check and wins this comparison.")
        else:
            lines.append("Leave behind a body that passes the next check with as little time and model budget as possible.")
        return lines

    def repair_parent(self):
        state = self.track_state or {}
        last = state.get("last_generation")
        if (last and not state.get("contest") and last["champion"] == self.champion["id"]
                and last["level"] == self.level.name):
            return last.get("draft")

    def after_contest(self, level, result):
        state = self.track_state
        state.pop("contest")
        event = {"generation": self.generation, "level": level.name, "contest": True,
                 "event": "promoted" if result["winner"] else "champion kept"}
        if result["winner"]:
            event["champion"] = result["winner"]["id"]
        state["history"].append(event)
        self.save_track_state()

    def grade_track_generation(self, level, plan, pending=None):
        """Keep the grading record until track progress is on disk, including after a promotion."""
        state = self.track_state
        if pending is None or state.get("last_graded_run") != pending["run"]:
            result = self.measure_generation(plan, pending=pending)
            state["last_graded_run"] = result["run"]
            if state.get("contest"):
                self.after_contest(level, result)
            else:
                self.after_generation(level, result, plan)
        self.pending_grade.unlink(missing_ok=True)
        self.bred += 1

    def run_track(self, pending):
        self.load_track_state()
        state = self.track_state
        interrupted = state.get("pending_measurement")
        if interrupted and interrupted["report"].startswith("exam-"):
            self.final_exam(state["history"][-1]["reason"])
            return
        if pending is not None:
            plan = pending["cases"]
            self.level = next(level for level in self.track if level.name == plan[0][0])
            self.grade_track_generation(self.level, plan, pending)
        while ((state.get("contest") or state["level"] < len(self.track)) and state["stall"] < self.args.patience
               and (not self.args.generations or self.bred < self.args.generations)):
            contest = state.get("contest")
            if contest:
                level = self.level = next(level for level in self.track if level.name == contest["level"])
                self.generation += 1
                with tempfile.TemporaryDirectory() as temp:
                    example = level.make(Path(temp), f"growth-{self.generation}")["prompt"]
                self.goals = [f"{INHERITANCE_FACT}\n\n{self.contest_goal(level, example, contest)}"]
                self.grow_generation(self.champion["id"])
                self.grade_track_generation(level, contest["plan"])
                continue
            level = self.level = self.track[state["level"]]
            plan = self.case_plan(level)
            if not state["report"] or state["report"]["level"] != level.name:
                self.phase = f"checking {self.champion['id']} on {level.name}"
                self.publish()
                _, score = measure_track(self, None, plan, f"check-{self.champion['id']}-{level.name}",
                                         self.required(plan))
                self.note(level, score, "check", plan, self.failed_cases(getattr(self, "last_report", None)))
                continue
            self.generation += 1
            with tempfile.TemporaryDirectory() as temp:
                example = level.make(Path(temp), f"growth-{self.generation}")["prompt"]
            self.goals = [f"{INHERITANCE_FACT}\n\n{self.track_goal(level, example)}"]
            self.grow_generation(self.champion["id"])
            self.grade_track_generation(level, plan)
        complete = state["level"] >= len(self.track) and not state.get("contest")
        plateau = state["stall"] >= self.args.patience
        reason = ("track complete" if complete else f"no progress for {state['stall']} generations" if plateau
                  else "generation limit of this run")
        if not self.bred and self.examined(reason):
            self.phase = f"{reason}; the exam of champion {self.champion['id']} is in track-report.json"
            return  # nothing changed since the last stop: no second exam of the same body
        state["history"].append({"generation": self.generation, "event": "stopped", "reason": reason})
        self.save_track_state()
        if self.args.exam is True or (self.args.exam is None and (complete or plateau)):
            self.final_exam(reason)

    def examined(self, reason):
        """Whether this lineage already stopped for REASON and examined the current champion."""
        history, path = self.track_state["history"], self.archive_dir.parent / "track-report.json"
        if not history or history[-1].get("event") != "stopped" or history[-1].get("reason") != reason or not path.exists():
            return False
        report = json.loads(path.read_text(encoding="utf-8"))
        return report.get("champion_digest") == self.champion["digest"] and report.get("stopped") == reason

    def after_generation(self, level, result, plan):
        state = self.track_state
        if result["winner"]:
            state["stall"] = 0
            state["history"].append({"generation": self.generation, "event": "promoted",
                                     "champion": result["winner"]["id"], "level": level.name})
            self.note(level, result["winner"]["score"], "promotion", plan)
            return
        state["stall"] += 1
        tested = result["tested"]
        required = self.required(plan)

        def progress(meta):
            tasks = meta["score"]["tasks"]
            holdout = meta.get("holdout")
            if holdout:
                hscore = holdout["score"]
                paired = hscore["paired"]
                used = paired.get(efficiency_metric(hscore))
                hkey = (hscore["solved"], 1 if used is not None else 0, -(used or 0), -paired["seconds"])
            else:
                hkey = (-1, 0, 0, 0)
            return [int(meets(meta["score"], required)), tasks[level.name]["solved"],
                    sum(tasks[name]["solved"] > 0 for name, _ in plan[1:]), *hkey]

        # One slot can continue unfinished source that solved at least one input; keep the best draft across attempts.
        drafts = [meta for meta in tested
                  if meta.get("status") not in ("dead", "hung") and meta["score"]["tasks"][level.name]["solved"] > 0]
        previous = state.get("last_generation")
        best_draft, best_rank = (
            (previous.get("draft"), previous["draft_rank"])
            if previous and previous["champion"] == self.champion["id"] and previous["level"] == level.name
            and previous.get("draft") and previous.get("draft_rank") else (None, None))
        if drafts:
            picked = max(drafts, key=progress)
            rank = progress(picked)
            if best_rank is None or rank >= best_rank:
                best_draft, best_rank = picked["id"], rank
        # Facts for the next goal: what this champion's children already tried, not how to do better.
        state["last_generation"] = {
            "generation": self.generation, "champion": self.champion["id"], "level": level.name, "bodies": len(tested),
            "best": max((meta["score"]["tasks"][level.name]["solved"] for meta in tested), default=0),
            "failures": [f"{name}: {note}" for meta in tested
                         for name, stats in meta["score"]["tasks"].items() for note in stats["failures"]][:6],
            "cases": [case for meta in tested for case in self.failed_cases(meta.get("report"))][:FAILURE_CASES],
            "holdout": [_hidden_entry(meta["holdout"]) for meta in tested if meta.get("holdout")],
            "draft": best_draft,
            **({"draft_rank": best_rank} if best_rank is not None else {}),
        }
        state["history"].append({"generation": self.generation, "level": level.name, "bodies": len(tested),
                                 "event": "no winner" if tested else "no distinct body"})
        self.save_track_state()

    def final_exam(self, reason):
        """The body this lineage started from and its final champion, on fresh inputs of every level."""
        self.phase = "final exam"
        self.publish()
        plan = [[level.name, self.args.trials] for level in self.track]
        champion = self.champion["id"]
        reference = self.track_state.get("start") or "seed"
        reference_score, champion_score = measure_track(
            self, reference if reference != champion else None, plan, f"exam-{reference}-{champion}")
        reference_score = reference_score or champion_score
        hidden = None
        if self.measurement.get("holdout") and reference != champion:
            self.phase = "final exam: hidden tasks"
            self.publish()
            comparison = self.hidden_comparison(reference, champion, f"exam-{reference}-{champion}-hidden")
            hidden = {"improves": comparison["qualified"], "reason": comparison["reason"],
                      **{body: {task: {key: stats[key] for key in ("solved", "trials", "seconds", efficiency_metric(stats))}
                                for task, stats in score["tasks"].items()}
                         for body, score in ((reference, comparison["champion"]), ("champion", comparison["score"]))}}
        atomic_write_json(self.archive_dir.parent / "track-report.json", {
            "track": self.args.track, "reference": reference, "champion": champion, "generation": self.generation,
            "stopped": reason,
            "measurement": self.measurement, "champion_digest": self.champion["digest"],
            "mastered": self.track_state["mastered"], "history": self.track_state["history"],
            "exam": {level.name: {body: {key: task[key] for key in ("solved", "trials", "seconds", efficiency_metric(task))}
                                  for body, task in ((reference, reference_score["tasks"][level.name]),
                                                     ("champion", champion_score["tasks"][level.name]))}
                     for level in self.track},
            **({"hidden": hidden} if hidden else {}),
        })
        self.save_track_state()

    # organisms
    def post(self, organism, text):
        body = json.dumps({"text": text, "reasoning": self.effort}).encode()
        request = urllib.request.Request(f"http://127.0.0.1:{organism.port}/api/prompts", data=body,
                                         headers={"Content-Type": "application/json"})
        try:
            with LOCAL_HTTP.open(request, timeout=10):
                return True
        except (urllib.error.URLError, OSError):
            return False  # still booting or reviving; the next tick tries again

    def ensure_claude(self):
        if self.claude_bin is None:
            if not (Path.home() / ".claude" / ".credentials.json").is_file():
                raise ValueError("log in with the Claude CLI before starting lab growth")
            self.claude_bin = claude_binary()

    def grow_generation(self, parent):
        if self.backend == "openrouter":
            self.ensure_claude()
        if self.backend == "claude":
            spent = SUBSCRIPTION.limit()
            if spent:
                raise spent
            self.phase = "checking the Claude login"
            self.publish()
            self.login.token(self.args.minutes * 60 + 300)  # one access token outlasts the whole growth phase
        self.organisms = []
        draft = self.repair_parent() if self.track else None
        if draft:
            self.archived_genome(draft)
        with ExitStack() as stack:
            for i in range(self.args.population):
                self.spawn(i, draft if draft and i == self.args.population - 1 else parent, stack)
            self.grow()
            self.phase = "retiring"
            self.publish()
            for organism in self.organisms:
                if organism.relay:
                    organism.relay.disarm()
                    if self.backend == "codex" and organism.relay.metrics()[1]:
                        raise CodexRelayError(f"Codex subscription failed during growth of {organism.id}")
            for organism in self.organisms:
                self.retire(organism)
                self.archive_organism(organism)

    def spawn(self, index, parent, stack):
        oid = f"g{self.generation}-{chr(97 + index)}"
        orgdir = self.state_dir / "organisms" / oid
        if orgdir.exists():  # left by an interrupted generation; renaming works even for files it made with sudo
            orgdir.rename(orgdir.with_name(f"{oid}-interrupted-{int(time.time())}"))
        base = self.state_dir / "base"
        shutil.copytree(base, orgdir / "workspace", ignore=lambda d, names: ["src"] if Path(d) == base else [])
        copy_genome(self.archive_dir / parent / "src", orgdir / "workspace" / "src")
        if self.track:
            self.level.make(orgdir / "workspace", f"growth-{self.generation}")
            self.write_failures(orgdir / "workspace")
        else:
            seed_growth_goal(orgdir / "workspace", self.generation)
            if self.measurement.get("csv_holdout"):
                csv_fixture(orgdir / "workspace", f"growth-{self.generation}")
        self.organisms.append(organism := Organism(oid, parent, self.generation, FIRST_PORT + index, orgdir))
        organism.container = f"{self.label}-{oid}"
        if self.backend == "codex":
            relay_dir = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="infinity-grow-")))
            organism.relay = stack.enter_context(codex_socket(relay_dir, self.model, self.effort,
                                                               self.args.minutes * 60 + 120))
            setup = ["--network", "none", "-v", f"{relay_dir / 'relay.sock'}:/codex-relay.sock:ro",
                     "-v", f"{HERE / 'codex_relay.py'}:/usr/local/bin/codex:ro",
                     "-e", "INFINITY_CODEX_RELAY_SOCKET=/codex-relay.sock",
                     "-e", "INFINITY_PROVIDER=codex", "-e", f"INFINITY_CODEX_MODEL={self.model}"]
        elif self.backend == "claude":
            relay_dir = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="infinity-grow-")))
            organism.relay = stack.enter_context(claude_socket(relay_dir, self.model, self.effort,
                                                                self.args.minutes * 60 + 120, login=self.login,
                                                                limits=GROWTH_LIMITS))
            setup = ["--network", "none", "-v", f"{relay_dir / 'relay.sock'}:/claude-relay.sock:ro",
                     "-v", f"{HERE / 'claude_relay.py'}:/usr/local/bin/claude:ro",
                     "-e", "INFINITY_CLAUDE_RELAY_SOCKET=/claude-relay.sock",
                     "-e", "INFINITY_PROVIDER=claude", "-e", f"INFINITY_CLAUDE_MODEL={self.model}",
                     "-e", f"INFINITY_TURN_USD={self.args.turn_usd}"]
        elif self.backend == "opencode":
            relay_dir = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="infinity-grow-")))
            organism.relay = stack.enter_context(provider_relay(
                relay_dir / "relay.sock", self.opencode_key, self.model, None, self.args.minutes * 60 + 120,
                "opencode", self.effort, GROWTH_RELAY))
            # The body's own OpenRouter transport; its curl reaches only the relay, which holds the key.
            setup = ["--network", "none", "-v", f"{relay_dir / 'relay.sock'}:{RELAY_SOCKET}:ro",
                     "-e", "INFINITY_PROVIDER=openrouter", "-e", "OPENROUTER_API_KEY=grading-relay",
                     "-e", f"OPENROUTER_MODEL={self.model}",
                     "-e", "PATH=/usr/local/lib/infinity-grade:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"]
        else:
            setup = ["-p", f"127.0.0.1:{organism.port}:{CONTAINER_PORT}",
                     "-v", f"{self.claude_bin}:/usr/local/bin/claude:ro",
                     "-e", "INFINITY_PROVIDER=claude", "-e", f"INFINITY_CLAUDE_MODEL={self.model}",
                     "-e", f"INFINITY_TURN_USD={self.args.turn_usd}", "-e", "DISABLE_AUTOUPDATER=1"]
        created = docker(
            "create", "--init", "--name", organism.container, "--label", self.label, *setup,
            "-v", f"{organism.workspace}:/organism",
            "-e", f"INFINITY_PORT={organism.port}",
            "-e", "INFINITY_WATCH=0", "-e", "INFINITY_WATCHER=0", "-e", "INFINITY_GUI_SOCKET=",
            "--memory", self.args.memory, "--cpus", str(self.args.cpus), "--pids-limit", "1024",
            "--log-driver", "json-file", "--log-opt", "max-size=1m", "--log-opt", "max-file=1", IMAGE)
        organism.created = created.returncode == 0
        started = created
        if organism.created:
            if self.backend == "openrouter":
                # Only this legacy container gets a copy; a refresh may invalidate the host login.
                credentials = Path.home() / ".claude" / ".credentials.json"
                started = docker("cp", "-a", str(credentials),
                                 f"{organism.container}:/home/organism/.claude/.credentials.json")
            if started.returncode == 0:
                started = docker("start", organism.container)
        organism.started = started.returncode == 0
        if started.returncode != 0:
            organism.status, organism.exit_code = "dead", started.stderr.strip()[-300:]
        else:
            if organism.relay:
                organism.port = open_organism_proxy(stack, organism.container)
            # Never consult the organism's server.json or .env on the host.
            with (orgdir / "watcher.log").open("w") as log:
                organism.watcher = subprocess.Popen(
                    [sys.executable, str(ROOT / "watcher" / "watcher.py"), str(organism.workspace),
                     f"http://127.0.0.1:{organism.port}"], stdout=log, stderr=log, env=self.env)

    def retire(self, organism):
        if organism.watcher:
            organism.watcher.terminate()
            organism.watcher.wait(timeout=5)
            organism.watcher = None
        if organism.created:
            docker("stop", "-t", "20", organism.container, timeout=60)
            logs = docker("logs", "--tail", "100", organism.container)
            (organism.orgdir / "container.log").write_text(logs.stdout + logs.stderr, encoding="utf-8")
            docker("rm", "-f", organism.container, check=True)
            organism.created = False
        if organism.status not in ("done", "dead", "hung"):
            organism.status = "stopped"  # growth time ran out while it was still busy

    def archive_organism(self, organism):
        with tempfile.TemporaryDirectory(prefix=".pending-", dir=self.archive_dir) as temp:
            target = Path(temp)
            meta = {"id": organism.id, "parent": organism.parent, "generation": self.generation,
                    "status": organism.status, "goals_attempted": organism.goal_index, "deaths": organism.view.deaths,
                    "calls": organism.view.calls, "errors": organism.view.errors, "usage": organism.usage()}
            if organism.started:
                try:
                    meta["digest"] = copy_genome(organism.workspace / "src", target / "src")
                    if not (target / "src" / "load.lisp").is_file():
                        raise ValueError("missing src/load.lisp")
                except (ValueError, OSError) as error:
                    meta["status"] += f", no genome: {excerpt(str(error), 200)}"
                    meta.pop("digest", None)
                    if (target / "src").exists():
                        shutil.rmtree(target / "src")
            atomic_write_json(target / "meta.json", meta)
            target.rename(self.archive_dir / organism.id)

    def refresh_containers(self, with_stats):
        for organism in self.organisms:
            if organism.status in ("dead", "hung"):
                continue
            state = docker("inspect", "--format", "{{.State.Running}} {{.State.ExitCode}}", organism.container)
            running, _, code = state.stdout.strip().partition(" ")
            if running != "true":
                organism.status, organism.exit_code = "dead", code or state.stderr.strip()[-200:]
        if with_stats:
            names = [o.container for o in self.organisms if o.status not in ("dead", "hung")]
            if names:
                rows = docker("stats", "--no-stream", "--format", "{{json .}}", *names, timeout=30).stdout
                stats = {}
                for line in rows.splitlines():
                    try:
                        row = json.loads(line)
                    except ValueError:
                        continue
                    stats[row.get("Name")] = {"cpu": row.get("CPUPerc"), "memory": row.get("MemUsage")}
                for organism in self.organisms:
                    organism.stats = stats.get(organism.container, organism.stats)

    def grow(self):
        """One generation's growing phase; returns when time is up or every organism is finished."""
        self.phase, self.grown_seconds = "growing", 0.0
        last, tick = time.monotonic(), 0
        while True:
            now_wall, now = time.time(), time.monotonic()
            for organism in self.organisms:
                if organism.relay and organism.relay.quota:
                    quota = organism.relay.quota
                    raise quota if isinstance(quota, ClaudeQuotaError) else CodexQuotaError(quota)
                # One failed Claude API call only fails that body's turn, as it would outside the lab.
                if self.backend == "codex" and organism.relay and organism.relay.metrics()[1]:
                    raise CodexRelayError(f"Codex subscription failed during growth of {organism.id}")
            changed = [o for o in self.organisms if o.status not in ("dead", "hung") and o.view.poll()]
            blocks = [quota_block(o.view, now_wall) for o in self.organisms if not o.relay]
            blocked_until = max((b for b in blocks if b), default=None)
            if not self.blocked_until and not blocked_until:
                self.grown_seconds += now - last
            self.blocked_until, last = blocked_until, now
            for organism in changed:
                organism.view.last_activity = self.grown_seconds
            self.refresh_containers(with_stats=tick % 5 == 0)
            for organism in self.organisms:
                if organism.status in ("dead", "hung"):
                    continue
                if self.grown_seconds < self.args.minutes * 60:
                    organism.step(self.goals, now_wall, bool(blocked_until), self.post)
                if (organism.view.turn and not blocked_until
                        and self.grown_seconds - organism.view.last_activity > self.args.hang_minutes * 60):
                    docker("kill", organism.container, check=True)
                    organism.status = "hung"
            self.phase = "subscription paused: no new goals" if self.blocked_until else "growing"
            self.publish()
            finished = all(o.status in ("done", "dead", "hung") for o in self.organisms)
            if finished or self.grown_seconds >= self.args.minutes * 60:
                return
            tick += 1
            time.sleep(2)

    def publish(self):
        now = time.time()
        snapshot = {
            "updated": int(now), "generation": self.generation, "phase": self.phase,
            "grown_seconds": int(self.grown_seconds), "minutes": self.args.minutes,
            "champion": self.champion["id"] if self.champion else None,
            "blocked_until": self.blocked_until,
            "subscription": SUBSCRIPTION.utilization() if self.backend == "claude" else {},
            "settings": {"population": self.args.population, "provider": self.backend if self.backend in ("codex", "opencode") else "claude",
                         "grader": f"{self.backend} {self.measurement['model']} ({self.measurement['reasoning']})",
                         "model": self.model, "effort": self.effort, "trials": self.args.trials,
                         "levels": self.args.track if self.track else (self.levels or "all")},
            "track": self.track_state and {
                "track": self.args.track, "level": self.track_state["level"], "levels": len(self.track),
                "current": self.level.name if self.level else None, "mastered": self.track_state["mastered"],
                "stall": self.track_state["stall"]},
            "goals": self.goals,
            "organisms": [o.snapshot(self.goals, now, self.grown_seconds) for o in self.organisms],
            "archive": sorted(self.archive(), key=lambda m: (m["generation"], m["id"]), reverse=True),
        }
        with self.lock:
            self.snapshot = snapshot
            atomic_write_json(self.state_dir / "state.json", snapshot)

    def wait_for_subscription(self, error):
        """Sleep through an exhausted short window; stop on a longer one, which the user's own work shares."""
        if isinstance(error, ClaudeQuotaError):
            until = error.resets_at
            if until is None or str(error.window).startswith("seven_day") or until - time.time() > MAX_QUOTA_WAIT_MINUTES * 60:
                when = (f" It resets {time.strftime('%Y-%m-%d %H:%M', time.localtime(until))}; run the same command "
                        "then, or lower --reserve." if until else "")
                raise ClaudeRelayError(f"{error}{when}")
        else:
            reset = quota_reset(self.model, self.effort)
            until, minutes = reset or (time.time() + 60, 0)
            if minutes > MAX_QUOTA_WAIT_MINUTES:
                raise CodexRelayError(f"{error} The {minutes // 1440}-day window resets "
                                      f"{time.strftime('%Y-%m-%d %H:%M', time.localtime(until))}; run the same command then.")
        self.stop_all()
        self.organisms = []
        self.blocked_until = until
        self.phase = f"subscription exhausted; resuming at {time.strftime('%H:%M', time.localtime(until))}"
        self.publish()
        time.sleep(max(0.0, until - time.time()) + 60)
        self.blocked_until = None
        # The lineage exists now; resuming must continue it, not start it again.
        self.args.from_seed, self.args.from_genome = False, None

    def run(self):
        self.archive_dir.mkdir(exist_ok=True)
        self.phase = "building the organism image"
        self.publish()
        # Attestation timestamps change the OCI index ID even when the runtime image is identical.
        docker("build", "--provenance=false", "-q", "-t", IMAGE,
               "--build-arg", f"UID={os.getuid()}", "--build-arg", f"GID={os.getgid()}",
               str(HERE), check=True, timeout=1800)
        self.measurement["image"] = docker("image", "inspect", "--format", "{{.Id}}", IMAGE, check=True).stdout.strip()
        self.measurement["sandbox_limits"] = {"memory": self.args.grade_memory, "cpus": self.args.grade_cpus}
        base = self.state_dir / "base"
        if base.exists():
            shutil.rmtree(base)
        snapshot_base(base, track=bool(self.track))
        if not (self.archive_dir / "seed").exists() and (self.backups / "seed.json").exists():
            import_genome(self.backups, self.archive_dir, "seed")
        if not (self.archive_dir / "seed").exists():
            with tempfile.TemporaryDirectory(prefix=".seed-", dir=self.archive_dir) as temp:
                target = Path(temp)
                digest = copy_genome(base / "src", target / "src")
                atomic_write_json(target / "meta.json", {"id": "seed", "parent": None, "generation": 0,
                                                        "status": "seed", "digest": digest})
                target.rename(self.archive_dir / "seed")
        seed = self.archived_genome("seed")
        self.measurement["seed"] = seed["digest"]
        pending = None
        if self.pending_grade.exists():
            pending = json.loads(self.pending_grade.read_text(encoding="utf-8"))
            if (pending["measurement"] != self.measurement or self.args.from_seed or self.args.from_genome):
                raise ValueError("resume pending grading with the original grading settings and without changing the champion")
        self.load_champion(seed)
        generations = [meta["generation"] for meta in self.archive()]
        generations.extend(read_record(path, checked_id(path.stem))["generation"] for path in self.backups.glob("*.json"))
        self.generation = max(generations)
        if self.track:
            self.run_track(pending)
        else:
            if pending is not None:
                latest = self.generation
                self.measure_generation(pending=pending)
                self.generation = latest
                self.bred += 1
            while not self.args.generations or self.bred < self.args.generations:
                draft = self.archived_genome(self.args.repair) if self.args.repair else None
                self.generation += 1
                self.grow_generation((draft or self.champion)["id"])
                self.measure_generation()
                self.bred += 1
        self.phase = "finished"
        self.publish()

    def stop_all(self):
        for organism in self.organisms:
            if organism.watcher:
                organism.watcher.terminate()
        stop_containers(self.label)


def stop_containers(label):
    ids = docker("ps", "-aq", "--filter", f"label={label}", check=True).stdout.split()
    if ids:
        docker("rm", "-f", *ids, check=True)


def serve(lab, port):
    def snapshot():
        with lab.lock:
            return lab.snapshot
    return live.serve(lab.state_dir, port, snapshot)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--state-dir", type=Path, default=LAB,
                        help="independent lineage, reports and container scope (default: .lab)")
    commands = parser.add_subparsers(dest="command", required=True)
    run = commands.add_parser("run", help="grow, measure and select generation after generation")
    run.add_argument("--population", type=int, default=2)
    run.add_argument("--minutes", type=float, help=f"active growth minutes per generation (track: {TRACK_MINUTES}, manual suite: 30)")
    run.add_argument("--generations", type=int, default=1, help="default: one generation; 0 runs until stopped")
    source = run.add_mutually_exclusive_group()
    source.add_argument("--from-seed", action="store_true", help="start a new lineage from the frozen seed without deleting the archive")
    source.add_argument("--from-genome", metavar="ID", help="start from a verified archived genome (local or Git backup)")
    run.add_argument("--repair", metavar="ID", help="grow one generation from a draft without replacing the champion")
    run.add_argument("--csv-holdout", action="store_true", help="also grade fresh CSV totals; keep all configured levels")
    run.add_argument("--track", choices=sorted(TRACKS), help="autonomous mode: climb this track's levels")
    run.add_argument("--patience", type=int, default=5, help="track mode: stop after this many generations without progress")
    run.add_argument("--holdout", action=argparse.BooleanOptionalAction, default=True,
                     help="track mode: a body that passes a check must also beat the champion on hidden tasks of other kinds")
    run.add_argument("--holdout-trials", type=int, default=3, help="paired trials per hidden task (minimum 2, default 3)")
    run.add_argument("--contest-mastered", action="store_true",
                     help="track mode: grow a challenger generation on each level the champion already passes")
    run.add_argument("--exam", action=argparse.BooleanOptionalAction,
                     help="track mode: take the exam even at a generation limit; default: on completion or plateau")
    run.add_argument("--backend", choices=("claude", "codex", "opencode", "openrouter"), default="claude",
                     help="Claude subscription for both phases (default), the Codex subscription, the OpenCode Go "
                          "subscription (deepseek-v4.1-flash at max for both phases), or legacy Claude growth with "
                          "OpenRouter grading")
    run.add_argument("--reserve", type=float, default=10,
                     help="Claude backend: percent of each subscription window kept for your own use; the lab waits "
                          "out a five-hour window and stops at the weekly one (default 10)")
    run.add_argument("--model", help="growth model (Claude default: claude-sonnet-5-5; Codex default: gpt-6-luna; "
                                     "legacy default: sonnet). Grading always uses the backend's fixed preset "
                                     "(claude-haiku-5-5 low or gpt-6.2-sol high)")
    run.add_argument("--effort", help="growth effort (Claude default: medium; Codex default: max; legacy default: low)")
    run.add_argument("--trials", type=int, help=f"trials per task (default 3); track: inputs of the current level "
                                                f"(default {TRACK_TRIALS})")
    run.add_argument("--levels", default="", help="comma-separated curriculum levels to measure; default all")
    run.add_argument("--goals", default=str(HERE / "goals.txt"))
    run.add_argument("--hang-minutes", type=float, default=10)
    run.add_argument("--turn-usd", type=float, default=10, help="legacy Claude API-price equivalent spend brake per turn")
    run.add_argument("--memory", default="3g")
    run.add_argument("--cpus", type=float, default=2)
    run.add_argument("--grade-memory", default="1g", help="memory limit of each grading container")
    run.add_argument("--grade-cpus", type=float, default=1, help="CPU limit of each grading container")
    run.add_argument("--parallel", type=int, default=4, help="graded pairs running at once")
    run.add_argument("--port", type=int, default=8199, help="dashboard port")
    commands.add_parser("status", help="print the dashboard's JSON")
    view = commands.add_parser("view", help="serve the dashboard of a running or finished lab from its files, read-only")
    view.add_argument("--port", type=int, default=8299)
    commands.add_parser("stop", help="remove leftover lab containers")
    archive = commands.add_parser("archive", help="export selected local genomes for review and Git backup")
    archive.add_argument("genomes", metavar="ID", nargs="+")
    snapshot = commands.add_parser("snapshot", help="copy the current champion or a Git backup into a new runnable workspace")
    snapshot.add_argument("destination", type=Path, help="a new directory for the personal harness")
    snapshot.add_argument("--genome", metavar="ID", help="use this Git-backed genome from lab/genomes")
    args = parser.parse_args()
    args.state_dir = args.state_dir.expanduser().resolve()
    if args.command == "run" and args.minutes is None:
        args.minutes = TRACK_MINUTES if args.track else 30
    if args.command == "run" and args.trials is None:
        args.trials = TRACK_TRIALS if args.track else 3
    if args.command == "status":
        path = args.state_dir / "state.json"
        print(path.read_text(encoding="utf-8") if path.exists() else "{}")
        return
    if args.command == "snapshot":
        try:
            record = snapshot_workspace(ROOT, args.state_dir, args.destination, args.genome)
        except (OSError, ValueError, subprocess.CalledProcessError) as error:
            parser.error(str(error))
        print(f"{record['id']} ({record['digest']}) in {args.destination}")
        return
    if args.command == "view":  # needs no lock: it only reads what the lab writes
        live.serve(args.state_dir, args.port, lambda: live._read_json(args.state_dir / "state.json", {}) or {})
        print(f"Lab view: http://127.0.0.1:{args.port}/", flush=True)
        threading.Event().wait()
    if args.command == "run" and not (1 <= args.population <= 26 and args.trials > 0 and args.parallel > 0
                                      and args.patience > 0 and args.generations >= 0
                                      and 0 < args.minutes < float("inf") and 0 < args.hang_minutes < float("inf")
                                      and 0 < args.cpus < float("inf") and 0 < args.grade_cpus < float("inf")
                                      and 0 <= args.reserve < 100):
        parser.error("invalid lab limits: population 1–26, positive trials/parallel/patience/minutes/hang time/CPUs, "
                     "nonnegative generations and a reserve from 0 to under 100 percent")
    if args.command == "run" and args.repair and args.generations != 1:
        parser.error("--repair needs exactly one generation")
    if args.command == "run" and args.track and (args.repair or args.levels or args.csv_holdout):
        parser.error("--track chooses its own tasks; do not combine it with --repair, --levels or --csv-holdout")
    if args.command == "run" and args.contest_mastered and not (args.track and args.holdout):
        parser.error("--contest-mastered requires --track and --holdout")

    try:
        prepare_state(args.state_dir)
    except (OSError, ValueError) as error:
        parser.error(str(error))
    label = lab_label(args.state_dir)
    with (args.state_dir / "run.lock").open("a") as run_lock:
        try:
            fcntl.flock(run_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            parser.error("the lab is already running; stop it from its terminal")
        if args.command == "stop":
            stop_containers(label)
            return
        if args.command == "archive":
            try:
                for name in args.genomes:
                    record = export_genome(args.state_dir / "archive", BACKUPS, name)
                    print(f"{name}: {record['digest']}")
            except (OSError, ValueError) as error:
                parser.error(str(error))
            return

        def interrupt(*_):
            raise KeyboardInterrupt

        signal.signal(signal.SIGTERM, interrupt)
        try:
            lab = Lab(args)
        except ValueError as error:
            parser.error(str(error))
        stop_containers(label)
        serve(lab, args.port)
        print(f"Lab dashboard: http://127.0.0.1:{args.port}/", flush=True)
        try:
            while True:
                try:
                    lab.run()
                    break
                except (CodexQuotaError, ClaudeQuotaError) as error:
                    lab.wait_for_subscription(error)
        except KeyboardInterrupt:
            pass
        except (OSError, ValueError, CodexRelayError, ClaudeRelayError) as error:
            # A provider stop is not a usage mistake; keep the message, drop the usage block.
            print(f"lab stopped: {error}", file=sys.stderr)
            raise SystemExit(1) from None
        finally:
            lab.stop_all()


if __name__ == "__main__":
    main()
