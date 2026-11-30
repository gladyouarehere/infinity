#!/usr/bin/env python3
"""Grow Infinity bodies in containers and challenge the last verified champion.

Only src/ is inherited. Journals and other workspace files start fresh. This program
dispatches goals, watches progress and runs isolated, paired grading trials.

    python3 lab/lab.py run [--population 2] [--minutes 30]    # dashboard on http://127.0.0.1:8199/
    python3 lab/lab.py status                                 # the dashboard's JSON
    python3 lab/lab.py stop                                   # remove leftover lab containers
"""
import argparse
import fcntl
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import secrets
import shutil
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
from genome import checked_id, copy_genome, copy_verified, export_genome, import_genome, read_record
from measurement import compare_genomes, csv_fixture, measurement_spec, seed_growth_goal
from watcher import LOCAL_HTTP, dotenv, excerpt, follow, turn_key

LAB = ROOT / ".lab"
BACKUPS = HERE / "genomes"
STATE = LAB / "state.json"
IMAGE = "infinity-organism"
LABEL = "infinity-lab"
FIRST_PORT = 8200
CONTAINER_PORT = 9000
NOT_INHERITED = ("evaluation", "lab", "watcher")  # the grader and the lab stay out of the organisms' world
QUOTA_TEXT = re.compile(r"usage limit|rate limit|limit reached|hit your limit|out of (extra )?usage", re.I)
QUOTA_FALLBACK_SECONDS = 900
INHERITANCE_FACT = "In this lab your children inherit only your src/ tree. They start with a fresh workspace and journal."


def atomic_write_json(path, value):
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(value, indent=1), encoding="utf-8")
    tmp.replace(path)


def docker(*args, check=False, timeout=120):
    return subprocess.run(["docker", *args], capture_output=True, text=True, check=check, timeout=timeout)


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
            refused = not view.last_turn["ok"] and quota_block(view, now)
            self.goal_index += 0 if refused else 1
            self.goal_turn = None
        idle = view.turn is None and not self.pending_goal and not self.goal_turn
        if idle and not blocked and self.goal_index < len(goals) and post(self, goals[self.goal_index]):
            self.pending_goal, self.pending_seq = goals[self.goal_index], view.accepted
            idle = False
        self.status = ("done" if idle and self.goal_index >= len(goals) else "quota" if blocked and idle
                       else "idle" if idle else "working")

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
            "usage": view.usage, "window": window_utilization(view.window),
            "recent_calls": view.recent, "stats": self.stats,
        }


# ---------------------------------------------------------------- genomes and selection

def improves(candidate, baseline):
    """Require all configured trials to pass, then a solve gain or a material efficiency gain."""
    if candidate["tasks"].keys() != baseline["tasks"].keys() or any(
            candidate["tasks"][task]["trials"] != old["trials"]
            or candidate["tasks"][task]["solved"] != old["trials"]
            for task, old in baseline["tasks"].items()):
        return False
    if candidate["solved"] > baseline["solved"]:
        return True
    repeated = candidate["repeatable"]
    return bool(candidate["solved"] and (
        repeated["usd"] and baseline["usd"] > 0 and candidate["usd"] <= 0.9 * baseline["usd"]
        or repeated["seconds"] and baseline["seconds"] > 0 and candidate["seconds"] <= 0.9 * baseline["seconds"]
        and candidate["usd"] <= baseline["usd"]))


def rank_key(meta):
    score, baseline = meta["score"], meta["baseline"]
    return (baseline["solved"] - score["solved"],
            score["usd"] / baseline["usd"] if baseline["usd"] else 1,
            score["seconds"] / baseline["seconds"] if baseline["seconds"] else 1)


def snapshot_base(target):
    """The tracked files as they are in the working tree, without the grader and the lab."""
    listed = subprocess.run(["git", "ls-files", "-z"], cwd=ROOT, capture_output=True, check=True).stdout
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
    def __init__(self, args):
        self.args = args
        self.goals = [line.strip() for line in Path(args.goals).read_text(encoding="utf-8").splitlines()
                      if line.strip() and not line.lstrip().startswith("#")]
        if not self.goals:
            raise ValueError("the lab needs at least one goal")
        self.goals[0] = f"{INHERITANCE_FACT}\n\n{self.goals[0]}"
        self.levels = [name for name in args.levels.split(",") if name] if args.levels else []
        self.measurement = measurement_spec(self.levels, args.trials, csv_holdout=args.csv_holdout)
        self.archive_dir = LAB / "archive"
        self.backups = BACKUPS
        self.champion = None
        self.claude_bin = None
        self.organisms = []
        self.generation = 0
        self.phase = "starting"
        self.grown_seconds = 0.0
        self.blocked_until = None
        self.lock = threading.Lock()
        self.snapshot = {}
        self.env = {**dotenv(ROOT), **os.environ}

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
            if meta["digest"] != seed["digest"] and not already_verified:
                self.phase = f"verifying archived genome {meta['id']}"
                self.publish()
                _, candidate = self.measure("seed", meta["id"])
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

    def measure(self, incumbent, candidate, variants=None, *, report=None):
        if not self.env.get("OPENROUTER_API_KEY"):
            raise ValueError("lab grading needs OPENROUTER_API_KEY; growth uses your Claude subscription")
        out = self.archive_dir.parent / "measure" / (report or f"{candidate}-{time.time_ns()}")
        return compare_genomes(
            self.archive_dir / incumbent, self.archive_dir / candidate, out,
            key=self.env["OPENROUTER_API_KEY"], levels=self.levels, trials=self.args.trials,
            memory=self.args.memory, cpus=self.args.cpus, variants=variants,
            csv_holdout=self.measurement.get("csv_holdout", False), resume=report is not None)

    def measure_generation(self, pending=None):
        if pending is None:
            pending = {
                "generation": self.generation, "run": time.time_ns(), "measurement": self.measurement,
                "incumbent": self.champion["id"], "incumbent_digest": self.champion["digest"],
                "variants": [secrets.randbits(64) for _ in range(self.args.trials)],
                "bodies": {m["id"]: m["digest"] for m in self.archive()
                           if m["generation"] == self.generation and m.get("digest")},
            }
            atomic_write_json(self.pending_grade, pending)
        self.generation = pending["generation"]
        incumbent = pending["incumbent"]
        champion = self.champion
        if champion["id"] == pending.get("winner") and champion["digest"] == pending["bodies"][champion["id"]]:
            self.pending_grade.unlink()
            return
        if (champion["id"], champion["digest"]) != (incumbent, pending["incumbent_digest"]):
            raise ValueError("saved champion changed during pending grading")
        cohort = [self.archived_genome(name) for name in sorted(pending["bodies"])]
        if any(meta["digest"] != pending["bodies"][meta["id"]] for meta in cohort):
            raise ValueError("archived body changed during pending grading")
        seen = {champion["digest"]: incumbent}
        eligible = []
        for meta in cohort:
            digest = meta["digest"]
            if digest in seen:
                meta["duplicate_of"] = seen[digest]
                self.save_meta(meta)
                continue
            seen[digest] = meta["id"]
            report = f"{meta['id']}-{pending['run']}"
            meta.update(baseline_id=incumbent, measurement=self.measurement, report=report)
            self.phase = f"measuring {meta['id']} against {incumbent}"
            self.publish()
            try:
                baseline, candidate = self.measure(incumbent, meta["id"], pending["variants"], report=report)
            except (Exception, KeyboardInterrupt) as error:
                meta.update(qualified=None, measure_error=excerpt(str(error) or "interrupted", 500))
                self.save_meta(meta)
                self.phase = f"grading paused: {meta['id']}"
                self.publish()
                raise
            meta.update(score=candidate, baseline=baseline, qualified=improves(candidate, baseline))
            meta.pop("measure_error", None)
            self.save_meta(meta)
            if meta["qualified"]:
                eligible.append(meta)
        if eligible:
            winner = min(eligible, key=rank_key)
            atomic_write_json(self.pending_grade, {**pending, "winner": winner["id"]})
            self.save_champion(winner)
        self.pending_grade.unlink()

    # organisms
    def post(self, organism, text):
        body = json.dumps({"text": text, "reasoning": self.args.effort}).encode()
        request = urllib.request.Request(f"http://127.0.0.1:{organism.port}/api/prompts", data=body,
                                         headers={"Content-Type": "application/json"})
        try:
            with LOCAL_HTTP.open(request, timeout=10):
                return True
        except (urllib.error.URLError, OSError):
            return False  # still booting or reviving; the next tick tries again

    def spawn(self, index, parent):
        oid = f"g{self.generation}-{chr(97 + index)}"
        orgdir = LAB / "organisms" / oid
        if orgdir.exists():  # left by an interrupted generation; renaming works even for files it made with sudo
            orgdir.rename(orgdir.with_name(f"{oid}-interrupted-{int(time.time())}"))
        shutil.copytree(LAB / "base", orgdir / "workspace", ignore=lambda d, names: ["src"] if Path(d) == LAB / "base" else [])
        copy_genome(self.archive_dir / parent / "src", orgdir / "workspace" / "src")
        seed_growth_goal(orgdir / "workspace", self.generation)
        if self.measurement.get("csv_holdout"):
            csv_fixture(orgdir / "workspace", f"growth-{self.generation}")
        credentials = Path.home() / ".claude" / ".credentials.json"
        organism = Organism(oid, parent, self.generation, FIRST_PORT + index, orgdir)
        self.organisms.append(organism)
        created = docker(
            "create", "--init", "--name", organism.container, "--label", LABEL,
            "-p", f"127.0.0.1:{organism.port}:{CONTAINER_PORT}",
            "-v", f"{organism.workspace}:/organism",
            "-v", f"{self.claude_bin}:/usr/local/bin/claude:ro",
            "-e", f"INFINITY_PORT={organism.port}", "-e", "INFINITY_PROVIDER=claude",
            "-e", f"INFINITY_CLAUDE_MODEL={self.args.model}",
            "-e", "INFINITY_WATCH=0", "-e", "INFINITY_WATCHER=0", "-e", "INFINITY_GUI_SOCKET=",
            "-e", f"INFINITY_TURN_USD={self.args.turn_usd}", "-e", "DISABLE_AUTOUPDATER=1",
            "--memory", self.args.memory, "--cpus", str(self.args.cpus), "--pids-limit", "1024",
            "--log-driver", "json-file", "--log-opt", "max-size=1m", "--log-opt", "max-file=1", IMAGE)
        organism.created = created.returncode == 0
        # Only the container gets a copy; a refresh there may still invalidate the host login.
        started = created
        if organism.created:
            started = docker("cp", "-a", str(credentials),
                             f"{organism.container}:/home/organism/.claude/.credentials.json")
            if started.returncode == 0:
                started = docker("start", organism.container)
        organism.started = started.returncode == 0
        if started.returncode != 0:
            organism.status, organism.exit_code = "dead", started.stderr.strip()[-300:]
        else:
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

    def archive_organism(self, organism):
        with tempfile.TemporaryDirectory(prefix=".pending-", dir=self.archive_dir) as temp:
            target = Path(temp)
            meta = {"id": organism.id, "parent": organism.parent, "generation": self.generation,
                    "status": organism.status, "goals_attempted": organism.goal_index, "deaths": organism.view.deaths,
                    "calls": organism.view.calls, "errors": organism.view.errors, "usage": organism.view.usage}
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
            changed = [o for o in self.organisms if o.status not in ("dead", "hung") and o.view.poll()]
            blocks = [quota_block(o.view, now_wall) for o in self.organisms]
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
            "settings": {"population": self.args.population, "provider": "claude",
                         "model": self.args.model, "effort": self.args.effort, "trials": self.args.trials,
                         "levels": self.levels or "all"},
            "goals": self.goals,
            "organisms": [o.snapshot(self.goals, now, self.grown_seconds) for o in self.organisms],
            "archive": sorted(self.archive(), key=lambda m: (m["generation"], m["id"]), reverse=True),
        }
        with self.lock:
            self.snapshot = snapshot
            atomic_write_json(STATE, snapshot)

    def run(self):
        self.archive_dir.mkdir(exist_ok=True)
        self.phase = "building the organism image"
        self.publish()
        # Attestation timestamps change the OCI index ID even when the runtime image is identical.
        docker("build", "--provenance=false", "-q", "-t", IMAGE,
               "--build-arg", f"UID={os.getuid()}", "--build-arg", f"GID={os.getgid()}",
               str(HERE), check=True, timeout=1800)
        self.measurement["image"] = docker("image", "inspect", "--format", "{{.Id}}", IMAGE, check=True).stdout.strip()
        self.measurement["sandbox_limits"] = {"memory": self.args.memory, "cpus": self.args.cpus}
        if (LAB / "base").exists():
            shutil.rmtree(LAB / "base")
        snapshot_base(LAB / "base")
        if not (self.archive_dir / "seed").exists() and (self.backups / "seed.json").exists():
            import_genome(self.backups, self.archive_dir, "seed")
        if not (self.archive_dir / "seed").exists():
            with tempfile.TemporaryDirectory(prefix=".seed-", dir=self.archive_dir) as temp:
                target = Path(temp)
                digest = copy_genome(LAB / "base" / "src", target / "src")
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
        bred = 0
        if pending is not None:
            latest = self.generation
            self.measure_generation(pending)
            self.generation = latest
            bred = 1
        while not self.args.generations or bred < self.args.generations:
            if self.claude_bin is None:
                if not (Path.home() / ".claude" / ".credentials.json").is_file():
                    raise ValueError("log in with the Claude CLI before starting lab growth")
                self.claude_bin = claude_binary()
            draft = self.archived_genome(self.args.repair) if self.args.repair else None
            self.generation += 1
            parent = (draft or self.champion)["id"]
            self.organisms = []
            for i in range(self.args.population):
                self.spawn(i, parent)
            self.grow()
            self.phase = "retiring"
            self.publish()
            for organism in self.organisms:
                self.retire(organism)
                self.archive_organism(organism)
            self.measure_generation()
            bred += 1
        self.phase = "finished"
        self.publish()

    def stop_all(self):
        for organism in self.organisms:
            if organism.watcher:
                organism.watcher.terminate()
        stop_containers()


def stop_containers():
    ids = docker("ps", "-aq", "--filter", f"label={LABEL}", check=True).stdout.split()
    if ids:
        docker("rm", "-f", *ids, check=True)


def serve(lab, port):
    page = (HERE / "dashboard.html").read_bytes()

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path in ("/", "/index.html"):
                body, kind = page, "text/html; charset=utf-8"
            elif self.path == "/api/lab":
                with lab.lock:
                    body, kind = json.dumps(lab.snapshot).encode(), "application/json"
            else:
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


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    run = commands.add_parser("run", help="grow, measure and select generation after generation")
    run.add_argument("--population", type=int, default=2)
    run.add_argument("--minutes", type=float, default=30, help="growing time per generation, paused while the subscription refuses work")
    run.add_argument("--generations", type=int, default=1, help="default: one generation; 0 runs until stopped")
    source = run.add_mutually_exclusive_group()
    source.add_argument("--from-seed", action="store_true", help="start a new lineage from the frozen seed without deleting the archive")
    source.add_argument("--from-genome", metavar="ID", help="start from a verified archived genome (local or Git backup)")
    run.add_argument("--repair", metavar="ID", help="grow one generation from a draft without replacing the champion")
    run.add_argument("--csv-holdout", action="store_true", help="also grade fresh CSV totals; keep all configured levels")
    run.add_argument("--model", default="sonnet", help="Claude model of the organisms (sonnet is Sonnet 5.5)")
    run.add_argument("--effort", default="low")
    run.add_argument("--trials", type=int, default=3, help="measurement trials per curriculum task")
    run.add_argument("--levels", default="", help="comma-separated curriculum levels to measure; default all")
    run.add_argument("--goals", default=str(HERE / "goals.txt"))
    run.add_argument("--hang-minutes", type=float, default=10)
    run.add_argument("--turn-usd", type=float, default=10, help="spend brake per turn; API price equivalent on a subscription")
    run.add_argument("--memory", default="3g")
    run.add_argument("--cpus", type=float, default=2)
    run.add_argument("--port", type=int, default=8199, help="dashboard port")
    commands.add_parser("status", help="print the dashboard's JSON")
    commands.add_parser("stop", help="remove leftover lab containers")
    archive = commands.add_parser("archive", help="export selected local genomes for review and Git backup")
    archive.add_argument("genomes", metavar="ID", nargs="+")
    args = parser.parse_args()
    if args.command == "status":
        print(STATE.read_text(encoding="utf-8") if STATE.exists() else "{}")
        return
    if args.command == "run" and not (1 <= args.population <= 26 and args.trials > 0
                                      and args.generations >= 0 and 0 < args.minutes < float("inf")
                                      and 0 < args.hang_minutes < float("inf") and 0 < args.cpus < float("inf")):
        parser.error("invalid lab limits: population 1–26, positive trials/minutes/hang time/CPUs and nonnegative generations")
    if args.command == "run" and args.repair and args.generations != 1:
        parser.error("--repair needs exactly one generation")

    LAB.mkdir(mode=0o700, exist_ok=True)
    with (LAB / "run.lock").open("a") as run_lock:
        try:
            fcntl.flock(run_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            parser.error("the lab is already running; stop it from its terminal")
        if args.command == "stop":
            stop_containers()
            return
        if args.command == "archive":
            try:
                for name in args.genomes:
                    record = export_genome(LAB / "archive", BACKUPS, name)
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
        stop_containers()
        serve(lab, args.port)
        print(f"Lab dashboard: http://127.0.0.1:{args.port}/", flush=True)
        try:
            lab.run()
        except KeyboardInterrupt:
            pass
        except (OSError, ValueError) as error:
            parser.error(str(error))
        finally:
            lab.stop_all()


if __name__ == "__main__":
    main()
