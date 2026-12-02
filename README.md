# Infinity

Infinity is not one more coding harness with a feature list. It is a minimal living core: started once inside a persistent SBCL image and meant never to be switched off, it receives goals and grows whatever its body lacks to reach them. Its editor, command dispatcher, model-request builder and agent loop are part of the editable program. A native desktop client and the browser viewer can both connect to the same harness.

## Core idea

Most harnesses gain abilities when their authors ship them. Infinity reverses that. We write the smallest correct bootstrap, give it a goal and never say how to reach it. Asked which ports are open, a body that can only evaluate code and read, write and delete files has to give itself a way to run programs, keep it and reuse it for the next goal. After enough goals the harness has grown large because each task forced it to, not because anyone planned the features.

Every decision in this repository follows from that:

1. **Goals, never methods.** Tasks and prompts state the desired result. Nothing tells Infinity which language, tool or approach to use, not even as a hint.
2. **Facts instead of advice.** Its prompt describes its situation truthfully: it runs inside a persistent SBCL image; its body is the code under `src/`; code it evaluates takes effect at once but is lost on restart unless written to source and activated; a restart ends the running process, while the journal survives.
3. **We build the bootstrap; Infinity builds the rest.** People and outside agents write only the minimal core: the primitives (evaluate code; read, write and delete files), the model loop, and what keeps the process alive and repairable: validation before activation, rollback, recovery boot, timeouts, cancellation and the journal. Every other capability should come from Infinity growing itself in response to goals.
4. **Correct and unkillable first.** An error in evaluated code, a failed activation or a broken edit must never stop the process or leave it unable to repair itself. Bootstrap defects are the one kind of work that belongs outside Infinity.
5. **Measure from outside, change from inside.** Benchmarks, graders and baselines are its environment, not its body. They may be improved from outside; the body improves itself against them.

Before changing anything, ask whether it fixes the bootstrap: a crash, an unrecoverable state, or an inability to repair or extend itself. If it instead adds a capability or tells Infinity how to work, give Infinity a goal that needs it and let it make the change. Parts of the current code predate this rule; [priority 8 in the bootstrap guide](BOOTSTRAP.md#improvement-priorities) lists them.

## First milestone

Boot one SBCL process and open its web UI. Give it a task, then ask it to improve its line editor while the task is running. Have it use the improved editor to change the next request it sends to the model. See the exact source changes and the first call under each revision. Refresh the browser, then cold-boot SBCL and verify that the conversation and the working changes survive both.

## Run Infinity

Install SBCL, curl, inotify-tools and util-linux. Put your OpenRouter key in the project-root `.env`:

```dotenv
OPENROUTER_API_KEY=your-key-here
# Optional: OPENROUTER_MODEL=deepseek/deepseek-v4.1-flash-1017
```

Exported variables take precedence. Keep `.env` private; the server reads it and sends the key only to OpenRouter. The default OpenRouter model is [DeepSeek V4.1 Flash 1017](https://openrouter.ai/deepseek/deepseek-v4.1-flash-1017).

### Native desktop

Build [infinity-ui](https://codeberg.org/waterfall/infinity-ui) (ABI 7) with `make -C /path/to/infinity-ui`. It requires a C compiler, Make, SDL3 development files (3.2+) and pkg-config. The desktop also needs SBCL with CFFI available to ASDF and a Linux display with an SDL GPU driver. None of these graphics dependencies are needed on the harness host.

Run the harness and desktop separately:

```sh
./start.sh --headless
./GUI.sh
```

The launcher uses `~/Projects/infinity-ui` if present. Set `INFINITY_UI_DIR` for a different checkout, or register the toolkit with ASDF.

The desktop shows the conversation, streams Markdown and tool activity, and can send, stop, and select a model. Enter sends; Shift+Enter inserts a newline. Closing the desktop does not stop the harness. Tools, Growth, and Benchmark management remain available in the browser. Use `./start.sh --headless` for the watched launcher, `./stop.sh` to stop it, or send SIGTERM to the printed PID for a direct headless boot.

The native client uses the existing loopback HTTP/JSON and SSE endpoints. For a remote harness, forward its port over SSH (`ssh -N -L 8080:127.0.0.1:8080 server`) and point the desktop at the local port with `--url http://127.0.0.1:8080`. The API does not authenticate clients on loopback; do not publish it.

### Browser and terminal

```sh
./start.sh
```

The terminal and browser at `http://127.0.0.1:8080/` share one conversation. Enter sends; Shift+Enter inserts a newline in the browser. `INFINITY_PORT` changes the port. Ctrl-D or `./stop.sh` exits; running `./start.sh` again replaces the running instance from this checkout. If an older offline process still owns the port, stop it from its original terminal.

`./start.sh` watches the served HTML and JavaScript and refreshes open pages on save. External edits to `boot.lisp` or `src/*.lisp` restart the backend after accepted prompts finish; `INFINITY_WATCH=0` turns this watcher off, so external edits never restart the process. Agent-managed Lisp edits use live activation. A page with an unsent draft waits until you send or clear it before refreshing. If edited Lisp fails to boot, fix the reported error and run `./start.sh` again, or boot a saved revision directly with `sbcl --script boot.lisp --revision r1` (preserving working edits and `CURRENT`).

**Tools** shows registered commands, the active revision and the SBCL PID. **Growth** shows recognized Lisp definitions in memory and on disk, with source, module grouping, timestamps and observed use. **Chat** streams expandable tool and revision cards with arguments, timing, diffs and results. **Stop** requests cancellation of the active turn. The arrows above and below the composer jump between your submitted prompts without changing your draft. Scroll up to reveal the separate jump-to-bottom arrow.

Open **Model** or **Reasoning**, then choose **Orchestrator** for the main reply or **Subagents** for delegated work. Delegation adds up to three parallel, self-contained assignments and one synthesis request. Each child sees its assignment and can read, search and edit files and evaluate Lisp, but cannot delegate.

The default is to collect all independent findings. Only interchangeable alternatives should race: the first successful response is not proof of correctness. The supervisor observes completions as they arrive, cancels unnecessary local requests, and hands the orchestrator reports in assignment order. The timeline shows whether a child has started, begun responding, finished, failed or been cancelled. These are observed states, not completion estimates. Stopping a local request does not guarantee that the provider stops billing immediately.

Prompts, completed conversation history **and requested tool results** are sent to the active model provider. Run in a trusted workspace: the file tools exclude hidden paths (including `.env`) and symlinks, and child processes strip provider credentials, but visible files may still contain secrets. Do not run against a tree being modified by untrusted processes. The local transcript and saved Lisp revisions are stored in `.infinity/`; old offline transcripts are not sent to providers.

### Staying alive

`./start.sh` is also the reviver. Exit status 0 or a stop request ends it, and 75 restarts after external edits. Any other end is a death. The reviver then writes a death report to `.infinity/death/` (exit status or signal, time, the last 3,000 bytes of error output) and starts Infinity again. The new process journals `process.died`. Its first prompt reports the death and carries the interrupted goal and the calls made for it. It asks Infinity to continue and to make sure that cause of death cannot happen again. After three deaths in a row, each within two minutes of starting, the reviver boots the previous saved revision and stops sending that prompt. After five it gives up.

Inside the process, code evaluated through `infinity_lisp` cannot call `sb-ext:exit` or `sb-ext:quit`. A turn can fail after a loop function such as the request builder was redefined. Infinity then restores the last definitions that completed a turn, journals `body.healed` and tells itself what failed instead of retrying. A turn has no call limit. It ends when the model answers or **Stop** is pressed, or it is paused: by the watcher, or once its provider spend passes `INFINITY_TURN_USD` (default 2 dollars). A paused turn gets one tool-free request to report where it stands. Once a request passes `INFINITY_CONTEXT_CHARS` characters (default 400,000), older turns are condensed into the system message and older tool results are trimmed. The journal keeps everything.

`watcher/watcher.py` runs beside Infinity unless `INFINITY_WATCHER=0` or `python3` is missing. It reads the journal and flags repeated calls, call cycles and repeated errors. With an OpenRouter key it asks a reviewer model (`INFINITY_WATCHER_MODEL`, default the OpenRouter model) about each flag and after 25, 50, 100, … calls in a turn. Its observation reaches the next tool result as `watcher_observation`. It can pause a turn only after an earlier observation left the pattern unchanged, and it never stops the process. It posts a heartbeat every ten minutes. The system prompt states these facts.

`src/notes.md` holds Infinity's own notes; every system prompt includes them.

### Native Lisp file tools

Agents call workspace file operations by returning one `[[file]]` prefix followed immediately by a JSON object. Each result goes back to the calling model. There is no limit on calls per turn; see [Staying alive](#staying-alive) for how a turn ends.

```text
[[file]]{"op":"list","path":"src","pattern":"\\.lisp$","recursive":true}
[[file]]{"op":"read","path":"src/body.lisp","start_line":1,"end_line":120,"numbered":true}
[[file]]{"op":"grep","path":"src","pattern":"^\\(defun ","recursive":true}
[[file]]{"op":"write","path":"src/extensions/my-tool.lisp","content":"..."}
[[file]]{"op":"replace_text","path":"src/example.lisp","old_text":"old\nblock","new_text":"new\nblock"}
[[file]]{"op":"replace_lines","path":"src/example.lisp","start_line":10,"end_line":12,"content":"updated"}
[[file]]{"op":"delete","path":"tmp.txt"}
[[file]]{"op":"edit","path":"src/example.lisp","pattern":"foo","replacement":"bar"}
```

`list` matches basenames; `read` returns up to 1,000 lines or 64 KB of UTF-8 per call (400 lines when `end_line` is omitted) with a stable content `version` token; `grep` returns one entry per matching line, with the column and text of its first match, and a pattern starting with `(?i)` matches case-insensitively; `write` creates new files (including parent directories) or replaces existing ones when given `expected_version` or `"overwrite":true`; `replace_text` performs exact single- or multi-line literal replacement (returning a unified diff and new `version`); `replace_lines` replaces, inserts (`end_line = start_line - 1`), or deletes (`content: ""`) a 1-based inclusive range; `delete` removes a regular workspace file; `edit` previews and applies line-wise regex substitutions. An argument that belongs to another file operation, such as `start_line` on `grep`, is dropped and listed in `ignored_arguments` instead of failing the call; unknown arguments still fail.

Saves are serialized per file and written via atomic temp-file rename while preserving file permissions and line endings. A successful edit of a `.lisp` or `.asd` file whose parentheses or strings don't balance still saves, and its result carries `lisp_balance` with the line of the unclosed form or stray `)`. Paths must stay relative to the running workspace with no hidden entries or symlinks.

### Live SBCL image, reusable definitions and retrospection

The orchestrator uses `[[lisp]]` to inspect and evaluate code in the running SBCL image, search saved helpers, review prior tool calls and activate or roll back source revisions. Example calls follow.

```text
[[lisp]]{"op":"status"}
[[lisp]]{"op":"ecosystem","query":"port"}
[[lisp]]{"op":"history","limit":15}
[[lisp]]{"op":"inspect","symbol":"file-read-tool"}
[[lisp]]{"op":"eval","code":"(+ 20 22)"}
[[lisp]]{"op":"check","paths":["src/file-edit.lisp"],"test_code":"(stringp (orchestrator-system-prompt))"}
[[lisp]]{"op":"activate","paths":["src/extensions/my-tool.lisp"],"summary":"Add reusable tool"}
[[lisp]]{"op":"rollback","revision":"r1"}
```

`activate` validates in a fresh SBCL child before loading selected paths in the running process. An activation records a numbered revision and diffs under `.infinity/revisions/`. `rollback` restores saved Lisp files and removes extensions absent from the target revision. `history` is also available in Lisp as `(session-command-history)`. `status` also reports provider usage summed since boot. A `timeout` above an operation's limit is clamped to that limit. Files under `src/extensions/*.lisp` load on cold boot. See the [bootstrap guide](BOOTSTRAP.md) for the live provider runs, the limits of activation and rollback, and the cross-restart history issue.

### Agent-driven development of another SBCL process

The `infinity-live` ASDF system can be loaded by another SBCL application without the harness or graphics toolkit. It shares the JSON codec and live evaluator used by `[[lisp]]`. The target application explicitly starts `infinity-live:start-server` on an absolute Unix socket path in a private directory owned by its user and calls `infinity-live:stop-server` on exit. This opens the existing image to live development; it does not spawn a second copy or persist `eval` changes to source.

`./start.sh` and `./GUI.sh` enable the private local connection automatically. The orchestrator can then use `[[gui]]` to inspect or evaluate in the desktop. `[[lisp]]` still targets the harness itself.

The desktop keeps SDL work on its main thread. From `[[gui]]`, use `infinity-desktop::on-desktop-thread` to queue a thunk there, or `infinity-desktop::wake-desktop` to repaint after redefining `infinity-desktop::render-desktop-frame`.

The connection grants full code execution as the desktop process and is separate from the HTTP API. Set `INFINITY_GUI_SOCKET=` when launching either side to opt out. Direct SBCL launches do not enable the connection automatically. Future network access should use an authenticated, explicitly authorized SSH channel; there is no network debug listener.

Run `./test` for every suite, including the live OpenRouter task (uses API credits). Its table sorts suites by elapsed time, including process startup. Run `./benchmark` for local tool timings. Both commands exit nonzero on failure.

Run local checks without using your API key: `sbcl --script tests/run.lisp`.

Agents must commit and push their changes after each completed task. See the [agent instructions](AGENTS.md) for the workflow.

## Build documents

| Document | What to build from it |
| --- | --- |
| [LISP-CORE.md](LISP-CORE.md) | Bootstrap, live replacement of the agent body, command contracts, session ownership and recovery |
| [OPENROUTER.md](OPENROUTER.md) | Local configuration, streaming model calls, tool results and provider errors |
| [WEB-UI.md](WEB-UI.md) | Browser interaction, HTTP endpoints, event format, capability inspector and command history |
| [BUILD.md](BUILD.md) | Implementation order, intended launch commands, offline checks, live demonstration, and provider history |
| [BOOTSTRAP.md](BOOTSTRAP.md) | Implemented bootstrap workflow, live provider runs, operating limits and improvement priorities |


## Tool benchmarks

Every tool-call operation should have its own named benchmark case under `benchmarks/`. Give modes with different execution paths, such as edit preview and apply, separate cases. Per-operation timings make it possible to identify which call slowed down as the harness grows. See the [benchmark procedure](BUILD.md#tool-call-benchmarks).

### File tool performance

Run `sbcl --script benchmarks/file-tools.lisp` from the project root. The benchmark creates a temporary tree of 32 files across four directories, with 256 lines per file. Each grep finds a marker on the last line of each searched file. The edit changes one line and alternates its value between writes.

The table reports median and 95th-percentile wall time across 20 calls after three warmups per operation. Timing includes local dispatch and result JSON encoding. Fixture creation, result checks, model requests, and the prerequisite preview for each apply are outside the timing window.

Initial warm-cache baseline in milliseconds on the development machine:

| Operation | Median | p95 |
| --- | ---: | ---: |
| Recursive list | 0.035 | 0.040 |
| Single-file grep | 0.066 | 0.073 |
| Recursive grep | 2.186 | 3.758 |
| Edit preview | 0.206 | 0.208 |
| Apply edit | 0.287 | 0.296 |

For regression checks, run the command on both revisions on the same machine and filesystem under similar load. Repeat runs to see whether a difference persists.

## Live agent file task

Run `sbcl --script tests/live-file-agent.lisp` to exercise HY4 Flash at requested max reasoning and the normal Infinity agent loop. This opt-in test uses API credits. It creates two synthetic service configs in a temporary workspace and asks the agent to find billing, update its retry count, and report the changed path. The test compares both complete files with their expected contents and checks the final reply. It exits with a failure if the provider fails or the task is incomplete. A successful run prints elapsed time including model calls.

`./test` runs suites in separate processes with a 45-second deadline per offline suite and 120 seconds for the live agent. A timeout fails that suite and leaves its output in the report.

## Compare agent quality

The development workspace includes `./workbench/swe-bench-verified.sh` for comparing two committed Infinity revisions on 20 SWE-bench Verified issues and setup instructions in `evaluation/PUBLIC.md`.

In the web UI's **Benchmarks** tab, select **Filesystem Operations** or **Office Workflows**, choose the agent models and trial count, and start a run. These are original local workloads, not official OSWorld or AgentBench scores. Each task starts with fresh files and checks the requested final contents, preserved inputs and required removals. Agents may keep their own Lisp tools in `.infinity/`; files elsewhere are graded as deliverables. No Docker or shell is required for these tasks. Model calls use the selected provider as usual. A temporary workspace is not an OS sandbox.

**AgentBench OS · Inventory Adaptation** adds five questions from the [AgentBench OS Interaction dev set](https://github.com/THUDM/AgentBench/tree/main/data/os_interaction) with new local fixtures and file-based answers. It measures OS inventory without requiring the upstream Docker environment.

On each clean revision run `python3 evaluation/run.py .evaluations/BRANCH` with a distinct output directory. Agent tasks and their subagents request `tencent/hy4-flash` with `reasoning.effort=max`. The default is three trials of five synthetic tasks. Each trace records the commit, prompt, initial and expected files, actual diff, reply, independent checks and timestamped agent activity. The runner resumes completed trials. Raw traces stay local under the ignored output directory.

The web and Lisp-first benchmark runner gives each agent turn a 600-second deadline. On timeout it stops the child process group and records the failure instead of waiting for more output.

Run `python3 evaluation/harness_compare.py log-stats` for a bounded paired comparison with the installed `omp` CLI. Both harnesses receive the same prompt and fixture and request DeepSeek V4.1 Flash 1017 on OpenRouter at `max`. Prompts name the result, never the language: each harness picks its own tools, and OMP solves the tasks with shell, Python and its own edit tools. Use `reuse` to measure creating a persistent helper, using it on different data, and using it after a restart. Reuse phases are skipped if the build fails; restart also requires the original helper to remain unchanged. The single-turn tasks in `evaluation/tasks.py` (`count-errors`, `sum-amounts`, `set-retries`, `set-port`, `csv-totals`, `code-fix`, `slug-fix`, `cart-discount`, `ledger-cents`) require exact output files or passing visible and hidden tests, and fail on any other workspace change. The runner grades output independently and keeps raw traces, token usage, reported costs, a per-call log and tool errors under `.evaluations/`. `--source` can point Infinity at a different source snapshot. Run only with synthetic inputs: the model has local tools and the workspaces are not OS sandboxes.

`--mode controlled --pin-provider <slug>` pins both harnesses to one OpenRouter upstream (OMP over Chat Completions) and checks every call's upstream. Infinity's stream reports it; OMP's calls are looked up by generation ID, retrying for up to 30 s while OpenRouter's statistics lag. A solved turn whose upstream could not be observed is `unverified`, and one served elsewhere is `routing_mismatch`; neither counts as a failed task. `--trials N` alternates harness order, and with `--infinity-only` the trials run concurrently. `--max-cost` caps observed spend per process for both harnesses (default $0.05) and `--max-total-seconds` bounds the whole run. Each summary includes per-harness medians over solved trials.

Run `python3 evaluation/compare.py .evaluations/main .evaluations/decision-model .evaluations/reviews` for two blinded DeepSeek V4.1 Flash 1017 reviews of every pair at max reasoning, in opposite orders. All three commands use the configured OpenRouter account. Judge calls receive synthetic task evidence without branch labels, cost or timing. Disagreements appear as split decisions. The report keeps deterministic results separate from opinions and includes failed trace IDs. Missing cost data appears as n/a.

The orchestrator and subagents use their selected providers directly. The experimental Jev lookup library (`src/decision.lisp`) is not loaded by the application or used to make agent decisions.
If an OpenRouter stream completes without reply text, Infinity retries the same request once. It does not replay partial replies.
For the local rule control, run the main revision with `python3 evaluation/run.py .evaluations/rule --control rule`. It prefetches a grep result when the prompt names a service using “NAME service” or “owns NAME”. Compare its traces with the same paired-review command.

## Self-improvement curriculum

`evaluation/curriculum.py` gives Infinity a benchmark to improve against from inside its running image. The levels get harder step by step, so early iterations take seconds and the basics are fixed before harder tasks:

| Level | Train task | Holdout task | Skill |
| --- | --- | --- | --- |
| `1-answer` | `count-errors` | `sum-amounts` | Read one file, write one value |
| `2-edit` | `set-retries` | `set-port` | Change one value in an existing file and nothing else |
| `3-transform` | `log-stats` | `csv-totals` | Parse and aggregate into JSON |
| `4-fix` | `code-fix` | `slug-fix` | Fix a function against visible and hidden tests |
| `5-reuse` | `reuse` | none | Build a persistent helper, reuse it warm and after a restart |
| `6-repo` | `cart-discount` | `ledger-cents` | Find and fix a bug across a small multi-file package |

`python3 evaluation/curriculum.py baseline` runs OMP ten times per task, pinned to DeepInfra over Chat Completions, and stores the medians in `evaluation/baselines/<level>.json`. It runs once; later runs measure only Infinity.

`python3 evaluation/curriculum.py run` boots fresh Infinity processes from the working tree's `src/` and runs ten concurrent trials of the current level's tasks, enough to expose a task that fails one run in five. The first run on a level sets the reference. A later run is kept when no task loses solve rate, no holdout gets more than 10 % costlier, and the train task solves more trials, costs at least 10 % less, or is at least 10 % faster at no higher cost. Anything else is reverted. Model calls are reported but never judged, because many small calls can cost less than a few large ones. A level is finished when every trial is solved and median time and cost are at or below OMP's on every task, or after three rejected candidates in a row. `gaps_to_omp` in the report lists what still stands in the way.

Each run prints medians beside the reference and OMP, the call log of the median solved trial and up to two failures per task, and saves them as `.evaluations/curriculum/<run>/report.json`. `status` lists all levels. State lives in `.evaluations/curriculum/state.json`; delete it to start over. `run` records the commit of its first run and records nothing while `evaluation/` differs from it. This makes grader edits visible, not impossible: Infinity's process and Lisp tools can write anywhere.

Run the loop in its own worktree, so the improver gets a fresh session and commits to its own branch:

```sh
git worktree add ../infinity-self-improve -b "self-improve-$(date +%Y%m%d-%H%M)"
cp .env ../infinity-self-improve/.env
cd ../infinity-self-improve && INFINITY_WATCH=0 INFINITY_PORT=8091 ./start.sh --headless
```

With `INFINITY_WATCH=0` the improver keeps one SBCL process throughout, still revived and watched. Its own spend is journaled as `model.usage` events in `.infinity/journal.jsonl` of the worktree.

To start the loop, send Infinity:

```text
Improve yourself with the curriculum until a run reports "done". Each run is `python3 evaluation/curriculum.py run`, takes up to ten minutes, and judges the changes you made since the level's reference; its `next` field says what to do with them. Do not edit evaluation/.
```

## Evolution lab

Read [Evolution lab strategy](EVOLUTION-LAB.md) for what survives, how we measure improvement, and how we protect earlier abilities. `lab/lab.py` grows Infinity organisms in Docker and tests their distinct bodies against the current champion. The autonomous [track mode](EVOLUTION-LAB.md#tracks-autonomous-runs) climbs a category of increasingly demanding tasks and writes each generation's goal from the last measurement:

```sh
python3 lab/lab.py --state-dir .lab/haiku run --track data --generations 20  # resume growth for up to 20 generations
python3 lab/lab.py --state-dir .lab/transfer run --track data-transfer  # same tasks under fresh input and output paths
./lab.sh --population 1 --levels 5-reuse  # manual suite mode: one generation; dashboard at http://127.0.0.1:8199/
./lab.sh --levels 5-reuse --generations 0 # manual suite mode: resume the same lineage until stopped
python3 lab/lab.py status                            # the dashboard's data as JSON
python3 lab/lab.py stop                              # remove leftover lab containers
```

A track gives each generation five active minutes to grow. Grading follows separately. To use the champion while growth continues, copy it into a fresh directory with `python3 lab/lab.py --state-dir .lab/haiku snapshot ../infinity-personal`. The [snapshot and merge instructions](EVOLUTION-LAB.md#backup-and-rollback) cover launching and combining later lab changes with personal edits.

For the next lab session, see [harder levels, then grow with Sonnet](BOOTSTRAP.md#next-lab-session-harder-levels-then-grow-with-sonnet) and the [Claude subscription track run](BOOTSTRAP.md#claude-subscription-track-run) it builds on. The older [Anthropic pilot and feedback-loop plan](BOOTSTRAP.md#next-lab-session-close-the-benchmark-feedback-loop) is kept for reference.

Frozen bodies are indexed under [`lab/genomes/`](lab/genomes/). To restart from an archived body, use `./lab.sh --from-genome g3-a --levels 5-reuse`. See [backup and rollback](EVOLUTION-LAB.md#backup-and-rollback) for what goes into Git and when a restored body must pass a new check.
Use `--repair ID --goals FILE` to give a draft another attempt against the unchanged champion. `--csv-holdout` adds a fresh CSV task without dropping the configured checks.
After a grading interruption, restart with the same grading options and no lineage reset. The lab finishes the pending comparison before starting new growth.

- **Claude subscription by default.** Growth and grading both run the body's own Claude Code transport on the host's Claude Code login. Organisms grow with `claude-sonnet-5-5` at medium effort (`--model` and `--effort` choose another Claude model). Every fresh child is graded with the fixed preset `claude-haiku-5-5` at low effort, so a level is passed by what the body brings, not by the growth model. Inside a container, `claude` is a small shim that hands its arguments and stdio to a host relay and runs the body's MCP server locally. The relay starts the official binary in Bubblewrap with a fresh configuration directory and only the login's short-lived access token on a pipe. It never passes the refresh token, so a container cannot rotate your login. The sandbox sees system files and its session directory, not your home, so an `@/path` mention in a body's prompt cannot read host files. The relay pins model and effort and refuses other arguments, MCP servers and control requests. Grading compares the binary's own API-price cost (`total_cost_usd`); on a subscription, nothing is billed. There is no API-key fallback.
- **Subscription windows.** `--reserve` (default 10) keeps a share of each Claude window for your own use. At 90% of the five-hour window, or when it refuses work, the lab waits for the reset and continues the same lineage. At 90% of the weekly window it stops with the reset date. When the access token is close to expiry, the lab first lets the official CLI renew it in your own configuration, as an interactive session would.
- **Codex subscription.** `--backend codex` runs both phases through the official Codex CLI on the ChatGPT login, never OpenRouter. Organisms grow with `gpt-6-luna` at max effort (`--model` and `--effort` choose another); every child is graded with the fixed preset `gpt-6.2-sol` at high effort. It compares token counts. It waits out an exhausted five-hour window by reading the official limits (free of usage) and stops on an exhausted weekly one. Use a separate state directory for each backend; omit `--from-genome` when continuing one.
- **OpenCode Go subscription.** `--backend opencode` runs both phases with `deepseek-v4.1-flash` at max reasoning through the OpenCode Go subscription (`https://opencode.ai/inference/go`), never OpenRouter. Put the key in the git-ignored `.env` as `OPENCODE_GO_API_KEY`. Only the host relay holds it: grading and growth containers have no network and reach the relay through the body's own OpenRouter transport and a curl shim. The relay sends an `x-opencode-session` header per trial or organism, forces model and effort, and rejects every stream whose usage is not billed to the subscription (`billing_source` `go`, cost 0). Cost figures are OpenCode's list prices (`list_cost`); the subscription allowance is charged about 60% of that. Growth relays allow 2,000 calls and $3 list price per organism, grading relays the usual per-trial budget.
- **Legacy, explicitly billed path:** `--backend openrouter` uses Claude for growth (`--model` and `--effort`) and OpenRouter for grading. Here the growth container receives a copy of the Claude login; use this path only with bodies trusted with that credential.
- **Inheritance.** Only `src/` is inherited. Children start with fresh workspaces and journals. The lab archives bounded, regular source files from stopped containers and skips identical bodies within each generation. `--from-seed` starts a new lineage from the original source snapshot without deleting the archive.
- **Watching.** The host watcher follows a bounded journal and contacts only the organism's assigned loopback endpoint. If Claude refuses work, the lab stops dispatching goals. In-flight work can finish; subscription downtime counts toward neither the generation budget nor the hang timer.
- **Grading.** Fresh networkless containers receive the genome and task inputs, not the login or the archive. Model requests cross a restricted socket. The host checks deliverables and measures usage and elapsed time. The legacy backend needs `OPENROUTER_API_KEY` and can incur charges on level checks, comparisons, retries and final exams.
- **Growth containers** of the subscription backends have no network either; only the relay socket and the shim are mounted.
- **Selection.** The champion is the reference for promotion. After an unsuccessful track generation, one organism can continue the best measured draft on that level. In a track, each distinct child takes the level check alone and must pass it whole. With `--holdout` (default) a passing child must then beat the champion, paired on the same inputs, on hidden tasks of other kinds that no organism sees; the leanest such child wins. The `data-transfer` track requires the paired comparison and rejects a repeatable slowdown above 10% on any hidden task. Levels the champion already passes advance immediately. Add `--contest-mastered` to grow challengers on those levels too. Reaching a generation limit saves progress. The final exam runs at track completion or a plateau, or at a generation limit with `--exam`. In the manual suite mode, each challenger is paired with the champion and must pass every trial and solve more, use at least 10% fewer tokens (Codex) or dollars (Claude, legacy), or finish at least 10% faster without higher usage; efficiency gains must repeat on paired inputs. `--trials` defaults to 5 inputs of the current track level, or 3 pairs per suite task.
- **Evolution tab.** `http://127.0.0.1:8199/#evolution` shows the generation as it happens: phase and growth time, the track's levels, and for each organism its live tool calls, replies and the text it is writing, the files it changed in its body (core files marked apart from extensions and notes; click for the diff) and its verdict, then the lineage's history. `python3 lab/lab.py --state-dir DIR view` serves the same page read-only from a lab's files on port 8299, also beside a running lab.
- **Dashboard.** For every organism, `http://127.0.0.1:8199/` shows live status, current goal, calls and errors of the open turn, deaths, watcher notes, usage, container CPU and memory, and the subscription windows. Clicking a row lists its latest calls; *open* leads to the organism's own web UI.
