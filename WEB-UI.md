# Local browser interface

Serve the browser interface and its dependencies directly from `web/`. Use semantic HTML, CSS, DOM methods, `fetch` and `EventSource`. Keep all assets local, including the vendored markdown-it 15.0.3 browser bundle; its licenses are in `web/markdown-it.LICENSE`. The browser displays and controls the same server-side session after a refresh.

## What the builder sees

**Conversation.** Use right-aligned “You” bubbles for prompts and left-aligned “Infinity” replies. Put a compact composer below the timeline with a small Send button above the prompt. Enter sends and Shift+Enter inserts a newline, with normal composition behavior for input methods. Show the selected model, active body revision and connection status. While a task runs, keep the composer usable. Let the builder submit a regular follow-up or choose “Change harness” to run a change task alongside it. Label change-task activity in the timeline so interleaved responses remain readable. Give each task its own Stop control.

Each prompt and reply has a Copy button on hover or keyboard focus, visible by default on touch-first devices. Copy preserves the original prompt text or the reply's Markdown source.

**Tool calls.** Insert a collapsed row at the point of invocation. Show the command name, useful argument such as a path, and running, completed, failed or interrupted status. Update the existing row when its result arrives. Opening it reveals the arguments, result or diagnostic, elapsed time, task, source revision, and diff for edits. A core activation shows the old and new revisions and links to the changed source. Keep source and output selectable and copyable.

**Capabilities.** Group commands by filesystem, shell, runtime and session. Each entry opens its description, parameters, current Lisp source and recent calls. Source on a historical row always opens at the revision recorded on that call. Refresh the catalog after activation. When a change request fails to compile, show the diagnostic and the still-active revision.

**History.** Provide a chronological command list, most recent first, with session, command/capability, status and text filters. Selecting a result opens its details and a link to its conversation turn. Keep command history readable independently of the chat transcript.

Use a single column on small screens, with Conversation, Capabilities and History as keyboard-accessible views. On wide screens an inspector can sit beside the timeline. Use a system font and monospace for code. Preserve focus, expansion, text selection and scroll position while streaming. Batch text updates once per animation frame. Follow the tail only while the reader is already at the bottom. Use native buttons and disclosure elements, visible focus styles, status text alongside color and reduced-motion support.

## Local HTTP contract

The following paths are relative to the loopback origin. Use JSON for requests, snapshots and errors. Public IDs are opaque strings except for the increasing integer event cursor.

| Method and path | Request or response |
| --- | --- |
| `GET /api/session` | Current session ID, revision, model, ordered timeline, task states and `cursor` from one consistent snapshot. Include accumulated partial text and running calls. Results and diffs longer than 2,048 characters are left out of tool rows, which then carry `details_omitted: true`. Optional `session_id` selects an archived session when following a history link. |
| `POST /api/prompts` | Body contains `session_id`, client-generated `submission_id`, `mode` (`chat` or `change`) and `text`. Return 202 with `turn_id`, `task_id`, status. A duplicate submission returns the original IDs. |
| `POST /api/tasks/<id>/stop` | Request cancellation. Stop at the earliest safe point, terminate an owned provider/process child when applicable and report its outcome. Preserve completed effects. |
| `GET /api/events?after=<cursor>` | SSE replay after cursor, then live events. On native reconnect use `Last-Event-ID` in preference to the initial query. |
| `GET /api/capabilities` | Current revision and groups of public definitions, including names, descriptions, schemas and source references. |
| `GET /api/history` | Page of calls and a pagination cursor. Accept filters `session_id`, `capability`, `command`, `status`, `q` and `before`. |
| `GET /api/calls/<id>` | One tool call's full row: arguments, result, diff, status, timing, session and turn IDs. Optional `turn_id` and `task_id` disambiguate call IDs reused across turns. The browser loads it when an omitted card is opened. |
| `GET /api/source?revision=<rev>&path=<path>` | Read one tracked source file from the specified revision with line numbers or line offsets. |
| `GET /api/revisions/<rev>` | Revision, parent, summary and changed paths with their diffs. |

Bind to `127.0.0.1` by default. Validate the Host against the bound local origin, require the same Origin for browser mutations, require JSON and keep cross-origin access disabled. Serve the three asset routes explicitly. Resolve source lookups through revision manifests. Parse request lengths in bytes and bound headers, bodies and read time. Use ordinary HTTP errors with a short JSON message. A busy change slot can return 409 with the running task ID. Queue normal follow-ups behind the current foreground turn.

## Events and reconnection

The current chat timeline uses this feed for prompts, reply chunks, completed replies and request failures. The snapshot carries partial text under the same message ID as subsequent chunks. The browser renders accumulated Markdown for the changed reply at most once per animation frame rather than polling or rebuilding the timeline. Reconnecting to the same journal resumes from the browser's last received ID.

Use one ordered public event feed. Every frame has an integer SSE `id`, an `event` name, and one JSON `data` object. The payload carries `session_id`, `task_id` and `turn_id` where applicable. Name the important events `prompt.accepted`, `assistant.delta`, `assistant.completed`, `command.started`, `command.finished`, `revision.activated`, `revision.failed` and `task.status`. Include a stable message or call ID for DOM updates. A finish event identifies the revision that executed the command. For example:

```text
id: 42
event: command.finished
data: {"session_id":"s1","task_id":"t2","turn_id":"u5","call_id":"c9","command":"replace_lines","revision":"r3","status":"ok","elapsed_ms":8,"path":"src/editor.lisp"}

```

On page load, render the session snapshot, then subscribe after its cursor. Replay and live delivery must have no gap. One simple server implementation journals batches of text deltas and tails events by ID, using a condition variable to wake readers. Skip internal records in the browser projection. The client ignores already applied IDs and fetches a fresh snapshot if a cursor expires. Send SSE heartbeat comments while idle. A browser disconnect releases only that subscriber. It leaves the agent and running tasks alive.

Render model replies with raw HTML disabled. Links can use HTTP, HTTPS or `mailto`; images render only as alt text so replies cannot initiate external requests. Render prompts, errors, tool output, filenames and diffs as text. Only expose the browser projection of a record. Provider credentials, raw authorization headers and provider-only continuation fields have no UI representation.
