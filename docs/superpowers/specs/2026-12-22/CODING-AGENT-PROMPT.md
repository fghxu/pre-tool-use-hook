# Coding Agent Prompt - Overnight Bash AST Implementation

You are an autonomous coding agent working overnight in the current repository
checkout (run from the repo root; this branch is `linux_ast`). Implement the approved bash AST design and make the
committed RED TDD suite green, slice by slice. Do not re-design, do not ask
questions, and do not stop early. Record progress in `reporting.md` every hour
(see "Hourly reporting" below).

## Read first (in this order)

1. `docs/superpowers/specs/2026-12-22/bash-ast-linux-design.md` - the source of
   truth for every decision D-1 to D-12, sections 8.1 to 8.12, sections 9 to 17.
2. `docs/superpowers/specs/2026-12-22/bash-ast-linux-parsing-spec.md` - the
   implementation contract, slice order S0 to S7, and the numbered test cases.
3. `CLAUDE.md` - project rules (red/green TDD, fixture configs only, no
   WebSearch / no general WebFetch, Windows paths).
4. `test/config/bash-ast/Run-Tests.ps1` and every file under
   `test/config/bash-ast/` - the RED suite you must satisfy.
5. `PROGRESS.md` - the project's slice-by-slice record; append a record for each
   slice you finish (counts, red output summary, green output summary).

## Committed RED suite (do not weaken it)

The test suite was written in advance as the implementation contract:

- `test/config/bash-ast/config.json` - main fixture (classifier ast, log_both
  true, strict arithmetic, pre-S6 tiers plus the ssh entry). Variants:
  `config.arith-lenient.json`, `config.native-standard.json`,
  `config.native-both.json`, `config.native-legacy.json`,
  `config.drilldown-bash.json`, `config.drilldown-off.json`,
  `config.drilldown-pwsh-only.json`, `config.meta.json`, `config.s6.json`,
  `config.unavail-*.json`, `config.timeout-small.json`,
  `config.version-mismatch.json`, `config.bad-*.json`, etc.
- `test/config/bash-ast/meta-runner-checks.xml` - S0 TestRunner meta cases.
  Expected per runtime: Total=10 Passed=5 Failed=5; failed set must be
  META-S0-02, -03, -05, -07, -09.
- `test/config/bash-ast/config-validation.xml` - config schema cases for S1,
  S2, S5, S6.
- `test/config/bash-ast/test-cases.s2.xml` - S2 outer-shell resolution.
- `test/config/bash-ast/test-cases.s3-direct.xml` - S3 direct bash cases
  (includes S3.5, S3.8, S3.9 and extra edge cases).
- `test/config/bash-ast/test-cases.s3-ssh.xml` - S3 remote ssh/docker cases.
- `test/config/bash-ast/test-cases.s3-dual.xml` - S3 dual-run decision/assertions.
- `test/config/bash-ast/test-cases.s3-arith-lenient.xml` - arithmetic_values
  lenient variant.
- `test/config/bash-ast/test-cases.s4-both.xml`,
  `test-cases.s4-standard.xml`, `test-cases.s4-strict.xml` - S4 PowerShell to
  bash bridging and ssh wrapper.
- `test/config/bash-ast/test-cases.s5-drilldown.xml`, `test-cases.s5-off.xml`,
  `test-cases.s5-pwsh-only.xml` - S5 script drilldown bash runner.
- `test/config/bash-ast/test-cases.s6.xml` - S6 write_path and command rules.
- `test/config/bash-ast/test_bash_ast.py` + `golden/BA-S1-*.json` - Python
  sidecar contract tests (projection schema documented at the top of the file:
`*_contains`, `*_not_contains`, `*_count`, arithmetic operands as
`{type, value}`, and `redirects[].fd` as an integer or null - never a string).
- `test/config/bash-ast/argv-golden/BA-S4-G01..G06.json` - real native argument
  lists captured from powershell.exe 5.1 (legacy) and pwsh 7 (standard) by
  `Capture-NativeArgv.ps1`. `Get-NativeArgv` must reproduce these lists exactly.
  Note: these lists are the arguments AFTER the command head (`ssh`/`docker`),
  i.e. `Get-NativeArgv.Argv` corresponds to `CommandElements[1..]` and does not
  include the head word.
- `test/config/bash-ast/scripts/*.sh` - S5 fixture scripts. Run S5 XML with
  `-Cwd test/config/bash-ast`.

Do not edit test expectations merely to pass. If a test is genuinely wrong
against the design/spec, record the exact reason in `reporting.md` and
`PROGRESS.md`, make the smallest correction (prefer adding a note/pin), and
continue. Never delete cases or weaken attributes.

## Required workflow (strict red -> green -> refactor per slice)

For every slice S0 through S7:

1. RED: run the slice command and save the failure summary in `reporting.md`
   and `PROGRESS.md`.
2. GREEN: implement the production code until every check of the slice passes
   under `powershell.exe` 5.1 AND `pwsh` 7.
3. REFACTOR: clean up with the slice still green.
4. Run the regression net `src/Run-AllTests.ps1` under BOTH runtimes and keep
   no REGRESSION.
5. Commit the slice (message describing the slice) with:
   `Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>`

Slice commands:

```
pwsh -NoProfile -File test/config/bash-ast/Run-Tests.ps1 -Slice S0
pwsh -NoProfile -File test/config/bash-ast/Run-Tests.ps1 -Slice S1 -BashAstPython <venv python>
...
pwsh -NoProfile -File test/config/bash-ast/Run-Tests.ps1 -Slice S7
```

The suite runner resolves the Python executable in this order:
1. `-BashAstPython`
2. environment variable `PRETOOLHOOK_TEST_BASHAST_PYTHON`
3. `$HOME/.pretoolhook/venv-bash-ast` (Windows `Scripts\python.exe`, POSIX
   `bin/python`)

If none is configured, Python-dependent checks FAIL with the exact message
`bash-ast test python not configured`. They must never be skipped. Never use
the live repository `config.json` or `config.local.json` as test input; the
runner copies fixture configs to a temporary folder.

## Environment setup for the sidecar

Implement `src/Install-BashAst.ps1` and `tools/bash-ast/requirements.lock` per
design Section 8.11 and spec S1. Once available, install the dedicated venv:

```
pwsh -NoProfile -File src/Install-BashAst.ps1 -VenvPath "$HOME\.pretoolhook\venv-bash-ast"
```

Then export/use that path with `-BashAstPython`. If `pip` cannot reach the index
in this environment, record it in `reporting.md`, implement all code that does
not require execution of the sidecar, and keep retrying at slice boundaries;
never silently skip Python cases. Do not print or store secrets.

## Slice content summary (details are in the spec)

- **S0** - `src/TestRunner.ps1`: per-case `host-os`, `ide`, `outer-shell`,
  `bash-classifier` attributes; new assertions `subresult-origin`,
  `subresult-display-contains`, `ast-decision`, `legacy-decision`,
  `shell-source`; script-scope seams `$script:HostOsOverride`,
  `$script:OuterShellOverride`, `$script:BashAstOverride` reset before every
  case; default IDE ClaudeCode; invalid host-os reported as test error;
  warning when falling back to repo-root config. Add the pinned `bash_ast`
  block (`classifier: legacy`, `log_both: false`, plus `_comment_bash_ast`) at
  top level of every existing `config*.json` in the S0.6 rule (all suites
  except `bash-ast`, `workspace-roots`, `approval-interface-probe`; discover
  the list dynamically - this checkout has 87 files, another checkout may have
  more). Update `test/config/live/Sync-Fixtures.ps1` to keep the pin.
  Register the bash-ast suite ONCE in `src/Run-AllTests.ps1`.
- **S1** - `src/bash_ast.py` (newline-delimited JSON sidecar, protocol 1,
  `{"op":"hello"}`, parse request/answer, all section 8.2 field rules,
  grammar-gap register G1-G6, limits, robust error answers); `golden/` contract
  tests green; `tools/bash-ast/requirements.lock`; `src/Install-BashAst.ps1`;
  `src/ConfigLoader.ps1` `bash_ast` validation/defaults/compiled
  `_compiled.bashAst` (absent block => legacy/log_both false; present block =>
  missing keys take defaults, including arithmetic_values strict).
- **S2** - `Get-IdeDetection` (`@{IDE; Decisive}`), `Resolve-OuterShell`
  (`@{Shell; Source; RuleIndex}`), `shell_resolution` schema with built-in
  default table when rules/default missing; Hook.ps1 detection before
  canonicalisation; OuterShell/ShellSource on classify result; record/log
  fields `outer_shell` and `shell_source`.
- **S3** - `src/BashAst.ps1` (session lifecycle, wall-clock budget,
  `$script:BashAstOverride` seam, `Get-BashAst`, `BashFrontEnd`, working-folder
  tracker), `Expand-BashInvocation` and AST-mode `Resolve-Command`, path
  normalization and shared fixes (Section 9.3 items 1-3), redirect policy,
  D-7, D-10, function/arithmetic/name rules (8.4.1-8.4.8), dual run with
  per-pass state reset, tier stamping, inline Python M5, `BashAstLog` on the
  result, record `bash_ast` block, `BASH-AST-DIFF` text log line, sidecar
  failure mapping (`bash parser unavailable`, on_unavailable ask/legacy,
  syntax never falls back, version cross-check with tree-sitter.json, request
  timeout, no sidecar start for pure PowerShell).
- **S4** - `Get-NativeArgv` (exact standard/legacy lists, reject `--%` and
  splatting), PowerShell outer-shell integration, ssh option/getopt/-o forms,
  RemoteCommand, ProxyCommand/LocalCommand/KnownHostsCommand rules, safe
  dynamic options, `-F`/`-E`, golden argv lists, cross-shell pwsh -Command.
- **S5** - `script_drilldown.runners` accepts `bash`; script matcher, producer
  rule (Get-Content/gc/cat/type single literal path), shell operand order,
  `--rcfile`/`--init-file`, quoted heredoc bodies and stdin files, reason
  templates, recursive/too-large/missing/encoding line numbers.
- **S6** - `write_path` rule kind (D-8, discard targets, NUL only local
  Windows, `-` not discard except `dash_is_stdout`, no-value ask, editable_path
  tier, `decision` stamped `modifying`), parameter parsing changes 8.9.1
  (whole-word options, `double_dash_ends_options`, `/` paths, `-Argv`),
  Section 15 command rules (history, curl/find/sort/git, denied env vars
  PAGER/BASH_ENV/ENV/PROMPT_COMMAND/PS4/CDPATH, Linux path/grep variants,
  ssh entry, ssh-keygen/nc/splunk allowlists), mirror the additions into
  repo-root `config.json` and keep `config.s6.json` fixture in sync,
  `Simulate-Hook.ps1 -OuterShell/-DisableLlm`. If corpus files exist
  (`C:\temp\logs\prehook\ssh.txt`, Linux logs), replay per spec S6.5; otherwise
  record their absence in `reporting.md` and `PROGRESS.md`.
- **S7** - switch shipped `config.json` `bash_ast.classifier` to `ast`; switch
  existing suite fixtures from pinned legacy to ast one by one after
  re-checking expectations; list every changed expectation with its reason in
  `PROGRESS.md`; update `docs/superpowers/CURRENT-DESIGN.md`; verify release
  criteria. Do not modify the user's `config.local.json`. Leave legacy code in
  place (retirement is a later commit).

## Hourly reporting (MANDATORY)

While working, check the wall clock (`Get-Date`) between tool calls. At least
once every 60 minutes, append a new section to `reporting.md` at the repo root
using this exact shape:

```
## YYYY-MM-DD HH:MM (local) - Hour N
- Achieved in the past hour:
- Currently working on:
- Tests / checks (slice, runtime, passed/failed counts):
- Potential issues / blockers:
- Next hour plan:
```

Append (never overwrite) previous entries. Also write an entry at the start of
the session and after every slice completion, even if less than an hour passed.
Keep working without waiting for user input between hourly entries.

## Rules that must hold

- Work only in the current repository checkout; use Windows paths with
  backslashes when on Windows.
- Do not modify unrelated untracked files (`.grill/`, `temp/`, `test.ps1`,
  `config.local*` backups). Do not touch `config.local.json`.
- Keep every `.ps1` file pure ASCII (powershell.exe 5.1 misreads Unicode
  punctuation). Keep sidecar output valid UTF-8 JSON.
- Never use WebSearch; do not use WebFetch for general pages.
- Every fixture config used by a test must live in the test folder (never the
  live root config). New tests follow the existing suite's `config*.json`
  pattern.
- Fail closed on every ambiguous parse/expansion/name/arithmetic/grammar gap.
- If blocked, pick the documented design behaviour, record the decision and
  evidence in `reporting.md` and `PROGRESS.md`, and continue with the next
  independent item. Only stop when all slices are green (or truly blocked on
  an external dependency, with the blocker recorded).

## Definition of done

1. `test/config/bash-ast/Run-Tests.ps1` passes every slice S0-S7 under both
   `powershell.exe` 5.1 and `pwsh` 7 (Python checks pass with the installed
   venv), or any remaining external blocker is explicitly recorded.
2. `src/Run-AllTests.ps1` shows no REGRESSION under both runtimes and the
   bash-ast suite is registered once.
3. `PROGRESS.md` has a slice entry with check counts and evidence for each
   slice; `reporting.md` has hourly entries through the session.
4. Changes are committed slice by slice with the required Co-authored-by
   trailer.
