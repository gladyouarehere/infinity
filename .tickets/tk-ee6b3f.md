---
id: tk-ee6b3f
type: task
status: open
priority: medium
title: Run a clean multi-generation data-transfer lineage from current main src/
created_at: 2026-12-02T20:58:22Z
updated_at: 2026-12-02T20:58:22Z
created_by: antigravity
tags: lab, evolution, experiment
---

## Problem
Both `g14-b` and `g15-a` predate commit `228a58f` (`lisp-write-core-smoke-test`), so snapshots exported from `g15-a` (e.g. `.lab/personal-g15-a`) fail `tests/lisp-runtime.lisp` (`a candidate cannot accidentally replace the running validator's turn check`). Furthermore, `g15-a` ran only 1 generation (`population=1`) before doc exclusion (`snapshot_base(track=True)`) and before the `tests/run.lisp` fix (`dfda9e9`).

## Files
- `BOOTSTRAP.md`
- `lab/genomes/` (if a verified champion emerges)

## Acceptance Criteria
1. After resolving the holdout-gate and security-gate tickets, run a fresh multi-generation `data-transfer` lineage starting from current `src/` (`--from-seed` in a dedicated `--state-dir`).
2. Verify that an exported snapshot of the resulting champion passes `sbcl --script tests/run.lisp`.
3. Record honest before/after metrics (including whether any general non-task-specific core improvement emerged) in `BOOTSTRAP.md`.

## Log
- 2026-12-02T20:58:22Z [antigravity] created
