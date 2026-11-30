# OpenRouter transport

## Configuration and ownership

Use `POST https://openrouter.ai/api/v1/chat/completions` from the Lisp server. Select `deepseek/deepseek-v4.1-flash-1017` unless the builder supplies `OPENROUTER_MODEL`. Pass `OPENROUTER_API_KEY` in the Bearer authorization header. Keep the model ID in the request record so historical turns remain attributable after configuration changes. [Model](https://openrouter.ai/deepseek/deepseek-v4.1-flash-1017) · [Chat completions API](https://openrouter.ai/docs/api/api-reference/chat/send-chat-completion-request)

Read the two named settings from environment variables or the project-root `.env`. The file accepts blank lines, full-line comments and `KEY=value`, splitting at the first equals sign and removing one matching pair of surrounding quotes. Treat values as text. Stop startup with an actionable error when no usable key is configured.

The server starts curl with explicit arguments, disables automatic curl config, uses verified HTTPS and sets connection and overall timeouts. It sends the authorization header and JSON body through curl's private config pipe; the key is not passed in process arguments or returned to the UI. HTTP status is checked before decoding SSE. Raw provider error bodies are not surfaced.

Every OpenRouter request from the orchestrator and from subagents carries the Infinity session ID as top-level `session_id`. OpenRouter uses it as the sticky-routing key: after the first successful call, later calls for the same model stay on the same upstream, so its prompt cache stays warm. Without `session_id`, stickiness starts only after the first observed cache hit. Subagents share the orchestrator's session ID, so parallel children land on the same upstream. [Sticky routing](https://openrouter.ai/docs/guides/best-practices/prompt-caching#provider-sticky-routing)

`openrouter-provider-object` builds the `provider` field. The string routings `price` and `throughput` send `provider.sort`. A routing object may set `only` (a list of upstream slugs), `allow_fallbacks` and `sort`; `only` defaults `allow_fallbacks` to `false`. Other provider options are dropped.

## Tool-enabled model rounds

1. Capture the active revision and the current task's messages. Build the system message in editable Lisp. Explain the workspace, available commands, exact-edit semantics, and how to activate edited source. Derive OpenAI/OpenRouter function tool definitions (`infinity_<name>`) from the live command registry scoped to `:orchestrator` or `:all` (including dynamic `defcommand` extensions).
2. Send `model`, `messages`, `tools`, `stream: true` and `tool_choice: "auto"` for OpenRouter models that support native tools (skipping `tools` and falling back to the `[[name]]{...}` text protocol only when the OpenRouter model catalog explicitly reports `supported_parameters` without `"tools"`). Add `session_id` and the `provider` routing object described above. The transport boundary takes a request object and yields the same events for a real or scripted response.
3. Decode incremental UTF-8 and SSE frames. Honor blank-line event boundaries and ignore heartbeat comments. Assemble visible `delta.content` into one assistant message while publishing text deltas to the browser. Aggregate `delta.tool_calls` by call index/ID across chunks (IDs, names and argument strings may arrive in separate chunks), and merge `delta.reasoning_details` (preserving `reasoning.text` + signatures, `reasoning.summary`, and distinct `reasoning.encrypted` blocks) or fallback `delta.reasoning_content`/`delta.reasoning`. Emit `:progress` on non-text chunks so subagent idle timers do not expire during thinking or large tool calls. Treat `[DONE]` as a transport marker. [Streaming guide](https://openrouter.ai/docs/api/reference/streaming)
4. On a successfully completed tool-call response, append the assistant message including its call IDs, original argument strings, and preserved `reasoning_details` (or fallback reasoning field) for the next request. Decode and validate complete arguments against the live command registry, stripping top-level `null` optional fields. Invoke valid calls once in returned order under `*tool-call-limit*` and journal each execution. Append one `role: "tool"` message per call, with the matching `tool_call_id` and a string containing the serialized JSON result. Represent malformed arguments and unknown/out-of-scope commands as structured tool error JSON when the call ID is usable. [Tool calling guide](https://openrouter.ai/docs/guides/features/tool-calling) · [Model continuation guidance](https://openrouter.ai/deepseek/deepseek-v4.1-flash-1017)
5. After the batch, refresh tool definitions from the live command registry before the follow-up request so newly activated `defcommand` tools are immediately callable. A final assistant response completes the task. An interrupted stream, malformed call envelope (missing ID or name), or `length`/`error`/`content_filter` finish yields a failed round and executes zero partial calls.

For example, after a response requesting a read, the tail of the next request's message list could contain these two items. Include the earlier conversation and the current tool definitions in the actual request.

```json
[
  {"role":"assistant","content":null,"tool_calls":[{"id":"call_7","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"src/editor.lisp\",\"start\":1,\"end\":3}"}}]},
  {"role":"tool","tool_call_id":"call_7","content":"{\"ok\":true,\"path\":\"src/editor.lisp\",\"version\":\"file-18\",\"text\":\"(defun editor-version () 1)\\n\",\"truncated\":false}"}
]
```

## Failure and cost visibility

The current text transport distinguishes HTTP failures, in-stream errors and incomplete responses. Errors end the turn without taking the server down. The tool-enabled loop should also surface cancellation and offer explicit retries; it must never concatenate partial text with a new attempt or run tools from a failed one.

Every OpenRouter request sets `stream_options.include_usage`. The stream reader emits each usage chunk as a `:usage` event with the generation ID and upstream provider. `run-model-step` journals one `model.usage` event per provider call, including subagent calls, with model, upstream, generation ID and OpenRouter's usage object. The turn's `assistant.completed` or failed `task.status` carries the summed `usage` (reported calls, prompt, cached, completion and reasoning tokens, cost), and `infinity_lisp` `status` reports the sum since boot. `model.usage` is not streamed to the browser or desktop clients. Use synthetic response streams for automated tests and reserve live API usage for a short smoke test with an explicitly configured key.
