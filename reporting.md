# Overnight Coding Report - Bash AST Linux Parsing

This file is appended by the coding agent at least once every 60 minutes during
the overnight session. Append new entries at the bottom; never rewrite history.

Entry format:
```
## YYYY-MM-DD HH:MM (local) - Hour N
- Achieved in the past hour:
- Currently working on:
- Tests / checks:
- Potential issues / blockers:
- Next hour plan:
```

## Session Status
- Status: not started
- Design docs:
  - docs/superpowers/specs/2026-12-22/bash-ast-linux-design.md
  - docs/superpowers/specs/2026-12-22/bash-ast-linux-parsing-spec.md
- Test suite: test/config/bash-ast/Run-Tests.ps1

## 2026-12-22 09:27 (local) - Hour 1
- Achieved in the past hour:
  - Read the approved design, parsing spec, project rules, RED suite, and current integration points.
  - Captured S0 RED under pwsh: Total 8, Passed 1, Failed 7 (log: temp/s0-red-pwsh.log).
- Currently working on: S0 harness and pinned fixtures; S1 sidecar/config schema; S2 outer-shell resolution.
- Tests / checks (slice, runtime, passed/failed counts): S0 pwsh 1/8 passed; powershell.exe 5.1 and pwsh 7.6.1 are available.
- Potential issues / blockers: no prototype/bash_ast.py exists in this checkout; Python sidecar dependencies still need installation/verification.
- Next hour plan: complete S0/S1/S2, then run each slice under both runtimes and record results.

## 2026-12-22 09:39 (local) - Hour 1
- Achieved in the past hour:
  - S0 GREEN: TestRunner dimensions/assertions/seams, 87 fixture pins, Sync-Fixtures pin, one bash-ast registration. S0 = 8/8 under pwsh (which also runs the ps51 XML checks).
  - S1 GREEN: src/bash_ast.py protocol-1 sidecar, installer and official PyPI hash lock, bash_ast schema/defaults. Python contract = 69/69; S1 = 16/16.
  - S2 GREEN: IDE decisiveness, outer-shell table/defaults, schema, result and record/log fields. S2 = 16/16 under both runtimes.
- Currently working on: S3 BashFrontEnd, expansion, paths, dual run, and sidecar failure seams.
- Tests / checks (slice, runtime, passed/failed counts): S0 8/8; S1 16/16 plus Python 69/69; S2 16/16 on ps51 and pwsh7. Full regression was run before S3-S6 existed and is not a valid final baseline.
- Potential issues / blockers: delegated workers were unavailable, so implementation continued directly. The sidecar is newly implemented and still needs broader adversarial validation in S3.
- Next hour plan: implement S3, then S4-S7 with focused red/green checks and final full regressions.

## 2026-12-22 11:05 (local) - Hour 2
- Achieved in the past hour:
  - S3 GREEN: bash front end (`src/BashAst.ps1` BashFrontEnd/Expand-BashInvocation), expansion, paths, dual run, sidecar failure seams. Scope tracking (sidecar `scope` byte-span for subshell/command/process substitution; `BashFrontEnd -Scoped` cwd snapshot/restore for nested shells: bash -c, sudo -i, ssh remote text, env -S). sudo -i unknown-home via `-CwdUnknown` switch (PowerShell coerces a bound `$null` `[string]` to `''`). M5 inline-python interception (`Resolve-BashAstInlinePython`) hands the exact argv code word to `Invoke-InlinePythonCheck`, bypassing the canonical re-quoting that broke `Test-PythonForm1Invariant`.
  - Section 9.3 shared legacy fixes (both classifiers): (1) `ConvertTo-CanonicalWritePath` collapses `.`/`..` lexically for POSIX-absolute paths without GetFullPath, and `Resolve-PathPolicy` checks system_paths BEFORE the temp check (`/tmp/../etc/passwd` now ask). (2) Step 0g-delete: for rm/rmdir/unlink every remaining word is a target; `$`/glob operand asks; relative target after a folder change asks. (3) `/dev/null`, `/dev/stdout`, `/dev/stderr`, `/dev/fd/N` allowed inside `Resolve-PathPolicy`; `NUL` only on a Windows host; `-` never a discard target there.
  - Fixed a PowerShell operator-precedence bug in `Resolve-BashAstPath` (`-not $x -match 'y'` binds as `(-not $x) -match 'y'`) and a PowerShell array-slice bug in the `..` collapse (`$segs[0..-1]` yields two elements) - replaced with a generic List.
- Currently working on: S4 (Get-NativeArgv golden lists, outer PowerShell integration, ssh option rules).
- Tests / checks (slice, runtime, passed/failed counts): S3 = 20/20 under ps51 and pwsh7. Python golden contract = 69/69. Full regression `src/Run-AllTests.ps1` under BOTH runtimes: GRAND TOTAL 1820 / Passed 1790 / Failed 30; all 30 failures are unimplemented S4-S7 cases (S4=20, S5=4, S6=5, S7=1); ZERO legacy regressions (test-cases.xml 790/790, redirect-strict, editable-delete, script-drilldown, ps-alias all pass) and ZERO S0-S3 regressions.
- Potential issues / blockers: none. The bash-ast suite shows REGRESSION only because S4-S7 are not yet implemented (expected).
- Next hour plan: implement S4 (native argv golden lists, ssh option rules incl. D-9 item 6, outer PowerShell integration), then S5-S7.
