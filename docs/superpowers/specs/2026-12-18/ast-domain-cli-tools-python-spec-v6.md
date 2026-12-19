# Specification: AST-Structural PowerShell Routing, CLI_Tools Consolidation, and Inline Python AST Certification (v6 — Final Approved, Post-Review v5)

Date: 2026-12-18 (v6: folds in required patches P1-P7, V5-B1..V5-B5, V5-M1..V5-M2, §6 minor items, and V5-R1..V5-R7b from 2026-12-18-ast-domain-cli-tools-python-review-v5.md, building on review v4, review v3, review v2, and review v1) **Status:** FINAL APPROVED (v6 — review v5 approved with P1-P7 folded in; implementation contract for red/green TDD) **Companion design doc:** 2026-12-18-ast-domain-cli-tools-python-design.md **Baseline:** Re-captured in Slice 0 on starting HEAD (6b85d4c +) under both powershell.exe 5.1 (src\Run-AllTests.ps1) and pwsh 7 (1,706/1,706 as of 2026-11-29).

## 1. Core Invariants (Must Hold Across All Changes)

- **INV-1 (Zero False-Allow on PowerShell Statements, Arguments, ForEach-Object -MemberName, Blocks, & Variable/Cmdlet Provider/Env Writes — B1, B3, B4, V2-M2, V3-B4, V5-B1, F4, F10, P1):** Any PowerShell command containing an unallowlisted .NET static/instance method call, `ForEach-Object`/`%`/`foreach` `-MemberName` mutator (`ForEach-Object Delete`), property setter, non-`env:` provider-drive write via either variable syntax (`${alias:...} = `, `${C:\...}++`) or content/item cmdlet (`Set-Content function:Get-Date ...`, `Add-Content alias:x y`, `sc 'Microsoft.PowerShell.Core\Function::Get-Date' 'x'` — P1), denied execution/config-redirection `env:` write (`$env:GIT_PAGER = ...` or `Set-Content env:GIT_PAGER ...`), or generic cast LHS — whether standalone, mixed alongside allowed cmdlets, inside `ScriptBlockAst` `ParamBlock`/`CleanBlock` or `FunctionDefinitionAst.Parameters`, or inside a `CommandAst`'s target/arguments — must return `Decision = 'ask'`.

- **INV-2 (Envelope Boundary, Step 0a All-Stdin & Inheritance Gate, Invoke-ClassifyEngine Bodies, Closed DATA_STDIN_CONSUMERS, & Arbitration Lockout — B2, V2-B1, V2-B2, V3-B2, V3-B3, V3-B6, V4-B1, V4-B2, V5-B2..V5-B5, V5-M1, F2, F3, F6, F9, P2-P6):**
  1. Python source code (shell-invariant `-c` literal without `-i` inspect mode or smart quotes, or literal stdin piped/heredoc/here-string to `python` / `python -` without `-i`) is never passed to `Get-PowerShellCommands` or `Split-Commands` as shell statements; PowerShell code is never passed to `py_ast_check.py`.
  2. All resolution context (`HasStdinSource`, `StdinText`, `StdinIsLiteral`, `IsPipelineSink`, `ResolvedExecutable`, `IsRemote`, `ArgsFromStdin`, `Depth`) travels in one `$Ctx` object forwarded through every recursion (F2). The Stdin-Consumer Gate runs at Step 0a whenever `$Ctx.HasStdinSource` is true — covering pipes (`idx >= 1`), `<<DELIM` heredocs, `<<< WORD` here-strings, `< file` / `<& n` input redirects (V4-B2), and outer stdin inherited by top-level inner commands of `-c`/`-Command`/`/c` wrappers (P3), keeping the gate ON whenever `pwsh`/`powershell` passes `-NoExit`/`--noexit`/`-noe` (P3) or `cmd` passes `/k`, and asking whenever an interpreter also carries a script operand (`'echo hi' | bash ./evil.sh`, `pwsh .\evil.ps1` — P2).
  3. Every literal body inspected by the gate or Linux 2.5 brace rules runs through `Invoke-ClassifyEngine` (F3 — full subshell `$(...)`, `<(...)`/`>(...)`, paired backtick `` `...` ``, redirection, wrapper, and AST engine, sharing per-call `PyAstChecksUsed`/`CwdChangedInCall`/`DrilldownVisited` with `Depth <= 3`, `-AllowArbitration:$false`, and `-IsRemote` propagated from `ssh`/`docker exec`/`kubectl exec` peeling P6).
  4. Piped/redirected inputs are treated as inert data only when the wrapper-peeled sink (`Expand-CommandWrapper`, F6/P4/P6) is in the closed `DATA_STDIN_CONSUMERS` allowlist (F9) (with `awk`/`sed` program arguments separately gated by `Test-AwkSedSafety` — P5) or resolves via an explicit configured `read_only` rule/cmdlet (`Tier -eq 'read-only'` and `Source -ne 'structural'`, - never Step 2.5 structural/bare-word allows, `strictness_gated`, `editable_path`,`trusted_programs`, or arbitration - P8!). Every gate ask stamps `MatchedPattern = 'stdin-consumer-gate'`, and `Resolve-AsArbiter` returns `'NO'` on any non-data command carrying a stdin source (`idx >= 1`, `<<`, `<<<`, `<` — V2-B1, V4-B2).

- **INV-3 (Dual-View Single-Command Sovereignty — M1, M2, V3-B1, V4-M1, F1):** Step 2 sovereignty applies only when **both** the Bash view (`Split-BashTopLevel` == 1 segment, honoring `\'`, `$'...'`, and **non-leading lone `&`** — never splitting a command-initial PS `&`/`.` call/dot operator, V4-M1) **and** the PowerShell AST view (`!PsOk`, OR 1 single-element non-background `PipelineAst` with zero smart-quote `U+2018..U+201E` or backtick divergence) agree there is exactly 1 command. When the views diverge, both readings are classified (two-view union rule).

- **INV-4 (Dual Python Binary Trust — Checker vs. Target — B9, B10, V2-M5):**
  1. **Checker (B10):** Resolved once at `Load-Config` via `Get-Command -CommandType Application` (never CWD, no WindowsApps stub, no UNC), invoked by absolute path with `-I -S -X utf8`, UTF-8 `BaseStream` stdin, 1500 ms default timeout, and max 4 spawns per tool call (shared across nested `Invoke-ClassifyEngine` passes).
  2. **Target (B9, V2-M5):** Bare `python` / `python3` / `py` (`.exe`) or `[IO.Path]::GetFullPath`-canonicalized absolute non-UNC/non-`\\?\` path matching an anchored `^...$` regex in `safe_expressions.python.trusted_interpreters` (never broad repo-matching `^.*\\\.venv\\...` patterns).

- **INV-5 (Standalone Python AST Certification & Explicit Residuals — B5-B8, V2-B4, V2-B5, V3-B1, V3-M2, V3-M6, V5-B3, F8, F11, P3):** `py_ast_check.py` requires: no `-i` inspect flag (P3); shell-invariant `-c` quoting (`U+2018..U+201E` excluded) or literal stdin; zero syntax errors; Reference Gate covering module-rooted (`DATA_ATTR_ALLOWLIST` longest-prefix rule F11 + `sys.stdin`) AND instance-bound attributes as values (V2-B4a); `type(x)` restricted to `type(x).__name__` (V2-B4b); 1-arg-only `iter()`; `Call.func` in `{Name, Attribute}`; zero `M.*` wildcards; verbatim `SAFE_INSTANCE_METHODS`; 0-arg `.copy()`; 2-3 arg `.replace()` on non-symbol receivers; flow-insensitive union taint; dunder guard; and transitive CWD `sys.stdlib_module_names` scan (`Get-PythonInvocation` counting `-I`/`-P` only before `-c`/`-m`/`-`/script, plus whole-call `CwdChangedInCall` taint — F8). Documented residuals (OQ2, Review-v5 §6): when `require_isolated = false`, `_cwd` reflects the hook process CWD (a `cd` in an earlier persistent-terminal tool call is not visible to the hook; setting `require_isolated: true` eliminates this), `sys.stdlib_module_names` reflects the checker's Python version, and `git -C <dir>` / `--git-dir` on an untrusted folder whose `.git/config` sets `core.fsmonitor` is mitigated by Git's `safe.directory` ownership check.

- **INV-6 (Truthful Tiers for LLM-LOCAL & check_blindspot — M8, D3):** Certified inline Python -> `Tier = 'read_only'`; concrete Python AST offenses -> `Tier = 'modifying'`; indeterminate Python (`SyntaxError`, timeout, missing checker, `> max_code_bytes`, non-invariant `-c`, `CwdChangedInCall`, `require_isolated` miss) -> `Tier = 'unclassified'`. Deterministic Linux Step 2.5 syntax -> `Tier = 'read_only'`.

- **INV-7 (Real Fixture Compatibility — M6, V2-M5):** Pre-existing `test/config/**/config*.json` files stay untouched except `test/config/live/config.json` (synced via `Sync-Fixtures.ps1` in Slice 4, verified green both before and after sync).

- **INV-8 (PS 5.1 & pwsh 7 Dual-Runtime Parity — B11, V2-M5, F9):** `Parser.ps1` uses a frozen 104-entry verb set + `$script:PsAliasCanonical` / `$script:PowerShellOnlyAliases` and string-matched PS7 AST node names (`PipelineChainAst`, `TernaryExpressionAst`), registered under both `powershell.exe` and `pwsh` in `src\Run-AllTests.ps1`.

## 2. Configuration Schema Contract (config.json & config.local.json)

### 2.1 commands.CLI_Tools & Exact Migration Table (M5)

```jsonc
"commands": {
  "DOS_CMD":     { /* Windows cmd.exe builtins & utilities */ },
  "PowerShell":  { /* PS cmdlets, verbs, Invoke-RestMethod / Invoke-WebRequest;
                      Invoke-Expression patterns updated to include bare '^Invoke-Expression$' & '^iex$' */ },
  "Linux":       { /* Pure POSIX / Linux commands: ls, cat, grep, sed, awk, ... */ },
  "CLI_Tools": {
    "modifying_strictness": "normal",
    "description": "Cross-platform CLI executables (git, python, docker, kubectl, helm, terraform, curl, ...)",
    "read_only":         [ /* folded Docker/Kubernetes/Terraform read_only + moved gh/javap/adb read_only + new ssh-keyscan */ ],
    "strictness_gated":  [ /* folded Kubernetes/Terraform strictness_gated + moved gradlew */ ],
    "modifying":         [ /* folded Docker/Kubernetes/Terraform modifying + moved gh pr/issue/release modifying */ ],
    "parameter_commands": {
      "curl":   { /* moved from Linux.parameter_commands */ },
      "python": { /* moved from Linux.parameter_commands; aliases: ["python3", "py"] */ },
      "git":    { /* moved from Linux.parameter_commands + hardened gap-fills (§2.3) */ }
      // Plus in config.local.json: "jcmd", "ruby", "chef", "knife" (and "tar" in tar fixture)
    }
  },
  "AWS_CLI":     { /* AWS service + operation prefix rules */ }
}
```
**Membership rule (`CLI_Tools` vs `Linux`) : OS/POSIX userland utilities and shell builtins stay in `Linux`; standalone developer/cloud/runtime CLIs shipped identically on Windows and POSIX live in `CLI_Tools`.

### 2.2 `safe_expressions.python` (Optional Block in `Config.json`; Build-In Defaults when Absent)
```jsonc
"safe_expressions":{
	"dotnet_method_allowlist": [ /* existing */ ] ,
	"dotnet_static_method_allowlist": [ /* existing */ ] ,
	"dotnet_static_method_allowlist_regex": [ /* existing */ ] ,
	"dotnet_static_method_denylist": [ /* existing */ ] ,
	"dotnet_static_method_denylist_regex": [ /* existing */ ] ,
	"member_name_allowlist":[
		"Name","FullName","BaseName", "Extention", "DirectoryName", "Directory", "Parent", "Root", "Exists"
	],
	"denied_env_vars_regex": [
		"^(?:PATH|PATHNEXT|PSMODULEPATH|PSEXEUTIONPOLICYPREFERENCE|PYTHONPATH|PYTHONSTARTUP|PYTHONHOME)$"
	],
	
	"python": {
		"enabled": true,
		"executable": "",
		"trusted-interpreters": [],
		"require_isolated": false,
		"timeout_ms":1500,
		"max_code_bytes": 32768,
		"max_checks_per_command": 4,
		"allowed_modules": [
			"ast","base64","binascii", "bisect", "collections", "collections.abc", 
			"copy", "csv", "dataclasses", "datetime", "decimal", "difflib", "enum", 
			"fnmatch", "fractions", "functools", "glob", "gzip", "hashlib", "hmac", 
			"html", "importlib.metadata", "io", "ipaddress", "itertools", "json", 
			"math", "ntpath", "operator", "os", "os.path", "pathlib", "platform", 
			"posixpath", "pprint", "re", "shlex", "shutil", "stat", "string", 
			"Struct", "sys", "textwrap", "time", "tomllib", "typing", "unicodedata", 
			"urllib.parse", "UUID", "xml.etree.ElementTree", "zlib"
		]
		"allowed_calls_extra": [],
		"denied_calls": []
	}

}
```

Notes (M1, M7, M9):

- Dead modules with no allowlisted calls (`zipfile`, `inspect`, `types`, `tokenize`, `linecache`, `keyword`, `traceback`) and side-effecting `importlib.util` (`find_spec` imports parent packages from CWD!) are excluded from `allowed_modules`.
- Importing an allowed module (`os`, `shutil`, `operator`, `functools`) grants **zero** calls by itself; every call/attribute reference must match the explicit frozen sets `QUALIFIED_CALL_ALLOWLIST`, `DATA_ATTR_ALLOWLIST`, or `PURE_FIRSTCLASS_CALLABLES` in §3.5.

### 2.3 Hardened December Config Gap-Fills (M10, V2-M1, V3-B5, V3-B6, V4-M2, V4-M3, F5, F6, F10 — Slice 4)

- Parameter-rule schema additions (`ConfigLoader.ps1` + `Resolver.ps1` `Get-ShellParameterMap`/`Test-ParamRule`, V2-M1, V4-M2, F5):
  - Support `"match"` in `@('present', 'values', 'regex', 'regex_outside')` and optional `"position": "global"` (`"global"` | `"subcommand"`):
    - `'regex'` matches if any collected value matches any compiled regex in `values`.
    - `'regex_outside'` (F5) matches if the flag is present with `$null` value OR if ANY collected value fails to match ALL compiled regexes in `values`.
    - `"position": "global"` (V4-M2) restricts value consumption and rule matching to flags appearing BEFORE the first positional token (the subcommand)!
  - Crucial `Get-ShellParameterMap` updates (~lines 1317-1420, V4-M2):
    1. In the `_positionals` subcommand walk: `global_value_flags` consume the next token only while `$positionals.Count -eq 0` (before the subcommand — fixing `git grep -c foo` so `'foo'` stays in `_positionals`, V4-R4!), and `--` terminates flag scanning.
    2. Build two value-taking sets: `$globalValueTaking` (from `Entry.global_value_flags` + rules with `position -eq 'global'` and `match -in @('values','regex','regex_outside')`, active only while `$seenSubcommand -eq $false` before `--`) and `$subValueTaking` (from non-`global` rules with `match -in @('values','regex','regex_outside')`, active everywhere before `--`).
    3. Normalize Unicode dashes `[\u2013-\u2015]` -> `-` on dash tokens; record pre-subcommand occurrences with their actual values and original case in `$ParamMap['_globalFlags']` and `List[string]` `$ParamMap['_globalCaseValues'][$flag]`, and all occurrences in `$ParamMap['_caseFlags']` / `$ParamMap['_caseValues'][$flag]` (covering `-c k=v`, `-ck=v`, `-Osh`, `-iOsh`, `--config-env=k=ENV`, `--config-env k=ENV`).

- `CLI_Tools.parameter_commands.git` (F5, V4-M2, V5-M2 / P7):
  - Update `git.global_value_flags` to `["-C", "-c", "--config-env", "--git-dir", "--work-tree", "--namespace"]` (omit `"--exec-path"` from `global_value_flags` because git's `--exec-path` only takes an attached `=value`, so `git --exec-path log -1` must still see `log` as the subcommand — P7, V5-R7b!).
  - Modifying rules (evaluated FIRST by framework precedence):
    - Global `--exec-path=<dir>` helper-redirect rule (P7, V5-M2): `{ "param": ["--exec-path"], "position": "global", "match": "regex", "values": ["."], "decision": "modifying", "risk": "high" }` (matches `--exec-path=<dir>` -> ask, V5-R7; bare `git --exec-path` has `$null` value -> stays allow, V5-R7b).
    - Global-scoped allowlist rule for `-c` / `--config-env` (F5, OQ4, V4-M2 — blocks `core.pager`, `include.path`, `includeIf.*.path`, `core.askPass`, `credential.*.helper`, `!`-aliases, etc., while ignoring post-subcommand `git show -c HEAD`, `git log -c`, `git diff -c`, `git grep -c foo` — V2-R16, V3-R6, V4-R4, V4-R4b): `{ "param": ["-c", "--config-env"], "position": "global", "case_sensitive_param": true, "match": "regex_outside", "values": ["^(?i)\\s*(?:color\\.[^=]+|core\\.(?:whitespace|quotepath|autocrlf|safecrlf|longpaths|abbrev|filemode|ignorecase|precomposeunicode|symlinks)|advice\\.[^=]+|i18n\\.[^=]+|log\\.(?:date|decorate|abbrevcommit|follow|showsignature)|diff\\.(?:renames|algorithm|colormoved|suppressblankempty|mnemonicprefix|noprefix|context|interhunkcontext|statgraphwidth|submodule)|status\\.(?:branch|short|showstash|showuntrackedfiles|aheadbehind)|fetch\\.prune|gc\\.auto\\s*=\\s*0$|protocol\\.version|user\\.(?:name|email)|init\\.defaultbranch)(?:\\s*=|$)"], "decision": "modifying", "risk": "high" }`.
    - `{ "subcommand": ["grep"], "param": ["-O", "--open-files-in-pager"], "case_sensitive_param": true, "match": "present", "decision": "modifying", "risk": "high" }` (catches `-O vim`, `-Osh`, `-iosh`, `--open-files-in-pager=sh` while keeping `git grep -o` allow — R32).

- `{ "subcommand": ["hash-object"], "param": ["-w"], "match": "present", "decision": "modifying", "risk": "low" }`.
- `{ "subcommand": ["config set", "config unset", "config remove-section", "config rename-section", "config edit"], "decision": "modifying", "risk": "medium" }`.
- `{ "subcommand": ["config"], "param": ["--unset", "--unset-all", "--add", "--replace-all", "--remove-section", "--rename-section", "--edit", "-e"], "match": "present", "decision": "modifying", "risk": "medium" }`.

- Read-only rules:
  - Add `"grep", "rev-list", "describe", "name-rev", "shortlog", "for-each-ref", "merge-base"` to read-only subcommands (`symbolic-ref` omitted — R32).
  - `{ "subcommand": ["cat-file"], "param": ["-e", "-t", "-s", "-p", "--batch-check"], "match": "present", "decision": "read-only" }`.
  - `{ "subcommand": ["hash-object"], "decision": "read-only" }`.
  - `{ "subcommand": ["config get", "config list"], "decision": "read-only" }`.
  - `{ "subcommand": ["config"], "param": ["--get", "--get-all", "--get-regexp", "--list", "-l"], "match": "present", "decision": "read-only" }` (no unparameterized `"subcommand": ["config"]` modifying rule — V2-M1, V2-R15).

- `CLI_Tools.read_only` & `Linux.read_only` hygiene (F6, V3-B6):
  - Add `{ "name": "ssh-keyscan", "patterns": ["ssh-keyscan *"], "description": "Collect SSH public host keys (read-only)" }` to `CLI_Tools.read_only`.
  - Narrow `Linux.read_only` `"bash"` patterns from `["bash", "sh *"]` to exact `["^bash$", "^sh$"]` and `"env"` from `["env", "printenv"]` to `["^env$", "printenv *", "^printenv$"]` so `env rm -rf ...` and `bash ./evil.sh` never match bare prefix rules (V3-R7).

- `PowerShell.modifying` (Review-v3 §3):
  - Update `Invoke-Expression` patterns to `["^Invoke-Expression\\b.*", "^iex\\b.*"]` (catches `iex`, `iex $code`, and `iex(Get-Content x)` with no space!).
  - Add `Set-Alias` / `New-Alias` entry: `{ "name": "Set-Alias", "patterns": ["^Set-Alias\\b.*", "^sal\\b.*", "^New-Alias\\b.*", "^nal\\b.*"], "risk": "high", "description": "Create/overwrite command alias" }`.

## 3. Module-by-Module Implementation Contracts

### 3.1 src/ConfigLoader.ps1

1. Domain & Parameter-Rule Validation (`Test-ConfigSchema`, ~line 648, V2-M1, F5):
   - A domain under `Config.commands` is valid if it has at least one of `read_only`, `strictness_gated`, `modifying`, or `parameter_commands`. All domain key lookups are case-insensitive (M6).
   - In `parameter_commands` rule validation: allow `"match"` in `@('present', 'values', 'regex', 'regex_outside')` (`'regex'` and `'regex_outside'` require a non-empty `values` array of valid regex strings, pre-compiled onto `$rule._compiledRegexes` with `Compiled`); allow optional `[bool]` `case_sensitive_param` and optional `[string]` `position` in `@('global', 'subcommand')` (V4-M2).

2. `member_name_allowlist`, `denied_env_vars_regex`, & `safe_expressions.python` Validation (B9, B10, F4, F8, F10, D2):
   - Compile `$config._memberNameAllowlist` (`HashSet[string]`, `OrdinalIgnoreCase`) from optional `safe_expressions.member_name_allowlist` (string array; built-in default §2.2 when absent).
   - Compile `$config._deniedEnvVarRegex` (`Regex[]`, `IgnoreCase,Compiled`): union of built-in `EXEC_INFLUENCING_ENV` + `CONFIG_REDIRECT` regex (§2.2) plus any user entries in `safe_expressions.denied_env_vars_regex` (each entry must start with `^` and end with `$`). Publish `$script:DeniedEnvVarRegex = $config._deniedEnvVarRegex`.
   - Validate optional `safe_expressions.python`: `enabled` (`[bool]`), `require_isolated` (`[bool]`, default `$false` — F8), `executable` (`[string]`; if non-empty must be a rooted non-UNC/non-`\\?\` path), `trusted_interpreters` (array of valid `^...$` anchored regexes compiled with `IgnoreCase,Compiled`), `timeout_ms` (`int >= 50`, default 1500), `max_code_bytes` (`int >= 1`, default 32768), `max_checks_per_command` (`int >= 1`, default 4), `allowed_modules` / `allowed_calls_extra` / `denied_calls` (string arrays; `*` in `allowed_calls_extra` throws per B6).
   - Resolve `CheckerExecutablePath` once in `Load-Config` (via `Get-Command -CommandType Application -All`, rejecting WindowsApps stubs, `^\\\\`, and 0-byte files).

3. `CLI_Tools` Cross-Domain Index & `$script:ConfiguredCliHeads` (M1, M5, M6):
   - Case-insensitively locate `CLI_Tools` and `Linux` under `$config.commands`; build `$config._cliToolsParameterLookup` and publish `$script:ConfiguredCliHeads`.

### 3.2 src/Parser.ps1

1. Per-Call State Reset (`Reset-ScriptDrilldownState`, D2, D7, F1, F8):
   - Clear `$script:DomainCache = @{}`, `$script:ViewsCache = @{}`, `$script:PyAstChecksUsed = 0`, and `$script:CwdChangedInCall = $false` alongside `$script:DrilldownVisited = @{}`.

2. Dual-View Tokenizer (`Get-CommandViews` & `Split-BashTopLevel`, V3-B1, V4-B2, V4-M1, F1):
   - Unicode quote & dash sets: Single-quote chars = `'`, `\u2018`, `\u2019`, `\u201A`, `\u201B`; double-quote chars = `"`, `\u201C`, `\u201D`, `\u201E`; dash chars = `-`, `\u2013`, `\u2014`, `\u2015`. Legacy `Split-NotInQuotes`, `Split-OperatorNotInQuotes`, and `Get-ParenGroupContents` gain smart-quote awareness (`U+2018..U+201E`) only (no PS backtick change inside "..."), keeping legacy-splitter diff minimal — Review-v4 §3).
   - `Split-BashTopLevel([string]$Text)`: Real bash top-level scanner with modes: unquoted (`\c` escapes next char; `#` at word start begins comment to `\n`), `'...'` (literal, no escapes), `"..."` (`\"`, `\\`, `` \` ``, `\$` escapes), and `$'...'` (`\'`, `\\` escapes). Tracks `(...)` (including `<(...)` and `>(...)` process substitutions kept whole in the outer segment — V4-B2) and standalone `{ ... }` depth; keeps heredoc bodies atomic; splits on `;`, `\r?\n`, `&&`, `||`, `|`, `|&`, and non-leading lone `&` — i.e. `&` is a background separator only when it terminates a non-empty command buffer (never when `&` or `.` is the first non-whitespace token at text start or after `;`, `|`, `|&`, `&&`, `||`, `(`, `{`, or `\n` — V4-M1, V4-R3), and excluding fd/redirect forms `2>&1`, `>&2`, `1>&2`, `&>`, `&>>`, `<&`, `>&-`, `<&-` (V3-R17, V3-R18).
   - Bash Stdin-Source Metadata on Segments (V4-B2, Review-v5 §6): Track `[[ ... ]]` and `(( ... ))` depth so `<`/`>` inside bash test/arithmetic expressions is never treated as redirection! Outside quotes and `[[ ... ]]`/`(( ... ))`, in addition to pipeline `idx >= 1` (`HasStdinSource = $true`, `IsPipelineSink = $true`) and `(?<!<)<<(?!<)(-?)\s*(['"]?)([A-Za-z_]\w*)\2` heredocs (`HasStdinSource = $true`, `StdinText = <body>`, `StdinIsLiteral = [bool]$Matches[2]`):
     - `0?<<<\s*<WORD>` (here-string): `HasStdinSource = $true`, `StdinText = <unquoted WORD>`, `StdinIsLiteral = $true` iff `<WORD>` is single-quoted, or double-quoted with no `$` / `` ` `` / `\` / `!`, or unquoted with no `$` / `` ` `` / `\`; strip the `0?<<<\s*<WORD>` span from `CommandText` (V4-R2, V4-R2b).
     - `0?<(?![<>(&])\s*<file>` and `0?<&[0-9-]+` (input file/fd redirect): `HasStdinSource = $true`, `StdinIsLiteral = $false`, `StdinText = $null`; strip the input-redirect span from `CommandText` (V4-R2). (In `Test-RedirectionTarget`, distinguish `<<<` from `<<`, and fail closed ask on read-write `<>`.)
   - `Get-CommandViews([string]$Command)` (memoized in `$script:ViewsCache`): runs `Language.Parser::ParseInput` + `Split-BashTopLevel`, returning `@{ PsOk; PsStatements; PsCommandAsts; BashSegments; HasPairedBashBackticks; HasSmartQuotesOrBacktick }`.

3. Frozen 104-Entry Verb Set, `$script:PsAliasCanonical`, & `Test-IsPowerShellCmdletName` (B11, V2-M5, F9):
   - `$script:StandardPsVerbs`: static 104-entry `HashSet[string]` (100 approved 5.1 ∪ 7.4 + ForEach, Sort, Tee, Where).
   - `$script:PsAliasCanonical` (F9): `%`/`foreach` -> ForEach-Object, `?`/`where` -> Where-Object, `select` -> Select-Object, `sls` -> Select-String, `sort` -> Sort-Object, `ft`/`fl`/`fw` -> Format-Table/List/Wide, `gm` -> Get-Member, `measure` -> Measure-Object, `group` -> Group-Object, `echo`/`write` -> Write-Output, `oh` -> Out-Host, `iex` -> Invoke-Expression, `icm` -> Invoke-Command.
   - `$script:PowerShellOnlyAliases`: iex, icm, sal, nal, ipmo, saps, spps, sasv, spsv, rv, sv (note: shadows Linux runit sv fail-closed -> ask), nv, clv, irm, iwr, etsn, nsn, %.
   - `Test-IsPowerShellCmdletName($Token)`: returns `$true` for `$script:PowerShellOnlyAliases`, else rejects paths/extensions and checks `Verb-Noun` against `$script:StandardPsVerbs` or PascalCase `^[A-Z][a-z0-9]+-[A-Z][A-Za-z0-9]*$`.

4. `Get-CommandDomain([string]$Command)` (F1, V2-M3, V2-M5, D7, D8):
   - Memoized in `$script:DomainCache`.
   - Step 0: Anchored memory-scope `$var =` / `[type]$var =` strip + non-denied `$env:VAR =` strip.
   - Step 1: Head token `^([A-Za-z][\w-]*|%)(?=$|[\s\(\{'";\|])` passing `Test-IsPowerShellCmdletName` -> `'powershell'` (Review-v4 §3).

- Step 2 (Dual-View Single-Command Sovereignty, F1, V4-M1): Compute `$v = Get-CommandViews $trimmed`. Active **only** when `$trimmed -notmatch '^@[''"\u2018-\u201E]'`, `$v.BashSegments.Count -eq 1`, **and** `(-not $v.PsOk` OR (`$v.PsStatements.Count -eq 1` -and `$v.PsStatements[0] -is [PipelineAst]` -and `$v.PsStatements[0].PipelineElements.Count -eq 1` -and `-not $v.PsStatements[0].Background` -and `-not $v.HasSmartQuotesOrBacktick`)):
  - `$script:KnownBinaryPrefixes` -> `$script:DosMarkerRegex` -> `$script:ConfiguredCliHeads` -> `'linux'`.
- Step 3: Fast PS markers (applying `$startsKnownBinary` guard only when `$v.BashSegments.Count -eq 1` and no `|`).
- Step 4 (`Test-PowerShellAstStructure`): Pre-filter + `PsOk` + positive AST node proof (including InvokeMemberExpressionAst, AssignmentStatementAst, FunctionDefinitionAst, HereString, HashtableAst, ConvertExpressionAst, static MemberExpressionAst, or cmdlet CommandAst).
- Step 5: `$script:KnownBinaryPrefixes` -> `$script:DosMarkerRegex` -> `'linux'`.

5. Dual-View Split-Commands, Process-Sub / Paired-Backtick Split-SubshellCommands, Bundled -lc Wrappers, & Get-ParenGroupContents (F1, V2-B3, V3-B2, V4-B2, V4-M1, V4-M3):
   - `Split-Commands` (linux/dos_cmd) splits at the union of smart-quote-aware `Split-NotInQuotes` and `Split-BashTopLevel` (splitting non-leading lone `&`, bash `\'`, and heredoc/`<<<`/`<`-annotated segments; forwarding operand-free `cat <<'EOF'` only to immediate stage `idx = 1`).
   - `Split-SubshellCommands`: in addition to `$(...)`, extract bash process substitutions `<(...)` and `>(...)` (V4-B2) and, when `$parentDomain -ne 'powershell'` and `(Get-CommandViews $Command).HasPairedBashBackticks` is `$true`, extract paired unescaped bash backtick `` `...` `` spans outside `'...'` and `$'...'` (avoiding false splits on unpaired PS escape backticks like ``"a`tb" `` — Review-v4 §3, V3-R3).
   - **POSIX Shell -c / Bundle Unwrapping, pwsh Positional Scripts (P2), & Wrapper Stdin Inheritance (P3)** (V4-M3, V5-B2, V5-B3):
     - Closed POSIX shell option list (V4-M3, Review-v5 §6): In `Find-NestedCommands` (Parser.ps1:1170) and `Get-AstWrapperInnerCommands` (Parser.ps1:2586), match `bash|sh|zsh|dash|ksh|mksh` with only options from the closed set (`--login|--norc|--noprofile|--posix|-[lieuxfnv]+|-o\s+[A-Za-z_]\w*`) (rejecting `--rcfile` / `--init-file` so `bash --rcfile C:\temp\evil.sh -ic 'ls'` is NOT unwrapped and falls to ask!) followed by `-c` or any short-flag bundle containing `c` (`^-[a-zA-Z]*c[a-zA-Z]*$`, e.g. `-lc`, `-ec`, `-xc`, `-euc`) and a literal static command string. On `Get-AstWrapperInnerCommands`, stamp `IsTerminal = $true` (V4-R5, V4-R5b).
     - `pwsh` / `powershell` positional script extraction (P2, V5-B2): In `Find-NestedCommands`, `Get-AstWrapperInnerCommands`, and `Find-ScriptRunnerInvocation`, for `pwsh(.exe)` / `powershell(.exe)`, skip boolean switches (`-NoProfile`/`-nop`, `-NoLogo`/`-nol`, `-NonInteractive`/`-noni`, `-NoExit`/`--noexit`/`-noe`, `-Mta`, `-Sta`, `-Login`) and consume values of value-taking flags (`-ExecutionPolicy`/`-ep`/`-ex`, `-WorkingDirectory`/`-wd`, `-ConfigurationName`/`-config`, `-Version` when followed by `^\d`, `-OutputFormat`/`-of`, `-InputFormat`/`-if`, `-CustomPipeName`, `-SettingsFile`, `-WindowStyle`/`-w`). When no explicit `-File`/`-f`, `-Command`/`-c`, `-ScriptBlock`, `-EncodedCommand`/`-e`/`-ec`/`-enc`, or `-Help`/`-h`/`-?` precedes the first non-flag positional `<pos>` (`!= '-'`), treat `<pos>` as `-File <pos>` for pwsh and as `-File <pos>` (when script/path-shaped) or `-Command <rest>` for powershell (V5-R2b, V5-R2c)!
     - Stdin inheritance through code-source wrappers (P3, V5-B3): When an outer segment has `HasStdinSource = $true` and its Step 0a gate is bypassed because a code-source flag is present (`bash|sh|... -c`/bundle-`c`, `pwsh|powershell -Command|-c|-ScriptBlock`, `cmd /c`), every top-level inner command extracted from it (by `Find-NestedCommands` / `Get-AstWrapperInnerCommands`) that has no stdin source of its own inherits the outer segment's `HasStdinSource`, `StdinIsLiteral`, `StdinText`, and `IsPipelineSink` (`Get-Content .\evil.sh | bash -c bash` and `Get-Content .\evil.ps1 | pwsh -NoProfile -Command 'pwsh -NoProfile -'` -> ask, V5-R3c; `Get-Content a.txt | bash -c 'wc -l'` and `'x' | pwsh -NoProfile -Command 'Get-Date'` -> allow, V5-R3d)!
   - `Get-ParenGroupContents`: change `return ,$groups` to `return $groups` (V2-B3, V2-R9).

6. `Get-AstCommands` Piped Stdin Metadata & Strict Same-Block Bindings (B2, M4): Unchanged from v4 (top-level unconditional prior bindings with full `$disqualifiedVars` scan + `HasStdinSource = $true` / `StdinText` / `StdinIsLiteral` / `IsPipelineSink` / `ResolvedExecutable`).

7. Hardened `Test-SafeAst`, `ForEach-Object` Static Binder (F4), & `Get-UnsafeAstDiagnostic` (B3, B4, B11, V2-M2, V3-B4):
   - In `'CommandAst'`:
     1. Require `$AllowedCommands.Contains($Ast.Extent.Text.Trim())` and no `Redirections`.
     2. ForEach-Object -MemberName Gate (F4, Review-v4 §3): Resolve `$cmdHead` via `$script:PsAliasCanonical`; if `$cmdHead -ieq 'ForEach-Object'`, call `$b = [System.Management.Automation.Language.StaticParameterBinder]::BindCommand($Ast, $true)`. If `$b.BoundParameters.ContainsKey('MemberName')`: require `$mv = $b.BoundParameters['MemberName'].Value` to be a `StringConstantExpressionAst`; when `'ArgumentList'` is bound, require `$mv.Value` in `$Config._dotnetMethodAllowlist` only AND `Test-SafeAst` on the ArgumentList value; when `'ArgumentList'` is unbound, require `$mv.Value` in `$Config._dotnetMethodAllowlist` or `$Config._memberNameAllowlist`!

   3. Walk `CommandElements[$startIdx..(Count - 1)]` (`$startIdx = 0` when element 0 is non-`StringConstantExpressionAst`, else 1).
      - All v3 node arms retained (CommandParameterAst, UsingExpressionAst, ScriptBlockAst with ParamBlock/DynamicParamBlock/BeginBlock/ProcessBlock/EndBlock/CleanBlock, ParamBlockAst, ParameterAst, FunctionDefinitionAst, AssignmentStatementAst + UnaryExpressionAst `++`/`--` via Test-SafeVariableWrite, Throw/Exit/Return/Break/Continue, string-matched PipelineChainAst & TernaryExpressionAst).
      - `Get-UnsafeAstDiagnostic` adds rule for `ForEach-Object -MemberName`: `@{ Tier = 'unclassified'; Reason = "instance member via ForEach-Object -MemberName not on allowlist: .$m() (see safe_expressions.member_name_allowlist)"}` (`V3-R4`).

### 3.3 src/Classifier.ps1 (F1, F2, F3, V2-B1)

1. Extract Invoke-ClassifyEngine (V3-B2, F3 — Zero-Diff Refactor First!):
   - Factor STEP 4a-4f (everything below `Reset-ScriptDrilldownState`) into: `Invoke-ClassifyEngine([string]$Command, [PSCustomObject]$Config, [string]$ForceDomain = '', [bool]$IsRemote = $false, [int]$Depth = 0, [bool]$AllowArbitration = $true)`
   - `Invoke-Classify` runs STEPS 0-3, calls `Reset-ScriptDrilldownState` once, then calls `Invoke-ClassifyEngine -Depth 0 -AllowArbitration $true`. If `$Depth -gt 3`, `Invoke-ClassifyEngine` returns an immediate fail-closed ask ("nested shell body depth exceeded (> 3)", `MatchedPattern = 'stdin-consumer-gate'`).
   - Whole-call `CwdChangedInCall` scan (F8): Before STEP 4e resolution, scan `$allCommands` (and PS `CommandAst`s) for any command head in `@('cd', 'chdir', 'set-location', 'sl', 'push-location', 'pushd', 'pop-location', 'popd')`; if found, set `$script:CwdChangedInCall = $true` (propagating into all nested `Invoke-ClassifyEngine` calls, V3-R14!).
   - Dual-view PS union on non-PowerShell path (F1): When `$domain -ne 'powershell'` and `(Get-CommandViews $command).PsOk`, union any PS `CommandAst` whose trimmed extent text is not already in `$allCommands` (if Slice 1a corpus measurement exceeds OQ1's `<= 2%` false-ask budget on read-only December commands, scope the union to `CommandAst`s when `HasSmartQuotesOrBacktick` is true or whose head matches a PS cmdlet/alias/`ConfiguredCliHeads` binary absent from `$subCommands`).

2. STEP 4e (`$Ctx` Construction, F2, V4-B2): Build `$ctx = New-ResolveContext -HasStdinSource ... -StdinText ... -StdinIsLiteral ... -IsPipelineSink ... -ResolvedExecutable ... -IsRemote $isRemote -Depth $depth` and call `Resolve-Command -Command $sc.CommandText -Domain $sc.Domain -Config $Config -IsRemote $isRemote -Ctx $ctx`.

3. STEP 4f (`Invoke-PowerShellArbitration`, V2-B1, V4-B2, F3, F9): Skip arbitration completely when `-not $AllowArbitration`. Inside `Resolve-AsArbiter`, return `'NO'` for any `CommandAst` at pipeline index `>= 1` or carrying `<<`/`<<<`/`<` whose `Expand-CommandWrapper` + `$script:PsAliasCanonical` head is not in `$script:DataStdinConsumers`.

### 3.4 src/Resolver.ps1 (F2, F5-F10, P1-P7)

1. New-ResolveContext & Step 0a Stdin-Consumer Gate (V3-B3, V4-B1, V4-B2, V5-B2, V5-B3, V5-M1, F2, P2, P3, P6):
   - `Resolve-Command` accepts `[PSCustomObject]$Ctx = $null` (initializing `New-ResolveContext -IsRemote $IsRemote` when `$null`). Every internal `Resolve-Command` recursion forwards `-Ctx $Ctx` (enforced by automated source-scan test in `Run-Tests.ps1`!).
   - Step 0a (runs IMMEDIATELY after Step 0 domain lookup — BEFORE Step 0b `$var=` strip, Step 0c wrapper unwrap, and Step 0f `trusted_programs`!): Whenever `$Ctx.HasStdinSource -or $Ctx.IsPipelineSink -or $null -ne $Ctx.StdinText` (covering pipes, `<<`, `<<<`, `<` / `<&`, and wrapper-inherited stdin `P3`):
     - Peel local AND remote wrappers via `Expand-CommandWrapper -Command $Command -Ctx $Ctx -Config $Config -ForSinkNormalization` (P6 — peeling `ssh`, `docker exec`, `kubectl exec` with `$sinkCtx.IsRemote = $true` and defaulting empty ssh host to bash, preserving `$rawProgPath` for B9 Python trust check, and propagating xargs-stdin-args / denied-env-var asks).
     - Canonicalize sink head via `$script:PsAliasCanonical` and normalize Unicode dashes `[\u2013-\u2015]` -> `-` on flags:
       1. `python`/`python3`/`py` (parsed via `Get-PythonInvocation`): if `$inv.Inspect` (`-i`/`-ic` — P3), immediately return `ConvertTo-GateAsk ("python -i reads further code from stdin (fail-closed)", V5-R3b)`. Otherwise for `Mode -in @('stdin', 'none')`: if `-not $sinkCtx.IsRemote -and $Ctx.StdinIsLiteral -and $Ctx.StdinText.Trim()`, run Inline Python AST Hook (§3.4.4, wrapping any ask via ConvertTo-GateAsk); else `ConvertTo-GateAsk` (`python3 < x.py` -> ask, V4-R2!).
       2. POSIX/Unix shells (`bash`, `sh`, `zsh`, `dash`, `ash`, `ksh`, `mksh`, `fish`, `csh`, `tcsh` — when `-c` and short-flag bundles containing `c` are absent — P2):

   - Script-operand guard FIRST (P2, V5-B2): The stdin body is the script only when there is no script operand (i.e. no non-flag positional, OR `-s` is present so later positionals become `$1...`, OR the sole positional is `-`). If a script operand `<op>` is present (`./evil.sh`, `/dev/stdin`, `<(...)`), immediately return ConvertTo-GateAsk ("shell script file execution not inspected: $op (fail-closed)" — 'echo hi' | bash ./evil.sh -> ask, V5-R2!).
   - Otherwise, if `$Ctx.StdinIsLiteral -and $Ctx.StdinText.Trim()`, call `Invoke-ClassifyEngine -Command $Ctx.StdinText -Config $Config -ForceDomain 'linux' -IsRemote $sinkCtx.IsRemote -Depth ($Ctx.Depth + 1) -AllowArbitration $false` (F3, P6, V3-R3, V5-R6, V5-R6b); if `Decision -eq 'allow'`, return `allow` (`Reason = "$sinkName stdin body: $($bodyRes.Reason)"`, `Tier = 'read_only'` — `V4-R2b`), else `ConvertTo-GateAsk`. If `-not $Ctx.StdinIsLiteral`, return `ConvertTo-GateAsk`.

   3. `pwsh`/`powershell` (exact flag table + `-NoExit`/`--noexit` override + positional script guard, F9, P2, P3) & `Invoke-Expression`/`iex`: Active always for `Invoke-Expression`/`iex`. For `pwsh`/`powershell`:
      - First (P3 `-NoExit`/`--noexit`): if any pre-payload flag matches `(?i)^(?:--|[-/\u2013-\u2015])noe(?:x(?:i(?:t)?)?)?$` (`-noexit`,`--noexit`,`--noe`,`-noe`,`-noex`,`-noexi`, `/noexit`,`/noe`), the Stdin-Consumer Gate **stays ON** regardless of `-Command`, `-c`, `-EncodedCommand`, `-File`, or positional script (`V4-R1`, `V5-R3`!).
      - **Second (`P2` positional script / `-File`):** if `-File <path>` (with `<path> != '-'`) or a non-flag positional script `<pos>` (`!= '-'`) is present (without `-NoExit`), never certify via piped stdin: resolve `<path>/<pos>` via script-drilldown / trusted_programs, else `ConvertTo-GateAsk ("PowerShell script file execution not inspected: $pos (fail-closed)" — 'Get-Date' | pwsh -NoProfile .\evil.ps1 -> ask, V5-R2b!).
      - Otherwise, active unless an exact flag in `@('-command', '-c', '-encodedcommand', '-e', '-ec', '-enc', '-commandwithargs', '-cwa', '-version', '-v', '-help', '-h', '-?')` is present (with argument `!= '-'` for `-command`/`-c` — so `pwsh -ep Bypass` stays gated, V3-R12!).
      - Literal non-remote `StdinText` -> `Invoke-ClassifyEngine -ForceDomain 'powershell' -Depth ($Ctx.Depth + 1) -AllowArbitration $false` (`allow` returns `Reason = "$sinkName stdin body: $($bodyRes.Reason)"`, `Tier = 'read_only'); else `ConvertTo-GateAsk`.

   4. `cmd` (active whenever `/c` is absent — `/k` keeps the gate ON! V4-B1): literal non-remote `StdinText` -> `Invoke-ClassifyEngine -ForceDomain 'dos_cmd' -Depth ($Ctx.Depth + 1) -AllowArbitration $false`; else `ConvertTo-GateAsk` (`cmd < x.cmd` -> ask, V4-R2).

   5. Always-ask code/DB/JVM/Command-language sinks (`STDIN_PROGRAM_SINKS`,P8): `node`, `ruby`, `perl`, `php`, `groovy`, `lua`, `Rscript`, `osascript`, `cscript`, `wscript`, `psql`, `mysql`, `sqlcmd`, `sqlite3`, `mongosh`, plus (`P8`) `diskpart`, `wmic`,`netsh`, `ftp`, `sftp`, `telnet`, `dc`, `ed`, `ex`, `openssl`, `tclsh`, `wish`, `expect`, `irb`, `jshell`, `julia`, `deno`, `bun`, `R`, `gdb`, `lldb`, `sqlplus`, `at`, `batch`, `crontab`, `mail`, `mailx`, `redis-cli`, `parallel`: always `ConvertTo-GateAsk` (`V6-R1`,`V6-R1b`,`V6-R2`).

   6. Closed `DATA_STDIN_CONSUMERS` allowlist (F9): Canonicalized PS cmdlets `ForEach-Object`, `Where-Object`, `Get-Member`, `Get-Unique`, `ConvertFrom-*`, `ConvertTo-*`, `Select-*`, `Measure-Object`, `Sort-Object`, `Group-Object`, `Format-*`, `Out-*`, `Write-*`, `Compare-Object`, `Tee-Object`, `Export-*`, `Set-Content`, `Add-Content`, plus CLI filters `cat` (no file operands), `head`, `tail`, `grep`, `egrep`, `fgrep`, `rg`, `findstr`, `sort`, `uniq`, `wc`, `cut`, `tr`, `paste`, `column`, `fold`, `fmt`, `nl`, `od`, `xxd`, `hexdump`, `sha256sum`, `sha1sum`, `md5sum`, `base64`, `jq`, `yq`, `more`, `less`, `clip`, `tee`, and `sed`/`awk`/`gawk`/`mawk`/`nawk` (when no `-f`/`-E` flag is present): clear `HasStdinSource` / `StdinText` from `$Ctx` and continue normal `Resolve-Command` on the consumer!

   7. Non-interpreter Fallback (P8, Review-v6 §5): Resolve the sink by itself (clearing `HasStdinSource` / `StdinText` to avoid recursion).Return that result **only** when **all** of the following hold: 
     - (a) `Decision -eq 'allow'`
     - (b) `Tier -eq 'read_only'` (never `strictness_gated`, `editable_path`, or `trusted_program` - `V6-R4`!), and
     - (c) `$res.PSObject.Properties['Source'].value -ne 'structural'` - i.e., the `allow` came from an explicit configured pattern (`read_only` entry, `CLI_Tools`/`parameter_commands` `read-only` rule, or PS `read_only_verbs` cmdlet such as `Get-Date` in `V5-R3d` / `V6-R5`),and **never** from a Step 2.5 structural/bare-word allow (`2.5a..2.5i`) or arbitration!  
	 In **every other case**, return `ConvertTo-GateAsk`. When `$Ctx.StdinText`  is literal, running `Invoke-ClassifyEngine` on `$Ctx.StdinText`may enrich the `Reason` only - a body `allow` can **never** turn the final decision into `allow` (`echo 'ls' | at now` -> ask, `V6-R3`!).
	 
2. Step 0c — General `Expand-CommandWrapper` (xargs P4 & Remote P6), Provider-Path Cmdlet Gate (P1), Interpreter Script Operands (P2), & `Test-AwkSedSafety` (P5):
   - `Expand-CommandWrapper` (F6, P4, P6 — loops up to 5 layers):
     - Local wrappers: `sudo`/`doas`, `env` (checking every `NAME=VAL` against `_deniedEnvVarRegex` -> denied-env-var ask, unwrapping `-S '<str>'`), `nohup`, `time`, `setsid`, `builtin`, `exec`, `command` (`command -v/-V <x>` -> allow Tier = 'read_only'), `nice` (`-n`), `ionice` (`-c/-n`), `stdbuf` (`-i/-o/-e`), `timeout` (`-k/-s` + duration), `busybox <applet>`, `wsl` (`-d/-u/--cd/-e/--exec/--`).
     - Remote wrappers (P6, V5-M1): peel `ssh` [value-flags: `-p -i -l -o -F -J -L -R -D -W -b -c -E -e -m -O -Q -S -w`] `<host>` `[<cmd...>]`, `docker exec [-i] [-t] [-u <u>] [-w <d>] [-e <k=v>] <ctr> <cmd...>`, and `kubectl exec [-i] [-t] [-n <ns>] [-c <ctr>] <pod> -- <cmd...>`, setting `$childCtx.IsRemote = $true`. For `ssh <host>` with empty `<cmd...>` when `$Ctx.HasStdinSource` is true, unwrap to `bash` (remote login shell reading stdin); when `<cmd...>` is a single quoted string (`'sudo bash -s'`), unquote once and continue peeling (V5-R6, V5-R6b).
     - `xargs` (P4, V5-B4): Skip `-n`/`-L`/`-I`/`-P`/`-d`/`-E`/`-s`/`-a`/`-i`/`-l`/`--replace` (inner defaults to `echo`); set `$childCtx.ArgsFromStdin = $true` and clear `HasStdinSource`/`StdinText`. Return immediate ask (Reason = "xargs builds command or code from stdin (fail-closed)", `MatchedPattern = 'xargs-stdin-args'`, Tier = 'modifying') when either:
       - (a) replace-string taint: `-I <R>` / `-i[<R>]` / `--replace[=<R>]` is set (default `R = '{}'` for bare `-i`/`--replace`) and `R` appears in the inner command's **program token** (`xargs -I{} {}`) OR in **any** argument of an inner command whose unwrapped head is in `SHELL_INTERP_WRAPPER_HEADS` (`bash|sh|zsh|dash|ksh|mksh|fish|csh|tcsh|pwsh|powershell|cmd|iex|invoke-expression|python|python3|py|node|ruby|perl|php|groovy|lua|Rscript|osascript|cscript|wscript|env|sudo|doas|xargs|nohup|timeout|nice|ionice|stdbuf|setsid|exec|command|wsl|busybox|ssh|docker|kubectl`); OR
       - (b) appended-args interpreter: the unwrapped inner program is in `SHELL_INTERP_WRAPPER_HEADS` (`echo evil.sh | xargs sh`, `xargs python -c` — V5-R4, V5-R4b)!
   - ArgsFromStdin guard on Step 0g-delete: When `$Ctx.ArgsFromStdin` is `$true`, skip Step 0g-delete (editable_delete).
   - Provider-Path Cmdlet Write Gate (P1, V5-B1 — runs BEFORE `strictness_gated`!): For writer cmdlets/aliases (`Set-Content`/`sc` when PS domain or provider-arg present, `Add-Content`/`ac`, `Clear-Content`/`clc`, `Set-Item`/`si`, `New-Item`/`ni`, `Copy-Item`/`copy`/`cp`/`cpi`, `Move-Item`/`move`/`mv`/`mi`, `Rename-Item`/`ren`/`rni`, `Remove-Item`, `Out-File`, `Tee-Object`, `Export-*`), inspect destination path arguments (`-Path`, `-LiteralPath`, `-FilePath`, `-Destination`, `-NewName`, or target positional via `StaticParameterBinder` / shell tokens): if any target starts with a non-FileSystem provider drive (`^(?:env|function|alias|variable|hklm|hkcu|hkcr|hku|hkcc|cert|wsman):` — note `"$env:TEMP\f.txt"` starts with `$` variable expansion and is a FileSystem path, NOT `env:`!) or provider-qualified `[A-Za-z][\w.]*(?:\\[A-Za-z]\w*)?::` (`Microsoft.PowerShell.Core\Function::Get-Date`):
     - Literal `env:<NAME>` (no `$` interpolation) where `<NAME>` does not match `_deniedEnvVarRegex` -> continue normal resolution (V5-R1b);
     - Everything else (including `function:*`, `alias:*`, `*::*`, denied `env:GIT_PAGER`, or dynamic `"env:$k"`/`"function:$f"`) -> return ask (Reason = "provider write via cmdlet: $cmdlet $path (fail-closed)", `MatchedPattern = 'provider-write'`, Tier = 'modifying' — V5-R1)! (Also reject non-FileSystem provider tokens in `LlmReview.ps1` / `LlmReview-anthropic.ps1` `Test-GatedInvocationSafe`.)
   - POSIX & PowerShell Script Operand Rules (F6, P2, V5-B2):
     - If the program is `bash|sh|zsh|dash|ksh|mksh|fish|csh|tcsh` with a non-flag positional `<file>` (including `<(...)`) and no `-c`, no short-flag bundle containing `c`, and no `-s` -> ask ("shell script file execution not inspected: $file (fail-closed)", Tier = 'unclassified').
     - If a `pwsh(.exe)` / `powershell(.exe)` sub-command reaches `Resolve-Command` with `-EncodedCommand/-e/-ec/-enc`, an unextracted dynamic `-Command/-c`, or a non-flag positional `<pos>` (not an already-expanded `-File` drilldown pseudo-wrapper): test `<pos>` against `trusted_programs`; if untrusted -> ask ("PowerShell script file execution not inspected: $pos (fail-closed)", Tier = 'unclassified' — V5-R2b, V5-R2c)!

- `Test-AwkSedSafety` (V4-M4, V5-B5 / P5, Review-v5 §6):
  - `awk` / `gawk` / `mawk` / `nawk` (P5): Tokenize via `Get-ShellTokens` (consuming `-F <sep>` / `-v <k=v>`). Reject `-f`/`--file`, `-E`/`--exec`, `-l`/`--load`, `-i`/`--include`, `-o`/`--pretty-print`, and `-D`/`--dump-variables` -> ask ("awk external script or extension flag not inspected", Tier = 'unclassified'). If any `-e <src>` / `--source[=]<src>` is present, concatenate all `-e`/`--source` values with `\n` as the program text (all positionals are data files); else take the first non-option positional after `--`. Blank `"..."` string literals and `#...\n` comments unconditionally, and blank `/.../` only when `/` is in regex-literal position (at program start, or after optional whitespace following `(, {} ; ! ~ && || ? : \n` or keywords `print`/`printf`/`return`/`in`; never blank division `4 / 2`, and never blank if `/` is unterminated on its line!). Reject `@[A-Za-z_]\w*\s*\(` ("awk indirect function call"), `\bsystem\s*\(`, `\bclose\s*\(`, `\|\&|\|\s*getline\b`, `@(?:include|load)\b`, or unparenthesized `|`/`>` at paren-depth 0 after `\bprint(?:f)?\b` (`MatchedPattern = 'awk-exec-or-write'`, Tier = 'modifying' — V4-R6, V5-R5, V5-R5b)!
  - `sed` (§6 Minor #1): Scan all option tokens before `--`; reject `-f`/`--file` (ask), and reject `-i`/`--in-place` in any option position (`sed -n -i`, `-i.bak`, `-i~`, `--in-place=.bak`, `-ni`, `-Ei`, `-si` -> Reason = `'sed -i'`, `MatchedPattern = 'sed -i'`, Tier = 'modifying'). Walk `-e`/`--expression` scripts (or first positional) with the delimiter-aware command-position scanner rejecting `e`/`w`/`W` commands and `s///...e`/`w` flags (V4-R6, V4-R6b)!

3. `CLI_Tools` & `parameter_commands` (F5, V4-M2, M5, M6):
   - Same case-insensitive domain resolution and tier-first precedence as v5, plus `"position": "global"` and `"match": "regex_outside"` in `Test-ParamRule`.

4. Inline Python AST Hook & `Get-PythonInvocation` (V2-B5, V3-B1, V3-M2, V5-B3 / P3, F8):
   - `Get-PythonInvocation($Command)` (F8, P3): Tokenizes flags strictly before the first of `-c <code>`, `-m <mod>`, `-`, `--`, or a script positional (V3-R11). Expands short bundles (`-BI` -> `B, I`; `-ic` -> `i + -c`; `-W`/`-X` consume value); sets `IsIsolated = ('I' -in InterpFlags) -or ('P' -in InterpFlags)` and `Inspect = ('i' -in InterpFlags)` (case-sensitive: lowercase `-i` = inspect, uppercase `-I` = isolated!).
   - `python -i` Guard (P3): Whenever `$inv.Inspect` is `$true`, immediately return ask (Reason = "python -i reads further code from stdin (fail-closed)", Tier = 'unclassified' — never certify Form 1 `-c` or Form 2 stdin when `-i` is set, V5-R3b!).
   - **Form 1 (`Mode == 'c'`, V2-B5, V3-B1):** Raw `-c` token must match **`^'[^'"\u2018-\u201E]*'$`** (not ending in `\'`) **OR** **`^"[^$`\\"!%\u2018-\u201E]*"$`** (`V3-R2` blocked!).

   - Isolation & cd Checks (F8, OQ2): If `$Config._compiled.safePython.RequireIsolated -and -not $inv.IsIsolated`, return ask (Tier = 'unclassified'). If `-not $inv.IsIsolated -and $script:CwdChangedInCall`, return ask (Tier = 'unclassified', V3-R14).
   - Pass `"cwd": $(if ($inv.IsIsolated) { "" } else { "$($Config._cwd)" })` in stdin JSON to `py_ast_check.py`.

5. Hardened Linux Step 2.5 (F7, F10, V3-M1, V3-M8):
   - 2.5c & 2.5e Standalone-Token Brace Rule (F7): Blank quoted spans and match standalone `{` via `(?<=^|[\s;)])\{(?=\s|$)`:
     - No match (`for i in {1..10}`, `"${VAR:-a b}"`) -> normal 2.5c handling (V3-R10 stays allow).
     - Match at end of segment (`inspect_logs() {`, `function f {`) -> header-only allow, Tier = 'read_only' (V3-R9 stays allow).
     - Match + interior content + matching `}` -> `Invoke-ClassifyEngine -Command $interior -ForceDomain 'linux' -Depth ($Ctx.Depth + 1) -AllowArbitration $false`.
     - Match + trailing content with no `}` -> `Invoke-ClassifyEngine -Command $trailing -ForceDomain 'linux' -Depth ($Ctx.Depth + 1) -AllowArbitration $false` (V2-R23 asks).
   - 2.5d (export/declare/local/readonly + set sub-rule, F10) & 2.5g (VAR=value):
     - Check every assigned variable name against `$Config._deniedEnvVarRegex` -> ask (`MatchedPattern = 'denied-env-var'`, Tier = 'modifying', V3-R5).
     - set handling (F10, V3-M8): `^set$` or `^set\s+[A-Za-z_]\w*$` -> allow (read_only); `^set\s+/a\b` -> check LHS var against `_deniedEnvVarRegex`, else allow (read_only); `^set\s+/p\b` -> ask (modifying); `^set\s+"?([A-Za-z_]\w*)=` -> check `$Matches[1]` against `_deniedEnvVarRegex` (and reject subshells), else allow (read_only).
   - 2.5h (`P8`): Reject `STDIN_PROGRAM_SINKS` U `SHELL_INTERP_WRAPPER_HEADS` U `@('iex', 'invoke-expression', 'sal', 'nal', '%')`. Stamp **`Source = 'structural'`** on **all** Step 2.5 allows (`2.5a..2.5i`) so Step 0a Branch 7 rejects them (`P8`), while keeping `Tier = 'read_only'` on deterministic 2.5a/c/d/f/g/h allows for `INV-6` reporting.

### 3.5 src/py_ast_check.py Exact Security Contract (B5-B7, V2-B4, V2-M4, V2-M6, D4, D5)

- Invocation: `<CheckerExecutablePath> -I -S -X utf8 src\py_ast_check.py`
- Input (UTF-8 stdin JSON): `{"code": "...", "cwd": "<_cwd or empty when -I/-P>", "allowed_modules": [...], "allowed_calls_extra": [...], "denied_calls": [...]}`
- Output (UTF-8 stdout single-line JSON, exit 0):
  - `{"parse_ok": true, "safe": true}`
  - `{"parse_ok": true, "safe": false, "offense": "<reason> at line <N>"}`
  - `{"parse_ok": false, "safe": false, "offense": "SyntaxError at line <N>"}`

**Pre-Pass — Transitive CWD Stdlib-Shadowing Guard (V2-M4)**

When `cwd` is non-empty (i.e. the user's `python` command did not pass `-I` or `-P`) and the AST contains `>= 1` `Import` or `ImportFrom` node:

- Scan `os.scandir(cwd)` against `sys.stdlib_module_names` (case-insensitive on Windows `os.name == 'nt'`):
  - For files: match `.py`, `.pyw`, `.pyc`, `.pyd` (extracting module stem before the first `.` so `enum.cp313-win_amd64.pyd` -> `'enum'`).
  - For directories: match `<dir>` only if `<dir>` contains `__init__.py`, `__init__.pyw`, `__init__.pyc`, or `__init__*.pyd` (namespace folders without `__init__.*` do not shadow standard packages and are skipped).
  - Any hit -> immediately return `{"parse_ok": true, "safe": false, "offense": "working directory file '<entry>' shadows stdlib module '<stem>' at line 1"}` (V2-R21!). (Residual note: `PYTHONPATH` set in an earlier command is mitigated upstream by `denied_env_vars_regex` blocking `PYTHONPATH` writes.)

**Two-Pass Validation Architecture**

- Pass 1 — Flow-Insensitive Symbol & Taint Collection (B7, V2-B4b): Walk the entire AST before checking expressions:
  - Record every `Import` / `ImportFrom` binding into `symbol_origins[name]` (a `set` of origin strings per variable name!). Reject `level > 0` and `*` imports; verify module is in `allowed_modules`.

  - Record every `FunctionDef` name in `user_funcs` (reject immediately if `decorator_list` is non-empty — B5).
  - For every `Assign` / `AnnAssign` / `AugAssign` / `NamedExpr` / `For` / `comprehension` / `With` / `ExceptHandler`:
    - Record every bound `Name` in `bound_counts[name]` and classify its RHS:
      - Literal pure container (`{}`, `[]`, `set()`, `dict()`, `list()`, `tuple()`, comprehension) -> `rhs_kind = 'local_container'`.
      - Reference to an imported module/symbol or `Attribute` on one (`P = pathlib.Path`, `m = os`) -> add resolved target (`'pathlib.Path'`, `'os'`) to `symbol_origins[name]` and mark `rhs_kind = 'symbol_alias'`.
      - Any `Call` to `type(...)` -> mark `name` in `ambiguous_tainted` (V2-B4b — blocks `t = type(p); t.replace(p, 'b')`!).
      - Anything else -> `rhs_kind = 'other'`.
    - `local_containers` rule (B7): `name` in `local_containers` iff `name` has `>= 1` binding, every binding across the entire snippet had `rhs_kind == 'local_container'`, and `name` is not in `symbol_origins` or `ambiguous_tainted`.
    - Multi-binding alias taint (B7): If `symbol_origins[name]` is non-empty AND (`name` has a non-alias binding OR `len(symbol_origins[name]) >= 2`), mark `name` in `ambiguous_tainted` -> any call/attribute on `name` fails closed!

- Pass 2 — Exhaustive Node, Reference, & Call Validation (B5-B7, V2-B4, V2-M6, D4, D5):
  - Strict Node Whitelist (M1, D4): Any `ast.AST` subclass not in this list immediately fails closed (rejects `Delete`, `Global`, `Nonlocal`, `ClassDef`, `AsyncFunctionDef`, `AsyncFor`, `AsyncWith`, `Await`, `TryStar`, `TypeAlias`, `ImportFrom *`):
    - Statements: `Module`, `Expr`, `Assign`, `AnnAssign`, `AugAssign`, `Raise` (walks `.exc` and `.cause`), `Pass`, `Break`, `Continue`, `Return`, `Assert`, `If`, `For`, `While`, `With`, `withitem`, `Try`, `ExceptHandler`, `FunctionDef` (walks `args.defaults`, `args.kw_defaults`, annotations, and `body`; `decorator_list` must be empty), `Import`, `ImportFrom`, `Match`, `match_case`.
    - Match patterns (D4): `MatchValue`, `MatchSingleton`, `MatchSequence`, `MatchMapping`, `MatchClass`, `MatchStar`, `MatchAs`, `MatchOr`.
    - Expressions: `Constant`, `Name`, `Tuple`, `List`, `Set`, `Dict`, `BinOp`, `UnaryOp`, `BoolOp`, `Compare`, `IfExp`, `Subscript`, `Slice`, `Attribute`, `JoinedStr`, `FormattedValue`, `ListComp`, `SetComp`, `DictComp`, `GeneratorExp`, `comprehension`, `Starred`, `NamedExpr`, `Lambda` (walks `args.defaults`, `args.kw_defaults`, `body`), `Yield`, `YieldFrom`, `Call`, `arguments`, `arg`, `keyword`, `alias`, plus AST context/operator token nodes (`Load`, `Store`, `Add`, `Eq`, etc.).
  - Dunder Escape Guard (V2-B4b): Any `Attribute` (or `MatchClass`) touching `attr.startswith('__')` outside `{'__name__', '__file__', '__version__', '__doc__'}` -> unsafe (`__class__`, `__bases__`, `__subclasses__`, `__globals__`, `__code__`, `__dict__`, `__mro__` are all blocked; `type(e).__name__` is allowed via `__name__`!).
  - Assignment Target Gate (V2-M6):
    - `Name(ctx=Store)` or nested `Tuple`/`List` containing `Name(ctx=Store)` and/or `Starred(value=Name(ctx=Store))` (`a, *rest = items` — V2-M6): allowed.
    - `Subscript(value=Name(id), ctx=Store)`: allowed only when `id in local_containers`.
    - All other targets (`Attribute(ctx=Store)`, chained subscripts `a[b][c] = 1`) -> unsafe.
  - Complete Reference Gate (B5, V2-B4a, V2-M6 — runs on EVERY `Name(ctx=Load)` and `Attribute(ctx=Load)` that is NOT the direct `Call.func` of an enclosing `Call`):
    1. `Name(id, ctx=Load)`: Reject if `id in ambiguous_tainted`. Allowed iff:
       - `id` is a snippet-local variable/param/target not in `symbol_origins`, OR
       - `id in user_funcs`, OR
       - `id in symbol_origins`: allowed either (a) as the direct root of an enclosing `Attribute`, OR (b) as a standalone value only when its single resolved origin is in `SAFE_CLASS_CONSTRUCTORS` (`pathlib.Path`, `pathlib.PurePath`, `pathlib.PurePosixPath`, `pathlib.PureWindowsPath`, `decimal.Decimal`, `fractions.Fraction`, `ipaddress.IPv4Address`, `ipaddress.IPv6Address`, `ipaddress.IPv4Network`, `ipaddress.IPv6Network`, `uuid.UUID`, `datetime.date`, `datetime.time`, `datetime.datetime`, `datetime.timedelta`, `collections.Counter`, `collections.deque` — preserving `isinstance(p, Path)` and `map(Path, names)`, V2-M6!), OR
       - `id in SAFE_VALUE_BUILTINS`: `abs`, `all`, `any`, `ascii`, `bin`, `bool`, `bytes`, `chr`, `dict`, `divmod`, `enumerate`, `Exception`, `ValueError`, `KeyError`, `RuntimeError`, `TypeError`, `AssertionError`, `float,`, `frozenset`, `hash`, `hex`, `int`, `isinstance`, `issubclass`, `len`, `list`, `max`, `min`, `oct`, `ord`, `pow`, `print`, `range`, `repr`, `reversed`, `round`, `set`, `slice`, `sorted`, `str`, `sum`, `tuple`, `zip`, `True`, `False`, `None` *(`open`, `type`, `getattr`, `exec`, `eval`, `compile`, `__import__`, `globals`, `locals`, `vars`, `input`, `breakpoint`, `exit`, `quit` are **excluded**!`).

2. `Attribute(ctx=Load)` rooted at `symbol_origins` (not direct `Call.func` — F11):
   - Resolve full dotted path (`sys.platform`, `sys.version_info.major`, `os.remove`, `sys.modules`):
   - Module-data longest-prefix rule (V3-M6, F11): If a strict prefix of the chain is in `DATA_ATTR_ALLOWLIST` (e.g. `sys.version_info` in `sys.version_info.major`, or `sys.stdout` in `sys.stdout.encoding`), evaluate every remaining `.attr` suffix under Rule 3 (`SAFE_DATA_ATTR_NAMES` ∪ `PURE_BOUND_STR_METHODS`)!
   - Otherwise the full dotted path must be in:
     - DATA_ATTR_ALLOWLIST: `os.{sep, altsep, extsep, pathsep, linesep, devnull, name, environ}`, `sys.{version, version_info, platform, executable, prefix, base_prefix, exec_prefix, path, argv, maxsize, byteorder, stdin, stdout, stderr}`, `math.{pi, e, tau, inf, nan}`, `string.{ascii_letters, ascii_lowercase, ascii_uppercase, digits, hexdigits, octdigits, punctuation, printable, whitespace}`, `re.{I, IGNORECASE, M, MULTILINE, S, DOTALL, X, VERBOSE, A, ASCII}`, `datetime.{MINYEAR, MAXYEAR, UTC}`, `datetime.timezone.utc`, `stat.{S_ISDIR, S_ISREG, S_ISLNK}` (`sys.modules` is never allowed!), OR
     - PURE_FIRSTCLASS_CALLABLES: `os.path.{basename, dirname, normpath, normcase, splitext, isabs}`, `str.{lower, upper, strip, lstrip, rstrip, splitlines}`, `json.loads`.

3. `Attribute(value, attr, ctx=Load)` NOT rooted at `symbol_origins` (instance/call-result/data-prefix attribute value — V2-B4a, F11):
   - Allowed only if `attr` in `SAFE_DATA_ATTR_NAMES` ∪ `PURE_BOUND_STR_METHODS`:
     - SAFE_DATA_ATTR_NAMES (non-callable read-only properties): `__name__`, `__file__`, `__version__`, `__doc__`, `name`, `stem`, `suffix`, `suffixes`, `parent`, `parents`, `parts`, `anchor`, `drive`, `root`, `st_size`, `st_mtime`, `st_mtime_ns`, `st_ctime`, `st_atime`, `st_mode`, `st_ino`, `st_dev`, `st_nlink`, `real`, `imag`, `numerator`, `denominator`, `year`, `month`, `day`, `hour`, `minute`, `second`, `microsecond`, `tzinfo`, `days`, `seconds`, `microseconds`, `major`, `minor`, `micro`, `releaselevel`, `serial`, `encoding`, `errors`, `closed`, `line_buffering`, `args`, `code`, `errno`, `strerror`, `filename`, `lineno`, `col_offset`, `end_lineno`, `end_col_offset`, `msg`, `text`, `pos`, `endpos`, `lastindex`, `lastgroup`, `re`, `string`, `tag`, `attrib`, `tail`, `scheme`, `netloc`, `path`, `params`, `query`, `fragment`, `hostname`, `port`, `username`, `version`, `hex`, `urn`, `int`, `bytes`, `is_private`, `is_loopback`, `is_global`, `is_multicast`.
     - PURE_BOUND_STR_METHODS: `lower`, `upper`, `strip`, `lstrip`, `rstrip`, `splitlines`.
   - All other bound methods as uncalled values (`.write_text`, `.write_bytes`, `.unlink`, `.rmdir`, `.mkdir`, `.rename`, `.replace`, `.copy`, `.open`, `.kill`, `.pop`, `.append`, etc.) -> unsafe (bound method or unallowlisted attribute '.write_text' used as value at line N — blocks V2-R10, V2-R11!).

- Call Gate (B5-B7, V2-B4b, V2-B4c, M7, D5):
  1. Call.func Shape: Must be `ast.Name` or `ast.Attribute`; otherwise -> unsafe.
  2. Deny check: Check `denied_calls` -> unsafe.
  3. Direct `Name(id)` call:
     - Reject if `id in ambiguous_tainted`.
     - If `id in user_funcs` -> allowed.
     - If `id in symbol_origins` -> resolve single origin and evaluate Step 4.
     - If `id == 'open'` (D5): `len(args) <= 2`, no `*args`/`**kwargs`, `kw.arg in {'mode', 'encoding', 'errors', 'newline'}`, `mode` (`args[1]` or kw `'mode'`, default `'r'`) in `{'r', 'rt', 'rb'}`.
     - If `id == 'type'` (V2-B4b): allowed only when `len(args) == 1`, `len(keywords) == 0`, and this `Call` node is the direct `.value` of an enclosing `Attribute(attr='__name__', ctx=Load)` (`type(e).__name__`); any other `type(...)` call (`t = type(p)`, `type(p).replace(...)`, 3-arg `type(...)`) -> unsafe (V2-R12!).
     - Else `id` must be in `SAFE_VALUE_BUILTINS` + `{'callable', 'dir', 'filter', 'format', 'hasattr', 'id', 'iter', 'map', 'next'}` (for `iter(...)`, require `len(args) == 1` so 2-arg callable-sentinel `iter(fn, sentinel)` is blocked!).
  4. Qualified Module / Class Call (Zero M.* Wildcards + Module-Data Prefix Rule — B6, M7, F11):
     - Triggered when an `Attribute` chain `root.a[.b...]` starts at `root in symbol_origins` (blocking `ambiguous_tainted`).

- Module-data prefix delegation (F11): If a prefix `root.a` (or `root.a.b`) resolves to an entry in `DATA_ATTR_ALLOWLIST` (e.g. `sys.platform` in `sys.platform.startswith('win')`, `sys.version` in `sys.version.split()`, `os.sep` in `os.sep.join(parts)` — V3-R13), validate any intermediate `.attr` via `SAFE_DATA_ATTR_NAMES` and delegate the final `.method(...)` call to Step 5 (Instance Method Gate)!
- Otherwise resolve `root` via `symbol_origins[root]` to build exact canonical key (`from pathlib import Path; Path.home()` -> `'pathlib.Path.home'`; `P = Path; P.replace(...)` -> `'pathlib.Path.replace'` -> rejected!; `os.path.os.system` -> `'os.path.os.system'` -> rejected!).
- Must match `allowed_calls_extra` or `QUALIFIED_CALL_ALLOWLIST` (exact frozen set; unit-tested to contain zero `types.ModuleType` values):
  - ast: parse, walk, dump, literal_eval, get_docstring, unparse
  - base64: b64encode, b64decode, urlsafe_b64encode, urlsafe_b64decode, b16encode, b16decode, b32encode, b32decode
  - binascii: hexlify, unhexlify, b2a_base64, a2b_base64, crc32
  - bisect: bisect, bisect_left, bisect_right
  - collections: Counter, defaultdict, deque, OrderedDict, namedtuple
  - copy: copy, deepcopy
  - csv: reader, DictReader
  - datetime: date, time, datetime, timedelta, timezone, datetime.{now, utcnow, fromisoformat, fromtimestamp, strptime, combine}, date.{today, fromisoformat, fromtimestamp}
  - decimal: Decimal
  - difflib: unified_diff, context_diff, ndiff, get_close_matches, SequenceMatcher
  - fnmatch: fnmatch, fnmatchcase, filter, translate
  - fractions: Fraction
  - functools: reduce, cmp_to_key (no partial!)
  - glob: glob, iglob, escape
  - gzip: decompress (no gzip.open!)
  - hashlib: md5, sha1, sha224, sha256, sha384, sha512, blake2b, blake2s, new, file_digest
  - hmac: new, digest, compare_digest
  - html: escape, unescape
  - importlib.metadata: version, distribution, distributions, metadata, files, entry_points, packages_distributions
  - io: StringIO, BytesIO
  - ipaddress: ip_address, ip_network, ip_interface, IPv4Address, IPv6Address, IPv4Network, IPv6Network
  - itertools: chain, islice, groupby, product, permutations, combinations, combinations_with_replacement, repeat, count, cycle, takewhile, dropwhile, filterfalse, compress, zip_longest, batched, pairwise, starmap, accumulate
  - json: loads, load, dumps (kwargs checked via Reference Gate)
  - math: ceil, floor, trunc, fabs, factorial, fmod, frexp, fsum, gcd, lcm, isclose, isfinite, isinf, isnan, isqrt, ldexp, modf, prod, remainder, exp, log, log2, log10, pow, sqrt, sin, cos, tan, asin, acos, atan, atan2, degrees, radians, hypot
  - ntpath / posixpath / os.path: abspath, basename, commonpath, commonprefix, dirname, exists, expanduser, expandvars, getatime, getctime, getmtime, getsize, isabs, isdir, isfile, islink, ismount, join, lexists, normcase, normpath, realpath, relpath, samefile, split, splitdrive, splitext, splitroot
  - operator: add, sub, mul, truediv, floordiv, mod, pow, neg, pos, abs, eq, ne, lt, le, gt, ge, not_, truth, and_, or_, xor, index, itemgetter (never call, methodcaller, attrgetter!)
  - os: getcwd, listdir, walk, scandir, stat, lstat, fspath, getenv, cpu_count
  - os.environ: get, keys, values, items, copy
  - pathlib: Path, PurePath, PurePosixPath, PureWindowsPath, Path.home, Path.cwd, PurePath.joinpath
  - platform: system, release, version, machine, platform, python_version, python_implementation, node (subprocess-spawning architecture/uname/processor excluded)
  - pprint: pprint, pformat

  - re: compile, search, match, fullmatch, findall, finditer, split, sub, subn, escape
  - shlex: split, join, quote
  - shutil: which, get_terminal_size
  - struct: pack, unpack, unpack_from, calcsize, iter_unpack, Struct
  - sys: exit, getsizeof, getdefaultencoding, getfilesystemencoding + sys.stdout.reconfigure, sys.stderr.reconfigure
  - textwrap: wrap, fill, dedent, indent, shorten
  - time: time, time_ns, monotonic, monotonic_ns, perf_counter, perf_counter_ns, gmtime, localtime, strftime, strptime, asctime, ctime
  - tomllib: loads, load
  - unicodedata: normalize, name, lookup, category
  - urllib.parse: urlparse, urlsplit, urlunparse, urlunsplit, urljoin, parse_qs, parse_qsl, urlencode, quote, quote_plus, unquote, unquote_plus
  - uuid: UUID, uuid4, uuid5, uuid3 (uuid1 excluded)
  - xml.etree.ElementTree: fromstring, parse, tostring, ElementTree
  - zlib: decompress, crc32, adler32

5. Instance Method Gate (`expr.method(...)` where expr is NOT in `symbol_origins` / `ambiguous_tainted` — B7, V2-B4c, D5):
   - Receiver guard: Reject if expr contains any `type(...)` call or `sys.modules`.
   - `.copy()` arity rule: `len(args) == 0` and `len(keywords) == 0` and no `*args`/`**kwargs`.
   - `.replace()` arity rule: `2 <= len(args) <= 3` and `len(keywords) == 0` and no `*args`.
   - `.open()` mode rule: `len(args) <= 1`, no `*args`/`**kwargs`, `kw.arg in {'mode', 'encoding', 'errors', 'newline'}`, `mode` (`args[0]` or kw `'mode'`, default `'r'`) in `{'r', 'rt', 'rb'}`.
   - Local-container mutators (`append`, `extend`, `insert`, `pop`, `sort`, `reverse`, `update`, `add`, `discard`, `clear`): Allowed only when expr is `Name(id)` with `id in local_containers`.
   - Verbatim SAFE_INSTANCE_METHODS (V2-B4c — excludes `.copy`/`.replace`/`.open` handled above, and excludes Python 3.14 `Path.copy_into`/`move`/`move_into`):
     - String/bytes: split, rsplit, splitlines, strip, lstrip, rstrip, startswith, endswith, lower, upper, casefold, title, capitalize, swapcase, find, rfind, index, rindex, count, join, encode, decode, format, format_map, partition, rpartition, removeprefix, removesuffix, zfill, ljust, rjust, center, expandtabs, isalnum, isalpha, isascii, isdecimal, isdigit, isidentifier, islower, isnumeric, isprintable, isspace, istitle, isupper, hex, translate, maketrans
     - Dict/set/tuple reads: get, keys, values, items, issubset, issuperset, isdisjoint, union, intersection, difference, symmetric_difference
     - Regex match/pattern: group, groups, groupdict, start, end, span, match, search, fullmatch, findall, finditer, sub, subn (for `.sub`/`.subn`, repl arg passes Reference Gate so callable `os.remove` is blocked!)
     - Path/DirEntry/IO stream reads: read_text, read_bytes, read, readline, readlines, exists, is_file, is_dir, is_symlink, is_absolute, is_relative_to, glob, rglob, iterdir, resolve, absolute, expanduser, stat, lstat, with_name, with_stem, with_suffix, as_posix, as_uri, joinpath, relative_to, getvalue, seek, tell, close
     - Datetime/ElementTree/Hash: isoformat, strftime, timestamp, total_seconds, astimezone, date, time, utcoffset, findtext, iter, itertext, hexdigest, digest.

## 4. Staged Red/Green TDD Implementation Slices (§5.13 — F1-F12)

Per `CLAUDE.md`, every slice follows strict RED -> GREEN -> REFACTOR using isolated fixture `config.json` files under `test/config/ast-cli-python/`, registered twice in `src\Run-AllTests.ps1` (powershell.exe 5.1 and pwsh 7):

1. Slice 0 — Baseline Capture (D1):
   - Run `src\Run-AllTests.ps1` under both powershell.exe 5.1 and pwsh 7 on starting HEAD (6b85d4c +) and record exact baseline check count in `PROGRESS.md`.

2. Slice 0.5 — `src\TestRunner.ps1` Assertion Attributes + Meta-Tests (F12, V3-M4):
   - Add `reason-not-contains`, `subresult-count` (excluding `redirection-target`), `subresult-no-tier` (`;`-separated; `(empty)` = `''`), `subresult-matched-pattern`, and `runtime="pwsh7|ps51"` to `src\TestRunner.ps1`.
   - Prove each new attribute catches failures via a dedicated red/green meta-test XML (`test\config\ast-cli-python\meta-runner-checks.xml`).

3. Slice 1a — Dual-View Tokenization & Non-Leading Lone & (F1, V3-B1, V4-M1):
   - Implement `Split-BashTopLevel` (with non-leading `&` separator rule V4-M1), `Get-CommandViews`, smart-quote awareness (`U+2018..U+201E`) on legacy splitters, `<(...)` / `>(...)` + paired bash backtick extraction in `Split-SubshellCommands`, and PS `CommandAst` union in `Classifier.ps1`.
   - **RED -> GREEN:** V3-R1 (U+2019 smart quotes hiding `Remove-Item`), V3-R15 (PS `` `' `` backtick escape), V3-R16 (bash `\'` escape), V3-R17 (lone `&` in `git status & rm -rf ...` and `git log -1 & Remove-Item ...`), plus non-interference pins V3-R18 (`2>&1`, `&>`, `&&`, `find ... {} \;`, `awk '{print $1}'`) and **`V4-R3`** (`& 'C:\git\cc\pre-tool-use-hook\src\Run-AllTests.ps1' -Filter x` stays `trusted_program` with `subresult-count="1"`, `& 'C:\tools\x.exe' --version`, `. .\script.ps1`).
   - **Corpus measurement (OQ1, Review-v4 §3):** Replay baseline suites (0 regressions required) + 2026-12-01..17 December corpus (excluding `2026-12-18*` live review-probe logs; `<= 2%` new asks on read-only commands before narrowing PS union).

4. Slice 1b — `Invoke-ClassifyEngine` Zero-Diff Refactor + `$Ctx` at Step 0a + All-Stdin Gate, Wrapper Inheritance, Remote Peeling, & `P8` Fallback (F2, F3, F9, P2, P3, P6, P8):
   - Step 1 (pure refactor): Extract `Invoke-ClassifyEngine` in `Classifier.ps1`; verify zero diffs across the entire Slice 0 baseline before adding gate logic.
   - Step 2 (gate, inheritance, remote peeling, & `P8`): Add `New-ResolveContext` (`HasStdinSource` covering pipes, `<<`, `<<<`, and `<`), automated `-Ctx` forwarding source-scan test, Step 0a Stdin-Consumer Gate (with script-operand check first P2, `--NoExit`/`-noe` P3, wrapper stdin inheritance P3, ssh/docker exec/kubectl exec remote-sink peeling P6, and `STDIN_PROGRAM_SINKS` + `Source = 'structural'` rejection in Branch 7 `P8`), expanded `DATA_STDIN_CONSUMERS` (F9), and arbitration lockout (V2-B1, V4-B2).
   - RED -> GREEN: R10-R14, V2-R1..V2-R8, V3-R3, V3-R8, V3-R12, V4-R1, V4-R2, V4-R2b, V5-R2 (`'echo hi' | bash ./evil.sh`, `'x' | sh /dev/stdin -> ask`), V5-R3 & V5-R3c/V5-R3d (`pwsh --noexit -Command 'Get-Date'`, `Get-Content .\evil.sh | bash -c bash`, `Get-Content .\evil.ps1 | pwsh -NoProfile -Command 'pwsh -NoProfile -' -> ask`; `Get-Content a.txt | bash -c 'wc -l'`, `'x' | pwsh -NoProfile -Command 'Get-Date' -> allow`), V5-R6 & V5-R6b (`'rm -rf ~/x' | ssh prod-host -> ask with IsRemote`; `ssh prod-host 'bash -s' <<'EOF'\nls -la; uname -a\nEOF` and `'uptime' | ssh prod-host -> allow`), **`V6-R1..V6-R5`** (`'clean' | diskpart`, `'process call create calc' | wmic`, `'advfirewall set allprofiles state off' | netsh`, `echo '!calc' | dc`, `echo 'puts [exec calc]' | tclsh`, `echo 'system("calc")' | irb`, `echo 'ls' | at now`, `'C:\Windows\win.ini' | Clear-Content` -> ask; `Get-content a.txt | Select-String foo` ->  allow), and trusted-interpreter stdin (`'println(1)' | groovy.bat -> ask`).

5. Slice 1c — Provider-Cmdlet Gate (P1), pwsh Positional Scripts (P2), xargs (P4), awk/sed (P5), ForEach-Object Binder, -lc Bundles, Brace Rule, Test-SafeAst, & Env/set (F4, F6, F7, F10):
   - Implement provider-path cmdlet write gate (P1), pwsh/powershell positional script rule (P2), StaticParameterBinder MemberName gate (F4), Expand-CommandWrapper (xargs replace-string & appended-interpreter taint P4 + ArgsFromStdin editable_delete guard) + closed-option -lc bundles (V4-M3), hardened Test-AwkSedSafety (`-e`/`-E`, `@f()`, regex-position/blanking, `sed -n -i` — P5), standalone-`{` brace rule (F7), hardened Test-SafeAst, Get-ParenGroupContents fix, and unified denied_env_vars_regex + Linux-path set (F10).
   - RED -> GREEN: R1-R9, R15-R18, R34, V2-R9, V2-R17..V2-R20, V2-R22, V2-R23, V3-R4, V3-R5, V3-R7, V3-R9, V3-R10, V3-R19, V4-R2 (`bash <(echo ...)`), V4-R5, V4-R5b, V4-R6, V4-R6b, V5-R1 & V5-R1b (`Set-Content function:Get-Date ...; Get-Date`, `Set-Content env:GIT_PAGER calc`, `sc 'Microsoft.PowerShell.Core\Function::Get-Date' 'x' -> ask`; `Set-Content env:PYTHONDONTWRITEBYTECODE 1`, `Set-Content .\out.txt 'x' -> unchanged`), V5-R2b & V5-R2c (`pwsh -NoProfile .\evil.ps1`, `'Get-Date' | pwsh -NoProfile .\evil.ps1 -> ask; pwsh -NoProfile -ep Bypass -File .\src\Run-AllTests.ps1 -> trusted_program`), V5-R4 & V5-R4b (`echo calc | xargs -I{} {}`, `echo 'rm -rf /etc/nginx' | xargs -I{} bash -c '{}'`, `echo evil.sh | xargs sh -> ask; cat files.txt | xargs -n1 wc -l -> allow`), V5-R5 & V5-R5b (`awk -e 'BEGIN{system(...)}'`, `awk 'BEGIN{f="sys""tem";@f("calc");}'`, `awk 'BEGIN{n = 4 / 2; system("calc"); m = 9 / 3}'`, `awk -E prog.awk`, `sed -n -i 's/a/b/' f`, `bash --rcfile C:\temp\evil.sh -ic 'ls' -> ask; awk '$1 ~ /err/ {print $2 / 2}' f`, `awk -e '{print $1}' f -> allow`), and 2026-12-01..17 Chef/PS read-only corpus (`0` unlabeled/unclassified).

6. Slice 2 — `commands.CLI_Tools` Engine, `"position": "global"`, & `"regex_outside"` Match Mode (F5, V4-M2, P7, M5, M6):
   - 5-section `commands` fixture, `"match": "regex" | "regex_outside"` + `"position": "global"` + pre-subcommand `global_value_flags` (omitting `--exec-path` P7) + `"case_sensitive_param"` + multi-value `_globalCaseValues` / `_caseValues` in `ConfigLoader`/`Resolver` (V4-M2), `CLI_Tools` vs `Linux` tier-precedence test (M5), R33, V4-R4, V4-R4b, V5-R7 & V5-R7b (`git --exec-path=C:\temp\evil fetch origin -> ask; git --exec-path and git --exec-path log -1 -> allow`), and full legacy fixture compatibility (M6).

7. Slice 3 — `src/py_ast_check.py` + `Get-PythonInvocation` (`-i` Guard P3) + Module-Data Prefix Rule (F8, F11, V2-B4, V2-B5):
   - `test_py_ast_check.py` (`python -I -m unittest`, including zero-`ModuleType` assertion) + `$script:PyAstCheckOverride` mock seam + real `python-3.13.1-embed-amd64` integration tests.
   - RED -> GREEN: R19-R31, V2-R10..V2-R14, V2-R21, V3-R2, V3-R11, V3-R13, V3-R14, V5-R3b (`"import os; os.system('calc')" | python -i -c "print(1)"` and `python -ic "print(1)" -> ask, never inline AST certified`), plus 2026-12-01..17 inline-Python corpus replay measurement (M7).

8. Slice 4 — Root `config.json` & `config.local.json` Migration + `git -c` & `--exec-path` Rules + Live Fixture Sync (F5, F6, P7, D9):
   - Back up `config.local.json` (D9), migrate `config.json` and `config.local.json` (including `git -c "regex_outside"` allowlist F5, `git --exec-path` modifying rule P7, narrowed `^bash$`/`^sh$`/`^env$` F6, `^Invoke-Expression\b`/`^iex\b`/`Set-Alias`), verify full suite green before and after `Sync-Fixtures.ps1`, verify R32, V2-R15, V2-R16, V3-R6, V5-R7, V5-R7b, validate configs via `src\Test-Config.ps1`, and apply §9 delta to `CURRENT-DESIGN.md` + `PROGRESS.md`.

## 5. Acceptance Criteria

1. `test/config/ast-cli-python/Run-Tests.ps1` passes 100% under both powershell.exe 5.1 and pwsh 7 (covering meta-tests, `-Ctx` source-scan check, `test_py_ast_check.py`, R1-R34, V2-R1..V2-R23, V3-R1..V3-R19, V4-R1..V4-R6b, V5-R1..V5-R7b, and V6-R1..V6-R5).
2. `src/Run-AllTests.ps1` passes 100% with zero regressions against the Slice 0 baseline (both pre-sync and post-sync of `test/config/live/config.json`).
3. Both `config.json` and backed-up/migrated `config.local.json` pass `Load-Config` and `src\Test-Config.ps1`, closing every live false-allow class while eliminating the December `unlabeled`/`unclassified` heredoc and `if/foreach/[pscustomobject]` noise.
