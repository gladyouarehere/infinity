# OpenRouter transport

## Configuration and ownership

Use `POST https://openrouter.ai/api/v1/chat/completions` from the Lisp server. Select `deepseek/deepseek-v4.1-flash-1017` unless the builder supplies `OPENROUTER_MODEL`. Pass `OPENROUTER_API_KEY` in the Bearer authorization header. Keep the model ID in the request record so historical turns remain attributable after configuration changes. [Model](https://openrouter.ai/deepseek/deepseek-v4.1-flash-1017) · [Chat completions API](https://openrouter.ai/docs/api/api-reference/chat/send-chat-completion-request)

Read the two named settings from environment variables or the project-root `.env`. The file accepts blank lines, full-line comments and `KEY=value`, splitting at the first equals sign and removing one matching pair of surrounding quotes. Treat values as text. Stop startup with an actionable error when no usable key is configured.

The server starts curl with explicit arguments, disables automatic curl config, uses verified HTTPS and sets connection and overall timeouts. It sends the authorization header and JSON body through curl's private config pipe; the key is not passed in process arguments or returned to the UI. HTTP status is checked before decoding SSE. Raw provider error bodies are not surfaced.

## Tool-enabled model rounds (planned)

1. Capture the active revision and the current task's messages. Build the system message in editable Lisp. Explain the workspace, available commands, exact-edit semantics, and how to activate edited source. Derive tool definitions from the captured command table. Include a short description, JSON object schema and required fields for each command.
2. Send `model`, `messages`, `tools`, `stream: true` and `tool_choice: "auto"`. Request providers that support the supplied parameters with `provider.require_parameters` where routing requires it. The transport boundary takes a request object and yields the same events for a real or scripted response.
3. Decode incremental UTF-8 and SSE frames. Honor blank-line event boundaries and ignore heartbeat comments. Assemble visible `delta.content` into one assistant message while publishing text deltas to the browser. Aggregate `delta.tool_calls` by choice and call index. IDs, names and argument strings may arrive in separate chunks. Treat `[DONE]` as a transport marker. [Streaming guide](https://openrouter.ai/docs/api/reference/streaming)
4. On a successfully completed tool-call response, persist the assistant message including its call IDs and original argument strings. Preserve provider-required continuation fields, including returned `reasoning_details`, in their provider format for the next request. Decode and validate complete arguments against the captured schemas. Invoke valid calls once in returned order. Append one `role: "tool"` message per call, with the matching `tool_call_id` and a string containing the serialized result. Represent malformed arguments and unknown commands as structured tool errors when the call ID is usable. [Tool calling guide](https://openrouter.ai/docs/guides/features/tool-calling) · [Model continuation guidance](https://openrouter.ai/deepseek/deepseek-v4.1-flash-1017)
5. After the batch, look up the active body again to construct the follow-up request. A final assistant response completes the task. Give each task a configurable maximum number of model rounds and a visible stop state if it exhausts the budget. An interrupted stream, malformed call envelope, or token-limit finish with incomplete arguments yields a failed round and executes zero partial calls.

For example, after a response requesting a read, the tail of the next request's message list could contain these two items. Include the earlier conversation and the current tool definitions in the actual request.

```json
[
  {"role":"assistant","content":null,"tool_calls":[{"id":"call_7","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"src/editor.lisp\",\"start\":1,\"end\":3}"}}]},
  {"role":"tool","tool_call_id":"call_7","content":"{\"ok\":true,\"path\":\"src/editor.lisp\",\"version\":\"file-18\",\"text\":\"(defun editor-version () 1)\\n\",\"truncated\":false}"}
]
```

## Failure and cost visibility

The current text transport distinguishes HTTP failures, in-stream errors and incomplete responses. Errors end the turn without taking the server down. The tool-enabled loop should also surface cancellation and offer explicit retries; it must never concatenate partial text with a new attempt or run tools from a failed one.

Record provider request ID and token usage when the tool-enabled loop needs them. Use synthetic response streams for automated tests and reserve live API usage for a short smoke test with an explicitly configured key.
