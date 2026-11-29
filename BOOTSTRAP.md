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

1. Give Infinity a user goal. It reuses existing tools and Lisp functions first, and takes the simplest path for one-off work. Save a `defun` or `defcommand` when the user asks for reusable functionality or the work actually recurs.
2. Prototype with native `infinity_lisp_eval` (`code` is required; no `op` field), or `[[lisp]]` with `op="eval"` when native tools are unavailable. `inspect` looks up definitions; `ecosystem` searches the library. Evaluation stays in the running image and supports timeouts and cancellation.
3. Save useful code under `src/extensions/*.lisp`. The file tool provides `list`, `grep`, bounded UTF-8 `read`, `write`, literal `replace_text`, one-based `replace_lines`, `delete` and regex preview/apply `edit`. Use the `version` from a read as `expected_version` when editing a file that may have changed. `[[process]]` runs project toolchains such as test runners directly with an argument vector, time and output limits, and cancellation.
   Use `infinity-split-whitespace` for whitespace-delimited text and the built-in `jobj`, `json-encode` and `json-decode` for JSON. Encode a hash table directly; use `json-encode` rather than `jobj` to quote an individual string. ASDF/UIOP is not loaded by default. The `INFINITY-JSON` package is locked against accidental redefinitions from `CL-USER`; edit `src/json.lisp` to change the codec itself.
4. Use `check` for a fresh SBCL process with compile checks and optional `test_code`. `activate` runs that validation, then loads the selected files in the running image. Confirm the new revision and the same SBCL PID in Chat or via `status`. Core files follow the order in [src/load.lisp](src/load.lisp). Extensions use filename order on cold boot.
5. Ask a follow-up that needs the same capability. Check the call and result in Chat and the definition in Growth. Repeat after a cold boot in a disposable copy to verify the saved source loads. A named helper can be reused through `eval` and will appear in Growth. Registered commands also appear in Tools.

Native `infinity_file_write` requires `path` and `content` without an `op` field. `infinity_file` handles reads and edits; the text fallback still uses `[[file]]` with `op="write"`. Brief tool results with `details_in_history` carry a `call_id` you can use with `infinity_lisp` history for the saved diff or backtrace.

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

A clean `git archive HEAD` now includes the full loader, CLI transports (`src/cli-rpc.lisp`, `src/cli-codex.lisp`, `src/cli-agy.lisp`, `src/cli-claude.lisp`), Git tools (`src/git-tools.lisp`), benchmark runner (`evaluation/bench_runner.py`, `evaluation/editor-probe.py`), and all offline test and benchmark suites. Local agent-generated extensions under `src/extensions/` (such as `net-ports.lisp` and `sysinfo.lisp`) and runtime state under `.infinity/` remain local and untracked until explicitly curated.

## Operating limits and recovery

- **Cross-restart history.** New tool-call IDs are now seeded from the replayed session journal so they stay monotonically unique across cold restarts. History (`session-command-history`), web snapshot projection (`web-visible-events`), and live browser cards (`web/index.html`) pair `command.started` and `command.finished` by `(session_id, turn_id, task_id, call_id)` so older journals with repeated `call_id`s across turns also replay without losing calls or merging cards. Mid-turn `activate` updates the `revision` field on subsequent streamed `assistant.delta` events.
- **Activation and disk state.** `check` and `activate` validate a candidate in a fresh SBCL script process with isolated state. Validation drives a scripted foreground turn through tool dispatch and checks the tool result, reply, and journal. Activation verifies that the selected working files still match the candidate, then loads the frozen bytes into the running image. Cold boot loads frozen extensions from `CURRENT` and records working-tree core changes in a new revision when necessary.
- **Live failure and recovery.** Activation publishes `CURRENT` after the live handover. A failed live load restores captured function and variable bindings and the command registry. Removing an extension definition reinstates any definition with the same name that survives in the load order. Rollback uses differences between saved revisions to determine what to reload and copies any working drafts it replaces to a unique directory under `.infinity/drafts/`. The result lists each backup. If a working-tree core edit breaks startup, `sbcl --script boot.lisp --revision <rev>` runs the saved revision and preserves the working files and `CURRENT`. Live recovery covers ordinary bindings. Object mutations and OS side effects require their own recovery.
- **Hot reload boundaries.** Existing HTTP requests dispatch through the named `web-handle-request`. Long-lived state, captured callbacks, structure layouts and the active top-level loop may require a restart or an explicit migration. Use `defvar` for state and locks that should survive reevaluation. The `./start.sh` watcher restarts on external changes to `boot.lisp` or top-level Lisp sources after accepted prompts drain. Agent-managed edits have a short suppression window. Extension files are outside the non-recursive watcher. HTML and bundled JavaScript edits refresh the browser.
- **Trust and dependency scope.** In-image Lisp runs with the OS privileges of Infinity, and the validation child shares those privileges. Loopback binding, origin checks, file-tool path restrictions and filtered child environments provide narrower protections. The Lisp-first process hint is advisory. Use trusted workspaces and review generated source and smoke assertions before loading them. Extensions declare load-order dependencies on other files in `src/extensions/` with `(infinity-depends-on "other-ext")`, which `check`, `activate`, live handover, and cold boot sort topologically while rejecting missing dependencies and cycles.

## Verification

Run from a clean `git archive HEAD` or disposable copy (no live model call required):

```sh
sbcl --script tests/run.lisp
python3 evaluation/editor-probe.py
./benchmark
```

The editor probe edits the editor through the agent's own dispatcher, uses the changed editor in the same image, and repeats the assertion after a cold boot. The benchmark command measures local tool calls. The web Benchmarks view offers SWE-bench, Polyglot and other agent-evaluation suites with separate setup and provider requirements.

## Improvement priorities

1. ~~**Make a fresh checkout runnable.**~~ Resolved: required transport, Git, benchmark, and evaluation files are versioned and verified from a clean `git archive HEAD`, while local runtime extensions stay untracked.
2. ~~**Make history reliable through restarts.**~~ Resolved: `call_id` allocation is seeded from the session journal across restarts, and history, web projection, and browser cards key by `(session_id, turn_id, task_id, call_id)` with replay regressions.
3. ~~**Make activation and recovery use the same source.**~~ Resolved: candidates are frozen once, validated in an isolated stage dir, loaded live with partial-failure cleanup and removed-definition unbinding, published only after handover, and recoverable via `boot.lisp --revision <rev>`.
4. **Improve library composition and measurement.** Explicit extension dependencies (`infinity-depends-on`) with topological loading and cycle/missing-dep checks are implemented. Remaining: add a shared namespace for common helpers, keep static references distinct from actual runtime usage in Growth, add fixture-based tests for module inputs and optional selected-suite checks before core activation, and evaluate goal-only reuse across providers including a separate Claude warm-worker run.
5. **Support longer work sessions.** Add context compaction while retaining the full local journal, revision and source inspection in the UI, and a hot-swappable turn boundary before introducing a concurrent harness-maintenance lane. Stress-test cancellation and timed waits under concurrent work. Eval completion already uses a semaphore after mutex ownership errors were observed with timed condition waits on SBCL 2.6.9. The design targets are in [LISP-CORE.md](LISP-CORE.md), [WEB-UI.md](WEB-UI.md) and [BUILD.md](BUILD.md).
