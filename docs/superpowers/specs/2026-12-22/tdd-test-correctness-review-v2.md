# TDD Test Correctness Review - Round 2

## 1. Summary

### 1.1 Scope

This review checks commit `4147925` (`Fix TDD suite findings from correctness review`) and the reply in `tdd-test-correctness-review-response.md` against `tdd-test-correctness-review.md`, `bash-ast-linux-design.md`, and `bash-ast-linux-parsing-spec.md`.

Every modified and newly added test case was verified against GNU Bash (`bash -n` and `bash -c`), the PowerShell parser (`powershell.exe` 5.1 and `pwsh` 7), and `Load-Config`.

### 1.2 Verdict

Approve after fixing two blocking bugs introduced in new test cases (R2-1 and R2-2) and considering two small hardening adjustments (R2-3 and R2-4):

1. Seventeen of the twenty-one Round-1 items are cleanly fixed and verified.
2. R2-1 (`BA-S4-X19`) uses valid bash syntax and will fail its own `reason-contains="parse error"` check on a compliant implementation.
3. R2-2 (`BA-S3-E42`) has broken nested quoting that fails at depth 1 with a bash syntax error before ever testing `max_depth`.
4. R2-3 (`BA-S3-80`) and R2-4 (`BA-S3-E36`) are non-blocking timing and slice-order refinements that prevent false failures during slice-by-slice execution.

### 1.3 Validated Corrections from Round 1

All three factual corrections in `tdd-test-correctness-review-response.md` are confirmed:

1. Remote `curl -s -o NUL` was already covered by `BA-S6-E17` in `test-cases.s6.xml`; adding `BA-S6-E24` (`> NUL`) completes the remote NUL checks.
2. `xargs` guard 1 (`xargs sh`) was already covered by `BA-S3-26`, and the allowed `xargs grep` case in `test-cases.s3-direct.xml` is `BA-S3-E19` rather than `BA-S3-E25`; adding `BA-S3-E43` through `BA-S3-E45` completes all four `xargs` guards.
3. A clean git checkout has 87 tracked fixture configuration files (54 valid and 33 invalid), whereas the workspace used in Round 1 also contained four untracked directories under `test/config/`.

## 2. Blocking Test Bugs in Commit 4147925

### 2.1 R2-1: BA-S4-X19 Uses Valid Bash Syntax

Commit `4147925` added `BA-S4-X19` at lines 320-324 of `test-cases.s4-both.xml` to test the cross-grammar parse-error guard when the outer shell is `bash`:

```xml
<test-case category="BA-S4-X19" expected="ask" host-os="windows" ide="ClaudeCode" outer-shell="auto" reason-contains="parse error">
  <description>bash outer with PowerShell-only syntax asks parse error</description>
  <tool-name>Bash</tool-name>
  <copilot-command><![CDATA[Get-ChildItem | Where-Object { $_ -eq 'x' }]]></copilot-command>
</test-case>
```

Why this test fails on a compliant implementation:

1. In GNU Bash and `tree-sitter-bash` 0.25.1, the command `Get-ChildItem | Where-Object { $_ -eq 'x' }` is valid bash syntax.
2. `{` and `}` are reserved words in bash only in command-head position; after `Where-Object` they are parsed as ordinary literal argument words, and `$_` is a valid bash `simple_expansion`.
3. Running `bash -n` confirms zero syntax errors (`exit 0`, empty stderr):

```bash
bash -n -c "Get-ChildItem | Where-Object { $_ -eq 'x' }"
```

4. Consequently, `Get-BashAst` returns `ok: true` with `errors: []`, and `Expand-BashInvocation` (Section 8.4.5 of `bash-ast-linux-design.md`) returns `ask` with reason `"dynamic argument to Where-Object" -> reason-contains="parse error"` fails.

Drop-in fix for `BA-S4-X19` (verified 0 PowerShell parse errors and bash `-n` exit code 2, syntax error near unexpected token `'$x'`):

```xml
<test-case category="BA-S4-X19" expected="ask" host-os="windows" ide="ClaudeCode" outer-shell="auto" reason-contains="parse error">
  <description>bash outer with PowerShell-only syntax asks parse error</description>
  <tool-name>Bash</tool-name>
  <copilot-command><![CDATA[foreach ($x in @(1, 2)) { $x }]]></copilot-command>
</test-case>
```

### 2.2 R2-2: BA-S3-E42 Has Broken Bash Quoting at Depth 1

Commit `4147925` added `BA-S3-E42` at lines 740-744 of `test-cases.s3-direct.xml` to test wrapper recursion depth above `max_depth` (4):

```xml
<test-case category="BA-S3-E42" expected="ask" host-os="linux" ide="ClaudeCode" outer-shell="auto">
  <description>wrapper recursion depth above max_depth asks</description>
  <tool-name>Bash</tool-name>
  <copilot-command><![CDATA[bash -c "bash -c 'bash -c \"bash -c '\''bash -c \\"ls /tmp\\"'\''\"'"]]></copilot-command>
</test-case>
```

Why this test is vacuous:

1. Inside the outer double-quoted string `"..."`, the sequence `\\"` unescapes `\\` to a single literal backslash and the immediately following `"` closes the outer double-quoted string right before `ls /tmp`.
2. Layer 0 therefore passes a truncated string with an unterminated single quote to Layer 1 (`bash -c`), which fails at depth 1 with a bash syntax error and never reaches depth 2 or `max_depth = 4`:

```text
exit=2
stderr: -c: line 1: unexpected EOF while looking for matching `''`
```

3. Because `BA-S3-E42` has no `reason-contains` attribute, it passes via bash parse error even if `max_depth` is never implemented.

Drop-in fix using a single-word inner command (`pwd`) that requires no innermost quotes (verified `exit 0` across all 5 nested shells in real `bash`), plus `reason-contains="depth"` and a 4-layer `allow` boundary control:

```xml
<test-case category="BA-S3-E42" expected="ask" host-os="linux" ide="ClaudeCode" outer-shell="auto" reason-contains="depth">
  <description>wrapper recursion depth above max_depth (5 &gt; 4) asks</description>
  <tool-name>Bash</tool-name>
  <copilot-command><![CDATA[bash -c 'bash -c "bash -c '\''bash -c \"bash -c pwd\"'\''"']]></copilot-command>
</test-case>
<test-case category="BA-S3-E42B" expected="allow" host-os="linux" ide="ClaudeCode" outer-shell="auto">
  <description>wrapper recursion depth at max_depth (4 == 4) allows</description>
  <tool-name>Bash</tool-name>
  <copilot-command><![CDATA[bash -c "bash -c 'bash -c \"bash -c pwd\"'"' [unclear: final quoting in screenshot]]]></copilot-command>
</test-case>
```

## 3. Recommended Hardening Fixes

### 3.1 R2-3: BA-S3-80 Wall-Clock Budget Seam Timing

In `Run-Tests.ps1` (lines 707-749), `BA-S3-80-wall-budget` runs `bash -c "bash -c 'ls /tmp'"` (3 parser requests) with `Start-Sleep -Milliseconds 800` inside `$script:BashAstOverride` against `config.wall-budget.json` (`max_wall_ms = 2200`).

1. Before Call 3 starts, elapsed time is roughly `1610 ms < 2200 ms` (`590 ms` remaining). Unlike `ReadLineAsync().Wait(590)` on a subprocess pipe, an in-process `$script:BashAstOverride` sleep cannot be preempted mid-call and returns `{ ok = $true }` at `~2420 ms`.
2. If `Get-BashAst` checks `$wallWatch.ElapsedMilliseconds >= $maxWallMs` only before calling `$script:BashAstOverride` (and not after it returns), Call 3 succeeds, no fourth call occurs, and `Invoke-Classify` returns `allow` instead of `ask`.
3. `2420 ms` plus the `log_both: true` legacy pass leaves less than `550 ms` of headroom below the `$sw.ElapsedMilliseconds -lt 3000` check on a busy machine.

Recommended adjustment:

1. Set `"max_wall_ms": 1000` in `config.wall-budget.json` (valid per Section 8.9 of `bash-ast-linux-design.md`, minimum 500).
2. Sleep `450 ms` per override call and nest 4 levels (`bash -c "bash -c 'bash -c \"ls /tmp\"'"`) so Call 3 crosses `1000 ms` at `1350 ms`, Call 4 catches pre-call-only checks, and total runtime stays near `1.4 s` (well below `3000 ms`).

### 3.2 R2-4: BA-S3-E36 Slice Placement for ENV

`BA-S3-E36` (`ENV=/tmp/evil.sh sh -c ls`) was added to `test-cases.s3-direct.xml` (executed in `-Slice S3`), whereas Section 8.4.8(4) of `bash-ast-linux-design.md` adds only `PS4` and `CDPATH` in S3, and Section 15(5) plus line 173 of `CODING-AGENT-PROMPT.md` schedule `PAGER`, `BASH_ENV`, `ENV`, and `PROMPT_COMMAND` in S6 alongside `BA-S6-12`, `BA-S6-21`, and `BA-S6-22`.

To avoid a slice-ordering failure during `-Slice S3`, either:

- Move `BA-S3-E36` from `test-cases.s3-direct.xml` into `test-cases.s6.xml`, or
- Update the S3 summary in `CODING-AGENT-PROMPT.md` so the coding agent adds `ENV` (or all Section 15(5) denied variables) during S3.

### 3.3 R2-5: Additional Non-Blocking Assertions

Three small optional checks would close minor remaining gaps:

1. `OuterShell` assertions in S2: `test-cases.s2.xml` now verifies `shell-source` on all 16 cases, but `$res.OuterShell` is still checked only on `BA-S2-14` (`windows + ClaudeCode + Bash`). Because `ls /tmp` and `Get-Date` both allow under `classifier: legacy` regardless of outer shell, adding a short loop in `Invoke-S2Checks` to assert `$res.OuterShell` across the S2.4 tuples (`DSH`, `Codex`, `macos`, `os-default`) would catch a swapped `powershell` / `bash` mapping.
2. Boundary control for `max_requests_per_call`: adding `ls /tmp` (`allow, 1 request <= 1`) to `test-cases.s3-limits.xml` guards against an off-by-one (`>=` vs `>`) request-budget check.
3. Tracked-file discovery in `Get-PinnedConfigFiles`: using `git ls-files` in `Run-Tests.ps1` when inside a git worktree (with `Get-ChildItem` fallback) prevents untracked local scratch folders in other clones from failing `BA-S0-08` after `git pull`:

```bash
git -C $repoRoot ls-files -- 'test/config'
```

## 4. Round-1 Verification Checklist

Status of every Round-1 finding in commit `4147925`:

1. Item 1.1 (`-Slice all` contradiction between S0/S1 and S7): verified fixed via `$script:IsAllSlices`, `BA-S7-live-fixtures-pinned`, and `BA-S7-fixtures-valid` in `Run-Tests.ps1`.

2. Item 1.2 (hardcoded 54/33 fixture baseline): verified fixed via dynamic filename classification and `config-check` exclusion (optional `git ls-files` refinement noted in Section 3.3).
3. Item 1.3 (`BA-S3-E34` `expected="allow"` vs `"ask"`): verified fixed in `test-cases.s3-direct.xml`.
4. Item 1.4 (`META-S0-08` premature `legacy-decision` in S0): verified fixed in `meta-runner-checks.xml`.
5. Item 1.5 (S2 missing `shell-source` assertions): verified fixed in `test-cases.s2.xml` and `meta-shell-source-checks.xml`.
6. Item 1.6 (`BA-S1-23` over-constrained `grammar_gap`): verified fixed in `BA-S1-23.json`.
7. Item 1.7 (`redirects[].fd` integer contract and explicit `0<`): verified fixed in `test_bash_ast.py`, `CODING-AGENT-PROMPT.md`, and `BA-S1-67.json`.
8. Item 1.8 (`BA-S3-56` 1 ms request-timeout race): verified fixed via `$script:BashAstOverride` in `Run-Tests.ps1`.
9. Item 1.9 (`BA-S5-14` dual-pass check and `BA-S3-79` `ssh web1` check): verified fixed via `BA-S5-14`, `BA-S5-14L` in `test-cases.s5-drilldown.xml`, and `BA-S3-79-ssh-command-text` in `Run-Tests.ps1`.
10. Missing spec checks (`BA-S3-80`, `BA-S0-09`, `BA-S3-55`, `S0.3(7)` fallback warning, `META-S0-04`, and `BA-S6-root-config-sync`): verified fixed (timing refinement for `BA-S3-80` noted in Section 3.1).
11. Missing edge cases (`ENV`, `SRANDOM`, `OPTIND`, `HISTCMD`, `declare -i`, `typeset -i`, `xargs` P4 guards, remote `> NUL`, `KnownHostsCommand`, and `Get-NativeArgv` indexing note): verified fixed (slice placement for `ENV` noted in Section 3.2).
12. Cross-grammar parse-error and `max_depth` cases (`BA-S4-X18`, `BA-S4-X19`, `BA-S3-E42`, and `BA-S3-LE01..LE02`): `BA-S4-X18` and `BA-S3-LE01..LE02` are verified; `BA-S4-X19` and `BA-S3-E42` need the fixes in Sections 2.1 and 2.2.
