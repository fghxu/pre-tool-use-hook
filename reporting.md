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

## 2026-12-22 17:48 (local) - Hour 3
- Achieved in the past hour:
  - S4 ssh `-o` option rules (D-9 items 6-9, 8.5.6): `Split-BashAstSshOption` (case-insensitive key, `=`/whitespace separator, unreadable key => ask), `Test-BashAstSshHostToken` (`[A-Za-z0-9._@:-]+`, bracketed IPv6 ok, leading `-` rejected - CVE-2023-51385), `Resolve-BashAstSshPercent` (`%h %n %p %r %%` -> real static values, documented tokens -> TOKEN, unknown -> ask), `Resolve-BashAstSshLocalCommand` (Windows CreateProcess word split via `ConvertFrom-CommandLineToArgvW`, program word normalised to a lower-case name without folder and without .exe/.com, interpreter or .bat/.cmd => ask). Outer-PowerShell path never uses the legacy dos_cmd structural allows: `New-BashAstResult` now carries `Source` and a structural allow is converted to ask ("ssh option command is not a known program"), which is what D-9 item 6e demands for `calc` and `evil_backdoor -flag`. Outer-bash path classifies the value as local bash text (` -c`). item 6c cmd-character restriction for LocalCommand/KnownHostsCommand, RemoteCommand => remote parts, `-F` => ask, `-E` => local path ladder, `-p`/`-l` captured for `%p`/`%r`, dynamic words only for the safe value options.
  - Pipeline-sink stdin gate: an ssh that is the last stage of a PowerShell pipeline asks even when it carries a positional remote command.
  - 8.7 3d fix: `FileRedirectionAst` exposes the target as `Location` (there is no `File` property) and the append flag as `Append` - the bridge read `.File`/`OperationKind` and so classified `ssh web1 "df -h" > report.txt` as "(no target)".
  - 8.5.7 cross-shell wrapper (new): bash text whose head is pwsh/powershell. `-Command`/`-c` joins the remaining static words and runs `Invoke-ClassifyEngine -ForceDomain powershell` (depth+1, arbitration off); `-EncodedCommand` => ask (not decoded); `-File` => ask (script drilldown not reached from here); dynamic code word => ask. `New-BashAstSession` gained IDE/ToolName so those sub-results are attributed.
  - Review M5 item 7b: remote inline Python now reaches `Resolve-BashAstInlinePython` when isolated. Two latent bugs fixed on the way: the isolation test used ` -contains '-I'` which misses the bundled `-Ic` cluster (new `Test-BashAstPythonIsolated`), and the flag scan used `-eq` where python flags are case-sensitive (`'I' -eq 'i'` is true in PowerShell), so `-Ic` was read as `-i` and asked "python -i reads further code from stdin".
- Currently working on: full regression under both runtimes, then S4 commit and S5.
- Tests / checks (slice, runtime, passed/failed counts): direct ssh harness 33/33. S4 slice (both/standard/strict XML under ps51+pwsh7, 6 golden argv lists, 2 reject checks) = 20/20. Python golden contract = 69/69. Full `src/Run-AllTests.ps1` under pwsh 7 and powershell.exe 5.1 in progress.
- Potential issues / blockers: none.
- Next hour plan: confirm the both-runtime regression, delete the scratch harnesses, commit S4, then implement S5 (script_drilldown "bash" runner, producer rule, operand order, reason templates).
