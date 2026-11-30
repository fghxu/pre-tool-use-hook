# SPEC - Tool mapping coverage and field-path fallback

Status: implemented on branch `feat/tool-mapping-coverage`
Date: 2026-11-30
Supersedes: nothing (extends `docs/config-json-guide.md`)

--------------------------------------------------------------------------------
## 1. Problem statement

The hook routes every tool through one of three name lists, and each list
depends on extracting a value out of the tool payload:

| List | Requires | Mapping key | Behaviour when the field is missing |
|---|---|---|---|
| `intercept_tool_name` | a command string | `tool_name_mapping` | Fatal, exit 2, `permissionDecision: ask` |
| `strictness_gated_tool_name` | a file path | `path_tool_mapping` | silently `allow` ("no path; normal mode") |
| `ignore_tool_name` | nothing | none | allow (still subject to the absolute `system_paths` rule) |

Both failure modes are silent. Evidence collected from the 1351 real
preToolUse records under `c:\temp\logs\prehook\*.records.jsonl` (last 30 days):

1. **Silent bypass on `Write` / `Edit`.** `path_tool_mapping` declares
   `tool_input.file_path`, but real traffic uses `path`:
   - `Write`: `path` 102 records, `file_path` 4 records
   - `Edit`: `path` 21 records, `file_path` 0 records
   With `path` present the engine reports "no path" and allows. A write to
   `C:\Windows\System32` is allowed under both names. The system path gate is
   effectively disabled for 96-100% of real Write/Edit traffic.

2. **Hard block on command tools that carry no command.** Seven names sit in
   `intercept_tool_name` with no `tool_name_mapping` entry and no `command`
   field: `run_vscode_command`, `run_notebook_cell`, `install_extension`,
   `github_repo`, `vscode_get_confirmation`,
   `vscode_get_confirmation_with_options`, `vscode_get_terminal_confirmation`.
   Each returns exit 2 ("could not extract command from input") on every call.

3. **Dead gates.** `stop_powershell`, `kill_terminal`, `runSubagent` and
   `create_and_run_task` are in `strictness_gated_tool_name` but have no path
   in their payload (`stop_powershell` carries only `shellId`). The gate never
   fires, so the entry implies protection that does not exist.

4. **Coverage gaps.** Eight tools observed in real traffic are in no list, so
   they resolve to `unknown` and prompt on every call.

--------------------------------------------------------------------------------
## 2. Definitions

- **Candidate field path** - one mapping value that lists several dot-paths
  separated by `|`, tried left to right. Example:
  `tool_input.file_path|tool_input.path`. The first candidate that yields a
  non-empty value wins. Added by this spec.
- **Path tool** - a tool whose payload contains a write-target path.
- **Command tool** - a tool whose payload contains a shell command string.
- **Pathless / commandless tool** - a tool that has neither; it cannot be
  gated by path policy or classified by command policy.

--------------------------------------------------------------------------------
## 3. Requirements

### R1 - Candidate field paths are supported

A mapping value may contain `|`-separated dot-paths. Extraction tries them in
order and stops at the first candidate that produces at least one non-empty
value. A candidate that resolves to nothing is skipped without error.

Applies to both `path_tool_mapping` (via `Get-InputFieldValues`) and
`tool_name_mapping` (via `Get-InputFieldValue`).

Acceptance:
- AC1 `Write` with only `tool_input.path` = `C:\Windows\x.dll` under a mapping
  of `tool_input.file_path|tool_input.path` asks (today: allows).
- AC2 When both fields are present the first candidate wins; a `file_path`
  pointing at an editable location and a `path` pointing at a system path
  allows, proving precedence.
- AC3 A command tool mapped as `tool_input.command|tool_input.cmd` is
  classified from `cmd` when `command` is absent.
- AC4 Existing single-path mappings behave exactly as before.

### R2 - Mapping values are validated at load time

`Load-Config` rejects a mapping value that is not a non-empty string, or that
contains an empty `|` segment (`a||b`, `|a`, `a|`).

Acceptance:
- AC5 `Load-Config` throws for `"tool_input..a"`-style empty segments.
- AC6 Valid single and multi-candidate values load unchanged.

### R3 - Every gated tool can actually produce a path

Each entry in `strictness_gated_tool_name` must either have a
`path_tool_mapping` entry or belong to the documented patch-text set
(`apply_patch`, `edit_files`).

Acceptance:
- AC7 A regression test loads the repo `config.json` and asserts this.

### R4 - Every intercepted tool can actually produce a command

Each entry in `intercept_tool_name` must either have a `tool_name_mapping`
entry or a `path_tool_mapping` entry (the path branch is evaluated first for
`insert_edit_into_file` / `edit_notebook_file`).

Acceptance:
- AC8 A regression test loads the repo `config.json` and asserts this.

### R5 - `Write` / `Edit` / `MultiEdit` cover both payload families

Their mappings become `tool_input.file_path|tool_input.path`.

Acceptance:
- AC9 Covered by AC1/AC2 against the fixture, and by AC10 against the repo
  config.

### R6 - List placement matches payload capability

- Pathless tools leave `strictness_gated_tool_name`.
- Commandless tools leave `intercept_tool_name`.
- Tools removed from a list are either added to `ignore_tool_name` (explicit
  allow) or left unlisted (falls through to `unknown`, which asks).

Acceptance:
- AC11 The coverage tests (AC7/AC8) pass for the shipped config.

--------------------------------------------------------------------------------
## 4. Non-goals

- No change to `system_paths` semantics or to the absolute system-path rule.
- No per-harness mapping tables. A single mapping serves every harness.
- No change to exit-code semantics. `unknown` stays exit 0 / ask; the Fatal
  exit 2 path is preserved for genuinely malformed input.
- No new detection of harness type. `ConvertTo-ToolNameLookupKey` (kebab
  lookup) is unchanged.
- `create_and_run_task` is deliberately left unlisted (ask) rather than
  ignored, because it executes a task and its payload field is unverified.

--------------------------------------------------------------------------------
## 5. Evidence appendix

### 5.1 Authoritative schema source (preferred over any remote branch)

The installed extension ships the ground truth for the running build:

    %LOCALAPPDATA%\Programs\Microsoft VS Code Insiders\<hash>\resources\app\extensions\copilot\package.json
      -> contributes.languageModelTools[].inputSchema

Verified on `copilot-chat 0.49.2026051504` / VS Code Insiders `39.8.8`:

| Contributed name | ToolName | inputSchema fields | Config mapping | |
|---|---|---|---|---|
| `copilot_createFile` | `create_file` | `filePath, content` | `tool_input.filePath` | ok |
| `copilot_createDirectory` | `create_directory` | `dirPath` | `tool_input.dirPath` | ok |
| `copilot_replaceString` | `replace_string_in_file` | `filePath, oldString, newString` | `tool_input.filePath` | ok |
| `copilot_multiReplaceString` | `multi_replace_string_in_file` | `explanation, replacements[].filePath` | `replacements[*].filePath` | ok |
| `copilot_insertEdit` | `insert_edit_into_file` | `explanation, filePath, code` | `tool_input.filePath` | ok |
| `copilot_editNotebook` | `edit_notebook_file` | `filePath, cellId, newCode, language, editType` | `tool_input.filePath` | ok |
| `copilot_applyPatch` | `apply_patch` | `input, explanation` | patch-text scan reads `input` | ok |
| `copilot_readFile` | `read_file` | `filePath, startLine, endLine` | (ignore) | ok |
| `copilot_createNewWorkspace` | `create_new_workspace` | **`query`** | was `workspacePath` | **removed** |
| `copilot_createNewJupyterNotebook` | `create_new_jupyter_notebook` | **`query`** | was `filePath` | **removed** |
| `copilot_editFiles` | `edit_files` | *(none declared - placeholder)* | patch-text scan | ok |

`Write` / `Edit` / `MultiEdit` are not VS Code tool names; they belong to the
Claude-compatible family. Their `file_path` / `notebook_path` fields are
confirmed in the same bundle (`dist/extension.js` maps
`Edit|MultiEdit|Write -> file_path`, `NotebookEdit -> notebook_path`), while
recorded Copilot CLI traffic carries `path`. Hence the candidate list.

`create_new_workspace` and `create_new_jupyter_notebook` accept only a
natural-language `query`, so no path exists to gate. They are now unlisted,
which resolves to `unknown` -> `ask` and preserves a human decision point for
a tool that writes files.

### 5.2 Recorded payloads

Command used to build the inventory (read-only):

    Get-ChildItem c:\temp\logs\prehook\*.records.jsonl      # last 30 days
    # per record: raw.tool_name + raw.tool_input property names
    # synthetic probes excluded (no session_id / transcript_path / cwd)

Results that drive the config deltas:

| Tool | Observed payload fields | Records |
|---|---|---|
| `Write` | `path,file_text` | 102 |
| `Write` | `file_path,file_text` | 4 |
| `Edit` | `path,old_str,new_str` | 21 |
| `stop_powershell` | `shellId` | 1 |
| `read_powershell` | `shellId,delay` | 13 |
| `create_file` | `filePath,content` | 33 |
| `replace_string_in_file` | `filePath,oldString,newString` | 11 |
| `run_in_terminal` | `command,explanation,goal,mode` | 119 |
| `Bash` | `command,description` | 695 |
| `github-mcp-server-*` | `owner,repo,path,query` | 8 |
| `rename_chat` | `title,automatic` | 19 |
| `read_agent` | `agent_id,wait,timeout` | 1 |
