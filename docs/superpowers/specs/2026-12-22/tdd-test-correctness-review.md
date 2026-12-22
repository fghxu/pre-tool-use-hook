Overall coverage is broad (~370 XML cases, 62 Python golden files, 6 captured native-argv goldens, and 39 fixture configs), and P1 / P2 regexes, `argv-golden` captures, and S5 scripts (`big.sh` = 652 bytes > 512) are accurate. However, there are **9 concrete test-correctness bugs** (several of which will guaranteed-fail against a 100% spec-compliant implementation or pass vacuously) plus 12 missing spec/edge cases.

## 1. Test-Correctness Bugs (Must Fix Before Overnight Run)

### 1.1 `Run-Tests.ps1` default `-Slice all` is mathematically impossible to pass (`S0` / `S1` vs `S7` contradiction)

- **Where:** `Run-Tests.ps1` lines 298–318 (`BA-S0-08-pinned-block`), 345–361 (`BA-S1-C11`), 719–732 (`BA-S7-all-fixtures-ast`), and 739–750.
- **Bug:** When `Run-Tests.ps1` runs without `-Slice` (`$Slice = 'all'`, which is how `src/Run-AllTests.ps1` runs registered suites starting in `S0`), it executes **both** `Invoke-S0Checks` / `Invoke-S1Checks` **and** `Invoke-S7Checks` in one run:
  - `BA-S0-08-pinned-block` and `BA-S1-C11` require **every** file in `Get-PinnedConfigFiles` to have `bash_ast.classifier == "legacy"`.
  - `BA-S7-all-fixtures-ast` requires **every** file in the exact same `Get-PinnedConfigFiles` list to have `bash_ast.classifier == "ast"` (and `BA-S7-root-config-ast` requires repo-root `config.json` to be `"ast"`).
- **Two further bugs inside `BA-S7-all-fixtures-ast`:**
  1. `Get-PinnedConfigFiles` includes `test\config\live\config*.json`, which Design §8.12.3(1) and Spec `BA-S0-09` explicitly require `Sync-Fixtures.ps1` to **keep pinned to `"legacy"`** even after `S7`.
  2. Design §8.12.5(3) / Spec `S7.1(1)` explicitly allow suites with unresolved cases to stay pinned to `"legacy"`.
- **Impact:** `src/Run-AllTests.ps1` fails on slices `S0–S6` (because `S7` runs inside `-Slice all`), and **still fails at `S7`** (because `BA-S0-08-pinned-block` and `BA-S1-C11` fail once fixtures flip to `"ast"`).

### 1.2 `BA-S0-08-load-baseline` hardcodes 54 valid / 33 invalid (87 files), which fails in this workspace (91 files: 57 / 34)

- **Where:** `Run-Tests.ps1` lines 63–74 and 321–329; `CODING-AGENT-PROMPT.md` lines 3, 125, 178, 193.
- **Bug:** The suite was authored in another clone (`C:\git\cc\pretoolhook`) with 87 tracked configs (54 valid + 33 invalid). In `C:\git\cc\pre-tool-use-hook`, the 4 untracked folders from Spec `S0.6` (`chef-parameter-commands`, `git-parameter-commands`, `hook-simulation`, `tar-parameter-commands`) are present, giving **91 files (57 valid, 34 invalid — verified live)**. Also, `Get-PinnedConfigFiles` omits `'config-check'` from `$skipDirs` even though Spec `S0.6` excludes it, and `CODING-AGENT-PROMPT.md` hardcodes `C:\git\cc\pretoolhook`.

### 1.3 `BA-S3-E34` has `expected="allow"` contradicting both its own `<description>` and Design §8.4.8

- **Where:** `test-cases.s3-direct.xml` lines 705–709.
- **Bug:**

```xml
<test-case category="BA-S3-E34" expected="allow" host-os="linux" ide="ClaudeCode" outer-shell="auto">
  <description>array assignment then arithmetic with subscript variable asks</description>
  <tool-name>Bash</tool-name>
  <copilot-command><![CDATA[a[0]=1; echo $((a[0] + 1))]]></copilot-command>
</test-case>
```

In bash, `a[0]='b[$(cmd)]'; echo $((a[0]))` executes `cmd`. Under Design §8.2(9) and §8.4.8(2), `a[0]` inside `$((a[0] + 1))` is not a plain scalar `name` whose writes are provably numbers (`a[0]=1` is a subscript assignment and `a[0]` is a subscript operand / `other`), so a spec-compliant implementation returns `ask` — matching the `<description>`, not `expected="allow"`.

### 1.4 `META-S0-08-legacy-decision-ok` breaks Spec `S0.3(2)` in Slice `S0` (and on non-bash calls in `S3+`)

- **Where:** `meta-runner-checks.xml` lines 37–41; `Run-Tests.ps1` lines 284–291.
- **Bug:** `META-S0-08` asserts `legacy-decision="allow"` on `Get-Date` (`host-os="windows"`, `ide="Copilot"`, `run_in_terminal`) using `config.meta.json` (`log_both: false`) during Slice `S0`:
  - Spec `S0.3(2)` specifies that `ast-decision` and `legacy-decision` are "read from the `BashAstLog` stamped on the classify result".
  - In `S0`, `Classifier.ps1` is untouched (`BashAstLog` is added in `S3.2(4)`). Even in `S3+`, Spec `S3.3(3)` states a pure PowerShell call with no bash parts and `log_both: false` runs one pass with no `BashAstLog`.
  - Requiring `META-S0-08` to pass in `S0` forces `TestRunner.ps1` to synthesize `legacy-decision = $result.Decision` when `BashAstLog` is `$null`, masking missing `BashAstLog` stamps later.

### 1.5 `test-cases.s2.xml` (`BA-S2-01..20`) is completely vacuous — zero `shell-source` or `OuterShell` assertions

- **Where:** `test-cases.s2.xml` lines 5–85; `Run-Tests.ps1` lines 434–471.
- **Bug:** Spec `S0.3(2)` added `shell-source="table|os-default|os-default(ide-uncertain)"` specifically for `S2.4` (`BA-S2-01..12`), yet **zero** cases across all 13 XML files set `shell-source="..."`! Every case in `test-cases.s2.xml` runs `ls /tmp` or `Get-Date` under `classifier: legacy` and checks only `expected="allow"`. Both commands already return `allow` regardless of `OuterShell` or `ShellSource`. Even a stub `Resolve-OuterShell` hardcoded to `@{ Shell = 'bash'; Source = 'table' }` passes 100% of `Invoke-S2Checks` (since `BA-S2-13` and `BA-S2-14` only inspect `windows + ClaudeCode + Bash`).
- **Secondary bug in `BA-S2-11` / `BA-S2-12`:** Spec `S2.4` requires "`payload decided by vote (no transcript_path) -> os-default(ide-uncertain)`". When `TestRunner.ps1` builds synthetic payloads for `ide="auto"`, if it includes an ISO `timestamp` without `permission_mode`, `HookAdapter.ps1` Signal 8 (`timestamp` present && `permission_mode` absent) fires **decisively** as `Copilot` (`Decisive = $true`, `Source = "table"`), never reaching the majority-vote fallback!

### 1.6 `golden/BA-S1-23.json` over-constrains `G3` (`cat <<A <<B`) to `kind: "grammar_gap"`

- **Where:** `BA-S1-23.json`.
- **Bug:** Design §8.3 `G3` states "two heredocs on one line give a parse error and bogus commands. Guard: `ok false => ask`" and Spec `S1.4 BA-S1-23` specifies `-> ok false` (just like `G2` in `BA-S1-22.json`, which checks `{"ok": false}`). Unlike `G1` / `G5` / `G6`, `tree-sitter-bash 0.25.1` already flags `cat <<A <<B` as a syntax error (`kind: "error"`), so requiring `errors_contains: [{"kind": "grammar_gap"}]` fails a spec-compliant sidecar unless an undocumented custom `G3` detector is added.

### 1.7 `golden/BA-S1-09.json` expects integer `"fd": 2` vs `prototype/bash_ast.py` string `"fd": "2"`

- **Where:** `BA-S1-09.json` vs `bash_ast.py` lines 201, 213, 215.
- **Bug/Trap:** `BA-S1-09.json` matches Spec `S1.4` (`redirect fd 2`) with JSON integer `2`, whereas the prototype starting point sets `fd = _txt(c) ("2")` and checks `if kind in ("read", "readwrite")` and `(fd in (None, "0"))`. Converting `fd` to `int` for `BA-S1-09.json` without changing line 215 to `fd in (None, 0)` silently drops `stdin` tracking on explicit `0< file.txt`! (Add a golden/test for `0< file.txt` alongside `fd: 2`.)

### 1.8 `BA-S3-56-request-timeout` races a 0.31 ms warm C parse against `request_timeout_ms = 1`

- **Where:** `Run-Tests.ps1` lines 601–613; `config.timeout-small.json`.
- **Bug:** `config.timeout-small.json` keeps `startup_timeout_ms: 2000` (so cold startup + "hello" succeed) and sets `request_timeout_ms: 1`, then sends `'ls /tmp'`. Per Design §8.2, warm sidecar parse latency is **0.31 ms**, which routinely finishes **under 1 ms** on an unloaded machine, returning `allow` instead of timing out! Spec `S3.7` explicitly designed `BA-S3-56` as a `seam:` test (or a mock sleeping Python script), not a 1 ms wall-clock race.

### 1.9 Weakened assertions on `BA-S5-14` (`B17`) and `BA-S3-79` (`M1`)

- **Where:** `test-cases.s5-drilldown.xml` line 65 (`BA-S5-14`); `test-cases.s3-direct.xml` line 299 (`BA-S3-79`).
- **Bugs:**
  - `BA-S5-14` (`B17`): Spec `S5.4` requires `log_both: true` on `bash ./scripts/safe.sh -> "allow; neither result mentions 'recursive script invocation'"`. The XML only checks `reason-not-contains="recursive script invocation"` on the primary (`ast`) pass and omits `legacy-decision` / checking the second pass! If `Reset-ScriptDrilldownState` is forgotten between dual-run passes, Pass 1 (`ast`) still succeeds and only Pass 2 (`legacy`) falsely asks `'recursive script invocation'`, so `BA-S5-14` passes despite the `B17` bug! (At minimum add `bash-classifier="legacy" ast-decision="allow"` or inspect both passes in `Run-Tests.ps1`.)
  - `BA-S3-79` (`M1`): Spec `S3.8` requires verifying that the `ssh` wrapper sub-result's `.Command` is `"ssh web1"` (not `"ssh web1 \"cat /etc/hosts\""`). The XML only checks `expected="allow" subresult-origin="bash-ast"`.

## 2. Missing Spec Cases & Missing Edge Cases

Missing numbered cases from `bash-ast-linux-parsing-spec.md`

1. `BA-S3-80` (`m3` wall-clock budget — completely missing): Spec `S3.7` requires a seam test where each sidecar request takes 900 ms (`max_wall_ms = 2200`) across ≥3 requests (`ssh -> bash -c -> heredoc`), verifying the budget trips with `"bash parser unavailable"` and total classify time stays < 3000 ms. Not present anywhere in `Run-Tests.ps1` or XML.
2. `BA-S0-09` (`Sync-Fixtures.ps1` pin guard — completely missing): Spec `S0.4` requires running `test\config\live\Sync-Fixtures.ps1` against a temporary root config with `classifier = "ast"` and asserting produced live fixtures still have `classifier = "legacy"`.
3. `BA-S3-55` (handshake version mismatch when `tree_sitter_bash_path` is empty): `Run-Tests.ps1` line 590 labels `BA-S3-58` as `# BA-S3-55/58`, but only tests `tree-sitter.json` 0.24.0 on disk (`BA-S3-58`), never testing a "hello" response reporting `tree_sitter_bash = "0.25.0"` against `expected_versions` (`BA-S3-55`).
4. Spec `S0.3(7)` & `BA-S0-04` & `shell-source` meta-check:
   - No test verifies `TestRunner.ps1` prints a warning when `-ConfigPath` is omitted (falling back to repo-root `config.json`).
   - `META-S0-04` explicitly sets `bash-classifier="legacy"` instead of omitting `bash-classifier` to test `BA-S0-04` (fixture config default).
   - `meta-runner-checks.xml` never tests a failing/passing `shell-source="..."` assertion.
5. Repo-root `config.json` S6 rule sync (`Spec S6.2(4)`): `Invoke-S6Checks` tests `config.s6.json` (already pre-populated in git) and **never checks** that repo-root `config.json` received the S4/S6 entries (`ssh`, `write_path` on `curl / find / sort / git`, `history fix`, `nc P1`, `splunk P2`, `ssh-keygen`, `path names`, `grep variants`).

Missing security & parser edge cases from `bash-ast-linux-design.md`

6. Denied `ENV` variable (§15 item 5): `PAGER`, `BASH_ENV`, `PROMPT_COMMAND`, `PS4`, and `CDPATH` are tested, but `ENV` (`ENV=/tmp/evil.sh sh -c ls -> ask`) has **zero** test cases.
7. Other assignment-time arithmetic variables (§8.4.8 rule 2, `BA-S3-120`): Only `RANDOM='a[$(rm -rf /opt/app)]'` is tested; `SRANDOM`, `OPTIND`, `HISTCMD`, and `declare -i x='a[$(rm -rf /opt/app)]'` / `typeset -i (+=)` are untested in both `strict` and `lenient` modes.
8. `NUL` discard target on remote Linux vs local Windows (§9.3 item 3, `V2-B4`): Design states `NUL` is a discard target **only** for a local path on a Windows host (`ssh web1 "cd /etc && echo hi > NUL"` writes `/etc/NUL` on Linux and **must `ask`**, and `ssh web1 "cd /etc && curl -s -o NUL http://x"` **must `ask`**). Neither is tested!
9. Parse-error no-silent-reroute guard (§8.1 item 6): When `Resolve-OuterShell` picks `bash` (e.g., `windows + ClaudeCode + Bash`) on valid PowerShell syntax that is a bash syntax error, or picks `powershell` on bash-only syntax (`Get-ChildItem | Where-Object { $_ }`), the decision must be `ask` and the reason must state which shell/source chose the grammar (`(outer shell powershell via table) / bash parse error`) with **no silent fallback** to the other grammar. Only tested for invalid PS (`ssh web1 "uptime"`) in `BA-S4-37`), not for cross-grammar valid commands.
10. Wrapper recursion depth > `max_depth` (4) & `max_requests_per_call` (64) (§8.5.1, §10 item 4): Neither `bash -c "bash -c \"bash -c 'bash -c \\\"bash -c ls\\\\\"'\"'"` (depth > 4 => ask) nor exceeding `max_requests_per_call` has a test case.
11. `xargs` P4 guards 1–3 under Bash AST (§8.5.3): `BA-S3-81` tests guard 4 (`cat list.txt | xargs rm -> ask`), and `BA-S3-E25` tests an allowed `xargs grep`, but **guards 1–3** (`echo evil.sh | xargs bash`, `echo calc | xargs -I{} {}`, `echo id | xargs -I{} bash -c '{}'`) are missing from `S3`.
12. `Get-NativeArgv` `Argv` indexing contract (§8.6 / `S4.3`): `BA-S4-G01.json–G06.json` capture `sys.argv[1:]` (arguments after the command head `ssh / docker`, so `legacy[0]` is `"-i"`, not `"ssh"`), and `Run-Tests.ps1` line 680 compares `$got.Argv` directly to that list. That works cleanly as long as `Get-NativeArgv` documents/implements `Argv` as post-head arguments `CommandElements[1..]` (worth noting in §4.3 or `CODING-AGENT-PROMPT.md` so the coding agent doesn't include `argv[0] = "ssh"` first). Also add `KnownHostsCommand` (`ssh -o KnownHostsCommand="..."`) alongside `ProxyCommand` and `LocalCommand` in `S4`.
