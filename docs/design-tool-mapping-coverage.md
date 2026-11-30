# DESIGN - Tool mapping coverage and field-path fallback

Companion to `docs/spec-tool-mapping-coverage.md`.
Branch: `feat/tool-mapping-coverage`

--------------------------------------------------------------------------------
## 1. Architecture today

    Hook.ps1
      -> HookAdapter.Get-CommandFromInput      (command tools)
           Get-MappedToolNameField(tool_name_mapping)
           -> Get-InputFieldValue(dot-path)      single string

      -> Classifier.Invoke-Classify
           -> Classifier.Get-ToolGatePaths       (path tools)
                Get-MappedToolNameField(path_tool_mapping)
                -> Get-InputFieldValues(dot-path)  string[] (supports name[*])
                -> patch-text scan for apply_patch / edit_files
           -> Resolve-PathPolicy(system_paths / editable_paths / CWD / strictness)

`Get-MappedToolNameField` already resolves a tool to a mapping value using the
raw key first, then the kebab-cased lookup key
(`ConvertTo-ToolNameLookupKey`). That is the existing camelCase <-> snake_case
bridge and it is untouched.

The gap is one level lower: a mapping value names exactly one dot-path, and the
traversers return nothing when that single segment is absent. Nothing
distinguishes "field not sent" from "tool is safe", so a mapping miss is
indistinguishable from an allow.

--------------------------------------------------------------------------------
## 2. Design decision

Extend the mapping VALUE grammar from one dot-path to an ordered candidate list:

    "Write": "tool_input.file_path|tool_input.path"

Semantics: first non-empty wins; empty candidates are skipped, never fatal.

### Why this shape

- One line of config per tool. No new config keys, no schema migration.
- Keeps the existing raw/kebab lookup untouched.
- Serves every harness from one entry, so a mixed fleet (VS Code Copilot Chat
  sends `filePath`, the str_replace_editor family sends `path`) converges.
- Ordering is explicit and reviewable, unlike a hardcoded fallback list buried
  in the engine.
- Fails safe: if no candidate resolves, behaviour is exactly what it is today
  ("no path" -> allow for gated under normal, ask under strict).

### Alternatives rejected

| Alternative | Why rejected |
|---|---|
| Hardcode `file_path` -> `path` in `Get-InputFieldValues` | Magic, invisible in config, wrong for tools whose second field is `notebook_path` or `filePath` |
| Per-harness mapping tables (`path_tool_mapping.Copilot`, `.ClaudeCode`) | Large schema change, needs per-request harness detection to be correct, high regression risk |
| Auto-scan the payload for any string that looks like a path | Heuristic, could match a `content` blob, unpredictable prompts |
| Move `Write`/`Edit` to `intercept_tool_name` | They carry no command; would become exit 2 |
| Leave as-is and document only | The gate stays bypassed for 96-100% of Write/Edit traffic |

--------------------------------------------------------------------------------
## 3. Algorithm

    function Split-FieldPathCandidates([string] $FieldPath):
        if IsNullOrWhiteSpace -> return @()
        return @($FieldPath -split '\|' | ForEach-Object { $_.Trim() } | Where-Object { $_ })

    function Get-InputFieldValue(RawInput, FieldPath):
        foreach candidate in Split-FieldPathCandidates(FieldPath):
            walk dot-path (existing logic)
            if leaf is a non-empty string -> return it
        return $null

    function Get-InputFieldValues(RawInput, FieldPath):
        foreach candidate in Split-FieldPathCandidates(FieldPath):
            collect leaves for candidate (existing Recursive worker, [*] aware)
            if collected.Count -gt 0 -> emit collected; return      # first wins
        return                                                       # nothing

`Get-CommandFromInput` keeps its "object at path with a `.command` sub-field"
special case (VS Code Copilot shape). That block now runs per candidate instead
of once, so a composite mapping cannot disable it.

Complexity: O(candidates) extra splits, each a short string split. No hot-path
concern (one payload per tool call).

--------------------------------------------------------------------------------
## 4. Validation (ConfigLoader)

New helper `Assert-MappingValueShape` applied to every property of
`tool_name_mapping` and `path_tool_mapping`:

- value must be a non-empty string, else throw
- every `|`-separated segment must be non-empty, else throw
  (`a||b`, `|a`, `a|` are rejected)
- message names the mapping key and the offending tool so the failure is
  actionable, matching the existing style:
  `Configuration validation failed: 'path_tool_mapping.Write' has an empty candidate segment in 'a||b'`

This is load-time only, so a malformed mapping can never silently degrade a
gate. It mirrors the existing disjoint-list validation, which already fails
closed on misconfiguration.

--------------------------------------------------------------------------------
## 5. Config deltas (config.json, mirrored to config.local.json)

### 5.1 path_tool_mapping

| Tool | Before | After |
|---|---|---|
| `Write` | `tool_input.file_path` | `tool_input.file_path\|tool_input.path` |
| `Edit` | `tool_input.file_path` | `tool_input.file_path\|tool_input.path` |
| `MultiEdit` | `tool_input.file_path` | `tool_input.file_path\|tool_input.path` |

Unchanged: `NotebookEdit`, `create_file`, `replace_string_in_file`,
`multi_replace_string_in_file`, `insert_edit_into_file`, `edit_notebook_file`,
`create_new_jupyter_notebook`, `create_directory`, `create_new_workspace`.

### 5.2 strictness_gated_tool_name - remove pathless entries

| Tool | Reason | New home |
|---|---|---|
| `stop_powershell` | payload is `{shellId}` | `ignore_tool_name` |
| `kill_terminal` | no path field | `ignore_tool_name` |
| `runSubagent` | no path field; siblings `explore_subagent` / `search_subagent` / `execution_subagent` are already ignored | `ignore_tool_name` |
| `create_and_run_task` | executes a task, payload field unverified | unlisted -> `unknown` -> ask |

Retained: `apply_patch` and `edit_files` (patch-text extraction, proven),
plus all file tools that carry a path.

### 5.3 intercept_tool_name - remove commandless entries

| Tool | Reason | New home |
|---|---|---|
| `vscode_get_confirmation` | confirmation UI, executes nothing | `ignore_tool_name` |
| `vscode_get_confirmation_with_options` | same | `ignore_tool_name` |
| `vscode_get_terminal_confirmation` | same | `ignore_tool_name` |
| `run_vscode_command` | carries `commandId`, no `command` | unlisted -> ask |
| `run_notebook_cell` | executes notebook code, no `command` | unlisted -> ask |
| `install_extension` | installs software, no `command` | unlisted -> ask |
| `github_repo` | no `command` | unlisted -> ask |

Retained: `Bash`, `PowerShell`, `run_in_terminal`, `send_to_terminal` (mapped)
and `insert_edit_into_file`, `edit_notebook_file` (path branch).

Rationale for "unlisted" over "ignore": leaving a tool unlisted yields
`unknown` -> `ask` at exit 0. That preserves a human decision point for tools
that execute or install, whereas `ignore` would auto-allow them. Only
non-executing UI tools move to `ignore`.

### 5.4 ignore_tool_name - additions

From 5.2/5.3: `stop_powershell`, `kill_terminal`, `runSubagent`,
`vscode_get_confirmation`, `vscode_get_confirmation_with_options`,
`vscode_get_terminal_confirmation`.

Coverage gaps observed in real traffic: `github-mcp-server-get_file_contents`,
`github-mcp-server-list_pull_requests`, `github-mcp-server-search_code`,
`github-mcp-server-search_issues`, `list_powershell`, `list_sessions`,
`read_agent`, `rename_chat`.

All are read-only queries or chat metadata, so explicit allow is correct.

--------------------------------------------------------------------------------
## 6. Test plan (RED -> GREEN)

Suite: `test/config/tool-gate/Run-Tests.ps1` (already registered in
`src/Run-AllTests.ps1` as `tool-gate`).

### RED - add tests first, confirm they fail

New fixture `test/config/tool-gate/config.fallback.json`:

    strictness_gated_tool_name : ["Write", "Edit"]
    intercept_tool_name        : ["Bash"]
    ignore_tool_name           : ["Read"]
    path_tool_mapping          : Write, Edit -> tool_input.file_path|tool_input.path
    tool_name_mapping          : Bash -> tool_input.command|tool_input.cmd

| Test | Assertion | Pre-fix result |
|---|---|---|
| `Fallback-PathSecondUsed` | Write + `path` = system path -> ask | allow (RED) |
| `Fallback-FirstWins` | `file_path` editable + `path` system -> allow | allow (passes trivially, guards precedence after fix) |
| `Fallback-PathFirstWhenOnly` | Write + `file_path` system -> ask | ask (guard) |
| `Fallback-CommandSecondUsed` | Bash + `cmd` = `rm -rf /` -> ask | exit 2 (RED) |
| `Fallback-ArrayCandidates` | `replacements[*].filePath\|tool_input.file_path` -> ask | allow (RED) |
| `Validate-EmptySegment` | Load-Config throws on `a\|\|b` | loads fine (RED) |
| `Validate-TrailingSegment` | Load-Config throws on `a\|` | loads fine (RED) |
| `Coverage-GatedToolsHavePath` | every gated tool in `config.json` has a mapping or is patch-text | fails on stop_powershell etc. (RED) |
| `Coverage-InterceptToolsHaveCommand` | every intercept tool has a command mapping or a path mapping | fails on 7 tools (RED) |

### GREEN

Implement section 3 and 4, apply section 5, re-run. Then run the full
differential `src/Run-AllTests.ps1` to confirm no suite regressed.

--------------------------------------------------------------------------------
## 7. Compatibility and rollback

- Single-path mappings keep working byte-for-byte; `|` is opt-in.
- A config with no `|` behaves exactly as before, so older configs and the
  shipped fixtures are unaffected.
- Rollback is `git revert` of the branch; no data migration, no state files.

--------------------------------------------------------------------------------
## 8. Risks

| Risk | Mitigation |
|---|---|
| A tool mapped to a second field that is user-controlled text could cause a spurious ask | Candidates are explicit config, reviewed per tool; no payload scanning |
| Removing tools from `intercept_tool_name` changes hard-block to ask | Intended: exit 2 is a Fatal path, ask preserves the decision point; covered by tests |
| `create_and_run_task` now asks on every call | Documented in the spec; a verified payload field can move it to `intercept_tool_name` later |
| `config.local.json` drifts from `config.json` | Both are updated in this change; only `config.json` is tracked (`.gitignore`) |
| Byte-order/encoding regressions in ASCII-only runners | New test code and docs stay pure ASCII |
