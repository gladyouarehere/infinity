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

## Tracks: autonomous runs

A track is one category of work, such as data processing, split into ordered levels. Each level adds a requirement rather than more volume or waiting: a task may still finish in seconds while asking for more. Short trials mean more generations per hour, so tracks contain no tasks that idle on slow I/O. Long-running workloads belong in a separate benchmark, not in the learning loop. Every level is a generator that writes fresh, small inputs for each trial and states the exact expected result, so holdouts never run out and nothing can be memorized.

The first track, `data`, has eleven levels. The last three were added after the first pilot, where the seed passed almost everything. Their difficulty for the current model is measured by the first checks that reach them:

| Level | New requirement |
|---|---|
| `log-counts` | Count log levels and users with errors |
| `csv-totals` | Aggregate a CSV with quoted fields and any column order |
| `csv-dirty` | Skip blank lines, normalize region names, reject invalid rows and report their line numbers |
| `join-orders` | Join two CSV files and report rows without a match |
| `nested-orders` | Aggregate nested JSON with discounts rounded down to whole cents |
| `sessions` | Order JSON Lines events in time and split them into sessions at gaps of more than 30 minutes |
| `validate-users` | Check records against stated rules and report each broken rule |
| `merge-contacts` | Merge two sources by a normalized key with an override order |
| `fx-ledger` | Convert currencies with the rate valid on each date, round half to even, and accept refunds only against earlier payments |
| `build-order` | Order dependent tasks deterministically, compute finish times, and report tasks blocked by cycles or missing tasks |
| `dst-shifts` | Sum elapsed minutes per ISO week across daylight-saving switches stated in the prompt |

For a subscription lineage, run `python3 lab/lab.py --state-dir .lab/haiku run --track data --generations 20`. The default Claude backend runs **both** phases through the body's own Claude Code transport on the host's Claude subscription, with `claude-haiku-5-5` at low effort. The official binary runs on the host in a sandbox; containers get a socket and a shim, never the login (see [launch and credential notes](README.md#evolution-lab)). `--backend codex` does the same with the ChatGPT login and `gpt-6.1-terra`. Neither falls back to OpenRouter. The old pilot's growth used a Claude subscription, but its checks and final exam called a paid OpenRouter model. Cost figures measure work: the Claude backend reports the binary's API-price equivalent, the Codex backend token counts. Neither is the subscription price or remaining allowance. Results across backends are not comparable.

1. **Check the champion.** It gets fresh inputs of the current level and of every mastered level. It advances without growth only if the entire check passes. Passing the new task does not excuse a regression.
2. **Write the goal from the measurement.** Otherwise the lab writes the growth goal itself: the level and an example task in the workspace, what the next check contains and its time limit, and the champion's last result with one factual line per unsolved trial, such as "ran out of time" or "wrong or missing totals.json". From the second generation on a level, the goal also states how many changed bodies the previous generation produced, the best result among them and their unsolved checks. Every generation thus starts from new facts instead of repeating the same attempt. The goal never contains expected outputs or says how to change the body.
3. **Grow and grade.** Organisms grow from the champion. Each distinct challenger then takes the same kind of check alone: `--trials` inputs of the current level (default 5) and up to two of each mastered level. It passes by solving every input of the current level and at least one of each mastered level. A promotion therefore also masters the level. If several challengers pass, the one with the lower median cost (tokens on Codex), then time, wins.
4. **Stop.** The run ends when the track is complete, after `--patience` generations without a promotion or new mastery (default 5), or at the `--generations` limit. It then runs a final exam on fresh inputs of every level for both the body the lineage started from and the final champion, so the report measures what this lineage added rather than inherited capabilities. `.lab/track-report.json` records the exam and the history: checks, promotions and masteries per generation.

Each track trial must finish within 60 seconds. A slower body fails the trial. A check stops as soon as its outcome is decided. The first input of the current level runs alone, so a body that fails it costs one trial. The other inputs then run in parallel, and the first failure skips everything not yet started. A mastered level's second input runs only after its first one failed. Passing costs the full check, failing costs little. That makes five inputs on the current level affordable, where three passes in a row proved too weak in the first pilot. Grading runs `--parallel` trials at once (default 4), each body capped by `--grade-memory` and `--grade-cpus` (default 1 GB and one CPU).

Track challengers are not paired with champion runs. Promotion depends only on passing the check; the champion's last check already shows it did not. Re-running the champion every generation would roughly double the token use and let a lucky champion run master a level. Pairing remains the rule wherever bodies are compared on time or cost, as in the manual suite mode.

Progress lives in `track.json` under the state directory. A level check or exam saves its input variants and report directory **before** dispatching trials. After interruption, restart with the same options and no lineage reset: completed pairs are reused and unfinished pairs are repeated on their original inputs. A pending final exam finishes before any more growth. `--from-seed` or `--from-genome ID` explicitly starts a new lineage. A plateaued lineage resumes only with a larger `--patience`.

## Failure and repair

A failed candidate never replaces the champion. Keep its draft and give Infinity the observed regression and access to the last good body for comparison. It chooses how to keep the gain and recover the lost behavior. The repaired source is a new candidate and must pass the same gate. This is regression repair, not retraining or replaying the evolutionary history.

If grading is interrupted, run the lab again with the same grading settings and without `--from-seed` or `--from-genome`. It resumes the archived cohort before growing anything. It keeps completed pairs, runs both sides of an unfinished pair again on the same input, and leaves interrupted artifacts separate. A pending generation counts toward `--generations`; the default one-generation run finishes grading and stops without needing Claude login.
An exhausted subscription window is neither a body failure nor a transient outage. If the five-hour window is spent, the lab waits on the dashboard until the reset, then continues the same lineage with saved progress, interrupted checks and pending grades. If the weekly window is spent, it stops with the reset date instead of waiting days on an allowance the user shares. It never falls back to another backend or key. The Claude backend reads the windows from the binary's own rate-limit events and treats a window as spent once only `--reserve` percent of it is left (default 10), so the user keeps room for their own work. The Codex backend reads the official limits through its isolated CLI, which costs no usage.

A body that runs out of trial time fails that trial. A provider or relay error before the deadline is not the body's fault: both sides of that pair run again on the same input, up to three times, after waits of one, two and three minutes. Only a lasting failure pauses grading, so a brief outage does not stop an unattended run. A pause reports the failed attempt directory, whose `outcome.json` includes bounded tool errors when a trace is available. Diagnostic traces never affect the score.

Work may overlap grading, but a verdict belongs to exactly one frozen digest. Further edits are speculative until tested; they never inherit an earlier verdict. If a regression is discovered after promotion, use archived champions to identify the last good body and repair or restore it without replaying the lineage.

## Backup and rollback

- The local `.lab/archive/` keeps frozen bodies by ID. `./lab.sh --from-seed` restarts from the original core; `./lab.sh --from-genome g3-a --levels 5-reuse` selects a particular archived body. Both start a new lineage without deleting intervening generations. The lab verifies the source digest before using it. A non-seed body without current verification must pass the configured grading suite before it can replace the champion; an explicit rollback need not beat the current champion on time or cost.
- `python3 lab/lab.py archive seed g3-a` exports selected bodies to [`lab/genomes/`](lab/genomes/). Git stores one source tree per digest and a small record per ID. Review the exported source before committing and pushing: the exporter excludes journals, fixtures and credentials outside `src/`, but cannot detect a secret written into source. Only the committed exports survive loss of `.lab/`.
- A fresh checkout restores the frozen seed from the Git archive on first boot. `--from-genome` also imports the selected Git backup when it is absent locally. Neither operation overwrites a different local snapshot. An existing backup ID cannot be reused for different content.

To repair a nonwinner without promoting it, run `./lab.sh --levels 5-reuse --population 1 --repair g4-a --goals /path/to/goal.txt`. Put the last measured verdict and the desired outcome in the goal file, not held-out inputs or instructions on how to change the body. The draft starts with its own fresh context and still faces the saved champion. Add `--csv-holdout` to expand the same lineage with fresh CSV totals while retaining the log gate; then keep that flag on resume.

## Implementation status

- The lab uses one saved champion, initially the frozen seed. Each generation's distinct challengers face that champion on the same cases. All candidate trials must pass. A challenger must solve more trials, cut cost by at least 10%, or cut time by at least 10% at no higher cost. An efficiency promotion also needs that gain on a majority of paired trials of at least one task, with at least two winning pairs. If several challengers qualify, the one with the most solved trials, then the lowest median cost, then the shortest median time on the shared inputs wins. The champion and paired reports survive lab restarts.
- Only `src/` is inherited. Claude and Codex organisms get a restricted inference socket, not the login, and no network. On the explicit legacy backend, the Claude growth organism still has access to a subscription login, and the grader uses OpenRouter. See [launch and credential notes](README.md#evolution-lab).
- The Claude backend is verified end to end. `lab/test_claude_relay.py` runs the shim, relay, Bubblewrap sandbox and MCP tunnel against a stand-in binary: the token arrives on a pipe and in no environment, no host path is visible, and tool calls reach the body. Real grading trials of the seed in a networkless container solved `log-counts` in 6 s and `fx-ledger` in 21 s through Haiku 5.5, costing $0.002 and $0.003 at API prices.
- The Codex backend is verified through container, shim, relay, isolation and login, up to the provider answering: a real grading trial ends with the subscription's own exhaustion message. A successful modelled turn inside a grading container has not run yet.
- In track mode, mastering a level requires only correctness; efficiency counts through the time limit and when ranking several qualifying challengers. Independent re-implementations in `lab/test_tracks.py` check the generators of the rule-heavy levels and that the three new levels really exercise half-even rounding, dependency cycles and clock switches.
- The manual suite mode (`--levels`, `--csv-holdout`, `--repair`, goals from `lab/goals.txt`) remains for one-off experiments. It shares the same parallel grader. Its log reuse and optional CSV holdout generate fresh variants; CSV varies column order and includes quoted commas, escaped quotes and CRLF. A lineage verified before parallel grading used 3 GB and two CPUs per grading container and continues only with `--grade-memory 3g --grade-cpus 2`. Reports retain bounded tool-call excerpts for diagnosis, not as trusted promotion evidence.

The [first autonomous track pilot](BOOTSTRAP.md#first-autonomous-track-pilot) records the generation curve and independent seed comparison. Completing a track is not proof of an improvement over the seed.

Update this document when changing the experimental design or promotion rule. Put run-specific traces and numbers in the experiment report, not here.
