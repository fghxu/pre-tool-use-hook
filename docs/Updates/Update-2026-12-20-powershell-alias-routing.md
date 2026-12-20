# Update 2026-12-20 - PowerShell alias routing

Status: **IMPLEMENTED + GREEN** (focused suite 13/13; full regression 1719/1719).
Design: `docs/superpowers/specs/2026-12-20/powershell-alias-routing-design.md`.
Tests: `test/config/ps-alias/` (registered as `ps-alias` in `src/Run-AllTests.ps1`).

## 1. Behavior

A bare, unquoted PowerShell command head in the frozen alias table is now
canonicalized for classification. `% { ... }` and `? { ... }` therefore follow
the same tiers and body checks as `ForEach-Object { ... }` and
`Where-Object { ... }`, instead of producing false `unknown command` asks.

Examples of the pinned reason contract:

- `ForEach-Object (alias %) (read-only verb: ForEach-)`
- `Where-Object (alias ?) (read-only verb: Where-)`
- `ForEach-Object (alias foreach) (read-only verb: ForEach-)`

`SubResult.Command` retains the original alias text. Canonical
`ForEach-Object` / `Where-Object` reasons are unchanged.

## 2. Implementation

- `src/Parser.ps1`
  - Added `?` to `$script:PowerShellOnlyAliases`.
  - Added `?` to `$script:HeadTokenRegex`, with the same exact head boundary as
    `%`. Near-miss tokens such as `?x`, `?1`, `%%`, `%x`, and `%.exe` are not
    captured.
- `src/Resolver.ps1`
  - `Resolve-Command` canonicalizes only a bare, unquoted PowerShell alias head
    after domain normalization and before the stdin-consumer gate.
  - Classification uses the canonical command; result objects retain the
    original command text.
  - Verb-prefix reasons include the alias note when an alias was rewritten.
  - `Get-SinkHeadInfo` uses the shared head boundary so tight forms such as
    `%{$_}` and `?{...}` are recognized by the stdin gate.

No runtime `Get-Alias` resolution was added. The alias table remains frozen and
identical under PowerShell 5.1 and pwsh 7.

## 3. Security and scope

Canonicalization changes only the label used for tier matching. Script-block
bodies are still decomposed and checked: modifying cmdlets, denied environment
writes, unlisted .NET calls, and the ForEach-Object member gate still ask.

Only command heads are rewritten. Modulo expressions, percent strings, format
strings, bash job control, quoted aliases, call operators, paths, and near-miss
tokens retain their previous behavior.

Phase 2 built-in aliases and the deferred `member_name_allowlist` expansion are
not included.

## 4. Verification

```text
pwsh -NoProfile -File test/config/ps-alias/Run-Tests.ps1
Total: 13  Passed: 13  Failed: 0
XML-ps51: 147/147 passed
XML-pwsh7: 149/149 passed

powershell.exe -NoProfile -ExecutionPolicy Bypass -File src/Run-AllTests.ps1
GRAND TOTAL: 1719/1719 passed, 0 failures
```
