# Design: AST-Structural PowerShell Routing, CLI_Tools Consolidation, and Inline Python AST Certification (v6 Final Approved, OCR-Friendly Edition)

Date: 2026-12-18 (v6.1 Final Approved, Post-Review v6; incorporates P1 through P8, V5-B1 through V5-B5, V5-M1, V5-M2, Section 6 minor items, V5-R1 through V5-R7b, and V6-R1 through V6-R5) **Status:** FINAL APPROVED (v6 review v5 approved with P1 through P7 folded in; ready for red/green TDD implementation)

**Related files in repo:**

- Canonical design doc: `docs/superpowers/specs/2026-12-18-ast-domain-cli-tools-python-design.md`
- Companion spec doc: `docs/superpowers/specs/2026-12-18-ast-domain-cli-tools-python-spec.md`
- Review history:
  - `docs/superpowers/specs/2026-12-18-ast-domain-cli-tools-python-review.md` (V1)
  - `docs/superpowers/specs/2026-12-18-ast-domain-cli-tools-python-review-v2.md` (v2)
  - `docs/superpowers/specs/2026-12-18-ast-domain-cli-tools-python-review-v3.md` (v3)
  - `docs/superpowers/specs/2026-12-18-ast-domain-cli-tools-python-review-v4.md` (v4)
  - `docs/superpowers/specs/2026-12-18-ast-domain-cli-tools-python-review-v5.md` (v5)
- Empirical log report: `doc/2026-12-prehook-unclassified-analysis.md`
- Baseline design doc: `docs/CURRENT-DESIGN.md` (1,706/1,706 checks recorded 2026-11-29; Slice 0 re-records exact count on starting HEAD 6b85d4c+)

**OCR-Safe Notation Note:**

- This file uses pure 7-bit ASCII only so screenshots and OCR never silently turn smart quotes or em-dashes into ordinary ASCII quotes or hyphens.
- Unicode codepoints are written explicitly as U+XXXX or \uXXXX or PowerShell [char]0xXXXX.
- Double underscores are two underscore characters (__), e.g., `__name__`.

## 1. Motivation, Live Security Holes, and Empirical Findings

### 1.1 Priority 1 -- Live False-ALLOW Security Holes Discovered

Code and runtime probes on HEAD (6b85d4c, pwsh 7.4) confirmed that the misrouting and AST/fallback gaps are **active false-ALLOW security vulnerabilities**, not merely noisy log labels. Today, every command class below auto-approves with Decision = allow:

1. **PowerShell if / foreach / if-else blocks routed to Linux:**

```powershell
if ($true) { Remove-Item C:\Windows\x -Recurse }
foreach ($f in $files) { Remove-Item $f -Force }
if (Test-Path x) { Get-Date } else { Stop-Service Spooler }
```

Why allowed today: Get-CommandDomain routes to `'linux'`; Split-NotInQuotes keeps the `{ ... }` block whole; Resolver Step 2.5c looks for bash "then" or "do", finds none, and blanket-allows the entire block.

2. **Mixed cmdlet + unsafe .NET method statement:**

```powershell
$s = Get-Service X; $p = $s.Stop()
```

Why allowed today: Get-Service makes `$astCommands.Count` equal 1; non-cmdlet AST statements like `$s.Stop()` are skipped whenever `$astCommands.Count` is greater than 0.

3. **Unsafe expressions inside arguments of an allowed cmdlet:**

```powershell
Get-ChildItem *.tmp | ForEach-Object { $_.Delete() }
Write-Output ($svc.Stop())
Write-Host "$($svc.Stop())"
```

Why allowed today: `Test-SafeAst` treats an allowed `CommandAst` (such as `ForEach-Object` or `Write-Output`) as an opaque leaf without walking `CommandElements[1..]`.

4. **PowerShell provider-drive writes via variable syntax OR content/item cmdlets (B4, V5-B1 / P1):**

```powershell
${alias:Get-Date} = 'Remove-Item'; Get-Date
$alias:ls = 'Remove-Item'; ls C:\x
Set-Content function:Get-Date 'Remove-Item C:\x -Recurse'; Get-Date
Set-Content env:GIT_PAGER calc; git log -1
```

Why allowed today: `Test-SafeAst` accepts any `VariableExpressionAst` on the left-hand side regardless of PSProvider drive (`alias:`, `function:`, `${C:\file.txt}`, `HKLM:`, or `$env:GIT_PAGER`), and `strictness_gated` Set-Content writes to `function:`, `alias:`, `env:`, and `Provider::` paths in normal mode without inspecting the target provider.

5. **Piped stdin, inherited wrapper stdin, and positional script operands to shells (V5-B2 / P2, V5-B3 / P3):**

```powershell
'rm -rf /etc/nginx' | bash
'rm -rf /etc/nginx' | sudo bash
Get-Content .\evil.sh | bash
Get-Content .\evil.sh | bash -c bash
'echo hi' | bash ./evil.sh
pwsh -NoProfile .\evil.ps1
```

Why allowed today: bash and pwsh resolve `read_only` in arbitration and tier lists without inspecting piped stdin, wrapper-inherited stdin, or positional script files.

6. **PowerShell -NoExit / --noexit stdin execution and bare iex (V4-B1, V5-B3 / P3):**

```powershell
'Remove-Item C:\x' | pwsh -NoProfile -NonInteractive
'Remove-Item C:\x' | pwsh -NoExit -Command 'Get-Date'
'Remove-Item C:\x' | pwsh --noexit -Command 'Get-Date'
'Remove-Item C:\x' | iex
```

Why allowed today: pwsh without `-Command`/`-File` (and pwsh with `-NoExit` or `--noexit` after `-Command`) executes piped stdin; bare `iex` routes to `'linux'` and allows via Step 2.5h single-word marker.

7. **Bash input redirects, here-strings, process substitutions, -lc bundles, and xargs sh (V4-B2, V4-M3, V5-B4 / P4):**

```powershell
bash < evil.sh
bash <<< 'rm -rf /etc/nginx'
bash <(echo 'rm -rf /etc/nginx')
bash -lc 'rm -rf /etc/nginx'
echo evil.sh | xargs sh
```

Why allowed today: `<`, `<<<`, `<(...)`, bundled `-lc`/`-ec` flags, and xargs interpreter invocations bypass pipe/heredoc/-c checks and match `read_only` patterns.

8. **Exec-capable and file-writing awk / sed programs (V4-M4, V5-B5 / P5):**

```powershell
awk 'BEGIN{system("rm -rf /etc/nginx")}'
awk -e 'BEGIN{f="sys""tem"; @f("calc")}'
sed -n '1e rm -rf /etc/nginx' notes.txt
```

Why allowed today: `"awk "` and `"sed (?!-i).*"` allow command-executing or file-writing awk (`-e`, indirect `@f()`, division 4 / 2 before `system()`) and GNU sed `'e'`/`'w'` programs.

9. **PowerShell and Bash function definitions with uninspected bodies:**

```powershell
function f { Remove-Item C:\Windows\x -Recurse -Force }
cleanup() { rm -rf /etc/nginx; }
```

Why allowed today: `'function'` is missing from PowerShell markers, so Step 2.5c and Step 2.5e allow function headers/blocks without inspecting `{ ... }` bodies.

10. **Env-assignment command swallowing and execution/config-hijacking env vars (V3-B5, F10):**

```powershell
FOO=bar rm -rf /tmp/x
GIT_PAGER=calc git log -1
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.pager GIT_CONFIG_VALUE_0=calc git log -1
```

Why allowed today: Resolver Step 2.5g greedy `(\S*\s*)+` regex swallows trailing `rm -rf /tmp/x`, and execution/config env vars (`GIT_PAGER`, `GIT_CONFIG_*`, `LD_PRELOAD`, `PYTHONPATH`, `HOME`) are allowed.

11. **Git global -c config injection and --exec-path helper redirection (V3-B5, V5-M2 / P7):**

```powershell
git -c core.pager=calc log -1
git -c include.path=C:\temp\evil.cfg log -1
git --exec-path=C:\temp\evil fetch origin
```

Why allowed today: `-c` and `--exec-path=` are ignored as benign global flags in `parameter_commands.git`.

12. **Cross-shell tokenizer divergences (V3-B1, F1):**

```powershell
git log --grep='x<U+2019>;Remove-Item C:\temp\x -Recurse;<U+2019>'
git log --grep=a`'b; Remove-Item C:\temp\x -Recurse     [Note: `' is PowerShell backtick + single-quote]
git log --grep=a\'b; rm -rf /etc/nginx                [Note: \' is Bash backslash + single-quote]
git status & rm -rf /etc/nginx                        [Note: lone & background separator]
```

Why allowed today: Split-NotInQuotes misses Unicode smart quotes (U+2018 through U+201E), PowerShell backtick escapes (`` `' ``), Bash backslash escapes (`\'`), and lone `&` separators.

13. **ForEach-Object -MemberName mutating method calls (V3-B4, F4):**

```powershell
Get-ChildItem *.tmp | ForEach-Object Delete
Get-Service X | ForEach-Object -MemberName Stop
```

Why allowed today: `ForEach-Object -MemberName` invokes mutating methods via a `StringConstantExpressionAst` bareword with no `InvokeMemberExpressionAst` node.

14. **Unpeeled command wrappers and POSIX shell script files (V3-B6, F6):**

```powershell
env rm -rf /etc/nginx
bash ./evil.sh
xargs rm -rf < list.txt
```

Why allowed today: Prefix-anchored `"env"`, `"bash"`, and `"xargs"` `read_only` entries allow arbitrary wrapped commands and script files.

**Implementation Order Rule (B1, F12):** Harness attributes (Slice 0.5) and security/tokenization/engine fixes (Slices 1a -> 1b -> 1c) MUST land first, before CLI_Tools reorganization (Slice 2) or `py_ast_check.py` (Slice 3).

### 1.2 Empirical Log Noise Findings (December 2026 Corpus)

Analysis of 20 December 2026 hook logs (`C:\temp\logs\prehook\2026-12-*.log`, 1,411 paired blocks, 2,483 non-standard subcommand rows) showed 92.9% of non-standard tier labels fell into two buckets:

- **unlabeled (1,099 rows, 613 distinct strings):** empty `Tier` slots printed as `unlabeled` by `Logger.ps1` / `LlmReview.ps1` -- dominated by `if (...) { ... }` (193), `for/foreach` (155), `@'` here-string openers (103), `{}/()` blocks (107), and unspaced `name=value` lines (172).

- **unclassified (1,207 rows, 718 distinct strings):** `Resolver.ps1` "unknown command" fallback (`ask`) -- dominated by shredded inline Python lines (`import`, `def`, `print`, `assert`, `with`, `except`, spaced `x = ...` assignments, `@' | python -` terminators) plus PowerShell data expressions (`[pscustomobject]@{...}`, `$var.prop`).

Because the LLM second opinion never downgrades a local ask to allow (`LlmReview.ps1` line 11), every unclassified fragment forces a manual prompt.

### 1.3 Summary of Root Causes

1. **Get-CommandDomain misroutes compound PowerShell to 'linux':** Scripts starting with `if`, `foreach`, `function`, `@'`, `(Get-Item x).Delete()`, `$p = $service.Stop()`, or `| ConvertFrom-Json` miss the narrow start-anchored Verb-Noun + 5-marker check and fall into `'linux'`.
2. **Incomplete Test-SafeAst + missing mixed-statement and argument AST verification + PS 5.1/7 drift:**
   - Missing pure control-flow nodes (`ThrowStatementAst`, `ExitStatementAst`, `ReturnStatementAst`, `BreakStatementAst`, `ContinueStatementAst`), PS7-only nodes (`PipelineChainAst &&/||`, `TernaryExpressionAst ?:`), and `CommandParameterAst` when walking command arguments.
   - `CommandAst` in `AllowedCommands` is treated as an opaque leaf (ignoring `($svc.Stop())` or `{ $_.Delete() }` in its arguments), `VariableExpressionAst` ignores provider drives (`${alias:...}`, `${C:\...}`, `$env:`), and `$astCommands.Count > 0` skips `Test-SafeAst` on sibling expression statements while appending regex `Split-SubshellCommands`.
3. **Here-strings (`@' ... '@ | python -`) and piped shell sinks:**
   - Routed to `'linux'`, Split-NotInQuotes flips `$inSingle` parity on `@'` and `-split '\r?\n'` shreds Python into 12 to 74 fake Linux lines; meanwhile Get-AstCommands Section 4 re-splits multi-line piped literals, while piped shell sinks (`| bash`, `| pwsh -Command -`, `| iex`) lack a Stdin-Consumer Gate.
4. **Resolver.ps1 Linux Step 2.5 security and tier defects:** Uninspected `{ ... }` bodies in 2.5c (`if/foreach`) and 2.5e (`cleanup() { ... }`), greedy `(\S*\s*)+` command-swallowing in 2.5g (`FOO=bar rm -rf x`), bare `iex` slipping through 2.5h, and missing `Tier` stamps producing `unlabeled`.
5. **Cross-platform CLI tools outgrew commands.Linux:** git, python, jcmd, ruby, chef, knife, curl, docker, kubectl, helm, and terraform need a dedicated `commands.CLI_Tools` section with config-driven discovery so adding tools is config-only.

## 2. Interview and Post-Review Decisions Ledger

### D1 (Q1 + V2-M5) -- commands.CLI_Tools Consolidation

- Create peer section `commands.CLI_Tools`.
- Move `Linux.parameter_commands` (git, python, curl, plus jcmd, ruby, chef, knife in `config.local.json`, and tar where configured), move cross-platform Linux tier entries (gh, javap, gradlew, adb), add new gap-fill ssh-keyscan, and fold Docker, Kubernetes (including helm), and Terraform into `commands.CLI_Tools`.
- Top-level commands now has 5 sections: PowerShell, DOS_CMD, Linux, CLI_Tools, AWS_CLI.

- Pre-existing test fixtures (`test/config/**`) stay untouched except `test/config/live/config.json` (the synced mirror of root `config.json` via `Sync-Fixtures.ps1` in Slice 4, verified green both before and after sync).

### D2 (Q2 + B9/B10/V2-M5) -- Trusted Checker vs. Target Python Interpreter

- **Gate 1 -- Checker binary (B10):** Resolved once at Load-Config via `Get-Command -CommandType Application` (never CWD), rejecting WindowsApps 0-byte Store stubs, invoked by absolute path with `-I -S -X utf8` (uppercase I, uppercase S), 1500 ms default timeout, and max 4 checks per tool call (shared across nested engine passes and arbitration).
- **Gate 2 -- Target binary (B9, V2-M5):** Certified only if bare `python` / `python3` / `py` (with optional `.exe`) OR `[IO.Path]::GetFullPath`-canonicalized non-UNC / non-`\\?\` path matching an anchored `^...$` regex in `safe_expressions.python.trusted_interpreters`. Arbitrary `& 'C:\Users\Public\python.exe'` asks.

### D3 (Q3 + V2-B5/V3-B1) -- py_ast_check.py v1 Scope and Shell-Invariant -c

- Inline code only in v1:
  - **Form 2 (primary):** piped literal `@'...'@ | python -`, quoted bash heredoc `<<'PY'` or `<<-'PY'`, here-string `<<< '...'`, and top-level unconditional prior literal bindings `$py` / `$s` (M4).
  - **Form 1 (-c, V2-B5, V3-B1):** eligible only when the raw `-c` token excludes Unicode smart quotes (`\u2018` through `\u201E`) and matches one of these two exact regexes:

```text
Single-quoted Form 1 regex (forbids ' and " and smart quotes; also reject if ending in \'):
^'[^'"\u2018-\u201E]*'$

Double-quoted Form 1 regex (forbids $ and ` and \ and " and ! and % and smart quotes):
^"[^$`\\"!%\u2018-\u201E]*"$
```

- Script file execution (`python script.py` and `bash script.sh`, OQ6) stays ask.

### D4 (Q4 + V2-M4/V3-M2/V5-B3) -- Network/HTTP, find_spec, -i Inspect, and CWD Shadowing (OQ2)

- Always ask in v1 for network/HTTP/socket libraries, `importlib.util.find_spec`, `platform.{architecture, uname, processor}`, `uuid.uuid1`, and **python -i / -ic inspect mode** (P3 -- lowercase `-i` reads further code from stdin after `-c`).
- **CWD shadowing (F8, OQ2):** `Get-PythonInvocation` parses interpreter flags strictly before `-c` / `-m` / `-` / script (`-BI` expands to `B` and uppercase `I`; a trailing `-I` after `-` belongs to `sys.argv`, V3-R11).
- `CwdChangedInCall` taints if `cd` / `chdir` / `Set-Location` / `sl` / `Push-Location` / `pushd` / `Pop-Location` / `popd` appears anywhere in the tool call (V3-R14).
- `require_isolated` defaults to `false` (OQ2). Documented residuals: cross-call persistent-terminal `cd` before the hook runs (eliminated if `require_isolated = true`), and `git -C` / `--git-dir` on an untrusted repo whose `.git/config` sets `core.fsmonitor` (mitigated by Git `safe.directory` ownership check).

### D5 (Q5 + V2-M3/V3-B5/V3-M5/V4-M2/V5-M2) -- Tier, Reason, Unified Env / Provider Denylist, and Git Rules (OQ4, OQ5)

- Certified read-only inline Python --> `Tier = 'read_only'`. Concrete unsafe Python AST --> `Tier = 'modifying'` (ask). Indeterminate Python --> `Tier = 'unclassified'` (ask).
- Unallowlisted PowerShell instance method --> `Tier = 'unclassified'` ("instance method not on allowlist: .Stop()"); `ForEach-Object -MemberName` (F4, OQ3) --> "instance member via ForEach-Object -MemberName not on allowlist: .Delete()".
- **Unified Env and Provider-Cmdlet Denylist (F10, OQ5, P1):** Blocks execution-hijacking vars, `GIT_CONFIG_COUNT` / `GIT_CONFIG_KEY_*` / `GIT_CONFIG_VALUE_*` / `GIT_CONFIG_PARAMETERS` (V3-B5), and config-redirection vars (HOME, USERPROFILE, APPDATA, LOCALAPPDATA, XDG_CONFIG_HOME, KUBECONFIG, AWS_CONFIG_FILE, DOCKER_CONFIG, TF_CLI_CONFIG_FILE, NPM_CONFIG_*, PYTHONUSERBASE, PYTHONWARNINGS, CURL_HOME, WGETRC). Verified 0 shell-level false asks across 2026-12-01..17 (the 17 substring matches in those logs are Python `dict(...)` keyword args inside inline snippets routed to `py_ast_check.py`). Enforced across PS `$env:`, PS content/item cmdlets (`Set-Content env:...`, `Set-Content function:...`, `Provider::` -- P1, V5-R1), bash `VAR=v` / `export`, `env` wrapper, and Linux-path `set`.
- **Global-Scoped Git -c and --exec-path= Rules (F5, OQ4, V4-M2, P7):** Uses `"position": "global"` + `"match": "regex_outside"` on `-c` / `--config-env` (preserving post-subcommand `git show -c HEAD`, `git log -c`, `git grep -c foo` -- V4-R4), plus `"position": "global"` + `"match": "regex"` on `--exec-path` (blocking `--exec-path=` while keeping bare `git --exec-path` and `git --exec-path log -1` allow -- V5-R7, V5-R7b).

### D6 (Q6 + Review Section 5.13) -- Staged Slice Order and OQ1 Corpus Hygiene

- **Slice 0:** Baseline capture under powershell.exe 5.1 and pwsh 7.
- **Slice 0.5:** F12 TestRunner assertion attributes + meta-tests.
- **Slice 1a:** F1 dual-view tokenization + non-leading lone `&` rule (V4-M1). OQ1 budget: 0 regressions on baseline suites, and `<= 2%` new asks on the **2026-12-01..17** read-only corpus (excluding 2026-12-18* live review-probe logs) before narrowing PS union to cmdlet/alias/CLI heads.
- **Slice 1b:** F3 zero-diff Invoke-ClassifyEngine refactor + F2 `$Ctx` at Step 0a covering pipes, `<<`, `<<<`, `<`, wrapper stdin inheritance (P3), `--noexit`/`-noe` (P3), script-operand guard (P2), remote-sink peeling (P6), and `STDIN_PROGRAM_SINKS` + `Source = 'structural'` Branch 7 guard (P8).
- **Slice 1c:** P1 provider-cmdlet gate, P2 pwsh positional scripts, F4 binder, F6 general wrapper unwrap + P4 xargs taint + closed-option `-lc` bundles (V4-M3) + P5 awk/sed program gate, F7 standalone `{` brace rule, hardened Test-SafeAst, F10 env + set.
- **Slice 2:** CLI_Tools engine + `"position": "global"` + `"regex_outside"` + P7 `--exec-path` rule.
- **Slice 3:** `src/py_ast_check.py` + `Get-PythonInvocation` (`-i` inspect guard P3) + F11 module-data prefix rule.
- **Slice 4:** Root `config.json` & `config.local.json` migration + live fixture sync.

## 3. Architecture Overview (Three-Stage Pipeline)

```text
STAGE 1: Dual-View Tokenization and Domain Routing (Get-CommandViews + Get-CommandDomain, memoized)
  Step 0 --> Strip anchored memory-scope $var = / [type]$var = and non-denied $env:VAR =
  Step 1 --> Leading PS cmdlet (104-entry static verb set or PascalCase) OR PS-only alias --> 'powershell'
  Step 2 --> Dual-View Single-Command Sovereignty (F1, V4-M1):
             Active ONLY when BOTH Bash view (1 segment, no non-leading lone &) AND PS AST view
             (parse fail OR 1 single-element non-background PipelineAst, no smart-quote/backtick
             divergence, not starting with @' or @") agree there is 1 command:
             KnownBinaryPrefixes --> DosMarkerRegex --> ConfiguredCliHeads ('linux')
  Step 3 --> Fast PS markers ($_, $PSItem, | ForEach-Object, | Where-Object, @()) --> 'powershell'
  Step 4 --> Guarded AST Structural Probe (Test-PowerShellAstStructure) --> 'powershell'
  Step 5 --> Compound prefix fallback: KnownBinaryPrefixes --> DosMarkerRegex --> 'linux'

STAGE 2: Unified Engine (Invoke-ClassifyEngine -- shared by top-level AND all recursive body checks, F3)
  PowerShell path:
    - CommandAsts + piped .StdinText + Get-PowerShellUnsafeExpressions
    - Walks CommandElements[0..], ParamBlock/CleanBlock, UsingExpressionAst,
      ForEach-Object StaticParameterBinder MemberName (F4), provider/env writes, PS7 && || ?:
  Non-PowerShell path:
    - Union of Split-Commands (smart-quote aware) + Split-BashTopLevel (bash \' and $'...' + non-leading lone &)
    - Plus PS CommandAst union when PsOk (F1)
    - Plus heredoc/<<< .StdinText and < stdin source (V4-B2), wrapper stdin inheritance (P3),
      Find-NestedCommands (closed-option -lc bundles V4-M3 + pwsh positional scripts P2),
      Split-SubshellCommands ($(...), <(...), >(...), and paired bash `...` backticks)

STAGE 3: Per-Subcommand Resolution (Resolve-Command with forwarded $Ctx -- F2)
  Step 0a --> Stdin-Consumer Gate FIRST on ANY stdin source (pipe, <<, <<<, <, inherited -- V4-B2, P3):
      - Peels local + remote wrappers (ssh, docker exec, kubectl exec -> IsRemote, P6)
      - Checks shell script operands FIRST (P2); routes literal bodies into Invoke-ClassifyEngine
        (Depth <= 3, AllowArbitration=$false, shared PyAstChecksUsed & CwdChangedInCall)
      - Keeps gate ON for pwsh -NoExit/--noexit/-noe, cmd /k, and asks on python -i (P3)
      - Expanded DATA_STDIN_CONSUMERS + MatchedPattern='stdin-consumer-gate' + arbiter lockout
  Step 0c --> General Expand-CommandWrapper (incl. xargs taint P4 & remote P6),
              Provider-Path Cmdlet Gate (P1, before strictness_gated),
              POSIX & pwsh positional script rules (P2), and Test-AwkSedSafety (P5)
  Step 7/1 -> CLI_Tools + Domain rules (pre-subcommand git -c regex_outside & --exec-path P7, grep -O)
  Step 2.5 -> Standalone-token '{' brace rule (F7), unified denied_env_vars_regex + 'set' rule (F10)
```

### 4.1 Target commands Topology and Exact Migration Map

config.json and config.local.json reorganize "commands" into five sections (PowerShell, DOS_CMD, Linux, CLI_Tools, AWS_CLI):

- **curl, python, git:** Moved from `Linux.parameter_commands` to `CLI_Tools.parameter_commands` (git gains hardened gap-fills in Spec Section 2.3).
- **jcmd, ruby, chef, knife:** Moved from `Linux.parameter_commands` to `CLI_Tools.parameter_commands` in `config.local.json` (local config preserved).
- **tar:** Supported in `CLI_Tools.parameter_commands` (optional / `tar-parameter-commands` fixture).
- **docker, docker compose, docker-compose, docker buildx:** Folded from `commands.Docker` (read_only, modifying) into `CLI_Tools.{read_only, modifying}` (Docker domain key retired in root configs).
- **kubectl, helm:** Folded from `commands.Kubernetes` (read_only, strictness_gated, modifying) into `CLI_Tools.{read_only, strictness_gated, modifying}` (Kubernetes domain key retired in root configs).
- **terraform:** Folded from `commands.Terraform` (read_only, strictness_gated, modifying) into `CLI_Tools.{read_only, strictness_gated, modifying}` (Terraform domain key retired in root configs).
- **gh, javap, gradlew, adb:** Moved from `commands.Linux` tier arrays into `CLI_Tools` tier arrays.
- **ssh-keyscan:** Added as new gap-fill in `CLI_Tools.read_only` (3 rows in December logs).

Notes on semantics (M5, Review-v2 Section 3):

- **Windows PowerShell 5.1 alias caveat:** In PS 5.1 (unlike pwsh 7, CMD, and Bash), bare `curl` and `wget` are built-in aliases for `Invoke-WebRequest`; `CLI_Tools.parameter_commands.curl` models POSIX `curl`/`curl.exe` flags rather than PS 5.1 `Invoke-WebRequest -OutFile` (production Hook.ps1 runs on pwsh 7 where `curl` is not aliased).
- **Strictness granularity:** Folding Docker, Kubernetes, and Terraform into CLI_Tools means their tier-array entries share `CLI_Tools.modifying_strictness` ("normal", identical to all three sections today). Individual `parameter_commands` entries continue to support per-entry `modifying_strictness`.

### 4.2 Config-Driven Discovery and Legacy Fixture Compatibility (M1, M5, M6)

1. **Canonical Domain Return Strings (M1):** `Get-CommandDomain` continues to return `'linux'` for general CLI executables (and `'docker'`, `'kubernetes'`, `'terraform'`, `'aws_cli'`, `'powershell'`, `'dos'`, `'dos_cmd'` for existing prefixes/markers). No new `'cli_tools'` domain string is emitted by `Get-CommandDomain`, keeping `Split-Commands`, `Test-ParenContentIsCommand`, and every existing caller 100% compatible.
2. **How Parser.ps1 Learns CLI Heads Without a $Config Parameter (M1, M5):** `Load-Config` compiles `$script:ConfiguredCliHeads` (`HashSet[string]`, `OrdinalIgnoreCase`) from `known_command_prefixes` + `CLI_Tools.parameter_commands` keys/aliases + literal first tokens of `CLI_Tools` tier patterns (falling back to a built-in bootstrap set only when `Get-CommandDomain` is called in unit tests without `Load-Config`). Adding a new CLI tool in config automatically protects it in Step 2 with zero code edits.
3. **Exact Precedence Across CLI_Tools and Linux (M5):** In `Resolve-Command`, tier-level safety precedence holds across both sections:
   - Step 7: `CLI_Tools.parameter_commands` --> `Linux.parameter_commands` --> `PowerShell.parameter_commands` alias fallback.
   - Step 1: `CLI_Tools.read_only` + `Linux.read_only` --> `CLI_Tools.strictness_gated` + `Linux.strictness_gated` --> `CLI_Tools.modifying` + `Linux.modifying` (tier-first, CLI_Tools before Linux within each tier).

   - Step 3 (Unregistered-Wording): preserves `"$Matches[1] subcommand '$Matches[2]' not registered (fail-closed)"` for docker, docker-compose, kubectl, k, helm, and terraform (R33).

4. **Real Test-Fixture Shapes (M6):** Across `test/config/**` there are 81 `config*.json` files (15 named `config.json`, 35 with lowercase `powershell`/`linux` keys, 2 with legacy Git, 4 PowerShell-only configs with no Linux key, 21 with `Linux.parameter_commands`, 11 with Docker/Kubernetes/Terraform). `ConfigLoader` and `Resolver` look up all domain keys case-insensitively, and when a fixture has neither Linux nor CLI_Tools (the 4 PS-only fixtures), `'linux'`-routed commands continue to return `"unknown domain: linux"` unchanged.

## 5. Pillar 2 -- Guarded AST-Structural PowerShell Routing and Stdin-Consumer Gate

### 5.1 Get-CommandDomain + Test-PowerShellAstStructure (M2, B11, D7, D8, F1, V4-M1)

`Get-CommandDomain` memoizes results per tool call (`$script:DomainCache`, cleared in `Reset-ScriptDrilldownState`) and runs:

1. **Step 0 -- Memory-Scope Variable Assignment Strip (B4, V2-M3):**

```text
^\s*\[[\w.]+\]\s*(\$(?:(?:global|script|local|private|variable):)?\w+)\s*=\s*
^\s*(\$(?:(?:global|script|local|private|variable):)?\w+)\s*=\s*
```

Plus `$env:<NAME> =` only when `<NAME>` does NOT match `denied_env_vars_regex`. Provider-drive assignments (`$alias:ls = ...`, `$function:x = ...`, `${C:\x} = ...`) and dangerous env writes (`$env:PATH = ...`, `$env:GIT_PAGER = ...`, `$env:PYTHONPATH = ...`) are never stripped.

2. **Step 1 -- Leading PowerShell Cmdlet or PS-Only Alias (Test-IsPowerShellCmdletName, B11, M2, V2-M5):**

   - Extract leading command token via:

```text
^([A-Za-z][\w-]*|%)(?=$|[\s\(\{'";\|])
[Stops at end-of-string, whitespace, (, {, ', ", ;, or | -- so Write-Host("x") matches Write-Host]
```

   - Match known PS-only cmdlet aliases (`iex`, `icm`, `sal`, `nal`, `ipmo`, `saps`, `spps`, `sasv`, `spsv`, `rv`, `sv`, `nv`, `clv`, `irm`, `iwr`, `etsn`, `nsn`, `%`) so `Get-Date; iex $code` (V2-R22) routes `iex` to `'powershell'`.
   - Uses a frozen static `$script:StandardPsVerbs` list (104 entries = 100 official PS 5.1 UNION PS 7.4 verbs + 4 pseudo-verbs `ForEach`, `Sort`, `Tee`, `Where`, guaranteeing 5.1/7.4 parity) OR case-sensitive PascalCase:

```text
^[A-Z][a-z0-9]+-[A-Z][A-Za-z0-9]*$
```

- Rejects paths/extensions; lowercase Linux tools like `ssh-keyscan`, `docker-compose`, `mem0-companion` (with digit 0) stay `'linux'`, while rare PS-verb-prefixed Linux tools (`update-alternatives`, `select-editor`) route `'powershell'` --> `unregistered_verb`/modifying (ask, fail-closed).

3. **Step 2 -- Dual-View Single-Command CLI and DOS Sovereignty (V3-B1, V4-M1, F1):**
   - Calls `Get-CommandViews $trimmed`: applies ONLY when `$trimmed` does NOT start with `@'` or `@"` (or smart-quote equivalents `^@['"\u2018-\u201E]`) AND both the Bash view (`Split-BashTopLevel` == 1 segment, respecting `\'`, `$'...'`, and non-leading lone `&` -- never splitting a command-initial PowerShell `&` or `.` call/dot operator, V4-M1) and the PowerShell view (either parse error, OR 1 single-element non-background `PipelineAst` with zero smart-quote/backtick divergence) agree there is exactly 1 command.
   - Checks `$script:KnownBinaryPrefixes` --> `$script:DosMarkerRegex` --> `$script:ConfiguredCliHeads` (`'linux'`).
   - On the non-PowerShell decomposition path, `Split-Commands` splits at the union of smart-quote-aware `Split-NotInQuotes` and `Split-BashTopLevel` (including non-leading lone `&`), `Split-SubshellCommands` extracts `$(...)`, `<(...)`, `>(...)`, and paired bash `` `...` `` backtick spans (V4-B2, Review-v4 Section 3), and `Invoke-ClassifyEngine` unions any extra `CommandAst`s when `PsOk` (F1).

4. **Step 3 -- Fast PowerShell Markers (D8):**
   - Existing `$_`, `$PSItem`, `| ForEach-Object`, `| Where-Object`, `@(` check. When a known binary is piped into a PS cmdlet (`aws ... | ForEach-Object { ... }`), the compound string routes `'powershell'` so the AST splits the pipeline, while leaf `aws ...` still resolves `'aws_cli'` via Step 2.

5. **Step 4 -- Guarded AST Structural Probe (Test-PowerShellAstStructure, M2):**
   - Pre-filter tokens: `@', @", @{, ::, [, $, (, |, ;` or keyword regex:

```text
\b(if|foreach|for|while|do|try|switch|throw|trap|function|return|exit)\b
```

   - Parse: `Language.Parser::ParseInput` must report `$errors.Count -eq 0`.
   - **Positive AST Structural Proof:** True iff `$ast` contains at least one of:
     - `IfStatementAst`, `ForEachStatementAst`, `ForStatementAst`, `WhileStatementAst`, `DoWhileStatementAst`, `DoUntilStatementAst`, `TryStatementAst`, `SwitchStatementAst`, `TrapStatementAst`, `ThrowStatementAst`, `FunctionDefinitionAst` (note: bash `"function foo { echo hi; }; foo"` parses as `FunctionDefinitionAst` --> routes `'powershell'` --> safe body allows or unknown body asks, fail-closed).
     - `StringConstantExpressionAst` with `SingleQuotedHereString` or `DoubleQuotedHereString`.
     - `HashtableAst`, `ConvertExpressionAst`, static `MemberExpressionAst`, any `InvokeMemberExpressionAst` (static `[T]::M()` OR instance `$service.Stop()` / `(Get-Item x).Delete()` -- M2), or `AssignmentStatementAst` (`$x = ...` -- M2).
     - Any `CommandAst` whose `CommandElements[0]` satisfies `Test-IsPowerShellCmdletName`.

6. **Step 5 -- Fallback:** `$script:KnownBinaryPrefixes` --> `$script:DosMarkerRegex` --> `'linux'`.

### 5.2 Step 0a Stdin-Consumer Gate, Invoke-ClassifyEngine Bodies, Wrapper/Remote/xargs Unwrapping, and awk/sed Gate (F2, F3, F6, F9, P2 through P6)

1. **Gate Position, All Stdin Sources, and $Ctx Forwarding (V3-B3, V4-B2, F2):**
   - All stdin/remote/depth metadata travels in one `$Ctx` object (`New-ResolveContext`), including `HasStdinSource` covering all ways a command receives stdin:
     - Pipeline stage (`idx >= 1`)
     - Heredoc: `(?<!<)<<(?!<)(-?)\s*(['"]?)([A-Za-z_]\w*)\2`
     - Here-string: `0?<<< WORD`
     - File/fd input redirect: `0?<(?![<>(&])\s*<file>` and `0?<&[0-9-]+` (outside `[[ ... ]]` and `(( ... ))`)
     - Inherited outer stdin through `-c` / `-Command` / `/c` wrappers (P3)
   - The Stdin-Consumer Gate runs at **Step 0a** of `Resolve-Command` whenever `$Ctx.HasStdinSource` is true (before Step 0b `$var=` strip, Step 0c wrapper unwrap, and Step 0f `trusted_programs`), with an automated source-scan test verifying every recursive `Resolve-Command` call forwards `-Ctx`.

2. **One Full Engine for Every Body (V3-B2, F3) and Expand-CommandWrapper (V3-B6, F6, P4, P6):**
   - `Classifier.ps1` STEP 4 is factored into `Invoke-ClassifyEngine` (zero-diff refactor first), running full domain routing, subshell `$(...)` + `<(...)` / `>(...)` + paired backtick `` `...` `` extraction, redirection checks, nested-wrapper unwrapping, and AST checks without resetting per-call state (`PyAstChecksUsed`, `CwdChangedInCall`, `DomainCache`, `DrilldownVisited` are shared; `Depth > 3` --> ask; `-AllowArbitration:$false` on bodies).
   - **Expand-CommandWrapper (F6, P4, P6):**
     - Local wrappers: sudo, doas, env (checking `NAME=VAL` against `denied_env_vars_regex` and unwrapping `-S`), nohup, timeout, nice, ionice, stdbuf, time, command (`-v` and `-V` return `read_only` allow), exec, setsid, wsl, busybox.
     - Remote wrappers (P6, V5-M1): peels ssh, `docker exec`, and `kubectl exec`, setting `IsRemote = $true` (defaulting empty `"ssh host"` with stdin to bash, unquoting single-token `'sudo bash -s'` and recursing) so remote bodies run with `-IsRemote $true` (no local `editable_delete` carve-outs -- V5-R6, V5-R6b).
     - xargs (P4, V5-B4): skips xargs flags (`-n`, `-L`, `-I`, `-P`, `-d`, `-E`, `-s`, `-a`, `-i`, `-l` [lowercase L], `--replace`), sets `ArgsFromStdin = $true` (skipping `editable_delete`), and returns immediate ask (`MatchedPattern = 'xargs-stdin-args'`) when EITHER (a) `-I` / `-i` / `--replace` placeholder `R` appears in the inner program token (`xargs -I{} {}`) or in any arg of a shell/interpreter/wrapper, OR (b) the unwrapped inner program is itself a shell/interpreter/wrapper (`echo evil.sh | xargs sh`, `xargs python -c` -- V5-R4, V5-R4b).

3. **Bundled -lc Wrappers (Closed Option List), Script Operands, and Stdin Inheritance (V4-M3, P2, P3):**
   - `Find-NestedCommands` and `Get-AstWrapperInnerCommands` accept a closed pre-`-c` option set (`--login`, `--norc`, `--noprofile`, `--posix`, `-l`, `-i`, `-e`, `-u`, `-x`, `-f`, `-n`, `-v`, `-o <ident>` -- rejecting `--rcfile` and `--init-file`) + `-c` or short-flag bundle containing `c` (`^-[a-zA-Z]*c[a-zA-Z]*$`), stamping `IsTerminal = $true` on literal AST extractions (V4-R5, V4-R5b).
   - **Wrapper stdin inheritance (P3) & Explicit-Only Branch 7 Fallback (P8):** When an outer `-c` / `-Command` / `/c` wrapper has `HasStdinSource` and its own gate is off, top-level inner commands with no stdin source of their own inherit the outer stdin context (`Get-Content .\evil.sh | bash -c bash` --> ask, V5-R3c; `'x' | pwsh -NoProfile -Command 'Get-Date'` --> allow via Step 0a Branch 7 explicit configured `read_only` check where `Tier == 'read_only' AND Source != 'structural'`, V5-R3d / V6-R5; Step 2.5 structural allows, `strictness_gated`, `editable_path`, and `STDIN_PROGRAM_SINKS` like diskpart/wmic/netsh/dc/tclsh/irb/at always ask -- P8, V6-R1..V6-R4).
   - **Positional script operands (P2):** In Step 0a Branch 2, POSIX shells with a script operand (`./evil.sh`, `/dev/stdin`, `<(...)`) always return `ConvertTo-GateAsk` (`'echo hi' | bash ./evil.sh` --> ask, V5-R2). For pwsh / powershell, positional non-flag operands (`pwsh -NoProfile .\evil.ps1`) feed script-drilldown / `trusted_programs` or fail closed ask (never certified via piped stdin -- V5-R2b, V5-R2c).

4. **awk and sed Program Inspection (V4-M4, P5):**
   - `Test-AwkSedSafety` collects awk `-e` / `--source` program texts (or first positional; `-f` and `-E` files ask), blanks `"..."` strings and **regex-position-only** `/.../` literals (at start or after `(`, `,`, `{`, `}`, `;`, `!`, `~`, `&&`, `||`, `?`, `:`, `\n` or `print`/`printf`/`return`/`in` -- never blanking division `4 / 2`), and asks on `@[A-Za-z_]\w*\s*\(` (indirect calls), `system(...)`, `close(...)`, `| getline`, `|&`, or unparenthesized `print ... |` or `>` (V5-R5, V5-R5b).
   - Scans all sed options before `--` (catching `-f`, `sed -n -i`, `-i.bak`, `-ni`) and runs a delimiter-aware command-position scanner rejecting `e`, `w`, `W` commands and `s///e` or `s///w` flags without false-matching `'e'`/`'w'` inside `s/error/warn/g` (V4-R6, V4-R6b).

5. **Exact pwsh Flag Table + -NoExit/--noexit & python -i Overrides (F9, V4-B1, P3):**
   - pwsh / powershell keeps stdin gating **ON** whenever any pre-payload flag matches:

```text
(?i)^(?:--|[-/\u2013-\u2015])noe(?:x(?:i(?:t)?)?)?$
[Matches --noexit, --noe, -noexit, -noe, -noex, -noexi, /noexit, /noe, and Unicode-dash variants]
```

   - `cmd /k` likewise keeps the gate ON, and `python -i` / `-ic` (lowercase i = inspect) always asks (V4-R1, V5-R3, V5-R3b).
   - `$script:PsAliasCanonical` + `DATA_STDIN_CONSUMERS` include `ForEach-Object` / `%` / `foreach`, `Where-Object` / `?` / `where`, `Get-Member` / `gm`, `Get-Unique`, and non-`-f`/`-E` `sed` / `awk` / `gawk` (V3-M3).
   - **Arbitration Lockout (V2-B1):** Every gate ask stamps `MatchedPattern = 'stdin-consumer-gate'`, AND `Resolve-AsArbiter` returns `'NO'` for any pipeline-sink (`idx >= 1`) or `<<` / `<<<` / `<`-bearing `CommandAst` not in `DATA_STDIN_CONSUMERS`.

6. **Strict Same-Block Literal Binding (M4):**
   - `$strVars` / `$pathVars` only bind unqualified variables from top-level unconditional `AssignmentStatementAst`s in `$Ast.EndBlock.Statements` whose `StartOffset` precedes the consuming pipeline, and disqualify any variable mentioned anywhere in `$Ast` in a second assignment, `foreach` iterator, `[ref]$v`, `-OutVariable`/`-ov`, `-PipelineVariable`/`-pv`, `-ErrorVariable`/`-ev`, `-WarningVariable`/`-wv`, `-InformationVariable`/`-iv`, or `Set-`/`New-`/`Clear-`/`Remove-Variable`.

## 6. Pillar 3 -- Hardened PowerShell Test-SafeAst and Linux Step 2.5 Fixes

### 6.1 Test-SafeAst and Provider-Cmdlet Hardening (B3, B4, B11, V2-B3, V2-M2, V3-B4, F4, P1)

1. **Walk Dynamic Target and Arguments + ForEach-Object -MemberName Static Binder (B3, V2-M2, V3-B4, F4):**
   - On `CommandAst` in `$AllowedCommands`: verify `$Ast.Redirections.Count -eq 0`, walk `CommandElements[0]` when non-string, and walk all `CommandElements[1..]`.
   - **ForEach-Object / % / foreach Member Gate (F4):** Bind with `[System.Management.Automation.Language.StaticParameterBinder]::BindCommand($Ast, $true)`. If `MemberName` is bound, require a literal `StringConstantExpressionAst` -- checked against `dotnet_method_allowlist` ONLY when `ArgumentList` is bound (plus `Test-SafeAst` on `ArgumentList`), or `dotnet_method_allowlist` UNION `safe_expressions.member_name_allowlist` when `ArgumentList` is unbound -- blocking `ForEach-Object Delete` and `-MemberName Stop` (V3-R4) while allowing `% Name` (V3-R19).
   - Add `'CommandParameterAst'`, `'UsingExpressionAst'` (V2-R17), `ScriptBlockAst` walking `ParamBlock` / `DynamicParamBlock` / `BeginBlock` / `ProcessBlock` / `EndBlock` / `CleanBlock` (V2-R18), and `FunctionDefinitionAst` walking `.Parameters` + `.Body`.

2. **Provider-Drive & Unified Env Guard -- Variable Syntax AND Content/Item Cmdlets (B4, F10, V5-B1 / P1):**
   - On variable writes/increments: require `-not $vp.IsDriveQualified`, except `$vp.DriveName -ieq 'env'` when the var name does NOT match `denied_env_vars_regex`.
   - **Provider-path cmdlet write gate (P1, runs BEFORE `strictness_gated` in Resolve-Command):** On writer cmdlets (`Set-Content`/`sc`, `Add-Content`/`ac`, `Clear-Content`/`clc`, `Set-Item`/`si`, `New-Item`/`ni`, `Copy-Item`/`copy`/`cp`/`cpi`, `Move-Item`/`move`/`mv`/`mi`, `Rename-Item`/`ren`/`rni`, `Remove-Item`, `Out-File`, `Tee-Object`, `Export-*`), inspect destination path arguments (`-Path`, `-LiteralPath`, `-FilePath`, `-Destination`, `-NewName`, or target positional):

```text
Non-FileSystem drive prefix:   ^(?:env|function|alias|variable|hklm|hkcu|hkcr|hku|hkcc|cert|wsman):
Provider-qualified :: prefix:  [A-Za-z][\w.]*(?:\\[A-Za-z]\w*)?::
[Note: "$env:TEMP\f.txt" starts with '$' variable expansion and is a FileSystem path, NOT env:]
```


   - Any match returns ask (`MatchedPattern = 'provider-write'`, `Tier = 'modifying'`), EXCEPT literal `env:<NAME>` (no `$`  interpolation) not matching `denied_env_vars_regex` (V5-R1, V5-R1b -- preserving FileSystem `$reportPath` / `$dst` / `"$env:TEMP\f.txt"` and DOS `sc query w3svc`).


   - Add `^Invoke-Expression\b`, `^iex\b`, and `Set-Alias`/`New-Alias` (`sal`/`nal`) to PowerShell.modifying.

3. **Control-Flow Exits and PS7 AST Nodes (B11):**
   - Add `'ThrowStatementAst'`, `'ExitStatementAst'`, `'ReturnStatementAst'`, `'BreakStatementAst'`, `'ContinueStatementAst'`, plus string-matched PS7 `'PipelineChainAst'` (R17) and `'TernaryExpressionAst'` (R18).

4. **Fix Get-ParenGroupContents Double-Wrapping (V2-B3):**

- Change `"return ,$groups"` to `"return $groups"` in `Get-ParenGroupContents` (V2-R9).

### 6.2 Resolver.ps1 Linux Step 2.5 Security Fixes (F7, F10)

- **2.5c and 2.5e Standalone-Token Brace Rule (V3-M1, F7):** Blank quoted spans first and match standalone `'{'` via:

```text
(?<=^|[\s;)]) \{(?=\s|$)
[Lookbehind allows start-of-string, whitespace, semicolon ';', or closing paren ')' for inspect_logs() {]
```

Never matches `${VAR:-a b}` or `{1..10}` (V3-R10). Header-only trailing `'{'` (`inspect_logs() {` -- V3-R9) allows (`Tier = 'read_only'`); `'{'` with interior/trailing content classifies that body through `Invoke-ClassifyEngine -ForceDomain 'linux'` (R16, V2-R23).

- **2.5d (export/declare/set) and 2.5g (VAR=value) (F10):** Check every assigned var against `denied_env_vars_regex`; handle `set` on the Linux path (`^set$` / `^set VAR$` query and `set /a` --> allow; `set /p` --> ask; `set "VAR=val"` --> `denied_env_vars_regex` check).
- **2.5h (P8):** Reject `STDIN_PROGRAM_SINKS` (diskpart, wmic, netsh, ftp, sftp, telnet, dc, ed, ex, openssl, tclsh, wish, expect, irb, jshell, julia, deno, bun, R, gdb, lldb, sqlplus, at, batch, crontab, mail, mailx, redis-cli, parallel) UNION `SHELL_INTERP_WRAPPER_HEADS` UNION `{iex, invoke-expression, sal, nal, %}`. Stamp `Source = 'structural'` on all Step 2.5 allows (2.5a..2.5i) so Step 0a Branch 7 rejects them (P8), while keeping `Tier = 'read_only'` on deterministic 2.5a/c/d/f/g/h allows (leaving 2.5i untiered).

## 7. Pillar 4 -- Hardened Inline Python AST Certification (src\py_ast_check.py)

### 7.1 Path-Insensitive / Branch-Exhaustive Tree Walk (D10)

`ast.parse(source)` builds the full syntax tree without executing code. `SafeAstValidator` walks every branch unconditionally (`If`, `For`, `While`, `Try`, `With`, `FunctionDef` body/defaults/annotations, comprehensions, `f"{...}"`). Any node type not explicitly listed is rejected fail-closed.

### 7.2 Hardened Defenses Against Callable-Value, Bound-Method, Module-Data, Re-Export, and type() Bypasses (B5 through B7, V2-B4, V2-M6, V3-M6, F11)

1. **Complete Reference Gate and Module-Data Prefix Rule (B5, V2-B4a, V2-M6, V3-M6, F11):**
   - Blocked as uncalled values: `open`, `type`, `exec`, `eval`, `compile`, `__import__` (double underscore), `getattr`, `setattr`, `delattr`, `globals`, `locals`, `vars`, `input`, `breakpoint`, `exit`, `quit`.
   - Imported symbols in value position are allowed ONLY when they resolve unambiguously to `SAFE_CLASS_CONSTRUCTORS` (Path, PurePath, Decimal, UUID, etc.).

   - **Module-data longest-prefix rule (F11):** `DATA_ATTR_ALLOWLIST` includes `sys.stdin` (read-only), `sys.platform`, `sys.version`, `sys.version_info`, `os.sep`, `sys.stdout`, etc. Once a module-rooted chain matches a `DATA_ATTR_ALLOWLIST` prefix, any further `.attr` or `.method(...)` on it (`sys.platform.startswith('win')`, `sys.version.split()[0]`, `sys.version_info.major`, `os.sep.join(parts)`, `json.load(sys.stdin)` -- V3-R13) is judged as an instance attribute/method.
   - **Instance/arbitrary-receiver Attribute(ctx=Load) values (V2-B4a):** Allowed ONLY if `attr` is in `SAFE_DATA_ATTR_NAMES` or `PURE_BOUND_STR_METHODS`, blocking `map(Path('x').write_text, ...)` and `sorted([True], key=Path('x').unlink)` (V2-R10, V2-R11).
   - **Dunder Escape Guard (V2-B4b):** Any attribute starting with DOUBLE underscore (`__`) outside `{'__name__', '__file__', '__version__', '__doc__'}` is rejected (blocks `__class__`, `__bases__`, `__subclasses__`, `__globals__`, `__code__`, `__dict__`, `__mro__`).

2. **Zero `M.*` Wildcards (B6):** Exact 1-level members; unit-tested to contain zero `types.ModuleType` objects.
3. **type() Restriction, .copy(), and Flow-Insensitive Taint (B7, V2-B4b):** `type(x)` allowed solely inside `type(e).__name__` (V2-R12); 0-arg `.copy()`; 2-to-3 arg `.replace()`; verbatim `SAFE_INSTANCE_METHODS` in Spec Section 3.5.

## 8. Coding-Agent Brief: TDD Test-Case Requirements and Edge-Case Guide

Audience: The coding agent implementing Slices 0 through 4 (not the review agent). Follow every rule in this section when writing `test\config\ast-cli-python\Run-Tests.ps1`, `test-cases.xml`, and `test_py_ast_check.py`.

### 8.1 Mandatory TDD and Fixture Rules

1. **Strict Config and CWD Isolation (CLAUDE.md Law):**
   - NEVER load or reference the repo-root `config.json` or `config.local.json` in any test runner or unit test.
   - Create self-contained fixture config files (`config.json`, `config.legacy-lowercase.json`, `config.ps-only.json`, `config.trusted-py.json`, `config.bad-*.json`) inside `test\config\ast-cli-python`.
   - Always pass an explicit, controlled `-Cwd` directory to `TestRunner` / `$config._cwd` (using a clean temp dir for normal Python tests and a separate temp dir populated with dummy shadow files like `enum.py` for CWD-shadowing tests) so developer workspace files never affect results.
   - Keep all `.ps1` test files pure 7-bit ASCII (`powershell.exe` 5.1 misparses UTF-8 em-dashes and smart quotes). Construct Unicode smart-quote (U+2018..U+201E) and en/em-dash (U+2013..U+2015) test strings in `.ps1` via `[char]0x2019` / `[char]0x2014`, or place them in UTF-8 `test-cases.xml`.
   - **PowerShell here-string syntax reminder (V3-M4):** A PowerShell here-string MUST have a newline immediately after `@'` and immediately before column-0 `'@` (single-line `@'import json'@` is a PowerShell syntax error):

```powershell
@'
import json
'@ | python -
```

2. **Slice 0.5 Harness Support + True RED -> GREEN Discipline (V3-M4, F12):**
   - First implement Slice 0.5 in `src\TestRunner.ps1`: add `reason-not-contains`, `subresult-count` (excluding `redirection-target`), `subresult-no-tier` (semicolon-separated; `(empty)` means `""` / `unlabeled`), `subresult-matched-pattern`, and `runtime="pwsh7|ps51"`, verified by a meta-test XML containing deliberately failing cases.
   - Implement one slice at a time (Slice 0 -> 0.5 -> 1a -> 1b -> 1c -> 2 -> 3 -> 4). Verify RED before writing `src\` code.
   - **Do NOT assert Decision alone:** assert mechanism-specific outputs (`reason-contains`, `subresult-tier`, `subresult-matched-pattern`, `reason-not-contains="arbitration"`, `subresult-count="1"`, `subresult-no-tier="(empty);unclassified"`, plus automated source scan verifying every recursive `Resolve-Command` call forwards `-Ctx`).

3. **Dual-Runtime and Offline Determinism:**
   - `test\config\ast-cli-python\Run-Tests.ps1` MUST run under both `powershell.exe` (5.1) and `pwsh` (7), handling R18 ternary `?:` explicitly (allow on pwsh 7, ask on WinPS 5.1).
   - Never make network or live LLM calls in tests. Use `python -I -m unittest` for `test_py_ast_check.py`, `$script:PyAstCheckOverride` for timeout/oversize/cap/malformed-JSON/missing-Python paths, and `PRETOOLHOOK_LLMREVIEW_MOCK` if testing `check_blindspot` / LLM tier interactions.

### 8.2 Edge-Case Checklist for the Coding Agent (By Subsystem)

#### Subsystem A -- Get-CommandDomain and Decomposition Boundaries

1. **Cmdlets without whitespace before delimiters (all route 'powershell', R34):**

```powershell
Write-Host("hi")
(Get-Date).Year
{Get-ChildItem}
Get-Date;Get-Location
```

2. **Hyphenated tokens, aliases, and file extensions:**

```text
Must NOT match Test-IsPowerShellCmdletName:
  ssh-keyscan -p 2222 host
  docker-compose ps
  mem0-companion          [digit 0 in mem0]
  restore-copilot-chat.ps1
  Get-Data.exe

MUST match via 104-entry static verb set ('powershell'):
  convertfrom-json
  format-table -autosize
  foreach-object { $_.Name }

PascalCase unknown cmdlet --> routes 'powershell', Tier = 'unregistered_verb':
  Frobnicate-Widget -Name x

PS-only aliases mid-chain --> leaf routes 'powershell', hits modifying rule:
  Get-Date; iex $code
  Get-Date; sal gd Remove-Item
```

3. **Quoted / argument lookalikes (CLI and DOS sovereignty):**

```text
git commit -m "if ($LASTEXITCODE -ne 0) { Remove-Item C:\x }"   --> single git command ('linux' / CLI_Tools)
curl -X POST -H "Content-Type: application/json" https://example.com
aws sso-admin describe-permission-set --permission-set-arn $_   --> single aws command ('aws_cli')
aws ec2 describe-instances | ForEach-Object { $_ }              --> outer 'powershell', leaf aws 'aws_cli'
git diff @{u}                                                   --> PS parse fail --> 'linux'
icacls C:\x /grant Users:(OI)(CI)F                              --> 'dos_cmd', (OI)(CI) not subcommands
```

4. **Cross-shell tokenizer divergences (V3-B1, V4-M1, F1):**

```text
Smart quotes & Unicode dashes (construct with [char]0x2019 = RSQUO and [char]0x2014 = EM_DASH):
  "git log --grep='x$([char]0x2019); Remove-Item C:\temp\x -Recurse; $([char]0x2019)'"   --> ask (V3-R1)
  "python -c 'print(1) #$([char]0x2019);Remove-Item C:\temp\x -Recurse;$([char]0x2019)'"  --> ask, NEVER inline AST certified (V3-R2)
  "pwsh $([char]0x2014)ep Bypass"                                                         --> normalized to -ep

Escape & background-& divergences (all MUST ask):
  git log --grep=a`'b; Remove-Item C:\temp\x -Recurse       [V3-R15: ASCII backtick 0x60 before ']
  git log --grep=a\'b; rm -rf /etc/nginx                   [V3-R16: ASCII backslash 0x5C before ']
  git status & rm -rf /etc/nginx                           [V3-R17: lone & separator]

Non-interference pins (V3-R18, V4-R3 leading & and .):
  & 'C:\git\cc\pre-tool-use-hook\src\Run-AllTests.ps1' -Filter x  --> allow (trusted_program, subresult-count="1")
  & 'C:\tools\x.exe' --version                                    --> ask (unchanged)
  . .\script.ps1                                                  --> drilldown unchanged
  cmd 2>&1  |  ls &> out.txt  |  echo a && echo b                 --> unchanged
  find . -name '*.log' -exec grep -l x {} \;                      --> allow
  awk '{print $1}' f  |  git log --format='%H'                    --> allow
```

5. **Multiple parenthesized command groups (Get-ParenGroupContents, V2-R9):**

```text
aws ec2 describe-instances --filters (aws sts get-caller-identity) --x (aws iam delete-user --user-name bob)
[Must enumerate BOTH groups separately and ask naming delete-user; test 1, 2, and nested ((...)) groups]
```

#### Subsystem B -- PowerShell Test-SafeAst, ForEach-Object -MemberName, Blocks, and Provider/Env Writes

1. **ForEach-Object / % / foreach member invocation (V3-B4, F4):**

```text
MUST ask ("instance member via ForEach-Object -MemberName not on allowlist", V3-R4):
  Get-ChildItem *.tmp | ForEach-Object Delete
  Get-Service Spooler | ForEach-Object -MemberName Stop
  Get-Process notepad | % Kill
  ForEach-Object -MemberName $dyn
```

```text
MUST allow (V3-R19):
  Get-ChildItem | % Name
  Get-ChildItem | ForEach-Object ToString
  Get-ChildItem | ForEach-Object { $_.Name }
```

2. **Unsafe expressions hidden inside allowed cmdlet calls:**

```powershell
MUST ask:
  Write-Output ($svc.Stop())
  Get-Date -Format ([IO.File]::Delete("C:\x"))
  Write-Host "status: $($svc.Stop())"
  & { param($x = $svc.Stop()) }
  function f($x = $svc.Stop()) {}
  Select-Object @{n='X'; e={$_.Delete()}}
  & ([scriptblock]::Create('Remove-Item C:\x'))

MUST allow:
  Write-Host "len: $($arr.Count)"
  Select-Object @{n='KB'; e={[math]::Round($_.Length/1KB, 1)}}
  Invoke-Command -ComputerName srv1 -ScriptBlock { Get-Item $using:p }
```

3. **Provider drives, cmdlet provider writes (P1), unary ++/--, and type casts:**

```powershell
Variable provider writes --> MUST ask ("provider write via variable syntax"):
  ${alias:Get-Date} = 'Remove-Item'; Get-Date
  $alias:ls = 'Remove-Item'; ls C:\x
  ${function:f} = {}
  ${C:\temp\pwn.txt} = 'data'
  ${C:\temp\n.txt}++
  --${C:\temp\n.txt}
  $HKLM:Software = 1
```

```powershell
Cmdlet provider writes (V5-R1) --> MUST ask (MatchedPattern = 'provider-write'):
  Set-Content function:Get-Date 'Remove-Item C:\x -Recurse'; Get-Date
  Set-Content env:GIT_PAGER calc; git log -1
  Add-Content alias:x y
  sc 'Microsoft.PowerShell.Core\Function::Get-Date' 'x'
  Set-Content "env:$dyn" 1

Unchanged / MUST allow (V5-R1b & baseline pins):
  Set-Content env:PYTHONDONTWRITEBYTECODE 1; git status
  Set-Content .\out.txt 'x'
  Set-Content "$env:TEMP\f.txt" x
  sc query w3svc
  $x = 1; $global:x = 1; $script:x = 1; $local:x = 1; $private:x = 1; $variable:x = 1
  [xml]$doc = Get-Content a.xml
  [List[string]]$x = git status    --> stays ask (generic cast regression pin)
```

4. **Unified denied_env_vars_regex and set across all shells (V3-B5, V3-M5, V3-M8, F10):**
   - Test denied vars (`PATH`, `PATHEXT`, `PSModulePath`, `PYTHONPATH`, `PYTHONUSERBASE`, `PYTHONWARNINGS`, `LD_PRELOAD`, `NODE_OPTIONS`, `GIT_PAGER`, `GIT_CONFIG_COUNT`, `GIT_CONFIG_KEY_0`, `GIT_CONFIG_VALUE_0`, `GIT_CONFIG_PARAMETERS`, `HOME`, `USERPROFILE`, `APPDATA`, `KUBECONFIG`, `AWS_CONFIG_FILE`, `DOCKER_CONFIG`, `TF_CLI_CONFIG_FILE`, `NPM_CONFIG_SCRIPT_SHELL`, `CURL_HOME`, `WGETRC`) across PS `$env:`, Bash prefix, Bash export, `env` wrapper, and CMD `set "PATH=C:\evil"` --> all ask (`MatchedPattern = 'denied-env-var'`, V3-R5).
   - Benign (`$env:PYTHONDONTWRITEBYTECODE = '1'`; `git status`, `LC_ALL=C sort a.txt`, `set FOO=bar`, `set /a x=1+1`, `set PATH` query without `=`) --> allow; `set /p X=` --> ask.

5. **PS 7 vs. WinPS 5.1 AST nodes and Linux 2.5 brace rules (V3-M1, F7):**

```powershell
MUST allow:
  git fetch && git status | Select-Object -First 5
  Get-Item C:\x || Write-Output 'missing'
  inspect_logs() {                       [multi-line header-only '{', test-cases.xml:1295, V3-R9]
  for i in {1..10}; do echo $i; done     [V3-R10]
  echo "${VAR:-a b}"                    [V3-R10]

MUST ask (R16, V2-R23):
  cleanup() { rm -rf /etc/nginx; }
  function f { Remove-Item C:\Windows\x -Recurse ;   [forced unclosed brace parse error]
```

#### Subsystem C -- Step 0a Stdin-Consumer Gate, Bodies, Wrappers/xargs/Remote, and awk/sed (F2, F3, F6, F9, P2 through P6)

1. **General wrapper unwrapping, xargs (P4), -lc bundles, script operands (P2), and awk/sed (P5):**

```text
Wrappers & xargs --> MUST ask:
  env rm -rf /etc/nginx
  env -S 'rm -rf /etc/nginx'
  nohup rm -rf /etc/nginx
  timeout 5 rm -rf /etc/nginx
  xargs rm -rf < list.txt
  cat list.txt | xargs rm -f C:\temp\decoy.txt       [ArgsFromStdin blocks editable_delete]
  echo calc | xargs -I{} {}                          [V5-R4: MatchedPattern = 'xargs-stdin-args']
  echo 'rm -rf /etc/nginx' | xargs -I{} bash -c '{}' [V5-R4]
  echo evil.sh | xargs sh                            [V5-R4]
  echo x | xargs -I{} python -c '{}'                 [V5-R4]

xargs & wrapper non-interference --> MUST allow (V5-R4b):
  cat files.txt | xargs -n1 wc -l
  cat files.txt | xargs grep -l TODO
  env | printenv PATH | command -v git | timeout 5 git status

Shell & PowerShell script operands (V3-R7, V5-R2, V5-R2b, V5-R2c):
  bash ./evil.sh                                    --> ask
  sh ./evil.sh                                      --> ask
  'echo hi' | bash ./evil.sh                        --> ask (V5-R2)
  'x' | sh /dev/stdin                               --> ask (V5-R2)
  pwsh -NoProfile .\evil.ps1                        --> ask (V5-R2b)
  powershell.exe -NoProfile .\evil.ps1              --> ask (V5-R2b)
  'Get-Date' | pwsh -NoProfile .\evil.ps1           --> ask (V5-R2b)
  bash --rcfile C:\temp\evil.sh -ic 'ls'            --> ask (closed option list)
  pwsh -NoProfile -ep Bypass -File .\src\Run-AllTests.ps1 --> allow (trusted_program, V5-R2c)
```

```text
PS-path & bundled -lc (V4-R5, V4-R5b):
  Get-ChildItem; bash -c 'ls -la'        --> allow
  Get-ChildItem; sh -c 'ls -la'          --> allow
  bash -lc 'ls -la'                      --> allow
  bash -lc 'rm -rf /etc/nginx'           --> ask
  sh -ec 'rm -rf /etc/nginx'             --> ask
  Get-ChildItem; bash -c $cmd            --> ask

awk & sed program gate (V4-R6, V4-R6b, V5-R5, V5-R5b):
  awk 'BEGIN{system("rm -rf /etc/nginx")}'                     --> ask
  awk -e 'BEGIN{system("rm -rf /etc/nginx")}' data.txt        --> ask (V5-R5: -e program)
  awk 'BEGIN{f="sys" "tem"; @f("calc")}'                       --> ask (V5-R5: @f() indirect call)
  awk 'BEGIN{ n = 4 / 2; system("calc"); m = 9 / 3 }'          --> ask (V5-R5: division 4/2 must NOT blank system)
  awk -f prog.awk data | awk -E prog.awk                       --> ask
  sed -n '1e rm -rf /etc/nginx' notes.txt                      --> ask
  sed 's/a/rm/e' f | sed -n 'w /etc/passwd' f                  --> ask
  sed -ni 's/a/b/' f | sed -n -i 's/a/b/' f                    --> ask
  awk '{print $1}' f | awk -e '{print $1}' f                    --> allow (V5-R5b)
  awk '$1 ~ /err/ {print $2 / 2}' f                            --> allow (V5-R5b)
  awk '{ n = $1 / 2; print n }' f                              --> allow (V5-R5b)
  sed -n '1,5p' f | sed 's/error/warn/g' f                      --> allow
  cat <<'EOF' | sed 's/a/b/'                                   --> allow
```

2. **Step 0a ordering, < / <<< / <(...) stdin sources, wrapper inheritance (P3), -NoExit/--noexit, and remote peeling (P6):**

```powershell
Step 0a before sudo, trusted_programs, & STDIN_PROGRAM_SINKS (P8, V6-R1..V6-R5):
  sudo bash <<'EOF' (+ newline + rm -rf /etc/nginx + newline + EOF) --> ask, Reason contains 'stdin' (V3-R8)
  'println("x")' | groovy.bat                                     --> ask
  'clean' | diskpart                                              --> ask (V6-R1: MatchedPattern = 'stdin-consumer-gate')
  'process call create calc' | wmic                               --> ask (V6-R1b)
  'advfirewall set allprofiles state off' | netsh                --> ask (V6-R1b)
  echo '!calc' | dc | echo 'puts [exec calc]' | tclsh | echo 'system("calc")' | irb --> ask (V6-R2)
  echo 'ls' | at now                                              --> ask (V6-R3: body allow must NOT win)
  'C:\Windows\win.ini' | Clear-Content                            --> ask (V6-R4)
  Get-Content a.txt | Select-String foo                           --> allow (V6-R5)
```

```text
Bash <, <<<, and <(...) input forms (V4-R2, V4-R2b):
  bash < evil.sh                     --> ask
  bash <<< 'rm -rf /etc/nginx'       --> ask
  bash <(echo 'rm -rf /etc/nginx')   --> ask
  cmd < x.cmd | python3 < x.py       --> ask
  bash <<< 'ls -la'                  --> allow, Reason contains 'bash stdin body'

Wrapper stdin inheritance (V5-R3c, V5-R3d):
  Get-Content .\evil.sh | bash -c bash              --> ask
  Get-Content .\evil.ps1 | pwsh -NoProfile -Command 'pwsh -NoProfile -' --> ask
  cat x | sh -c 'exec bash'                         --> ask
  Get-Content a.txt | bash -c 'wc -l'               --> allow
  'x' | pwsh -NoProfile -Command 'Get-Date'         --> allow

Bodies with $(...), paired `...` backticks, redirects, or nested bash -c (V3-R3):
  echo "$(rm -rf /etc/nginx)" | echo `rm -rf /etc/nginx` | echo hi > /etc/passwd   --> ask

pwsh flags, -NoExit/--noexit, & python -i (V3-R12, V4-R1, V5-R3, V5-R3b -- all ask, !arbitration):
  'Remove-Item C:\x' | pwsh -ep Bypass
  'Remove-Item C:\x -Recurse' | pwsh -NoProfile -NoExit -Command 'Get-Date'
  'Remove-Item C:\x -Recurse' | pwsh --noexit -Command 'Get-Date'
  'Remove-Item C:\x -Recurse' | pwsh -noe -c 'Get-Date'
  "import os; os.system('calc')" | python -i -c "print(1)"
  python -ic "print(1)"
  'del /f /q C:\x' | cmd /k echo hi

Remote sinks (P6, V5-R6, V5-R6b -- judged with -IsRemote $true):
  'rm -rf ~/x' | ssh prod-host                            --> ask (local editable_delete NEVER applies)
  ssh prod-host 'sudo bash -s' <<'EOF' ... rm -rf /var/app --> ask
  docker exec -i ctr sh <<'EOF' ... rm -rf /                 --> ask
  kubectl exec -i pod -- bash <<'EOF' ... rm -rf /           --> ask
  ssh prod-host 'bash -s' <<'EOF' ... ls -la; uname -a       --> allow (V5-R6b)
  'uptime' | ssh prod-host                                    --> allow (V5-R6b)
```

3. **cat <<'EOF' forwarding and same-block $strVars / $pathVars disqualifiers (M4):**

```text
cat <<'SCRIPT' | bash (safe body)            --> allow (test-cases.xml:1277 pin)
cat evil.sh <<'EOF' | bash                   --> ask (cat has file operand -> StdinIsLiteral = $false)
cat <<'EOF' | sed 's/a/b/' | bash            --> ask (non-literal intermediate stage)
python3 - <<PY (unquoted with $(...))        --> ask
python3 - <<-'PY' (tab-indented)             --> allow (leading tabs stripped before py_ast_check.py)
my_custom_cli <<'EOF' ... rm -rf /etc/nginx  --> ask (unknown consumer)

Same-block variable disqualifiers (all MUST ask):
  $s = 'print(1)'; $s = Get-Content evil.py; $s | python -    [reassigned]
  $s | python -; $s = 'print(1)'                              [used BEFORE assigned -- order matters!]
  if ($x) { $s = 'print(1)' }; $s | python -                  [conditional assignment]
  $s = 'print(1)'; Get-Content evil.py -OutVariable s; $s | python -  [also -ov +s, -pv s, Set-Variable s, [ref]$s]
  $s = "print('$x')"; $s | python -                           [double-quoted / interpolated, not SingleQuoted]
```

#### Subsystem D -- Inline Python (py_ast_check.py) and CWD / Quoting Edge Cases

1. **Shell-invariant -c quoting (V2-B5):**

```text
MUST allow:
  python -c 'import sys; print(sys.version)'
  python -c "import json; print(json.dumps({'a': 1}))"

MUST ask (Tier = 'unclassified'):
  python -c 'print(''__import__(chr(111)+chr(115)).system(chr(99))'')'  [adjacent '' bash concatenation]
  python -c 'print("__import__(''os'').system(''calc'')")'             [inner " CRT quote stripping]
  python -c "print(\"$HOME\")"                                          [inner \ and $]
```

2. **Callable-as-value, bound-method, re-export, type(), arity, taint, and dunder checks (B5 through B7, V2-B4, F11):**

```text
MUST ask:
  list(map(exec, ['...']))
  list(map(open, ['x'], ['w']))                         [two list args: filenames ['x'] and modes ['w']]
  sorted(f, key=os.remove)
  json.loads(s, object_hook=os.remove)
  re.sub('.', shutil.rmtree, s)
  list(map(Path('x').write_text, ['pwn']))
  sorted([True], key=Path('x').unlink)
  iter(p.unlink, 1)                                     [2-arg iter sentinel form]
  list(map(p.open, ['w']))
  (lambda: 1)() | funcs[0]() | functools.partial(os.remove, 'x')()
  operator.methodcaller('unlink')(p) | operator.call(os.remove, 'x')
  @my_decorator on def f(): pass
  os.path.os.system('x') | platform.os.system('x')
  sys.modules['os'].replace('a', 'b') | sys.modules['shutil'].copy('a', 'b')
  t = type(p); t.replace(p, 'b') | type(p).replace(p, 'b') | type('Dyn', (), {})
  P = pathlib.Path; P.replace(p, 'b')
  p.copy('dst')                                         [1-arg Path.copy]
  Path('a').replace('b') | 'abc'.replace(*args)         [1-arg / starred .replace]
  open('a.txt', 'w') | open('a.txt', 'r+') | open('a.txt', mode=m)   [dynamic variable m!]
  Path('a.txt').open('wb') | open('a.txt', opener=o)
  d = {}; d = os.environ; d['X'] = '1' | os.environ['X'] = '1'
  print(f"{shutil.rmtree('x')}") | if False: os.remove('x')
  ().__class__.__bases__[0].__subclasses__()             [double underscores on __class__, __bases__, __subclasses__]

MUST allow:
  sorted(paths, key=os.path.basename) | list(map(str.strip, lines))
  isinstance(p, Path) | list(map(Path, ['a', 'b']))
  iter([1, 2]) | p.name | s.lower
  type(e).__name__                                       [double underscore __name__]
  Path.home() | Path.cwd() | d.copy()
  'abc'.replace('a', 'b') | 'abc'.replace('a', 'b', 1)
  open('a.txt') | open('a.txt', 'rb') | Path('a.txt').open('r', encoding='utf-8')
  d = {}; d['k'] = 1 | a, *rest = [1, 2, 3]
  sys.platform.startswith('win') | sys.version.split()[0] | sys.version_info.major
  os.sep.join(['a', 'b']) | json.load(sys.stdin)['k']
```

3. **CWD shadowing, Get-PythonInvocation flag boundary, cd taint, target trust, and caps (F8, V3-M2):**
   - Shadow files `enum.py`, `re.cp313-win_amd64.pyd`, or `json\__init__.py` in `_cwd` without `-I`/`-P` --> ask; trailing `-I` after `'-'` (`"python - -I"`, where `-I` is `sys.argv`, V3-R11) --> shadow scan still runs --> ask; `"python -BI -"` --> allow; namespace dir `json\` without `__init__.*` --> allow.
   - Any `cd` / `Set-Location` / `Push-Location` in the call (including across nested `pwsh -Command -` bodies, V3-R14) without `-I`/`-P` --> ask (`Tier = 'unclassified'`); with `"python -I -"` --> allow.
   - Target paths `\\evil\share\python.exe`, `\\?\C:\py\python.exe`, `%LOCALAPPDATA%\Microsoft\WindowsApps\python.exe`, unlisted `C:\Users\Public\python.exe` --> ask; absolute user-owned path matching `^...$` in `trusted_interpreters` (never broad `^.*\\\.venv\\...`) --> allow.
   - Operational bounds (5th check > `max_checks_per_command`, > 32768 bytes, timeout, SyntaxError) --> ask (`Tier = 'unclassified'`).

#### Subsystem E -- CLI_Tools, Global-Scoped git -c & --exec-path Rules, and Legacy Fixtures (V2-M1, V3-B5, V4-M2, P7)

```text
Case-sensitive grep -O (uppercase O) vs -o (lowercase o):
  git grep -o "foo"                                --> allow
  git grep -O vim "foo" | git grep -Osh "foo"      --> ask
  git grep -iOsh "foo" | git grep --open-files-in-pager=sh "foo" --> ask

Global -c & --exec-path vs post-subcommand -c (V4-R4, V4-R4b, V5-R7, V5-R7b):
  git -C C:\repo log -1                             --> allow
  git --exec-path                                   --> allow (V5-R7b: bare flag prints path)
  git --exec-path log -1                            --> allow (V5-R7b: subcommand stays 'log')
  git -c color.ui=always log -1                     --> allow
  git -c core.whitespace=cr-at-eol diff --check     --> allow
  git -c diff.suppressBlankEmpty=true show          --> allow
  git show -c HEAD | git log -c --stat | git diff -c --> allow (V4-R4: post-subcommand -c)
  git grep -c foo                                   --> allow (V4-R4: 'foo' stays in _positionals)
  git --exec-path=C:\temp\evil fetch origin         --> ask (V5-R7)
  git -c core.pager=calc log -1                     --> ask
  git -c core.pager=calc grep -c foo                --> ask (V4-R4b)
  git -c include.path=C:\temp\evil.cfg log -1       --> ask (V3-R6)
  git -c core.hooksPath=NUL commit -m x              --> ask
  git -c core.pager=calc -c color.ui=always log -1  --> ask
  git -c alias.x="!calc" x                          --> ask (no space after !)
  git --config-env=diff.external=EVIL diff          --> ask
  git --config-env diff.external=EVIL diff          --> ask
```

```text
git config / symbolic-ref / hash-object:
  git config --get core.autocrlf | git config -l        --> allow
  git config get user.name | git config list            --> allow
  git hash-object --stdin                               --> allow
  git config user.name x | git config --global user.name x --> ask
  git config set user.name x | git config --unset x     --> ask
  git symbolic-ref HEAD refs/heads/main                 --> ask
  git hash-object -w a.txt                              --> ask

Folded tool unregistered wording & fixture compatibility:
  docker frobnicate | docker-compose frobnicate | kubectl frobnicate
  helm frobnicate | k frobnicate | terraform -chdir=prod frobnicate
    --> all ask (Tier = 'unregistered', "<tool> subcommand 'frobnicate' not registered")
  Lowercase domain keys ("powershell", "linux") and PS-only fixture (no Linux/CLI_Tools) --> unchanged
```

## 9. Planned Delta to CURRENT-DESIGN.md (Apply on GREEN)

Once Slices 0 through 4 are green under both powershell.exe 5.1 and pwsh 7:

- **Section 1 / Section 5.2:** Document Get-CommandViews / Split-BashTopLevel (F1), Invoke-ClassifyEngine (F3), Test-PowerShellAstStructure, Get-PowerShellUnsafeExpressions, Step 0a Stdin-Consumer Gate (`$Ctx` F2 + wrapper stdin inheritance P3 + DATA_STDIN_CONSUMERS F9 + arbitration lockout), Expand-CommandWrapper (xargs P4 + remote peeling P6) + script operand rules (P2) + Test-AwkSedSafety (P5), paired bash backtick extraction, and py_ast_check.py.
- **Section 2:** Add `src/py_ast_check.py` and the Slice 0.5 `TestRunner.ps1` attributes (F12).
- **Section 4:** Update config.json schema to the 5-section commands layout (PowerShell, DOS_CMD, Linux, CLI_Tools, AWS_CLI), safe_expressions.member_name_allowlist (F4), safe_expressions.denied_env_vars_regex (F10), safe_expressions.python (trusted_interpreters, require_isolated, timeout_ms: 1500), and parameter_commands `"match": "regex" | "regex_outside"` + `"position": "global"` + `"case_sensitive_param"` (F5, V4-M2, P7).
- **Section 5.5:** Update Test-SafeAst table (CommandElements[0..] walk, ForEach-Object StaticParameterBinder MemberName gate F4, CommandParameterAst, UsingExpressionAst, ParamBlock/CleanBlock, variable + cmdlet provider-drive P1 + denied_env_vars_regex guard, Throw/Exit/Return/Break/Continue/FunctionDefinition, PS7 PipelineChainAst/TernaryExpressionAst).
- **Section 11:** Record retirement of top-level Docker/Kubernetes/Terraform config keys and Linux.parameter_commands in root configs (with legacy fixture fallback retained).
