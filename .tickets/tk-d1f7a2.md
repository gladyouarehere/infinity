---
id: tk-d1f7a2
type: improvement
status: open
priority: medium
title: Overlap candidate grading across a cohort within the --parallel container limit
created_at: 2026-12-02T20:58:22Z
updated_at: 2026-12-02T20:58:22Z
created_by: antigravity
tags: lab, performance, grading
---

## Problem
In `lab/lab.py` (`measure_generation`), distinct bodies in a generation cohort (`population >= 2`) are graded strictly sequentially (`for meta in cohort:`). During single-trial probes (trial 1 of a track check) and the tail of each candidate's check or holdout comparison, up to `parallel - 1` container slots sit idle while the next candidate has not even started its trial-1 probe.

## Files
- `lab/lab.py`
- `lab/measurement.py`
- `lab/test_lab.py`, `lab/test_measurement.py`

## Acceptance Criteria
1. Share a bounded `--parallel` worker pool or semaphore across candidates in a cohort so total concurrent grading containers never exceed `--parallel`.
2. Preserve paired incumbent/candidate temporal ordering within each pair and `pending-grade.json` resume safety.
3. Add unit tests verifying bounded concurrency, overlap across candidates, and interrupted-grading resumption.

## Log
- 2026-12-02T20:58:22Z [antigravity] created
