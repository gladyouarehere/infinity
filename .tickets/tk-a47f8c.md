---
id: tk-a47f8c
type: improvement
status: open
priority: low
title: Handle active turns/activations cleanly when the 5-minute track growth window ends
created_at: 2026-12-02T20:58:22Z
updated_at: 2026-12-02T20:58:22Z
created_by: antigravity
tags: lab, growth, ergonomics
---

## Problem
With `TRACK_MINUTES = 5`, `lab/lab.py` (`grow()` / `grow_generation()`) immediately disarms the relay and stops containers at 300 s regardless of whether an organism is mid-write or mid-`activate`. In the transfer pilot, `g15-a` activated at 267 s and was stopped mid-exploration at 300 s; an edit in flight at 300 s risks archiving broken `src/` and burning a grading run and stall count.

## Files
- `lab/lab.py`
- `lab/test_lab.py`
- `EVOLUTION-LAB.md`

## Acceptance Criteria
1. Implement a clean retirement boundary (e.g. a brief grace window for an in-flight `activate`, or falling back to the last activated revision if working `src/` fails Lisp balance/load validation).
2. Add unit tests in `lab/test_lab.py` and document the behavior in `EVOLUTION-LAB.md`.

## Log
- 2026-12-02T20:58:22Z [antigravity] created
