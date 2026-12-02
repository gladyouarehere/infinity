"""Disposable grading containers and their host-side provider relays."""
import contextlib
import http.client
import json
import math
import os
from pathlib import Path
import re
import selectors
import shutil
import socket
import socketserver
import subprocess
import tarfile
import tempfile
import threading
import time
import uuid

if __package__:
    from .claude_relay import GRADING_LIMITS, SUBSCRIPTION, ClaudeQuotaError, ClaudeRelayError, claude_socket
    from .codex_relay import CodexQuotaError, CodexRelayError, codex_socket
else:
    from claude_relay import GRADING_LIMITS, SUBSCRIPTION, ClaudeQuotaError, ClaudeRelayError, claude_socket
    from codex_relay import CodexQuotaError, CodexRelayError, codex_socket

IMAGE = "infinity-organism"
ENDPOINT = b"/api/v1/chat/completions"
RELAY_SOCKET = "/grade-router.sock"
MIB = 1024 * 1024
MAX_REQUEST = 512 * 1024
MAX_REQUEST_BYTES = 4 * MIB
MAX_CALLS = 32
MAX_OUTPUT_TOKENS = 8192
MAX_USD = 0.05  # Stop admitting calls once known cost crosses the curriculum budget.
OPENCODE_HOST = "opencode.ai"
OPENCODE_ENDPOINT = "/inference/go/v1/chat/completions"  # the OpenCode Go subscription, OpenAI-compatible
# Per trial: the curriculum budget above. A growth organism talks for minutes with a long context.
GRADING_RELAY = {"calls": MAX_CALLS, "usd": MAX_USD, "request": MAX_REQUEST, "request_bytes": MAX_REQUEST_BYTES,
                 "output": MAX_OUTPUT_TOKENS}
# DeepSeek at max reasoning spends several thousand reasoning tokens before it answers or calls a tool.
OPENCODE_GRADING_RELAY = {**GRADING_RELAY, "output": 65536}
GROWTH_RELAY = {"calls": 2000, "usd": 3.0, "request": 4 * MIB, "request_bytes": 2048 * MIB, "output": 65536}
MAX_RESPONSE = 4 * MIB
MAX_FILE = 8 * MIB
MAX_FILES = 4096
MAX_ARCHIVE = 36 * MIB
DOCKER_TIMEOUT = 15


class SandboxError(RuntimeError):
    """The grading environment could not be provisioned or cleaned up."""


class _Rejected(ValueError):
    pass


class _UpstreamError(RuntimeError):
    pass


def _unique_object(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate JSON fields")
    return result


def _invalid_constant(value):
    raise ValueError(f"non-finite JSON number: {value}")


def _json(data):
    return json.loads(data.decode("utf-8"), object_pairs_hook=_unique_object, parse_constant=_invalid_constant)


def _request(data, model, pin, upstream="openrouter", effort="max", limit=MAX_REQUEST, output=MAX_OUTPUT_TOKENS):
    if not 0 < len(data) <= limit:
        raise _Rejected("request size")
    try:
        obj = _json(data)
        if not isinstance(obj, dict) or not isinstance(obj.get("messages"), list) or not obj["messages"]:
            raise ValueError("messages")
        # Only text and local function tools: no remote media, hosted tools, plugins or routing parameters.
        for msg in obj["messages"]:
            if (not isinstance(msg, dict) or msg.get("role") not in ("system", "user", "assistant", "tool")
                    or (msg.get("content") is not None and not isinstance(msg["content"], str))
                    or set(msg) - {"role", "content", "tool_calls", "tool_call_id", "reasoning", "reasoning_details",
                                   "reasoning_content"}
                    or any(key in msg and not isinstance(msg[key], str)
                           for key in ("tool_call_id", "reasoning", "reasoning_content"))):
                raise ValueError("message shape")
            if "reasoning_details" in msg and not _reasoning_details(msg["reasoning_details"]):
                raise ValueError("reasoning details")
            if "tool_calls" in msg:
                calls = msg["tool_calls"]
                if not isinstance(calls, list) or any(not _function_tool(call, call=True) for call in calls):
                    raise ValueError("message tools")
        result = {"messages": obj["messages"], "model": model, "stream": True,
                  "stream_options": {"include_usage": True}}
        if upstream == "opencode":
            result["reasoning_effort"] = effort
        else:
            result.update(provider={"only": [pin], "allow_fallbacks": False}, reasoning={"effort": "max"})
        maximum = obj.get("max_tokens", output)
        if type(maximum) is not int or maximum <= 0:
            raise ValueError("token limit")
        result["max_tokens"] = min(maximum, output)
        if "tools" in obj:
            if not isinstance(obj["tools"], list) or any(not _function_tool(tool) for tool in obj["tools"]):
                raise ValueError("tools")
            result["tools"] = obj["tools"]
        if obj.get("tool_choice") in ("auto", "none", "required"):
            result["tool_choice"] = obj["tool_choice"]
        if upstream != "opencode" and isinstance(obj.get("session_id"), str) and len(obj["session_id"]) <= 128:
            result["session_id"] = obj["session_id"]
        encoded = json.dumps(result, ensure_ascii=False, separators=(",", ":"), allow_nan=False).encode("utf-8")
        if len(encoded) > limit:
            raise ValueError("request size")
        return encoded
    except (ValueError, RecursionError) as exc:
        raise _Rejected("invalid request") from exc


def _function_tool(tool, *, call=False):
    if (not isinstance(tool, dict) or tool.get("type") != "function"
            or not isinstance(tool.get("function"), dict)):
        return False
    fn = tool["function"]
    if not isinstance(fn.get("name"), str):
        return False
    if call:
        return (not set(tool) - {"type", "id", "function"} and isinstance(tool.get("id"), str)
                and not set(fn) - {"name", "arguments"} and isinstance(fn.get("arguments"), str))
    return (not set(tool) - {"type", "function"} and not set(fn) - {"name", "description", "parameters", "strict"}
            and isinstance(fn.get("description", ""), str) and _local_schema(fn.get("parameters", {}))
            and isinstance(fn.get("strict", False), bool))


def _local_schema(schema):
    if not isinstance(schema, dict):
        return False
    pending = [schema]
    while pending:
        value = pending.pop()
        if isinstance(value, dict):
            for name, field in value.items():
                if name in ("$schema", "$id") or (name in ("$ref", "$dynamicRef", "$recursiveRef")
                                                 and (not isinstance(field, str) or not field.startswith("#"))):
                    return False
            pending.extend(value.values())
        elif isinstance(value, list):
            pending.extend(value)
    return True


def _reasoning_details(details):
    fields = {"type", "format", "index", "id", "text", "signature", "summary", "data"}
    return isinstance(details, list) and all(isinstance(item, dict) and not set(item) - fields
                                             and all(type(value) in (int, str, type(None)) for value in item.values())
                                             for item in details)


def _read_post(reader, limit=MAX_REQUEST):
    if reader.readline(256) != b"POST " + ENDPOINT + b" HTTP/1.1\r\n":
        raise _Rejected("endpoint")
    left, length = 8192, None
    while left:
        line = reader.readline(left)
        left -= len(line)
        if not line.endswith(b"\r\n"):
            break
        if line == b"\r\n":
            if length is None or not 0 < length <= limit:
                break
            data = reader.read(length)
            if len(data) == length:
                return data
            break
        name, sep, value = line[:-2].partition(b":")
        if not sep or not re.fullmatch(rb"[a-zA-Z0-9-]+", name):
            break
        name, value = name.lower(), value.strip(b" \t")
        if name in (b"expect", b"transfer-encoding", b"content-encoding"):
            break
        if name == b"content-length":
            if length is not None or not re.fullmatch(rb"[0-9]{1,8}", value):
                break
            length = int(value)
    raise _Rejected("HTTP framing")


def _slug(name):
    return re.sub(r"[^a-z0-9]", "", name.lower()) if isinstance(name, str) else ""


def _stream(reader, send, pin, deadline, secret, upstream="openrouter"):
    """Forward SSE and return the trusted cost and withheld completion event. OpenRouter must name the pinned
    provider and report its cost; OpenCode Go must bill the subscription ("go") and report the list price."""
    parts, ending, cost, pinned, total = [], bytearray(), None, False, 0
    while time.monotonic() < deadline:
        line = reader.readline(256 * 1024 + 1)
        total += len(line)
        if not line.endswith(b"\n") or len(line) > 256 * 1024 or total > MAX_RESPONSE or secret in line:
            break
        content = line.rstrip(b"\r\n")
        if not content and parts:
            data = b"\n".join(parts)
            parts.clear()
            if data == b"[DONE]":
                if pinned and cost is not None:
                    return cost, bytes(ending) + line
                break
            try:
                event = _json(data)
                if not isinstance(event, dict) or event.get("error") is not None:
                    break
                if upstream != "opencode" and event.get("provider") not in (None, ""):
                    if _slug(event["provider"]) != _slug(pin):
                        break
                    pinned = True
                if event.get("usage") is not None:
                    usage = event["usage"]
                    value = usage.get("cost") if isinstance(usage, dict) else None
                    if upstream == "opencode":
                        billing = usage.get("opencode") if isinstance(usage, dict) else None
                        if not isinstance(billing, dict) or billing.get("billing_source") != "go" or value != 0:
                            break  # never anything but the subscription allowance
                        value, pinned = billing.get("list_cost"), True
                    if type(value) not in (int, float) or not 0 <= value < math.inf:
                        break
                    cost = float(value)
            except (ValueError, RecursionError):
                break
        elif content.startswith(b"data:"):
            parts.append(content[5:].removeprefix(b" "))
            if parts == [b"[DONE]"]:
                ending.extend(line)
                continue
        if ending:
            ending.extend(line)
        else:
            send(line)
    raise _UpstreamError("incomplete, unpinned or unaccounted provider stream")


def _disconnect(sock):
    with contextlib.suppress(OSError):
        sock.shutdown(socket.SHUT_RDWR)


class _Relay(socketserver.UnixStreamServer):
    request_queue_size = 8
    quota = None  # no subscription window is read from this upstream

    def __init__(self, path, key, model, pin, timeout, upstream="openrouter", effort="max", limits=GRADING_RELAY):
        super().__init__(str(path), _Post)
        self.key, self.model, self.pin = key, model, pin
        self.upstream, self.effort, self.limits = upstream, effort, limits
        self.session = "infinity-" + uuid.uuid4().hex  # OpenCode Go routes one conversation by this header
        self.deadline = time.monotonic() + timeout
        self.lock = threading.Lock()
        self.clients, self.upstreams = set(), set()
        self.closed = self.unknown = self.provider_error = self.expired = False
        self.calls = self.request_bytes = self.pending = 0
        self.usd = 0.0

    def process_request(self, request, address):
        with self.lock:
            if self.closed or len(self.clients) >= 4:
                self.shutdown_request(request)
                return
            self.clients.add(request)
        threading.Thread(target=self._serve, args=(request, address), daemon=True).start()

    def _serve(self, request, address):
        try:
            self.finish_request(request, address)
        finally:
            self.shutdown_request(request)
            with self.lock:
                self.clients.remove(request)

    def reserve(self, size):
        with self.lock:
            if time.monotonic() >= self.deadline:
                self.expired = True
            if (self.closed or self.expired or self.unknown or self.calls >= self.limits["calls"]
                    or self.usd >= self.limits["usd"] or self.request_bytes + size > self.limits["request_bytes"]):
                return False
            self.calls += 1
            self.request_bytes += size
            self.pending += 1
            return True

    def finish(self, cost, provider_error):
        with self.lock:
            self.pending -= 1
            if cost is None:
                self.unknown = True
            else:
                self.usd += cost
                self.unknown |= not math.isfinite(self.usd)
            # A request cut off by the trial deadline is the body's timeout, not an upstream outage.
            late = provider_error and time.monotonic() >= self.deadline
            self.expired |= late
            if not self.closed and not late:
                self.provider_error |= provider_error

    def disarm(self):
        with self.lock:
            self.closed = True
            self.unknown |= bool(self.pending)
            for sock in (*self.clients, *self.upstreams):
                _disconnect(sock)

    def metrics(self):
        with self.lock:
            return None if self.unknown or self.pending else self.usd, self.provider_error

    def spent(self):
        """Known provider cost for the live growth display, including only completed calls."""
        with self.lock:
            return self.usd

    def forward(self, body, send, start):
        # Direct HTTPS: HTTPConnection neither reads proxy settings nor follows redirects.
        opencode = self.upstream == "opencode"
        conn = http.client.HTTPSConnection(OPENCODE_HOST if opencode else "openrouter.ai",
                                           timeout=min(10, max(0.1, self.deadline - time.monotonic())))
        sock = None
        try:
            conn.connect()
            sock = conn.sock
            with self.lock:
                if self.closed:
                    raise _UpstreamError("trial ended")
                self.upstreams.add(sock)
            sock.settimeout(max(0.1, self.deadline - time.monotonic()))
            headers = {"Authorization": f"Bearer {self.key}", "Content-Type": "application/json",
                       "Accept": "text/event-stream"}
            if opencode:
                headers["x-opencode-session"] = self.session
            conn.request("POST", OPENCODE_ENDPOINT if opencode else ENDPOINT.decode("ascii"), body, headers)
            with conn.getresponse() as reply:
                if reply.status in (400, 413, 422):
                    raise _Rejected("upstream rejected parameters")
                if reply.status != 200 or reply.headers.get_content_type() != "text/event-stream":
                    raise _UpstreamError(f"unexpected {self.upstream} status or content type")
                start(200)
                return _stream(reply, send, self.pin, self.deadline, self.key.encode("utf-8"), self.upstream)
        finally:
            conn.close()
            with self.lock:
                self.upstreams.discard(sock)


class _Post(socketserver.StreamRequestHandler):
    timeout = 5

    def handle(self):
        started = False
        connected = True

        def send(data):
            nonlocal connected
            if connected:
                try:
                    self.wfile.write(data)
                except OSError:
                    # A disconnected client cannot erase a billable request from accounting.
                    connected = False

        def start(status):
            nonlocal started
            started = True
            content = b"text/event-stream" if status == 200 else b"application/json"
            send(f"HTTP/1.1 {status} Sandbox\r\nConnection: close\r\nContent-Type: ".encode() + content + b"\r\n\r\n")

        relay = self.server
        try:
            body = _request(_read_post(self.rfile, relay.limits["request"]), relay.model, relay.pin, relay.upstream,
                            relay.effort, relay.limits["request"], relay.limits["output"])
        except (_Rejected, OSError):
            start(400)
            return
        if not relay.reserve(len(body)):
            start(429)
            return
        cost, ending, failure, provider_error = None, b"", None, False
        try:
            cost, ending = relay.forward(body, send, start)
        except _Rejected:
            cost, failure = 0.0, 400
        except (OSError, http.client.HTTPException, _UpstreamError):
            provider_error = True
            if not started:
                failure = 502
        finally:
            relay.finish(cost, provider_error)
        # A client may exit immediately after it sees completion.
        if failure is not None:
            start(failure)
        elif ending:
            send(ending)


@contextlib.contextmanager
def _relay(path, key, model, pin, timeout, upstream="openrouter", effort="max", limits=GRADING_RELAY):
    try:
        server = _Relay(path, key, model, pin, timeout, upstream, effort, limits)
    except OSError as exc:
        raise SandboxError("cannot bind grading relay") from exc
    with server:
        path.chmod(0o666)
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        thread.start()
        try:
            yield server
        finally:
            server.disarm()
            server.shutdown()
            thread.join()


def _docker(*args, timeout=DOCKER_TIMEOUT, required=True):
    try:
        proc = subprocess.run(["docker", *args], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=timeout)
    except OSError as exc:
        raise SandboxError("cannot run Docker") from exc
    if proc.returncode and (required or proc.stderr):
        raise SandboxError(f"Docker {args[0]}: {proc.stderr.decode(errors='replace').strip() or proc.returncode}")
    return proc.returncode


def _bind(path, target):
    source = str(path.resolve(strict=True))
    if "," in source:
        raise SandboxError("Docker mount path contains a comma")
    return ["--mount", f"type=bind,src={source},dst={target},readonly"]


@contextlib.contextmanager
def _container(memory, cpus, setup, command):
    name = "infinity-grade-" + uuid.uuid4().hex
    try:
        _docker("create", "--name", name, "--network", "none", "--ipc", "none", "--cap-drop", "ALL",
                "--security-opt", "no-new-privileges", "--read-only", "--log-driver", "none", "--pids-limit", "96",
                "--memory", memory, "--memory-swap", memory, "--cpus", str(cpus), "--ulimit", "nofile=256:256",
                "--tmpfs", "/tmp:rw,nosuid,nodev,noexec,size=32m,nr_inodes=4096,mode=1777",
                "--env", "HOME=/tmp", "--workdir", "/work", *setup, "--entrypoint", command[0], IMAGE, *command[1:])
        yield name
    except subprocess.TimeoutExpired as exc:
        raise SandboxError("Docker setup timed out") from exc
    finally:
        try:
            _docker("rm", "-f", name)
        except SandboxError as exc:
            if "No such container:" not in str(exc):
                raise
        except subprocess.TimeoutExpired as exc:
            raise SandboxError("Docker cleanup timed out") from exc


def _artifact_path(name):
    if name in (".", "./"):
        return ()
    if name.startswith("./"):
        name = name[2:]
    parts = tuple(name.split("/"))
    if (len(parts) > 32 or len(name) > 512 or "\\" in name or "\0" in name
            or any(part in ("", ".", "..") for part in parts)):
        raise _Rejected("unsafe artifact path")
    return parts


def _extract(stream, output):
    """Materialize only bounded USTAR regular files and directories into a new directory."""
    output.mkdir(mode=0o700)
    seen, dirs, total = set(), set(), 0
    try:
        while True:
            header = stream.read(512)
            if header == bytes(512):
                if stream.read(512) != bytes(512) or () not in dirs:
                    raise _Rejected("incomplete archive")
                while trailing := stream.read(65536):
                    if any(trailing):
                        raise _Rejected("data after archive end")
                return
            if len(header) != 512 or header[257:263] != b"ustar\0" or len(seen) >= MAX_FILES:
                raise _Rejected("invalid archive header or file count")
            member = tarfile.TarInfo.frombuf(header, "utf-8", "strict")
            relative = _artifact_path(member.name)
            dest = output.joinpath(*relative)
            if relative in seen or (relative and relative[:-1] not in dirs):
                raise _Rejected("duplicate path or missing parent")
            seen.add(relative)
            if member.isdir() and member.size == 0:
                if relative:
                    dest.mkdir()
                dirs.add(relative)
            elif relative and member.type in (tarfile.REGTYPE, tarfile.AREGTYPE) and 0 <= member.size <= MAX_FILE:
                total += member.size
                if total > MAX_ARCHIVE:
                    raise _Rejected("artifact byte limit")
                with dest.open("xb") as target:
                    remaining = member.size
                    while remaining:
                        block = stream.read(min(65536, remaining))
                        if not block:
                            raise _Rejected("truncated artifact")
                        target.write(block)
                        remaining -= len(block)
                if member.mode & 0o111:
                    dest.chmod(0o755)
                if len(stream.read(-member.size % 512)) != -member.size % 512:
                    raise _Rejected("truncated archive padding")
            else:
                raise _Rejected("unsafe artifact type or size")
    except BaseException:
        shutil.rmtree(output)
        raise


def _export(name, output):
    cmd = ["docker", "exec", "--user", "organism", name, "/usr/bin/tar", "--format=ustar", "-cf", "-", "-C", "/work", "."]
    try:
        with tempfile.TemporaryFile() as archive, subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as proc:
            try:
                with selectors.DefaultSelector() as queue:
                    queue.register(proc.stdout, selectors.EVENT_READ)
                    deadline = time.monotonic() + DOCKER_TIMEOUT
                    while True:
                        if not queue.select(max(0, deadline - time.monotonic())) or time.monotonic() >= deadline:
                            raise _Rejected("artifact transfer timed out")
                        block = os.read(proc.stdout.fileno(), 65536)
                        if not block:
                            break
                        if archive.tell() + len(block) > MAX_ARCHIVE:
                            raise _Rejected("archive byte limit")
                        archive.write(block)
                if proc.wait(timeout=max(0, deadline - time.monotonic())):
                    return False
            finally:
                if proc.poll() is None:
                    proc.kill()
            archive.seek(0)
            _extract(archive, output)
            return True
    except (_Rejected, tarfile.TarError, UnicodeError, subprocess.TimeoutExpired):
        return False
    except OSError as exc:
        raise SandboxError("cannot transfer grading artifacts") from exc


_QUIET = ["/bin/sh", "-c", 'exec "$@" </dev/null >/dev/null 2>&1', "grade"]


def run_candidate(staged: Path, output: Path, driver: Path, *, model: str, memory: str, cpus: float, timeout: int,
                  provider: str = "openrouter", key: str | None = None, pin: str | None = None,
                  effort: str | None = None, login=None) -> dict:
    """Run the untrusted source, keeping provider credentials and accounting on the host."""
    if provider in ("openrouter", "opencode"):
        if (not key or not key.isascii() or not key.isprintable() or " " in key or not model
                or provider == "openrouter" and not _slug(pin) or provider == "opencode" and not effort):
            raise SandboxError("grading needs an API key, a model and a provider pin or reasoning effort")
    elif provider not in ("codex", "claude") or not model or not effort or (provider == "claude" and login is None):
        raise SandboxError("grading needs a supported provider, model and reasoning effort")
    if os.path.lexists(output):
        raise SandboxError("grading artifact destination already exists")
    try:
        with tempfile.TemporaryDirectory(prefix="infinity-grade-", dir="/tmp") as temp:
            path = Path(temp)
            script = path / "bench-agent.lisp"
            shutil.copyfile(driver, script)
            socket_path = path / "relay.sock"
            relay_timeout = timeout + 3 * DOCKER_TIMEOUT
            # The body speaks its OpenRouter transport; for OpenCode Go only the host relay knows the real upstream.
            provider_env = ["--env", f"INFINITY_PROVIDER={'openrouter' if provider == 'opencode' else provider}"]
            shim_mount = []
            if provider == "codex":
                # Only the client shim and its socket are visible to the body.
                shim = path / "codex"
                shutil.copyfile(Path(__file__).with_name("codex_relay.py"), shim)
                shim.chmod(0o555)
                shim_mount = _bind(shim, "/usr/local/bin/codex")
                socket_target, metric = "/codex-relay.sock", "total_tokens"
                provider_env += ["--env", f"INFINITY_CODEX_MODEL={model}",
                                 "--env", f"INFINITY_CODEX_RELAY_SOCKET={socket_target}",
                                 "--env", "PATH=/usr/local/bin:/usr/bin:/bin"]
                provider_relay = codex_socket(path, model, effort, relay_timeout)
            elif provider == "claude":
                # Only the client shim and its socket are visible; the login stays with the host's Claude Code.
                shim = path / "claude"
                shutil.copyfile(Path(__file__).with_name("claude_relay.py"), shim)
                shim.chmod(0o555)
                shim_mount = _bind(shim, "/usr/local/bin/claude")
                socket_target, metric = "/claude-relay.sock", "usd"
                provider_env += ["--env", f"INFINITY_CLAUDE_MODEL={model}",
                                 "--env", f"INFINITY_CLAUDE_RELAY_SOCKET={socket_target}",
                                 "--env", "PATH=/usr/local/bin:/usr/bin:/bin"]
                spent = SUBSCRIPTION.limit()
                if spent:
                    raise spent
                login.token(relay_timeout + 60)  # renew before the trial's clock starts, never during it
                provider_relay = claude_socket(path, model, effort, relay_timeout, login=login, limits=GRADING_LIMITS)
            else:
                socket_target, metric = RELAY_SOCKET, "usd"
                provider_env += ["--env", "OPENROUTER_API_KEY=grading-relay", "--env", f"OPENROUTER_MODEL={model}",
                                 "--env", "PATH=/usr/local/lib/infinity-grade:/usr/bin:/bin"]
                provider_relay = (_relay(socket_path, key, model, None, relay_timeout, "opencode", effort,
                                         OPENCODE_GRADING_RELAY)
                                  if provider == "opencode" else _relay(socket_path, key, model, pin, relay_timeout))
            with provider_relay as relay:
                setup = ["--user", "0:0", "--tmpfs", "/work:rw,nosuid,nodev,size=32m,nr_inodes=4096,mode=1777",
                         *_bind(staged, "/input"), *_bind(script, "/bench-agent.lisp"),
                         *_bind(socket_path, socket_target), *shim_mount]
                with _container(memory, cpus, setup, ["/usr/bin/sleep", "infinity"]) as name:
                    _docker("start", name)
                    _docker("exec", "--user", "organism", name, "/usr/bin/cp", "-R", "/input/.", "/work/")
                    started = time.monotonic()
                    relay.deadline = started + timeout
                    try:
                        code = _docker("exec", "--user", "organism", *provider_env,
                                       name, *_QUIET, "/usr/bin/sbcl", "--script", "/bench-agent.lisp",
                                       timeout=timeout, required=False)
                    except subprocess.TimeoutExpired:
                        code = None
                    finally:
                        seconds = time.monotonic() - started
                        relay.disarm()
                    ok = code == 0 and _export(name, output)
                    usage, provider_error = relay.metrics()
                    timed_out = code is None or relay.expired
                    if provider == "codex" and relay.quota:
                        raise CodexQuotaError(relay.quota)
                    if provider == "claude" and relay.quota:
                        raise relay.quota
    except (CodexQuotaError, ClaudeQuotaError):
        raise
    except CodexRelayError as exc:
        raise SandboxError(f"cannot start Codex grading relay: {exc}") from exc
    except ClaudeRelayError as exc:
        raise SandboxError(f"cannot start Claude grading relay: {exc}") from exc
    except OSError as exc:
        raise SandboxError("cannot prepare grading sandbox") from exc
    return {"ok": ok, "seconds": seconds, metric: usage, "provider_error": provider_error, "timed_out": timed_out}


def run_check(work: Path, args: list[str], *, memory: str, cpus: float) -> bool:
    """Execute task Python in a separate, read-only sandbox with no relay or network."""
    try:
        setup = ["--user", "organism", *_bind(work, "/work")]
        with _container(memory, cpus, setup, [*_QUIET, "/usr/bin/python", "-B", *args]) as name:
            try:
                return _docker("start", "-a", name, timeout=15, required=False) == 0
            except subprocess.TimeoutExpired:
                return False
    except OSError as exc:
        raise SandboxError("cannot prepare grading check") from exc
