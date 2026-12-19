# Design: AST-Structural PowerShell Routing, CLI_Tools Consolidation, and Inline Python AST Certification (v5 — Post-Review v4)

Date: 2026-12-18 (v5: incorporates V4-B1, V4-B2, V4-M1..V4-M4, all §3 minor refinements, and V4-R1..V4-R6b from 2026-12-18-ast-domain-cli-tools-python-review-v4.md, building on review v3, review v2, and review v1) **Status:** DESIGN APPROVED & HARDENED (v5) — implementation-ready across Slices 0–4 **Companion spec (implementation contract):** 2026-12-18-ast-domain-cli-tools-python-spec.md **Empirical evidence:** 2026-12-prehook-unclassified-analysis.md **Baseline reference:** CURRENT-DESIGN.md (1,706/1,706 recorded 2026-11-29; Slice 0 re-records exact count on starting HEAD 6b85d4c +)

## 1. Motivation, Live Security Holes, & Empirical Findings

### 1.1 Priority #1 — Live False-ALLOW Security Holes Discovered (Not Just Log Noise)

Code and runtime probes on HEAD (6b85d4c, pwsh 7.4) confirmed that the misrouting and AST/fallback gaps are **active false-ALLOW security vulnerabilities**, not merely noisy log labels. Today, every command below auto-approves (`Decision = allow`):

| Live False-ALLOW Command (Today = `allow`) | Why Today's Engine Silently Allows It |
| --- | --- |
| `if ($true) { Remove-Item C:\Windows\x -Recurse }` | `Get-CommandDomain` -> `'linux'`; `Split-NotInQuotes` keeps `{...}` whole; `Resolver` 2.5c looks for bash `then`, finds none, blanket-allows `if`! |
| `foreach ($f in $files) { Remove-Item $f -Force }` | Same: `'linux'` -> 2.5c looks for bash `do`, finds none, blanket-allows `foreach`! |
| `if (Test-Path x) { Get-Date } else { Stop-Service Spooler }` | Same: `'linux'` -> 2.5c blanket-allows the whole `if/else` block! |
| `$s = Get-Service X; $p = $s.Stop()` | `Get-Service` makes `$astCommands.Count = 1`; non-cmdlet AST statements (`$s.Stop()`) are never checked when `$astCommands.Count > 0`! |
| `Get-ChildItem *.tmp \| ForEach-Object { $_.Delete() }` | `Test-SafeAst` treats an allowed `CommandAst` (`ForEach-Object`) as an opaque leaf without walking `CommandElements[1..]`! |
| `Write-Output ($svc.Stop()) / Write-Host "$$($svc.Stop())"` | Same: `Test-SafeAst` never inspects argument subexpressions of an allowed `CommandAst`! |
| `${alias:Get-Date} = 'Remove-Item'; Get-Date / $alias:ls = 'Remove-Item'; ls C:\x` | `Test-SafeAst` accepts any `VariableExpressionAst` LHS regardless of PSProvider drive (`alias:`, `function:`, `${C:\file.txt}`, `HKLM:`, or dangerous `$env:GIT_PAGER`)! |
| `'rm -rf /etc/nginx' \| bash` / `'rm -rf /etc/nginx' \| sudo bash` / `Get-Content .\evil.sh \| bash` | `bash` / `pwsh` resolve `read_only` in `Invoke-PowerShellArbitration` and tier lists without inspecting piped stdin or wrappers! |
| `'Remove-Item C:\x' \| pwsh -NoProfile -NonInteractive` / `'Remove-Item C:\x' \| pwsh -NoExit -Command 'Get-Date'` / `'Remove-Item C:\x' \| iex` | `pwsh` without `-Command`/`-File` — and `pwsh -NoExit -Command ...` (V4-B1) — executes piped stdin; bare `iex` routes `'linux'` and allows via 2.5h single-word marker! |

| `bash < evil.sh` / `bash <<< 'rm -rf /etc/nginx'` / `bash <(echo 'rm -rf /etc/nginx')` / `bash -lc 'rm -rf /etc/nginx'` | Bash `<`, `<<<`, and `<(...)` input forms (V4-B2) and bundled `-lc`/`-ec` flags (V4-M3) bypass pipe/heredoc/-c checks and match "bash" `read_only`! |
| `awk 'BEGIN{system("rm -rf /etc/nginx")}'` / `sed -n '1e rm -rf /etc/nginx' notes.txt` | `awk` and `sed` (?!-i).* allow command-executing / file-writing `awk` and GNU `sed` programs (V4-M4)! |
| `function f { Remove-Item C:\Windows\x -Recurse -Force }` | `'linux'` (`function` missing from PS markers) -> 2.5c (`function` in `$shellFlowKeywords`) allows without inspecting `{...}` body; single-line bash `cleanup() { rm -rf /etc/nginx; }` allows via 2.5e! |
| `FOO=bar rm -rf /tmp/x` / `GIT_PAGER=calc git log -1` / `GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.pager GIT_CONFIG_VALUE_0=calc git log -1` | `Resolver` 2.5g greedy `(\S*\s*)+` regex swallows `rm -rf /tmp/x`, and execution/config-hijacking env vars (`GIT_PAGER`, `GIT_CONFIG_*`, `LD_PRELOAD`, `PYTHONPATH`, `HOME`) allow! |
| `git -c core.pager=calc log -1` / `git -c include.path=C:\temp\evil.cfg log -1` | `-c` is consumed as a benign global value flag in `parameter_commands.git`, ignoring command-executing / file-including config keys! |
| `git log --grep='x';Remove-Item C:\temp\x -Recurse;'` / `git log --grep=a'b; Remove-Item ...` / `git log --grep=a'b; rm -rf ...` / `git status & rm -rf ...` | Cross-shell tokenizer divergence (V3-B1): `Split-NotInQuotes` misses Unicode smart quotes (U+2018..U+201E), PS backtick escapes, bash `\'` escapes, and lone `&` separators! |
| `Get-ChildItem *.tmp \| ForEach-Object Delete` / `Get-Service X \| ForEach-Object -MemberName Stop` | `ForEach-Object -MemberName` invokes mutating methods via a `StringConstantExpressionAst` bareword with no `InvokeMemberExpressionAst` (V3-B4)! |
| `env rm -rf /etc/nginx` / `bash ./evil.sh` / `xargs rm -rf < list.txt` | Prefix-anchored `"env"`, `"bash"`, and `"xargs"` `read_only` entries allow arbitrary wrapped commands and script files (V3-B6)! |

**Consequence for implementation order (B1, F12, §5.13):** Harness attributes (Slice 0.5) and security/tokenization/engine fixes (Slices 1a -> 1b -> 1c) MUST land first, before CLI_Tools reorganization (Slice 2) or py_ast_check.py (Slice 3).

### 1.2 Empirical Log Noise Findings (December 2026 Corpus)

Analysis of 20 December 2026 hook logs (`C:\temp\logs\prehook\2026-12-*.log`, 1,411 paired blocks, 2,483 non-standard subcommand rows) showed **92.9%** of non-standard tier labels fell into two buckets:

- **unlabeled** (1,099 rows, 613 distinct strings): empty `Tier` slots printed as `unlabeled` by `Logger.ps1` / `LlmReview.ps1` — dominated by `if (...) { ... }` (193), `for/foreach` (155), `@'` here-string openers (103), `{}/()` blocks (107), and unspaced `name=value` lines (172).
- **unclassified** (1,207 rows, 718 distinct strings): `Resolver.ps1` "unknown command" fallback (`ask`) — dominated by shredded inline Python lines (`import`, `def`, `print`, `assert`, `with`, `except`, spaced `x = ...` assignments, `@' | python -` terminators) plus PowerShell data expressions (`[pscustomobject]@{...}`, `$var.prop`).

Because the LLM second opinion **never downgrades a local `ask` to `allow`** (`LlmReview.ps1` line 11), every `unclassified` fragment forces a manual prompt.

### 1.3 Summary of Root Causes

1. **`Get-CommandDomain` misroutes compound PowerShell to `'linux'`:** Scripts starting with `if`, `foreach`, `function`, `@'`, `(Get-Item x).Delete()`, `$p = $service.Stop()`, or `<cli> | ConvertFrom-Json` miss the narrow start-anchored Verb-Noun + 5-marker check and fall into `'linux'`.
2. **Incomplete `Test-SafeAst` + missing mixed-statement & argument AST verification + PS 5.1/7 drift:**
   - Missing pure control-flow nodes (`ThrowStatementAst`, `ExitStatementAst`, `ReturnStatementAst`, `BreakStatementAst`, `ContinueStatementAst`) and PS7-only nodes (`PipelineChainAst &&/||`, `TernaryExpressionAst ?:`), plus `CommandParameterAst` when walking command arguments.
   - `CommandAst` in `$AllowedCommands` is treated as an opaque leaf (ignoring `($svc.Stop())` or `{ $_.Delete() }` in its arguments), `VariableExpressionAst` ignores provider drives (`${alias:...}`, `${C:\...}`, `$env:`), and `$astCommands.Count -gt 0` skips `Test-SafeAst` on sibling expression statements while appending regex `Split-SubshellCommands`.
3. **Here-strings (`@' ... '@ | python -`) & piped shell sinks:**
   - Routed to `'linux'`, `Split-NotInQuotes` flips `$inSingle` parity on `@'` and `-split '\r?\n'` shreds Python into 12-74 fake Linux lines; meanwhile `Get-AstCommands` Section 4 re-splits multi-line piped literals, while piped shell sinks (`| bash`, `| pwsh -Command -`, `| iex`) lack a Stdin-Consumer Gate.
4. **`Resolver.ps1` Linux Step 2.5 security & tier defects:** Uninspected `{...}` bodies in 2.5c (`if`/`foreach`) and 2.5e (`cleanup() { ... }`), greedy `(\S*\s*)+` command-swallowing in 2.5g (`FOO=bar rm -rf x`), bare `iex` slipping through 2.5h, and missing `Tier` stamps producing `unlabeled`.
5. **Cross-platform CLI tools outgrew `commands.Linux`:** `git`, `python`, `jcmd`, `ruby`, `chef`, `knife`, `curl`, `docker`, `kubectl`, `helm`, and `terraform` need a dedicated `commands.CLI_Tools` section with config-driven discovery so adding tools is config-only.

## 2. Interview & Post-Review Decisions Ledger

| ID | Topic | Ruling |
| --- | --- | --- |
| D1 (Q1 + V2-M5) | `commands.CLI_Tools` consolidation | Create peer section `commands.CLI_Tools`. Move `Linux.parameter_commands` (git, python, curl, plus jcmd, ruby, chef, knife in `config.local.json`, and `tar` where configured), cross-platform `Linux` tier entries (gh, javap, gradlew, adb), add new gap-fill ssh-keyscan, and fold Docker, Kubernetes (incl. helm), and Terraform into `commands.CLI_Tools`. `commands` has 5 sections: PowerShell, DOS_CMD, Linux, CLI_Tools, AWS_CLI. Pre-existing test fixtures (`test/config/**`) stay untouched except `test/config/live/config.json` (the synced mirror of root `config.json` via `Sync-Fixtures.ps1` in Slice 4, verified green both before and after sync). |
| D2 (Q2 + B9/B10/V2-M5) | Trusted checker vs. target Python interpreter | **Two distinct gates:** (1) **Checker binary (B10):** Resolved once at Load-Config via `Get-Command -CommandType Application` (never CWD!), rejecting WindowsApps 0-byte Store stubs, invoked by absolute path with `-I -S -X utf8`, 1500 ms default timeout, and max `4` checks per tool call (including any arbitration re-resolutions). (2) **Target binary (B9, V2-M5):** Certified only if bare python/python3/py (.exe) or `[IO.Path]::GetFullPath`-canonicalized non-UNC/non-`\\?\` path matching an anchored `^...$` regex in `safe_expressions.python.trusted_interpreters`; arbitrary `'C:\Users\Public\python.exe'` asks. |
| D3 (Q3 + V2-B5/V3-B1) | `py_ast_check.py` v1 scope & shell-invariant `-c` | Inline code only in v1: **Form 2 (primary):** piped literal `@'...'@ \| python -`, quoted bash heredoc `<<'PY'`/`<<-'PY'`, and top-level unconditional prior literal bindings `$py`/`$s` (M4). **Form 1 (-c, V2-B5, V3-B1):** eligible only when the raw `-c` token excludes Unicode smart quotes (`\u2018-\u201E`) and is either single-quoted `^'[^'\u2018-\u201E]*'$` (not ending in `\`) or double-quoted `^"[^"\u2018-\u201E]*"$`. `python script.py` and `bash script.sh` (OQ6) stay ask. |
| D4 (Q4 + V2-M4/V3-M2) | Network/HTTP, `find_spec`, & CWD shadowing (OQ2) | Always ask in v1 for network/HTTP/socket libraries, `importlib.util.find_spec`, `platform.{architecture,uname,processor}`, and `uuid.uuid1`. CWD shadowing (F8, OQ2): `Get-PythonInvocation` parses interpreter flags only before `-c`/`-m`/`-`/script (`-BI` -> `B, I`; trailing `-I` after `-` is `sys.argv`, V3-R11); `CwdChangedInCall` taints if `cd`/`Set-Location`/`Push-Location`/`Pop-Location` appears **anywhere** in the tool call (V3-R14); `require_isolated` defaults to `false` (OQ2), with the cross-call persistent-terminal `cd` residual explicitly documented. |
| D5 (Q5 + V2-M3/V3-B5/V3-M5/V4-M2) | `Tier`, `Reason`, & Unified Env / Git `-c` Policy (OQ4, OQ5) | - Certified read-only inline Python -> `Tier = 'read_only'`. Concrete unsafe Python AST -> `Tier = 'modifying'` (ask). Indeterminate Python -> `Tier = 'unclassified'` (ask).<br>- Unallowlisted PS instance method -> `Tier = 'unclassified'` (instance method not on allowlist: `.Stop()`); `ForEach-Object -MemberName` (F4, OQ3) -> instance member via `ForEach-Object -MemberName not on allowlist: .Delete()`.<br>- **Unified Env Denylist (F10, OQ5):** Includes execution-hijacking vars, `GIT_CONFIG_COUNT`/`KEY_*`/`VALUE_*`/`PARAMETERS` (V3-B5), and config-redirection vars (`HOME`, `USERPROFILE`, `APPDATA`, `LOCALAPPDATA`, `XDG_CONFIG_HOME`, `KUBECONFIG`, `AWS_CONFIG_FILE`, `DOCKER_CONFIG`, `TF_CLI_CONFIG_FILE`, `NPM_CONFIG_*`, `PYTHONUSERBASE`, `PYTHONWARNINGS`, `CURL_HOME`, `WGETRC` — verified 0 shell-level false asks across 2026-12-01..17; the 17 substring matches in those logs are Python `dict(...)` kwargs inside inline snippets routed to `py_ast_check.py`), enforced across PS `$env:`, bash `VAR=v`/`export`, `env` wrapper, and Linux-path `set`.<br>- **Global-Scoped Git `-c` Allowlist (F5, OQ4, V4-M2):** Uses `"position": "global"` + `"match": "regex_outside"` so `-c`/`--config-env` values are consumed and judged **only before the subcommand** (preserving post-subcommand `git show -c HEAD`, `git log -c`, and `git grep -c foo` — V4-R4); any unlisted pre-subcommand `-c`/`--config-env` key asks! |
| D6 (Q6 + §5.13) | Staged slice order & OQ1 hygiene | Slice 0 (baseline) -> Slice 0.5 (F12 TestRunner attributes + meta-tests) -> Slice 1a (F1 dual-view tokenization with non-leading `&` rule V4-M1; OQ1 budget: 0 regressions on baseline suite, `<= 2%` new asks on 2026-12-01..17 read-only corpus — excluding 2026-12-18* live review-probe logs — before narrowing PS union to cmdlet/alias/CLI heads) -> Slice 1b (F3 zero-diff Invoke-ClassifyEngine refactor + F2 `$Ctx` at Step 0a covering pipes, `<<`, `<<<`, `<`, and `-NoExit` V4-B1/V4-B2) -> Slice 1c (F4 binder, F6 general wrapper unwrap + `-lc` bundles V4-M3 + `.sh`/`<(...)` script ask + `awk`/`sed` program gate V4-M4, F7 brace rule, Test-SafeAst, F10 env + set) -> Slice 2 (CLI_Tools + `"position": "global"` + `regex_outside` V4-M2) -> Slice 3 (py_ast_check.py + F8/F11) -> Slice 4 (live config migration). |

## 3. Architecture Overview (Four Pillars)

```text
Incoming command string
|
+-- 1. Dual-View Tokenization & Domain Routing (Get-CommandViews + Get-CommandDomain, memoized)
|   +-- Step 0: Memory-scope $var = / [type]$var = + non-denied $env: strip (anchored ^)
|   +-- Step 1: Leading PS cmdlet (104-entry static verb set / PascalCase) OR PS-only alias -> 'powershell'
|   +-- Step 2: Dual-View Single-Command Sovereignty (F1 — BOTH Bash view AND PS AST view must see
|   |           1 command, no lone &, no smart-quote/backtick divergence, not @'/@"):
|   |           KnownBinaryPrefixes | DosMarkerRegex | ConfiguredCliHeads
|   |       -> 'powershell'
|   +-- Step 3: Fast PS markers ($_, $PSItem, | ForEach-Object, | Where-Object, @()) -> 'powershell'
|   +-- Step 4: Guarded AST Structural Probe (Test-PowerShellAstStructure) -> 'powershell'
|   +-- Step 5: Compound prefix fallback (KnownBinaryPrefixes / DosMarkerRegex / 'linux')
```

```text
2. Unified Engine (Invoke-ClassifyEngine — shared by top-level AND all recursive body checks, F3!)
   +-- PowerShell path: CommandAsts + piped .StdinText + Get-PowerShellUnsafeExpressions
   |   (walks CommandElements[0..], ParamBlock/CleanBlock, UsingExpressionAst, ForEach-Object
   |   StaticParameterBinder MemberName F4, provider/env writes, PS7 && || ?:)
   +-- Non-PowerShell path: Union of Split-Commands (smart-quote aware) + Split-BashTopLevel
       (bash \'/$'...' + non-leading lone &) + PS CommandAst union when PsOk (F1), heredoc/<<<
       .StdinText + < stdin source (V4-B2), Find-NestedCommands (incl. -lc bundles, V4-M3),
       Split-SubshellCommands ($(...), <(...), >(...), and paired bash `...` backticks)
3. Per-Subcommand Resolution (Resolve-Command with forwarded $Ctx — F2!)
   +-- Step 0a: Stdin-Consumer Gate FIRST on ANY stdin source (pipe, <<, <<<, < — V4-B2):
   |   • Peels wrappers via Expand-CommandWrapper; routes literal bodies into Invoke-ClassifyEngine
   |     (Depth <= 3, AllowArbitration=$false, shared PyAstChecksUsed & CwdChangedInCall — F3!)
   |   • Exact pwsh code-source flags, overridden ON whenever -NoExit/-noe is present (V4-B1)!
   |   • Expanded DATA_STDIN_CONSUMERS (incl. ForEach-Object/% /Get-Member/sed/awk — F9)
   |   • Stamps MatchedPattern='stdin-consumer-gate' + Resolve-AsArbiter sink='NO' lockout
   +-- Step 0c: General Expand-CommandWrapper (sudo/doas/env/nohup/timeout/nice/wsl/busybox/xargs — F6),
   |   POSIX shell script/<(...) rule (F6), & awk/sed exec/write program gate (V4-M4)
   +-- Step 7/1: CLI_Tools + Domain rules (pre-subcommand git -c regex_outside F5/V4-M2, grep -O)
   +-- Step 2.5: Standalone-token '{' brace rule (F7), unified denied_env_vars_regex + 'set' rule (F10)
```

## 4. Pillar 1 — commands.CLI_Tools Consolidation

### 4.1 Target commands Topology & Exact Migration Map

config.json and config.local.json reorganize "commands" into **five** sections (PowerShell, DOS_CMD, Linux, CLI_Tools, AWS_CLI):

| Tool / Group | Source Today | Destination in CLI_Tools | Migration Type |
| --- | --- | --- | --- |
| curl, python, git | Linux.parameter_commands | CLI_Tools.parameter_commands | Moved (git gains hardened gap-fills, Spec §2.3) |
| jcmd, ruby, chef, knife | Linux.parameter_commands (config.local.json only) | CLI_Tools.parameter_commands (config.local.json) | Moved (local config preserved) |
| tar | test/config/tar-parameter-commands fixture | CLI_Tools.parameter_commands (optional/fixture) | Supported in CLI_Tools |
| docker, docker compose, docker-compose, docker buildx | commands.Docker (read_only, modifying) | CLI_Tools.{read_only, modifying} | Folded (Docker domain key retired in root configs) |
| kubectl, helm | commands.Kubernetes (read_only, strictness_gated, modifying) | CLI_Tools.{read_only, strictness_gated, modifying} | Folded (Kubernetes domain key retired in root configs) |
| terraform | commands.Terraform (read_only, strictness_gated, modifying) | CLI_Tools.{read_only, strictness_gated, modifying} | Folded (Terraform domain key retired in root configs) |
| gh, javap, gradlew, adb | commands.Linux tier arrays | CLI_Tools tier arrays | Moved out of Linux |
| ssh-keyscan | Unregistered (3 rows in Dec logs) | CLI_Tools.read_only | New gap-fill |

Notes on semantics (M5, Review-v2 §3):

- **Windows PowerShell 5.1 alias caveat:** In PS 5.1 (unlike pwsh 7, CMD, and Bash), bare `curl` and `wget` are built-in aliases for `Invoke-WebRequest`; `CLI_Tools.parameter_commands.curl` models POSIX `curl`/`curl.exe` flags rather than PS 5.1 `Invoke-WebRequest -OutFile` (production `Hook.ps1` runs on pwsh 7 where `curl` is not aliased).
- **Strictness granularity:** Folding Docker, Kubernetes, and Terraform into CLI_Tools means their tier-array entries share `CLI_Tools.modifying_strictness` ("normal", identical to all three sections today). Individual `parameter_commands` entries continue to support per-entry `modifying_strictness`.

### 4.2 Config-Driven Discovery & Legacy Fixture Compatibility (M1, M5, M6)

1. **Canonical Domain Return Strings (M1):** `Get-CommandDomain` continues to return `'linux'` for general CLI executables (and `'docker'`, `'kubernetes'`, `'terraform'`, `'aws_cli'`, `'powershell'`, `'dos'`, `'dos_cmd'` for existing prefixes/markers). No new `'cli_tools'` domain string is emitted by `Get-CommandDomain`, keeping `Split-Commands`, `Test-ParenContentIsCommand`, and every existing caller 100% compatible.
2. **How Parser.ps1 Learns CLI Heads Without a $Config Parameter (M1, M5):** `Load-Config` compiles `$script:ConfiguredCliHeads` (`HashSet[string]`, `OrdinalIgnoreCase`) from `known_command_prefixes` + `CLI_Tools.parameter_commands` keys/aliases + literal first tokens of `CLI_Tools` tier patterns (falling back to a built-in bootstrap set only when `Get-CommandDomain` is called in unit tests without `Load-Config`). Adding a new CLI tool in config automatically protects it in Step 2 with **zero code edits**.
3. **Exact Precedence Across CLI_Tools and Linux (M5):** In `Resolve-Command`, tier-level safety precedence holds across both sections:
   - Step 7: `CLI_Tools.parameter_commands` -> `Linux.parameter_commands` -> `PowerShell.parameter_commands` alias fallback.
   - Step 1: `CLI_Tools.read_only` + `Linux.read_only` -> `CLI_Tools.strictness_gated` + `Linux.strictness_gated` -> `CLI_Tools.modifying` + `Linux.modifying` (tier-first, CLI_Tools before Linux within each tier).
   - Step 3 (Unregistered-Wording): preserves `$Matches[1]` subcommand `'$Matches[2]' not registered (fail-closed)` for docker, docker-compose, kubectl, k, helm, and terraform (R33).
4. **Real Test-Fixture Shapes (M6):** Across `test/config/**` there are 81 `config*.json` files (15 named `config.json`, 35 with lowercase `powershell`/`linux` keys, 2 with legacy Git, 4 PowerShell-only configs with no `Linux` key, 21 with `Linux.parameter_commands`, 11 with Docker/Kubernetes/Terraform). `ConfigLoader` and `Resolver` look up all domain keys **case-insensitively**, and when a fixture has neither `Linux` nor `CLI_Tools` (the 4 PS-only fixtures), `'linux'`-routed commands continue to return `unknown domain: linux` unchanged.

## 5. Pillar 2 — Guarded AST-Structural PowerShell Routing & Stdin-Consumer Gate

### 5.1 Get-CommandDomain + Test-PowerShellAstStructure (M2, B11, D7, D8)

`Get-CommandDomain` memoizes results per tool call (`$script:DomainCache`, cleared in `Reset-ScriptDrilldownState`) and runs:

1. **Step 0 — Memory-Scope Variable Assignment Strip (B4, V2-M3):** Anchored `^\s*\[[\w.]+\]\s*(\$(?:(?:global|script|local|private|variable):)?\w+)\s*=\s*` and `^\s*(\$(?:(?:global|script|local|private|variable):)?\w+)\s*=\s*`, plus `$env:<NAME> =` **only** when `<NAME>` does **not** match denied_env_vars_regex. Provider-drive assignments (`$alias:ls = ...`, `$function:x = ...`, `${C:\x} = ...`) and dangerous env writes (`$env:PATH = ...`, `$env:GIT_PAGER = ...`, `$env:PYTHONPATH = ...`) are **never** stripped!

2. **Step 1 — Leading PowerShell Cmdlet or PS-Only Alias (Test-IsPowerShellCmdletName, B11, M2, V2-M5):**
   - Extract leading command token stopping at whitespace or `(`, `{`, `"`, `'`, `;`, `|` so `Write-Host("x")` (R34) still matches `Write-Host`, and match known PS-only cmdlet aliases (`iex`, `icm`, `sal`, `nal`, `ipmo`, `saps`, `spps`, `sasv`, `spsv`, `rv`, `sv`, `nv`, `clv`, `irm`, `iwr`, `etsn`, `nsn`) so `Get-Date; iex $code` (V2-R22) routes `iex` to `'powershell'`!
   - Uses a frozen static `$script:StandardPsVerbs` list (104 entries = 100 official PS 5.1 ∪ PS 7.4 verbs + 4 pseudo-verbs `ForEach`, `Sort`, `Tee`, `Where`, guaranteeing 5.1/7.4 parity) OR case-sensitive PascalCase `^[A-Z][a-z0-9]+-[A-Z][A-Za-z0-9]*$`.
   - Rejects paths/extensions; lowercase Linux tools like `ssh-keyscan`, `docker-compose`, `memo-companion` stay `'linux'`, while rare PS-verb-prefixed Linux tools (`update-alternatives`, `select-editor`) route `'powershell'` -> `unregistered_verb`/modifying (ask, fail-closed).

3. **Step 2 — Dual-View Single-Command CLI & DOS Sovereignty (V3-B1, V4-M1, F1):**
   - Calls `Get-CommandViews $trimmed`: applies **only** when `$trimmed` does NOT start with `@'`/`@"` AND both the Bash view (`Split-BashTopLevel` == 1 segment, respecting `\'`, `$'...'`, and **non-leading lone `&`** — never splitting a command-initial PS `&`/`.` call/dot operator, V4-M1!) and the PowerShell view (either parse error, OR 1 single-element non-background `PipelineAst` with zero smart-quote/backtick divergence) agree there is **exactly 1 command**!
   - Checks `$script:KnownBinaryPrefixes` -> `$script:DosMarkerRegex` -> `$script:ConfiguredCliHeads` (`'linux'`).
   - On the non-PowerShell decomposition path, `Split-Commands` splits at the union of smart-quote-aware `Split-NotInQuotes` and `Split-BashTopLevel` (including non-leading lone `&`), `Split-SubshellCommands` extracts `$(...)`, `<(...)`, `>(...)`, and paired bash `` `...` `` backtick spans (V4-B2, Review-v4 §3), and `Invoke-ClassifyEngine` unions any extra `CommandAst`s when `PsOk` (F1).

4. **Step 3 — Fast PowerShell Markers (D8):** Existing `$_`, `$PSItem`, `| ForEach-Object`, `| Where-Object`, `@(` check. Note (D8): when a known binary is piped into a PS cmdlet (`aws ... | ForEach-Object { ... }`), the compound string routes `'powershell'` so the AST splits the pipeline, while leaf `aws ...` still resolves `'aws_cli'` via Step 2!

5. **Step 4 — Guarded AST Structural Probe (Test-PowerShellAstStructure, M2):**
   - Pre-filter: Covers every positive-proof construct: `@{`, `@'`, `@(`, `::`, `[`, `$`, `(`, `.`, or `\b(if|foreach|for|while|do|try|switch|throw|trap|function|return|exit)\b`.
   - Parse: `Language.Parser::ParseInput` must report `$errors.Count -eq 0`.
   - Positive AST Structural Proof: True iff `$ast` contains at least one of:
     - `IfStatementAst`, `ForEachStatementAst`, `ForStatementAst`, `WhileStatementAst`, `DoWhileStatementAst`, `DoUntilStatementAst`, `TryStatementAst`, `SwitchStatementAst`, `TrapStatementAst`, `ThrowStatementAst`, `FunctionDefinitionAst` (note: bash `function foo { echo hi; }` parses as `FunctionDefinitionAst` -> routes `'powershell'` -> safe body allows or unknown body asks, fail-closed)
     - `StringConstantExpressionAst` with `SingleQuotedHereString` or `DoubleQuotedHereString`
     - `HashtableAst`, `ConvertExpressionAst`, static `MemberExpressionAst`, any `InvokeMemberExpressionAst` (static `[T]::M()` OR instance `$service.Stop()` / `(Get-Item x).Delete()` — M2), or `AssignmentStatementAst` (`$x = ...` — M2)
     - Any `CommandAst` whose `CommandElements[0]` satisfies `Test-IsPowerShellCmdletName`.

6. **Step 5 — Fallback:** `$script:KnownBinaryPrefixes` -> `$script:DosMarkerRegex` -> `'linux'`.

### 5.2 Step 0a Stdin-Consumer Gate, Invoke-ClassifyEngine Body Inspection, Wrapper/Bundle Unwrapping, & awk/sed Program Gate (F2, F3, F6, F9, V4-B1, V4-B2, V4-M3, V4-M4)

1. **Gate Position, All Stdin Sources, & $Ctx Forwarding (V3-B3, V4-B2, F2):**
   - All stdin/remote/depth metadata travels in one `$Ctx` object (`New-ResolveContext`), including `HasStdinSource` covering **all four** ways a command receives stdin: pipeline (`idx >= 1`), `<<DELIM` heredoc, `<<< WORD` here-string, and `< file` / `<& n` input redirection (V4-B2, V4-R2, V4-R2b).
   - The Stdin-Consumer Gate runs at Step 0a of `Resolve-Command` whenever `$Ctx.HasStdinSource` is true (before Step 0b `$var=` strip, Step 0c wrapper unwrap, and Step 0f `trusted_programs`!), with an automated source-scan test verifying every recursive `Resolve-Command` call forwards `-Ctx`.

   - `Classifier.ps1` STEP 4 is factored into `Invoke-ClassifyEngine` (zero-diff refactor first!), which runs full domain routing, subshell `$(...)` + `<(...)`/`>(...)` + paired backtick `` `...` `` extraction, redirection checks, nested-wrapper unwrapping, and AST checks **without** resetting per-call state (`PyAstChecksUsed`, `CwdChangedInCall`, `DomainCache`, `DrilldownVisited` are shared; `Depth > 3` -> ask; `-AllowArbitration:$false` on bodies).
   - `Expand-CommandWrapper` (F6) peels sudo/doas, env (checking `NAME=VAL` against `denied_env_vars_regex` and unwrapping `-S`), nohup, timeout, nice/ionice, stdbuf, time, command (`-v`/`-V` = `read_only` lookup), exec, setsid, wsl, busybox, and xargs (`ArgsFromStdin = $true` disables `editable_delete` path carve-outs!) for **every** command in `Resolve-Command`, and `Normalize-StdinSink` reuses it!
   - Bundled `-lc`/`-ec` Shell Wrappers & PS-Path Outer Suppression (V4-M3): `Find-NestedCommands` and `Get-AstWrapperInnerCommands` recognize any short-flag bundle containing `c` (`-lc`, `-ec`, `-xc`, `-ic`, `-euc`, plus `--login -c`) on bash/sh/zsh/dash/ksh/mksh when the command string is literal, setting `IsTerminal = $true` on the AST path so `Get-ChildItem; bash -c 'ls -la'` suppresses the outer wrapper identically to the Linux path (V4-R5, V4-R5b) while dynamic `bash -c $cmd` stays fail-closed ask! Any POSIX shell with a script positional (`bash ./evil.sh` or `bash <(echo ...)` without `-c`/bundle-`c`) asks (F6, V4-R2).
   - `awk` & `sed` Program Inspection (V4-M4): Even though awk and sed treat stdin as data (DATA_STDIN_CONSUMERS), `Test-AwkSedSafety` inspects their flags and program arguments, asking on `-f <progfile>`, `awk system(...)` / `close(...)` / `| getline` / `|&` / `print ... >` / `print ... |` and `sed -i` (including bundled `-ni`)/ `e` / `w` / `W` commands or `s///e` / `s///w` flags (V4-R6, V4-R6b)!
   - Exact pwsh Flag Table + `-NoExit` Override & Expanded DATA_STDIN_CONSUMERS (F9, V4-B1): `pwsh`/`powershell` disables stdin gating only when `-NoExit` (`-noexit`/`-noe`/`-noex`/`-noexi`) is ABSENT (V4-B1, V4-R1 — with `-NoExit`, pwsh runs `-Command` and then executes redirected stdin; `cmd /k` likewise keeps the gate ON!) and an exact code-source/info token (`-Command`/`-c`, `-File`/`-f` with arg `!= '-'`, `-EncodedCommand`/`-e`/`-ec`/`-enc`, `-CommandWithArgs`/`-cwa`, `-Version`/`-v`, `-Help`/`-h`/`-?`) is present (`pwsh -ep Bypass` stays gated, V3-R12!). `$script:PsAliasCanonical` + DATA_STDIN_CONSUMERS include `ForEach-Object`/`%`/`foreach`, `Where-Object`/`?`/`where`, `Get-Member`/`gm`, `Get-Unique`, and non-`-f` `sed`/`awk`/`gawk` (V3-M3).
   - Arbitration Lockout (V2-B1): Every gate ask stamps `MatchedPattern = 'stdin-consumer-gate'`, AND `Resolve-AsArbiter` returns `'NO'` for any pipeline-sink (`idx >= 1`) or `<<`/`<<<`/`<`-bearing `CommandAst` not in DATA_STDIN_CONSUMERS.

3. **Strict Same-Block Literal Binding (M4):** `$strVars` / `$pathVars` only bind unqualified variables from top-level unconditional `AssignmentStatementAst`s in `$Ast.EndBlock.Statements` whose `StartOffset` precedes the consuming pipeline, and disqualify any variable mentioned anywhere in `$Ast` in a second assignment, `foreach` iterator, `[ref]$v`, `-OutVariable`/`-ov`/`-PipelineVariable`/`-pv`/`-ErrorVariable`/`-ev`/`-WarningVariable`/`-wv`/`-InformationVariable`/`-iv`, or `Set-`/`New-`/`Clear-`/`Remove-Variable`.

## 6. Pillar 3 — Hardened PowerShell Test-SafeAst & Linux Step 2.5 Fixes

### 6.1 Test-SafeAst Hardening (B3, B4, B11, V2-B3, V2-M2, V3-B4, F4)

1. **Walk Dynamic Target & Arguments + ForEach-Object -MemberName Static Binder (B3, V2-M2, V3-B4, F4):**
   - On `CommandAst` in `$AllowedCommands`: verify `$Ast.Redirections.Count -eq 0`, walk `CommandElements[0]` when non-string, and walk all `CommandElements[1..]`.
   - ForEach-Object / % / foreach Member Gate (F4): Bind with `[System.Management.Automation.Language.StaticParameterBinder]::BindCommand($Ast, $true)`; if `MemberName` is bound, require a literal `StringConstantExpressionAst` — checked against `dotnet_method_allowlist` only when `ArgumentList` is bound (plus `Test-SafeAst` on `ArgumentList`), or `dotnet_method_allowlist` ∪ `safe_expressions.member_name_allowlist` when `ArgumentList` is unbound (Review-v4 §3) — blocking `ForEach-Object Delete` and `ForEach-Object -MemberName Stop` (V3-R4) while allowing `% Name` (V3-R19)!
   - Add `'CommandParameterAst'`, `'UsingExpressionAst'` (V2-R17), `ScriptBlockAst` walking `ParamBlock`/`DynamicParamBlock`/`BeginBlock`/`ProcessBlock`/`EndBlock`/`CleanBlock` (V2-R18), and `FunctionDefinitionAst` walking `.Parameters` + `.Body`.

2. **Provider-Drive & Unified Execution/Config-Redirection Env Guard (B4, V2-M3, V3-B5, V3-M5, F10):**
   - Require `-not $vp.IsDriveQualified`, except `$vp.DriveName -ieq 'env'` when the var name does **not** match `denied_env_vars_regex` (which blocks execution vars, `GIT_CONFIG_*`, and config-redirection vars HOME/USERPROFILE/KUBECONFIG/AWS_CONFIG_FILE/etc). Add `^Invoke-Expression\b`, `^iex\b`, and `Set-Alias`/`New-Alias` (`sal`/`nal`) to PowerShell.modifying.

3. **Control-Flow Exits & PS7 AST Nodes (B11):**
   - Add `'ThrowStatementAst'`, `'ExitStatementAst'`, `'ReturnStatementAst'`, `'BreakStatementAst'`, `'ContinueStatementAst'`, plus string-matched PS7 `'PipelineChainAst'` (R17) and `'TernaryExpressionAst'` (R18).

4. **Fix `Get-ParenGroupContents` Double-Wrapping (V2-B3):**
   - Drop the leading `,` on `return ,$groups` in `Get-ParenGroupContents` (V2-R9).

### 6.2 Resolver.ps1 Linux Step 2.5 Security Fixes (F7, F10)

- **2.5c & 2.5e Standalone-Token Brace Rule (V3-M1, F7):** Blank quoted spans first and match standalone `{` via `(?<=^|[\s;}])\{(?=\s|$)` (never matching `${VAR:-a b}` or `{1..10}` — V3-R10). Header-only trailing `{` (`inspect_logs() {` — V3-R9) allows (`Tier = 'read_only'`); `{` with interior/trailing content classifies that body through `Invoke-ClassifyEngine -ForceDomain 'linux'` (R16, V2-R23).
- **2.5d (`export`/`declare`/`set`) & 2.5g (`VAR=value`) (F10):** Check every assigned var against `denied_env_vars_regex`; handle `set` on the Linux path (`^set$`/`^set VAR$` query and `set /a` -> allow; `set /p` -> ask; `set "VAR=val"` -> `denied_env_vars_regex` check).
- **2.5h:** Exclude `iex` / `Invoke-Expression` / `sal` / `nal` / shell sinks; stamp `Tier = 'read_only'` on deterministic 2.5a/c/d/f/g/h allows (leaving 2.5i untiered).

## 7. Pillar 4 — Hardened Inline Python AST Certification (src\py_ast_check.py)

### 7.1 Path-Insensitive / Branch-Exhaustive Tree Walk (D10)

`ast.parse(source)` builds the full syntax tree without executing code. `SafeAstValidator` walks **every branch unconditionally** (`If`, `For`, `While`, `Try`, `With`, `FunctionDef` body/defaults/annotations, comprehensions, `f"{...}"`). Any node type not explicitly listed is rejected fail-closed.

### 7.2 Hardened Defenses Against Callable-Value, Bound-Method, Module-Data, Re-Export, & type() Bypasses (B5–B7, V2-B4, V2-M6, V3-M6, F11)

1. **Complete Reference Gate & Module-Data Prefix Rule (B5, V2-B4a, V2-M6, V3-M6, F11):**
   - `open`, `type`, `exec`, `eval`, `compile`, `__import__`, `getattr`, `setattr`, `delattr`, `globals`, `locals`, `vars`, `input`, `breakpoint`, `exit`, `quit` are **blocked as values**.
   - Imported symbols in value position are allowed **only** when they resolve unambiguously to **SAFE_CLASS_CONSTRUCTORS** (`Path`, `PurePath`, `Decimal`, `UUID`, etc).
   - **Module-data longest-prefix rule (F11):** `DATA_ATTR_ALLOWLIST` includes `sys.stdin` (read-only), `sys.platform`, `sys.version`, `sys.version_info`, `os.sep`, `sys.stdout`, etc. Once a module-rooted chain matches a `DATA_ATTR_ALLOWLIST` prefix, any further `.attr` or `.method(...)` on it (`sys.platform.startswith('win')`, `sys.version.split()[0]`, `sys.version_info.major`, `os.sep.join(parts)`, `json.load(sys.stdin)` — V3-R13) is judged as an instance attribute/method!
   - **Instance/arbitrary-receiver `Attribute(ctx=Load)` values (V2-B4a):** Allowed **only** if `attr` is in `SAFE_DATA_ATTR_NAMES` or `PURE_BOUND_STR_METHODS`, blocking `map(Path('x').write_text, ...)` and `sorted([True], key=Path('x').unlink)` (V2-R10, V2-R11)!
2. **Zero `M.*` Wildcards (B6):** Exact 1-level members; unit-tested to contain zero `types.ModuleType` objects.
3. **`type()` Restriction, `.copy()`, & Flow-Insensitive Taint (B7, V2-B4b):** `type(x)` allowed solely inside `type(e).__name__` (V2-R12); 0-arg `.copy()`; 2–3 arg `.replace()`; verbatim `SAFE_INSTANCE_METHODS` in Spec §3.5.

## 8. Coding-Agent Brief: TDD Test-Case Requirements & Edge-Case Guide

> **Audience:** The coding agent implementing Slices 0–4 (not the review agent). Follow every rule in this section when writing `test\config\ast-cli-python\Run-Tests.ps1`, `test-cases.xml`, and `test_py_ast_check.py`.

### 8.1 Mandatory TDD & Fixture Rules

1. **Strict Config & CWD Isolation (CLAUDE.md Law):**
   - NEVER load or reference the repo-root `config.json` or `config.local.json` in any test runner or unit test.
   - Create self-contained fixture config files (`config.json`, `config.legacy-lowercase.json`, `config.ps-only.json`, `config.trusted-py.json`, `config.bad-*.json`) inside `test\config\ast-cli-python\`.
   - Always pass an explicit, controlled `-Cwd` directory to `TestRunner` / `$config._cwd` (using a clean temp dir for normal Python tests and a separate temp dir populated with dummy shadow files like `enum.py` for CWD-shadowing tests) so developer workspace files never affect results.
   - Keep all `.ps1` test files pure 7-bit ASCII (`powershell.exe` 5.1 misparses UTF-8 em-dashes and smart quotes). For Unicode smart-quote (`U+2018`, `U+201E`) and en/em-dash (`U+2013`, `U+2015`) test cases (V3-B1), either construct strings programmatically in `.ps1` via `[char]0x2019` / `[char]0x2014` or place them inside UTF-8 `test-cases.xml` (`TestRunner.ps1` reads XML as UTF-8).
   - **PowerShell here-string syntax reminder (V3-M4):** A PowerShell here-string **must** have a newline immediately after `@'` and immediately before column-0 `'@` (single-line `@' import json'@` is a PowerShell syntax error). Always write multi-line `@' \n ... body ... \n '@ | python -` in fixtures.

2. **Slice 0.5 Harness Support + True RED -> GREEN Discipline (V3-M4, F12):**
   - First implement Slice 0.5 in `src\TestRunner.ps1`: add `reason-not-contains`, `subresult-count` (excluding `redirection-target`), `subresult-no-tier` (`;`-separated, `(empty)` means `''` / `unlabeled`), `subresult-matched-pattern`, and `runtime="pwsh7|ps51"`, verified by a meta-test XML containing deliberately failing cases to prove the runner catches violations!
   - Then implement **one slice at a time** (Slice 0 -> 0.5 -> 1a -> 1b -> 1c -> 2 -> 3 -> 4). Verify RED before writing `src\` code.
   - **Do NOT assert `Decision` alone!** Many negative cases (`& 'C:\Users\Public\python.exe' -c ...`, `map(Path('x').write_text, ...)`, `python -c 'print('' ... '')'`) already return `ask` today via generic fallbacks.
   - Every test case MUST assert the mechanism-specific outputs (`reason-contains`, `subresult-tier`, `subresult-matched-pattern`, `reason-not-contains="arbitration"`, `subresult-count="1"`, `subresult-no-tier="(empty);unclassified"`, plus automated source scan verifying every recursive `Resolve-Command` call forwards `-Ctx`).

3. **Dual-Runtime & Offline Determinism:**
   - `test\config\ast-cli-python\Run-Tests.ps1` MUST run its classification cases under **both** powershell.exe (Windows PowerShell 5.1) and pwsh (PowerShell 7), handling documented syntax differences explicitly (R18 ternary `?:` expects `allow` on pwsh 7 and `ask` on WinPS 5.1).
   - Never make network or live LLM calls in tests. Use `python -I -m unittest` for `test_py_ast_check.py`, `$script:PyAstCheckOverride` to deterministically test timeout / oversize / cap / malformed-JSON / missing-Python paths, and `PRETOOLHOOK_LLMREVIEW_MOCK` if testing `check_blindspot` / LLM tier interactions.

### 8.2 Edge-Case Checklist for the Coding Agent (By Subsystem)

Ensure your TDD test cases explicitly cover every boundary condition below.

#### A. Get-CommandDomain & Decomposition Boundaries

- **Cmdlets without whitespace before delimiters:** `Write-Host("hi")`, `(Get-Date).Year`, `{Get-ChildItem}`, `Get-Date;Get-Location` -> must still recognize the leading cmdlet and route `'powershell'`.
- **Hyphenated tokens & file extensions:**
  - Lowercase non-PS binaries & filenames (`ssh-keyscan -p 2222 host`, `docker-compose.ps`, `memo-companion`, `restore-copilot-chat.ps1`, `Get-Data.exe`) -> must **not** match `Test-IsPowerShellCmdletName`.
  - Lowercase real PS cmdlets & pseudo-verbs (`convertfrom-json`, `format-table -autosize`, `foreach-object { $_.Name }`) -> must match via the 104-entry static verb set.
  - PascalCase unknown cmdlet (`Frobnicate-Widget -Name x`) -> must route `'powershell'` and return `Tier = 'unregistered_verb'`
  - PS-only aliases mid-chain (`Get-Date; iex $code`, `Get-Date; sal gd Remove-Item`) -> leaf routes `'powershell'` and hits the explicit `modifying` rule (`Invoke-Expression` / `Set-Alias`), not generic `unknown command`.
- **Quoted / argument lookalikes (CLI & DOS sovereignty):**
  - `git commit -m "if ($LASTEXITCODE -ne 0) { Remove-Item C:\x }"` -> single `git` command, stays `'linux'` (`CLI_Tools`), never parsed as `IfStatementAst`.

  - `curl -X POST -H "Content-Type: application/json" https://example.com` -> "Content-Type" never triggers cmdlet routing.
  - `aws sso-admin describe-permission-set --permission-set-arn $_` -> single `aws` command stays `'aws_cli'`; `aws ec2 describe-instances | ForEach-Object { $_ }` (piped!) routes outer block `'powershell'` and leaf `aws` `'aws_cli'`.
  - `git diff @{u}` (PS hash parse error -> `'linux'`) and `icacls C:\x /grant Users:(OI)(CI)F` (DOS sovereignty -> `'dos_cmd'`, `(OI)(CI)` not extracted as commands).

- **Cross-shell tokenizer divergences (V3-B1, F1):**
  - Unicode smart quotes (`[char]0x2018..0x201E`): `git log --grep='x'`; `Remove-Item C:\temp\x -Recurse ;`' (V3-R1) and `python -c 'print(1) #';Remove-Item C:\temp\x -Recurse;'` (V3-R2) -> must ask naming `Remove-Item` (and never inline AST certified); also test Unicode dashes U+2013..U+2015 on flags (`pwsh -ep Bypass`).
  - Escape & background-& divergences: `git log --grep=a'b; Remove-Item C:\temp\x -Recurse` (V3-R15), `git log --grep=a'b; rm -rf /etc/nginx` (V3-R16), `git status & rm -rf /etc/nginx` (V3-R17) -> all ask!
  - Non-interference (V3-R18, V4-R3 leading `&`/`.`): `& 'C:\git\cc\pre-tool-use-hook\src\Run-AllTests.ps1' -Filter x` (stays trusted_program, subresult-count="1"), `& 'C:\tools\x.exe' --version` (unchanged ask), `. .\script.ps1` (drilldown unchanged), `cmd 2>&1`, `ls &> out.txt`, `echo a && echo b`, `find . -name '*.log' -exec grep -l x {} \;`, `awk '{print $1}' f`, `git log --format='%H'` -> unchanged!

- **Multiple parenthesized command groups (Get-ParenGroupContents):**
  - `aws ec2 describe-instances --filters (aws sts get-caller-identity) --x (aws iam delete-user --user-name bob)` -> must enumerate **both** groups separately and ask naming `delete-user` (test 1 group, 2 groups, and nested `((...))` groups).

#### B. PowerShell Test-SafeAst, ForEach-Object -MemberName, Blocks, & Provider / Env Writes

- **ForEach-Object / % / foreach member invocation (V3-B4, F4):**
  - `Get-ChildItem *.tmp | ForEach-Object Delete`, `Get-Service Spooler | ForEach-Object -MemberName Stop`, `Get-Process notepad | % Kill`, `ForEach-Object -MemberName $dyn` -> all ask (`instance member via ForEach-Object -MemberName not on allowlist`) (V3-R4).
  - `Get-ChildItem | % Name`, `Get-ChildItem | ForEach-Object ToString`, `Get-ChildItem | ForEach-Object { $_.Name }` -> allow (V3-R19).

- **Unsafe expressions hidden inside allowed cmdlet calls:**
  - Paren arg: `Write-Output ($svc.Stop())`, `Get-Date -Format ([IO.File]::Delete("C:\x"))` -> ask.
  - Subexpression inside double-quoted string: `Write-Host "status: $($svc.Stop())"` -> ask, vs `Write-Host "len: $($arr.Count)"` -> allow.
  - ScriptBlock `param()` defaults, `Begin`/`Process`/`End`/`Clean` blocks, and `Select-Object` calculated properties: `& { param($x = $svc.Stop()) }`, `function f($x = $svc.Stop()) {}`, `Select-Object @{n='x'; e={$_.Delete()}}` -> ask; `Select-Object @{n='KB'; e={[math]::Round($_.Length/1KB, 1)}}` -> allow.
  - Dynamic `CommandElements[0]`: `& ([scriptblock]::Create('Remove-Item C:\x'))` -> ask.
  - Remote `$using:` scope: `Invoke-Command -ComputerName srv1 -ScriptBlock { Get-Item $using:p }` -> allow.

- **Provider drives, unary ++/--, & type casts:**
  - `${alias:Get-Date} = 'Remove-Item'; Get-Date`, `$alias:ls = 'Remove-Item'; ls C:\x`, `${function:f} = {}`, `${C:\temp\pwn.txt} = 'data'`, `${C:\temp\n.txt}++`, `--${C:\temp\n.txt}`, `$HKLM:Software = 1` -> all ask (provider write via variable syntax).
  - Memory scopes (`$x = 1`, `$global:x = 1`, `$script:x = 1`, `$local:x = 1`, `$private:x = 1`, `$variable:x = 1`, `[xml]$doc = Get-Content a.xml`) -> allow; generic cast `[List[string]]$x = git status` -> stays ask (regression pin).

- **Unified denied_env_vars_regex & set across all shells (V3-B5, V3-M5, V3-M8, F10):**
  - Execution & git-config & config-redirection vars (PATH, PATHEXT, PSModulePath, PYTHONPATH, PYTHONUSERBASE, PYTHONWARNINGS, LD_PRELOAD, NODE_OPTIONS, GIT_PAGER, GIT_CONFIG_COUNT, GIT_CONFIG_KEY_0, GIT_CONFIG_VALUE_0, GIT_CONFIG_PARAMETERS, HOME, USERPROFILE, APPDATA, KUBECONFIG, AWS_CONFIG_FILE, DOCKER_CONFIG, TF_CLI_CONFIG_FILE, NPM_CONFIG_SCRIPT_SHELL, CURL_HOME, WGETRC): test in PS `$env:`, Bash prefix (`GIT_CONFIG_COUNT=1 ... git log -1`), Bash `export`, `env` wrapper (`env LD_PRELOAD=/tmp/x.so ls`), and CMD `set "PATH=C:\evil"` -> all ask (`MatchedPattern = 'denied-env-var'`, V3-R5).
- Benign (`$env:PYTHONDONTWRITEBYTECODE = '1'`, `git status`, `LC_ALL=C sort a.txt`, `set FOO=bar`, `set /a x=1+1`, `set PATH` query without `=`) -> allow; `set /p X=` -> ask (hangs interactively).

- **PS 7 vs. WinPS 5.1 AST nodes & Linux 2.5 brace rules (V3-M1, F7):**
  - `git fetch && git status | Select-Object -First 5` and `Get-Item C:\x || Write-Output 'missing'` -> allow on both runtimes.
  - Multi-line header-only `{ ((inspect_logs() { at test-cases.xml:1295)` and bash brace/param expansions (`for i in {1..10}; do echo $i; done`, `echo "${VAR:-a b}"`) -> allow (V3-R9, V3-R10)!
  - Single-line or trailing-content (`{ (cleanup() { rm -rf /etc/nginx; })`, forced parse-error `function f { Remove-Item C:\Windows\x -Recurse ; })` -> ask (R16, V2-R23).

#### C. Step 0a Stdin-Consumer Gate, Invoke-ClassifyEngine Bodies, Wrappers/-lc, & awk/sed (F2, F3, F6, F9, V4-B1, V4-B2, V4-M3, V4-M4)

- **General wrapper unwrapping, -lc bundles, script files, & awk/sed (V3-B6, V4-M3, V4-M4, F6):**
  - `env rm -rf /etc/nginx`, `env -S 'rm -rf /etc/nginx'`, `nohup rm -rf /etc/nginx`, `timeout 5 rm -rf /etc/nginx`, `xargs rm -rf < list.txt`, `cat list.txt | xargs rm -f C:\temp\decoy.txt` (`ArgsFromStdin` blocks `editable_delete`!), `bash ./evil.sh`, `sh ./evil.sh`, `bash -lc 'rm -rf /etc/nginx'`, `sh -ec 'rm -rf /etc/nginx'` (V4-R5b) -> all ask (V3-R7)!
  - PS-path & bundled -lc non-interference (V4-R5): `Get-ChildItem; bash -c 'ls -la'`, `Get-ChildItem; sh -c 'ls -la'`, `bash -lc 'ls -la'`, bare `env`, `printenv PATH`, `command -v git`, `timeout 5 git status`, `xargs -n1 echo < list.txt` -> allow; dynamic `Get-ChildItem; bash -c $cmd` -> ask.
  - awk & sed program gate (V4-R6, V4-R6b): `awk 'BEGIN{system("rm -rf /etc/nginx")}'`, `awk 'BEGIN{"rm" | getline}'`, `awk 'BEGIN{print "x" > "/etc/passwd"}'`, `awk -f prog.awk data`, `sed -n '1e rm -rf /etc/nginx' notes.txt`, `sed 's/a/rm/e' f`, `sed -n 'w /etc/passwd' f`, `sed -ni 's/a/b/' f` -> all ask; `awk '{print $1}' f`, `awk '$3 > 100 {print ($1 > 0 ? $1 : 0)}' f`, `sed -n '1,5p' f`, `sed 's/error/warn/g' f`, `cat <<'EOF' | sed 's/a/b/'` -> allow!

- **Step 0a ordering, <, <<<, <(...) stdin sources, full-engine body inspection, & -NoExit (V3-B2, V3-B3, V3-M7, V4-B1, V4-B2):**
  - `sudo bash <<'EOF'\nrm -rf /etc/nginx\nEOF` -> ask with Reason containing `stdin` (proving Step 0a ran before Step 0c sudo strip — V3-R8)!
  - Bash `<`, `<<<`, and `<(...)` input forms (V4-R2, V4-R2b): `bash < evil.sh`, `bash <<< 'rm -rf /etc/nginx'`, `bash <(echo 'rm -rf /etc/nginx')`, `cmd < x.cmd`, `python3 < x.py` -> all ask; literal safe here-string `bash <<< 'ls -la'` -> allow with Reason showing bash stdin body was inspected (V4-R2b)!
  - Piped/heredoc bodies containing subshells, backticks, redirects, or nested wrappers (`@'\necho "$(rm -rf /etc/nginx)"\n'@ | bash`, `echo 'rm -rf /etc/nginx'`, `echo hi > /etc/passwd`, `bash -c "rm -rf /etc/nginx"`) -> Invoke-ClassifyEngine catches all four -> ask (V3-R3)!
  - Exact pwsh flags & -NoExit override (V3-R12, V4-R1): `'Remove-Item C:\x' | pwsh -ep Bypass`, `'Remove-Item C:\x' | pwsh -NoProfile -NonInteractive`, `'Remove-Item C:\x -Recurse' | pwsh -NoProfile -NoExit -Command 'Get-Date'`, `'Remove-Item C:\x -Recurse' | pwsh -noe -c 'Get-Date'`, and `'del /f /q C:\x' | cmd /k echo hi` -> all ask (stdin, !arbitration)!
  - Trusted interpreter receiving stdin (`'println("x")' | groovy.bat`) -> Step 0a runs before Step 0f-trust -> ask!
  - Remote sinks: `ssh prod-host <<'EOF'\nrm -rf /var/app\nEOF`, `ssh prod-host 'sudo bash -s' <<'EOF'\nrm -rf /var/app\nEOF`, `docker exec -i ctr sh <<'EOF'\nrm -rf /\nEOF`, `kubectl exec -i pod -- bash <<'EOF'\nrm -rf /\nEOF` -> all ask; same shapes with `ls -la; uname -a` -> allow (with `-IsRemote $true` so remote `rm C:\temp\x` is not allowed by local `editable_delete`!).

- **`cat <<'EOF'` forwarding boundaries:**
  - `cat <<'SCRIPT' | bash` with safe commands -> allow (`test-cases.xml:1277` pin).
  - `cat evil.sh <<'EOF' | bash` (`cat` has a file operand!) -> `StdinIsLiteral = $false` -> ask.
  - `cat <<'EOF' | sed 's/a/b/' | bash` (non-literal intermediate stage!) -> bash sees `StdinIsLiteral = $false` -> ask.
  - Unquoted heredoc `python3 - <<PY\nprint("$(rm -rf /tmp/x)")\nPY` -> `StdinIsLiteral = $false` (and `Split-SubshellCommands` extracts `$(...)`) -> ask.
  - Tab-indented `python3 - <<-'PY'` -> leading `\t+` stripped before `py_ast_check.py` -> parses without `IndentationError` -> allow.

- **Unknown heredoc consumer:** `my_custom_cli <<'EOF'\nrm -rf /etc/nginx\nEOF` (not in `DATA_STDIN_CONSUMERS`) -> body lines classified as shell statements -> ask.

- **Same-block $strVars / $pathVars disqualifiers (M4):**
  - Reassigned variable (`$s = 'print(1)'; $s = Get-Content evil.py; $s | python -`) -> ask.

  - Assigned after pipeline (`$s = 'print(1)'; $s | python -`) or inside conditional (`if ($x) { $s = 'print(1)'; $s | python - }`) -> ask.
  - Mutated via common parameter or cmdlet (`$s = 'print(1)'; Get-Content evil.py -OutVariable s; $s | python -`, `-ov $s`, `-pv $s`, `Set-Variable s ...`, `[ref]$s`, `foreach ($s in ...)`) -> ask.
  - Double-quoted / interpolated PowerShell string (`$s = "print('$x')"; $s | python -` or `@"..."@ | python -`) -> not SingleQuoted -> ask.

#### D. Inline Python (py_ast_check.py) & CWD / Quoting Edge Cases

- **Shell-invariant -c quoting (V2-B5):**
  - `python -c 'import sys; print(sys.version)'` (single-quoted, no `'`/`"`) and `python -c "import json; print(json.dumps({'a': 1}))"` (double-quoted, no `$` / `` ` `` / `\` / `!`) -> allow.
  - `python -c 'print(''__import__(chr(111)+chr(115)).system(chr(99))'')'` (`''` bash concatenation), `python -c 'print("__import__(''os'').system(''calc'')")'` (CRT stripping), `python -c "print(\"$HOME\")"` -> all ask with `Tier = 'unclassified'`.

- **Callable-as-value, bound-method, & indirect-call bypasses (B5, V2-B4):**
  - Uncalled builtins/functions: `list(map(exec, ['...']))`, `list(map(open, ['x', 'w']))`, `sorted(f, key=os.remove)`, `json.loads(s, object_hook=os.remove)`, `re.sub('.', shutil.rmtree, s)` -> ask; `sorted(paths, key=os.path.basename)`, `list(map(str.strip, lines))`, `isinstance(p, Path)`, `list(map(Path, ['a', 'b']))` -> allow.
  - Bound methods on instances/expressions: `list(map(Path('x').write_text, ['pwn']))`, `sorted([True], key=Path('x').unlink)`, `iter(p.unlink, 1)` (2-arg iter), `list(map(p.open, ['w']))` -> ask; 1-arg `iter([1, 2])`, `p.name`, `s.lower` -> allow.
  - Non-Name/Attribute Call.func & decorators: `(lambda: 1)()`, `funcs[0]()`, `functools.partial(os.remove, 'x')()`, `operator.methodcaller('unlink')(p)`, `operator.call(os.remove, 'x')`, `@any_decorator\ndef f(): pass` -> all ask.

- **Module re-exports, type() aliases, arity, & taint (B6, B7, V2-B4):**
  - `os.path.os.system('x')`, `platform.os.system('x')`, `sys.modules['os'].replace('a', 'b')`, `sys.modules['shutil'].copy('a', 'b')` -> ask + unittest reflection check that zero allowlisted entries resolve to types.ModuleType.
  - `type(e).__name__` -> allow; `t = type(p); t.replace(p, 'b')`, `type(p).replace(p, 'b')`, `type('Dyn', (), {})` -> ask.
  - `P = pathlib.Path; P.replace(p, 'b')` -> ask; `Path.home()`, `Path.cwd()` -> allow.
  - `.copy()`: `d.copy()` (0 args) -> allow; `p.copy('dst')` (1 arg) -> ask.
  - `.replace()`: `'abc'.replace('a', 'b')` and `'abc'.replace('a', 'b', 1)` -> allow; `Path('a').replace('b')` (1 arg) and `'abc'.replace(*args)` -> ask.
  - `open()` vs `Path.open()`: `open('a.txt')`, `open('a.txt', 'rb')`, `Path('a.txt').open('r', encoding='utf-8')` -> allow; `open('a.txt', 'w')`, `open('a.txt', 'r+')`, `open('a.txt', mode='w')`, `Path('a.txt').open('wb')`, `open('a.txt', opener=o)` -> ask.
  - Flow-insensitive container taint: `d = {}; d = os.environ; d['X'] = '1'` and `os.environ['X'] = '1'` -> ask; `d = {}; d['k'] = 1` and `a, *rest = [1, 2, 3]` -> allow.
  - Nested `f"{...}"` & dead-branch walk: `print(f"{shutil.rmtree('x')}")` and `if False:\n os.remove('x')` -> ask!
  - Module-data attribute chains (V3-M6, F11): `sys.platform.startswith('win')`, `sys.version.split()[0]`, `sys.version_info.major`, `os.sep.join(['a', 'b'])`, `Get-Content a.json | python -c "import sys, json; print(json.load(sys.stdin)['k'])"` -> allow (V3-R13).
  - Dunder sandbox escape: `().__class__.__bases__[0].__subclasses__()` -> ask.

- **CWD shadowing, Get-PythonInvocation flag boundary, cd, interpreter trust, & caps (F8, V3-M2):**
  - Transitive shadow: `enum.py`, `re.cp313-win_amd64.pyd`, or `json\__init__.py` in `_cwd` with multi-line `@'\nimport pathlib\n'@ | python -` (no `-I`/`-P`) -> ask; trailing `-I` after `-` (`@'\nimport json\n'@ | python - -I` — `-I` is a script `sys.argv` arg, NOT an interpreter flag!) -> shadow scan still runs -> ask (V3-R11)!; `python -BI -` -> allow; namespace dir `json\` without `__init__.*` in cwd -> allow.
  - Any `cd` / `Set-Location` / `Push-Location` in the call (including across nested `pwsh -Command -` bodies — V3-R14): `cd C:\untrusted; @'\nimport json\n'@ | python -` -> ask (`Tier = 'unclassified'`); with `python -I -` -> allow.
  - Target paths: `\\evil\share\python.exe`, `\\?\C:\py\python.exe`, `%LOCALAPPDATA%\Microsoft\WindowsApps\python.exe`, unlisted `C:\Users\Public\python.exe` -> ask; absolute user-owned path matching `^...$` in trusted_interpreters (never broad `^.*\\.venv\\...`) -> allow.

  - Operational bounds (via `$script:PyAstCheckOverride` + real calls): 5th check across top-level + nested pwsh body (`> max_checks_per_command`), `> 32768` bytes, subprocess timeout, `SyntaxError` -> ask (`Tier = 'unclassified'`).

#### E. CLI_Tools, Global-Scoped git -c Allowlist, & Legacy Fixture Compatibility

- **Case-sensitive, global-scoped, & multi-value git flags (V2-M1, V3-B5, V4-M2, F5):**
  - `git grep -o "foo"` -> allow vs `git grep -O vim "foo"`, `git grep -Osh "foo"`, `git grep -iOsh "foo"`, `git grep --open-files-in-pager=sh "foo"` -> ask.
  - Pre-subcommand -c allowlist vs post-subcommand -c non-interference (V4-R4, V4-R4b): `git -C C:\repo log -1`, `git -c color.ui=always log -1`, `git -c core.whitespace=cr-at-eol diff --check`, `git -c diff.suppressBlankEmpty=true show`, and post-subcommand `git show -c HEAD`, `git log -c --stat`, `git diff -c`, `git grep -c foo` (preserving `'foo'` in _positionals) -> all allow; `git -c core.pager=calc log -1`, `git -c core.pager=calc grep -c foo` (V4-R4b), `git -c include.path=C:\temp\evil.cfg log -1` (V3-R6), `git -c core.hooksPath=NUL commit -m x`, `git -c core.pager=calc -c color.ui=always log -1`, `git -c alias.x="! calc" x`, `git --config-env=diff.external=EVIL diff`, `git --config-env diff.external=EVIL diff` -> all ask!
  - `git config --get core.autocrlf`, `git config -l`, `git config get user.name`, `git config list` -> allow vs `git config user.name x`, `git config --global user.name x`, `git config set user.name x`, `git config --unset x`, `git symbolic-ref HEAD refs/heads/main`, `git hash-object -w a.txt` -> ask (`git hash-object --stdin` without `-w` -> allow).

- **Folded tool unregistered wording & tier precedence:**
  - `docker frobnicate`, `docker-compose frobnicate`, `kubectl frobnicate`, `helm frobnicate`, `k frobnicate`, `terraform -chdir=prod frobnicate` -> ask (`Tier = 'unregistered'`, exact `<tool> subcommand 'frobnicate' not registered`).
  - Precedence conflict fixture: verify `CLI_Tools.read_only` + `Linux.read_only` both outrank `strictness_gated`, which outranks `modifying` (Spec §3.4.1).
  - Lowercase domain keys (`"powershell"`, `"linux"`) and PowerShell-only fixture (no `Linux`, no `CLI_Tools` -> `git status` returns `unknown domain: linux`) pass unchanged.

## 9. Planned Delta to CURRENT-DESIGN.md (Apply on GREEN)

Once Slices 0–4 are green under **both** powershell.exe 5.1 and pwsh 7:

- §1 / §5.2: Document `Get-CommandViews` / `Split-BashTopLevel` (F1), `Invoke-ClassifyEngine` (F3), `Test-PowerShellAstStructure`, `Get-PowerShellUnsafeExpressions`, Step 0a Stdin-Consumer Gate (`$Ctx` F2 + `DATA_STDIN_CONSUMERS` F9 + arbitration lockout), `Expand-CommandWrapper` + `.sh` script rule (F6), bash backtick extraction, and `py_ast_check.py`.
- §2: Add `src/py_ast_check.py` and the Slice 0.5 `TestRunner.ps1` attributes (F12).
- §4: Update `config.json` schema to the 5-section `commands` layout (PowerShell, DOS_CMD, Linux, CLI_Tools, AWS_CLI), `safe_expressions.member_name_allowlist` (F4), `safe_expressions.denied_env_vars_regex` (F10), `safe_expressions.python` (`trusted_interpreters`, `require_isolated`, `timeout_ms: 1500`), and `parameter_commands` `"match": "regex" | "regex_outside"` + `"position": "global"` + `"case_sensitive_param"` (F5, V4-M2).
- §5.5: Update Test-SafeAst table (`CommandElements[0..]` walk, `ForEach-Object` StaticParameterBinder `MemberName` gate F4, `CommandParameterAst`, `UsingExpressionAst`, `ParamBlock`/`CleanBlock`, provider-drive + `denied_env_vars_regex` LHS/unary guard, Throw/Exit/Return/Break/Continue/FunctionDefinition, PS7 `PipelineChainAst`/`TernaryExpressionAst`).
- §11: Record retirement of top-level `Docker`/`Kubernetes`/`Terraform` config keys and `Linux.parameter_commands` in root configs (with legacy fixture fallback retained).
