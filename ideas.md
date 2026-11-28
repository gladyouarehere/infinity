# User feature requests

Append each request as `- [ ]` with an observable completion criterion. After implementing and verifying it, change `[ ]` to `[x]` and keep the entry here.

- [x] **OpenRouter routing menu:** For the selected model, offer Balanced (omit `provider.sort`), Cheapest (`price`), and Fastest generation (`throughput`). Apply the selection to subsequent requests without changing models.
- [x] **Prices beside routing options:** Show estimated input and output USD per million tokens beside each option. For Cheapest and Fastest generation, show rates from the same candidate endpoint and name it; for Balanced, show ranges. If pricing is unavailable, say so rather than showing zero.
- [x] Search the full chat history for a word and navigate matches with Firefox-style shortcuts (Ctrl+F / F3, Enter / Shift+Enter, Esc).
- [x] Run independent orchestrator jobs in parallel, associate each report with its job, and evaluate the reports together.
- [ ] **Benchmark Infinity against real GitHub issues.** Extend the existing evaluation runner and paired comparison to run a fixed sample of 20 SWE-bench Verified issues on two harness revisions. Pin the model version, reasoning setting, and per-issue token budget, counting subagent calls. Grade each patch with the official tests and report issues solved, every issue that changed from pass to fail or fail to pass, and total cost per solved issue. [SWE-bench](https://www.swebench.com/SWE-bench/)
  - For changes to the editor or edit protocol, run a fixed subset of Aider Polyglot exercises and inspect failed edits alongside the test results. [Aider Polyglot](https://aider.chat/docs/leaderboards/)
  - For terminal workflows, run Terminal-Bench tasks and record resolution rate, cost, and token use for each model and harness revision. [Terminal-Bench](https://www.tbench.ai/)
  - Alongside the public scores, verify that Infinity can improve its editor mid-conversation, use the updated editor on the next edit, and retain the change after a cold restart.
