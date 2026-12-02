---
id: tk-aab9e3
type: improvement
status: open
priority: high
title: Design a fast, high-signal hard task track for shorter generations
created_at: 2026-12-02T20:58:22Z
updated_at: 2026-12-02T20:58:22Z
created_by: antigravity
tags: lab, tracks, benchmark
---

## Problem
Current `data` / `data-transfer` levels often separate bodies only via 60 s timeouts rather than genuine capability, while `HOLDOUT_TASKS` is dominated in wall time by `ledger-cents` (33-78 s per side) and noisy on tiny tasks (`sum-amounts`, `set-port`). Faster, harder tasks are needed so each generation completes quickly while testing real transferable skills.

## Files
- `lab/tracks.py`
- `lab/test_tracks.py`
- `EVOLUTION-LAB.md`
- `BOOTSTRAP.md`

## Acceptance Criteria
1. Design a compact track of fast, rule-dense, transfer-resistant tasks beyond single-format data aggregation (e.g. randomized-path multi-file bug localization, structured config/diff transforms, deterministic protocol parsing) targeting 5-20 s per trial and a 30-45 s timeout.
2. Provide fresh generators with randomized paths in `lab/tracks.py` and independent reference implementations in `lab/test_tracks.py`.
3. Calibrate each level on a clean baseline and record solve rate and median time in `BOOTSTRAP.md`.
4. Keep every task prompt strictly goal-only with no method or language hints (`AGENTS.md`).

## Log
- 2026-12-02T20:58:22Z [antigravity] created
