# Agent instructions

## Decide every change against the core idea

Infinity is a minimal self-bootstrapping core that grows its own capabilities from the goals it is given; see [Core idea](README.md#core-idea). Before any change:

- Change the bootstrap from outside only: crashes, unrecoverable states, anything that keeps Infinity from repairing or extending itself, and the minimal core itself (evaluating code; reading, writing and deleting files; the model loop; validation, rollback, recovery, timeouts, cancellation and the journal).
- Do not add capabilities, tools or task-solving advice to the body or its prompt. Give Infinity a goal that needs the capability instead.
- Never tell Infinity how to reach a goal: no preferred language, tool or approach, not even as a hint. Its prompt states facts about its situation, not advice.
- Benchmarks, graders and baselines are its environment. Improving them from outside is fine.
- If a requested change conflicts with this, say so before making it.

## Commit and push completed work

For every completed task that changes repository files, run the relevant checks, review the diff, and stage only the changes for that task. Create a commit with a descriptive message and push it before reporting completion.

Use the working branch's configured upstream unless the user specifies a different target. If the branch has no upstream, publish it to the same branch name on `origin` and set the upstream.

Report the commit hash and push result in the final response. If the push fails, keep the local commit and report what prevented the push.
