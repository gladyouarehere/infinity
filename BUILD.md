# First implementation and acceptance tests

Use a temporary workspace and synthetic provider responses for automated tests. OpenRouter is the default transport; see [CLI-TRANSPORTS.md](CLI-TRANSPORTS.md) for adding official warm no-tool CLI transports (`agy`, `codex`, `claude`).

## Intended developer commands

Run these from the project root once the implementation exists. Support the same working-directory semantics for web assets, editable source and `.env` throughout.

```sh
sbcl --script tests/run.lisp
sbcl --script boot.lisp
sbcl --script boot.lisp --revision r1
```

The test runner should print each check and return nonzero on failure. Normal startup prints the loopback URL, transport, model, revision and session ID. Recovery should report the chosen revision and preserve the failed revision and any working edits.

## Implementation order

1. **Boot live chat.** Load the body, replay the journal, read OpenRouter configuration and stream model text to the terminal and browser. Exercise the actual SSE decoder with synthetic responses, without contacting OpenRouter during automated tests.
2. **Make actions inspectable.** Implement command definitions, dispatch, grouped capabilities and the filesystem/editor commands. Follow with process, evaluation and history commands. In tests, drive commands with scripted model responses and inspect persisted start/finish records.
3. **Prove self-modification in the running image.** Implement staged source revisions, candidate validation, live handover and recovery. Drive editor and request-builder changes from a test and inspect the next request. Hold a reference to the original body and verify that calling it still uses its original private helpers.
4. **Connect tool-call continuation.** Finish the tool protocol described in [OPENROUTER.md](OPENROUTER.md), including fragmented arguments, ordered execution, and a new request carrying the results.
5. **Connect browser inspection and concurrent work.** Extend the existing chat surface with [WEB-UI.md](WEB-UI.md). In a test, hold a foreground task on a signal while the same session completes a change request; then verify the original task continues under its expected revision boundary.
6. **Run the end-to-end checks.** Refresh mid-call, cold-boot, and rerun with a broken candidate. With an explicitly configured key, perform the short live smoke test.

## Demonstration of a body change

Start in a disposable copy with revision `r1`. Keep the SBCL process ID, session ID, event cursor and initial source for comparison. Use the same dispatcher, editor, compiler and transport boundary as normal operation. A test can supply deterministic model decisions.

1. Start a foreground task and hold one of its calls open. In the same browser session choose **Change harness** and ask: “Give your line editor an optional `expected_lines` argument. If those lines differ from what is on disk, show me the mismatch. Then use the improved editor to have your request builder report the last file you edited in its system message.”
2. The change task reads the editor and its public definition, edits the working source, and activates `r2`. The old editor can already check file versions. The new argument adds a reviewable line-content check. The capability inspector now exposes the new argument and can open its implementation.
3. Call the new editor once with a deliberately incorrect expected line and a current file version. Observe a mismatch and verify the file is byte-for-byte identical. Call it with the correct lines to edit the real request builder. Activate `r3`.
4. Release the old call. Its finish record still identifies `r1`. The next foreground request uses `r3` and the updated tool schema. Verify that the request's system message contains the path from the latest successful edit in the shared session journal, including edits performed by the change task.
5. Verify that both tasks share the original session ID, the SBCL process ID stayed constant, and the journal links the editing calls to the source and diffs. Refresh the browser, then cold-boot against the same state. Invoke the new editor and run a new request. Both changes must still work.
6. Make a further candidate fail compilation and attempt activation. Read the compiler diagnostic in the timeline, verify that `r3` still handles the next request, and start again from the committed revision with the invalid draft preserved.

## Focused regression checks

| Scenario | Evidence to collect |
| --- | --- |
| Line editing | First and last lines, empty replacement, LF, CRLF, missing final newline, repeated exact-text match, stale version and two writers using one initial version. A rejected edit preserves bytes. |
| Loop replacement | Change the actual step-selection function to insert one visible checkpoint before its next request. Verify the new step ran and the pending foreground tool result was delivered exactly once. |
| Revision conflict | Stage two changes from one parent. The first activates and the second reports its stale base. Historical source still resolves for both the initial editor call and the updated one. |
| Tool protocol | Fragment Unicode and argument strings across input chunks, interleave two tool-call indices, include a provider comment and finish normally. Verify call order, matching tool results and the next transmitted request. Truncate a second stream and verify zero partial executions. |
| Transport failure | Exercise missing credentials, 401, 429, an in-stream provider error and cancellation with synthetic inputs. The UI names the failed task and remains usable. |
| Replay and recovery | Reconnect between snapshot and subscription, submit twice with one submission ID, simulate a torn final journal line, and restart after a command start without a finish. Verify one turn, one visible row per call and an interrupted outcome for the unfinished action. |
| Browser behavior | Expand a diff, select text and scroll up during streaming. Verify focus and selection survive. Use the composer and inspector with the keyboard on a narrow viewport. Render a tool result containing literal HTML as text. |
| Secret handling | Use a dummy sentinel key. Inspect UI/API responses, model messages, child-process arguments, journal, snapshots and ordinary file command results for that sentinel. Confirm curl receives it only through the intended private transport path. |

## Tool-call benchmarks

Add a separately reported benchmark case for each new tool-call operation and each mode with a distinct execution path. Use a repeatable fixture and exercise the same local dispatch and result serialization that the harness uses. Keep fixture setup and result verification outside the timed section. Report median and p95 latency after warmup.

When changing a tool or shared dispatch code, run the affected cases on both revisions with the same fixtures, machine, and filesystem under similar load. Compare timings per operation and repeat any apparent slowdown to check whether it persists. Run all local benchmark suites with `./benchmark`.

## Live smoke test

With the configured model, submit a short prompt and verify a streamed reply in the browser, or a distinct provider/configuration error. After tool dispatch is implemented, submit “Read the first three lines of README.md and tell me its title.” Verify the call, tool result and final answer, along with the revision, model and reported usage.
