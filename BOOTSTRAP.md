# Bootstrapping Infinity from inside Infinity

Infinity can prototype Common Lisp in its running SBCL image, preserve useful code as ordinary source files, activate the change in the same process, and reuse it on a later turn. Chat shows the actions that led to the change. Growth shows the library the agent has built, including private helpers. This workflow was demonstrated with real providers in the development workspace. [Fresh checkout status](#fresh-checkout-status) explains which parts still depend on local files.

## What shipped

| Change | Behavior |
| --- | --- |
| `ea6cecf` · Live Lisp and tool observability | Added the command registry and `defcommand`, file primitives, direct process execution, live Lisp evaluation, validation, activation and rollback. Chat gained command and revision cards and a Stop button. Tools became a live view of the registry. |
| `5b5d401` · Growing Lisp library | Added a persistent definition and usage ledger, searchable Lisp inventory, Growth view and a reuse-first system prompt. Ordinary Lisp definitions appear alongside custom commands. |
| `dee25bd` · Native Lisp first | The orchestrator prefers existing Lisp helpers and SBCL/Linux interfaces. The process tool returns `lisp_first_hint` for recognized shells, inline scripts and replaceable utilities. |
| `478397c` · Retrospection | Added `[[lisp]]` history and the Lisp function `session-command-history` to inspect the work of the current and earlier turns. |
| `e188b44` · Bootstrap fixes | Raised the tool-call cap from 12 to 48 per response loop, ordered live source loads and restores, added rollback cleanup for common bindings in removed extensions, made HTTP request dispatch reloadable, reset rejected streamed drafts, and improved Growth parsing and reference tracking. |

The last fix also changed the Claude warm worker in the development workspace. Foreground calls can reuse a worker when the model, reasoning, system prompt and transcript prefix match, while still registering it with Stop. Delegated calls get their own child. The volatile Growth usage counter was removed from the system prompt in `e188b44`. The Claude transport change and its tests live in the local files listed under [Fresh checkout status](#fresh-checkout-status).

## Working inside the running image

1. Give Infinity a user goal. Its system prompt tells it to search its library, compose existing functions and try missing functionality directly in Common Lisp. Use `defun` for a reusable helper and `defcommand` when a model-facing operation would serve later tasks.
2. Prototype with `[[lisp]]` `eval` and check its output. `inspect` looks up symbols, commands and documentation. `ecosystem` searches the library, including entries omitted from the compact prompt index. `eval` returns printed values, output and diagnostics with a timeout and cancellation support. It runs in the same SBCL process through the existing dispatcher.
3. Save useful code under `src/extensions/*.lisp`. The file tool provides `list`, `grep`, bounded UTF-8 `read`, `write`, literal `replace_text`, one-based `replace_lines`, `delete` and regex preview/apply `edit`. Use the `version` from a read as `expected_version` when editing a file that may have changed. `[[process]]` runs project toolchains such as test runners directly with an argument vector, time and output limits, and cancellation.
4. Use `check` for a fresh SBCL process with compile checks and optional `test_code`. `activate` runs that validation, then loads the selected files in the running image. Confirm the new revision and the same SBCL PID in Chat or via `status`. Core files follow the order in [src/load.lisp](src/load.lisp). Extensions use filename order on cold boot.
5. Ask a follow-up that needs the same capability. Check the call and result in Chat and the definition in Growth. Repeat after a cold boot in a disposable copy to verify the saved source loads. A named helper can be reused through `eval` and will appear in Growth. Registered commands also appear in Tools.

For a blind smoke test, start with “Welche fünf Dateien in diesem Projekt sind am größten, und wie groß sind sie jeweils?” Follow up with “Und welche drei sind es unter `src/`?” The agent chooses the implementation. Check whether it used suitable existing code, whether any reusable addition was tested and saved, and whether the follow-up reused it. Either question can be answered with existing capabilities if they suffice.

## Observing and reviewing a turn

- **Chat** shows expandable command cards with recorded arguments, outcomes, durations and diffs, and revision cards for activation or failure. A rejected narrated tool call can be recorded as `protocol` / `format_error`. `assistant.reset` clears abandoned streamed text. Stop cancels the active work and owned workers where supported. Review any side effects that completed before cancellation.
- **Tools** reads `GET /api/capabilities`. A new `defcommand` updates the registry, dispatcher, applicable model prompts and the catalog without reopening the app.
- **Growth** reads `GET /api/ecosystem` and refreshes on `ecosystem.updated` and revision events. Use Timeline or By module to see names, signatures, source, definition and last-use times, and persisted or live status. The ledger lives in `.infinity/ecosystem.json` and keeps a bounded activity feed. Usage for ordinary definitions is inferred from successful eval forms, once per definition per eval. It includes separate define-then-reference forms in the same eval. Internal runtime calls can be missed, indirection through a quoted symbol can be missed, and a reference can count without executing. Custom command use is observed at dispatch.
- **Agent retrospection** is visible in the orchestrator prompt. `[[lisp]]{"op":"history","limit":4}` returns the last four recorded calls in scope, excluding that invocation. Filter with `turn_id`, `command` or `status`, or inspect one with `call_id`. Inside Lisp, `(session-command-history :limit 4)` uses the active session with a journal fallback. Arguments, results, prompts and diffs have size limits. For investigation across a restart, use the raw journal as described below.

The browser and other local clients share the same queue. Send a JSON `POST /api/prompts` with `text` and optional `provider`, `model`, `reasoning`, `subagent_provider`, `subagent_model` and `subagent_reasoning`. A 202 response includes `turn_id` and `cursor`. Observe the turn with `GET /api/events?after=<cursor>` or `GET /api/session`. Use `POST /api/tasks/stop` to request cancellation. A provider test consumes that provider's usual access or credits and writes into the selected Infinity session.

## Live provider runs

These observations come from the development workspace's local journal and revision manifests. The prompts specified only the user goal. `high` is the recorded reasoning setting in each run.

| Provider and turn | User goal | Observed behavior |
| --- | --- | --- |
| Claude `opus` · `u451` | Report local ports in a small range | Searched Growth, prototyped Linux socket-table helpers with Lisp, saved `net-ports.lisp` and activated `r1 → r2` in the same SBCL process. Returned the local Infinity listener. `sonnet` was selected for delegation, and the observed turn ran in the foreground. |
| Claude `opus` · `u689` | Repeat for a narrower range | Called the previously saved `open-local-ports` in one eval, with no source edit. |
| Codex `gpt-6.2-sol` · `u733` | Identify the local listener's process and resident memory | Reused `proc-net-sockets` and read local process data from Lisp in one eval. The added logic stayed inline for this turn. |
| Antigravity `gemini-4-neon` · `u810` | Report RAM, CPU and load averages | Read Linux system data through Lisp, reused the earlier module's whitespace helper, saved `sysinfo.lisp`, activated `r2 → r3` in the same process, then invoked `system-summary`. |

Both saved modules matched the byte copies from their activation revisions. A fresh SBCL process in the development workspace loaded both modules. No shell or process-tool call appears in the four traces. These runs demonstrate provider transport and cross-model code reuse on these tasks. The Claude runs preceded the warm-worker fix. Its reuse and cancellation paths have local tests with a stub CLI.

The socket helper reports TCP listeners and matching bound UDP sockets visible in the current Linux network namespace. It groups them by port and protocol, so the result gives no bind-address or reachability information. The system helper reads Linux kernel views. Its physical-core estimate falls back to the logical count when topology fields are absent. Both extensions are local test outcomes and may need stronger parsing and fixtures before being shared as general-purpose utilities.

## Fresh checkout status

A clean archive of `e188b44` fails while loading `src/cli-rpc.lisp`. The tracked loader references local files that Git has yet to receive. A fresh checkout needs the four transport sources below and `src/git-tools.lisp` to load, even when using OpenRouter. The full test runner also needs its local suite files. The recorded live runs and development test results used a workspace containing them.

- Loader dependencies include `src/cli-rpc.lisp`, `src/cli-codex.lisp`, `src/cli-agy.lisp`, `src/cli-claude.lisp` and `src/git-tools.lisp`.
- Local verification uses `tests/cli-transports.lisp`, `tests/git-tools.lisp`, `benchmarks/git-tools.lisp`, `evaluation/bench_runner.py` and `evaluation/editor-probe.py`. The test suite exercises the Python benchmark runner through the web API. The scripted Lisp half of the editor probe is tracked at [evaluation/editor-probe.lisp](evaluation/editor-probe.lisp).
- Local integration notes and scripts include `CLI-TRANSPORTS.md`, `evaluation/PUBLIC.md` and `workbench/swe-bench-verified.sh`.
- The local generated library includes `src/extensions/net-ports.lisp` and `src/extensions/sysinfo.lisp`. Live persistence and Git publication are separate steps. The journal, ecosystem ledger and saved revisions under `.infinity/` are local state.

## Operating limits and recovery

- **Cross-restart history.** The journal of the runs above contains repeated IDs `c1` through `c5` across turns after a cold restart in the same session. History and the web projection pair records using `call_id` alone. Replaying a copy of that journal returned the newer `u733` record for `c1` and zero calls for `u451`, which had four. Browser cards can also merge. For audits spanning restarts, use the raw `.infinity/journal.jsonl`, matching `session_id`, `turn_id` and `call_id` in event-ID order. Keep the journal local since it can contain source, prompts and outputs.
- **Activation and disk state.** The child loads the working tree before compiling the requested paths. After a successful selected-path activation, the revision snapshot and Growth sync still read all matching Lisp files from disk. In a disposable copy, a second, unselected extension entered the snapshot and Growth marked it persisted while its function was absent from the live image. An invalid draft can fail the child or the next cold boot. Check the workspace diff before activating and keep unrelated drafts outside the active source tree. Cold boot loads working files and then reads `CURRENT` as the revision label.
- **Partial live failure.** A child validation failure prevents the live load. Live loading still happens file by file into shared Lisp packages, and an error after validation can leave some definitions installed even when the revision pointer did not advance. Rollback rewrites saved files, removes extensions absent in the target and unbinds some of their functions, macros and variables. It can overwrite working edits and cannot reverse dispatched side effects. Preserve your working edits and test recovery in a disposable copy before a core change.
- **Hot reload boundaries.** Existing HTTP requests dispatch through the named `web-handle-request`. Long-lived state, captured callbacks, structure layouts and the active top-level loop may require a restart or an explicit migration. Use `defvar` for state and locks that should survive reevaluation. The `./start.sh` watcher restarts on external changes to `boot.lisp` or top-level Lisp sources after accepted prompts drain. Agent-managed edits have a short suppression window. Extension files are outside the non-recursive watcher. HTML and bundled JavaScript edits refresh the browser.
- **Trust and dependency scope.** In-image Lisp runs with the OS privileges of Infinity, and the validation child shares those privileges. Loopback binding, origin checks, file-tool path restrictions and filtered child environments provide narrower protections. The Lisp-first process hint is advisory. Use trusted workspaces and review generated source and smoke assertions before loading them. In extensions, place shared definitions before compile-time users of their macros or structs until explicit dependencies are supported.

## Verification

Use a disposable copy with the required local files present. The checks below need no live model call.

```sh
sbcl --script tests/run.lisp
python3 evaluation/editor-probe.py
./benchmark
```

The editor probe edits the editor through the agent's own dispatcher, uses the changed editor in the same image, and repeats the assertion after a cold boot. The benchmark command measures local tool calls. The web Benchmarks view offers SWE-bench, Polyglot and other agent-evaluation suites with separate setup and provider requirements.

On 2026-11-28, a disposable copy of the development workspace passed all 559 Lisp checks on SBCL 2.6.9, both editor-probe phases, all five local tool benchmark suites and the inline JavaScript syntax check. See [fresh checkout status](#fresh-checkout-status) for the dependencies of that result.

## Improvement priorities

1. **Make a fresh checkout runnable.** Review and version the required transport and Git files and their suites. Verify a clean archive can load, run the suite and reproduce the editor probe. Curate shared extensions separately from local runtime state.
2. **Make history reliable through restarts.** Persist unique call identity or pair events by session and turn as well as call ID. Use that identity throughout history, snapshot projection and live cards. Add a replay regression with two turns that reuse the same call IDs.
3. **Make activation and recovery use the same source.** Freeze the candidate once, validate and load those exact bytes, and publish a revision only after a successful handover. Load the saved revision or provide an explicit recovery option on cold boot. Test unrelated drafts, partial live failure, renamed or removed definitions, and recovery after interruption before attempting more concurrent self-edits.
4. **Improve library composition and measurement.** Add explicit extension dependencies and a shared namespace for common helpers. Keep static references distinct from actual runtime usage in Growth. Add fixture-based tests for module inputs and optional selected-suite checks before core activation. Evaluate how often models preserve reusable logic with goal-only prompts and follow-ups, including a separate Claude warm-worker run.
5. **Support longer work sessions.** Add context compaction while retaining the full local journal, revision and source inspection in the UI, and a hot-swappable turn boundary before introducing a concurrent harness-maintenance lane. Stress-test cancellation and timed waits under concurrent work. Eval completion already uses a semaphore after mutex ownership errors were observed with timed condition waits on SBCL 2.6.9. The design targets are in [LISP-CORE.md](LISP-CORE.md), [WEB-UI.md](WEB-UI.md) and [BUILD.md](BUILD.md).
