#!/usr/bin/env python3
"""Evolution lab: grows a population of Infinity organisms in containers, measures their bodies from
outside, archives every genome and breeds the next generation from the best of the archive.

An organism is one container running ./start.sh --headless in its own workspace. Its genome is src/
(core, extensions and src/notes.md); its journal is memory and is not inherited. Every organism gets the
same goals. The lab follows each journal live, pauses while the subscription refuses work, kills an
organism whose turn stops moving, then measures every genome on curriculum tasks the organisms never
see and starts the next generation from the top of the whole archive, so a weaker ancestor can still
have children.

    python3 lab/lab.py run [--population 2] [--minutes 30]    # dashboard on http://127.0.0.1:8199/
    python3 lab/lab.py status                                 # the dashboard's JSON
    python3 lab/lab.py stop                                   # remove leftover lab containers
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(ROOT / "evaluation"))
sys.path.insert(0, str(ROOT / "watcher"))
from watcher import dotenv, excerpt, follow, turn_key  # noqa: E402

LAB = ROOT / ".lab"
STATE = LAB / "state.json"
IMAGE = "infinity-organism"
LABEL = "infinity-lab"
FIRST_PORT = 8200
CONTAINER_PORT = 9000
NOT_INHERITED = ("evaluation", "lab", "watcher")  # the grader and the lab stay out of the organisms' world
QUOTA_TEXT = re.compile(r"usage limit|rate limit|limit reached|hit your limit|out of (extra )?usage", re.I)
QUOTA_FALLBACK_SECONDS = 900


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
        self.model = None
        self.calls = self.errors = self.deaths = self.observations = 0
        self.recent = []
        self.pending = {}
        self.last_change = time.monotonic()
        self.accepted = 0       # foreground turns accepted so far; a goal belongs to a later one

    def poll(self):
        events, self.offset = follow(self.path, self.offset)
        for event in events:
            self.handle(event)
        if events:
            self.last_change = time.monotonic()
        return events

    def handle(self, e):
        name, foreground = e.get("event"), e.get("task_id") == "foreground"
        if name == "prompt.accepted" and foreground:
            self.accepted += 1
            self.turn = {"id": e.get("turn_id"), "text": e.get("text") or "", "calls": 0, "errors": 0,
                         "started": e.get("timestamp"), "seq": self.accepted}
            self.model = e.get("model") or self.model
        elif self.turn and foreground and e.get("turn_id") == self.turn["id"] and (
                name == "assistant.completed"
                or name == "task.status" and e.get("status") in ("failed", "cancelled")):
            ok = name == "assistant.completed"
            self.last_turn = dict(self.turn, ok=ok, ended=e.get("timestamp") or time.time(),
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
                if isinstance(value, (int, float)):
                    self.usage[key] += value
            if isinstance(usage.get("rate_limit"), dict):
                self.window = usage["rate_limit"]
        elif name == "process.died":
            self.deaths += 1
            self.turn = None  # the interrupted turn ended with the process; a revival turn may follow
        elif name == "watcher.observation":
            self.observations += 1


def quota_block(view, now):
    """Unix second until which the subscription refuses this organism's work, or None."""
    window = view.window if isinstance(view.window, dict) else {}
    windows = [window, *(w for w in (window.get("unifiedWindows") or {}).values() if isinstance(w, dict))]
    refused = [w.get("resetsAt") for w in windows if w.get("status") == "rejected"]
    if refused:
        until = max((r for r in refused if isinstance(r, (int, float))), default=now + QUOTA_FALLBACK_SECONDS)
        if until > now:
            return until
    last = view.last_turn
    if last and not last["ok"] and QUOTA_TEXT.search(last["error"] or ""):
        until = (last["ended"] or now) + QUOTA_FALLBACK_SECONDS
        if until > now:
            return until
    return None


def window_utilization(window):
    """{'five_hour': 0.63, 'seven_day': 0.39} from a provider window report."""
    windows = (window or {}).get("unifiedWindows") if isinstance(window, dict) else None
    return {name: w.get("utilization") for name, w in (windows or {}).items() if isinstance(w, dict)}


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
        self.seen_deaths = 0
        self.pending_seq = 0       # accepted-turn count when the pending goal was posted

    def step(self, goals, now, blocked, post):
        """Follow the journal and hand out the next goal once the organism is idle."""
        view = self.view
        view.poll()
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
            refused = not view.last_turn["ok"] and QUOTA_TEXT.search(view.last_turn["error"] or "")
            self.goal_index += 0 if refused else 1
            self.goal_turn = None
        idle = view.turn is None and not self.pending_goal and not self.goal_turn
        if idle and not blocked and self.goal_index < len(goals) and post(self, goals[self.goal_index]):
            self.pending_goal, self.pending_seq = goals[self.goal_index], view.accepted
            idle = False
        self.status = ("quota" if blocked and idle else "done" if idle and self.goal_index >= len(goals)
                       else "idle" if idle else "working")

    def snapshot(self, goals, now):
        view = self.view
        turn = view.turn
        return {
            "id": self.id, "parent": self.parent, "generation": self.generation, "status": self.status,
            "url": f"http://127.0.0.1:{self.port}/", "exit_code": self.exit_code,
            "goal": {"index": self.goal_index, "total": len(goals),
                     "text": goals[self.goal_index] if self.goal_index < len(goals) else None},
            "turn": turn and {"id": turn["id"], "text": excerpt(turn["text"], 300), "calls": turn["calls"],
                              "errors": turn["errors"], "seconds": int(now - (turn["started"] or now))},
            "last_turn": view.last_turn and {"id": view.last_turn["id"], "ok": view.last_turn["ok"],
                                             "error": excerpt(view.last_turn["error"] or "", 300)},
            "calls": view.calls, "errors": view.errors, "deaths": view.deaths,
            "observations": view.observations, "model": view.model,
            "quiet_seconds": int(time.monotonic() - view.last_change),
            "usage": view.usage, "window": window_utilization(view.window),
            "recent_calls": view.recent, "stats": self.stats,
        }


# ---------------------------------------------------------------- genomes and selection

def rank_key(meta):
    """Solve rate first, then cost, then time; unmeasured genomes last."""
    score = meta.get("score")
    if not score:
        return (1, 0, 0, 0)
    return (0, -score["solve_rate"], score["usd"], score["seconds"])


def select_parents(archive, top, population):
    """Parents for POPULATION children: the TOP genomes of the whole archive, round robin by rank."""
    best = sorted(archive, key=rank_key)[:top]
    return [best[i % len(best)]["id"] for i in range(population)] if best else []


def score(tasks):
    """One genome's measurement. A task without a solved trial adds no cost or time; solve rate ranks first."""
    trials = sum(agg.get("trials", 0) for agg in tasks.values())
    solved = sum(agg.get("solved", 0) for agg in tasks.values())
    return {"solved": solved, "trials": trials, "solve_rate": solved / trials if trials else 0.0,
            "usd": round(sum(agg.get("median_usd") or 0 for agg in tasks.values()), 6),
            "seconds": round(sum(agg.get("median_seconds") or 0 for agg in tasks.values()), 1),
            "tasks": {task: {"solved": agg.get("solved", 0), "trials": agg.get("trials", 0),
                             "usd": agg.get("median_usd"), "seconds": agg.get("median_seconds")}
                      for task, agg in tasks.items()}}


def measure(genome_root, out, trials, levels):
    """Run curriculum tasks against GENOME_ROOT from outside, on OpenRouter, as the curriculum does."""
    import curriculum
    from harness_compare import run_workload
    tasks = {}
    for level in curriculum.LEVELS:
        if levels and level["name"] not in levels:
            continue
        with ThreadPoolExecutor(max_workers=2) as pool:
            futures = {task: pool.submit(run_workload, task, harnesses=("infinity",), trials=trials,
                                         mode=curriculum.DEFAULT_MODE, pin_provider=curriculum.DEFAULT_PIN,
                                         source=genome_root, output=out / task, quiet=True)
                       for task in curriculum.tasks_of(level)}
            for task, future in futures.items():
                tasks[task] = future.result()["aggregate"].get("infinity", {"trials": 0, "solved": 0})
    return score(tasks)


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


def copy_genome(source, dest):
    shutil.copytree(source, dest, ignore=shutil.ignore_patterns(".*", "__pycache__", "*.fasl"))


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
        self.levels = [name for name in args.levels.split(",") if name] if args.levels else []
        self.archive_dir = LAB / "archive"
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
            metas.append(json.loads(meta_path.read_text(encoding="utf-8")))
        return metas

    def save_meta(self, meta):
        atomic_write_json(self.archive_dir / meta["id"] / "meta.json", meta)

    def measure_genome(self, meta):
        self.phase = f"measuring {meta['id']}"
        self.publish()
        out = LAB / "measure" / f"{meta['id']}-{int(time.time())}"
        try:
            meta["score"] = measure(self.archive_dir / meta["id"], out, self.args.trials, self.levels)
        except Exception as error:  # a genome that breaks the harness ranks last, with the reason kept
            meta["score"], meta["measure_error"] = None, excerpt(str(error), 500)
        meta["measured_at"] = int(time.time())
        self.save_meta(meta)

    # organisms
    def post(self, organism, text):
        body = json.dumps({"text": text, "reasoning": self.args.effort}).encode()
        request = urllib.request.Request(f"http://127.0.0.1:{organism.port}/api/prompts", data=body,
                                         headers={"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(request, timeout=10):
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
        claude_home = orgdir / "claude"
        claude_home.mkdir(mode=0o700)
        # shortcut: each organism gets a copy of the host login; if a long run makes it refresh the token,
        # the host's claude may have to log in again. Upgrade to a shared credentials directory when runs get longer.
        credentials = Path.home() / ".claude" / ".credentials.json"
        shutil.copy2(credentials, claude_home / ".credentials.json")
        organism = Organism(oid, parent, self.generation, FIRST_PORT + index, orgdir)
        docker("rm", "-f", organism.container)
        started = docker(
            "run", "-d", "--init", "--name", organism.container, "--label", LABEL,
            "-p", f"127.0.0.1:{organism.port}:{CONTAINER_PORT}",
            "-v", f"{organism.workspace}:/organism",
            "-v", f"{self.claude_bin}:/usr/local/bin/claude:ro",
            "-v", f"{claude_home}:/home/organism/.claude",
            "-e", f"INFINITY_PORT={organism.port}", "-e", "INFINITY_PROVIDER=claude",
            "-e", f"INFINITY_CLAUDE_MODEL={self.args.model}",
            "-e", "INFINITY_WATCH=0", "-e", "INFINITY_WATCHER=0", "-e", "INFINITY_GUI_SOCKET=",
            "-e", f"INFINITY_TURN_USD={self.args.turn_usd}", "-e", "DISABLE_AUTOUPDATER=1",
            "--memory", self.args.memory, "--cpus", str(self.args.cpus), "--pids-limit", "1024",
            IMAGE)
        if started.returncode != 0:
            organism.status, organism.exit_code = "dead", started.stderr.strip()[-300:]
        else:
            # The watcher runs on the host, outside the organism's reach, with the lab's reviewer key.
            log = (orgdir / "watcher.log").open("w")
            organism.watcher = subprocess.Popen([sys.executable, str(ROOT / "watcher" / "watcher.py"),
                                                 str(organism.workspace)], stdout=log, stderr=log, env=self.env)
        return organism

    def retire(self, organism):
        if organism.watcher:
            organism.watcher.terminate()
        docker("stop", "-t", "20", organism.container, timeout=60)
        logs = docker("logs", organism.container)
        (organism.orgdir / "container.log").write_text(logs.stdout + logs.stderr, encoding="utf-8")
        docker("rm", "-f", organism.container)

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
            blocks = [quota_block(o.view, now_wall) for o in self.organisms]
            # One subscription feeds every organism: a refusal for one pauses all of them.
            self.blocked_until = max((b for b in blocks if b), default=None)
            if not self.blocked_until:
                self.grown_seconds += now - last
            last = now
            self.refresh_containers(with_stats=tick % 5 == 0)
            for organism in self.organisms:
                if organism.status in ("dead", "hung"):
                    continue
                organism.step(self.goals, now_wall, bool(self.blocked_until), self.post)
                if (organism.view.turn and not self.blocked_until
                        and now - organism.view.last_change > self.args.hang_minutes * 60):
                    docker("kill", organism.container)
                    organism.status = "hung"
            self.phase = "paused: subscription window used up" if self.blocked_until else "growing"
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
            "blocked_until": self.blocked_until,
            "settings": {"population": self.args.population, "top": self.args.top, "provider": "claude",
                         "model": self.args.model, "effort": self.args.effort, "trials": self.args.trials,
                         "levels": self.levels or "all"},
            "goals": self.goals,
            "organisms": [o.snapshot(self.goals, now) for o in self.organisms],
            "archive": sorted(self.archive(), key=rank_key),
        }
        with self.lock:  # measurements publish from two threads
            self.snapshot = snapshot
            atomic_write_json(STATE, snapshot)

    def run(self):
        LAB.mkdir(exist_ok=True)
        self.archive_dir.mkdir(exist_ok=True)
        self.claude_bin = claude_binary()
        self.phase = "building the organism image"
        self.publish()
        docker("build", "-q", "-t", IMAGE, "--build-arg", f"UID={os.getuid()}", "--build-arg", f"GID={os.getgid()}",
               str(HERE), check=True, timeout=1800)
        if (LAB / "base").exists():
            shutil.rmtree(LAB / "base")
        snapshot_base(LAB / "base")
        if not (self.archive_dir / "seed").exists():
            copy_genome(LAB / "base" / "src", self.archive_dir / "seed" / "src")
            self.save_meta({"id": "seed", "parent": None, "generation": 0, "status": "seed"})
        for meta in self.archive():
            if "measured_at" not in meta:
                self.measure_genome(meta)
        self.generation = max(meta.get("generation", 0) for meta in self.archive())
        bred = 0
        while not self.args.generations or bred < self.args.generations:
            self.generation += 1
            parents = select_parents(self.archive(), self.args.top, self.args.population)
            self.organisms = [self.spawn(i, parent) for i, parent in enumerate(parents)]
            self.grow()
            self.phase = "retiring"
            self.publish()
            for organism in self.organisms:
                self.retire(organism)
                try:
                    copy_genome(organism.workspace / "src", self.archive_dir / organism.id / "src")
                except OSError as error:  # an organism that destroyed or locked its body leaves no genome
                    organism.status = f"{organism.status}, no genome: {excerpt(str(error), 200)}"
                self.save_meta({"id": organism.id, "parent": organism.parent, "generation": self.generation,
                                "status": organism.status, "goals_done": organism.goal_index,
                                "deaths": organism.view.deaths, "calls": organism.view.calls,
                                "errors": organism.view.errors, "usage": organism.view.usage})
            with ThreadPoolExecutor(max_workers=2) as pool:
                list(pool.map(self.measure_genome, [m for m in self.archive() if "measured_at" not in m]))
            bred += 1
        self.phase = "finished"
        self.publish()

    def stop_all(self):
        for organism in self.organisms:
            if organism.watcher:
                organism.watcher.terminate()
        ids = docker("ps", "-aq", "--filter", f"label={LABEL}").stdout.split()
        if ids:
            docker("rm", "-f", *ids)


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
    run.add_argument("--generations", type=int, default=0, help="0 runs until stopped")
    run.add_argument("--top", type=int, default=3, help="parents come from this many best genomes of the archive")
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
    args = parser.parse_args()
    if args.command == "status":
        print(STATE.read_text(encoding="utf-8") if STATE.exists() else "{}")
        return
    if args.command == "stop":
        ids = docker("ps", "-aq", "--filter", f"label={LABEL}").stdout.split()
        if ids:
            docker("rm", "-f", *ids)
        return

    def interrupt(*_):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, interrupt)
    lab = Lab(args)
    serve(lab, args.port)
    print(f"Lab dashboard: http://127.0.0.1:{args.port}/", flush=True)
    try:
        lab.run()
    except KeyboardInterrupt:
        pass
    finally:
        lab.stop_all()


if __name__ == "__main__":
    main()
