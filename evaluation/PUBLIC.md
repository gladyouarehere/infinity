# Public evaluations

## Run SWE-bench Verified

From the repository root, run:

```sh
./workbench/swe-bench-verified.sh
```

This compares the first parent of HEAD with HEAD. It makes paid OpenRouter requests for 20 issues on each revision. Set `OPENROUTER_API_KEY` in your environment or the repository’s `.env`. To supply your own baseline, candidate and optional output directory:

```sh
./workbench/swe-bench-verified.sh main my-feature .evaluations/swe-feature
```

The launcher installs missing host dependencies with pacman or apt-get, starts the local Docker service on systemd when needed, and prepares a reusable Python environment under `.evaluations/swe-bench/venv`. Run `./workbench/swe-bench-verified.sh --setup-only` to check setup without calling the model. Git and Bash are prerequisites. Package installation and service startup may prompt for sudo.

If Docker reports permission denied on its socket, run `docker info` as your normal user. For a local system Docker daemon, an administrator can grant access with `sudo usermod -aG docker "$USER"`. Docker group membership grants root-equivalent access. Log out and back in for membership to take effect. For a rootless or remote daemon, set `DOCKER_HOST` so both the CLI and Python Docker client reach the same endpoint.

The launcher prints the comparison table and saves it with the issue lists in `comparison.md`. The same directory contains `comparison.json` for programmatic use. By default the directory name includes both commit hashes. Rerun the same command to resume completed attempts.

## Direct runner commands

Run from the Infinity repository with SBCL, Git, Docker daemon access and an OpenRouter API key. Supply two distinct **committed** revisions that support the evaluation observer and file-tool loop. Each checkout uses its own Infinity source with the same evaluation driver.

```sh
python evaluation/run.py results/swe --swe-bench BASELINE CANDIDATE
python evaluation/compare.py results/swe/baseline results/swe/candidate results/swe
git clone https://github.com/Aider-AI/polyglot-benchmark /tmp/polyglot
python evaluation/run.py results/editor --polyglot BASELINE CANDIDATE /tmp/polyglot
python evaluation/run.py results/terminal --terminal-bench BASELINE CANDIDATE TASK_ID [TASK_ID ...]
python evaluation/editor-probe.py
```

Install the official Python SWE-bench harness (version 3.0.15) and Hugging Face datasets in the Python environment running the SWE command. Use the Terminal-Bench 1.x CLI for the terminal command. Select task IDs from terminal-bench-core@0.1.1 with Debian-based task images or preinstalled SBCL and curl.

The SWE sample takes the 20 lowest SHA-256 hashes of Verified test instance IDs at the dataset commit in public.py. Each model sees the issue statement and base checkout. The official grader receives the resulting Git patch. The manifest records the selected IDs, model, reasoning effort, revision and budget. Repeating the SWE command reuses completed agent attempts. Keep output directories private since traces include model replies and tool results.

All three adapters use the versioned DeepSeek 1017 model with max reasoning and 100,000 total tokens per task. The evaluation transport sends parent and worker requests directly to the pinned model, bypassing the separate initial-lookup decision service. Workers share a serialized spending allowance. The transport reserves a conservative input estimate before requesting output and charges the returned prompt and completion usage. This can end a task with tokens remaining.

The paired comparison includes solved IDs, both directions of change, resolution rate, aggregate tokens, spend and total spend divided by solved count. Missing usage or a zero denominator produces a null metric.

The editor subset runs one attempt each on Wordy, Zipper and Zebra Puzzle. Each result retains the solution, failed calls, full trace and upstream unittest output. These are subset results. Terminal runs use the official task containers and grader, writing a summary for each revision.

The separate editor probe uses scripted model responses to drive the normal conversation and edit protocol in a disposable copy of the working source. It adds a version field to successful editor responses and checks for that field on the next applied edit and after starting a fresh Lisp process. Either missing observation produces a failing exit status.
