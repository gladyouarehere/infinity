# Evolution lab strategy

**Question:** Can Infinity leave behind a body that a fresh descendant can use to solve new instances of a task more reliably or efficiently, without losing abilities it already had?

The body is the archived `src/` tree, not the model weights, the running process, its conversation, or its task outputs. The lab supplies goals and measures results; it does not write capabilities for Infinity or prescribe how to solve a task.

## What survives a generation

1. **Start from the champion.** The frozen seed is champion in round one. Growth organisms inherit source and start with fresh workspaces and journals. A track can continue an unfinished draft in one slot alongside the champion lineage. The original seed remains a historical reference, not the opponent for every round.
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

The first track, `data`, has thirteen levels. Levels 9 to 11 were added after the first pilot, where the seed passed almost everything. On the Claude subscription, they still did not separate bodies: with Haiku at low effort, the seed passed `fx-ledger` and `build-order` on their first checks and `dst-shifts` four times out of five. The last two were kept from four candidates because the champion of that run still failed them sometimes; see the [calibration](BOOTSTRAP.md#harder-levels-calibration).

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
| `expressions` | Evaluate assignments and parameterized functions with stated precedence, truncating integer division and the first error of each failing line |
| `rate-limit` | Decide timestamped requests with exact fractional token buckets, plan changes over time and a bucket shared by all users |

The optional `data-transfer` track measures whether a body can reuse the same skills when a user supplies different file paths. It runs the thirteen levels above with the same input contents, expected values, trial counts and time limits for a given variant. Each variant gives the inputs a different directory and filenames and names a different output file in the prompt. A saved variant reproduces these paths for interrupted trials and failure examples. To measure a previously exported body, start a separate lineage, for example `python3 lab/lab.py --state-dir .lab/transfer run --track data-transfer --from-genome g14-b`. Omit `--from-genome` on resume.

Promotion on `data-transfer` also requires the paired hidden comparison. Use at least two trials per hidden task (`--holdout-trials`, default three). A candidate must clear the usual correctness and improvement checks. On each hidden task the champion passes, both bodies must solve a majority of the planned first-round pairs together, with at least two comparable pairs. The candidate loses if it takes more than 10% longer on at least two and a majority of the planned pairs of any one hidden task. A difference of exactly 10% is within tolerance. The grader compares the individual unrounded times, counts only pairs both bodies solved, and uses the existing retry round only to decide correctness. The additional condition measures response time on the four sampled hidden tasks.

For a subscription lineage, run `python3 lab/lab.py --state-dir .lab/haiku run --track data --generations 20`. The default Claude backend runs **both** phases through the body's own Claude Code transport on the host's Claude subscription. Organisms grow with `claude-sonnet-5-5` at medium effort; checks, promotions and the exam grade every child with `claude-haiku-5-5` at low effort. The growth model is not part of the measurement, so it can change within a lineage. The official binary runs on the host in a sandbox; containers get a socket and a shim, never the login (see [launch and credential notes](README.md#evolution-lab)). `--backend codex` does the same through the official Codex CLI on the ChatGPT login: organisms grow with `gpt-6-luna` at max effort, and every check, comparison and exam uses `gpt-6.2-sol` at high effort. `--backend opencode` uses `deepseek-v4.1-flash` at max reasoning for both phases on the OpenCode Go subscription. Neither falls back to OpenRouter. The old pilot's growth used a Claude subscription, but its checks and final exam called a paid OpenRouter model. Cost figures measure work: the Claude backend reports the binary's API-price equivalent, the Codex backend token counts. Neither is the subscription price or remaining allowance. Results across backends are not comparable.

1. **Check the champion.** It gets fresh inputs of the current level and of every mastered level. It advances without growth only if the entire check passes. Passing the new task does not excuse a regression.
2. **Write the goal from the measurement.** Otherwise the lab writes the growth goal itself: the level and an example task in the workspace, what the next check contains and its time limit, and the champion's last result with one factual line per unsolved trial, such as "ran out of time" or "summary.json: paid_revenue_cents_by_tier.gold differs". A line names the wrong, missing or unexpected keys, never the expected values. Up to four unsolved inputs, the champion's and its last children's, are regenerated from their variants into `lab-failures/` in each organism's workspace, with the prompt, the result line and what the child wrote. Their expected results are not given. These are past screening inputs; the next check draws fresh ones. From the second generation on a level, the goal also states how many changed bodies the previous generation produced, the best result among them and their unsolved checks. Every generation thus starts from new facts instead of repeating the same attempt. The goal never contains expected outputs or says how to change the body.
3. **Grow and grade.** Track growth gets five active minutes per generation at every level. `--minutes` overrides this budget. The manual multi-goal suite defaults to 30 minutes. On the first attempt at a level every organism starts from the champion. After an unsuccessful generation one slot continues the best changed draft seen on this level that solved at least one input, ranked by passing the check, inputs solved on this level, mastered levels retained, and hidden-task score. A single-organism run uses that slot too. An unchanged draft gets no new grading attempt. Each distinct challenger then takes the same kind of check alone: `--trials` inputs of the current level (default 5) and up to two of each mastered level. It passes by solving every input of the current level and at least one of each mastered level. A promotion therefore also masters the level. If several challengers pass, the one with the lower median cost (tokens on Codex), then time, wins.
4. **Compete on hidden tasks.** By default (`--holdout`), a body that passes the check is paired with the current champion on hidden tasks of other kinds than the track. Both bodies get `--holdout-trials` inputs each (default 3) on an answer, a config edit, a bug fix and a bug hunt in a small repository, with 120 seconds per input. Every undecided task on which either body leaves an input unsolved runs once more on both, unless a latency rejection already decided the comparison. A body fails a task if it leaves more than one input unsolved. The challenger qualifies if it fails no hidden task the champion passes and either passes one the champion fails, uses at least 10% less model budget, or takes at least 10% less time without more budget. An efficiency gain must repeat on most inputs of one task. If no challenger qualifies, the champion stays. When the champion passes the whole check, the lab advances directly to the next level. Use `--contest-mastered` to spend one growth generation looking for a more efficient body even on those levels. A saved contest always finishes on resume. Each growth goal states the conditions and criteria of the comparison. Bodies that passed the check but lost the comparison appear in the next goal with their results next to the champion's, without task names.
5. **Stop.** The run ends when the track is complete, after `--patience` generations without a promotion or new mastery (default 5), or at the `--generations` limit. Reaching a generation limit saves progress for the next run. Track completion or a plateau automatically starts the final exam. Use `--exam` to request the exam at a generation limit as well, or `--no-exam` to skip starting an exam. The exam compares the initial body with the final champion on fresh inputs of every level and, with `--holdout`, on the hidden tasks. `track-report.json` in the state directory records the exam and the history through that point.

Track workspaces contain the runtime, its tests and the generated examples. Experiment reports stay outside the workspace because they describe hidden comparisons. The five-minute growth window ends before retirement and grading. Checks, comparisons on hidden tasks and exams take additional wall time. Each track trial must finish within 60 seconds. A slower body fails the trial. A check stops as soon as its outcome is decided. The first input of the current level runs alone, so a body that fails it costs one trial. The other inputs then run in parallel, and the first failure skips everything not yet started. A mastered level's second input runs only after its first one failed. Passing costs the full check, failing costs little. That makes five inputs on the current level affordable, where three passes in a row proved too weak in the first pilot. Grading runs `--parallel` trials at once (default 4), each body capped by `--grade-memory` and `--grade-cpus` (default 1 GB and one CPU).

Level checks are not paired with champion runs: passing depends only on the body, and the champion's last check already shows whether it failed. Re-running the champion every generation would roughly double the token use and let a lucky champion run master a level. For hidden-task qualification, cost and time use only first-round inputs solved by both bodies. The grader sums the per-task medians of those matched inputs. The second round adjudicates correctness. The report retains each body's full first-round scores as well as the matched totals. Qualifying bodies rank by first-round solve count, then by their own budget, then by their own time. See the [before-and-after measurement](Research-Paper/Godel-Agent/Analyse.md#versuch-2-effizienz-auf-denselben-eingaben-messen).

Progress lives in `track.json` under the state directory. A level check or exam saves its input variants and report directory **before** dispatching trials. After interruption, restart with the same options and no lineage reset: completed pairs are reused and unfinished pairs are repeated on their original inputs. A track keeps `pending-grade.json` until it has saved the generation's progress, including a promotion, contest or increase in the stall counter. Restarting applies any outstanding progress once. An interruption during hidden grading records the pause and keeps the original comparison for resumption. A pending final exam finishes before any more growth. `--from-seed` or `--from-genome ID` explicitly starts a new lineage. A plateaued lineage resumes only with a larger `--patience`.

## Failure and repair

A failed candidate never replaces the champion. Keep its draft and give Infinity the observed regression and access to the last good body for comparison. It chooses how to keep the gain and recover the lost behavior. The repaired source is a new candidate and must pass the same gate. This is regression repair, not retraining or replaying the evolutionary history.

If grading is interrupted, run the lab again with the same grading settings and without `--from-seed` or `--from-genome`. It resumes the archived cohort before growing anything. It keeps completed pairs, runs both sides of an unfinished pair again on the same input, and leaves interrupted artifacts separate. A pending generation counts toward `--generations`; the default one-generation run finishes grading and stops without needing Claude login.
An exhausted subscription window is neither a body failure nor a transient outage. If the five-hour window is spent, the lab waits on the dashboard until the reset, then continues the same lineage with saved progress, interrupted checks and pending grades. If the weekly window is spent, it stops with the reset date instead of waiting days on an allowance the user shares. It never falls back to another backend or key. The Claude backend reads the windows from the binary's own rate-limit events and treats a window as spent once only `--reserve` percent of it is left (default 10), so the user keeps room for their own work. The Codex backend reads the official limits through its isolated CLI, which costs no usage.

A body that runs out of trial time fails that trial. A provider or relay error before the deadline is not the body's fault: both sides of that pair run again on the same input, up to three times, after waits of one, two and three minutes. Only a lasting failure pauses grading, so a brief outage does not stop an unattended run. A pause reports the failed attempt directory, whose `outcome.json` includes bounded tool errors when a trace is available. Diagnostic traces never affect the score.

Work may overlap grading, but a verdict belongs to exactly one frozen digest. Further edits are speculative until tested; they never inherit an earlier verdict. If a regression is discovered after promotion, use archived champions to identify the last good body and repair or restore it without replaying the lineage.

## Backup and rollback

From a fresh checkout, `python3 lab/lab.py snapshot ../infinity-personal --genome g15-a` exports the digest-verified Git backup in `lab/genomes/`. The exported harness starts with `../infinity-personal/start.sh`. Exporting needs only Git and Python.

To use the current champion on your own computer while the lab keeps running, export it into a new directory:

```sh
python3 lab/lab.py --state-dir .lab/haiku snapshot ../infinity-personal
cd ../infinity-personal
./start.sh
```

The export verifies the frozen `src/` against the published champion’s digest. It includes the launchers, browser UI, watcher and supporting files from the current Git commit. `snapshot.json` records the body ID and digest, parent, generation and runtime commit. The workspace starts with a fresh journal and uses your chosen provider login or a newly configured `.env`. Review the evolved source before running it with your account’s permissions. Keep a pristine copy of the first snapshot if you plan to merge a later champion with personal edits.

The local OpenCode champion g33-b illustrates a gap in the grading suite. Its file preloader can include hidden files named in a request and follows symbolic links while collecting content for the model. Keep this body in an isolated workspace with synthetic data until a successor restores those file-access boundaries.

For a three-way merge, work in a fresh sibling directory alongside `infinity-base` (the exact original snapshot), `infinity-personal` (your edited copy) and `infinity-next` (the newer champion descended from the base). The following commands copy the three source trees into a separate Git repository for review. Resolve any conflicts there and test the merged source before adopting it.

```sh
(
set -e
mkdir infinity-merge
cd infinity-merge
git init -b base
import_src() {
    git rm -rq --ignore-unmatch -- src
    mkdir -p src
    cp -a -- "$1/src/." src/
    git add -- src
    git commit --allow-empty -m "$2"
}
import_src ../infinity-base "Common snapshot"
git switch -c personal
import_src ../infinity-personal "Personal changes"
git switch -c lab base
import_src ../infinity-next "New lab champion"
git switch personal
git merge --no-edit lab
)
```

- The local `.lab/archive/` keeps frozen bodies by ID. `./lab.sh --from-seed` restarts from the original core; `./lab.sh --from-genome g3-a --levels 5-reuse` selects a particular archived body. Both start a new lineage without deleting intervening generations. The lab verifies the source digest before using it. A non-seed body without current verification must pass the configured grading suite before it can replace the champion; an explicit rollback need not beat the current champion on time or cost.
- `python3 lab/lab.py archive seed g3-a` exports selected bodies to [`lab/genomes/`](lab/genomes/). Git stores one source tree per digest and a small record per ID. Review the exported source before committing and pushing: the exporter excludes journals, fixtures and credentials outside `src/`, but cannot detect a secret written into source. Only the committed exports survive loss of `.lab/`.
- A fresh checkout restores the frozen seed from the Git archive on first boot. `--from-genome` also imports the selected Git backup when it is absent locally. Neither operation overwrites a different local snapshot. An existing backup ID cannot be reused for different content.

To repair a nonwinner without promoting it, run `./lab.sh --levels 5-reuse --population 1 --repair g4-a --goals /path/to/goal.txt`. Put the last measured verdict and the desired outcome in the goal file, not held-out inputs or instructions on how to change the body. The draft starts with its own fresh context and still faces the saved champion. Add `--csv-holdout` to expand the same lineage with fresh CSV totals while retaining the log gate; then keep that flag on resume.

## Implementation status

- The lab uses one saved champion, initially the frozen seed. Each generation's distinct challengers face that champion on the same cases. All candidate trials must pass. A challenger must solve more trials, cut cost by at least 10%, or cut time by at least 10% at no higher cost. An efficiency promotion also needs that gain on a majority of paired trials of at least one task, with at least two winning pairs. If several challengers qualify, the one with the most solved trials, then the lowest median cost, then the shortest median time on the shared inputs wins. The champion and paired reports survive lab restarts.
- Only `src/` is inherited. Claude and Codex organisms get a restricted inference socket, not the login, and no network. On the explicit legacy backend, the Claude growth organism still has access to a subscription login, and the grader uses OpenRouter. See [launch and credential notes](README.md#evolution-lab).
- The Claude backend is verified end to end. `lab/test_claude_relay.py` runs the shim, relay, Bubblewrap sandbox and MCP tunnel against a stand-in binary: the token arrives on a pipe and in no environment, no host path is visible, and tool calls reach the body. Real grading trials of the seed in a networkless container solved `log-counts` in 6 s and `fx-ledger` in 21 s through Haiku 5.5, costing $0.002 and $0.003 at API prices.
- The Codex backend is verified through container, shim, relay, isolation and login, up to the provider answering: a real grading trial ends with the subscription's own exhaustion message. A successful modelled turn inside a grading container has not run yet.
- In track mode, mastering a level requires only correctness; efficiency counts through the time limit and when ranking several qualifying challengers. Independent re-implementations in `lab/test_tracks.py` check the generators of the rule-heavy levels and that the later levels really exercise half-even rounding, dependency cycles, clock switches, truncating division, function calls, plan changes and the shared bucket.
- The manual suite mode (`--levels`, `--csv-holdout`, `--repair`, goals from `lab/goals.txt`) remains for one-off experiments. It shares the same parallel grader. Its log reuse and optional CSV holdout generate fresh variants; CSV varies column order and includes quoted commas, escaped quotes and CRLF. A lineage verified before parallel grading used 3 GB and two CPUs per grading container and continues only with `--grade-memory 3g --grade-cpus 2`. Reports retain bounded tool-call excerpts for diagnosis, not as trusted promotion evidence.
- The Evolution dashboard totals committed `model.usage` events. The feed associates usage with actions in the same journal turn. A dash means the journal has no usage for that tool call. Providers that report aggregate usage at the end of a turn, such as Claude's native tool transport, show it on the reply or turn outcome when available.

The [first autonomous track pilot](BOOTSTRAP.md#first-autonomous-track-pilot) records the generation curve and independent seed comparison. Completing a track is not proof of an improvement over the seed.

Update this document when changing the experimental design or promotion rule. Put run-specific traces and numbers in the experiment report, not here.
