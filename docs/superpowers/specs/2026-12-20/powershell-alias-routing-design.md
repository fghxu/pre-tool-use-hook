## 1. Problem

`ForEach-Object { ... }` and `Where-Object { ... }` are allowed, but the identical `% { ... }` and `? { ... }` ask as "unknown command". This only causes false **asks**: the script-block body is still decomposed, so `% { Remove-Item ... }` correctly asks.

The prehook log `2026-12-20.copilot.log` has **45 entries asked** only because of a `%/?` sub-command.

| Form | Today |
|---|---|
| `ForEach-Object {...}`, `Where-Object {...}`, `foreach {...}`, `where {...}` | allow |
| `% {...}`, `% -Process {...}`, `? {...}`, `? Length -gt 0`, `@(... \| ? {...}).Count`, `1..3 \| % {...}` | **ask: unknown command** |
| `% Name` | allow (the F4 member gate canonicalizes) |
| `% Line` | ask: `Line` isn't on `member_name_allowlist` (fixed by the deferred spec §2.2 list) |

## 2. Root cause

- **The parser is syntax-only.** `[Parser]::ParseInput` produces a `CommandAst` whose element 0 is `StringConstantExpressionAst '%'`, and `GetCommandName()` returns `%`. Alias -> cmdlet resolution happens only at run time, through session state (`Get-Alias`). The AST can't know `%` means `ForEach-Object`.
- **The resolver never canonicalizes the head for tier matching.** PowerShell Step 2 takes the raw first word (`$cmdlet = ($Command -split '\s+')[0]`, `Resolver.ps1:2283`) and matches `read_only_verbs` prefixes like `ForEach-*`, so `%` and `?` match nothing and fall to Step 3 "unknown command". `$script:PsAliasCanonical` (`Parser.ps1:107`) is consulted only by `Get-SinkHeadInfo` (stdin gate, `Resolver.ps1:197`), the F4 member gate (`Resolver.ps1:2030`), and one Parser helper (`Parser.ps1:3866`).

- `?` doesn't route to `powershell`. It is missing from `$script:PowerShellOnlyAliases`.

## 3. Design

1. **One alias table, frozen.** Extend `$script:PsAliasCanonical` with `'?' = 'Where-Object'`. `%`, `foreach` and `where` are already there. Keep the table identical on PS 5.1 and pwsh 7 (no runtime `Get-Alias`, so parity holds and a session redefinition can't influence the hook).
   - Phase 2 (optional): add the non-colliding built-ins (`gci`, `gc`, `gm`, `sls`, `select`, `ft`, `fl`, `measure`, `group`, ...).
   - Never add names that are also real programs (`ls`, `cat`, `sort`, `rm`, `cp`, `mv`, `curl`, `wget`, `diff`, `tee`, `kill`, `ps`, `sleep`, `echo`, `dir`, `del`, `type`). Existing domain logic and `PathPolicyDeleters` keep handling those.
2. **Route `?` as PowerShell-only.** Add `'?'` to `$script:PowerShellOnlyAliases`. As a bash command head, `?` is a glob (it would run any one-letter file in the CWD), so it is never legitimate bash and `powershell` routing is safe.
3. **Single normalization point.** In `Resolve-Command`, right after the Step 0 domain lookup and **before Step 0a**, when `$domainLower -eq 'powershell'` and the head is a bare, unquoted token found in the table (not `& '%'`, `$var`, `.\%`, or a path), resolve with `$canon + $rest`. Every later step then sees `ForEach-Object` / `Where-Object`: Step 0a gate, Step 1 tiers, the F4 member gate, provider gate, Step 2 verbs, and arbitration.
4. **Keep the original text in results.** `SubResult.Command` stays `% { ... }`, because `Test-SafeAst` / arbitration match on AST extent text. `Reason` gets an alias note, e.g. `ForEach-Object (alias %) (read-only verb: ForEach-)`.
5. **Out of scope by construction.** Only a command head is rewritten. `$a % 2` (modulo), `'50%'`, `"{0:P1}" -f x`, `%` inside strings, and bash job control (`%1`, domain `linux`, still asks) are untouched.

## 4. Security

- Canonicalization changes only the **label** used for the tier lookup. A `%` command can never get a better decision than the same command written with `ForEach-Object`. The body checks (`% { Remove-Item ... }`, `% Delete`, `% { $_.Delete() }`) are unchanged and still ask.
- **Residual risk:** `%` and `?` are `ReadOnly`, `AllScope` (not `Constant`), so `Set-Alias % Remove-Item -Force` in an earlier, approved call to a persistent terminal would change their meaning in later calls. Mitigation already in place: `Set-Alias`/`New-Alias`/`sal`/`nal` (`PowerShell.modifying`) and `alias:` provider writes

## 5. Tests (red -> green, isolated fixture config under `test/config/ps-alias/`, both runtimes)

- **Must allow:**
  - `Get-ChildItem | % { $_.Name }`
  - `Get-ChildItem | % -Process { $_.Name }`
  - `1..3 | % { $_ * 2 }`
  - `$l | % { $_.Length }`
  - `Select-String -Path a.txt -Pattern x | % { "$($_.LineNumber): $($_.Line)" }`
  - `@(Get-ChildItem | ? { $_.Length -gt 0 }).Count`
  - `Get-ChildItem | ? Length -gt 0`
  - `Get-ChildItem | % { $n = $_.Name; "$n" }`

- **Must ask (unchanged):**
  - `Get-ChildItem | % { Remove-Item $_.FullName }`
  - `Get-ChildItem | ? { Remove-Item $_.FullName; $true }`
  - `Get-ChildItem | % Delete`
  - `Get-ChildItem | % { $_.Delete() }`
  - `git status; Get-ChildItem | % { Remove-Item $_.FullName }`
  - `Set-Alias % Remove-Item -Force; Get-ChildItem | % { $_ }`

- **Non-interference:**
  - `$x = 7 % 2` and `"{0:P1}" -f 0.5` must keep their current decisions.
  - `bash %1` -> ask.
  - Reasons for `ForEach-Object` / `Where-Object` must be unchanged.

Suite: `test/config/ps-alias/` - `config.json` (fixture), `test-cases.xml` (149 cases in 9 categories: Allow / Tight / Complex / Ask-Body / Ask-Member / Ask-Sink / NoNormalize / NonInterference / Parity), `Run-Tests.ps1` (11 unit pre-flights incl. `?` head-token routing, SubResult.Command text kept, 5.1/7 table parity, then the XML under both runtimes). Registered in `src/Run-AllTests.ps1` as `ps-alias`. Reason contract pinned there: `ForEach-Object (alias %) (read-only verb: ForEach-)`, `Where-Object (alias ?) (read-only verb: Where-)`.
