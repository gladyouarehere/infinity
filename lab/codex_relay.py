#!/usr/bin/python3
"""Pin a lab trial to an existing Codex subscription without giving the body a login."""

import contextlib
from collections import deque
from dataclasses import dataclass
import json
import math
import os
from pathlib import Path
import re
import select
import shutil
import socket
import stat
import subprocess
import sys
import threading
import time
import uuid

SOCKET_NAME = "relay.sock"
GUEST_SOCKET = "/codex-relay.sock"
MAX_FRAME = 512 * 1024
MAX_REQUEST_BYTES = 16 * 1024 * 1024
MAX_OUTPUT_BYTES = 8 * 1024 * 1024
MAX_TURNS = 64
MAX_TOKENS = 1_000_000  # Stop admitting work at the observed subscription-usage ceiling.
MAX_THREADS = 4
MAX_TOOL_CALLS = 64
STARTUP_SECONDS = 20
BASE_INSTRUCTIONS = (
    "Reply to Infinity's developer and user instructions. Use only its infinity_* tools; "
    "these run inside Infinity, not in this backend. Keep the [[delegate]] and text protocols."
)
DISABLED_FEATURES = (
    "shell_tool", "unified_exec", "apply_patch_freeform", "shell_snapshot", "request_permissions_tool",
    "view_image", "image_generation", "standalone_web_search", "web_search_request", "web_search_cached",
    "apps", "plugins", "codex_hooks", "code_mode", "code_mode_host", "collab", "multi_agent_v2",
    "memory_tool", "memories",
)


class CodexRelayError(RuntimeError):
    """The trusted Codex subscription relay could not be provisioned."""


class CodexQuotaError(CodexRelayError):
    """The subscription refuses more work until its usage window resets."""


class _Invalid(ValueError):
    """Malformed or disallowed guest input."""


class _ProviderError(RuntimeError):
    pass


class _Stopped(Exception):
    pass


QUOTA_TEXT = re.compile(r"usage limit|rate limit|usageLimitExceeded|rateLimitReached", re.I)


def quota_error(error):
    """The upstream error payload of an exhausted subscription, if this is one."""
    return (isinstance(error, dict)
            and (error.get("codexErrorInfo") in ("usageLimitExceeded", "rateLimitReached")
                 or isinstance(error.get("message"), str) and QUOTA_TEXT.search(error["message"])))


def _unique(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise _Invalid("duplicate field")
    return result


def _constant(_):
    raise _Invalid("non-finite JSON number")


def _decode(data):
    try:
        value = json.loads(data.decode("utf-8"), object_pairs_hook=_unique, parse_constant=_constant)
        # Reject malformed Unicode or overflowing floating point values before re-encoding any subtree.
        _encode(value)
    except (ValueError, RecursionError) as exc:
        raise _Invalid("invalid JSON") from exc
    if not isinstance(value, dict):
        raise _Invalid("expected object")
    return value


def _encode(value):
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False, allow_nan=False).encode("utf-8") + b"\n"


def _object(value):
    return value if isinstance(value, dict) else {}


def _params(value, allowed, required=()):
    if not isinstance(value, dict) or set(value) - set(allowed) or not set(required) <= value.keys():
        raise _Invalid("invalid parameters")
    return value


def _schema(value):
    if not isinstance(value, dict) or value.get("type") != "object":
        raise _Invalid("invalid tool schema")
    pending = [value]
    while pending:
        item = pending.pop()
        if isinstance(item, dict):
            for key, field in item.items():
                if key in ("$schema", "$id") or (key in ("$ref", "$dynamicRef", "$recursiveRef")
                                                    and not (isinstance(field, str) and field.startswith("#"))):
                    raise _Invalid("nonlocal schema")
            pending.extend(item.values())
        elif isinstance(item, list):
            pending.extend(item)
    return value


def _tools(value):
    if not isinstance(value, list) or len(value) > 48:
        raise _Invalid("invalid tools")
    tools = {}
    fields = ("name", "description", "inputSchema")
    for spec in value:
        _params(spec, fields, fields)
        name, desc = spec["name"], spec["description"]
        if (not isinstance(name, str) or not re.fullmatch(r"infinity_[a-zA-Z0-9_-]{1,54}", name)
                or name in tools or not isinstance(desc, str) or len(desc) > 8192):
            raise _Invalid("invalid tool")
        tools[name] = {"type": "function", "name": name, "description": desc, "inputSchema": _schema(spec["inputSchema"])}
    return tools


def _thread_params(params, model):
    _params(params, ("cwd", "ephemeral", "sandbox", "approvalPolicy", "model", "baseInstructions",
                    "developerInstructions", "dynamicTools"))
    if (params.get("model", model) != model or params.get("ephemeral", True) is not True
            or params.get("sandbox", "read-only") != "read-only" or params.get("approvalPolicy", "never") != "never"
            or any(key in params and not isinstance(params[key], str)
                   for key in ("cwd", "baseInstructions", "developerInstructions"))):
        raise _Invalid("invalid thread policy")
    tools = _tools(params.get("dynamicTools", []))
    return ({"cwd": "/work", "ephemeral": True, "sandbox": "read-only", "approvalPolicy": "never",
             "baseInstructions": BASE_INSTRUCTIONS, "developerInstructions": params.get("developerInstructions", ""),
             "model": model, "modelProvider": "openai", "allowProviderModelFallback": False,
             "environments": [], "dynamicTools": list(tools.values())}, tools)


def _turn_input(params, model):
    _params(params, ("threadId", "model", "effort", "input"), ("threadId", "input"))
    inputs = params["input"]
    if (params.get("model", model) != model or not isinstance(params["threadId"], str)
            or ("effort" in params and not isinstance(params["effort"], str))
            or not isinstance(inputs, list) or len(inputs) != 1):
        raise _Invalid("invalid turn")
    text = _params(inputs[0], ("type", "text"), ("type", "text"))
    if text["type"] != "text" or not isinstance(text["text"], str) or not text["text"].strip():
        raise _Invalid("only text input is supported")
    return {"type": "text", "text": text["text"]}


def _tool_result(result):
    _params(result, ("success", "contentItems"), ("success", "contentItems"))
    items = result["contentItems"]
    if type(result["success"]) is not bool or not isinstance(items, list) or len(items) != 1:
        raise _Invalid("invalid tool result")
    item = _params(items[0], ("type", "text"), ("type", "text"))
    if item["type"] != "inputText" or not isinstance(item["text"], str):
        raise _Invalid("only text tool output is supported")
    return {"success": result["success"], "contentItems": [{"type": "inputText", "text": item["text"]}]}


def _binary():
    path = shutil.which("codex")
    mise = shutil.which("mise")
    if mise:
        try:
            result = subprocess.run([mise, "which", "codex"], cwd=Path.home(),
                                    capture_output=True, text=True, timeout=5)
            if not result.returncode:
                path = result.stdout.strip()
        except (OSError, ValueError, subprocess.TimeoutExpired):
            pass
    if path:
        path = Path(path).resolve()
        try:
            with path.open("rb") as file:
                if file.read(4) == b"\x7fELF" and os.access(path, os.X_OK):
                    return path
        except OSError:
            pass
    raise CodexRelayError("install the official native Codex CLI (an executable codex binary is required)")


def _login():
    root = Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex")
    try:
        root = root.resolve(strict=True)
        path = (root / "auth.json").resolve(strict=True)
        info = path.stat()
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077
                or not info.st_mode & stat.S_IWUSR or info.st_nlink != 1
                or not 0 < info.st_size <= 256 * 1024 or not os.access(path.parent, os.W_OK)):
            raise ValueError("unsafe auth file")
        # Only account metadata is used by the relay; the official CLI reads the actual credentials.
        with path.open("rb") as file:
            auth = _decode(file.read(256 * 1024 + 1))
        workspace = _object(auth.get("tokens")).get("account_id")
        if (auth.get("auth_mode") != "chatgpt" or auth.get("OPENAI_API_KEY") is not None
                or not isinstance(workspace, str) or not re.fullmatch(r"[a-zA-Z0-9_-]{1,128}", workspace)):
            raise ValueError("not a file-backed ChatGPT login")
        lock = root / "auth.lock"
        fd = os.open(lock, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
        try:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
                raise ValueError("unsafe auth lock")
        finally:
            os.close(fd)
        return path, lock, workspace
    except (OSError, RuntimeError, ValueError) as exc:
        raise CodexRelayError("Codex needs an existing private, file-backed ChatGPT login; run `codex login` on the host") from exc


def _command(binary, login, lock, workspace, model, effort):
    bwrap = shutil.which("bwrap")
    if not bwrap:
        raise CodexRelayError("bubblewrap is required for the isolated Codex sidecar")
    # Codex resolves the auth symlink before atomically replacing its target under the original lock.
    # Its actual CODEX_HOME is otherwise empty, so host skills, hooks, plugins and config are unreferenced.
    return [bwrap, "--unshare-all", "--unshare-user", "--share-net", "--disable-userns", "--die-with-parent", "--new-session",
            "--clearenv", "--setenv", "HOME", "/home/codex", "--setenv", "CODEX_HOME", "/home/codex",
            "--setenv", "PATH", "/no-tools", "--setenv", "SSL_CERT_FILE", "/etc/ssl/certs/ca-certificates.crt",
            "--dev", "/dev", "--proc", "/proc", "--tmpfs", "/tmp", "--tmpfs", "/home/codex", "--dir", "/work",
            "--ro-bind", str(binary), "/codex", "--bind", str(login.parent), "/auth",
            "--symlink", f"/auth/{login.name}", "/home/codex/auth.json",
            "--bind", str(lock), "/home/codex/auth.lock",
            "--ro-bind", "/etc/ssl/certs/ca-certificates.crt", "/etc/ssl/certs/ca-certificates.crt",
            "--ro-bind", "/etc/resolv.conf", "/etc/resolv.conf", "--chdir", "/work", "--remount-ro", "/",
            "/codex", "app-server", "--stdio", "--strict-config",
            "-c", 'cli_auth_credentials_store="file"', "-c", 'forced_login_method="chatgpt"',
            "-c", f"forced_chatgpt_workspace_id={json.dumps(workspace)}", "-c", 'model_provider="openai"',
            "-c", f"model={json.dumps(model)}", "-c", f"model_reasoning_effort={json.dumps(effort)}",
            "-c", 'approval_policy="never"', "-c", 'web_search="disabled"', "-c", "analytics.enabled=false",
            "-c", "agents.enabled=false", "-c", "mcp_servers={}",
            *(arg for feature in DISABLED_FEATURES for arg in ("--disable", feature))]


class _Wire:
    def __init__(self, source, sink):
        self.source, self.sink = source, sink
        self.partial = bytearray()
        self.lines = deque()
        os.set_blocking(source, False)
        os.set_blocking(sink, False)

    def read(self):
        try:
            chunk = os.read(self.source, 65536)
        except BlockingIOError:
            return 0
        if not chunk:
            raise EOFError
        pieces = chunk.split(b"\n")
        if len(pieces) > 1:
            self.partial.extend(pieces[0])
            self.lines.append(bytes(self.partial))
            self.lines.extend(pieces[1:-1])
            self.partial = bytearray(pieces[-1])
        else:
            self.partial.extend(chunk)
        if len(self.partial) > MAX_FRAME or (self.lines and len(self.lines[0]) > MAX_FRAME):
            raise _Invalid("frame size")
        return len(chunk)

    def write(self, obj, deadline, stopped=lambda: False):
        data = memoryview(_encode(obj))
        if len(data) > MAX_FRAME:
            raise _Invalid("frame size")
        writable = select.poll()
        writable.register(self.sink, select.POLLOUT)
        while data:
            left = deadline - time.monotonic()
            if stopped() or left <= 0:
                raise _Stopped
            if writable.poll(min(100, max(1, int(left * 1000)))):
                try:
                    data = data[os.write(self.sink, data):]
                except BlockingIOError:
                    continue



def _call(method, params, id_=None):
    obj = {"jsonrpc": "2.0", "method": method, "params": params}
    if id_ is not None:
        obj["id"] = id_
    return obj


def _provider_read(wire):
    try:
        return wire.read()
    except (EOFError, OSError, _Invalid) as exc:
        raise _ProviderError from exc


def _provider_message(wire):
    try:
        return _decode(wire.lines.popleft())
    except _Invalid as exc:
        raise _ProviderError from exc


def _request(wire, id_, method, params, deadline):
    """One startup-time request to the trusted sidecar; notifications in between are ignored."""
    reader = select.poll()
    reader.register(wire.source, select.POLLIN)
    wire.write(_call(method, params, id_), deadline)
    count = 0
    while time.monotonic() < deadline:
        if not wire.lines:
            wait = max(1, int((deadline - time.monotonic()) * 1000))
            if reader.poll(wait):
                count += _provider_read(wire)
                if count > MAX_OUTPUT_BYTES:
                    break
            continue
        message = _provider_message(wire)
        if "id" not in message:
            continue
        if message["id"] == id_ and "method" not in message and isinstance(message.get("result"), dict):
            return message["result"]
        break
    raise _ProviderError


def _authenticate(wire):
    deadline = time.monotonic() + STARTUP_SECONDS
    _request(wire, 1, "initialize", {"clientInfo": {"name": "infinity_lab", "version": "1"},
                                     "capabilities": {"experimentalApi": True}}, deadline)
    wire.write(_call("initialized", {}), deadline)
    result = _request(wire, 2, "account/read", {"refreshToken": False}, deadline)
    if _object(result.get("account")).get("type") != "chatgpt" or result.get("requiresOpenaiAuth") is not True:
        raise _ProviderError


def exhausted_window(limits):
    """(reset time, window minutes) of the longest-lived exhausted window, or None if ordinary work is allowed."""
    if limits.get("ordinaryUsageAllowed") is True:
        return None
    windows = _object(limits.get("rateLimits"))
    full = [w for w in (_object(windows.get("primary")), _object(windows.get("secondary")))
            if type(w.get("usedPercent")) in (int, float) and w["usedPercent"] >= 100
            and type(w.get("resetsAt")) is int and type(w.get("windowDurationMins")) is int]
    if not full:
        return None
    window = max(full, key=lambda w: w["resetsAt"])
    return window["resetsAt"], window["windowDurationMins"]


def quota_reset(model, effort):
    """Ask the official CLI when the subscription accepts work again; reading limits spends no usage."""
    command = _command(_binary(), *_login(), model, effort)
    with _sidecar(command) as (wire, _):
        try:
            limits = _request(wire, 3, "account/rateLimits/read", {}, time.monotonic() + STARTUP_SECONDS)
        except (OSError, _ProviderError, _Stopped) as exc:
            raise CodexRelayError("cannot read the Codex subscription limits") from exc
    return exhausted_window(limits)


@contextlib.contextmanager
def _sidecar(command):
    try:
        proc = subprocess.Popen(command, cwd="/", stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, env={"PATH": os.defpath})
    except OSError as exc:
        raise CodexRelayError("cannot launch isolated Codex") from exc
    try:
        wire = _Wire(proc.stdout.fileno(), proc.stdin.fileno())
        try:
            _authenticate(wire)
        except (OSError, _ProviderError, _Stopped) as exc:
            raise CodexRelayError("isolated Codex could not verify the ChatGPT login; check Bubblewrap and run `codex login` on the host") from exc
        yield wire, proc.kill
    finally:
        proc.kill()
        proc.wait()
        proc.stdin.close()
        proc.stdout.close()


@dataclass(slots=True)
class _Turn:
    thread: str
    tools: dict
    user_input: dict
    guest_request: int
    guest_turn: str
    upstream_thread: str = ""
    upstream_turn: str = ""
    tokens: int | None = None
    calls: int = 0
    saw_text: bool = False
    interrupted: bool = False


class _Session:
    def __init__(self, relay, guest):
        self.relay, self.guest, self.provider = relay, guest, relay.provider
        self.initialized = False
        self.staged = {}
        self.active = {}
        self.upstream = {}
        self.callbacks = {}

    def upstream_send(self, message):
        try:
            self.provider.write(message, self.relay.deadline, self.relay.closed.is_set)
        except (OSError, _Invalid) as exc:
            raise _ProviderError from exc

    def guest_send(self, message):
        self.guest.write(message, min(self.relay.deadline, time.monotonic() + 1), self.relay.closed.is_set)

    def reply(self, id_, response):
        self.guest_send({"jsonrpc": "2.0", "id": id_, "result": response})

    def error(self, id_, text):
        self.guest_send({"jsonrpc": "2.0", "id": id_, "error": {"code": -32000, "message": text}})

    def upstream_call(self, method, params, turn=None):
        self.relay.next_id += 1
        id_ = self.relay.next_id
        self.relay.requests[id_] = (method, turn)
        self.upstream_send(_call(method, params, id_))

    def parse_guest(self, msg):
        _params(msg, ("jsonrpc", "method", "params", "id", "result", "error"), ("jsonrpc",))
        if msg["jsonrpc"] != "2.0":
            raise _Invalid("invalid RPC version")
        method, id_, params = msg.get("method"), msg.get("id"), msg.get("params", {})
        if method is None:
            self.complete_tool(msg)
            return
        if "result" in msg or "error" in msg or not isinstance(method, str):
            raise _Invalid("invalid request")
        if method == "initialized" and id_ is None:
            _params(params, ())
            if not self.initialized:
                raise _Invalid("missing initialization")
            return
        if type(id_) is not int or not 0 <= id_ <= 2**53 - 1:
            raise _Invalid("invalid request ID")
        if method == "initialize" and not self.initialized:
            _params(params, ("clientInfo", "capabilities"))
            self.initialized = True
            self.reply(id_, {})
            return
        if not self.initialized:
            raise _Invalid("missing initialization")
        if method == "model/list":
            _params(params, ())
            self.reply(id_, {"data": [{"id": self.relay.model, "displayName": self.relay.model,
                                      "supportedReasoningEfforts": [{"reasoningEffort": self.relay.effort}]}]})
        elif method == "thread/start":
            policies = _thread_params(params, self.relay.model)
            if len(self.staged) + len(self.active) >= MAX_THREADS:
                raise _Invalid("thread limit reached")
            thread = uuid.uuid4().hex
            self.staged[thread] = policies
            self.reply(id_, {"thread": {"id": thread}, "model": self.relay.model})
        elif method == "turn/start":
            text = _turn_input(params, self.relay.model)
            thread = params["threadId"]
            if thread not in self.staged:
                raise _Invalid("not a staged thread")
            if not self.relay.reserve():
                raise _Invalid("trial has reached its Codex budget")
            settings, tools = self.staged.pop(thread)
            turn = self.active[thread] = _Turn(thread, tools, text, id_, uuid.uuid4().hex)
            self.upstream_call("thread/start", settings, turn)
        elif method == "thread/unsubscribe":
            _params(params, ("threadId",), ("threadId",))
            if not isinstance(params["threadId"], str):
                raise _Invalid("invalid thread ID")
            self.staged.pop(params["threadId"], None)
            self.reply(id_, {})
        elif method == "turn/interrupt":
            _params(params, ("threadId", "turnId"), ("threadId", "turnId"))
            if not isinstance(params["threadId"], str) or not isinstance(params["turnId"], str):
                raise _Invalid("invalid turn ID")
            turn = self.active.get(params["threadId"])
            if turn is not None and turn.guest_turn == params["turnId"]:
                self.interrupt(turn)
            self.reply(id_, {})
        else:
            raise _Invalid("method not available in the lab")

    def interrupt(self, turn):
        if not turn.interrupted and turn.upstream_turn:
            turn.interrupted = True
            self.upstream_call("turn/interrupt", {"threadId": turn.upstream_thread, "turnId": turn.upstream_turn})

    def complete_tool(self, msg):
        id_ = msg.get("id")
        if not isinstance(id_, str) or id_ not in self.callbacks or "params" in msg:
            raise _Invalid("unsolicited tool response")
        upstream_id, _ = self.callbacks[id_]
        if "error" in msg:
            if "result" in msg:
                raise _Invalid("invalid tool response")
            result = {"success": False, "contentItems": [{"type": "inputText", "text": "Infinity declined the tool."}]}
        else:
            result = _tool_result(msg.get("result"))
        del self.callbacks[id_]
        self.upstream_send({"jsonrpc": "2.0", "id": upstream_id, "result": result})

    def provider_reply(self, message):
        id_ = message.get("id")
        if type(id_) is not int or id_ not in self.relay.requests:
            raise _ProviderError
        method, turn = self.relay.requests.pop(id_)
        if turn is None:  # Cleanup/interrupt acknowledgements carry no guest data.
            return
        result = _object(message.get("result"))
        if "error" in message:
            with contextlib.suppress(OSError, _Invalid, _Stopped):
                self.error(turn.guest_request, "Codex request failed; check the pinned model and host subscription login")
            raise _ProviderError
        if method == "thread/start":
            thread = _object(result.get("thread")).get("id")
            if (not isinstance(thread, str) or not thread or thread in self.upstream
                    or result.get("model") != self.relay.model or result.get("modelProvider") != "openai"
                    or result.get("reasoningEffort") != self.relay.effort or result.get("approvalPolicy") != "never"
                    or _object(result.get("sandbox")).get("type") != "readOnly"):
                raise _ProviderError
            self.upstream[thread] = turn
            turn.upstream_thread = thread
            self.upstream_call("turn/start", {"threadId": thread, "model": self.relay.model,
                                              "effort": self.relay.effort, "environments": [],
                                              "input": [turn.user_input]}, turn)
        elif method == "turn/start":
            upstream_id = _object(result.get("turn")).get("id")
            self.set_turn(turn, upstream_id)
            self.reply(turn.guest_request, {"turn": {"id": turn.guest_turn}})

    @staticmethod
    def set_turn(turn, upstream_id):
        if not isinstance(upstream_id, str) or not upstream_id or turn.upstream_turn not in ("", upstream_id):
            raise _ProviderError
        turn.upstream_turn = upstream_id

    def provider_message(self, message):
        method = message.get("method")
        if "id" in message and method is None:
            self.provider_reply(message)
            return
        params = _object(message.get("params"))
        thread_id = params.get("threadId")
        turn = self.upstream.get(thread_id) if isinstance(thread_id, str) else None
        if "id" in message:
            self.provider_request(message["id"], method, params, turn)
            return
        if method == "error":
            self.provider_error_notice(params, turn)
            return
        if turn is None:
            return
        if method == "turn/started":
            self.set_turn(turn, _object(params.get("turn")).get("id"))
        elif method == "model/rerouted":
            raise _ProviderError
        elif method in ("item/started", "item/completed"):
            item = _object(params.get("item"))
            if item.get("type") not in ("userMessage", "agentMessage", "reasoning", "dynamicToolCall", "contextCompaction", "plan"):
                raise _ProviderError
        elif method == "thread/tokenUsage/updated" and params.get("turnId") == turn.upstream_turn:
            total = _object(_object(params.get("tokenUsage")).get("total")).get("totalTokens")
            if type(total) is not int or total < (turn.tokens or 0) or total > 2**63 - 1:
                raise _ProviderError
            turn.tokens = total
        elif method == "item/agentMessage/delta" and params.get("turnId") == turn.upstream_turn:
            delta = params.get("delta")
            if not isinstance(delta, str):
                raise _ProviderError
            turn.saw_text |= bool(delta)
            self.guest_send(_call(method, {"threadId": turn.thread, "turnId": turn.guest_turn, "delta": delta}))
        elif method == "turn/completed":
            done = _object(params.get("turn"))
            if done.get("id") != turn.upstream_turn:
                raise _ProviderError
            status = done.get("status")
            if status == "interrupted" and turn.interrupted:
                self.finish(turn, "interrupted")
            elif status == "completed" and turn.tokens and (turn.saw_text or turn.calls):
                self.finish(turn, "completed")
            elif quota_error(_object(done.get("error"))):
                raise CodexQuotaError(str(_object(done.get("error")).get("message") or "Codex usage limit"))
            else:
                raise _ProviderError

    def provider_error_notice(self, params, turn):
        error = _object(params.get("error"))
        if quota_error(error):
            with contextlib.suppress(OSError, _Invalid, _Stopped):
                self.guest_send(_call("error", {"error": {"message": "Codex subscription limit reached"},
                                                "willRetry": False}))
            raise CodexQuotaError(str(error.get("message") or "Codex subscription usage limit reached"))
        if params.get("willRetry") is not True:
            raise _ProviderError

    def provider_request(self, id_, method, params, turn):
        # Vendor auth refresh, approval, shell, MCP and plugin requests never reach the organism.
        if (method != "item/tool/call" or type(id_) not in (int, str) or turn is None
                or not turn.upstream_turn or params.get("turnId") != turn.upstream_turn
                or params.get("namespace") is not None or not isinstance(params.get("tool"), str)
                or params["tool"] not in turn.tools or not isinstance(params.get("arguments"), dict)
                or not isinstance(params.get("callId"), str) or not params["callId"]):
            raise _ProviderError
        if turn.interrupted or turn.calls >= MAX_TOOL_CALLS:
            self.interrupt(turn)
            self.upstream_send({"jsonrpc": "2.0", "id": id_, "result": {"success": False, "contentItems": []}})
            return
        turn.calls += 1
        tool_id = uuid.uuid4().hex
        self.callbacks[tool_id] = (id_, turn)
        self.guest_send(_call(method, {"threadId": turn.thread, "turnId": turn.guest_turn, "callId": tool_id,
                                       "tool": params["tool"], "arguments": params["arguments"]}, tool_id))

    def finish(self, turn, status):
        del self.active[turn.thread], self.upstream[turn.upstream_thread]
        self.callbacks = {key: pair for key, pair in self.callbacks.items() if pair[1] is not turn}
        self.relay.finish(turn.tokens)
        self.upstream_call("thread/unsubscribe", {"threadId": turn.upstream_thread})
        self.guest_send(_call("turn/completed", {"threadId": turn.thread,
                                                 "turn": {"id": turn.guest_turn, "status": status}}))

    def run(self):
        poll = select.poll()
        poll.register(self.guest.source, select.POLLIN)
        poll.register(self.provider.source, select.POLLIN)
        while not self.relay.closed.is_set() and not self.relay.expired:
            if not self.guest.lines and not self.provider.lines:
                for fd, _ in poll.poll(50):
                    if fd == self.guest.source:
                        self.relay.request_bytes += self.guest.read()
                        if self.relay.request_bytes > MAX_REQUEST_BYTES:
                            return
                    else:
                        self.relay.output_bytes += _provider_read(self.provider)
                        if self.relay.output_bytes > MAX_OUTPUT_BYTES:
                            raise _ProviderError
            if self.provider.lines:
                self.provider_message(_provider_message(self.provider))
            if self.guest.lines:
                msg = _decode(self.guest.lines.popleft())
                try:
                    self.parse_guest(msg)
                except _Invalid:
                    id_ = msg.get("id")
                    if type(id_) is not int or not 0 <= id_ <= 2**53 - 1:
                        return
                    self.error(id_, "unsupported Codex lab request or trial budget reached")


class _Relay:
    def __init__(self, listener, provider, stop_provider, model, effort, timeout):
        self.listener, self.provider, self.stop_provider = listener, provider, stop_provider
        self.model, self.effort = model, effort
        self.deadline = time.monotonic() + timeout
        self.closed = threading.Event()
        self.lock = threading.Lock()
        self.turns = self.pending = self.tokens = self.request_bytes = self.output_bytes = 0
        self.requests = {}
        self._expired = None
        self.next_id = 2
        self.unknown = self.provider_error = False
        self.quota = None
        self.thread = threading.Thread(target=self._serve, name="codex-relay")

    @property
    def expired(self):
        return self._expired if self._expired is not None else time.monotonic() >= self.deadline

    def reserve(self):
        with self.lock:
            if (self.closed.is_set() or self.expired or self.unknown or self.turns >= MAX_TURNS
                    or self.tokens >= MAX_TOKENS):
                return False
            self.turns += 1
            self.pending += 1
            return True

    def finish(self, tokens):
        with self.lock:
            self.pending -= 1
            self.unknown |= tokens is None
            self.tokens += tokens or 0

    def metrics(self):
        with self.lock:
            return (None if self.unknown or self.pending else self.tokens), self.provider_error

    def disarm(self):
        self._expired = self.expired
        self.closed.set()
        self.thread.join()

    def _serve(self):
        try:
            self.serve()
        finally:
            self.stop_provider()

    def serve(self):
        self.listener.settimeout(0.05)
        while not self.closed.is_set() and not self.expired and self.request_bytes < MAX_REQUEST_BYTES:
            try:
                client, _ = self.listener.accept()
            except TimeoutError:
                continue
            with client:
                try:
                    _Session(self, _Wire(client.fileno(), client.fileno())).run()
                except CodexQuotaError as exc:
                    with self.lock:
                        self.quota = str(exc)
                    return
                except _ProviderError:
                    with self.lock:
                        self.provider_error = not self.closed.is_set() and not self.expired
                    return
                except (EOFError, OSError, _Invalid, _Stopped):
                    pass
            with self.lock:
                if self.pending:
                    # No completion was verified, so a reconnect cannot report deceptively cheap usage.
                    return


@contextlib.contextmanager
def codex_socket(directory, model, effort, timeout):
    """Yield the trial's socket, deadline controls and trusted total-token accounting."""
    if (not isinstance(model, str) or not re.fullmatch(r"[A-Za-z0-9._-]{1,128}", model)
            or not isinstance(effort, str) or not re.fullmatch(r"[a-z][a-z0-9_-]{0,31}", effort)
            or not math.isfinite(timeout) or timeout <= 0):
        raise CodexRelayError("invalid Codex relay configuration")
    path = Path(directory) / SOCKET_NAME
    command = _command(_binary(), *_login(), model, effort)
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
        try:
            listener.bind(str(path))
        except OSError as exc:
            raise CodexRelayError("cannot bind Codex relay socket") from exc
        try:
            path.chmod(0o666)  # Only this socket inode is bind-mounted into the organism.
            listener.listen(4)
            with _sidecar(command) as (provider, stop_provider):
                relay = _Relay(listener, provider, stop_provider, model, effort, timeout)
                relay.thread.start()
                try:
                    yield relay
                finally:
                    relay.disarm()
        finally:
            path.unlink()


def _client(argv):
    if argv not in (["app-server", "--stdio"], ["app-server", "--listen", "stdio://"]):
        print("the lab Codex shim only supports app-server --stdio", file=sys.stderr)
        return 2
    path = os.environ.get("INFINITY_CODEX_RELAY_SOCKET", GUEST_SOCKET)
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.connect(path)
            poll = select.poll()
            poll.register(0, select.POLLIN)
            poll.register(client.fileno(), select.POLLIN)
            while True:
                for fd, _ in poll.poll():
                    data = os.read(fd, 65536)
                    if fd == 0:
                        if not data:
                            poll.unregister(0)
                            client.shutdown(socket.SHUT_WR)
                        else:
                            client.sendall(data)
                    elif not data:
                        return 0
                    else:
                        remaining = memoryview(data)
                        while remaining:
                            remaining = remaining[os.write(1, remaining):]
    except OSError:
        print("cannot communicate with the lab Codex relay", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(_client(sys.argv[1:]))
