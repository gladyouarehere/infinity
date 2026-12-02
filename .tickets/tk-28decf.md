---
id: tk-28decf
type: bug
status: open
priority: medium
title: Detect and recover from file-descriptor exhaustion inside infinity_lisp_eval
created_at: 2026-12-02T20:58:22Z
updated_at: 2026-12-02T20:58:22Z
created_by: antigravity
tags: bootstrap, recovery, fd-limit
---

## Problem
Recorded in `BOOTSTRAP.md` (OpenCode gen 15): an organism exhausted its process file descriptors in an `opendir` loop inside `infinity_lisp_eval`, after which it could no longer spawn `curl` to reach its model and lost model connectivity without bootstrap recovery noticing. This is a bootstrap-survival defect in scope under `AGENTS.md`.

## Files
- `src/lisp-runtime.lisp`
- `src/provider.lisp`
- `src/body.lisp`
- `tests/lisp-runtime.lisp`

## Acceptance Criteria
1. Add a reproduction test in `tests/lisp-runtime.lisp` for FD exhaustion during evaluated code.
2. Implement a minimal bootstrap safeguard so FD exhaustion in evaluated code cannot silently strand the running process without recovery or revival.
3. Verify `sbcl --script tests/run.lisp` passes.

## Log
- 2026-12-02T20:58:22Z [antigravity] created
