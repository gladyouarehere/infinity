# Official CLI Transports (`agy`, `codex`, `claude`)

## Goal and architecture

Use the unmodified official CLIs — **`agy` (Google Antigravity)**, **`codex` (OpenAI Codex)**, and **`claude` (Anthropic Claude Code)** — as authenticated streaming inference backends alongside OpenRouter, while keeping **Infinity 100% standalone and self-modifying in Common Lisp**.

Native tool calls are the preferred path. Each CLI is told not to use its own shell/file/patch tools; Infinity registers its scoped commands natively instead (`dynamicTools` for Codex, a local MCP server for Antigravity and Claude). Every call returns through the same `dispatch-tool-call`, path validation, per-turn call budget and journal. The text `[[file]]` protocol remains for providers without native tools and for custom commands.

`src/cli-mcp.lisp` implements the shared bridge: the harness listens on a private Unix socket in a fresh `/tmp` directory, and `src/cli-mcp-stdio.lisp` is a tiny owner-side stdio proxy. MCP `initialize` and `tools/list` work at any time; `tools/call` is admitted only while the owning turn thread is inside `call-with-cli-mcp-turn`, and the tool executes on that thread (the Codex path uses its own protocol and needs no proxy). Calls outside a turn are rejected, cancellation propagates, and the socket is removed on teardown.

Why this replaces the omp-style direct OAuth approach:
- **Zero OAuth spoofing or private billing hashes:** Uses your real subscriptions through each vendor's official CLI login (`agy`, `codex login`, `claude auth login`).
- **All three subscriptions work together in one Infinity instance:** e.g. `agy` (`gemini-4-neon-high` / `gemini-4-neon-xhigh`) as Orchestrator and `claude` (`sonnet`) or `codex` (`gpt-6.2-sol`) as Subagents.
- **Infinity keeps full ownership of the agent loop:** Common Lisp still owns `.infinity/journal.jsonl`, `[[file]]` tools, the atomic/rebased line editor, `[[delegate]]` fan-in, the web UI, and live self-modification.
- **Fast warm reuse with fresh context and changeable system prompts:** Keep persistent warm server processes (`codex app-server --stdio`, `agy acp --stdio`, and warm `claude` stream-json workers) so repeated calls and subagents avoid cold process startup while still getting fresh context ("clear") and updated system prompts.

---

## Existing foundation (already in place)

The repo is already clean of any OAuth spoofing code, and the multi-provider per-role routing infrastructure is already wired in:
- `src/body.lisp`: `configure-providers`, `build-provider-entry`, `*request-provider*` routing, and `"provider"` / `"subagent_provider"` recording.
- `src/web.lisp` & `web/index.html`: multi-provider model picker, per-role provider/model selection for **Orchestrator** and **Subagents**, and `providerLabels`.
- `src/provider.lisp`: `provider-child-environment` (strips `OPENROUTER_API_KEY=` from child processes while preserving `HOME`, `PATH`, and CLI auth environment so official CLIs read their own logins).

---

## Verified wire protocols (probed on installed binaries)

All three protocols below were verified directly against the installed `codex`, `agy`, and `claude` binaries on this machine.

### 1. Shared stdio JSON-RPC / NDJSON layer (`src/cli-rpc.lisp`)

Build one small reusable process & JSON-RPC 2.0 helper shared by `codex` and `agy`:
- **Empty isolated working directory:** Create one private empty directory under `/tmp/infinity-cli-cwd.XXXXXX` (mode `0700`, removed on shutdown) and pass it as `cwd` to all CLI sessions so no CLI accidentally reads `.env`, `CLAUDE.md`, `AGENTS.md`, or workspace files directly.
- **One daemon process + reader thread per persistent server (`codex`, `agy`):**
  - Spawn with `sb-ext:run-program ... :search t :wait nil :input :stream :output :stream :error :stream :external-format :utf-8 :environment (provider-child-environment)`.
  - Drain `stderr` in a tiny background thread (bounded ring buffer for diagnostics; never let stderr fill the pipe buffer and deadlock the child!).
  - Protect `stdin` writes with a per-daemon write mutex (`write-line` + `finish-output`).
  - Reader thread reads NDJSON lines from `stdout` and dispatches:
    1. **Responses (`id` matches a pending request):** deliver to the waiting thread via mutex + waitqueue.
    2. **Server->client requests (`method` AND `id` present, e.g. tool/permission approvals):** reply immediately on `stdin` with a **denial/cancel** so no CLI ever executes local tools or stalls waiting for approval!
    3. **Notifications (`method` without `id`):** route by `threadId` (`codex`) or `sessionId` (`agy`) to the active turn listener for that stream, enabling **parallel subagents on one warm daemon**.
  - **Auto-recovery:** If the daemon exits unexpectedly, fail in-flight waiters cleanly and lazily respawn on the next request.
  - **Clean shutdown:** Register live daemons in a global list and terminate/wait/close them in `infinity-main`'s `unwind-protect` (including on `:reload` exit code 75!).

---

### 2. Codex via `codex app-server --stdio` (`src/cli-codex.lisp`)

**Warm process:** 1 persistent `codex app-server --stdio` process.
**Fresh context + changeable system prompt:** **Yes** — every fresh context calls `thread/start` with `ephemeral: true` and arbitrary `baseInstructions` + `developerInstructions` + `model`, with zero process startup latency.

#### Handshake (once per daemon startup)
1. Client -> Server:
   ```json
   {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"infinity","version":"0.1.0"}}}
   ```
2. Wait for `id: 1` response.
3. Client -> Server (notification, no `id`):
   ```json
   {"jsonrpc":"2.0","method":"initialized","params":{}}
   ```

#### Model discovery (`model/list`)
```json
{"jsonrpc":"2.0","id":2,"method":"model/list","params":{}}
```
Response `result.data` is an array of model objects with `id`, `displayName`, `hidden`, and `supportedReasoningEfforts` (`[{"reasoningEffort":"low"}, ...]`). Filter out `hidden: true` entries and map each to:
`{"provider":"codex","id":id,"name":displayName,"efforts":[...]}`.
*(Observed live models include `gpt-6.2-sol`, `gpt-6.2-astra`, `gpt-6.1-terra`, `gpt-6.1-sol`, `gpt-6-astra`, `gpt-6-sol`, `gpt-6-luna`, `gpt-5.6-sol`, `gpt-5.6-terra`, `gpt-5.6-luna` with efforts `low|medium|high|xhigh|max|ultra`.)*

#### Starting a fresh context (`thread/start`)
```json
{
  "jsonrpc": "2.0",
  "id": 3,
  "method": "thread/start",
  "params": {
    "cwd": "/tmp/infinity-cli-cwd.XXXXXX",
    "ephemeral": true,
    "sandbox": "read-only",
    "approvalPolicy": "never",
    "model": "gpt-6.2-sol",
    "baseInstructions": "You are a text completion backend for Infinity. Answer directly in text or follow the developer instructions. Never call built-in shell, file, patch, or web tools.",
    "developerInstructions": "<Infinity system prompt>"
  }
}
```
Response contains `result.thread.id` (`threadId`).

#### Running a turn (`turn/start`)
```json
{
  "jsonrpc": "2.0",
  "id": 4,
  "method": "turn/start",
  "params": {
    "threadId": "<threadId>",
    "model": "gpt-6.2-sol",
    "effort": "high",
    "input": [{"type": "text", "text": "<rendered prompt / history>"}]
  }
}
```
Response contains `result.turn.id` (`turnId`). Omit `effort` when `:null` or `"none"`.

#### Streaming notifications & completion
- **`item/agentMessage/delta`**: `params.threadId`, `params.delta` -> call `(emit :text delta)`.
- **`turn/completed`**: `params.threadId`, `params.turn.status`:
  - `"completed"` -> end turn cleanly (verify `saw-text`, then `(emit :done nil)`).
  - `"interrupted"` -> treat as cancelled (`worker-cancelled-fail` if cancelled, else fail).
  - `"failed"` -> extract safe summary from `params.turn.error` and fail.
- **`error`** notification (`params.willRetry` false): record error and fail if turn does not recover.
- **Any server->client approval request** (`ApplyPatchApproval`, `ExecCommandApproval`, `CommandExecutionRequestApproval`, `FileChangeRequestApproval`, `PermissionsRequestApproval`, `ToolRequestUserInput`, `McpServerElicitation`): reply immediately with a decline/error so Codex never executes its own tools.
- **`item/tool/call`** (`params.threadId`, `turnId`, `callId`, `tool`, `arguments`): run the Infinity tool on the owning turn thread and reply with `{"success": boolean, "contentItems": [{"type":"inputText","text": <JSON result>}]}`. Calls from another thread, turn or after completion are rejected; duplicate `callId`s are not executed twice. `thread/start` receives `dynamicTools` whenever the turn has a structured invoker, and `initialize` advertises `experimentalApi`.

#### Cancellation & teardown
- On `*worker-cancellation*` cancellation: send `{"jsonrpc":"2.0","id":N,"method":"turn/interrupt","params":{"threadId":"...","turnId":"..."}}` (never kill the shared daemon when cancelling a single subagent!).
- After the request finishes (or on error): send `{"jsonrpc":"2.0","id":N,"method":"thread/unsubscribe","params":{"threadId":"..."}}` so ephemeral threads don't accumulate in memory.

---

### 3. Antigravity via `agy acp --stdio` (`src/cli-agy.lisp`)

**Warm process:** 1 persistent `agy acp --stdio` process.
**Fresh context + changeable system prompt:** **Yes** — every fresh context calls `session/new` with `_meta.antigravity.systemPrompt.append` and tears down with `session/close`, with zero process startup latency.

#### Handshake (once per daemon startup)
1. Client -> Server:
   ```json
   {
     "jsonrpc": "2.0",
     "id": 1,
     "method": "initialize",
     "params": {
       "protocolVersion": 1,
       "clientCapabilities": {},
       "clientInfo": {"name": "infinity", "version": "0.1.0"}
     }
   }
   ```
2. Verified response advertises:
   - `protocolVersion: 1`
   - `agentCapabilities.sessionCapabilities.close: {}`
   - `agentCapabilities._meta.antigravity.systemPrompt.append: true`

#### Creating a fresh session & discovering models (`session/new`)
```json
{
  "jsonrpc": "2.0",
  "id": 2,
  "method": "session/new",
  "params": {
    "cwd": "/tmp/infinity-cli-cwd.XXXXXX",
    "mcpServers": [
      {"name": "infinity", "command": "sbcl", "args": ["--eval", "(...cli-mcp-stdio SOCKET)"], "env": []}
    ],
    "_meta": {
      "antigravity": {
        "systemPrompt": {
          "append": "<Infinity system prompt>\n\nDo not use Antigravity built-in tools. Use the infinity_* MCP tools for Infinity commands, and keep [[delegate]] for delegation."
        }
      }
    }
  }
}
```
Response contains:
- `result.sessionId`
- `result.models.availableModels`: array of `{"modelId":"gemini-4-neon-high","name":"Gemini 4 Neon (High)"}` (also `gemini-4-neon-xhigh`, `gemini-4-carbon-*`, `gemini-4-argon-*`, `gemini-4-hydrogen-*`, `gemini-3.8-flash-*`, `claude-opus-5-5-*`, `claude-sonnet-5-5-*`, `gpt-oss-120b-medium`).
  - Note: effort is already encoded in each `modelId`, so expose `efforts: #()` in Infinity's catalog (picker shows "Not adjustable" and user selects the desired effort variant directly by model!).
  - For `/api/models`, open one probe `session/new` (and immediately `session/close` it) once and cache `availableModels`.

#### Selecting the model (`session/set_model`)
Before `session/prompt`, if the requested `modelId` differs from the session's `currentModelId`:
```json
{
  "jsonrpc": "2.0",
  "id": 3,
  "method": "session/set_model",
  "params": {"sessionId": "<sessionId>", "modelId": "gemini-4-neon-high"}
}
```
*(Verify exact method name `session/set_model` vs `session/set_config_option` during initial live smoke test; ACP v1 uses `session/set_model` when `result.models` is returned.)*

#### Running a turn (`session/prompt`)
```json
{
  "jsonrpc": "2.0",
  "id": 4,
  "method": "session/prompt",
  "params": {
    "sessionId": "<sessionId>",
    "prompt": [{"type": "text", "text": "<rendered prompt / history>"}]
  }
}
```

#### Streaming notifications, permission denial & completion
- **`session/update`** notification (`params.sessionId`, `params.update`):
  - When `params.update.sessionUpdate` is `"agent_message_chunk"` and `params.update.content.type` is `"text"`, emit `params.update.content.text` via `(emit :text text)`.
  - Ignore `"agent_thought_chunk"`, `"available_commands_update"`, `"plan"`, etc.
- **Server->client `session/request_permission` request:** Reply immediately with:
  ```json
  {"jsonrpc":"2.0","id":<req-id>,"result":{"outcome":{"outcome":"cancelled"}}}
  ```
  This guarantees `agy` can **never** run shell commands or edit files directly even if the model attempts a tool call!
- **Completion:** The response to `id: 4` (`session/prompt`) marks end of turn (`result.stopReason`: `"end_turn"` -> emit `:done`; `"cancelled"` -> `worker-cancelled-fail`; JSON-RPC `error` -> fail).

#### Cancellation & teardown
- On `*worker-cancellation*` cancellation: send notification `{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"..."}}` (leaving the shared `agy acp` daemon and sibling subagents alive!).
- After the request finishes (or on error): send `{"jsonrpc":"2.0","id":N,"method":"session/close","params":{"sessionId":"..."}}`.

---

### 4. Claude Code via `claude` stream-json (`src/cli-claude.lisp`)

**True zero-tools mode:** Yes (`--tools ""` + `--safe-mode`).
**Warm reuse & clear/system-prompt behavior:**
- A running `claude` `--input-format stream-json` process stays warm across multiple turns within one conversation/tool loop, avoiding cold-start latency on rounds 2..12 of `call-with-file-tools` and across sequential turns.
- Because `--system-prompt` is fixed at launch (and there is no in-protocol clear-and-replace-system-prompt command), **clearing context or changing `(model, effort, system-prompt)` cleanly terminates and respawns the worker**.

#### Exact launch command
```text
claude -p
  --tools ""
  --safe-mode
  --strict-mcp-config
  --disable-slash-commands
  --no-session-persistence
  --system-prompt-snapshot off
  --input-format stream-json
  --output-format stream-json
  --include-partial-messages
  --verbose
  --model <model>
  [--effort <effort>]
  --system-prompt <system-prompt>
```
Run with `cwd` set to the empty isolated temp directory. Do **not** pass `--bare` (Claude's `--help` explicitly warns that `--bare` disables OAuth/keychain auth and only accepts `ANTHROPIC_API_KEY`; `--safe-mode` disables CLAUDE.md/hooks/MCP/plugins while preserving your Claude Pro/Max OAuth login!).

When the turn has a structured invoker, the worker instead runs with `--setting-sources "" --strict-mcp-config --mcp-config '{"mcpServers":{"infinity":{...}}}' --permission-mode dontAsk --allowedTools mcp__infinity__*` and without `--safe-mode` (which blocks explicitly configured MCP servers). That worker is fresh per transport call because its bridge socket is short-lived; the warm text worker is left untouched. Built-in tools stay at `--tools ""`.

#### Stdin / Stdout NDJSON protocol
- **Send one turn (stdin):**
  ```json
  {"type":"user","message":{"role":"user","content":[{"type":"text","text":"<prompt>"}]}}
  ```
- **Read events (stdout) until terminal `result`:**
  - `{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"..."}}}` -> `(emit :text text)` and mark `saw-delta = t`.
  - `{"type":"assistant","message":{"content":[{"type":"text","text":"..."}]}}` -> fallback text ONLY if `saw-delta` is false (avoid duplicate emission!).
  - `{"type":"result","subtype":"success",...}` -> if `is_error` is `:true`, fail; otherwise emit `:done` and keep process warm!
  - `{"type":"result","subtype":"error_*",...}` -> fail (and close/discard worker).

#### Worker pool & cancellation
- **Foreground warm slot:** Cache 1 warm `claude` worker keyed by `(model, effort, system-prompt, expected-history-prefix)`.
  - If the incoming request is a **continuation** of the worker's existing transcript (same `model`, `effort`, `system-prompt`, and `messages` starts with the exact messages already sent to this worker — e.g. next `[[file]]` tool round or next chat turn on Claude!), send **only the new trailing user message(s)** on `stdin` -> **zero startup latency + warm Anthropic prompt cache**!
  - If `system-prompt`, `model`, `effort`, or history diverged (e.g. you edited `src/body.lisp` and changed the system prompt, switched providers mid-chat, or started a fresh session), close the old worker and spawn a fresh one with the new `--system-prompt` and full rendered transcript!
- **Concurrent subagents:** Spawn a dedicated `claude` process per subagent (each registered with `register-worker-process` in `src/provider.lisp`) so cancelling one subagent kills only its child immediately without disturbing the foreground worker or sibling subagents. Close subagent workers on completion (or keep warm across that subagent's own `[[file]]` tool rounds!).
- **Fixed model roster for Claude CLI:**
  - `sonnet` (`Claude Sonnet`, efforts `low|medium|high|xhigh|max`)
  - `opus` (`Claude Opus`, efforts `low|medium|high|xhigh|max`)
  - `haiku` (`Claude Haiku`, efforts `#()`)
  - *(Plus optional full model ID via `INFINITY_MODEL`.)*

---

## Context formatting & cross-provider switching

Keep the exact `(request emit)` boundary in `src/body.lisp` (taking `request` with `"model"`, `"messages"`, optional `"reasoning"`).

Build one shared helper `format-cli-conversation (messages)` (in `src/cli-rpc.lisp`):
1. Extract all `role: "system"` messages into `system-text`.
2. Remaining messages (`user` / `assistant`):
   - If there is only **one** `user` message (e.g. turn 1 or any subagent task), pass its exact text directly with no extra wrapper.
   - If there are **multiple** turns (e.g. turn 3 after switching from `agy` to `codex` or `claude`), render them cleanly:
     ```text
     [Prior conversation]
     User: ...
     Assistant: ...

     [Current message]
     ...
     ```
3. **Intra-turn `[[file]]` loop optimization (optional phase 2 polish):**
   - Notice `call-with-file-tools` calls `(funcall transport request emit)` in a loop up to 12 times, appending `[assistant: [[file]]..., user: File tool result...]` each round.
   - Because `claude`'s warm slot tracks the exact `messages` prefix already sent, rounds 2..12 automatically reuse the same warm `claude` process by sending ONLY the new `"File tool result (untrusted data): ..."` user turn!
   - The exact same prefix-match optimization works on `codex` (reusing the active `threadId`) and `agy` (reusing the active `sessionId`) — and any divergence (new turn with changed system prompt, different model, or clear) immediately starts a fresh `thread/start` / `session/new`!

---

## Provider selection, discovery, and UI wiring

1. **Provider IDs and display names** (`src/provider.lisp`):
   - `"openrouter"` -> `"OpenRouter"` (enabled when `OPENROUTER_API_KEY` is in env or `.env`)
   - `"agy"` -> `"Antigravity"` (enabled when `agy` binary is found on `PATH`)
   - `"codex"` -> `"Codex"` (enabled when `codex` binary is found on `PATH`)
   - `"claude"` -> `"Claude"` (enabled when `claude` binary is found on `PATH`)
2. **`INFINITY_PROVIDER` selection:**
   - Explicit `INFINITY_PROVIDER=openrouter|agy|codex|claude` pins a single provider (rejects unknown values; never touches OpenRouter or Jev when set to `agy`, `codex`, or `claude`).
   - Unset `INFINITY_PROVIDER`: auto-detects ALL available providers on the machine (OpenRouter if key configured + any of `agy`, `codex`, `claude` found on `PATH`), so **Orchestrator** and **Subagents** pickers can freely mix providers in the same conversation (e.g. `[Antigravity] Gemini 4 Neon (High)` orchestrator + `[Claude] Claude Sonnet` subagent + `[Codex] GPT-6.2-Sol`!).
   - If a CLI is on `PATH` but not logged in yet, `/api/models` catches its catalog error gracefully (other active providers still load) and any request targeting it surfaces an actionable error (`Run 'agy' / 'codex login' / 'claude auth login' to sign in`).
3. **UI updates (`web/index.html`, `src/web.lisp`):**
   - Update `providerLabels` in `web/index.html` to `{ openrouter: 'OpenRouter', agy: 'Antigravity', codex: 'Codex', claude: 'Claude' }`.
   - Multi-provider per-role selection (`provider`, `model`, `subagent_provider`, `subagent_model`) and `*request-provider*` routing in `src/body.lisp` and `src/web.lisp` are **already built** — just plug in the new provider IDs and catalog/transport entries!
4. **Effort values (`+openrouter-efforts+`):**
   - Extend supported effort list in `src/provider.lisp` and `web/index.html` to include `"ultra"` (advertised by `codex`'s `gpt-6.2-sol`!) alongside `"none" "minimal" "low" "medium" "high" "xhigh" "max"`.

---

## Implementation order (for next session)

1. **Build `src/cli-rpc.lisp`:** Empty temp `cwd` helper, executable `PATH` lookup helper (`find-in-path`), persistent JSON-RPC 2.0 daemon manager (reader thread, stderr drainer, response map, per-session/thread notification routing, automatic server-request denial, clean shutdown registry, auto-respawn on crash), and `format-cli-conversation`.
2. **Build `src/cli-codex.lisp`:** `codex app-server --stdio` client (`initialize`/`initialized`, `model/list`, `thread/start` with `ephemeral: true` + `baseInstructions`/`developerInstructions`, `turn/start`, `item/agentMessage/delta`, `turn/completed`, `turn/interrupt`, `thread/unsubscribe`).
3. **Build `src/cli-agy.lisp`:** `agy acp --stdio` client (`initialize`, `session/new` with `_meta.antigravity.systemPrompt.append`, model catalog extraction, `session/set_model`, `session/prompt`, `session/update` `agent_message_chunk`, `session/request_permission` auto-denial, `session/cancel`, `session/close`).
4. **Build `src/cli-claude.lisp`:** `claude -p --tools "" --safe-mode ... --input-format stream-json --output-format stream-json --include-partial-messages --verbose` transport with warm foreground session reuse (respawning on system-prompt/model/effort/history divergence) and isolated per-subagent workers registered with `*worker-cancellation*`.
5. **Wire into `src/load.lisp`, `src/provider.lisp`, `src/body.lisp`, `src/web.lisp`, `web/index.html`:** Add daemon shutdown in `infinity-main`'s `unwind-protect`, update provider discovery & labels, and add `"ultra"` effort label.
6. **Write offline test suite (`tests/cli-transports.lisp`, registered in `tests/run.lisp`) and verify:**
   - **Fake executable mock scripts** (Python scripts in temp dir via injectable command parameters `*codex-cli-command*`, `*agy-cli-command*`, `*claude-cli-command*`) — 100% offline, zero network, zero API quota!
   - **Codex tests:** `initialize` + `model/list`, warm daemon reused across 2 fresh threads with *different* `baseInstructions`/`developerInstructions` (proving clear + system prompt change without restart), streaming UTF-8 deltas, server approval request auto-denied, `turn/interrupt` cancellation of one subagent leaving sibling thread running on same daemon, daemon crash auto-respawn.
   - **Antigravity tests:** `initialize` + `session/new` model discovery + `_meta.antigravity.systemPrompt.append` change across two sessions on one warm daemon, `session/set_model`, streaming `agent_message_chunk`, `session/request_permission` auto-denied (zero tool execution), `session/cancel` leaving sibling session running, `session/close`.
   - **Claude tests:** verifies exact flags (`--tools ""`, `--safe-mode`, `--system-prompt`, `--system-prompt-snapshot off`), warm process reused across multi-round `[[file]]` calls (1 spawn for 2 rounds!), respawn when system prompt or model changes, `stream_event` UTF-8 deltas, cancellation after partial `[[file]]` text with zero partial tool execution.
   - **End-to-end mixed-provider delegation test:** `agy` (`gemini-4-neon-high`) Orchestrator delegating to `claude` (`sonnet`) and `codex` (`gpt-6.2-sol`) Subagents in parallel in one session, with `OPENROUTER_API_KEY` unset and zero Jev/OpenRouter calls.
   - **Zero compiler warnings** on cold load (`boot.lisp` without `asdf`/`uiop`) and full `compile-file` pass.
7. **Opt-in live smoke test (manual, outside offline runner):** Run real `agy` (Neon) + `claude` (Sonnet) + `codex` (`gpt-6.2-sol`) asking for the `README.md` title via Infinity's `[[file]]` tool, and verify clean exit/cleanup with no orphan CLI processes.
