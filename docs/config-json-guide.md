# config.json Reference Guide

**Audience:** maintainers of the PreToolUse hook. This document explains every top-level block in `config.json`, what it controls, and what to watch out for when adding or modifying entries.

**Golden rule before any edit:** the hook loads and validates `config.json` on *every* PreToolUse event. An invalid config (bad JSON or bad regex) makes the hook **fail-closed**: every tool call of the agent is blocked — a total session deadlock. After every config edit, immediately run at least one suite:

```powershell
powershell.exe -ExecutionPolicy Bypass -File "src/TestRunner.ps1" -XmlPath "test/config/live/test-cases.xml"
```

For anything touching patterns or prefixes, run the full differential (`src/Run-AllTests.ps1`, all suites under `test/config/live/`) and compare against the baseline in `PROGRESS.md`.

---

## 1. Top-level scalars

| Key | Purpose | Notes |
|---|---|---|
| `version` | Config schema version. | Informational. |
| `description` | Human-readable summary. | Informational. |
| `log_file_path` | Directory for per-day hook logs (`C:\temp\logs\prehook\`). | Must exist / be writable. These logs are the source for "unknown command" analysis. |
| `global_modifying_strictness` | `normal` or `strict` (or `loose`, or `normal_override_llm` since 2026-10-16 — see §10). Global strictness — renamed from `modifying_strictness` 2026-07-28; the loader **rejects** the legacy key fail-closed. Governs redirect-write policy and some AWS/mixed cases. Per-domain `commands.<domain>.modifying_strictness` keeps the old name. | Test suites run both values (`-Strictness normal/strict`); changes here shift redirect-suite results. |
| `risk_legend` | Text descriptions of low/medium/high. | Documentation only — not read by logic. |

## 2. `editable_paths` / `system_paths` — write + deletion path policy

**What they do:** applied to *target paths* in two places:

1. **Shell redirects** (`echo x > target`) — the Parser's redirect analysis checks the `>` / `>>` target via `Resolve-PathPolicy`.
2. **Deletions (R2, 2026-09-18)** — `Resolver.ps1` Step 0g-delete extracts the filesystem targets of a deletion command (`remove-item`, `rm`, `del`, `ri`, `erase`, `rd`, `rmdir`, `unlink`, `clear-content`) and runs them through the same path-policy ladder.

- `editable_paths`: writes AND deletions under these roots auto-approve in **every** strictness mode (the CWD/editable check runs before the strictness fallbacks). Deletion is recursive at any depth (`c:\temp\1\2\a.txt`) and wildcard-safe (`c:\temp\*.tmp`).
- `system_paths`: writes AND deletions under these roots **always prompt**, any strictness. Windows entries are raw regex; linux entries too (see ConfigLoader notes). A deletion whose target canonicalizes to a system path is NEVER allowed — this is absolute (INV-3) and cannot be over-rulled by the remote LLM.

**Deletion decision ladder (Step 0g-delete, order matters):**

| # | Condition (over ALL extracted targets, canonicalized) | Decision | Tier |
|---|---|---|---|
| 1 | any target matches `system_paths` | ask | `modifying` |
| 2 | any target is a drive root / bare UNC root / fails canonicalization / variable-only (`$v`, `%V%`) | ask | `modifying` |
| 3 | EVERY target is under an editable path / CWD subtree / temp form (`/tmp/`, `%TEMP%`, `$env:TEMP`, …) | **allow** | `editable_delete` |
| 4 | otherwise (foreign non-system target, or mixed sets) | ask | `modifying` |

If NO filesystem target can be extracted (e.g. `Remove-Item -Filter *.tmp`, or a registry provider path like `HKLM:\…`), the command falls through to the existing tiers — today's behavior is preserved. Remote deletions (`ssh host "rm …"`, `docker exec … rm …`) are NOT auto-allowed by this machine's policy (they run on another host).
- **POSIX-path gotcha (Windows host):** redirect targets like `/home/user/x` are resolved through `GetFullPath` inside `Test-EditableOrCwd`, so the regex sees `C:\home\user\x` — a plain `/home/user/` pattern never matches. Use the `([A-Za-z]:)?[/\\]home[/\\](user|dev)[/\\]` form (see the shipped `linux` entries and their `_comment_linux`). `~` home paths keep their `~\` form.

**When adding entries:**
- These apply to **shell redirection AND deletions**, NOT to file-tool writes (Write/Edit). File-tool writes are governed by `trusted_pattern`/`untrusted_pattern` (see companion doc) and the path-branch (§7.5).
- Windows backslashes are JSON-escaped twice: `"C:\\\\temp\\\\"` → regex `C:\\temp\\`. A trailing single backslash is an invalid regex escape — always end a directory pattern with a doubled backslash (`\\\\`).
- Entries are regex, not plain prefixes — escape `(` `)` etc. (see the `Program Files \(x86\)` entry).
- Overlap between the two lists: system_paths wins (checked first in both the redirect analysis and the deletion ladder).

## 2.5 `workspace_roots` — VS Code multi-root folders treated as the CWD

**What it does:** VS Code hands the hook exactly one `cwd`, but a window can open several folders ("Add Folder to Workspace" / a `.code-workspace` file). With this block enabled, every folder of the VS Code workspace that contains the CWD is treated **exactly** like the CWD by the path policy — same `'under workspace folder'` reason, same rungs of the ladder (redirect target, deletion, file-tool write, and the Stage-2 `path_guard_denied` veto in `LlmReview`). This is what stops `git -C 'C:\git\cc\kimi' commit -m "test"` from being escalated to `ask` just because `kimi` is a *second* folder of the same window.

```json
"workspace_roots": {
  "enabled": true,
  "discover": ["vscode"],
  "paths": ["d:\\scratch\\shared-lib"]
}
```

| Field | Type | Default | Purpose |
|---|---|---|---|
| `enabled` | bool | `false` | Master switch. `false` (or an absent block) = byte-identical to before this feature. |
| `discover` | string[] | `["vscode"]` | Workspace sources to auto-discover. Implemented set is `{ "vscode" }`; an unknown name throws fail-closed. `[]` disables discovery (explicit `paths` only). `vscode` also covers VS Code Insiders. |
| `paths` | string[] | `[]` | Extra folders to adopt unconditionally (plain paths or `file:///…` URIs; relative entries resolve against the CWD). |

- **VS Code only.** The whole feature is gated on `IDE = Copilot`. Claude Code, Codex, and DSH have no multi-folder workspace, so their CWD stays the single source of truth — the block is ignored for them (no error).
- **How discovery works:** `Add-WorkspaceRoots` reads `%APPDATA%\Code\User\workspaceStorage\*\workspace.json` (+ `Code - Insiders`), newest entry first, and stops at the first entry whose folders contain the CWD. Single-folder windows expose `{"folder": <uri>}`; multi-root windows point at a `.code-workspace` file whose `folders[].path` (or `uri`) entries are read — mixed plain paths and `file:///…` URIs are both handled, and relative entries resolve against the workspace file.
- **Never adopts an unrelated workspace.** If the CWD is not inside any stored workspace, nothing is added (it does not fall back to "the most recently used window"). Folders are de-duplicated case-insensitively and normalized to a trailing separator.
- **Fail-open on the source data, fail-closed on the schema.** Missing/corrupt `workspace.json`, an unreadable `.code-workspace`, or a missing storage dir simply contribute nothing (the hook prints a note to stderr only if the function itself throws). Bad config types (`enabled: "yes"`, `paths: "d:\\x"`, `discover: ["intellij"]`) throw at load time like every other block.
- **Cost (measured, 2026-10-21, 78 stored workspaces):** the scan is live on every hook call.
  - ~12 ms of real work: enumerate `workspaceStorage` (~11 ms, irreducible) + one `workspace.json` read when the CWD is a workspace folder.
  - ~5 ms observed when the function is already warm in-process.
  - ~60 ms for the *first* call in a fresh process — and every hook call is a fresh process. Most of that is PowerShell's per-function first-invocation cost (any function costs 13-26 ms on its first call, e.g. `Detect-IDE`), not I/O.
  - **End-to-end:** ~880-905 ms per hook call with the feature on vs ~847-874 ms with it off = **~30-45 ms added**, in a hook whose soft budget is 500 ms and whose LLM path takes 6-7 s. There is deliberately no cache file: a stale cache would widen the path policy in the *unsafe* direction.
  - Implementation notes: `DirectoryInfo` enumeration (its `LastWriteTimeUtc` comes free from the enumeration buffer) + `GetFiles('workspace.json')` instead of `File.Exists` + `GetLastWriteTimeUtc`, and fixed-width-tick keys sorted with `[Array]::Sort` instead of `PSCustomObject` + `Sort-Object` — together they halved the warm cost (9.5 ms -> 5 ms).
- Not a security boundary change you get for free — it only ever widens "writable" to the folders you already opened in the same VS Code window.
- Testing: `test/config/workspace-roots/Run-Tests.ps1` (schema, URI forms, IDE gate, discovery against a fake `workspaceStorage` tree, path-policy rungs, and two end-to-end `Hook.ps1` spawns; no network, no live config).

## 3. `safe_expressions`

**What it does:** the AST arbiter's .NET method allowlist. A PowerShell expression that the AST certifier (`Test-SafeAst`) proves contains no commands may still call .NET methods; only methods listed here are permitted (matched case-insensitively). Anything else → ask.

Two lists, two shapes:
- `dotnet_method_allowlist` — **instance-style** calls (`$obj.Name(...)`), name-only.
- `dotnet_static_method_allowlist` — **static** calls (`[Type]::Method(...)`), `TypeName::Method` form matched against the type as written AND its reflected full name. Since the 2026-09-19 broad-patterns consolidation this list is tiny (one exact entry, `guid::NewGuid`); everything else is covered by the regex rows below. The 248 pruned entries were temporarily kept in an inert record key (`dotnet_static_method_allowlist_removed`, never loaded) and removed from all configs on 2026-09-19 — they remain recoverable from git history (commit `2e4af9f`).

**Regex entries (R3, 2026-09-18; broad-patterns consolidation 2026-09-19):** each list has a sibling `*_regex` key:
- `dotnet_method_allowlist_regex` — regexes tried AFTER the exact instance names miss, against the method name.
- `dotnet_static_method_allowlist_regex` — regexes tried AFTER the exact static entries miss, against both the written key (`regex::IsMatch`) and the reflected full-name key (`System.Text.RegularExpressions.Regex::IsMatch`).

The shipped static rows (2026-09-19) come in three classes, all anchored `^…$` (an unanchored `int::` would substring-match `point::`/`printqueue::`):
- **Class A — whole-type wildcard** (`^(system\\.)?(math|convert|bitconverter|string)::\w+$`, …): types whose statics are provably all pure.
- **Class B — type + pure method prefixes** (`file::(read\w*|openread|opentext|exists|\get\w*)$`): mixed-purity types, only the safe prefixes.
- **Class C — cross-type method-name families** (`^\w[\w.]*::(try)?parse\w*$`, `…::get\w*$`, `…::is\w*$`, `…::to\w*$`, `…::from\w*$`): the never-enumerate net (any type, safe family).

Matching is unanchored `-match`, case-insensitive; anchor with `^…$` when you want exact semantics. Invalid patterns throw at load time (fail-fast). Absent/empty regex keys = byte-identical behavior to before R3.

**Static denylist (2026-09-19):** two NEW sibling keys, checked **FIRST** in `Test-SafeAst` — a deny hit returns ask and **outranks every allow path** (exact set AND all regex rows):
- `dotnet_static_method_denylist` — exact entries, either `Type::Method` OR **bare `Method`** (matches that method on ANY type). The bare form closes the alias-spelling gap: when a type cannot be reflection-resolved (e.g. `[Marshal]` under PS 5.1) only the written key exists, and a bare entry still catches it. Shipped entries: `gettempfilename` (creates a file), `getobject` (COM launch via moniker), `intern` (explicit Q4 decision — `string::Intern` stays ask despite the whole-type string row).
- `dotnet_static_method_denylist_regex` — **tail-anchored** deny regexes (`^[\w.]*marshal::get\w*$`) that catch BOTH reflected full names AND non-canonical written spellings. The leading segment is OPTIONAL (`[\w.]*`, not `\w[\w.]*`) so a bare `[Marshal]`/`[IsolatedStorageFile]` spelling (written key only, no reflected key) is still denied — this was a TDD-caught bug in the original design.

Denylist entries are lowercased verbatim; invalid deny regexes throw at load time (fail-fast). Absent/empty deny keys = byte-identical behavior to before 2026-09-19. Since F5 (2026-09-19) the ask REASON names the denylist when the blocker is a denied static — `static method denied by denylist: [Type]::Method (see safe_expressions.dotnet_static_method_denylist)` — at both wording sites (Classifier.ps1 Layer-2 atomic path and the Resolver.ps1 Step-3 static fallback, via the shared `Test-StaticDeniedByText` helper in Parser.ps1). Decision and tiers are unchanged: ask either way, wording only.

**When adding entries:**
- Add only methods with **no side effects** (pure readers/transforms). A single mutating method (e.g. `Kill`, `Delete`, `WriteAllText`) silently auto-approves destructive code. The `AST-Arbiter-Guard` adhoc group pins this — add a guard test for every new method.
- Regex entries widen the allow surface: prefer anchored patterns and keep them narrow. An over-broad static regex (e.g. `.*::.*`) would auto-approve arbitrary static calls. Class C family rows are deliberately broad by threat model (LLMs emit official MS classes); any outlier a family row lets through goes into the denylist, not back into exact entries.

## 4. `known_command_prefixes`

**What it does:** two consumers. (a) The heuristic command extractor (`Get-CommandFromInput` in HookAdapter.ps1): when a tool has no `tool_name_mapping` entry, it walks the payload for strings containing `|`/`;`/`&&` **or starting with one of these prefixes**. (b) General "is this token a command" hints.

**When adding entries:**
- Adding a prefix changes what the heuristic extracts from unmapped tools — can flip classifications of *existing* inputs. Run the full differential.
- Keep them lowercase; matching is case-insensitive but consistency aids review.

## 5. `trusted_pattern` / `untrusted_pattern`

The whole-string, pre-classification gate for **command text**: untrusted match → **ask**; trusted match → **allow**; both checked **before** the command DB and before command chunking.

**Post path-branch (2026-07-25):** these lists gate *command text only*. File-tool writes are decided earlier by the path-branch (`path_tool_mapping` → `Resolve-PathPolicy`, §7.5), which reads `system_paths`/`editable_paths`/CWD directly. The path-related regexes that used to live here (temp/git roots, catch-all, traversal guards) are retired — to add a writable root for file tools, edit `editable_paths` (§2), not these lists.

**Full details, entry-by-entry rationale, and how-to-add guide: see `docs/trusted-untrusted-patterns.md`.**

Cardinal rules (violating these is how you get `rm -rf /` auto-approved):
- **Never** an unanchored or catch-all `trusted_pattern` (`.*`, `^(?!…).*$`). Trusted short-circuits all classification.
- Always anchor with `^` (and usually `.*$`).
- Keep the command-side exe asker in `untrusted_pattern` — without it, bare full-path executables (`C:\temp\tool.exe` via Bash) hit the zero-command allow.

## 5b. `trusted_programs` / `trusted_programs_regex`

**What they do:** matched AFTER decomposition, against the **program token** (the `&` call-target / first token) of each sub-command — distinct from §5, which gates whole command text. A match grants `allow` for that sub-command ONLY IF no modifying command appears in its arguments or sibling statements (Option B: args are scanned; unknown args ignored). Tier `trusted_program`.

- `trusted_programs` — literal entries: full path, partial path (path-suffix), or bare name (basename). Case-insensitive; `/` and `\` equivalent.
- `trusted_programs_regex` (R1, 2026-09-18) — regex entries tried AFTER all literals miss, against the normalized token (lowercased, `/` → `\`), unanchored `-match`, case-insensitive. This is how you trust a whole family of agent-invented script names with one entry: `"src\\\\.*\\.ps1$"` matches `src\Parser.ps1`, `src\Resolver.ps1`, and any future `src\*.ps1`.

**When adding entries:**
- Regex entries widen the auto-allow surface. Prefer anchored patterns (`^…$`) and keep them scoped to a directory you control. Option B still arg-scans, so a trusted script invoked with a modifying argument (e.g. `& src\x.ps1 Remove-Item c:\temp`) still asks.
- Invalid regex entries throw at load time (fail-fast). Absent/empty key = byte-identical behavior to before R1.

## 6. `intercept_tool_name` / `ignore_tool_name` / `strictness_gated_tool_name`

**What they do:** the tool gate (`Test-ToolNameFilter` in Classifier.ps1):

| Tool is in… | Result |
|---|---|
| `ignore_tool_name` | `skip` → **silently allowed**… **unless a payload path resolves into `system_paths` → ask** |
| `intercept_tool_name` | `classify` → command/path extracted and classified |
| `strictness_gated_tool_name` | **gated** by `tool_name_modifying_strictness` (see below) |
| **neither** | `unknown tool` → **ask** (fail-safe) |

**`strictness_gated_tool_name`** (optional array; v1 2026-08-26, v2 same day) is the tool-level
analogue of the per-domain `strictness_gated` command tier. It is governed by
**`tool_name_modifying_strictness`** (`strict | normal | loose`, default `normal`), NOT directly
by the global value. The effective gate mode is:

- `strict` if **either** `global_modifying_strictness` **or** `tool_name_modifying_strictness`
  is `strict`; otherwise the value of `tool_name_modifying_strictness`.
- Global `loose` **never** loosens the tool gate (a loose global with the default tool value
  `normal` still behaves as `normal`).
- Global `normal_override_llm` (2026-10-16) is a **normal-family** value: it never forces the
  gate strict and never loosens it. The gate mode comes only from `tool_name_modifying_strictness`
  (pinned by the `test/config/llm-override-tools/` T33 suites).

| Effective mode | system_paths | foreign (not editable/CWD) | editable / CWD | path unextractable |
|---|---|---|---|---|
| strict | **ask** | ask | allow | ask (fail-closed) |
| normal | **ask** | allow | allow | allow |
| loose  | **ask** | allow | allow | allow |

**`system_paths` is absolute (v2):** no tool — intercepted, gated, or **ignored** — may write
to a `system_paths` target without an ask. The gate scans payload paths BEFORE skipping: gated
tools via `path_tool_mapping`, and `apply_patch`/`edit_files` via best-effort path extraction
from the patch text. A tool with no extractable path (e.g. `run_task`, `kill_terminal`) passes
in normal/loose and asks in strict (fail-closed).

Notes:
- A name may appear in only **one** of the three lists; `Load-Config` throws on any overlap.
- Gated tools are decided entirely by the gate (skip / ask / strict-allow); they never fall
  through to the command tiers or the generic file-tool path branch.

**When adding entries:**
- The ignore list is an *allow-list of tools* — every entry means "this tool's actions are never inspected." Only put genuinely read-only tools there (`read_file`, `Grep`, `WebFetch`…). Anything that writes files, runs code, or mutates state must NOT be here.
- A tool in **both** lists: ignore is checked first → it wins. Don't do this.
- Removing a tool from ignore without adding to intercept → it becomes `unknown` → prompts every call. Usually you want both moves together.
- New tool from a new IDE version? It defaults to `unknown` → ask. Decide its home explicitly.

## 7. `tool_name_mapping`

**What it does:** maps `tool_name` → dot-path of the payload field containing the **command** to classify. Holds command tools only: `run_in_terminal`, `send_to_terminal`, `Bash`, `PowerShell` → `tool_input.command`. Resolution order:

1. Mapping hit → that field's string.
2. Mapping miss/failure → **heuristic walk**: first string field containing `|`/`;`/`&&` or starting with a `known_command_prefix`.
3. Nothing found → `null` → hook treats as no command (skip).

**When adding entries:**
- File tools (Write/Edit/etc.) do **not** belong here — they go in `path_tool_mapping` (§7.5). A path is not a command.
- `PowerShell` must stay mapped to `tool_input.command` — without it, operator-less cmdlets slip through unmonitored.
- If the mapped path doesn't exist in the real payload, you silently fall to the heuristic. Verify new mappings against a real payload (capture one from `log_file_path` logs or a fullpipe test).

## 7.5 `path_tool_mapping`

**What it does:** maps file-tool `tool_name` → dot-path of the payload field holding the **file path** (`"Write": "tool_input.file_path"`, `"NotebookEdit": "tool_input.notebook_path"`, `"create_file": "tool_input.filePath"`, `"create_directory": "tool_input.dirPath"`, etc.). Tools listed here are decided by `Resolve-PathPolicy` (Classifier STEP 1.5), **not** the command DB:

```
Resolve-PathPolicy(canonicalized path):
  temp (raw)              → allow (low)
  system_paths            → ask   (high)
  under CWD               → allow (low)   [every strictness mode]
  editable_paths          → allow (low)   [per strictness]
  loose / normal(no-EP)   → allow (low)
  default                 → ask   (medium)
```

The path is canonicalized first (`ConvertTo-CanonicalWritePath`): `\\?\` and `\\?\UNC\` prefixes stripped, `/`↔`\` unified, `..` collapsed via `GetFullPath` (drive/relative/UNC only; POSIX-absolute and `~` paths unified without `GetFullPath`), relative paths anchored to the payload CWD.

**Candidate lists (`|`).** A value may list several dot-paths separated by `|`, tried **left to right**; the first candidate that yields a non-empty value wins. Extraction tries them in order and never errors on a missing candidate. Use it when different harnesses name the same field differently:

```json
"Write": "tool_input.file_path|tool_input.path",
"Edit":  "tool_input.file_path|tool_input.path"
```

VS Code Copilot Chat sends `file_path` while Copilot CLI / the str_replace_editor family send `path`; without the fallback a `path`-shaped payload extracts nothing and the gate silently allows. The same syntax works in `tool_name_mapping` (§7) for command tools. `Load-Config` rejects an empty candidate segment (`a||b`, `|a`, `a|`) so a typo cannot degrade a gate silently.

**Semantics:**
- **Location-only** — writing an executable extension inside an editable root *allows* (`C:\temp\evil.exe` → allow). Execution of that file by a command tool is governed separately by the command-side exe pattern + classification.
- **Extraction failure → ask** (fail-safe; no heuristic fallback on file content).
- `edit_files` / `apply_patch` carry path *lists* with unverified payload shapes — deliberately **not** mapped yet; they stay intercepted and prompt.

**When adding entries:** verify the dot-path against a real payload from the logs before mapping, or extraction silently fails to ask. Single source of truth for path policy is now `system_paths`/`editable_paths` (§2) — no regex duplication.

## 8. `dry_run_flags`

**What it does:** exact command prefixes that downgrade a modifying command to read-only (`terraform plan`, `rsync --dry-run`, `kubectl apply --dry-run=client`…).

**When adding entries:** the key must match the command as written (prefix match). Only add flags that *provably* change nothing.

## 9. `commands` — the classification database

Domains: `DOS_CMD`, `PowerShell`, `Linux`, `Git`, `Terraform`, `Docker`, `Kubernetes`, `AWS_CLI`. Entry shape:

```json
{ "name": "reg query", "patterns": ["reg query *"], "risk": "high", "description": "..." }
```

**Semantics that surprise people:**
- An entry in a domain's `read_only` array is **auto-approved — even if it carries `"risk"`**; `risk` on read_only entries is informational. If it must prompt, it belongs in `modifying` — or in `strictness_gated` (§10) if it should prompt only under strict (that's where `git add` now lives).
- Patterns are **raw regex**, compiled directly — `*` is a regex quantifier, not a glob (`"git status*"` literally means "statu" + zero-or-more "s"). Style is sloppy but established; follow the existing form and prefer adding `^`-anchored or lookahead-bearing patterns where ambiguity matters (precedents: `wmic (?!.*process.*call.*create).*`, `^git tag$`).
- **An invalid regex anywhere in `commands` deadlocks the hook fail-closed** (the `.\gradlew` incident — `\g` is not a valid escape). Use character classes for path separators: `[.][/\\]gradlew`.
- Domain routing is content-based (`Get-CommandDomain` in Parser.ps1): PowerShell markers → hardcoded binary prefixes (docker/kubectl/terraform/aws/git/pwsh/cmd /c) → DOS markers → **fallback `linux`**. A command whose tool isn't in the prefix table lands in `linux` — put entries for such tools in the `Linux` domain (that's where `adb`, `unzip`, `javap`, `gradlew`, `gh` live). A brand-new `commands` domain is *unreachable* without a `Parser.ps1` code change.
- `PowerShell` domain is verb-driven: `read_only_verbs` / `modifying_verbs` (high/medium/low) classify any `Verb-Noun` cmdlet not explicitly listed. `parameter_commands` (e.g. `Invoke-RestMethod -Method`) override by parameter value, with a `default` decision.
- `AWS_CLI` is prefix-driven: `read_only_prefixes` (`describe-`, `list-`…) / `modifying_prefixes`.

**Workflow for new commands (established by the LogGap work):**
1. Add failing test cases to `test/config/live/test-cases.xml` first (RED).
2. Add config entries (GREEN).
3. Run the full differential (`src/Run-AllTests.ps1`) — byte-identical except your new cases.

## 10. `strictness_gated` — the strictness-dependent middle tier

Each domain may carry a `strictness_gated` array between `read_only` and `modifying`.
Entry shape is identical (`name` / `patterns` / `risk` / `description`); `risk` is what
the prompt shows when the entry asks.

Decision: **allow** when the effective strictness is `normal`, `normal_override_llm`,
or `loose`, **ask** when it is `strict`. Use it for commands that are technically
modifying but safe enough to auto-approve day-to-day (e.g. `git add`) while still
prompting under strict.

### Per-domain `modifying_strictness` + the global guard

Any domain may set its own `"modifying_strictness"` — legal values (2026-10-16):

| value | family | effect |
|---|---|---|
| `strict` | forcing | Forces EVERY domain when global; gated tier asks; AWS flag-stripping off. |
| `loose` | forcing | Forces EVERY domain when global; unrecognized parameter values auto-allow. |
| `normal` | normal-family | Default. Per-domain values take effect; absent domain key inherits the global. |
| `normal_override_llm` | normal-family | Same local decisions as `normal`, PLUS the LLM-merge override powers below (2026-10-16). |

The global key is now **`global_modifying_strictness`** (top level); the per-domain
key keeps the old name. The effective strictness for a domain is resolved by
`Get-EffectiveStrictness`:

1. Global `global_modifying_strictness` is `strict` or `loose` → that value **forces every domain**.
2. Global is normal-family (`normal` / `normal_override_llm`) → the domain's own value
   (absent → **inherit the global normal-family value**, changed 2026-10-16 from the
   old hardcoded `normal` fallback).

Effective strictness drives three things: the `strictness_gated` tier, AWS CLI
flag-stripping (active only when the AWS domain is effectively normal-family), and
parameter_commands unrecognized-value handling (asks unless effectively loose).
Path policy (`system_paths` / `editable_paths` / CWD) is cross-domain and always
uses the **global** value; `normal_override_llm` behaves as `normal` for that
policy.

`normal_override_llm` is normal-family for strictness resolution and every
non-LLM decision. During attributed LLM reconciliation it adds only two
suppression cases: (1) a flagged `strictness_gated` sub-command is suppressible
even when `Test-GatedInvocationSafe` would deny, except when its text contains a
literal system-path target; (2) an index-0 flag is suppressible only when local
classification allowed the whole command and a redirect target was locally
validated as `editable_path`, with no literal system path anywhere in the
command. Index 0 without such a redirect, `read_only` flags, locally unknown
tiers, LLM-down/unusable results, and the tool-name gate retain their existing
behavior. `tool_name_modifying_strictness` remains three-valued
(`strict | normal | loose`) and rejects `normal_override_llm`.

For a gradual rollout, leave the tracked root `config.json` at `normal` and
set `commands.<domain>.modifying_strictness` or a specific
`parameter_commands.<name>.modifying_strictness` to `normal_override_llm` in
your local `config.local.json`. An absent per-domain value inherits a global
`normal_override_llm`; set it explicitly to `normal` to opt that domain out.

**What `normal_override_llm` adds** (design 2026-10-16; needs `llm_second_opinion.enabled`
to matter): two new arms in the LLM merge, inserted after the trusted/editable
suppression arms and before the legacy `strict_gate_override_llm` arm. (1) A
sub-command whose local tier is `strictness_gated` and whose effective strictness is
`normal_override_llm` (stamped `OverrideLlm` on the sub-result) has its LLM
`modifying` flag **suppressed as policy** — unless the sub-command text contains a
literal `system_paths` token, in which case the veto stands and is recorded in
`path_guard_denied`. (2) An index-0 (whole-block) flag is attributed to a locally
validated editable redirect when the block has one (`redirection-target` sub-result
with tier `editable_path`, no system-path literal in the command); otherwise the
P3 "unlisted part of the block" ask stands. Suppressed-by-override entries are marked
`(override)` in the veto reason. Everything else is unchanged: `strict`/`loose`
forcing, path policy, the tool gate (`tool_name_modifying_strictness` never sees the
4th value), trusted/editable arms, and LLM-DOWN/UNUSABLE forced asks. Rollout
recipe: keep the global at `normal` and flip one domain, e.g.
`"commands": { "Linux": { "modifying_strictness": "normal_override_llm", ... } }`.

Every shipped domain carries an explicit `"modifying_strictness": "normal"` (same
effect as inheriting normal) so the knob is visible exactly where you would change
it. To force one domain, flip that line to `"strict"` — e.g. inside `commands.Git`
(note: the git-strict fixture/suite was retired 2026-07-28; per-domain strictness
remains supported by `Get-EffectiveStrictness` but is no longer suite-covered).

### All-gated is the live policy (since 2026-07-27)

The live `config.json` IS the all-gated config (promoted from the former
`test/config/test-strictness-gate/` experiment): every domain carries a
`strictness_gated` tier and **every `"risk": "low"` command lives there** —
allow in normal/loose, ask in strict. `modifying` holds only medium/high risk.
Docker's gated tier is intentionally empty (it has no low-risk entries).
All suites live in `test/config/live/` (see its README); run them with
`src/Run-AllTests.ps1`. Behaviors the suites deliberately pin down:

- **Cmdlet file-writes allow in normal** — `Set-Content`/`Out-File` etc. are
  gated, so `Set-Content C:\Windows\x.txt ...` auto-approves in normal mode:
  command classification never path-checks cmdlet arguments (path policy covers
  only redirects and file tools). Strict mode still asks.
- **read_only prefix patterns shadow gated entries** — `terraform providers mirror`
  matches `^terraform providers` (read_only) before the gated tier, so it allows
  in every mode. Pre-existing pattern-shadowing.
- **DOS routing quirk** — `move` / `ren` / `setx` are not in the parser's
  DOS-marker list, so they fall to the `linux` fallback domain and hit
  "unknown command" (ask) regardless of the DOS_CMD gated entries. Pre-existing.

## 10.5 `llm_second_opinion` — second-opinion LLM cross-check

Optional block. **Absent or `enabled: false` = the feature is a complete no-op**
(the hook performs one null check per invocation). When enabled, in-scope
commands are *also* classified by an LLM (OpenAI-compatible endpoint) and the
two verdicts are compared. The LLM can only ever **escalate** an `allow` to
`ask` — it never downgrades a local `ask`.

```jsonc
"llm_second_opinion": {
  "enabled": false,
  "level": "complex_remote",
  "base_uri": "http://127.0.0.1:3030",
  "model": "glm-5.2",
  "api_key": "",
  "timeout_ms": 12000,
  "temperature": 0.0,
  "max_tokens": 16,
 complex_min_subcommands": 2,
  "attributed_verdicts": true,
  "json_mode": false
  // "remote_indicators": [ ... ]  // optional; compiled defaults used when omitted
}
```

| Field | Meaning |
|-------|---------|
| `enabled` | Master switch (bool). When true, `base_uri` and `model` are required (loader throws otherwise). |
| `level` | `all` = check every command · `complex_commands` = check only blocks with ≥ `complex_min_subcommands` decomposed sub-commands (a pipe implies 2+) · `complex_remote` = the `complex_commands` rule AND a `remote_indicators` match. Unknown value → loader throws (fail-closed). |
| `base_uri` / `model` | LLM endpoint. The transport dialect is picked from `base_uri` (see below): an OpenAI-compatible gateway POSTs to `{base_uri}/v1/chat/completions`; a Bedrock Anthropic Messages base URI POSTs to `{base_uri}/v1/messages`. |
| `api_key` | Optional; OpenAI-compatible endpoints get `Authorization: Bearer …`, Anthropic endpoints get `x-api-key: …` (plus `anthropic-version: 2023-06-01`). Nothing is sent when empty — fine for a local gateway. |
| `timeout_ms` | LLM wait budget (default 12000). When the feature is enabled, the hook's hard cap becomes `timeout_ms + 2000` (3000 ms otherwise). |
| `temperature` / `max_tokens` | Sampling parameters (defaults 0.0 / 64 — raised from 16 in phase II because attributed JSON answers are longer; a token cap is never a target, a well-behaved model stops after the closing `}`). |
| `complex_min_subcommands` | Integer ≥ 1 (default 2). What "complex" means for the two complex levels. |
| `attributed_verdicts` | Bool (default true; non-bool → loader throws). Phase II: the LLM also receives the numbered sub-command list and answers `{"modifying":[indices]}`; see the suppression table below. `false` restores the phase-I binary prompt/veto. |
| `json_mode` | Bool (default false; non-bool → loader throws). Phase III (2026-08-03): send `response_format: {"type":"json_object"}` on **attributed** calls, constraining the model to emit valid JSON — the hard fix for reasoning-leaning models that ignore the output contract and answer with analysis prose (→ unusable → fail-closed ask). Requires gateway support (the local gateway documents it). Ignored for the V1 binary contract (a bare token is not JSON). Pair with the hardened V2 prompt (negative example + first-character rule). |
| `remote_indicators` | Optional array of regex (case-insensitive), matched against every sub-command AND the full original command text. Defaults: `\baws\b`, `\bkubectl\b`, `\bhelm\b`, `\bterraform\b`, `\bssh\b`, `\bscp\b`, `\bsftp\b`, `\bdocker\b`, `\bcurl\b`, `\bwget\b`, `\bInvoke-RestMethod\b`, `\birm\b`, `\bInvoke-WebRequest\b`, `\biwr\b`, `\bEnter-PSSession\b`, `\bNew-PSSession\b`, `Invoke-Command.*-ComputerName`. **git is deliberately absent (local).** |

**Transport dialects** (2026-11-15) — the request shape is chosen from
`base_uri`, so no extra config key is needed:

| `base_uri` shape | POST target | Wire format |
|---|---|---|
| anything else (e.g. `http://127.0.0.1:3030`, `.../openai/v1`) | `{base_uri}/v1/chat/completions` | OpenAI chat-completions: `messages` carries the system prompt, body has `seed` and—unless the model rejects it—`max_tokens` (`gpt-6.x` gets `max_completion_tokens`); `json_mode` adds `response_format` |
| `.../anthropic` (Bedrock Messages API, e.g. `https://bedrock-runtime.us-east-1.amazonaws.com/anthropic`) | `{base_uri}/v1/messages` | Anthropic Messages: `system` is a **top-level** field, one `user` message, `max_tokens` required, no `seed` / `response_format`; headers `x-api-key` + `anthropic-version: 2023-06-01` |
| `.../anthropic/v1/messages`, `.../anthropic/v1`, `https://api.anthropic.com` | that base (with `/messages` appended where needed) | same as above |

The prompts, the response contract (raw `true`/`false`, attributed JSON) and the
parser are identical across dialects; for Anthropic the answer is read from the
`content[]` text blocks of the response instead of `choices[0].message.content`.
`api_key` is required by Bedrock (use a Bedrock API key / bearer token).

**Outcome matrix** (in-scope results only; all forced asks keep exit code 0):

| Local | LLM | Final | Reason prefix |
|-------|-----|-------|---------------|
| allow | modifying | **ask** | `*** LLM-VETO ***` |
| allow | read-only | allow | (unchanged) |
| ask | modifying | ask | (unchanged — agree) |
| ask | read-only | ask | (unchanged — the LLM never downgrades) |
| any | unreachable / timeout / HTTP error | **ask** | `*** LLM-DOWN ***` (tells you the feature is on but the LLM is down, and how to disable it) |
| any | unparseable response | **ask** | `*** LLM-UNUSABLE ***` |

**Attributed verdicts (phase II, `attributed_verdicts: true`).** The LLM
receives the raw block *plus* the engine's own numbered sub-command list and
answers `{"modifying":[indices]}`. Each flagged index is then reconciled
against the tier the local engine recorded for that sub-command:

| Flagged sub-command's local tier | Result |
|----------------------------------|--------|
| `strictness_gated` (risk:low) | **suppressed as policy** when the stage-2 path-guard allows; under effective `normal_override_llm`, also suppresses despite a stage-2 denial unless a literal system-path target exists |
| `read_only` | **veto** → ask, reason names the offender with its index |
| unknown / untiered | **veto** (never suppressible) |
| index `0` ("something modifying not in the list") | **veto**, except under `normal_override_llm` when attributed to a locally validated editable redirect (see above) |

**Stage-2 path-guard (phase III).** Before a gated flag is suppressed, the
guard (`Test-GatedInvocationSafe`) checks *where* the gated command writes —
closing the documented gap where `Set-Content -Path C:\Windows\x.txt` (gated,
args never path-checked locally) had its LLM flag suppressed. The guard scans
every token of the flagged command: any absolute path (drive / UNC / POSIX)
goes through the same `Resolve-PathPolicy` ladder redirects use, and an `ask`
there **denies suppression** (veto). Three refinements keep the noise out:
`printf`/`setx` are skip-listed (their arguments are data, not targets);
relative paths are not scanned (CWD is writable in every mode); and a known
writer cmdlet whose target is an *unresolvable variable* fails closed —
unless a literal path token is present (`Set-Content C:\temp\a.txt $content`
suppresses; `Set-Content $reportPath x` vetoes; `%SystemRoot%\x` always
vetoes). Guard denials are reconciled in the `.log`
(`path-guard denied: [N]` on the LLM-RECONCILE line) and in the JSONL `llm`
object (`path_guard_denied`). Known residual: source and destination are not
distinguished — `Copy-Item` *from* a system dir vetoes even though it only
reads (rare; the reason names the path).

A bare `true`/`false` answer is the *unattributed fallback* (P5): it vetoes
exactly like phase I, even on a gated block. Out-of-range, non-integer, or
negative indices make the response **unusable** (fail-closed ask). Veto
reasons list both the offenders and the suppressed
(`*** LLM-VETO *** ... [sub-command N] ... | suppressed as policy: ...`).
Every in-scope check writes a four-line reconciliation block to the `.log`
(`LLM-SENT` numbered list → `LLM-RECV` raw response → `LLM-LOCAL` decision +
tiers → `LLM-RECONCILE` flagged/suppressed/veto → FINAL), and the JSONL `llm`
object gains `indices`, `flagged`, `suppressed`, `tiers`, `local_decision`,
`path_guard_denied`.

**Never checked** (even at level `all`… `all` means "all full-pipeline command
results"): ignore-listed tools, unknown tools, `trusted_pattern` /
`untrusted_pattern` gate hits, file-tool path decisions (Write/Edit — paths, not
commands), unextractable commands.

Every check is recorded in the JSONL record's `llm` object (`in_scope`,
`verdict`, `effect`, `latency_ms`, `model`, `raw_excerpt`, …) — use it for
disagreement statistics before trusting the feature.

**Testing the feature:** with `attributed_verdicts: true` (the default),
`normal` strictness is fully usable — gated-tier flags are suppressed as
policy instead of vetoing, so the two classifiers no longer fight over
risk:low commands. If you set `attributed_verdicts: false` (phase-I binary
mode), expect many vetoes on gated commands in normal mode; temporarily set
`global_modifying_strictness: "strict"` so the gated tier asks locally and the
classifiers mostly agree.

**Automated tests never call the LLM.** The `PRETOOLHOOK_LLMREVIEW_MOCK` env var
(`modifying` | `read-only` | `garbage` | `down` | `idx:2` | `idx:1,2` | `idx:0`
| `idx:`) short-circuits before any HTTP — the `idx:` forms inject attributed
JSON through the REAL parser (mirrors `PRETOOLHOOK_CONFIG_PATH`). See
`test/config/llm-review/` for the isolated fixture — a 10-case default suite
(`Run-Tests.ps1`, 24 checks incl. pre-flights) and a 50-case opt-in matrix
(`-XmlPath test/config/llm-review/test-cases.p2.large.xml`, 64 checks), plus
the mock-HTTP suite (`http/Run-LlmCallTests.ps1`) and the opt-in LIVE suite
(`http/Run-LlmLiveTests.ps1`, real gateway, costs ~2k tokens — user-run only;
its two `Live-Attr-*` cases decide whether a model complies with the
attributed JSON contract). Never run these against the ~1000-case main suites.

**Recipe — enable it:** set `enabled: true`, point `base_uri`/`model` at your
gateway, run one in-scope command (e.g. `aws s3 ls && aws s3 cp a b`), then
check the newest `*.records.jsonl` in your log directory for the `llm` object.

### 10.5.1 `llm_third_opinion` — third-opinion LLM (the "pair", 2026-09-30)

Optional sibling block. **Absent or `enabled: false` = byte-identical behavior**
(no `llm2` member appears in any record). When enabled — and only when
`llm_second_opinion` is *also* enabled and the command is in scope — the
**identical prompt** is sent to a **second endpoint in parallel** (PowerShell
runspaces, so wall-clock ≈ `max(t1, t2)`, never the sum). The two parsed
verdicts are compared:

| LLM1 | LLM2 | Final | `llm2.compare` |
|------|------|-------|----------------|
| any | **disagreeing** | **ask** — unconditional, `*** LLM-DISAGREE ***` (also vetoes a local `ask`→allow suppression; D5/D7) | `disagree` |
| modifying | read-only | ask (LLM1's veto drives) | `agree`* |
| read-only | modifying | allow stands — LLM2 has **no authority** to veto alone | `agree`* |
| any | unreachable / unparseable | LLM1 drives exactly as before | `llm2-down` |
| unreachable / unparseable | any | today's fail-closed ask, with an LLM2 FYI note appended | `llm1-down` |
| (out of scope) | — | unchanged | `out-of-scope` |
| (all sub-commands trusted/editable — R2 skip) | — | unchanged | `skipped-trusted-editable` |
| `llm_second_opinion` disabled | enabled | LLM skipped entirely; a skip-note line is logged | `skipped-primary-disabled` |

\* agreement is **index-SET equality** (order-insensitive, deduped); one-sided
indices (one side attributed, the other not) = **disagree** (fail-closed).

**`enforce_disagree: false` (2026-10-10)** changes only the first row: a
disagreement is still **detected and recorded** (`llm2.compare: "disagree"`) but
never changes the decision — the flow falls through to the regular classification
that existed before `llm_third_opinion`, i.e. **LLM1's verdict drives today's
merge** (its own veto / suppression / agree rules apply as usual). LLM2 becomes a
pure observer: useful while mining disagreement rates before trusting forced asks.

```jsonc
"llm_third_opinion": {
  "enabled": false,
  "enforce_disagree": true,
  "base_uri": "http://127.0.0.1:3031",
  "model": "gpt-5.6-sol",
  "api_key": "",
  "timeout_ms": 30000
  // level / temperature / llm_response_max_tokens / attributed_verdicts /
  // json_mode / complex_min_subcommands / remote_indicators / check_blindspot
  // are ACCEPTED-BUT-IGNORED (see below) — still validated, so typos throw.
}
```

| Field | Meaning |
|-------|---------|
| `enabled` | Bool. Fires only when `llm_second_opinion.enabled` is also true (D1). `llm_second_opinion` off + this on = skip-note (D3/D13), never a silent no-op. |
| `base_uri` / `model` / `api_key` | The second endpoint. `model` should differ from LLM1's (log/mining clarity). Required when enabled. |
| `timeout_ms` | Default 12000. **Effective timeout = `min(this, llm_second_opinion.timeout_ms)`** (D11) — a pair consult can never exceed LLM1's budget; the hook hard cap is unchanged. |
| `enforce_disagree` | Bool, **default `true`**. `true` = a disagreement forces ask (`*** LLM-DISAGREE ***`, D5). `false` = disagreement detected + recorded but NOT enforced — the decision follows the regular pre-pair flow (LLM1's merge drives it). `check_blindspot` consults are never affected either way (D9). |
| everything else | **Accepted but ignored**: LLM1's values decide scope (`level`, `complex_min_subcommands`, `remote_indicators`, `check_blindspot`) and prompt/sampling (`attributed_verdicts`, `temperature`, `llm_response_max_tokens`, `json_mode`) for **both** models — the identical prompt is what makes the A/B comparison fair. Ignored keys are still schema-validated (a typo throws at load). |

- **`check_blindspot` consults never change the decision** (D9): a blindspot ask
  just gains ` | LLM2 agrees` / ` | LLM2 DISAGREES: …` in the reason.
- **`.log` rendering:** the SENT line gains `model2=… timeout2=…ms`; a new
  `LLM2-RECV` line mirrors `LLM-RECV`; the RECONCILE line is prefixed
  `llm2-agree | ` / `llm1-down | ` / `llm2-down (proceeded on LLM1) | `, and on
  disagreement renders `disagree LLM=… vs LLM2=… -> FINAL: ask`. With
  `enforce_disagree: false` the RECONCILE line is instead prefixed
  `llm2-disagree (not enforced) | ` followed by LLM1's merge outcome.
- **records.jsonl:** the `llm` object gains an `llm2` sub-object
  (`model`, `effective_timeout_ms`, `verdict`, `indices`, `latency_ms`,
  `recovered`, `mocked`, `error`, `raw_excerpt`, `compare`). `compare` enum:
  `agree | disagree | llm1-down | llm2-down | out-of-scope |
  skipped-trusted-editable | skipped-primary-disabled`. Absent `llm2` member =
  the pair was not armed (feature off) — old records stay byte-identical.
- **Testing:** `PRETOOLHOOK_LLMREVIEW_MOCK2` injects LLM2's verdict with the
  same grammar as `PRETOOLHOOK_LLMREVIEW_MOCK`; **unset MOCK2 falls back to
  MOCK** (both sides identical → agree → today's behavior, D12). Fixture:
  `test/config/llm-third-opinion/` (33 cases + 11 config preflights), plus the
  real-HTTP pair cases in `test/config/llm-review/http/test-llm-pair.xml`.
  Design: `docs/superpowers/specs/2026-09-30-llm-third-opinion-design.md`.

**Recipe — enable it:** set `llm_second_opinion.enabled: true` first, then set
this block's `enabled: true` + `base_uri`/`model`, run an in-scope command, and
check the newest record's `llm.llm2.compare` — mine `disagree` rates before
relying on the forced asks.

## 10.5.2 `answer_deadline_ms` — per-harness answer deadline (2026-11-14)

**What it does:** caps the total time the hook may take before it must emit a
Decision, per harness. Kept strictly **below** each harness's bare-default
kill timer (Copilot and Local kill a registration with no timeout key at
**30 s** and treat a timeout as fail-open — verdict discarded, normal
permissions apply). When the deadline fires before the LLM verdict arrives,
the LLM runspace is abandoned and the Decision degrades **fail-closed** to
`ask` ("LLM assessment incomplete (<N> ms <Harness> deadline) — fail-closed").

```json
"answer_deadline_ms": { "Copilot": 28000, "Local": 28000 }
```

| Rule | Detail |
|---|---|
| Keys | Harness labels as detected (`Copilot`, `Local`; `ClaudeCode`/`Codex`/`DSH` allowed but pointless — their bare defaults are 600 s). |
| Absent key / absent block | No per-harness cap: the LLM `timeout_ms` budget governs, exactly as before this feature. |
| Validation | Load-time throw on non-int values; Copilot/Local entries must be `< 30000` (bare-default headroom). |
| Interplay | The existing hard cap (`timeout_ms + 2000`) still applies; the **effective** answer budget is `min(deadline, timeout_ms + 2000)`. The `llm_third_opinion` pair's effective timeout is likewise bounded by the deadline. |
| Registrations | Hook files/settings carry **no timeout keys** — single source of truth is this file. (The old `7200000` entries in registration files are obsolete and removed.) |

Rationale: harness timeouts are fail-open by contract on **all four**
harnesses, so the only fail-closed lever the hook owns is "always answer
before the timer". See ADR `docs/adr/0001-quad-contract-harness-adapter.md`
and `docs/Updates/Update-2026-11-14-copilot-harness-migration.md`.

## 10.6 `ask_notification` — toast + sound on ask decisions

**What it does:** pops a Windows toast notification and plays a sound whenever the hook decides `ask` (approval needed). Useful when the IDE is in the background or on another monitor — you hear/see the alert instead of wondering why the agent went quiet.

```json
"ask_notification": {
  "enabled": true,
  "popup": true,
  "sound": true,
  "sound_file": ""
}
```

| Field | Type | Default | Purpose |
|---|---|---|---|
| `enabled` | bool | `true` | Master switch. `false` = no notification at all. |
| `popup` | bool | `true` | Show toast popup. Falls back to NotifyIcon balloon tip if toast fails (RDP/VDI). |
| `sound` | bool | `true` | Play a sound. |
| `sound_file` | string | `""` | Path to a `.wav` file. Empty = `[console]::beep(800, 300)`. Missing file = beep fallback. |

- **Absent block = all defaults on.** Setting `enabled: false` alone is enough to disable.
- **Fire-and-forget:** the notification launches in a detached PowerShell process; it adds ~0ms to the hook's decision path and can never block, delay, or change the decision.
- Fires on ALL `ask` paths: local classification, LLM veto, LLM-down, check_blindspot, and hard-timeout.
- Validated at load time: wrong types (`enabled: "yes"`) throw and fail-closed the hook.
- Testing: env var `PRETOOLHOOK_ASKNOTIFY_MOCK=<dir>` makes the notifier write `<dir>\ask-notified.txt` instead of a real toast (used by `test/config/ask-notification/`).

## 10.7 `script_drilldown` — expand + classify statements of `-File` scripts

**What it does:** when a command invokes a script via `pwsh -File <script>.ps1`, the hook opens the file, splits it into statements using the same AST walker used for command lines, and classifies each statement as if it had been typed on the command line. The result is a numbered `[N]` list; every sub-command that came from a script is prefixed `<script:basename>` in both the log and the LLM prompt (e.g. `[2] <script:restore.ps1> Get-ChildItem $dir`). This closes the gap where an untrusted `pwsh -File some-script.ps1` was a single opaque token — now its contents are inspected, so a hidden `Remove-Item` inside the script still prompts.

```json
"script_drilldown": {
  "enabled": false,
  "runners": ["powershell"],
  "max_chained_files": 3,
  "max_file_bytes": 4096,
  "llm_scope": "count"
}
```

| Field | Type | Default | Purpose |
|---|---|---|---|
| `enabled` | bool | `false` | Master switch. **Ships disabled.** `false` (or an absent block) = byte-identical to before this feature. |
| `runners` | string[] | `["powershell"]` | Which runners' `-File` invocations are expanded. Implemented set is currently `{ "powershell" }`. An unknown name OR an empty array throws fail-closed (an empty list would silently arm zero matchers). |
| `max_chained_files` | int ≥ 1 | `3` | Max number of script files read per decision (chain/loop guard). Exceeding it fails closed. |
| `max_file_bytes` | int ≥ 1 | `4096` | Refuse to read a script larger than this; fail-closed ask. |
| `llm_scope` | `count`\|`exclude` | `count` | `count`: script-origin statements count toward `complex_min_subcommands` and appear in the LLM list. `exclude`: they are dropped from both — the LLM never sees them (only the wrapper entry counts). |

- **Trusted paths are never read.** A `-File` target matching `trusted_programs` / `trusted_programs_regex` is NOT opened; it behaves exactly as today (allow via the trust path). This keeps the repo's own `src\*.ps1` dev scripts out of scope by construction.
- **Fail-closed everywhere:** missing file, size cap, chain cap, recursion/loop detection, and unparseable content each produce a single ask with a specific reason (`script file not found: …`, `script too large to inspect (…)`, `max chained files exceeded (…)`, `recursive script invocation detected: …`).
- **Idempotent per decision:** the visited-file set is reset at the start of every classification (STEP 4), so a re-parse of the same line never double-counts.
- Validation runs whenever the block is present (even if `enabled: false`); properties prefixed `_` (e.g. `_comment_*`) are ignored.
- Testing: `test/config/script-drilldown/Run-Tests.ps1` (core + OFF-parity matrix, no network).

## 11. Editing checklist (any config change)

1. Valid JSON (no trailing commas) and valid regex in every pattern.
2. Run one suite immediately → catches fail-closed deadlocks while you can still act.
3. Run the full differential before committing.
4. Add/adjust test cases for every behavior-affecting change.
5. Commit on a feature branch; note the change in `PROGRESS.md`.
