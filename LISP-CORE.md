# The running Lisp program

## Boot and handover

Start with a short `boot.lisp` that selects a source revision, initializes the process and calls the Lisp entry point. Keep the agent's behavior in ordinary repository files. A suggested layout is `src/body.lisp` for the decision loop, `src/commands.lisp` for public actions, `src/editor.lisp` for file operations, and `src/provider.lisp`, `src/journal.lisp`, `src/http.lisp` and `src/json.lisp` for their respective protocols. Factor code when a second caller needs it. Keep the cold-start path short enough that a human can read it when a revision fails.

Let the running driver take one step and return. Resolve the active step function anew at each boundary. A step may consume a submitted prompt, initiate a request, finish a tool batch, or schedule the next request. Store the information needed by the successor in ordinary data. In particular, a pending tool-call ID or half-completed turn should never exist only in a lexical variable in the old driver.

```lisp
;; Shape of the handover. An implementation supplies locking and scheduling.
(loop for work = (next-ready-work runtime)
      while work
      do (let ((body (current-body runtime)))
           (funcall (body-step body) runtime work)))
```

The body includes request construction, step selection, command implementations and the public command table. A revision can replace any of them together or change private functions with no command declaration. Keep the outer driver editable too. A driver change can yield a successor function and hand it the existing runtime at a boundary. The boot entry itself takes effect when next invoked. Define the small handover interface explicitly so later revisions can change it in two compatible steps.

## Work that survives a change

Keep the session ID, messages, turn IDs, queued work, outstanding tool IDs and journal cursor in versioned records with stable keys. Put process-local resources such as sockets, mutexes, subprocess handles and function objects in a separate runtime object. Start with one foreground task and at most one concurrent harness-change task in the same session. The web server can accept messages and deliver events while either is waiting on the model or a process.

Give each task its own ordered model transcript and pending calls. The change task sees the builder's request, a snapshot of the foreground context and the same harness source. Both publish to the same human-visible timeline, tagged with their task IDs. Deliver a short activation result to the foreground task at its next request boundary. A single journal writer orders events, and a short lock protects the active revision. Never hold that lock across a network request or a tool call.

Capture the body revision, tool schemas and callable implementations when starting a model request. Execute the whole batch it returns against that revision, even if another task has since installed a successor. Keep that revision's private helper definitions available until its calls finish. The next model request uses the current body. This also applies when activation is itself a command in a batch.

## Editing, installing and recovering a body

1. Keep the builder-facing Lisp and web source as ordinary files. Record the initial working source as revision 1. In `.infinity/revisions/<rev>/`, retain immutable copies of the tracked source and a manifest listing its parent and load order. Include source only. Keep the revision ID independent of Git.
2. Edit the working files through the normal editor. A saved edit is visible on disk immediately. Activation freezes the proposed source into a candidate and records the diff from its base. An invalid draft can stay on disk for inspection while the live body serves the session.
3. Compile and load the candidate in a fresh SBCL child with a temporary state directory and a smoke test of its entry point and command schemas. Use synthetic model responses for the test. Surface compiler errors with source locations. Source loading should define behavior; starting listeners, issuing requests and writing user files belong in explicit runtime operations.
4. In the live image, construct the candidate body before publishing it. A simple approach is to read body source in a fresh Lisp package for each revision, with its own entry function, private symbols and command table. Bind the package for reading and compilation. Avoid hard-coded package names in body files. Share state through the runtime and plain records. This lets an older call finish with its original helpers and avoids half-redefined globals after a load error. Package isolation here serves versioning. Generated Lisp executes with the process's OS privileges.
5. Serialize publication. Check that the candidate still has the expected active parent and corresponds to the working source captured for the edit. On a conflict, show both revisions and leave the draft available. On success, atomically rename a complete new `CURRENT` pointer into place, publish the prepared body under the same lock, and emit the activation event before admitting the next request. On cold boot, `CURRENT` and its manifest identify the committed source even after a crash between rename and notification. Reconcile any missing activation event from that commit.
6. Provide a local boot option to select a known working revision if startup fails. Restoring an earlier body changes which code runs. Already executed file writes and subprocess effects have their own history. Keep working edits and show their differences when recovering. Keep the initial state record format compatible across the first milestone; a later incompatible change needs a migration before handover.

## Public commands

Use a small Lisp definition form such as `defcommand`. Each definition supplies a stable wire name, capability, human description, argument schema and implementation. Capture source path, location and revision so a human can open the implementation that handled a historical call. Use the same definition for the Lisp entry point, provider tool schema, browser inspector and journal wrapper. Validate the argument object once at dispatch, including required keys, unknown keys, types and ranges. Private helpers use ordinary `defun`. A package export by itself has no effect on the model's tools.

| Capability | Initial commands | Contract |
| --- | --- | --- |
| Filesystem | `list_directory`, `read_file` | List entries or read a bounded UTF-8 line range. Return path, stable file version and truncation information. |
| Filesystem | `write_file` | Create a file or replace an explicitly expected version. Distinguish creation from replacement. |
| Filesystem | `replace_text` | Require one exact occurrence of the old text. Return a conflict for zero or multiple matches. |
| Filesystem | `replace_lines` | Accept 1-based inclusive start/end, expected file version and replacement lines. Return changed range, new version and diff. |
| Shell | `run_process` | Accept program, argument vector, working directory and timeout. Return exit status and bounded stdout/stderr. |
| Runtime | `inspect_definition`, `evaluate_lisp` | Locate retained source by name and revision. Evaluate one deliberately submitted form in the task's body package and journal the submitted form and bounded outcome. |
| Runtime | `activate_revision` | Accept expected parent and a summary. Return installed revision and diff reference, or validation/conflict details. |
| Session | `list_capabilities`, `command_history` | Query current definitions and completed or pending calls. Support capability and session filters. |

For line edits, an empty replacement list deletes the specified range. In the first editor support LF and CRLF text, preserve the original trailing newline and preserve untouched bytes. Reject unsupported encodings or ambiguous mixed endings with a readable error. Use a version token tied to the exact contents read. Serialize harness-managed edits to a given file, recheck the expected contents before committing, and replace via a temporary sibling and rename. Preserve the file mode. Show enough context in the diff to review a one-line edit to a large file.

Resolve ordinary file commands inside the selected workspace, including symlink handling. Keep `.env`, repository metadata and internal state out of ordinary file browsing, source snapshots and model context. Launch ordinary child processes with a minimal environment. Shell and Lisp evaluation are intentionally powerful actions for the local builder. The command journal observes public invocations, including nested public calls with a parent ID. Private Lisp operations and actions inside a subprocess are only visible through their enclosing invocation.

## Journal

Use append-only UTF-8 JSON Lines in `.infinity/`. Assign increasing event IDs in the journal writer. For each command, append a start record before invoking it and a finish record with the same call ID on return or error. Record session, turn, task, body revision, timestamps, elapsed time, redacted arguments and result or error. Retain edit diffs and historical source locally. Keep command IDs distinct from provider call IDs and store the association. Persist accepted prompts, transcript messages, tool replies and activation outcomes so a cold boot can reconstruct them. Keep provider-only continuation data out of browser projections.

On restart, handle a torn last line, surface an interrupted call with an unknown outcome, and let the builder choose how to continue that task. Never automatically repeat an unfinished side effect. A retry of the same browser submission returns the original turn. A retry of a completed provider call ID within the same request returns the recorded result. Use task and request identity in that lookup.
