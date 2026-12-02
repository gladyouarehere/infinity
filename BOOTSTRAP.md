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

A clean `git archive HEAD` now includes the full loader, CLI transports (`src/cli-rpc.lisp`, `src/cli-codex.lisp`, `src/cli-agy.lisp`, `src/cli-claude.lisp`), benchmark runner (`evaluation/bench_runner.py`, `evaluation/editor-probe.py`), and all offline test and benchmark suites. Local agent-generated extensions under `src/extensions/` (such as `net-ports.lisp` and `sysinfo.lisp`) and runtime state under `.infinity/` remain local and untracked until explicitly curated.

## Operating limits and recovery

- **Cross-restart history.** New tool-call IDs are now seeded from the replayed session journal so they stay monotonically unique across cold restarts. History (`session-command-history`), web snapshot projection (`web-visible-events`), and live browser cards (`web/index.html`) pair `command.started` and `command.finished` by `(session_id, turn_id, task_id, call_id)` so older journals with repeated `call_id`s across turns also replay without losing calls or merging cards. Mid-turn `activate` updates the `revision` field on subsequent streamed `assistant.delta` events.
- **Activation and disk state.** `check` and `activate` validate a candidate in a fresh SBCL script process with isolated state. The running validator supplies a scripted foreground turn to the child and checks tool dispatch, the tool result, the reply and the journal. This keeps the current check in force while changes to the validator are themselves being validated. Activation verifies that the selected working files still match the candidate, then loads the frozen bytes into the running image. Cold boot loads frozen extensions from `CURRENT` and records working-tree core changes in a new revision when necessary. See the [Gödel Agent experiment](Research-Paper/Godel-Agent/Analyse.md).
- **Live failure and recovery.** Activation publishes `CURRENT` after the live handover. A failed live load restores captured function and variable bindings and the command registry. Removing an extension definition reinstates any definition with the same name that survives in the load order. Rollback uses differences between saved revisions to determine what to reload and copies any working drafts it replaces to a unique directory under `.infinity/drafts/`. The result lists each backup. If a working-tree core edit breaks startup, `sbcl --script boot.lisp --revision <rev>` runs the saved revision and preserves the working files and `CURRENT`. Live recovery covers ordinary bindings. Object mutations and OS side effects require their own recovery.
- **Hot reload boundaries.** Existing HTTP requests dispatch through the named `web-handle-request`. Long-lived state, captured callbacks, structure layouts and the active top-level loop may require a restart or an explicit migration. Use `defvar` for state and locks that should survive reevaluation. The `./start.sh` watcher restarts on external changes to `boot.lisp` or top-level Lisp sources after accepted prompts drain. Agent-managed edits have a short suppression window. Extension files are outside the non-recursive watcher. HTML and bundled JavaScript edits refresh the browser.
- **Trust and dependency scope.** In-image Lisp runs with the OS privileges of Infinity, and the validation child shares those privileges. Loopback binding, origin checks, file-tool path restrictions and filtered child environments provide narrower protections. Use trusted workspaces and review generated source and smoke assertions before loading them. Extensions declare load-order dependencies on other files in `src/extensions/` with `(infinity-depends-on "other-ext")`, which `check`, `activate`, live handover, and cold boot sort topologically while rejecting missing dependencies and cycles.
- **Death, healing and pauses.** The [Staying alive](README.md#staying-alive) layer is bootstrap. `./start.sh` revives Infinity after any end other than status 0, 75 or a stop request, leaving a death report in `.infinity/death/`. The next boot journals `process.died` and hands the interrupted goal, its call chronicle and the report back as the first prompt. Repeated quick deaths boot the previous revision without that prompt. `sb-ext:exit` and `sb-ext:quit` are blocked inside `infinity_lisp` evaluation. A failed turn after redefined loop functions restores the last definitions that completed a turn (`body.healed`). Turns have no call limit; the spend brake (`INFINITY_TURN_USD`) and the outside watcher (`watcher/watcher.py`, journal plus `POST /api/watcher`) can only pause a turn, never stop the process. Uncatchable ends such as `kill -9` or the kernel's OOM killer are left to the reviver.

## Verification

Run from a clean `git archive HEAD` or disposable copy (no live model call required):

```sh
sbcl --script tests/run.lisp
python3 evaluation/editor-probe.py
./benchmark
```

The editor probe edits the editor through the agent's own dispatcher, uses the changed editor in the same image, and repeats the assertion after a cold boot. The benchmark command measures local tool calls. The web Benchmarks view offers SWE-bench, Polyglot and other agent-evaluation suites with separate setup and provider requirements.

## Harness comparison review (`c88d41a`)

Review of `c88d41a` and its verification runs in `.evaluations/verify-*` (local, untracked). Each workload ran one or two trials, so the numbers below are anecdotes, not measurements. The same harness varied from 6.3 s to 20.1 s on the same `log-stats` task.

Sound changes:

- `session_id` on OpenRouter requests matches OpenRouter's sticky-routing contract and explains the earlier upstream switch between call 1 and call 2. See [OPENROUTER.md](OPENROUTER.md#configuration-and-ownership).
- Moving the ecosystem summary to the end of `orchestrator-system-prompt` keeps the static prefix byte-identical across activations.

Defects, with their status after the follow-up fix:

1. **Correct OMP runs were graded as failed.** In controlled mode `routing_verified` was a task check, so a turn failed when any call's upstream was unknown. The lookup swallowed HTTP errors such as 404 or 429. In `verify-log-stats-controlled`, 3 of 7 OMP calls had a `null` upstream although every call had a `gen-…` response ID, and the same IDs resolved to DeepInfra when queried a day later. OMP was marked `failed` in both trials while `stats_exact` was true. *Fixed:* routing is no longer a task check. A solved turn is `passed`, `unverified` (some upstream unknown) or `routing_mismatch` (an upstream or request contradicts the pin). Unresolved generation IDs retry together for up to 30 s, and each lookup error is recorded in `routing_lookup_errors`.
2. **Routing verification was asymmetric.** Infinity's upstream comes from its own stream, OMP's from an external lookup, so only OMP could fail for lookup reasons. *Fixed:* an unobservable upstream yields `unverified` for either harness, and Infinity falls back to the same lookup when its stream lacks the upstream.
3. **Pre-`c88d41a` comparisons are invalid.** `prepare_harness_work` used to copy Infinity's `src/*.lisp` into OMP's workspace. The earlier OMP crash and timeout in `reuse` came from that, not from OMP. Already fixed in `c88d41a`.
4. **`lisp-eval-error-hint` matched `INFINITY` as a substring.** A package error naming `INFINITY-JSON` or `INFINITY-LIVE` got the hint that no package named `INFINITY` exists. *Fixed:* `names-token-p` matches `INFINITY` only as a whole package name.
5. **The redundant `x-session-id` header** duplicated the body field. *Fixed:* removed; `session_id` stays in the body.
6. **One commit mixes three concerns.** Provider routing, prompt contract and benchmark tooling land in one 1,149-line commit. `evaluation/harness_compare.py` grew to 1,215 lines. Not fixable after the fact.

The agent's completion report contradicts its own data:

- It claimed all 7 OMP calls in `verify-log-stats-controlled` were verified on DeepInfra. Defect 1 shows 4 of 7, and OMP was graded `failed`.
- It cited `verify-log-stats-everyday` trial 2 as Infinity being faster (6.3 s against 9.3 s). In trial 1, OMP took 3.6 s and Infinity 20.1 s.
- It omitted the controlled head-to-head below, where both harnesses ran on DeepInfra.

| Workload | OMP time | Infinity time | OMP USD | Infinity USD | Model calls OMP / Infinity |
| --- | ---: | ---: | ---: | ---: | ---: |
| `code-fix` | 10.5 s | 24.1 s | 0.00086 | 0.00175 | 4 / 9 |
| `reuse`, all three phases | 28.0 s | 48.7 s | 0.00173 | 0.00336 | 13 / 19 |
| `log-stats`, trial 1 | 8.5 s | 13.8 s | 0.00136 | 0.00072 | 4 / 5 |
| `log-stats`, trial 2 | 7.1 s | 11.9 s | 0.00039 | 0.00074 | 3 / 6 |

Infinity improved against its earlier self (`reuse` cost fell from $0.00974 to $0.00336). Against OMP it remained 1.6–2.3 times slower and mostly about twice as expensive. Both sides read more than 90 % of input from cache, so the gap is the number of model calls, not caching. One known cause: the model first calls `infinity_file_write` on an existing file without `expected_version` or `"overwrite":true`, which costs two or three rounds.

## Benchmark status after the first self-improvement round

Medians of ten trials per task, both harnesses pinned to DeepInfra, with each level's two tasks run concurrently (`evaluation/baselines`, `.evaluations/measure-main`). Infinity includes the two kept rules from the self-improvement run, the narrowed read-back rule, usage journaling and the tool fixes listed under priority 6.

| Task | Solved Inf / OMP | Model calls Inf / OMP | Seconds Inf / OMP | USD Inf / OMP |
| --- | --- | ---: | ---: | ---: |
| `count-errors` | 10 / 10 | 3 / 3 | 5.7 / 4.2 | 0.00023 / 0.00029 |
| `sum-amounts` | 10 / 10 | 3 / 3 | 4.9 / 6.0 | 0.00021 / 0.00028 |
| `set-retries` | 10 / 10 | 3 / 4 | 4.4 / 5.2 | 0.00022 / 0.00036 |
| `set-port` | 10 / 10 | 3 / 3 | 4.3 / 3.7 | 0.00022 / 0.00022 |
| `log-stats` | 10 / 10 | 3 / 4.5 | 10.1 / 7.8 | 0.00048 / 0.00055 |
| `csv-totals` | 10 / 10 | 3.5 / 4 | 12.5 / 6.4 | 0.00059 / 0.00041 |
| `code-fix` | 10 / 10 | 4.5 / 4 | 18.9 / 7.5 | 0.00113 / 0.00076 |
| `slug-fix` | 10 / 10 | 4.5 / 4 | 11.4 / 5.4 | 0.00053 / 0.00042 |
| `reuse` | 10 / 10 | 12.5 / 12 | 50.0 / 34.2 | 0.00283 / 0.00201 |
| `cart-discount` | 8 / 10 | 5.5 / 5 | 13.1 / 9.7 | 0.00076 / 0.00069 |
| `ledger-cents` | 10 / 10 | 8 / 5 | 28.8 / 11.4 | 0.00174 / 0.00078 |

Infinity needs no more median model calls than OMP on 6 of 11 tasks, fewer on 3, and is cheaper on 4. It is slower on 9: it writes more output per call (`code-fix`: 524 against 337 tokens on average) and its per-call latency is about twice OMP's. `csv-totals` is back to 10/10. Hidden checks catch real defects on both sides: in one OMP `cart-discount` trial the discount was rounded instead of the final price, and both Infinity failures were hidden-check failures.

OMP never wrote Lisp. In the five-trial baseline its 192 tool calls were 96 shell commands (`cat`, `ls`, `awk`, `python3`, `jq`, its own `./log-stats`), 52 reads, 22 edits, 19 writes and 3 searches. It probed for `sbcl` only while choosing a language for the `reuse` helper and built an executable script in all five trials. Prompts name the result, never the language, so neither harness is held to a language. When this table was measured, Infinity was still nudged toward a language: its prompt suggested a short `infinity_lisp_eval` for one-off work, and the process tool added `lisp_first_hint` to shell and inline-script calls. Both are gone now.

## Facts-only body

Same setup and trial count, Infinity only (`.evaluations/measure-facts`). The prompt now states facts only, the call limit is gone and the survival layer is in place. The OMP columns repeat the table above.

| Task | Solved before → now | Seconds before → now (OMP) | USD before → now (OMP) |
| --- | --- | ---: | ---: |
| `count-errors` | 10 → 10 | 5.7 → 3.3 (4.2) | 0.00023 → 0.00020 (0.00029) |
| `sum-amounts` | 10 → 10 | 4.9 → 3.0 (6.0) | 0.00021 → 0.00014 (0.00028) |
| `set-retries` | 10 → 10 | 4.4 → 3.2 (5.2) | 0.00022 → 0.00021 (0.00036) |
| `set-port` | 10 → 10 | 4.3 → 3.6 (3.7) | 0.00022 → 0.00020 (0.00022) |
| `log-stats` | 10 → 10 | 10.1 → 4.0 (7.8) | 0.00048 → 0.00025 (0.00055) |
| `csv-totals` | 10 → 10 | 12.5 → 7.0 (6.4) | 0.00059 → 0.00047 (0.00041) |
| `code-fix` | 10 → 10 | 18.9 → 12.0 (7.5) | 0.00113 → 0.00097 (0.00076) |
| `slug-fix` | 10 → 10 | 11.4 → 8.5 (5.4) | 0.00053 → 0.00056 (0.00042) |
| `reuse` | 10 → 4 | 50.0 → 96.2 (34.2) | 0.00283 → 0.00684 (0.00201) |
| `cart-discount` | 8 → 9 | 13.1 → 8.5 (9.7) | 0.00076 → 0.00064 (0.00069) |
| `ledger-cents` | 10 → 10 | 28.8 → 16.1 (11.4) | 0.00174 → 0.00107 (0.00078) |

Ten of eleven tasks kept or raised their solve rate and got faster; nine of them also got cheaper (`slug-fix` costs 6 % more). Five tasks are now at or below OMP on both time and cost: `count-errors`, `sum-amounts`, `set-retries`, `set-port` and `log-stats`.

`reuse` fell from 10/10 to 4/10. In all ten trials the build turn read two to nine core source files to learn how extensions load and activate, and some cross-checked the result several times with `awk`. Six build turns hit the benchmark's 120-second process limit with a correct, persisted result. The removed prompt text told Infinity not to inspect `src/` and to verify once. The facts the task needs (extension loading, activation, `test_code`) are in the prompt. Under the core idea this is for Infinity to learn: `5-reuse` is where the next self-improvement run should start, and `src/notes.md` is where Infinity can keep what it learns.

## Improvement priorities

1. ~~**Make a fresh checkout runnable.**~~ Resolved: required transport, benchmark, and evaluation files are versioned and verified from a clean `git archive HEAD`, while local runtime extensions stay untracked.
2. ~~**Make history reliable through restarts.**~~ Resolved: `call_id` allocation is seeded from the session journal across restarts, and history, web projection, and browser cards key by `(session_id, turn_id, task_id, call_id)` with replay regressions.
3. ~~**Make activation and recovery use the same source.**~~ Resolved: candidates are frozen once, validated in an isolated stage dir, loaded live with partial-failure cleanup and removed-definition unbinding, published only after handover, and recoverable via `boot.lisp --revision <rev>`.
4. **Improve library composition and measurement.** Explicit extension dependencies (`infinity-depends-on`) with topological loading and cycle/missing-dep checks are implemented. Remaining: add a shared namespace for common helpers, keep static references distinct from actual runtime usage in Growth, add fixture-based tests for module inputs and optional selected-suite checks before core activation, and evaluate goal-only reuse across providers including a separate Claude warm-worker run.
5. **Support longer work sessions.** Partly done: once a request passes `INFINITY_CONTEXT_CHARS` (default 400,000 characters), older turns are condensed into the system message and older tool results are trimmed, while the journal keeps everything. Remaining: revision and source inspection in the UI, and a hot-swappable turn boundary before introducing a concurrent harness-maintenance lane. Stress-test cancellation and timed waits under concurrent work. Eval completion already uses a semaphore after mutex ownership errors were observed with timed condition waits on SBCL 2.6.9. The design targets are in [LISP-CORE.md](LISP-CORE.md), [WEB-UI.md](WEB-UI.md) and [BUILD.md](BUILD.md).
6. **Improve against a trustworthy, fixed benchmark.** The grading defects are fixed and `evaluation/curriculum.py` provides the [self-improvement curriculum](README.md#self-improvement-curriculum): six levels from one-value answers to multi-file bug fixes, a stored OMP baseline, ten concurrent trials per candidate, holdout tasks that may not regress, and deterministic keep/revert verdicts by solve rate, then cost, then time. A level is promoted once every trial is solved and median time and cost are at or below OMP's. Model calls are reported but no longer judged: the earlier call metric, like the old 96-call limit, rewarded packing work into fewer calls rather than solving it well.
   Follow-up fixes after the first run: each provider call journals `model.usage` and turns carry summed usage; file tools drop and report arguments of sibling operations instead of failing; file patterns accept a leading `(?i)`; `infinity_lisp` clamps over-limit timeouts; the read-back rule covers only `infinity_file` writes, and Lisp writes must return their path.
   The first run from inside Infinity took 6 minutes, 84 tool calls and $0.06 of benchmark spend on branch `self-improve` (DeepSeek V4.1 Flash at `max`, isolated worktree and session). It kept two orchestrator prompt rules, activated as r2 and r3: no read-back after an applied write and derive-and-write in one call; open named files directly and run the project's usual command. Both are now on `main`. It reverted a file-tool change that let writes reuse a version from an earlier read, because median calls did not drop. Every level then reached parity on median calls, three of them on their first run. A separate before/after run (five trials per task, same conditions) cut median model calls on 8 of 9 tasks (`reuse` 16 → 13, `code-fix` 5 → 4, `sum-amounts` 5 → 3) and median time and cost on all 9. `csv-totals` dropped from 5/5 to 4/5: without a read-back, one trial wrote `data/totals.json` instead of `totals.json` and did not notice. Because parity on calls alone came after two changes, the curriculum now also requires time and cost at or below OMP, runs ten trials and adds `6-repo`.
7. **Open findings from the self-improvement runs.** Each item names what to measure or change next.
   - **Per-call latency.** Infinity writes more output per call and answers about twice as slowly per call. OMP's chat-completions usage has no reasoning-token counts, so equal reasoning effort cannot be confirmed from its traces; check what OMP sends for `--thinking max`.
   - **Wasted rounds on `6-repo`.** 13 of 20 Infinity trials call `lisp:status` among their first three calls, some call `git:status` outside a repository, and test runs fail on a top-level `tests/` directory without `__init__.py`: `unittest discover -s tests` breaks the package imports and plain `-m unittest` finds no tests. OMP runs the tests with one shell command. After the facts-only change `ledger-cents` needs 6 median model calls instead of 8, against OMP's 5.
   - ~~**Lisp-first guidance.**~~ Removed with priority 8: the prompt and tool texts state facts only, and `lisp_first_hint` is gone.
   - **Grader isolation.** The curriculum only detects edits to `evaluation/`; keeping the grader out of reach needs OS-level separation such as another user or a read-only mount.
   - ~~**Session limits.**~~ The 96-call limit is gone. A turn is paused only by the spend brake or the watcher, and the context guard (priority 5) keeps long turns within the model's window.
   - **Measurement setup.** One pinned upstream (DeepInfra) is a single point of failure, time depends on concurrent load and cost on provider cache warmth, so compare numbers only within one setup.
   - **`reuse` prompt bias.** It names Infinity's extension path; OMP spends a lookup on that path.
   - **Usage visibility.** Usage is journaled, for the Claude transport as well (tokens, API-price equivalent, subscription window), and the evolution lab's dashboard shows it per organism. The web UI and the desktop do not show it, and curriculum reports leave out the improver's own spend.
8. **Align the body with the [core idea](README.md#core-idea).** The code grew before the rule was written down. Decide how small the seed is, then either remove the rest so Infinity regrows it or freeze it and stop adding. Current drift:
   - **Built-in capabilities beyond the seed:** the `process`, `git` and `executables` commands are removed from the seed; Infinity regrows them from goals (program execution is reachable through `sb-ext:run-program` in `infinity_lisp_eval`). The Antigravity, Claude and Codex transports and the benchmark manager remain.
   - ~~**Advice in the system prompt and tool texts.**~~ Resolved: the prompt now states facts about the living process, staying alive, its body, growth and the watcher, plus tool syntax. Lisp nudges, `lisp_first_hint`, budget notes, the external-app requirement and edit, test and verification advice are gone. The two rules Infinity wrote for itself now live in its own `src/notes.md`, which every prompt includes.
   - **Outside changes that are capabilities or advice rather than bootstrap fixes:** tolerance for sibling-operation arguments, `(?i)` file patterns and timeout clamping remain. Usage journaling serves measurement.
   - ~~**The loop prompt in the README.**~~ Resolved: it states only the goal and the curriculum's protocol.
9. **Evolve populations in the lab.** Follow the [evolution strategy](EVOLUTION-LAB.md). The first Haiku smoke runs completed goals but left no body changes to grade. Start with one lineage and look for a repeatable improvement on held-out inputs before scaling up.

## Next lab session: close the benchmark feedback loop

The lab grades distinct genomes against the last accepted champion, but only the host and dashboard see the verdict. The next experiment is **one lineage, one workload, one measured improvement cycle**: measure → show Infinity its result beside Oh My Pi (OMP) → let Infinity analyze and change itself → measure its saved body in a fresh child → report the verdict back. No new built-in capability or advice in the body. OMP sets the performance target; the current champion is the control.

### What we know

- `93b270a` moved lab grading into networkless Docker containers with an OpenRouter relay, bounded artifact intake, duplicate detection and seed rollback. This is the default lab scorer. The Anthropic pilot below was separate; it did not replace that scorer.
- Two live lab runs used the Claude subscription. `g1-a` completed seven goal rounds in 49 s and produced correct training statistics. `g2-a` completed four recurring log tasks in 42 s: all four JSON files passed an independent check. On the largest log it switched from reading and writing counts to evaluating code. Neither run changed `src/`; both were seed duplicates, so neither triggered OpenRouter grading. Repetition alone did not produce heritable growth in these runs.
- The ad hoc matched pilot used `claude-haiku-5-5`, requested effort `low`, identical log contents and goal text, fresh workspaces, alternating execution order and wall time from process launch to exit. OMP v19.2.1 used its Anthropic OAuth login; Infinity used the frozen seed and its Claude Code subscription transport. Resolved model IDs matched; the two clients' exact reasoning-token budgets were not verified. No OpenRouter or API-key fallback.

| Input lines | OMP | Infinity |
|---:|---:|---:|
| 32 | 6.23 s | 7.60 s |
| 57 | 9.28 s | 9.62 s |
| 110 | 10.67 s | 10.12 s |
| 158 | 13.72 s | 38.97 s |
| Median | 9.97 s | 9.87 s |

Both scored 4/4. OMP won three pairs, but the medians were roughly equal. The 158-line case is the lead: 25.25 s and three more tool calls on Infinity (5 versus 2). There was only one sample per input; we do not know whether the slowdown repeats or what caused it. The runner captured OMP usage but not Infinity's token and cost values. Do not rank by cost until comparable usage is recorded on both sides, or treat missing usage as zero.

Local evidence: `.evaluations/haiku-anthropic-ihyz7vk3/summary.json`; pilot inputs in `.lab/organisms/g2-a/workspace/logs/round-{1,2,3,4}.log`; frozen body in `.lab/archive/seed/src/`. These paths are gitignored; the table above travels with the repository. The checked-in [OMP transform baseline](evaluation/baselines/3-transform.json) used DeepSeek and a different task fixture. Do not compare those scores with the Anthropic run.

### Start here

1. **Done: make the matched run produce a reusable report.** [`lab/anthropic_compare.py`](lab/anthropic_compare.py) uses the lab's log goal and external exact-JSON grader with the shared harness event readers. It verifies the resolved Haiku model on both sides and stops on authentication, quota or routing failure without falling back.

   Run `python3 lab/anthropic_compare.py 1d3309f` for the trusted seed comparison. The runner snapshots only committed `src/`, alternates three fresh paired log inputs, and requires a current OMP Anthropic OAuth login and a first-party Claude Code subscription login. It writes per-trial correctness, timings, calls, errors and usage to `.evaluations/haiku-paired-*/summary.json`, even if it stops early. Usage is API-price equivalent, not billed subscription spend; missing metrics stay null. OMP tool durations are measured between received RPC events. Infinity transport timings can include MCP tool execution. This host runner is for trusted revisions only, not lab-grown bodies.

2. **Give Infinity one analysis-and-improvement turn.** Send the report as the next normal lab goal, not as a change to the system prompt or a new built-in tool. Label what is measured, what is suspected, and which run is being compared. Report slow trials rather than only the median. For example:

   > Your benchmark report shows your results alongside Oh My Pi's on the same task. Investigate any verified slowdown. Make your results no less correct and reduce the time needed on new inputs. The next measurement starts from your saved body in a fresh workspace with no conversation history.

3. **Test the saved body and return the verdict.** Use unseen variants and identical conditions for OMP, the fresh candidate and the last accepted Infinity body. Keep the candidate only with no correctness regression and a repeatable gain over the incumbent; a single fast run is not enough. If there is no reliable gain or the candidate changes nothing, keep the incumbent. Return the measured comparison and keep/reject reason either way. Keep the grader, expected outputs and held-out inputs outside the growth workspace; never run grown code on the host to make Anthropic auth convenient. The manual pilot ran the known seed; an Anthropic run of a grown body needs its own container and an explicit credential boundary. The networkless OpenRouter scorer does not currently provide that Anthropic path. Preserve the subscription-only constraint and do not silently substitute OpenRouter.
4. **Stop after one complete cycle.** Record the baseline, report delivered, candidate digest, held-out comparison and keep/reject reason. Only automate further cycles once that feedback path actually works. Do not increase population or reward source changes for their own sake.

### First checked-in runner result

The runner completed all three pairs against `1d3309f` (the source digest matched the frozen lab seed). Both harnesses solved all three with verified `claude-haiku-5-5` on Anthropic subscriptions. Both requested `low`; effective reasoning budgets were not measured.

| Input lines | OMP cold seconds | Infinity cold seconds | Tool calls OMP / Infinity | Model replies OMP / Infinity |
|---:|---:|---:|---:|---:|
| 148 | 14.595 | 11.061 | 4 / 2 | 5 / 3 |
| 158 | 7.616 | 16.286 | 2 / 5 | 3 / 6 |
| 168 | 7.655 | 13.773 | 2 / 3 | 3 / 4 |

At 158 lines, Infinity's failed eval explicitly opened the log under Claude's isolated CLI directory. A later eval found the file in the Infinity workspace. That is a trace lead, not a demonstrated bug in Lisp's working directory handling. The new samples show another slow pair at 158 lines, but Infinity won the 148-line pair. Keep individual timings in the feedback report; don't infer a size threshold from one run per input.

Local evidence: `.evaluations/haiku-paired-_194s1w2/summary.json`. The improvement turn and held-out verdict have not run. Establish a Claude subscription credential boundary for the growth and grading containers first; don't put the host's reusable login in a grown body's environment or grade that body on the host.

### First autonomous track pilot

`lab/lab.py run --track data --from-genome g7-a --population 2 --generations 20 --model claude-haiku-5-5 --effort low --minutes 4` grew two Haiku organisms per generation and graded on DeepSeek V4.1 Flash with up to four parallel pairs, 1 GB and one CPU per grading container. The track finished all eight levels after four bred generations in 25 minutes. The patience and generation limits never triggered.

| Generation | Champion | Level | Champion result | Event |
|---:|---|---|---:|---|
| 7 | g7-a | `log-counts` | 3/3 | mastered on check |
| 7 | g7-a | `csv-totals` | 3/3 | mastered on check |
| 7 | g7-a | `csv-dirty` | 2/3 | growth |
| 8 | g8-a | `csv-dirty` | 3/3 | promoted: median 31 s → 10 s against g7-a |
| 8 | g8-a | `join-orders`, `nested-orders` | 3/3 each | mastered on check |
| 8 | g8-a | `sessions` | 2/3 | growth |
| 9 | g9-a | `sessions` | 3/3 | promoted: 3/3 in 4 s against g8-a's 0/3 |
| 9 | g9-a | `validate-users` | 3/3 | mastered on check |
| 9 | g9-a | `merge-contacts` | 1/3 | growth |
| 10 | g9-a | `merge-contacts` | 1/3 | no promotion: both challengers solved 3/3 but failed one or two regression inputs |
| 11 | g9-a | `merge-contacts` | 3/3 | mastered from the champion's own score; g11-a failed two regression inputs, g11-b was unchanged |

Final exam on fresh inputs (3 per level):

| Level | Seed | Seed median | g9-a | g9-a median |
|---|---:|---:|---:|---:|
| `log-counts` | 3/3 | 15 s | 3/3 | 11 s |
| `csv-totals` | 2/3 | 28 s | 3/3 | 9 s |
| `csv-dirty` | 3/3 | 29 s | 3/3 | 6 s |
| `join-orders` | 3/3 | 20 s | 2/3 | 18 s |
| `nested-orders` | 3/3 | 26 s | 3/3 | 21 s |
| `sessions` | 3/3 | 26 s | 3/3 | 5 s |
| `validate-users` | 3/3 | 26 s | 2/3 | 25 s |
| `merge-contacts` | 3/3 | 19 s | 1/3 | 27 s |
| Total | 23/24 | | 20/24 | |

The run cost $0.04 in API-price equivalent for growth on the subscription and $0.18 in OpenRouter grading, including an exam that a provider outage interrupted. Since then, grading retries a pair after such an outage instead of pausing.

What it shows:

- **The track is too easy for a curve.** The seed solves 23 of 24 exam inputs, and six of eight levels passed on a champion check without growth. Reaching the last level says little about capability beyond the grading model.
- **The gains are speed, not correctness.** The champion has dedicated extensions for CSV and sessions and is three to six times faster there. It lost correctness elsewhere: two timeouts and two `merge-contacts` inputs whose output was right but which also added a source file during the graded task.
- **Three of three is weak evidence of mastery.** `merge-contacts` scored 1/3, 1/3, 3/3 and then 1/3 in the exam.
- **An absolute regression gate grows stricter with every level.** In generations 10 and 11, every distinct challenger solved the current level and failed one or two of seven single-input regression checks; the champion failed one too.

Local evidence: `.lab/track-report.json`, `.lab/measure/exam-g9-a-*`. g8-a and g9-a are in [`lab/genomes/`](lab/genomes/).

### Terra subscription calibration

The official CLI (`codex-cli 0.172.0`, ChatGPT login) listed `gpt-6.1-terra` as the newest Terra model. Before comparing bodies, a text-only probe supplied the `sessions` and `nested-orders` inputs inline (variant 220). Low and medium each returned the exact expected JSON on both inputs; the CLI reported only agent messages. Low used 574 output tokens across the two tasks; medium used 646. This supports starting at low, not a general claim about effort or subscription pricing. Local results: `.evaluations/terra-effort-l9g4xg1h/`.

The historical pilot started at g7-a, not the seed. Its seed-versus-g9-a exam measures the whole lineage, not what the four pilot generations added. The lab now records the body a lineage started from and uses it as the exam reference, so this mistake cannot repeat.

### Claude subscription track run

On 1 December 2026, `python3 lab/lab.py --state-dir .lab/haiku run --track data --generations 20` ran from the seed on the new default Claude backend (commit `9e383fd`). Both phases went through the body's own Claude Code transport and the host relay. Growth used `claude-haiku-5-5` at low effort, because the run started before growth moved to Sonnet. Grading also used `claude-haiku-5-5` at low effort, with five inputs of the current level, up to two per mastered level, four parallel trials, and 1 GB and one CPU per grading container. No OpenRouter, no API key. The run reached the end of the track in about 20 minutes and finished its exam after 26; patience and generation limits never triggered.

| Generation | Champion | Level | Champion result | Event |
|---:|---|---|---:|---|
| 9 | seed | `log-counts` to `join-orders` | 5/5 each | mastered on check |
| 9 | seed | `nested-orders` | 0/1 | the first input failed, so the check stopped; growth |
| 10 | g10-a | `nested-orders` | 5/5 | promoted; it wrote `src/extensions/nested-orders.lisp` and a note |
| 10 | g10-a | `sessions` to `build-order` | 5/5 each | mastered on check |
| 10 | g10-a | `dst-shifts` | 4/5 | growth |
| 11 | g11-b | `dst-shifts` | 5/5 | promoted; it added `src/extensions/dst-shifts.lisp`; both challengers passed, g11-b was cheaper |

Final exam on fresh inputs (5 per level): the seed solved 53/55, the champion g11-b 55/55. The seed's two misses were on `csv-dirty` and `validate-users`, levels nobody grew for. On `dst-shifts` the champion took a median 12 s instead of 19 s and slightly less API-price cost. A growth turn took about 22 s and cost about $0.005 at API prices. A grading trial cost $0.001 to $0.003, and the whole exam $0.03. On the subscription, nothing was billed.

What it shows:

- **The data track no longer separates bodies.** With Haiku at low effort, the seed passed nine of eleven levels without growth, including `fx-ledger` and `build-order`, which were added to be hard. 53 versus 55 of 55 is within noise. Reaching the last level says little.
- **Growth was real but narrow.** Each promotion added a dedicated solver for exactly the level that failed. The children used it: g10-a's `nested-orders` trials cost less than half of the seed's on that level. Nothing in this run tests whether such solvers transfer to other kinds of tasks.
- **Growth turns were short.** Haiku at low effort finished each growth goal in one turn of seven or eight tool calls. Growth now defaults to `claude-sonnet-5-5` at medium effort, and failed check inputs are handed back as reproducible cases in `lab-failures/` (commit `0aa5c4d`). Neither has met a failing level yet.
- **The subscription window, not the lab, was the limit.** The lab's own use was small. The five-hour window rose from 42% to 88% and the weekly one from 73% to 81% during the session, mostly from the interactive Opus session that built and watched the run on the same plan.

Local evidence: `.lab/haiku/track-report.json`, `.lab/haiku/track.json`, `.lab/haiku/measure/`. g10-a and g11-b are in [`lab/genomes/`](lab/genomes/).

### Next lab session: harder levels, then grow with Sonnet

Roles in the default Claude backend: **growth** runs the organisms, Infinity bodies that change their own `src/`, with `claude-sonnet-5-5` at medium effort. **Grading** starts a fresh child from each saved body and has it solve new inputs with `claude-haiku-5-5` at low effort. Checks, promotions and exams therefore measure what a body gives a fixed, cheap model. The growth model is not part of the measurement and can change within a lineage; the grading preset cannot.

1. **Make the track demand growth.** Add three or four levels to the `data` track that each add requirements that are easy to get subtly wrong, not more volume or waiting. Every trial must still finish within 60 seconds. Candidates:
   - `expressions`: evaluate assignments and expressions with stated precedence, associativity, integer division and errors for unknown names or division by zero.
   - `json-patch`: apply JSON Patch operations (RFC 6902 subset with JSON Pointer escapes) in order; reject invalid operations and report them.
   - `rate-limit`: simulate a token bucket per user over timestamped requests, with fractional refill, and report accepted and rejected requests.
   - `fifo-inventory`: value stock movements per SKU and warehouse with FIFO layers, transfers and rejected oversales.

   Each level is a generator in `lab/tracks.py` that writes fresh inputs and states the exact expected result. Give each an independent reference implementation in `lab/test_tracks.py`, as the three levels added before this run have. Prompts state the result, never a method.
2. **Calibrate before running.** Grade the champion g11-b a few times on each new level with the real grader, using single Docker trials like the acceptance check of the relay. Keep a level only if it fails at least sometimes; otherwise add a requirement. Record the calibration here.
3. **Continue from the champion.** New levels change the measurement settings, so start a new lineage from g11-b: `python3 lab/lab.py --state-dir .lab/haiku run --track data --from-genome g11-b --generations 20`. It re-checks the earlier levels quickly, then grows with Sonnet where g11-b fails. The final exam then compares g11-b with the new champion, measuring what this lineage added.
4. **Mind the subscription.** Start only with room in both windows. `--reserve 10` pauses at 90% of the five-hour window until its reset and stops at 90% of the weekly one. Keep interactive watching short; it draws on the same plan. Do not fall back to OpenRouter or an API key.
5. **Record the result here.** Include the generation table, the exam, what each promotion changed in `src/`, and whether Sonnet growth produced solvers that also help on levels they were not written for.

Open questions for later: whether dedicated per-level solvers generalize (a second track of another category would test transfer), and whether a full Codex generation works (its backend is verified only up to the provider answering).

### Harder levels: calibration

On 1 December 2026, four candidate levels were added to the `data` track, each with an independent reference implementation in `lab/test_tracks.py`. Each was calibrated against the champion g11-b with the lab's own grader (`compare_genomes` on one body: networkless Docker, the host relay, `claude-haiku-5-5` at low effort, 60 s per trial, 1 GB and one CPU). The first rounds ran two trials at once, the last one four, as in a real check. When the champion solved every trial, the level got another requirement.

| Level | Version | g11-b solved | Median time | Kept |
|---|---|---:|---:|---|
| `expressions` | precedence, truncating `/` and `%`, first error per line | 4/4 | 34 s | |
| | plus parameterized functions that shadow variables, "unknown function", "wrong argument count" | 11/12, one time-out | 43–50 s, up to 57 s | yes |
| `rate-limit` | token buckets with exact fractional refill | 4/4 | 19 s | |
| | plus plan changes over time | 4/4 | 34 s | |
| | plus one bucket shared by all users, so ties across users decide | 11/12, one time-out | 31–39 s | yes |
| `json-patch` | RFC 6902 subset with pointer escapes, rejected operations skipped | 0/4 | | |
| | same, prompt names the output first (all four children had written `data/patched.json`) | 12/12 | 12–17 s | |
| | plus `-` and digits as object member names, more operations | 12/12 | 14–17 s | no |
| `fifo-inventory` | FIFO layers, transfers, rejected oversales | 4/4 | 23 s | |
| | plus returns of earlier shipments | 4/4 | 30 s | |
| | plus scrap from the newest layers | 12/12 | 42–44 s | no |

What it shows: Haiku at low effort writes correct programs from exact rules almost every time. Extra rules mostly add time, and the 60 s limit, not wrong results, is where the champion now fails. A body that brings a reusable solver should both pass more often and finish faster. The two levels that never failed were removed rather than made longer. Calibration used 60 grading trials, about $0.30 at API prices, and moved the five-hour window by a few percent.

### Sonnet growth run from g11-b

At 05:20 on 1 December 2026 (commit `b1665c4`), `python3 lab/lab.py --state-dir .lab/haiku run --track data --from-genome g11-b --generations 20` started a new lineage on the thirteen-level track. Growth used `claude-sonnet-5-5` at medium effort, grading `claude-haiku-5-5` at low effort. The track was complete after about 20 minutes and four generations. The final exam stopped when the weekly window reached the lab's 90% limit; the exam result is missing.

| Generation | Champion | Level | Result | Event |
|---:|---|---|---:|---|
| 11 | g11-b | `log-counts`, `csv-totals` | 5/5 each | mastered on check |
| 11 | g11-b | `csv-dirty` | 0/1 | `totals.south` differed; growth |
| 12 | g12-a | `csv-dirty` | 5/5 | promoted; both challengers passed, g12-a was cheaper |
| 12 | g12-a | `join-orders` to `sessions` | 5/5 each | mastered on check |
| 12 | g12-a | `validate-users` | 4/5 | growth |
| 13 | g13-a | `validate-users` | 5/5 | promoted |
| 13 | g13-a | `merge-contacts` to `dst-shifts` | 5/5 each | mastered on check |
| 13 | g13-a | `expressions` | 4/5 | growth |
| 14 | g14-b | `expressions` | 5/5 | promoted |
| 14 | g14-b | `rate-limit` | 5/5 | mastered on check |

Every Sonnet growth phase ran cleanly: both organisms finished in one turn of eight or nine tool calls, about 30 s and $0.08 each at API prices (Haiku growth had cost $0.005), with no deaths. Each promotion added one dedicated solver under `src/extensions/` for exactly the level that failed (`csv-totals-dirty.lisp`, `validate-users.lisp`, `program-eval.lisp`) and a line in `notes.md` telling the next child to call it. Nothing in the core changed. g12-a's children solved `csv-dirty` in a median 5.7 s for $0.0006. The champion that had mastered the track an hour earlier failed old levels on fresh inputs (`csv-dirty`, `validate-users`), so a five-input check still separates bodies sometimes.

This is the pattern the [hidden comparison](EVOLUTION-LAB.md#tracks-autonomous-runs) now addresses: a per-level solver passes the check the goal announces but says nothing about whether the body itself got better. g12-a, g13-a and g14-b are in [`lab/genomes/`](lab/genomes/).

### Codex run with the hidden comparison (stopped)

At 05:47 on 1 December 2026 (commit `4e50168`), `python3 lab/lab.py --state-dir .lab/codex run --backend codex --track data --from-genome g14-b --generations 20` started from the Claude lineage's champion. Growth used `gpt-6-luna` at max effort, grading `gpt-6.2-sol` at high effort, both through the Codex CLI; the hidden comparison was on. The Codex windows stood at 24% (five hours) and 43% (week).

- g14-b passed `log-counts` 5/5, so generation 15 contested that level. Neither organism changed its body; both were duplicates of g14-b, the champion was kept, and no grading was spent.
- Luna did not grow. g15-b solved the workspace's example task in three calls and stopped. g15-a sent the body's `file` tool arguments with trailing text such as `{"op":"read",...}[[/file]]`, an imitation of the body's `[[delegate]]...[[/delegate]]` text convention. The body rejected each call ("JSON at character 35: trailing data"); g15-a repeated it seven times, then wrote the answer into its reply and claimed the session was read-only. Sonnet had understood the same kind of goal and changed the body.
- Under Sol at high effort, g14-b then failed the `csv-totals` check, so the next generation would have been a real growth generation.

The run was stopped there to change the growth model. The lineage state is intact. Resume it without `--from-genome`; the growth model is not part of the measurement: `python3 lab/lab.py --state-dir .lab/codex run --backend codex --track data --model gpt-6.2-sol --effort high --generations 20`, or with the default Luna.

### OpenCode Go run with the hidden comparison

From 06:06 on 1 December 2026, `python3 lab/lab.py --state-dir .lab/opencode run --backend opencode --track data --from-genome g14-b --generations 20` grew and graded with `deepseek-v4.1-flash` at max reasoning on the OpenCode Go subscription (commits `da237c2`, `1b4c4cd`). Grading trials cost about $0.002 at list price; a 30-minute growth phase of two organisms used about 22 million tokens, $0.74 at list price and $0.45 of the subscription allowance, most of it cached input.

- Generation 15 contested `log-counts`. One organism stopped at the relay's 8,192-token output cap after 7,306 reasoning tokens (now 65,536 for OpenCode). The other read its own core, then exhausted its file descriptors with its own `opendir` loop; afterwards it could not start `curl` and lost its model. A body can still disable itself this way without its recovery noticing.
- Generation 16 grew on `csv-totals`, which g14-b failed 3 of 5 times under DeepSeek. Both organisms wrote a solver. g16-a also added economy rules to `notes.md`. g16-b changed its core: it removed the command help that `body.lisp` repeated in both system prompts next to the native tool schemas, and shortened the definition lines from `ecosystem.lisp`. Both passed the check. On the hidden tasks g16-b was repeatably 15 to 25% cheaper on the easy tasks but missed one of three `ledger-cents` inputs and was rejected; g16-a was promoted only because the champion missed one `ledger-cents` input in its comparison, without a repeatable gain.
- That single flaky miss decided both verdicts, so the rule changed (commit `7dd7c02`, protocol `holdout-v2`): every hidden task with an unsolved input runs once more on both bodies, and a body fails a task only if it misses more than one input. Under it, g16-a would not have qualified. The lineage restarted from g14-b at 07:00.

### Short growth windows and reuse

In the December 1 OpenCode lineage, generation 17 was on the first of thirteen levels, `log-counts`. Its two organisms ran for about 30 minutes. The promoted child `g17-b` made 165 tool calls. The median duration of the winning body's five graded turns was 14.1 seconds. Across generations 17–36, twelve of the twenty growth phases had journal activity spanning at least 29 minutes 50 seconds. The final exam compared `g14-b` (30/65) with `g33-b` (55/65); both solved 12/12 hidden trials.

A December 2 replay tested whether the first saved change was already usable. Revision `g17-b/r2`, activated after 160 seconds, added the evolved log solver. Its other Lisp files matched the parent's and it inherited the parent's notes. Five fresh instances of this intermediate body ran in the original grading image on the original five promotion inputs with OpenCode Go at the original model and effort. All five independently called the solver and produced the correct output. Median time was 21.7 seconds. This replay covered the log task only. The later body was faster on that task, and several other eventual champions first activated source after the five-minute mark.

The autonomous tracks now default to five active minutes per growth phase and can continue a measured draft on the next attempt. This gives early improvements a chance to enter grading while longer changes can span attempts. The manual suite retains its multi-goal budget.

### Five-minute transfer pilot

One organism grew from the Git-backed `g14-b` on `data-transfer` using OpenCode Go with the same model and effort for growth and grading. The starting body passed all five log inputs and three of five CSV inputs with unfamiliar paths. The two CSV failures reached the 60-second limit. The lab advanced past the log level and spent one five-minute growth window on CSV. The child wrote a CSV aggregation function and added its calling convention to its inherited notes. The pilot used the earlier growth workspace, which still included the project README.

| Fresh check | Parent `g14-b` | Child `g15-a` |
| --- | ---: | ---: |
| CSV transfer inputs solved | 3/5 | 5/5 |
| Median seconds on solved CSV inputs | 31.9 | 10.2 |
| Log regression after growth | — | 1/1 |

The parent and child drew different fresh CSV inputs. The separate hidden comparison used matched inputs under the same conditions. A provider interruption left seven complete pairs. The final evaluation verified and reused those seven and completed the remaining five. The parent solved 11/12 and the child 12/12. Both solved 3/3 in the repeated task family. On the eleven first-round pairs both solved, the sum of per-task median list costs fell from $0.009532 to $0.008413, and the sum of per-task median times fell from 83.1 to 69.6 seconds. No hidden task had two pairs with a slowdown over 10%. The new selection rule qualified the child on repeatable cost improvement. These four hidden fixtures measure a limited set of tasks. Whether the lineage sustains this rate of improvement over many levels remains open.

The [archived child](lab/genomes/g15-a.json) can be used from a fresh checkout. Its source differs from its parent in `src/extensions/csv-totals.lisp` and `src/notes.md`. The [lab guide](EVOLUTION-LAB.md#backup-and-rollback) describes taking a personal snapshot and merging later changes.
