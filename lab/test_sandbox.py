import contextlib
import io
import json
from pathlib import Path
import os
import shutil
import socket
import tarfile
import subprocess
import tempfile
import time
from types import SimpleNamespace
import unittest
import uuid
from unittest.mock import patch

if __package__:
    from . import sandbox
else:
    import sandbox


class RelayTests(unittest.TestCase):
    def test_rebuilds_request_and_pins_only_upstream(self):
        data = {
            "messages": [{"role": "user", "content": "hello"}], "model": "untrusted", "models": ["fallback"],
            "provider": {"only": ["untrusted"], "allow_fallbacks": True}, "stream": False,
            "stream_options": {"include_usage": False}, "max_tokens": 10**6, "n": 10,
            "plugins": [{"id": "web"}], "reasoning": {"effort": "none", "max_tokens": 10**6},
        }
        result = json.loads(sandbox._request(json.dumps(data).encode(), "trusted", "pinned"))
        self.assertEqual(result, {
            "messages": data["messages"], "model": "trusted", "provider": {"only": ["pinned"], "allow_fallbacks": False},
            "stream": True, "stream_options": {"include_usage": True}, "max_tokens": sandbox.MAX_OUTPUT_TOKENS,
            "reasoning": {"effort": "max"},
        })

    def test_rejects_remote_media_hosted_tools_and_remote_schema(self):
        message = {"role": "user", "content": "hello"}
        for request in (
            {"messages": [dict(message, content=[{"type": "image_url", "image_url": {"url": "https://example.com"}}])]},
            {"messages": [message], "tools": [{"type": "web_search"}]},
            {"messages": [message], "tools": [{"type": "function", "function": {
                "name": "remote", "parameters": {"$ref": "https://example.com/schema"},
            }}]},
        ):
            with self.subTest(request=request), self.assertRaises(sandbox._Rejected):
                sandbox._request(json.dumps(request).encode(), "model", "pin")

    def test_strict_http_framing(self):
        headers = b"POST " + sandbox.ENDPOINT + b" HTTP/1.1\r\n"
        self.assertEqual(sandbox._read_post(io.BytesIO(headers + b"Content-Length: 2\r\n\r\n{}")), b"{}")
        for malformed in (
            b"GET /status HTTP/1.1\r\n\r\n",
            headers + b"Content-Length: 2\r\ncontent-length: 2\r\n\r\n{}",
            headers + b"Content-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n{}",
            headers + b"Content-Length: 9\r\n\r\n{}",
        ):
            with self.subTest(malformed=malformed), self.assertRaises(sandbox._Rejected):
                sandbox._read_post(io.BytesIO(malformed))

    def test_streaming_requires_done_pin_and_authoritative_cost(self):
        prefix = b': upstream keepalive\r\n\r\ndata: {"provider":"DeepInfra","choices":[]}\r\n\r\n'
        usage = b'data: {"choices":[],\ndata: "usage":{"cost":0.004}}\n\n'
        done = b"data: [DONE]\n\n"
        full = prefix + usage + done
        sent = []
        cost, ending = sandbox._stream(io.BytesIO(full), sent.append, "deepinfra", time.monotonic() + 2, b"host-key")
        self.assertEqual(cost, 0.004)
        self.assertEqual(b"".join(sent), prefix + usage)
        self.assertEqual(ending, done)
        for response in (prefix + done, usage + done, full.replace(b"DeepInfra", b"Other"), prefix + usage,
                         full.replace(b"0.004", b"true"), full.replace(b"0.004", b"-1")):
            with self.subTest(response=response), self.assertRaises(sandbox._UpstreamError):
                sandbox._stream(io.BytesIO(response), lambda _: None, "deepinfra", time.monotonic() + 2,
                                b"host-key")

    def test_relay_caps_calls_and_keeps_uncertain_cost_out(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as directory:
            with sandbox._Relay(Path(directory) / "socket", "host-key", "model", "pin", 2,
                                limits={**sandbox.GRADING_RELAY, "calls": 1}) as relay:
                self.assertEqual(relay.metrics(), (0.0, False))
                self.assertTrue(relay.reserve(100))
                self.assertFalse(relay.reserve(100))
                self.assertEqual(relay.metrics(), (None, False))
                relay.finish(None, True)
                self.assertEqual(relay.metrics(), (None, True))

    def test_growth_spend_keeps_completed_dollars_visible_during_another_call(self):
        with tempfile.TemporaryDirectory() as directory:
            with sandbox._Relay(Path(directory) / "socket", "host-key", "model", None, 2,
                                upstream="opencode", limits=sandbox.GROWTH_RELAY) as relay:
                self.assertTrue(relay.reserve(100))
                relay.finish(.002, False)
                self.assertTrue(relay.reserve(100))
                self.assertEqual(relay.spent(), .002)
                self.assertEqual(relay.metrics(), (None, False))

    def test_opencode_requests_carry_no_routing_and_streams_must_bill_the_go_subscription(self):
        body = json.dumps({"model": "other", "messages": [{"role": "user", "content": "hi"}], "session_id": "s",
                           "max_tokens": 50}).encode()
        sent = json.loads(sandbox._request(body, "deepseek-v4.1-flash", None, "opencode", "max"))
        self.assertEqual((sent["model"], sent["reasoning_effort"]), ("deepseek-v4.1-flash", "max"))
        unlimited = json.dumps({"messages": [{"role": "user", "content": "hi"}]}).encode()
        self.assertEqual(json.loads(sandbox._request(unlimited, "m", None, "opencode", "max", output=65536))["max_tokens"],
                         65536)
        for key in ("provider", "reasoning", "session_id"):
            self.assertNotIn(key, sent)

        def stream(usage):
            lines = [b'data: {"choices":[{"delta":{"content":"391"}}]}\n', b"\n",
                     b"data: " + json.dumps({"choices": [], "usage": usage}).encode() + b"\n", b"\n",
                     b"data: [DONE]\n", b"\n"]
            return io.BytesIO(b"".join(lines))
        go = {"cost": 0, "opencode": {"billing_source": "go", "list_cost": 1.8e-05}}
        sent_lines = []
        cost, ending = sandbox._stream(stream(go), sent_lines.append, None, time.monotonic() + 5, b"key", "opencode")
        self.assertEqual((cost, ending), (1.8e-05, b"data: [DONE]\n\n"))
        for usage in ({"cost": 0.01, "opencode": {"billing_source": "balance", "list_cost": 0.01}},
                      {"cost": 0.01, "opencode": {"billing_source": "go", "list_cost": 0.01}}, {"cost": 0}):
            with self.subTest(usage=usage), self.assertRaises(sandbox._UpstreamError):
                sandbox._stream(stream(usage), lambda _: None, None, time.monotonic() + 5, b"key", "opencode")

    def test_failure_after_the_trial_deadline_is_a_timeout_not_a_provider_outage(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as directory:
            with sandbox._Relay(Path(directory) / "socket", "host-key", "model", "pin", 2) as relay:
                self.assertTrue(relay.reserve(100))
                relay.deadline = time.monotonic() - 1
                relay.finish(None, True)
                self.assertEqual(relay.metrics(), (None, False))
                self.assertTrue(relay.expired)
                self.assertFalse(relay.reserve(100))

def archive(*members):
    stream = io.BytesIO()
    with tarfile.open(fileobj=stream, mode="w", format=tarfile.USTAR_FORMAT) as tar:
        root = tarfile.TarInfo(".")
        root.type = tarfile.DIRTYPE
        tar.addfile(root)
        for name, kind, size in members:
            item = tarfile.TarInfo(name)
            item.type = kind
            item.size = size
            item.mode = 0o4755
            if kind in (tarfile.SYMTYPE, tarfile.LNKTYPE):
                item.linkname = "../outside"
            tar.addfile(item, io.BytesIO(b"a" * size) if size else None)
    stream.seek(0)
    return stream


class ArtifactTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.output = self.root / "work"

    def test_extracts_files_without_mode_bits_that_grant_privileges(self):
        sandbox._extract(archive(("./src", tarfile.DIRTYPE, 0), ("./src/tool", tarfile.REGTYPE, 3)), self.output)
        self.assertEqual((self.output / "src/tool").read_bytes(), b"aaa")
        self.assertEqual((self.output / "src/tool").stat().st_mode & 0o7777, 0o755)

    def test_rejects_unsafe_members_without_leaving_partial_output(self):
        regular = tarfile.REGTYPE
        for member in (("../outside", regular, 3), ("./a/../outside", regular, 3), ("/outside", regular, 3),
                       ("./a", tarfile.SYMTYPE, 0), ("./a", tarfile.LNKTYPE, 0), ("./a", tarfile.FIFOTYPE, 0),
                       ("./old", regular, 3)):
            with self.subTest(member=member), self.assertRaises(sandbox._Rejected):
                sandbox._extract(archive(("./old", regular, 2), member), self.output)
            self.assertFalse(self.output.exists())
            self.assertEqual(list(self.root.iterdir()), [])

    def test_rejects_files_over_budget(self):
        with patch.object(sandbox, "MAX_FILE", 2), self.assertRaises(sandbox._Rejected):
            sandbox._extract(archive(("./tool", tarfile.REGTYPE, 3)), self.output)
        self.assertFalse(self.output.exists())

    def test_codex_candidate_mounts_only_the_shim_and_subscription_socket_with_no_credentials(self):
        staged = self.root / "staged"
        staged.mkdir()
        driver = self.root / "driver.lisp"
        driver.touch()
        relay = SimpleNamespace(expired=False, quota=None)

        @contextlib.contextmanager
        def codex_socket(directory, model, effort, timeout):
            self.assertEqual((model, effort, timeout), ("gpt-6.1-terra", "low", 8 + 3 * sandbox.DOCKER_TIMEOUT))
            with socket.socket(socket.AF_UNIX) as server:
                server.bind(str(directory / "relay.sock"))
                yield relay

        def disarm():
            relay.closed = True

        def metrics():
            self.assertTrue(relay.closed)
            return 320, False

        relay.disarm, relay.metrics = disarm, metrics
        with patch.object(sandbox, "codex_socket", codex_socket), \
             patch.object(sandbox, "_relay", side_effect=AssertionError("OpenRouter fallback")), \
             patch.object(sandbox, "_container", return_value=contextlib.nullcontext("container")) as container, \
             patch.object(sandbox, "_docker", return_value=0) as docker, \
             patch.object(sandbox, "_export", return_value=True):
            outcome = sandbox.run_candidate(staged, self.output, driver, provider="codex", model="gpt-6.1-terra",
                                            effort="low", memory="256m", cpus=1, timeout=8)
        mounts = container.call_args.args[2]
        self.assertTrue(any(mount.endswith("/relay.sock,dst=/codex-relay.sock,readonly") for mount in mounts))
        self.assertTrue(any(mount.endswith("/codex,dst=/usr/local/bin/codex,readonly") for mount in mounts))
        self.assertFalse(any("/grade-router.sock" in mount for mount in mounts))
        env = docker.call_args.args
        self.assertIn("INFINITY_PROVIDER=codex", env)
        self.assertIn("INFINITY_CODEX_MODEL=gpt-6.1-terra", env)
        self.assertIn("INFINITY_CODEX_RELAY_SOCKET=/codex-relay.sock", env)
        self.assertFalse(any("OPENROUTER" in arg or "CODEX_HOME" in arg for arg in env))
        self.assertEqual((outcome["ok"], outcome["total_tokens"], outcome["provider_error"]), (True, 320, False))
        self.assertNotIn("usd", outcome)


    def test_claude_candidate_mounts_only_the_shim_and_relay_socket_with_no_login(self):
        staged = self.root / "staged"
        staged.mkdir()
        driver = self.root / "driver.lisp"
        driver.touch()
        relay = SimpleNamespace(expired=False, quota=None)
        login = SimpleNamespace(token=lambda seconds: self.assertGreater(seconds, 8) or "access-token")

        @contextlib.contextmanager
        def claude_socket(directory, model, effort, timeout, *, login, limits):
            self.assertEqual((model, effort, timeout), ("claude-haiku-5-5", "low", 8 + 3 * sandbox.DOCKER_TIMEOUT))
            with socket.socket(socket.AF_UNIX) as server:
                server.bind(str(directory / "relay.sock"))
                yield relay

        relay.disarm, relay.metrics = lambda: None, lambda: (0.0031, False)
        with patch.object(sandbox, "claude_socket", claude_socket), \
             patch.object(sandbox, "_relay", side_effect=AssertionError("OpenRouter fallback")), \
             patch.object(sandbox, "_container", return_value=contextlib.nullcontext("container")) as container, \
             patch.object(sandbox, "_docker", return_value=0) as docker, \
             patch.object(sandbox, "_export", return_value=True):
            outcome = sandbox.run_candidate(staged, self.output, driver, provider="claude", model="claude-haiku-5-5",
                                            effort="low", memory="256m", cpus=1, timeout=8, login=login)
        mounts = container.call_args.args[2]
        self.assertTrue(any(mount.endswith("/relay.sock,dst=/claude-relay.sock,readonly") for mount in mounts))
        self.assertTrue(any(mount.endswith("/claude,dst=/usr/local/bin/claude,readonly") for mount in mounts))
        self.assertFalse(any(".credentials" in mount or "/grade-router.sock" in mount for mount in mounts))
        env = docker.call_args.args
        self.assertIn("INFINITY_PROVIDER=claude", env)
        self.assertIn("INFINITY_CLAUDE_RELAY_SOCKET=/claude-relay.sock", env)
        self.assertFalse(any("TOKEN" in arg or "access-token" in arg or "OPENROUTER" in arg for arg in env))
        self.assertEqual((outcome["ok"], outcome["usd"], outcome["provider_error"]), (True, 0.0031, False))


@unittest.skipUnless(os.environ.get("INFINITY_DOCKER_SMOKE") == "1", "requires the lab Docker image")
class DockerSmokeTests(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.staged, self.output, self.driver = (root / name for name in ("staged", "output", "driver.lisp"))
        (self.staged / "src").mkdir(parents=True)
        self.limits = {"memory": "256m", "cpus": 1.0}

    def candidate(self, script, timeout=8):
        self.driver.write_text(script, encoding="utf-8")
        identity = uuid.uuid4()
        with patch.object(sandbox.uuid, "uuid4", return_value=identity):
            outcome = sandbox.run_candidate(self.staged, self.output, self.driver, key="host-key", model="test",
                                            pin="test", timeout=timeout, **self.limits)
        containers = subprocess.check_output(["docker", "ps", "-aq", "--filter",
                                              f"name=^/infinity-grade-{identity.hex}$"], timeout=3)
        self.assertEqual(containers, b"")
        return outcome

    def test_candidate_and_check_have_no_network_and_export_only_workspace(self):
        (self.staged / "src/load.lisp").write_text(
            '(with-open-file (out "result" :direction :output) (write-line "ran" out))', encoding="utf-8")
        (self.staged / "probe.py").write_text(
            "import json, os, pathlib, socket, subprocess\n"
            "assert {name for _, name in socket.if_nameindex()} == {'lo'}\n"
            "assert pathlib.Path('result').read_text().strip() == 'ran'\n"
            "assert not pathlib.Path('/var/run/docker.sock').exists()\n"
            "if os.environ.get('OPENROUTER_API_KEY'):\n"
            "    assert os.environ['OPENROUTER_API_KEY'] == 'grading-relay'\n"
            "    assert pathlib.Path('/grade-router.sock').is_socket()\n"
            "    request = json.dumps({'messages': [{'role': 'user', 'content': 'hi'}]})\n"
            "    config = 'data-binary = ' + json.dumps(request) + '\\n'\n"
            "    args = '--disable --config - --proto =https --silent --include --suppress-connect-headers '\n"
            "    args += '--no-buffer --connect-timeout 2 --max-time 5 https://openrouter.ai/api/v1/chat/completions'\n"
            "    response = subprocess.check_output(['curl', *args.split()], input=config.encode())\n"
            "    assert response.endswith(b'data: [DONE]\\n\\n')\n"
            "else:\n"
            "    assert not pathlib.Path('/grade-router.sock').is_socket()\n"
            "    try:\n"
            "        pathlib.Path('written-by-check').touch()\n"
            "    except OSError:\n"
            "        pass\n"
            "    else:\n"
            "        raise AssertionError('check workspace was writable')\n", encoding="utf-8")

        def fake_provider(relay, request, send, start):
            self.assertEqual(json.loads(request)["provider"], {"only": ["test"], "allow_fallbacks": False})
            start(200)
            stream = io.BytesIO(b'data: {"provider":"test","usage":{"cost":0.004}}\n\ndata: [DONE]\n\n')
            return sandbox._stream(stream, send, relay.pin, relay.deadline, b"host-key")

        with patch.object(sandbox._Relay, "forward", fake_provider):
            result = self.candidate(
                '(load "/work/src/load.lisp")\n'
                '(sb-ext:exit :code (sb-ext:process-exit-code '
                '(sb-ext:run-program "/usr/bin/python" (list "-B" "probe.py"))))')
        self.assertTrue(result["ok"])
        self.assertEqual((result["usd"], result["provider_error"]), (0.004, False))
        self.assertEqual((self.output / "result").read_text(), "ran\n")
        self.assertTrue(sandbox.run_check(self.output, ["probe.py"], **self.limits))
        self.assertFalse((self.output / "written-by-check").exists())

    def test_real_bench_driver_completes_a_turn_through_the_relay(self):
        repo = Path(__file__).resolve().parents[1]
        for source in (repo / "src").glob("*.lisp"):
            shutil.copyfile(source, self.staged / "src" / source.name)
        state = self.staged / ".infinity"
        state.mkdir()
        (state / "prompt").write_text("Reply with wire-ok.")
        (state / "agent-config.json").write_text('{"provider":"openrouter","model":"test","reasoning":"max"}')

        def fake_provider(relay, request, send, start):
            self.assertEqual(json.loads(request)["messages"][-1]["content"], "Reply with wire-ok.")
            start(200)
            stream = io.BytesIO(
                b'data: {"id":"test-1","provider":"test","choices":[{"index":0,"delta":{"content":"wire-ok"},'
                b'"finish_reason":"stop"}],"usage":{"prompt_tokens":20,"completion_tokens":3,"cost":0.004}}\n\n'
                b'data: [DONE]\n\n')
            return sandbox._stream(stream, send, relay.pin, relay.deadline, b"host-key")

        with patch.object(sandbox._Relay, "forward", fake_provider):
            result = sandbox.run_candidate(self.staged, self.output, repo / "evaluation/bench-agent.lisp",
                                           key="host-key", model="test", pin="test", timeout=8, **self.limits)
        self.assertEqual((result["ok"], result["usd"], result["provider_error"]), (True, .004, False))
        events = [json.loads(line) for line in (self.output / ".infinity/events").read_text().splitlines()]
        self.assertEqual(events[-1]["event"]["text"], "wire-ok")

    def test_crash_before_model_is_zero_cost(self):
        result = self.candidate("(sb-ext:exit :code 9)")
        self.assertEqual((result["ok"], result["usd"], result["provider_error"]), (False, 0.0, False))
        self.assertFalse(result["timed_out"])
        self.assertFalse(self.output.exists())

    def test_timed_out_candidate_is_removed(self):
        result = self.candidate("(sleep 60)", timeout=1)
        self.assertEqual((result["ok"], result["usd"], result["provider_error"]), (False, 0.0, False))
        self.assertTrue(result["timed_out"])
        self.assertFalse(self.output.exists())


if __name__ == "__main__":
    unittest.main()
