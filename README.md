# Infinity

Infinity is a local coding agent whose running Common Lisp program can rewrite itself. A builder can ask for a change in the browser, inspect the edits that made it happen, and use the new behavior in the same conversation. The editor, command dispatcher, model-request builder, and agent loop are all part of the editable program.

## First milestone

Boot one SBCL process and open its web UI. Give it a task, then ask it to improve its line editor while the task is running. Have it use the improved editor to change the next request it sends to the model. See the exact source changes and the first call under each revision. Refresh the browser, then cold-boot SBCL and verify that the conversation and the working changes survive both.

## Run Infinity

Install SBCL, curl, inotify-tools and util-linux. Put your OpenRouter key in the project-root `.env`:

```dotenv
OPENROUTER_API_KEY=your-key-here
# Optional: OPENROUTER_MODEL=deepseek/deepseek-v4.1-flash-1017
```

Exported variables take precedence. Keep `.env` private; the server reads it and sends the key only to OpenRouter. The default OpenRouter model is [DeepSeek V4.1 Flash 1017](https://openrouter.ai/deepseek/deepseek-v4.1-flash-1017).

```sh
./start.sh
```

The terminal and browser at `http://127.0.0.1:8080/` share one conversation. Enter sends; Shift+Enter inserts a newline in the browser. `INFINITY_PORT` changes the port. Ctrl-D or `./stop.sh` exits; running `./start.sh` again replaces the running instance from this checkout. If an older offline process still owns the port, stop it from its original terminal.

`./start.sh` watches the served HTML and JavaScript and refreshes open pages on save. Editing `boot.lisp` or `src/*.lisp` restarts the backend after accepted prompts finish, without opening another tab. A page with an unsent draft waits until you send or clear it before refreshing. If edited Lisp fails to boot, fix the reported error and run `./start.sh` again.

The pinned **Tools** tab dynamically reflects every capability registered in the live SBCL image (including custom tools created at runtime via `defcommand`) alongside the active revision and SBCL PID. The **Growth** tab tracks the agent's living Lisp ecosystem over time — every reusable function (`defun`), macro, struct, and custom command Infinity has defined in RAM or persisted under `src/extensions/*.lisp`, complete with relative creation/update timestamps, reuse counts, module tree view, and inspectable Lisp source. In the **Chat** tab, every tool call and live revision activation streams inline as an expandable card with arguments, timing, diffs, and results; a **Stop** button cancels an in-flight turn immediately. The arrows above and below the composer jump between your submitted prompts without changing your draft. Scroll up to reveal the separate jump-to-bottom arrow.

Open **Model** or **Reasoning**, then choose **Orchestrator** for the main reply or **Subagents** for delegated work. Delegation adds up to three parallel, self-contained assignments and one synthesis request. Each child sees its assignment and can read, search, edit files, inspect Git, and run processes, but cannot delegate.

The default is to collect all independent findings. Only interchangeable alternatives should race: the first successful response is not proof of correctness. The supervisor observes completions as they arrive, cancels unnecessary local requests, and hands the orchestrator reports in assignment order. The timeline shows whether a child has started, begun responding, finished, failed or been cancelled. These are observed states, not completion estimates. Stopping a local request does not guarantee that the provider stops billing immediately.

Prompts, completed conversation history **and requested tool results** are sent to the active model provider. Run in a trusted workspace: the file tools exclude hidden paths (including `.env`) and symlinks, and child processes strip provider credentials, but visible files may still contain secrets. Do not run against a tree being modified by untrusted processes. The local transcript and saved Lisp revisions are stored in `.infinity/`; old offline transcripts are not sent to providers.

### Native Lisp file tools

Agents call workspace file operations by returning one `[[file]]` prefix followed immediately by a JSON object. Each result goes back to the calling model; up to `*tool-call-limit*` (default 12) calls per response loop.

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

`list` matches basenames; `read` returns a bounded UTF-8 line range with a stable content `version` token; `grep` matches individual lines; `write` creates new files (including parent directories) or replaces existing ones when given `expected_version` or `"overwrite":true`; `replace_text` performs exact single- or multi-line literal replacement (returning a unified diff and new `version`); `replace_lines` replaces, inserts (`end_line = start_line - 1`), or deletes (`content: ""`) a 1-based inclusive range; `delete` removes a regular workspace file; `edit` previews and applies line-wise regex substitutions.

Saves are serialized per file and written via atomic temp-file rename while preserving file permissions and line endings. Paths must stay relative to the running workspace with no hidden entries or symlinks.

### Process execution

Agents can run local programs directly (no shell, explicit argv vector, provider credentials stripped, bounded stdout/stderr, timeout, and cancellation support) via `[[process]]`:

```text
[[process]]{"op":"run","program":"pytest","args":["-q"],"cwd":".","timeout":30}
```

### Live SBCL image bridge & self-mutation

The orchestrator connects directly to its own running SBCL image via `[[lisp]]` to inspect live definitions, evaluate Lisp expressions, prototype tools dynamically with `defcommand`, validate changes in an isolated SBCL child process, activate verified changes live without restarting SBCL, and roll back safely:

```text
[[lisp]]{"op":"status"}
[[lisp]]{"op":"inspect","symbol":"file-read-tool"}
[[lisp]]{"op":"eval","code":"(+ 20 22)"}
[[lisp]]{"op":"check","paths":["src/file-edit.lisp"],"test_code":"(stringp (orchestrator-system-prompt))"}
[[lisp]]{"op":"activate","paths":["src/extensions/my-tool.lisp"],"summary":"Add reusable tool"}
[[lisp]]{"op":"rollback","revision":"r1"}
```

`activate` compiles and smoke-tests candidate files in a fresh SBCL child first; if validation fails, the live image and active revision remain untouched and the compiler diagnostic is returned. On success, Infinity snapshots a numbered revision (`r1`, `r2`, …) with diffs under `.infinity/revisions/`, compiles and loads the changes live inside the same SBCL process (same PID), updates `*body-revision*`, and refreshes the browser **Tools** tab over SSE. Files under `src/extensions/*.lisp` are automatically loaded on cold boots.

### Git tools

Agents can inspect and update the Git repository by returning one `[[git]]` prefix followed immediately by a JSON object. Infinity invokes the `git` binary directly (no shell, no pager, non-interactive, and with provider credentials stripped from the child environment), with bounded output and a timeout.

```text
[[git]]{"op":"status"}
[[git]]{"op":"diff","staged":true}
[[git]]{"op":"log","limit":10}
[[git]]{"op":"commit","message":"Add feature"}
```

Read-only ops: `status`, `diff`, `log`, `show`, `branch`, `blame`, and `stash` (`"action":"list"`). Write ops: `add`, `restore`, `commit`, `checkout`, `stash` (`push`/`pop`/`apply`/`drop`), `fetch`, `pull`, and `push`. Paths must stay relative to the workspace and options cannot be injected via refs or pathspecs.

### Executable discovery

The orchestrator and subagents can list executable files across the system with `[[executables]]`. The tool returns absolute paths for regular files with any execute bit set, including scripts, hidden files, and symlinks to executable files. It starts at `/` by default, skips `/proc` and `/sys` during that scan, and leaves directory symlinks untraversed. You can explicitly select a directory symlink such as `/bin` as the search root.

```text
[[executables]]{"op":"list"}
[[executables]]{"op":"list","substring":"python","limit":20}
[[executables]]{"op":"list","root":"/usr/bin","pattern":"/python[0-9.]*$"}
```

`substring` is literal and `pattern` uses the file tools' regex syntax, including anchors, character classes, and `*`, `+`, and `?`. Both match the full path case-sensitively. When supplied together, both conditions must match.

Each result contains `paths` and `count`. `limit` defaults to 100 and can be set from 1 to 1000. The response size can shorten a page. Pass `next_after` as `after` with the same root and filters to get the next page. A `null` cursor marks the last page. `incomplete: true` indicates access or traversal errors on that page. Search results reflect the filesystem at the time of each call.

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
| [CLI-TRANSPORTS.md](CLI-TRANSPORTS.md) | Next-step plan: official warm no-tool CLI transports (`agy`, `codex`, `claude`) with fresh context and changeable system prompts |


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

### Executable discovery performance

Run `sbcl --script benchmarks/executable-tools.lisp` to measure the first page, a resumed page, and both filters. The benchmark uses a temporary tree of 4,096 files across 32 directories, with 1,024 executables. It reports median and p95 latency after warmup and verifies the paths and continuation cursor on every run.

## Live agent file task

Run `sbcl --script tests/live-file-agent.lisp` to exercise HY4 Flash at requested max reasoning and the normal Infinity agent loop. This opt-in test uses API credits. It creates two synthetic service configs in a temporary workspace and asks the agent to find billing, update its retry count, and report the changed path. The test compares both complete files with their expected contents and checks the final reply. It exits with a failure if the provider fails or the task is incomplete. A successful run prints elapsed time including model calls.

## Compare agent quality

Run `./workbench/swe-bench-verified.sh` to compare two committed Infinity revisions on 20 SWE-bench Verified issues. See the [SWE-bench setup and usage guide](evaluation/PUBLIC.md#run-swe-bench-verified).

In the web UI's **Benchmarks** tab, select **Filesystem Operations** or **Office Workflows**, choose the agent models and trial count, and start a run. These are original local workloads, not official OSWorld or AgentBench scores. Each task starts with fresh files and checks the requested final contents, preserved inputs and required removals. Agents may keep their own Lisp tools in `.infinity/`; files elsewhere are graded as deliverables. No Docker or shell is required for these tasks. Model calls use the selected provider as usual. A temporary workspace is not an OS sandbox.

**AgentBench OS · Inventory Adaptation** adds five questions from the [AgentBench OS Interaction dev set](https://github.com/THUDM/AgentBench/tree/main/data/os_interaction) with new local fixtures and file-based answers. It measures OS inventory without requiring the upstream Docker environment.

On each clean revision run `python3 evaluation/run.py .evaluations/BRANCH` with a distinct output directory. Agent tasks and their subagents request `tencent/hy4-flash` with `reasoning.effort=max`. The default is three trials of five synthetic tasks. Each trace records the commit, prompt, initial and expected files, actual diff, reply, independent checks and timestamped agent activity. The runner resumes completed trials. Raw traces stay local under the ignored output directory.

Run `python3 evaluation/compare.py .evaluations/main .evaluations/decision-model .evaluations/reviews` for two blinded DeepSeek V4.1 Flash 1017 reviews of every pair at max reasoning, in opposite orders. All three commands use the configured OpenRouter account. Judge calls receive synthetic task evidence without branch labels, cost or timing. Disagreements appear as split decisions. The report keeps deterministic results separate from opinions and includes failed trace IDs. Missing cost data appears as n/a.

On the decision-model branch, each foreground prompt with candidate search terms first goes to Jev 1.14. It chooses a read-only recursive grep, filename lookup, or deferral, and selects a literal alphanumeric term from the prompt. The normal agent receives any lookup result and owns subsequent edits. If the Decisions API is unavailable, the agent continues with its usual first request.
For the local rule control, run the main revision with `python3 evaluation/run.py .evaluations/rule --control rule`. It prefetches a grep result when the prompt names a service using “NAME service” or “owns NAME”. Compare its traces with the same paired-review command.
