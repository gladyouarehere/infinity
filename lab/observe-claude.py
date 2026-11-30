#!/usr/bin/env python3
"""Forward Claude's stream unchanged and record only benchmark observations."""
import json
import os
import signal
import subprocess
import sys


def observe():
    cost = 0
    env = os.environ.copy()
    # A version-manager shim may look up claude by name again.
    wrapper_path = os.path.dirname(os.path.abspath(sys.argv[0])) + os.pathsep
    env["PATH"] = env.get("PATH", os.defpath).removeprefix(wrapper_path)
    with open(os.environ["BENCH_CLAUDE_TRACE"], "a", encoding="utf-8", buffering=1) as trace, \
            subprocess.Popen([env["BENCH_CLAUDE_BIN"], *sys.argv[1:]], stdout=subprocess.PIPE, env=env) as cli:
        def terminate(*_):
            if cli.poll() is None:
                cli.terminate()
        signal.signal(signal.SIGTERM, terminate)
        for line in cli.stdout:
            try:
                event = json.loads(line)
            except ValueError:
                event = {}
            kind = event.get("type") if isinstance(event, dict) else None
            row = None
            if kind == "system" and event.get("subtype") == "init":
                row = {"kind": "init", "model": event.get("model"), "key_source": event.get("apiKeySource")}
            elif kind == "assistant":
                message = event["message"]
                row = {"kind": "assistant", "model": message.get("model"), "id": message.get("id")}
            elif kind == "result":
                raw = event.get("usage") or {}
                uncached, read, written = (raw.get(key) for key in
                                            ("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"))
                output = raw.get("output_tokens")
                inputs = (uncached, read, written)
                tokens = sum(inputs) if all(type(n) is int for n in inputs) else None
                total = event.get("total_cost_usd")
                usage = {"prompt_tokens": tokens, "completion_tokens": output,
                         "prompt_tokens_details": {"cached_tokens": read, "cache_write_tokens": written},
                         "total_tokens": tokens + output if tokens is not None and type(output) is int else None,
                         "cost": total - cost if type(total) in (float, int) and total >= cost else None}
                if type(total) in (float, int):
                    cost = total
                row = {"kind": "result", "usage": usage if any((*inputs, output)) else None,
                       "ms": event.get("duration_ms"), "api_ms": event.get("duration_api_ms"),
                       "ok": event.get("subtype") == "success" and event.get("is_error") is False}
            if row is not None:
                trace.write(json.dumps(row) + "\n")
            if ((row and row["kind"] in ("init", "assistant") and row["model"] != os.environ["BENCH_CLAUDE_MODEL"])
                    or (row and row["kind"] == "init" and row["key_source"] not in ("none", "oauth"))):
                print("Claude did not confirm the requested model and subscription route", file=sys.stderr)
                terminate()
                return 1
            sys.stdout.buffer.write(line)
            sys.stdout.buffer.flush()
        return cli.wait()


if __name__ == "__main__":
    raise SystemExit(observe())
