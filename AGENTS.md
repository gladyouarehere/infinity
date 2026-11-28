# Agent instructions

## Commit and push completed work

For every completed task that changes repository files, run the relevant checks, review the diff, and stage only the changes for that task. Create a commit with a descriptive message and push it before reporting completion.

Use the working branch's configured upstream unless the user specifies a different target. If the branch has no upstream, publish it to the same branch name on `origin` and set the upstream.

Report the commit hash and push result in the final response. If the push fails, keep the local commit and report what prevented the push.
