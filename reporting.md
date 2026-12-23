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

## 2026-12-22 23:04 (local) - Hour 4
- Achieved in the past hour:
  - S5 GREEN: script drilldown for the bash runner (design 8.8, D-4). A local script fed to a shell (`bash f.sh`, `sh f.sh`, `source/. f.sh`, `bash -s < f`, `cat f | bash -s`, `ssh h 'bash -s' < f`) is now opened and its CONTENT classified instead of asking "not inspected", gated by `script_drilldown.enabled` AND `"bash" -in runners`.
  - `src/ConfigLoader.ps1`: runners implemented set extended to `@('powershell','bash')`; omitted runners still defaults to `powershell` ONLY (bash opt-in - this is what SDD-Defaults pins; my first attempt defaulted to all-implemented and broke it). Unknown runner throws listing the set; explicit `[]` throws.
  - `src/Parser.ps1`: bash matcher in `$script:ScriptRunnerMatchers`; `Expand-ScriptFile` gained `-Runner/-BashAst/-Remote/-RemoteHost/-Depth/-Cwd/-Session/-BaseCwd` with step 7b (bash front end over the content, section 6-2 reason template, `<script:bn>` DisplayText, LineNumber), verbatim nested-diagnostic passthrough (loop/cap/size/not-found reach the user unchanged - the fix for BA-S5-07 "recursive script"), per-file relative-path re-anchoring via `$Session.DrilldownBaseCwd` + `ConvertTo-CanonicalWritePath -BaseCwd`, `Split-Commands -Domain linux` for bash content, and a new LEGACY arm in `Find-NestedCommands`.
  - `src/BashAst.ps1`: drilldown helper block + hooks (shell operand, shell stdin file/quoted-heredoc, ssh stdin remote, `source`/`.`); pipeline producer via `$Session.PrevInvocation`; `New-BashAstAsk -Line` so a deletion ask inside a script reports its real line (BA-S5-02 `(line 2)`, BA-S5-15 `(line 3)`).
  - `src/Classifier.ps1`: `Invoke-BashBridge` injects a PowerShell-AST-proven `Get-Content f | bash -s` producer as the sink's file stdin; `Reset-ScriptDrilldownState` per native-argv mode in `both` (the fix for the spurious "recursive script invocation detected" on `Get-Content safe.sh | bash -s`).
- Currently working on: final both-runtime regression, then the S5 commit.
- Tests / checks: S5 slice 7/7 (drilldown/off/pwsh-only XML under ps51+pwsh7, + BA-S5-C01); Python golden contract 69/69; bash-ast suite 95/101 (6 remaining = unimplemented S6 x5, S7 x1); `src/Run-AllTests.ps1` pwsh 7 GRAND TOTAL 1820 / Passed 1814 / Failed 6 (all S6/S7); script-drilldown 18/18, ps-alias 13/13, test-cases.xml 790/790 - zero legacy regressions. powershell.exe 5.1 full regression in progress.
- Potential issues / blockers: none.
- Next hour plan: confirm the 5.1 regression, delete the scratch harnesses, commit S5, then implement S6 (write_path rule kind, Get-ShellParameterMap section 8.9.1 changes, command-knowledge rules, Simulate-Hook -OuterShell/-DisableLlm, root config sync).

## 2026-12-22 23:55 (local) - Hour 5
- Achieved in the past hour:
  - S6 GREEN: write_path rule kind (D-8, review B12, V2-B4) end to end. `src/ConfigLoader.ps1`: `match` enum +`write_path`; write_path rules reject `values`/`regex`, validate `dash_is_stdout` (bool) and entry-level `double_dash_ends_options` (bool); `dash_is_stdout` on a non-write_path rule throws; a write_path rule without `decision` is stamped `modifying` so Evaluate-ParameterRules' modifying pass sees it (V2-B1).
  - `src/Resolver.ps1` Get-ShellParameterMap section 8.9.1 (V2-B1): whole-word single-dash lookup before the one-letter cluster split (find `-delete`/`-exec`/`-fprint` match, `=`-attached and next-token values); `double_dash_ends_options:false` keeps scanning after `--`; `/`-prefixed words are DOS options ONLY when the entry declares `/`-style params (so `/opt/app` is a value); value-consumption guard `looksLikeOption` (a bare `-` is a value, never an option); AST input passes exact argv via `-Argv`.
  - `src/Resolver.ps1` write_path evaluation: new `Resolve-WritePathRule` helper - every value of the option goes through `Resolve-BashAstPath` (discard targets allow; `-` allows only with `dash_is_stdout`, else it is a file named `-` for the ladder; option present with no value asks); an ask carries the ladder reason (Tier modifying); an allowed real file stamps Tier `editable_path` (review M1), discard-only stays `read_only`. `Evaluate-ParameterRules` gained `-Ctx` (remote flag + working folder) and routes write_path rules through the helper in its modifying pass; `Test-ParamRule` gained the `write_path` presence case.
  - `src/BashAst.ps1` `Resolve-BashAstPath`: relative paths are only joined onto `-Cwd` when Cwd is non-empty - an empty Cwd (PowerShell outer-shell path) now falls through to `Resolve-PathPolicy` and resolves against the real current folder (root cause of BA-S6-02: `./data.json` became `/data.json` and asked).
  - root `config.json` S6 command rules mirrored from `config.s6.json` (BA-S6-root-config-sync): CLI_Tools.read_only ssh-keygen/nc/splunk allowlists, strictness_gated ssh, curl `-o` write_path (dash_is_stdout) + `-K` modifying, find entry (default read-only, `double_dash_ends_options:false`, `-delete` modifying, `-fprint` write_path), sort `-o` write_path, git `--output` write_path + `--ext-diff` modifying, Linux history read-only fix (`history\z`, `history [0-9]+\z`) + `history -*` modifying, path names, grep variants.
  - `src/Simulate-Hook.ps1` (new, review M2): replays a one-command-per-line corpus through Invoke-Classify; `-OuterShell powershell|bash` rewrites shell_resolution (rules=[] + default per-OS) in a temp config copy, `-DisableLlm` turns llm_second_opinion/llm_third_opinion off in that copy; prints `[n] decision<TAB>command<TAB>reason` per line + a summary line.
- Currently working on: both-runtime full regression, then the S6 commit.
- Tests / checks: S6 slice 11/11 (8 config-validation + 67/67 XML under ps51+pwsh7 + root-config-sync); full bash-ast suite 100/101 (the 1 remaining = BA-S7-root-config-ast, unimplemented S7); Python golden contract 69/69; `src/Run-AllTests.ps1` pwsh 7 GRAND TOTAL 1820 / Passed 1819 / Failed 1 (the 1 = S7); powershell.exe 5.1 full regression in progress.
- Potential issues / blockers: corpus file `C:\temp\logs\prehook\ssh.txt` is ABSENT on this PC (the directory holds dated .log/.records.jsonl files but no ssh.txt), so the S6.5 ssh.txt replay cannot run; per the coding-agent prompt this is recorded here and in PROGRESS.md. Simulate-Hook is verified with a smoke corpus instead.
- Next hour plan: confirm the 5.1 regression, delete scratch probes, commit S6, then S7 (root config classifier ast, fixture migration, CURRENT-DESIGN.md, release criteria).

## 2026-12-23 00:55 - Hour 6 (S7: rollout switch + docs)
- What I did:
  - S7.1 root `config.json`: added the `bash_ast` block with `"classifier": "ast"`, `log_both: true`, empty `executable`/`tree_sitter_bash_path` (falls back to the Install-BashAst.ps1 default venv), `expected_versions` (tree-sitter 0.25.2 / tree-sitter-bash 0.25.1), the sidecar bounds (startup 2000 / request 500 / wall 2200 ms, 64 KiB, 64 req/call, depth 4), `arithmetic_values: "strict"`, `on_unavailable: "ask"`, and the `dynamic_args_safe` list. JSON validated (ConvertFrom-Json) and Load-Config compiles it.
  - Fixture migration decision (design 8.12.5 item 3): the live suites (`test/live/config.json`, `config.strict.json`) STAY pinned to `classifier: "legacy"` forever - `Sync-Fixtures.ps1` re-pins them and REFUSES to sync otherwise, so the ~1000-case live expectations stay stable while the shipped root config runs `ast`. Suites with unresolved cases stay pinned by design; no live suite expectation was changed.
  - `docs/superpowers/CURRENT-DESIGN.md` updated: section 1 (bash AST classifier front-end paragraph), section 2 (new BashAst.ps1 / bash_ast.py / Simulate-Hook.ps1 rows; ConfigLoader/Parser/Resolver/Classifier rows extended for bash_ast, shell_resolution, write_path, Get-ShellParameterMap), section 4 (bash_ast + shell_resolution schema, write_path rule kind, double_dash_ends_options, dash_is_stdout), section 9 (bash-ast suite + live-fixture legacy pin).
  - Release criteria (design 8.10 item 5) status recorded (see below).
- Currently working on: final both-runtime regression, then the S7 commit.
- Tests / checks: S7 slice 3/3 (root-config-ast, live-fixtures-pinned, fixtures-valid); full bash-ast suite 101/101; Python golden contract 69/69; `src/Run-AllTests.ps1` pwsh 7 GRAND TOTAL 1820/1820/0 AND powershell.exe 5.1 1820/1820/0 (bash-ast 101/101 inside both) - zero legacy regressions.
- Release criteria (8.10): (a) zero AST wrong-allows - the ssh.txt / Linux Claude / Codex corpus replays CANNOT run (corpus files absent on this PC, recorded since Hour 5); the 101-case bash-ast suite + 69-case Python contract are the available ground-truth evidence. (b) every disagreement reviewed - n/a without the corpus; `log_both: true` keeps dual-run logging armed so real usage accumulates disagreements for `Compare-BashAstRuns.ps1`. (c) all suites green under 5.1 and pwsh 7 - MET (1820/1820 both). (d) p95 added latency <= 400 ms cold sidecar - MET: cold handshake 63.5 ms, first request 2.3 ms, warm p95 0.4 ms (probe over 10 representative commands).
- Potential issues / blockers: corpus replay (criteria a/b) remains deferred until ssh.txt and the Linux logs are regenerated on this PC; the shipped `ast` default is fail-closed (`on_unavailable: "ask"`) and one-word rollback (`classifier: "legacy"`), so the deferral is bounded.
- Next hour plan: commit S7. Legacy bash code deletion is explicitly a LATER commit (design 8.12.5 / section 9.1) after the release criteria hold for a full review period.
