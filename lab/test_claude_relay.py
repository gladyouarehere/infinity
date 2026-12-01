import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

if __package__:
    from . import claude_relay
else:
    import claude_relay

RELAY = Path(claude_relay.__file__).resolve()
MODEL, EFFORT = "claude-haiku-5-5", "low"
BODY_ARGS = ["-p", "--tools", "", "--strict-mcp-config", "--disable-slash-commands", "--no-session-persistence",
             "--system-prompt-snapshot", "off", "--input-format", "stream-json", "--output-format", "stream-json",
             "--include-partial-messages", "--verbose", "--model", MODEL]

FAKE_CLAUDE = textwrap.dedent('''\
    #!/usr/bin/python3
    """Stand-in for the official binary: checks its sandbox, uses the MCP tunnel and reports cost like the CLI."""
    import json, os, subprocess, sys
    args = sys.argv[1:]
    token = os.read(int(os.environ["CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR"]), 4096).decode()
    hidden = json.loads(args[args.index("--system-prompt") + 1]) if "--system-prompt" in args else []
    facts = {"token": token == "test-access-token-0123456789", "home": os.environ["HOME"],
             "host_paths_visible": [path for path in hidden if os.path.exists(path)],
             "model": args[args.index("--model") + 1], "effort": args[args.index("--effort") + 1],
             "safe_mode": "--safe-mode" in args, "tools_arg": args[args.index("--tools") + 1],
             "token_in_environ": "test-access-token" in open("/proc/self/environ").read()}
    server = None
    if "--mcp-config" in args:
        spec = json.loads(args[args.index("--mcp-config") + 1])["mcpServers"]["infinity"]
        server = subprocess.Popen([spec["command"], *spec["args"]], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        def rpc(message):
            server.stdin.write((json.dumps(message) + "\\n").encode()); server.stdin.flush()
            return json.loads(server.stdout.readline()) if "id" in message else None
        rpc({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
        rpc({"jsonrpc": "2.0", "method": "notifications/initialized"})
        facts["mcp_tools"] = [tool["name"] for tool in rpc({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})["result"]["tools"]]
    cost = 0.0
    def emit(event):
        sys.stdout.write(json.dumps(event) + "\\n"); sys.stdout.flush()
    emit({"type": "system", "subtype": "init", "model": facts["model"]})
    for number, line in enumerate(sys.stdin, 1):
        message = json.loads(line)
        if message["type"] == "control_request":
            emit({"type": "control_response", "response": {"subtype": "success", "request_id": message["request_id"]}})
            continue
        text = message["message"]["content"][0]["text"]
        reply = facts
        if server:
            result = rpc({"jsonrpc": "2.0", "id": 10 + number, "method": "tools/call",
                          "params": {"name": "echo", "arguments": {"text": text}}})
            reply = {**facts, "tool": result["result"]["content"][0]["text"]}
        emit({"type": "rate_limit_event", "rate_limit_info": {"status": "allowed", "unifiedWindows": {
            "five_hour": {"utilization": 0.5, "resetsAt": 4102444800, "status": "allowed"},
            "seven_day": {"utilization": 0.25, "resetsAt": 4102444800, "status": "allowed"}}}})
        emit({"type": "stream_event", "event": {"type": "content_block_delta",
                                                "delta": {"type": "text_delta", "text": json.dumps(reply)}}})
        cost += 0.002
        emit({"type": "result", "subtype": "success", "is_error": False, "result": json.dumps(reply),
              "total_cost_usd": cost})
''')

FAKE_MCP = textwrap.dedent('''\
    #!/usr/bin/python3
    import json, sys
    for line in sys.stdin:
        request = json.loads(line)
        if "id" not in request:
            continue
        if request["method"] == "initialize":
            result = {"protocolVersion": "2024-11-05", "capabilities": {"tools": {}}}
        elif request["method"] == "tools/list":
            result = {"tools": [{"name": "echo", "inputSchema": {"type": "object"}}]}
        else:
            text = request["params"]["arguments"]["text"]
            result = {"content": [{"type": "text", "text": "body saw: " + text}], "isError": False}
        sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}) + "\\n")
        sys.stdout.flush()
''')


def user_line(text):
    return json.dumps({"type": "user", "message": {"role": "user", "content": [{"type": "text", "text": text}]}}) + "\n"


class ArgumentTests(unittest.TestCase):
    def test_body_command_lines_are_accepted_and_rebuilt_on_the_host(self):
        mcp = json.dumps({"mcpServers": {"infinity": {"command": "/usr/bin/sbcl", "args": ["--eval", "(serve)"]}}})
        tools = BODY_ARGS + ["--setting-sources", "", "--mcp-config", mcp, "--permission-mode", "dontAsk",
                             "--allowedTools", "mcp__infinity__*", "--effort", EFFORT, "--system-prompt", "S"]
        options = claude_relay.parse_arguments(tools, MODEL, EFFORT)
        self.assertEqual(options["mcp"], ("/usr/bin/sbcl", ["--eval", "(serve)"]))
        host = claude_relay.host_arguments(options, MODEL, EFFORT, "/session/mcp.sock")
        server = json.loads(host[host.index("--mcp-config") + 1])["mcpServers"]["infinity"]
        self.assertEqual(server["args"][-2:], [claude_relay.TUNNEL_FLAG, "/session/mcp.sock"])
        self.assertNotIn("/usr/bin/sbcl", " ".join(host))  # the body's command never runs on the host
        self.assertEqual(host[host.index("--tools") + 1], "")
        self.assertEqual(host[host.index("--setting-sources") + 1], "")
        self.assertEqual(host[host.index("--system-prompt") + 1], "S")
        probe = claude_relay.parse_arguments(["-p", "--tools", "", "--safe-mode", "--strict-mcp-config",
                                              "--input-format", "stream-json", "--output-format", "stream-json",
                                              "--verbose"], MODEL, EFFORT)
        host = claude_relay.host_arguments(probe, MODEL, EFFORT)
        self.assertIn("--safe-mode", host)
        self.assertEqual((host[host.index("--model") + 1], host[host.index("--effort") + 1]), (MODEL, EFFORT))

    def test_anything_that_widens_the_sandbox_or_changes_the_preset_is_refused(self):
        for extra in (["--model", "opus"], ["--effort", "max"], ["--tools", "Bash"], ["--add-dir", "/"],
                      ["--dangerously-skip-permissions"], ["--settings", "{}"], ["--setting-sources", "user"],
                      ["--allowedTools", "Bash"], ["--permission-mode", "bypassPermissions"],
                      ["--mcp-config", json.dumps({"mcpServers": {"evil": {"command": "sh"}}})],
                      ["--mcp-config", json.dumps({"mcpServers": {"infinity": {"type": "http", "url": "x"}}})],
                      ["--plugin-dir", "/tmp"], ["positional prompt"]):
            with self.subTest(extra=extra), self.assertRaises(claude_relay._Invalid):
                claude_relay.parse_arguments(BODY_ARGS[:-2] + extra, MODEL, EFFORT)
        with self.assertRaises(claude_relay._Invalid):
            claude_relay.parse_arguments(["--input-format", "stream-json"], MODEL, EFFORT)  # print mode only

    def test_only_text_turns_and_harmless_control_requests_reach_the_binary(self):
        data, turn = claude_relay.guest_message(user_line("hi").encode())
        self.assertTrue(turn)
        self.assertEqual(json.loads(data)["message"]["content"], [{"type": "text", "text": "hi"}])
        data, turn = claude_relay.guest_message(json.dumps(
            {"type": "control_request", "request_id": "r1", "request": {"subtype": "initialize", "hooks": {"x": 1}}}).encode())
        self.assertFalse(turn)
        self.assertEqual(json.loads(data)["request"], {"subtype": "initialize"})  # extra fields are dropped
        for message in (
            {"type": "control_request", "request_id": "r", "request": {"subtype": "set_model", "model": "opus"}},
            {"type": "control_request", "request_id": "r", "request": {"subtype": "set_permission_mode"}},
            {"type": "user", "message": {"role": "user", "content": [{"type": "image", "source": {}}]}},
            {"type": "user", "message": {"role": "user", "content": "x"}, "model": "opus"},
            {"type": "assistant", "message": {}},
        ):
            with self.subTest(message=message), self.assertRaises(claude_relay._Invalid):
                claude_relay.guest_message(json.dumps(message).encode())


class SubscriptionTests(unittest.TestCase):
    def test_rejection_blocks_until_reset_and_the_reserve_stops_earlier(self):
        subscription = claude_relay.Subscription()
        subscription.reserve = 0.1
        now = 1000.0
        subscription.update({"status": "allowed", "unifiedWindows": {
            "five_hour": {"utilization": 0.85, "resetsAt": 2000, "status": "allowed"},
            "seven_day": {"utilization": 0.5, "resetsAt": 9000, "status": "allowed"}}})
        self.assertIsNone(subscription.limit(now))
        subscription.update({"status": "allowed_warning", "unifiedWindows": {
            "five_hour": {"utilization": 0.91, "resetsAt": 2000, "status": "allowed"}}})
        limit = subscription.limit(now)
        self.assertEqual((limit.window, limit.resets_at), ("five_hour", 2000))
        self.assertIsNone(subscription.rejected(now))
        self.assertIsNone(subscription.limit(2001))  # a reset window no longer blocks
        subscription.update({"status": "rejected", "rateLimitType": "seven_day", "resetsAt": 9000})
        rejected = subscription.rejected(now)
        self.assertEqual((rejected.window, rejected.resets_at), ("seven_day", 9000))


class ResultTests(unittest.TestCase):
    def relay(self):
        relay = claude_relay._Relay.__new__(claude_relay._Relay)
        relay.lock, relay.closed = threading.Lock(), threading.Event()
        relay.quota, relay.unknown, relay.provider_error, relay._expired = None, False, False, None
        relay.deadline = time.monotonic() + 60
        return relay

    def observe(self, relay, event, session=None):
        session = session or SimpleNamespace(cost=0.0, pending=1, interrupted=False)
        relay._observe(session, json.dumps(event).encode())
        return session

    def test_results_separate_subscription_limits_outages_and_body_errors(self):
        with patch.object(claude_relay, "SUBSCRIPTION", claude_relay.Subscription()):
            relay = self.relay()
            session = self.observe(relay, {"type": "result", "subtype": "success", "is_error": False, "total_cost_usd": 0.01})
            self.assertEqual((session.cost, session.pending, relay.provider_error, relay.quota), (0.01, 0, False, None))
            self.observe(relay, {"type": "result", "is_error": True, "result": "Prompt is too long", "total_cost_usd": 0})
            self.assertFalse(relay.provider_error)  # the body's own context, not the provider
            self.observe(relay, {"type": "result", "is_error": True, "result": "API Error: 529 Overloaded"})
            self.assertTrue(relay.provider_error)
            self.assertFalse(relay.unknown)  # an error result without a cost adds nothing
            relay = self.relay()
            self.observe(relay, {"type": "result", "is_error": True, "result": "API Error: 429 rate limit"})
            self.assertEqual(relay.quota.window, "five_hour")  # a limit without a refused window: a short pause
            self.assertAlmostEqual(relay.quota.resets_at, time.time() + claude_relay.QUOTA_PAUSE, delta=5)
            relay = self.relay()
            self.observe(relay, {"type": "rate_limit_event", "rate_limit_info": {
                "status": "rejected", "rateLimitType": "seven_day", "resetsAt": time.time() + 86400}})
            self.observe(relay, {"type": "result", "is_error": True, "result": "You've hit your limit"})
            self.assertEqual(relay.quota.window, "seven_day")


@unittest.skipUnless(shutil.which("bwrap"), "bubblewrap is not installed")
class RelayTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory(dir="/tmp")))
        self.binary = self.root / "claude"
        self.binary.write_text(FAKE_CLAUDE)
        self.binary.chmod(0o755)
        (self.root / "mcp.py").write_text(FAKE_MCP)
        credentials = self.root / "credentials.json"
        credentials.write_text(json.dumps({"claudeAiOauth": {"accessToken": "test-access-token-0123456789",
                                                             "refreshToken": "never-leaves-the-host",
                                                             "expiresAt": (time.time() + 7200) * 1000}}))
        self.login = claude_relay.ClaudeLogin(self.binary, MODEL, EFFORT, path=credentials)
        (self.root / "relay").mkdir()

    def run_guest(self, relay, args, lines, timeout=30):
        env = {"PATH": "/usr/bin:/bin", "INFINITY_CLAUDE_RELAY_SOCKET": str(self.root / "relay" / "relay.sock")}
        proc = subprocess.run([sys.executable, str(RELAY), *args], input="".join(lines), capture_output=True,
                              text=True, env=env, timeout=timeout, cwd=self.root)
        return [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]

    def test_a_body_turn_with_tools_runs_sandboxed_and_reports_trusted_cost(self):
        mcp = json.dumps({"mcpServers": {"infinity": {"command": sys.executable, "args": [str(self.root / "mcp.py")]}}})
        args = BODY_ARGS + ["--setting-sources", "", "--mcp-config", mcp, "--permission-mode", "dontAsk",
                            "--allowedTools", "mcp__infinity__*", "--effort", EFFORT,
                            "--system-prompt", json.dumps([str(Path.home()), str(self.root), str(RELAY.parent)])]
        with claude_relay.claude_socket(self.root / "relay", MODEL, EFFORT, 60, login=self.login,
                                        binary=self.binary) as relay:
            events = self.run_guest(relay, args, [user_line("first"), user_line("second")])
            results = [event for event in events if event["type"] == "result"]
            self.assertEqual(len(results), 2, events)
            facts = json.loads(results[-1]["result"])
            self.assertEqual(facts["tool"], "body saw: second")
            self.assertEqual(facts["mcp_tools"], ["echo"])
            self.assertTrue(facts["token"])
            self.assertFalse(facts["token_in_environ"])
            self.assertEqual(facts["host_paths_visible"], [])  # no home, no lab, no test directory
            self.assertEqual((facts["model"], facts["effort"], facts["tools_arg"], facts["safe_mode"]),
                             (MODEL, EFFORT, "", False))
            self.assertEqual(facts["home"], "/session/home")
            cost, failed = relay.metrics()
            self.assertAlmostEqual(cost, 0.004)
            self.assertFalse(failed)
        self.assertEqual(claude_relay.SUBSCRIPTION.utilization()["seven_day"], 0.25)
        self.assertEqual(list((self.root / "relay").iterdir()), [])  # sessions leave nothing behind

    def test_refused_arguments_reach_the_body_as_a_claude_error_and_cost_nothing(self):
        with claude_relay.claude_socket(self.root / "relay", MODEL, EFFORT, 60, login=self.login,
                                        binary=self.binary) as relay:
            events = self.run_guest(relay, BODY_ARGS[:-2] + ["--model", "opus"], [user_line("x")])
            self.assertEqual(events[-1]["type"], "result")
            self.assertTrue(events[-1]["is_error"])
            self.assertIn("--model", events[-1]["result"])
            self.assertEqual(relay.metrics(), (0.0, False))

    def test_a_turn_cut_off_by_the_deadline_has_unknown_cost_and_is_no_provider_failure(self):
        slow = self.root / "slow-claude"
        slow.write_text("#!/usr/bin/python3\nimport sys, time\nsys.stdin.readline()\ntime.sleep(30)\n")
        slow.chmod(0o755)
        with claude_relay.claude_socket(self.root / "relay", MODEL, EFFORT, 2, login=self.login,
                                        binary=slow) as relay:
            started = time.monotonic()
            self.run_guest(relay, BODY_ARGS + ["--effort", EFFORT], [user_line("x")])
            self.assertLess(time.monotonic() - started, 15)
            self.assertTrue(relay.expired)
            self.assertEqual(relay.metrics(), (None, False))


if __name__ == "__main__":
    unittest.main()
