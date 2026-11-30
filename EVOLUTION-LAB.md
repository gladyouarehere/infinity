# Evolution lab strategy

**Question:** Can Infinity leave behind a body that a fresh descendant can use to solve new instances of a task more reliably or efficiently, without losing abilities it already had?

The body is the archived `src/` tree, not the model weights, the running process, its conversation, or its task outputs. The lab supplies goals and measures results; it does not write capabilities for Infinity or prescribe how to solve a task.

## What survives a generation

1. **Start from the champion.** The frozen seed is champion in round one. All growth organisms in a generation start from the same champion's source, with fresh workspaces and journals. The original seed remains a historical reference, not the opponent for every round.
2. **Grow independently.** Give the organisms a goal that requires an improvement, with the available evidence about the old body's behavior. They choose what to change. Only source that a fresh child inherits can affect selection. Logs, generated answers, credentials and journals are not part of the body.
3. **Freeze and compare.** Archive source snapshots by digest. Do not give copies of the same body extra attempts within a cohort. In a large population, use a cheap screening round to choose a finalist; confirm it on inputs the screen never used. For a small cohort, test every distinct challenger in the final comparison.
4. **Confirm on fresh children.** Start the challenger and the champion from their archived source in separate clean sandboxes. Use the same new inputs, model settings and limits. Test the target improvement and all retained skills. Choose the new champion only after the exact tested body clears the gate. If none qualifies, the champion remains unchanged. Clone the winner's source for the next generation, not its running state.
5. **Return the verdict.** Record the candidate and champion digests, task and trial IDs, correctness, time, usage, and the reason for the decision. Give Infinity measured failures or gains as a normal goal input, not as system-prompt advice. Retain unsuccessful candidates for inspection or repair.

## How we know a change helped

- **Test the behavior, not the implementation.** Changing source, registering a tool, or mentioning a tool in the reply is not a success criterion. An external grader checks the deliverable. A journal can show reuse, but a faster correct result can count even if the agent chose a different method. Use another workload when claiming a general capability rather than a task-specific improvement.
- **Keep three kinds of inputs separate.** Training examples can guide growth; screening inputs can rank candidates; final holdouts must be fresh and unavailable to growth. Give a failed candidate a separate reproducible example where possible, then grade its repair on new holdouts. Keep the grader and expected outputs outside the candidate's writable environment.
- **Keep old abilities.** A win on the current task cannot buy a failure on a previous one. Maintain a compact check for every retained skill rather than rerunning each historical growth session. Use direct checks when they really exercise the behavior, and fresh agent turns when finding and using a capability is part of the test. If one workflow depends on state from an earlier step, test that sequence in a single session as a separate case.
- **Parallelize correctness, not away the timing controls.** Independent checks can run in bounded parallelism from the same frozen snapshot. For latency, pair each challenger run with a champion run on the same fixture; alternate their order and control load, provider routing and other settings. Use repeated trials and record individual results. Do not promote on one fast run, missing provider evidence, or a broken grader.

## Failure and repair

A failed candidate never replaces the champion. Keep its draft and give Infinity the observed regression and access to the last good body for comparison. It chooses how to keep the gain and recover the lost behavior. The repaired source is a new candidate and must pass the same gate. This is regression repair, not retraining or replaying the evolutionary history.

If grading is interrupted, run the lab again with the same grading settings and without `--from-seed` or `--from-genome`. It resumes the archived cohort before growing anything. It keeps completed pairs, runs both sides of an unfinished pair again on the same input, and leaves interrupted artifacts separate. A pending generation counts toward `--generations`; the default one-generation run finishes grading and stops without needing Claude login.
A body that runs out of trial time fails that trial; only provider or relay errors before the deadline pause grading. A pause reports the failed attempt directory, whose `outcome.json` includes bounded tool errors when a trace is available. Diagnostic traces never affect the score.

Work may overlap grading, but a verdict belongs to exactly one frozen digest. Further edits are speculative until tested; they never inherit an earlier verdict. If a regression is discovered after promotion, use archived champions to identify the last good body and repair or restore it without replaying the lineage.

## Backup and rollback

- The local `.lab/archive/` keeps frozen bodies by ID. `./lab.sh --from-seed` restarts from the original core; `./lab.sh --from-genome g3-a --levels 5-reuse` selects a particular archived body. Both start a new lineage without deleting intervening generations. The lab verifies the source digest before using it. A non-seed body without current verification must pass the configured grading suite before it can replace the champion; an explicit rollback need not beat the current champion on time or cost.
- `python3 lab/lab.py archive seed g3-a` exports selected bodies to [`lab/genomes/`](lab/genomes/). Git stores one source tree per digest and a small record per ID. Review the exported source before committing and pushing: the exporter excludes journals, fixtures and credentials outside `src/`, but cannot detect a secret written into source. Only the committed exports survive loss of `.lab/`.
- A fresh checkout restores the frozen seed from the Git archive on first boot. `--from-genome` also imports the selected Git backup when it is absent locally. Neither operation overwrites a different local snapshot. An existing backup ID cannot be reused for different content.

To repair a nonwinner without promoting it, run `./lab.sh --levels 5-reuse --population 1 --repair g4-a --goals /path/to/goal.txt`. Put the last measured verdict and the desired outcome in the goal file, not held-out inputs or instructions on how to change the body. The draft starts with its own fresh context and still faces the saved champion. Add `--csv-holdout` to expand the same lineage with fresh CSV totals while retaining the log gate; then keep that flag on resume.

## Implementation status

- The lab uses one saved champion, initially the frozen seed. Each generation's distinct challengers face that champion on the same configured tasks. All candidate trials must pass. A challenger must solve more trials, cut cost by at least 10%, or cut time by at least 10% at no higher cost. An efficiency promotion also needs that gain on a majority of paired trials of at least one task, with at least two winning pairs. If several challengers qualify, the one with the most solved trials, then the lowest median cost, then the shortest median time on the shared inputs wins. The champion and paired reports survive lab restarts.
- Growth still uses the normal workspace and a Claude subscription login inside its container. Only `src/` is inherited, but it is not yet the only writable project tree. Grading uses the separate networkless OpenRouter sandbox; it does not mount the subscription or archive. See [launch and credential notes](README.md#evolution-lab).
- The scorer runs paired cases sequentially and tests configured skills, not a curriculum that accumulates them automatically. Log reuse and the optional CSV holdout generate fresh variants; CSV varies column order and includes quoted commas, escaped quotes, and CRLF. Widening the CSV gate retains the incumbent as the comparison body, not proof that it passes the wider gate. Reports retain bounded tool-call excerpts for diagnosis, not as trusted promotion evidence. Parallel correctness screening is still separate work.

Update this document when changing the experimental design or promotion rule. Put run-specific traces and numbers in the experiment report, not here.
