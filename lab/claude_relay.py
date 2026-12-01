#!/usr/bin/python3
"""Run a lab body's Claude Code calls on the host's Claude subscription without giving the body a login or network.

In a lab container this file is the `claude` executable. It hands its arguments and stdio to the host relay and runs
the body's own MCP server locally, so Claude's tool calls come back to the body. On the host, the relay starts the
official Claude Code binary in a Bubblewrap sandbox with the pinned model and effort, a fresh configuration directory
and only the login's short-lived access token on a pipe. The sandbox sees system files and its own session directory,
nothing of the user's home, so a mention such as @/home/... in a body's prompt cannot read host files. The relay reads
the trusted cost and subscription windows from the binary's own stream."""

import contextlib
import json
import math
import os
from pathlib import Path
import re
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

GUEST_SOCKET = "/claude-relay.sock"
SOCKET_NAME = "relay.sock"
SANDBOX_CLAUDE = "/opt/infinity/claude"
SANDBOX_RELAY = "/opt/infinity/claude_relay.py"
TUNNEL_FLAG = "--infinity-mcp-tunnel"
MCP_SERVER = "infinity"
MAX_HEADER = 4 * 1024 * 1024    # the arguments carry the body's system prompt
MAX_LINE = 16 * 1024 * 1024     # one stream-json message; a fresh worker receives the whole transcript at once
MCP_WAIT = 20                   # seconds for both ends of a session's MCP channel to arrive
REFRESH_LEAD = 300              # let the official CLI refresh the login once less than this is left
QUOTA_PAUSE = 900               # seconds to wait on a limit message that names no window
GRADING_LIMITS = {"sessions": 24, "concurrent": 6, "input_bytes": 64 * 1024 * 1024}
GROWTH_LIMITS = {"sessions": 2000, "concurrent": 8, "input_bytes": 2 * 1024 * 1024 * 1024}
QUOTA_TEXT = re.compile(r"usage limit|rate limit|limit reached|hit your limit|out of (extra )?usage", re.I)
BODY_TEXT = re.compile(r"prompt is too long|context (window|length)|interrupt", re.I)
SWITCHES = frozenset(("-p", "--print", "--verbose", "--include-partial-messages", "--no-session-persistence",
                      "--disable-slash-commands", "--strict-mcp-config", "--safe-mode"))
TEXT_OPTIONS = frozenset(("--system-prompt", "--append-system-prompt", "--mcp-config"))
SANDBOX_ENV = {"DISABLE_AUTOUPDATER": "1", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
               "DISABLE_TELEMETRY": "1", "DISABLE_ERROR_REPORTING": "1"}


class ClaudeRelayError(RuntimeError):
    """The trusted Claude subscription relay could not be provisioned, or the lab must stop using it."""


class ClaudeQuotaError(ClaudeRelayError):
    """The subscription refuses more work until a window resets, or the share kept for the user is reached."""

    def __init__(self, message, resets_at=None, window=None):
        super().__init__(message)
        self.resets_at, self.window = resets_at, window


class _Invalid(ValueError):
    """Malformed or disallowed guest input."""


def _unique(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise _Invalid("duplicate field")
    return result


def _decode(data):
    try:
        value = json.loads(data, object_pairs_hook=_unique,
                           parse_constant=lambda _: (_ for _ in ()).throw(_Invalid("non-finite number")))
    except (ValueError, RecursionError, UnicodeDecodeError) as exc:
        raise _Invalid("invalid JSON") from exc
    if not isinstance(value, dict):
        raise _Invalid("expected an object")
    return value


def _encode(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode("utf-8") + b"\n"


# ---------------------------------------------------------------- what a guest may ask for

def parse_arguments(argv, model, effort):
    """The parts of a body's `claude` command line the host honours. Anything that could widen the sandbox, change
    the pinned model or effort, or load host configuration is refused."""
    if not isinstance(argv, list) or len(argv) > 64 or not all(isinstance(arg, str) for arg in argv):
        raise _Invalid("invalid arguments")
    fixed = {"--tools": "", "--setting-sources": "", "--input-format": "stream-json", "--output-format": "stream-json",
             "--permission-mode": "dontAsk", "--allowedTools": f"mcp__{MCP_SERVER}__*", "--model": model,
             "--effort": effort, "--system-prompt-snapshot": "off"}
    options = {"partial": False, "mcp": None, "system": None, "append": None}
    seen, index = set(), 0
    while index < len(argv):
        flag, value = argv[index], None
        if flag.startswith("--") and "=" in flag:
            flag, value = flag.split("=", 1)
        if flag in seen and flag not in SWITCHES:
            raise _Invalid(f"repeated {flag}")
        seen.add(flag)
        if flag in SWITCHES:
            if value is not None:
                raise _Invalid(f"{flag} takes no value")
            options["partial"] |= flag == "--include-partial-messages"
            index += 1
            continue
        if flag not in fixed and flag not in TEXT_OPTIONS:
            raise _Invalid(f"unsupported argument {flag}")
        if value is None:
            if index + 1 >= len(argv):
                raise _Invalid(f"missing value for {flag}")
            value, index = argv[index + 1], index + 2
        else:
            index += 1
        if flag in fixed and value != fixed[flag]:
            raise _Invalid(f"{flag} is {fixed[flag]!r} in this lab")
        if flag == "--system-prompt":
            options["system"] = value
        elif flag == "--append-system-prompt":
            options["append"] = value
        elif flag == "--mcp-config":
            options["mcp"] = mcp_server(value)
    if not seen & {"-p", "--print"}:
        raise _Invalid("only print mode is available in this lab")
    return options


def mcp_server(config):
    """(command, args) of the body's own MCP server, which runs inside the body's container, never on the host."""
    servers = _decode(config).get("mcpServers")
    server = servers.get(MCP_SERVER) if isinstance(servers, dict) else None
    if (not isinstance(servers, dict) or set(servers) != {MCP_SERVER} or not isinstance(server, dict)
            or set(server) - {"command", "args", "type"} or server.get("type", "stdio") != "stdio"
            or not isinstance(server.get("command"), str) or not server["command"]
            or not isinstance(server.get("args", []), list)
            or not all(isinstance(arg, str) for arg in server.get("args", []))):
        raise _Invalid(f"the MCP configuration must define only the {MCP_SERVER!r} stdio server")
    return server["command"], list(server.get("args", []))


def host_arguments(options, model, effort, tunnel=None):
    """The official binary's arguments: built here, never copied from the guest."""
    args = ["-p", "--tools", "", "--strict-mcp-config", "--setting-sources", "", "--disable-slash-commands",
            "--no-session-persistence", "--system-prompt-snapshot", "off", "--input-format", "stream-json",
            "--output-format", "stream-json", "--verbose", "--model", model, "--effort", effort]
    if options["partial"]:
        args.append("--include-partial-messages")
    if tunnel:
        server = {"command": "/usr/bin/python3", "args": ["-I", SANDBOX_RELAY, TUNNEL_FLAG, tunnel]}
        args += ["--mcp-config", json.dumps({"mcpServers": {MCP_SERVER: server}}),
                 "--permission-mode", "dontAsk", "--allowedTools", f"mcp__{MCP_SERVER}__*"]
    else:
        args.append("--safe-mode")
    if options["system"] is not None:
        args += ["--system-prompt", options["system"]]
    if options["append"] is not None:
        args += ["--append-system-prompt", options["append"]]
    return args


def guest_message(line):
    """One stdin message from the body, rebuilt from its allowed fields: (bytes, starts a turn)."""
    message = _decode(line)
    kind = message.get("type")
    if kind == "user":
        body = message.get("message")
        if (set(message) - {"type", "message", "session_id", "parent_tool_use_id"} or not isinstance(body, dict)
                or set(body) - {"role", "content"} or body.get("role") != "user"):
            raise _Invalid("invalid user message")
        content = body.get("content")
        if isinstance(content, str):
            content = [{"type": "text", "text": content}]
        if (not isinstance(content, list) or not content
                or not all(isinstance(block, dict) and not set(block) - {"type", "text"}
                           and block.get("type") == "text" and isinstance(block.get("text"), str) for block in content)):
            raise _Invalid("only text input is available in this lab")
        return _encode({"type": "user", "message": {"role": "user", "content": [
            {"type": "text", "text": block["text"]} for block in content]}}), True
    if kind == "control_request":
        request = message.get("request")
        if (set(message) - {"type", "request_id", "request"} or not isinstance(message.get("request_id"), str)
                or not isinstance(request, dict) or request.get("subtype") not in ("initialize", "interrupt")):
            raise _Invalid("unsupported control request")
        return _encode({"type": "control_request", "request_id": message["request_id"],
                        "request": {"subtype": request["subtype"]}}), False
    raise _Invalid("unsupported message")


def refusal(text):
    """A stream-json error result, so the body's transport reports why the relay refused."""
    return _encode({"type": "result", "subtype": "error_during_execution", "is_error": True,
                    "result": f"Lab Claude relay: {text}"})


# ---------------------------------------------------------------- the subscription and the login

class Subscription:
    """The latest subscription windows any relay of this process saw, and the share kept for the user."""

    def __init__(self):
        self.lock = threading.Lock()
        self.windows = {}
        self.reserve = 0.0

    def update(self, info):
        if not isinstance(info, dict):
            return
        windows = info.get("unifiedWindows")
        observed = dict(windows) if isinstance(windows, dict) else {}
        kind = info.get("rateLimitType")
        if info.get("status") == "rejected" and isinstance(kind, str):
            observed[kind] = {**(observed.get(kind) or {}), "status": "rejected",
                              "utilization": 1.0, "resetsAt": info.get("resetsAt")}
        with self.lock:
            for name, window in observed.items():
                resets = window.get("resetsAt") if isinstance(window, dict) else None
                used = window.get("utilization") if isinstance(window, dict) else None
                if (isinstance(name, str) and type(resets) in (int, float) and math.isfinite(resets)
                        and type(used) in (int, float) and math.isfinite(used) and used >= 0):
                    self.windows[name] = {"utilization": float(used), "resets_at": float(resets),
                                          "status": window.get("status")}

    def _blocking(self, now, reserve):
        with self.lock:
            blocked = [(name, w) for name, w in self.windows.items() if w["resets_at"] > now
                       and (w["status"] == "rejected" or w["utilization"] >= 1 - reserve)]
        if not blocked:
            return None
        name, window = max(blocked, key=lambda item: item[1]["resets_at"])
        reason = ("refuses more work" if window["status"] == "rejected" or reserve == 0
                  else f"is at {window['utilization']:.0%}, the lab's limit with {reserve:.0%} kept for you")
        return ClaudeQuotaError(f"The Claude subscription's {name.replace('_', '-')} window {reason}.",
                                window["resets_at"], name)

    def rejected(self, now=None):
        """The window that refuses work outright, or None."""
        return self._blocking(time.time() if now is None else now, 0.0)

    def limit(self, now=None):
        """The window that is spent down to the user's reserve, or None. The lab checks this between phases."""
        return self._blocking(time.time() if now is None else now, self.reserve)

    def utilization(self):
        with self.lock:
            return {name: w["utilization"] for name, w in self.windows.items()}


SUBSCRIPTION = Subscription()


class ClaudeLogin:
    """The host's own Claude Code login. Hand out its access token, never the refresh token; when it is due, the
    official CLI refreshes it in the user's own configuration, exactly as an interactive session would."""

    def __init__(self, binary, model, effort, path=None):
        self.binary, self.model, self.effort = str(binary), model, effort
        root = os.environ.get("CLAUDE_CONFIG_DIR") or str(Path.home() / ".claude")
        self.path = Path(path) if path else Path(root) / ".credentials.json"
        self.lock = threading.Lock()

    def read(self):
        try:
            oauth = json.loads(self.path.read_text(encoding="utf-8"))["claudeAiOauth"]
            token, expires = oauth["accessToken"], oauth["expiresAt"]
        except (OSError, ValueError, KeyError, TypeError) as exc:
            raise ClaudeRelayError("the lab needs the host's Claude Code login; run `claude` and log in") from exc
        if (not isinstance(token, str) or not re.fullmatch(r"[A-Za-z0-9._~+/=-]{20,4096}", token)
                or type(expires) not in (int, float) or not math.isfinite(expires)):
            raise ClaudeRelayError("the host's Claude Code login has an unexpected format")
        return token, expires / 1000

    def token(self, seconds):
        """An access token valid for at least SECONDS more; waits for and triggers the CLI's own refresh if needed."""
        with self.lock:
            refreshes = 0
            while True:
                token, expires = self.read()
                left = expires - time.time()
                if left >= seconds:
                    return token
                if left > REFRESH_LEAD:
                    time.sleep(min(left - REFRESH_LEAD, 60))  # the user's own sessions may refresh it meanwhile
                    continue
                if refreshes >= 6:
                    raise ClaudeRelayError("the Claude Code login could not be refreshed; run `claude` on the host")
                refreshes += 1
                self.refresh()
                if self.read()[1] <= expires:
                    time.sleep(60)  # the CLI refreshes once it considers the token due

    def refresh(self):
        env = {key: value for key, value in os.environ.items()
               if not key.startswith("CLAUDE_CODE_OAUTH_TOKEN") and key not in ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN")}
        with tempfile.TemporaryDirectory(prefix="infinity-claude-login-") as cwd:
            with contextlib.suppress(OSError, subprocess.TimeoutExpired):
                subprocess.run([self.binary, "-p", "--safe-mode", "--tools", "", "--setting-sources", "",
                                "--strict-mcp-config", "--disable-slash-commands", "--no-session-persistence",
                                "--model", self.model, "--effort", self.effort, "Reply with ok."],
                               cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL, timeout=120)


# ---------------------------------------------------------------- the host side

def _system_binds():
    """Read-only system paths for the sandboxed binary: libraries, certificates and name resolution."""
    binds = ["--ro-bind", "/usr", "/usr"]
    for path in ("/lib", "/lib64", "/bin", "/sbin"):
        if os.path.islink(path):
            binds += ["--symlink", os.readlink(path), path]
        elif os.path.isdir(path):
            binds += ["--ro-bind", path, path]
    for path in ("/etc/ssl", "/etc/ca-certificates", "/etc/pki", "/etc/resolv.conf", "/etc/hosts",
                 "/etc/nsswitch.conf", "/etc/localtime"):
        if os.path.exists(path):
            binds += ["--ro-bind", path, path]
    return binds


def sandbox_command(bwrap, binary, script, session, args):
    return [bwrap, "--unshare-all", "--share-net", "--die-with-parent", "--new-session", *_system_binds(),
            "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp",
            "--ro-bind", str(binary), SANDBOX_CLAUDE, "--ro-bind", str(script), SANDBOX_RELAY,
            "--bind", str(session), "/session", "--chdir", "/session/cwd", "--remount-ro", "/",
            SANDBOX_CLAUDE, *args]


def sandbox_environment(token_fd):
    env = {"PATH": "/usr/bin:/bin", "HOME": "/session/home", "CLAUDE_CONFIG_DIR": "/session/home/.claude",
           "LANG": "C.UTF-8", "TMPDIR": "/tmp", "CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR": str(token_fd), **SANDBOX_ENV}
    if os.path.exists("/etc/ssl/certs/ca-certificates.crt"):
        env["SSL_CERT_FILE"] = "/etc/ssl/certs/ca-certificates.crt"
    return env


def _pump(read, write):
    """Copy bytes until READ ends or either side fails."""
    try:
        while True:
            data = read(65536)
            if not data:
                return
            write(data)
    except (OSError, ValueError):
        return


class _Session:
    def __init__(self, relay, number, sid):
        self.relay, self.number, self.id = relay, number, sid
        self.directory = relay.directory / f"s{number}"
        self.process = None
        self.cost = 0.0
        self.pending = 0
        self.interrupted = False
        self.refused = None
        self.stderr = []


class _Relay:
    def __init__(self, directory, listener, binary, model, effort, timeout, login, limits):
        self.directory, self.listener = Path(directory), listener
        self.binary, self.model, self.effort, self.login = binary, model, effort, login
        self.script = Path(__file__).resolve()
        self.bwrap = shutil.which("bwrap")
        self.deadline = time.monotonic() + timeout
        self.limits = limits
        self.lock = threading.Lock()
        self.changed = threading.Condition(self.lock)
        self.closed = threading.Event()
        self.sessions, self.guest_mcp, self.threads = {}, {}, []
        self.started = self.input_bytes = 0
        self.usd = 0.0
        self.unknown = self.provider_error = False
        self.quota = None
        self._expired = None
        self.thread = threading.Thread(target=self._serve, name="claude-relay", daemon=True)

    @property
    def expired(self):
        return self._expired if self._expired is not None else time.monotonic() >= self.deadline

    def metrics(self):
        """(trusted API-price cost in dollars or None if any turn's cost is unknown, provider failure)."""
        with self.lock:
            running = list(self.sessions.values())
            if self.unknown or any(session.pending for session in running):
                return None, self.provider_error
            return self.usd + sum(session.cost for session in running), self.provider_error

    def spent(self):
        """Known cost so far, a lower bound while turns are open or were cut off; for display only."""
        with self.lock:
            return self.usd + sum(session.cost for session in self.sessions.values())

    def disarm(self):
        self._expired = self.expired
        self.closed.set()
        with self.lock:
            processes = [s.process for s in self.sessions.values() if s.process]
            self.changed.notify_all()
        for process in processes:
            with contextlib.suppress(OSError):
                process.kill()
        self.thread.join()
        for thread in list(self.threads):
            thread.join(timeout=10)

    def _spawn(self, target, *args):
        thread = threading.Thread(target=target, args=args, daemon=True)
        with self.lock:
            self.threads = [t for t in self.threads if t.is_alive()] + [thread]
        thread.start()
        return thread

    def _serve(self):
        self.listener.settimeout(0.05)
        while not self.closed.is_set():
            if self.expired:
                self._kill_all()
            try:
                conn, _ = self.listener.accept()
            except TimeoutError:
                continue
            except OSError:
                return
            self._spawn(self._connection, conn)

    def _kill_all(self):
        with self.lock:
            processes = [s.process for s in self.sessions.values() if s.process and s.process.poll() is None]
        for process in processes:
            with contextlib.suppress(OSError):
                process.kill()

    def _connection(self, conn):
        with conn:
            try:
                conn.settimeout(10)
                reader = conn.makefile("rb", buffering=65536)
                header = reader.readline(MAX_HEADER + 1)
                if not header.endswith(b"\n"):
                    return
                info = _decode(header)
                sid = info.get("session")
                if not isinstance(sid, str) or not re.fullmatch(r"[0-9a-f]{32}", sid):
                    return
                conn.settimeout(None)
                if info.get("channel") == "mcp" and set(info) == {"channel", "session"}:
                    self._guest_mcp(sid, conn, reader)
                elif info.get("channel") == "stdio" and set(info) == {"channel", "session", "argv"}:
                    self._session(sid, info["argv"], conn, reader)
            except (OSError, _Invalid):
                return
            finally:
                with contextlib.suppress(NameError, OSError):
                    reader.close()

    def _guest_mcp(self, sid, conn, reader):
        """Hand the body's MCP channel to its session and keep the connection open until the session ends."""
        done = threading.Event()
        with self.lock:
            if len(self.guest_mcp) >= 16 or sid in self.guest_mcp:
                return
            self.guest_mcp[sid] = (conn, reader, done)
            self.changed.notify_all()
        unclaimed = time.monotonic() + MCP_WAIT
        while not done.wait(0.5) and not self.closed.is_set():
            with self.lock:
                if time.monotonic() > unclaimed and sid not in self.sessions:
                    break
        with self.lock:
            self.guest_mcp.pop(sid, None)

    def _admit(self, sid):
        with self.lock:
            if self.quota or self.closed.is_set() or self.expired:
                return None, "the trial or growth time is over" if not self.quota else str(self.quota)
            rejected = SUBSCRIPTION.rejected()
            if rejected:
                self.quota = rejected
                return None, str(rejected)
            if sid in self.sessions:
                return None, "duplicate session"
            if self.started >= self.limits["sessions"] or len(self.sessions) >= self.limits["concurrent"]:
                return None, "too many Claude sessions in this trial"
            self.started += 1
            session = self.sessions[sid] = _Session(self, self.started, sid)
            return session, None

    def _session(self, sid, argv, conn, reader):
        try:
            options = parse_arguments(argv, self.model, self.effort)
        except _Invalid as exc:
            conn.sendall(refusal(str(exc)))
            return
        session, reason = self._admit(sid)
        if session is None:
            conn.sendall(refusal(reason))
            return
        try:
            self._run(session, options, conn, reader)
        finally:
            with self.lock:
                self.sessions.pop(sid, None)
                self.usd += session.cost
                self.unknown |= bool(session.pending)
                self.changed.notify_all()
            shutil.rmtree(session.directory, ignore_errors=True)

    def _run(self, session, options, conn, reader):
        try:
            token = self.login.token(30)
        except ClaudeRelayError as exc:
            with self.lock:
                self.provider_error = True
            conn.sendall(refusal(str(exc)))
            return
        (session.directory / "home").mkdir(parents=True)
        (session.directory / "cwd").mkdir()
        listener = None
        if options["mcp"]:
            listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            listener.bind(str(session.directory / "mcp.sock"))
            listener.listen(1)
            listener.settimeout(MCP_WAIT)
        command = sandbox_command(self.bwrap, self.binary, self.script, session.directory,
                                  host_arguments(options, self.model, self.effort,
                                                 "/session/mcp.sock" if listener else None))
        read_fd, write_fd = os.pipe()
        try:
            os.write(write_fd, token.encode("ascii"))
            os.close(write_fd)
            write_fd = None
            session.process = subprocess.Popen(command, cwd="/", env=sandbox_environment(read_fd), pass_fds=(read_fd,),
                                               stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        finally:
            os.close(read_fd)
            if write_fd is not None:
                os.close(write_fd)
        process = session.process
        try:
            if self.closed.is_set():
                process.kill()
            pumps = [self._spawn(self._from_guest, session, reader), self._spawn(self._to_guest, session, conn),
                     self._spawn(self._errors, session)]
            if listener:
                pumps.append(self._spawn(self._mcp, session, listener))
            while process.poll() is None:
                if self.closed.is_set() or self.expired:
                    process.kill()
                try:
                    process.wait(timeout=0.2)
                except subprocess.TimeoutExpired:
                    continue
            for pump in pumps[1:3]:
                pump.join(timeout=10)
            if session.refused:
                with contextlib.suppress(OSError):
                    conn.sendall(refusal(session.refused))
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            for stream in (process.stdin, process.stdout, process.stderr):
                with contextlib.suppress(OSError, ValueError):
                    stream.close()
            with contextlib.suppress(OSError):
                conn.shutdown(socket.SHUT_RDWR)
            if listener:
                listener.close()
            with self.lock:
                entry = self.guest_mcp.get(session.id)
            if entry:
                with contextlib.suppress(OSError):
                    entry[0].shutdown(socket.SHUT_RDWR)

    def _from_guest(self, session, reader):
        stdin = session.process.stdin
        try:
            while True:
                line = reader.readline(MAX_LINE + 1)
                if not line:
                    break
                if not line.endswith(b"\n"):
                    raise _Invalid("message too long")
                with self.lock:
                    self.input_bytes += len(line)
                    if self.input_bytes > self.limits["input_bytes"]:
                        raise _Invalid("input budget exhausted")
                data, turn = guest_message(line)
                with self.lock:
                    session.pending += turn
                    session.interrupted |= b'"interrupt"' in data and not turn
                stdin.write(data)
                stdin.flush()
        except _Invalid as exc:
            session.refused = str(exc)
            with contextlib.suppress(OSError):
                session.process.kill()
        except (OSError, ValueError):
            with contextlib.suppress(OSError):
                session.process.kill()
        finally:
            with contextlib.suppress(OSError, ValueError):
                stdin.close()

    def _to_guest(self, session, conn):
        stdout = session.process.stdout
        connected = True
        while True:
            try:
                line = stdout.readline(MAX_LINE + 1)
            except (OSError, ValueError):
                return
            if not line:
                return
            self._observe(session, line)
            if connected:
                try:
                    conn.sendall(line)
                except OSError:
                    connected = False
                    with contextlib.suppress(OSError):
                        session.process.kill()

    def _errors(self, session):
        for line in session.process.stderr:
            session.stderr = (session.stderr + [line[:500].decode("utf-8", "replace").strip()])[-5:]

    def _observe(self, session, line):
        try:
            event = json.loads(line)
        except (ValueError, RecursionError):
            return
        if not isinstance(event, dict):
            return
        if event.get("type") == "rate_limit_event":
            SUBSCRIPTION.update(event.get("rate_limit_info"))
            rejected = SUBSCRIPTION.rejected()
            if rejected:
                with self.lock:
                    self.quota = self.quota or rejected
        elif event.get("type") == "result":
            cost = event.get("total_cost_usd")
            failed = event.get("is_error") is True or str(event.get("subtype", "")).startswith("error")
            text = event.get("result") if isinstance(event.get("result"), str) else str(event.get("subtype"))
            with self.lock:
                session.pending = max(0, session.pending - 1)
                if type(cost) in (int, float) and math.isfinite(cost) and cost >= session.cost:
                    session.cost = float(cost)
                elif not failed:
                    self.unknown = True
                window = SUBSCRIPTION.rejected() if failed else None
                if window:
                    self.quota = self.quota or window
                elif failed and QUOTA_TEXT.search(text):
                    # Limit text without a refused window: pause briefly rather than score or stop the run.
                    self.quota = self.quota or ClaudeQuotaError(f"Claude reported a limit: {text[:300]}",
                                                                time.time() + QUOTA_PAUSE, "five_hour")
                elif (failed and not session.interrupted and not BODY_TEXT.search(text)
                      and not self.closed.is_set() and not self.expired):
                    self.provider_error = True

    def _mcp(self, session, listener):
        """Join the sandboxed binary's MCP tunnel to the body's MCP server in its container."""
        try:
            tunnel, _ = listener.accept()
        except OSError:
            return
        with tunnel:
            deadline = time.monotonic() + MCP_WAIT
            with self.lock:
                while session.id not in self.guest_mcp and not self.closed.is_set():
                    left = deadline - time.monotonic()
                    if left <= 0:
                        return
                    self.changed.wait(left)
                entry = self.guest_mcp.get(session.id)
            if entry is None:
                return
            guest, reader, done = entry
            try:
                tunnel.settimeout(None)
                back = threading.Thread(target=_pump, args=(tunnel.recv, guest.sendall), daemon=True)
                back.start()
                _pump(reader.read1, tunnel.sendall)
                with contextlib.suppress(OSError):
                    tunnel.shutdown(socket.SHUT_WR)
                back.join(timeout=5)
            finally:
                done.set()


@contextlib.contextmanager
def claude_socket(directory, model, effort, timeout, *, login, binary=None, limits=None):
    """Yield the relay for one trial or growth phase: its socket in DIRECTORY, deadline and trusted cost."""
    if (not isinstance(model, str) or not re.fullmatch(r"[A-Za-z0-9._-]{1,128}", model)
            or not isinstance(effort, str) or not re.fullmatch(r"[a-z]{1,16}", effort)
            or not math.isfinite(timeout) or timeout <= 0):
        raise ClaudeRelayError("invalid Claude relay configuration")
    if not shutil.which("bwrap"):
        raise ClaudeRelayError("bubblewrap is required for the isolated Claude Code sidecar")
    path = Path(directory) / SOCKET_NAME
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
        try:
            listener.bind(str(path))
        except OSError as exc:
            raise ClaudeRelayError("cannot bind the Claude relay socket") from exc
        try:
            path.chmod(0o666)  # only this socket inode is mounted into the body's container
            listener.listen(8)
            relay = _Relay(directory, listener, binary or login.binary, model, effort, timeout, login,
                           limits or GRADING_LIMITS)
            relay.thread.start()
            try:
                yield relay
            finally:
                relay.disarm()
        finally:
            path.unlink()


# ---------------------------------------------------------------- the guest side and the tunnel

def _tunnel(path):
    """MCP stdio server of the sandboxed binary: one socket back to the relay."""
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
        conn.connect(path)
        back = threading.Thread(target=_pump, args=(conn.recv, lambda data: _write_all(1, data)), daemon=True)
        back.start()
        _pump(lambda size: os.read(0, size), conn.sendall)
        with contextlib.suppress(OSError):
            conn.shutdown(socket.SHUT_WR)
        back.join()
    return 0


def _serve_mcp(path, sid, server):
    """Run the body's own MCP server here, in its container, and connect it to the relay."""
    command, args = server
    try:
        process = subprocess.Popen([command, *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                   stderr=subprocess.DEVNULL)
    except OSError:
        return
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.connect(path)
            conn.sendall(_encode({"channel": "mcp", "session": sid}))
            back = threading.Thread(target=_pump, args=(process.stdout.read1, conn.sendall), daemon=True)
            back.start()

            def to_server(data):
                process.stdin.write(data)
                process.stdin.flush()
            _pump(conn.recv, to_server)
    except OSError:
        pass
    finally:
        process.kill()
        process.wait()


def _client(argv):
    if argv in (["--version"], ["-v"]):
        print("Claude Code through the Infinity lab relay")
        return 0
    path = os.environ.get("INFINITY_CLAUDE_RELAY_SOCKET", GUEST_SOCKET)
    sid = secrets.token_hex(16)
    server = None
    for index, arg in enumerate(argv):
        if arg == "--mcp-config" or arg.startswith("--mcp-config="):
            with contextlib.suppress(_Invalid, IndexError):
                server = mcp_server(arg.split("=", 1)[1] if "=" in arg else argv[index + 1])
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.connect(path)
            conn.sendall(_encode({"channel": "stdio", "session": sid, "argv": argv}))
            if server:
                threading.Thread(target=_serve_mcp, args=(path, sid, server), daemon=True).start()

            def upstream():
                _pump(lambda size: os.read(0, size), conn.sendall)
                with contextlib.suppress(OSError):
                    conn.shutdown(socket.SHUT_WR)
            threading.Thread(target=upstream, daemon=True).start()
            _pump(conn.recv, lambda data: _write_all(1, data))
    except OSError:
        print("cannot communicate with the lab Claude relay", file=sys.stderr)
        return 1
    return 0


def _write_all(fd, data):
    view = memoryview(data)
    while view:
        view = view[os.write(fd, view):]


if __name__ == "__main__":
    if sys.argv[1:2] == [TUNNEL_FLAG] and len(sys.argv) == 3:
        raise SystemExit(_tunnel(sys.argv[2]))
    raise SystemExit(_client(sys.argv[1:]))
