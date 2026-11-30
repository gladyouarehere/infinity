import contextlib
import json
from pathlib import Path
import socket
import tempfile
import time
import unittest
from unittest.mock import patch

from codex_relay import (CodexRelayError, SOCKET_NAME, _Invalid, _Wire, _call, _command, _decode,
                         _encode, _login, _thread_params, codex_socket, exhausted_window)

MODEL = "gpt-6.1-terra"
EFFORT = "low"


class Peer:
    def __init__(self, sock):
        sock.settimeout(2)
        self.sock, self.reader = sock, sock.makefile("rb")

    def send(self, message):
        self.sock.sendall(_encode(message))

    def recv(self):
        data = self.reader.readline()
        return json.loads(data) if data else None

    def request(self, id_, method, **params):
        self.send(_call(method, params, id_))
        return self.recv()

    def reply(self, request, **result):
        self.send({"id": request["id"], "result": result})

    def close(self):
        self.reader.close()
        self.sock.close()


class CodexRelayTests(unittest.TestCase):
    @contextlib.contextmanager
    def relay(self):
        relay_end, provider_end = socket.socketpair()
        provider = Peer(provider_end)
        try:
            with tempfile.TemporaryDirectory() as temp, relay_end, \
                    patch("codex_relay._binary"), patch("codex_relay._login", return_value=(None, None, None)), \
                    patch("codex_relay._command"), patch("codex_relay._sidecar", return_value=contextlib.nullcontext(
                        (_Wire(relay_end.fileno(), relay_end.fileno()), lambda: relay_end.shutdown(socket.SHUT_RDWR)))), \
                    codex_socket(temp, MODEL, EFFORT, 5) as relay:
                sock = socket.socket(socket.AF_UNIX)
                sock.connect(str(Path(temp) / SOCKET_NAME))
                guest = Peer(sock)
                try:
                    self.assertIn("result", guest.request(1, "initialize"))
                    yield guest, provider, relay
                finally:
                    guest.close()
                    relay.disarm()
        finally:
            provider.close()

    def start_turn(self, guest, provider, *, actual_model=MODEL, **params):
        thread = guest.request(2, "thread/start", model=MODEL, cwd="/organism", **params)["result"]["thread"]["id"]
        guest.send(_call("turn/start", {"threadId": thread, "effort": "ultra", "input": [
            {"type": "text", "text": "user request"},
        ]}, 3))
        start = provider.recv()
        self.assertEqual("thread/start", start["method"])
        self.assertEqual("/work", start["params"]["cwd"])
        self.assertEqual("openai", start["params"]["modelProvider"])
        self.assertEqual([], start["params"]["environments"])
        self.assertIs(False, start["params"]["allowProviderModelFallback"])
        self.assertEqual("never", start["params"]["approvalPolicy"])
        provider.reply(start, thread={"id": "vendor-thread", "private": "untrusted metadata"}, model=actual_model,
                       modelProvider="openai", reasoningEffort=EFFORT, sandbox={"type": "readOnly"}, approvalPolicy="never")
        if actual_model != MODEL:
            return
        turn = provider.recv()
        self.assertEqual("turn/start", turn["method"])
        self.assertEqual({"threadId": "vendor-thread", "model": MODEL, "effort": EFFORT, "environments": [],
                          "input": [{"type": "text", "text": "user request"}]}, turn["params"])
        provider.reply(turn, turn={"id": "vendor-turn", "private": "untrusted metadata"})
        guest_turn = guest.recv()["result"]["turn"]
        self.assertEqual({"id"}, guest_turn.keys())
        return thread, guest_turn["id"]

    def test_pins_model_effort_and_accounts_before_completion(self):
        with self.relay() as (guest, provider, relay):
            thread, turn = self.start_turn(guest, provider, dynamicTools=[
                {"name": "infinity_file", "description": "local file operation", "inputSchema": {"type": "object"}},
            ])
            provider.send(_call("item/tool/call", {"threadId": "vendor-thread", "turnId": "vendor-turn",
                                                    "callId": "vendor-call", "tool": "infinity_file", "arguments": {}},
                                "vendor-callback"))
            call = guest.recv()
            self.assertEqual((thread, turn), (call["params"]["threadId"], call["params"]["turnId"]))
            self.assertNotEqual("vendor-callback", call["id"])
            result = {"success": True, "contentItems": [{"type": "inputText", "text": "from candidate"}]}
            guest.send({"jsonrpc": "2.0", "id": call["id"], "result": result})
            self.assertEqual({"jsonrpc": "2.0", "id": "vendor-callback", "result": result}, provider.recv())
            provider.send(_call("item/agentMessage/delta", {"threadId": "vendor-thread", "turnId": "vendor-turn",
                                                            "delta": "answer", "private": "not forwarded"}))
            self.assertEqual({"threadId": thread, "turnId": turn, "delta": "answer"}, guest.recv()["params"])
            for count in (12, 35):
                provider.send(_call("thread/tokenUsage/updated", {"threadId": "vendor-thread", "turnId": "vendor-turn",
                                                                  "tokenUsage": {"total": {"totalTokens": count}}}))
            provider.send(_call("turn/completed", {"threadId": "vendor-thread", "turn": {
                "id": "vendor-turn", "status": "completed",
            }}))
            self.assertEqual("turn/completed", guest.recv()["method"])
            self.assertEqual((35, False), relay.metrics())

    def test_exhausted_subscription_reports_quota_instead_of_an_outage(self):
        with self.relay() as (guest, provider, relay):
            self.start_turn(guest, provider)
            provider.send({"jsonrpc": "2.0", "method": "error", "params": {
                "error": {"message": "You've hit your usage limit.", "codexErrorInfo": "usageLimitExceeded"},
                "willRetry": False, "threadId": "vendor-thread", "turnId": "vendor-turn"}})
            notice = guest.recv()
            self.assertEqual("error", notice["method"])
            self.assertEqual("Codex subscription limit reached", notice["params"]["error"]["message"])
            deadline = time.monotonic() + 2
            while relay.quota is None and time.monotonic() < deadline:
                time.sleep(0.01)
            self.assertIn("usage limit", relay.quota)
            self.assertEqual((None, False), relay.metrics())  # an exhausted window is not an outage

    def test_rejects_admin_and_override_methods_without_upstream_traffic(self):
        with self.relay() as (guest, _, relay):
            for method, params in (
                ("account/read", {}), ("command/exec", {"command": ["ls"]}),
                ("thread/start", {"config": {"model_provider": "other"}}),
                ("thread/start", {"sandbox": "danger-full-access"}),
                ("thread/start", {"model": "other"}),
                ("turn/start", {"threadId": "arbitrary", "input": [{"type": "image", "url": "remote"}]}),
                ("thread/tokenUsage/updated", {"totalTokens": 1}),
            ):
                self.assertIn("error", guest.request(2, method, **params), method)
            self.assertEqual((0, False), relay.metrics())

    def test_wrong_resolved_model_and_unexpected_native_tool_fail_closed(self):
        with self.relay() as (guest, provider, relay):
            self.start_turn(guest, provider, actual_model="other")
            self.assertIsNone(guest.recv())
            self.assertEqual((None, True), relay.metrics())
        with self.relay() as (guest, provider, relay):
            self.start_turn(guest, provider)
            provider.send(_call("item/commandExecution/requestApproval", {"threadId": "vendor-thread",
                                                                          "turnId": "vendor-turn"}, "approval"))
            self.assertIsNone(guest.recv())
            self.assertEqual((None, True), relay.metrics())

    def test_deadline_is_not_an_outage_or_fake_zero_usage(self):
        with self.relay() as (guest, provider, relay):
            self.start_turn(guest, provider)
            relay.deadline = time.monotonic()
            self.assertIsNone(guest.recv())
            self.assertTrue(relay.expired)
            self.assertEqual((None, False), relay.metrics())

    def test_checks_local_tools_and_rejects_invalid_json(self):
        for ref in ("http://outside/some.json", "file:///etc/passwd"):
            with self.assertRaises(_Invalid):
                _thread_params({"dynamicTools": [{"name": "infinity_file", "description": "file",
                                                  "inputSchema": {"type": "object", "$ref": ref}}]}, MODEL)
        for malformed in (b'{"method":1,"method":2}', b'{"x":NaN}', b'{"x":1e9999}', b'{"x":"\\ud800"}'):
            with self.assertRaises(_Invalid):
                _decode(malformed)

    def test_uses_existing_chatgpt_home_with_original_rotation_lock(self):
        with tempfile.TemporaryDirectory() as temp, patch.dict("os.environ", {"CODEX_HOME": temp}):
            auth = Path(temp) / "auth.json"
            auth.write_text('{"auth_mode":"chatgpt","tokens":{"account_id":"workspace-1"}}')
            auth.chmod(0o600)
            path, lock, workspace = _login()
            self.assertEqual(auth, path)
            self.assertTrue(lock.is_file())
            self.assertEqual("workspace-1", workspace)
            with patch("codex_relay.shutil.which", return_value="/usr/bin/bwrap"):
                command = _command(Path("/official/codex"), path, lock, workspace, MODEL, EFFORT)
            self.assertIn("forced_login_method=\"chatgpt\"", command)
            self.assertIn("forced_chatgpt_workspace_id=\"workspace-1\"", command)
            self.assertIn("/home/codex/auth.lock", command)
            self.assertIn("/auth/auth.json", command)
            self.assertIn("--clearenv", command)
            self.assertIn("--disable-userns", command)
            auth.write_text('{"auth_mode":"apikey","OPENAI_API_KEY":"test"}')
            with self.assertRaises(CodexRelayError):
                _login()

    def test_waits_for_the_window_that_resets_last(self):
        def limits(allowed, primary, secondary):
            return {"ordinaryUsageAllowed": allowed, "rateLimits": {
                "primary": {"usedPercent": primary, "windowDurationMins": 300, "resetsAt": 1000},
                "secondary": {"usedPercent": secondary, "windowDurationMins": 10080, "resetsAt": 9000}}}

        self.assertIsNone(exhausted_window(limits(True, 40, 40)))
        self.assertEqual(exhausted_window(limits(False, 100, 40)), (1000, 300))
        self.assertEqual(exhausted_window(limits(False, 100, 100)), (9000, 10080))
        self.assertIsNone(exhausted_window({"ordinaryUsageAllowed": False}))


if __name__ == "__main__":
    unittest.main()
