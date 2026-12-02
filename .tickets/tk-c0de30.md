---
id: tk-c0de30
type: task
status: open
priority: low
title: Isolate evaluation/ grader outside agent writable paths in evaluation/curriculum.py
created_at: 2026-12-02T20:58:22Z
updated_at: 2026-12-02T20:58:22Z
created_by: antigravity
tags: evaluation, benchmark, isolation
---

## Problem
Tracked as open in `ideas.md` and `BOOTSTRAP.md` priority 7: `evaluation/curriculum.py` currently only detects edits to `evaluation/` via git diff rather than enforcing OS-level read-only separation, so evaluated bodies can inspect or alter grader code and fixtures.

## Files
- `evaluation/curriculum.py`
- `lab/sandbox.py`
- `README.md`

## Acceptance Criteria
1. Run curriculum trials with `evaluation/` outside agent-writable paths (e.g. reusing `lab/sandbox.py`'s networkless/read-only container or a read-only mount).
2. Add a regression test verifying that evaluated code cannot read or mutate grader fixtures.

## Log
- 2026-12-02T20:58:22Z [antigravity] created
