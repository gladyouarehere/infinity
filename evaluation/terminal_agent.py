"""Infinity adapter for the Terminal-Bench 1.x custom agent interface."""
import io
import json
import os
from pathlib import Path
import tarfile

from terminal_bench.agents.base_agent import AgentResult, BaseAgent


class InfinityAgent(BaseAgent):
    @staticmethod
    def name():
        return "infinity"

    def perform_task(self, instruction, session, logging_dir=None):
        container = session.container

        def execute(args, **kwargs):
            result = container.exec_run(args, **kwargs)
            if result.exit_code:
                raise RuntimeError(f"Terminal setup or execution failed ({args[0]}, {result.exit_code})")
            return result.output

        execute(["sh", "-ec", "command -v sbcl && command -v curl || "
                 "(apt-get update && apt-get install -y sbcl curl ca-certificates)"])
        execute(["mkdir", "-p", "/opt/infinity", ".infinity"])
        source = Path(os.environ["INFINITY_TERMINAL_HARNESS"])
        archive = io.BytesIO()
        with tarfile.open(fileobj=archive, mode="w") as bundle:
            for name in ("src", "evaluation/run.lisp", "evaluation/agent-settings.lisp",
                         "evaluation/public-agent.lisp"):
                bundle.add(source / name, arcname=name)
        container.put_archive("/opt/infinity", archive.getvalue())
        execute(["sh", "-c", 'printf %s "$1" > .infinity/prompt', "sh", instruction])
        environment = {k: os.environ[k] for k in ("OPENROUTER_API_KEY", "INFINITY_BENCH_MODEL",
                                                   "INFINITY_BENCH_EFFORT", "INFINITY_TOKEN_BUDGET")}
        environment["INFINITY_PUBLIC_AGENT"] = "/opt/infinity/evaluation/public-agent.lisp"
        execute(["sbcl", "--script", "/opt/infinity/evaluation/run.lisp"], environment=environment)
        events = [json.loads(line) for line in execute(["cat", ".infinity/events"]).splitlines()]
        if events[-1]["kind"] != "outcome":
            raise ValueError("Incomplete Infinity trace")
        usage = [e["usage"] for e in events if e["kind"] == "model"
                 and e.get("error") != "Issue token budget exhausted"]
        dest = Path(logging_dir)
        dest.mkdir(parents=True, exist_ok=True)
        (dest / "infinity-usage.json").write_text(json.dumps(dict(
            tokens=sum(u["total_tokens"] for u in usage), usd=sum(u["cost"] for u in usage))))
        return AgentResult(total_input_tokens=sum(u["prompt_tokens"] for u in usage),
                           total_output_tokens=sum(u["completion_tokens"] for u in usage))
