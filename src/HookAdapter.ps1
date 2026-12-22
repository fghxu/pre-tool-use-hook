# HookAdapter.ps1 - IDE detection, I/O formatting, output shaping
# Dot-sourced by Hook.ps1

function Get-IdeDetection {
    param([PSCustomObject]$InputObject)

    # Detect-IDE's early returns are decisive. Its final majority-vote fallback
    # is not, and must select the host-OS default for outer-shell resolution.
    $probe = $InputObject
    if ($null -eq $probe) {
        return [PSCustomObject]@{ IDE = 'ClaudeCode'; Decisive = $true }
    }
    $decisive = $true
    if ($probe.PSObject.Properties.Name -contains 'toolName' -and $null -ne $probe.toolName) {
        return [PSCustomObject]@{ IDE = 'Copilot'; Decisive = $true }
    }
    if ($probe.PSObject.Properties.Name -contains 'dsh' -and $null -ne $probe.dsh -and $probe.dsh.harness -ceq 'DeepSeek Harness') {
        return [PSCustomObject]@{ IDE = 'DSH'; Decisive = $true }
    }
    if ($probe.PSObject.Properties.Name -contains 'tool_use_id' -and "$($probe.tool_use_id)" -match '__vscode-') {
        return [PSCustomObject]@{ IDE = 'Local'; Decisive = $true }
    }
    if (($probe.PSObject.Properties.Name -contains 'turn_id' -and $probe.turn_id) -or
        ($probe.PSObject.Properties.Name -contains 'model' -and $probe.model)) {
        return [PSCustomObject]@{ IDE = 'Codex'; Decisive = $true }
    }
    if ($probe.transcript_path) {
        if ("$($probe.transcript_path)" -match 'GitHub\.copilot-chat') {
            return [PSCustomObject]@{ IDE = 'Copilot'; Decisive = $true }
        }
        if ("$($probe.transcript_path)" -match '\.claude') {
            return [PSCustomObject]@{ IDE = 'ClaudeCode'; Decisive = $true }
        }
    }
    $hasTimestamp = $probe.PSObject.Properties.Name -contains 'timestamp'
    $timestamp = if ($hasTimestamp) { $probe.timestamp } else { $null }
    $isoTimestamp = ($timestamp -is [datetime]) -or ($timestamp -is [string] -and "$timestamp" -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}')
    if ($isoTimestamp -and -not $probe.PSObject.Properties.Name.Contains('permission_mode') -and -not $probe.PSObject.Properties.Name.Contains('dsh')) {
        return [PSCustomObject]@{ IDE = 'Copilot'; Decisive = $true }
    }

    $claudeVotes = 0
    $copilotVotes = 0
    if ($probe.hook_event_name -ceq 'PreToolUse') { $claudeVotes++ }
    elseif ($probe.hook_event_name -ceq 'preToolUse') { $copilotVotes++ }
    if ($probe.PSObject.Properties.Name -contains 'tool_use_id' -and $probe.tool_use_id) { $claudeVotes++ }
    else { $copilotVotes++ }
    if ($timestamp -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z?$') { $claudeVotes++ }
    elseif ("$timestamp" -match '^\d{10,13}$') { $copilotVotes++ }
    $decisive = $false
    $ide = if ($claudeVotes -ge $copilotVotes) { 'ClaudeCode' } else { 'Copilot' }
    return [PSCustomObject]@{ IDE = $ide; Decisive = $decisive }
}

function Resolve-OuterShell {
    param(
        [string]$HostOs,
        [string]$IDE,
        [bool]$Decisive = $true,
        [string]$ToolName,
        $Config
    )
    if ($script:OuterShellOverride) {
        return [PSCustomObject]@{ Shell = $script:OuterShellOverride; Source = 'override'; RuleIndex = -1 }
    }
    if ($HostOs -notin @('windows', 'linux', 'macos')) { throw "invalid host OS: $HostOs" }
    $rules = Get-DefaultShellRules
    $defaults = @{ windows = 'powershell'; linux = 'bash'; macos = 'bash' }
    if ($Config -and $Config.PSObject.Properties['shell_resolution']) {
        $resolution = $Config.shell_resolution
        if ($resolution.PSObject.Properties['rules'] -and $null -ne $resolution.rules) { $rules = @($resolution.rules) }
        if ($resolution.PSObject.Properties['default']) {
            foreach ($os in @('windows', 'linux', 'macos')) {
                if ($resolution.default.PSObject.Properties[$os]) { $defaults[$os] = "$($resolution.default.$os)" }
            }
        }
    }
    if (-not $Decisive) {
        return [PSCustomObject]@{ Shell = $defaults[$HostOs]; Source = 'os-default(ide-uncertain)'; RuleIndex = -1 }
    }
    $knownIde = @('Copilot', 'Local', 'ClaudeCode', 'Codex', 'DSH')
    $candidates = @()
    if ($knownIde -contains $IDE) {
        $candidates = @(
            @{ os = $HostOs; ide = $IDE; tool = $ToolName },
            @{ os = $HostOs; ide = $IDE; tool = '*' },
            @{ os = $HostOs; ide = '*'; tool = '*' }
        )
    }
    foreach ($candidate in $candidates) {
        for ($i = 0; $i -lt $rules.Count; $i++) {
            $rule = $rules[$i]
            if ("$($rule.os)" -eq $candidate.os -and "$($rule.ide)" -eq $candidate.ide -and "$($rule.tool)" -eq $candidate.tool) {
                return [PSCustomObject]@{ Shell = "$($rule.shell)"; Source = 'table'; RuleIndex = $i }
            }
        }
    }
    return [PSCustomObject]@{ Shell = $defaults[$HostOs]; Source = 'os-default'; RuleIndex = -1 }
}

function Detect-IDE {
    param([PSCustomObject]$InputObject)

    # Edge case: null input object - default to "ClaudeCode"
    if ($null -eq $InputObject) {
        [Console]::Error.WriteLine("HookAdapter: Warning: Detect-IDE received null InputObject, defaulting to ClaudeCode")
        return "ClaudeCode"
    }

    # Four signals, each votes ClaudeCode or Copilot:
    #
    # Signal 1: hook_event_name field
    #   "PreToolUse" (PascalCase P,T,U) -> ClaudeCode
    #   "preToolUse" (camelCase p,t,U) -> Copilot
    #
    # Signal 2: tool_use_id field
    #   Present and non-null -> ClaudeCode
    #   Absent or null -> Copilot
    #
    # Signal 3: timestamp format
    #   Matches ISO 8601 with ms: '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z?$' -> ClaudeCode
    #   Matches Unix epoch (10-13 digits): '^\d{10,13}$' -> Copilot
    #
    # Signal 4: transcript_path (decisive when present ? the KEY differentiator)
    #   Contains "GitHub.copilot-chat" -> Copilot (VS Code Copilot)
    #   Contains ".claude" -> ClaudeCode
    #
    # Signal 4 is decisive because VS Code Copilot shares Claude Code's protocol
    # (PascalCase hook_event_name, ISO timestamp, tool_use_id). The transcript_path
    # is the only field that reliably identifies the IDE.
    #
    # Signal 8: ISO-8601 "timestamp" present AND "permission_mode" absent
    #   (decisive) -> Copilot. Replaces the 1.141-era Signal 7 rule
    #   ("timestamp AND NOT tool_use_id"), which VS Code 1.148 broke by
    #   injecting a Claude-style "call_<24hex>" tool_use_id (no "__vscode-"
    #   suffix) into the Copilot payload while still omitting transcript_path.
    #   The documented contract is the anchor now: the Copilot "VS Code
    #   compatible" preToolUse payload (docs.github.com/en/copilot/reference/
    #   hooks-reference) is hook_event_name / session_id / timestamp (ISO 8601
    #   string) / cwd / tool_name / tool_input - it has NO tool_use_id and NO
    #   permission_mode field. Claude Code's payload always carries
    #   permission_mode + transcript_path and NEVER a timestamp.
    #   Census of 10738 recorded payloads (c:\temp\logs\prehook, 2026-11-29):
    #     Claude Code CLI : timestamp present 0/22 (permission_mode 22/22)
    #     Copilot shapes  : ISO timestamp present in every non-Claude family
    #     "Claude + timestamp + .claude transcript" = 235 records, all
    #     call_testNNN test fixtures, and Signal 4 resolves them first anyway.
    #   Codex (turn_id) and DSH (dsh) also carry a timestamp but are caught by
    #   their own decisive signals earlier.
    #
    # Majority vote wins for signals 1-3. If signal 4 or 8 fires, it overrides.
    # Default tie goes to "ClaudeCode".
    #
    # Signal -1 (decisive, quad-contract migration F1 2026-11-14): camelCase
    #   "toolName" property present -> Copilot. The Copilot harness (shared
    #   runtime with the Copilot CLI) is the only one that sends camelCase
    #   payload fields. This must outrank the Signal 2 snake_case vote: the
    #   PascalCase-alias shape carries tool_use_id + ISO timestamp alongside
    #   toolName and otherwise masquerades as ClaudeCode (HC-01b, the
    #   2026-11-13 incident). Checked by property PRESENCE, before every
    #   other signal.
    #
    # Signal 0b now returns "Local" (F1): the deprecated VS Code Local agent
    #   sends the Claude-protocol shape with tool_use_id ending __vscode-.
    #   It was labelled "Copilot" before the 1.146 harness split; the label
    #   moves to "Local" so its logs get the ".local" suffix and the
    #   workspace_roots gate keeps covering it (amendment 7.3.1).

    # Signal -1 (decisive, F1): camelCase toolName property present -> Copilot.
    if ($InputObject.PSObject.Properties.Name -contains "toolName" -and
        $null -ne $InputObject.toolName) {
        return "Copilot"
    }

    # Signal 0: dsh field - unique to the DeepSeek Harness bridge (decisive)
    # The dsh-plugin-pretoolhook bridge wraps every intercepted tool call in a
    # Claude Code PreToolUse-shaped payload and stamps it with a `dsh` object
    # whose `harness` is exactly "DeepSeek Harness". No other IDE sends this
    # field, so its presence is decisive and must fire before every other
    # signal (the payload also carries tool_use_id + ISO timestamp, which would
    # otherwise vote ClaudeCode).
    if ($InputObject.PSObject.Properties.Name -contains "dsh" -and $null -ne $InputObject.dsh) {
        $dshHarness = $InputObject.dsh.harness
        if ($dshHarness -ceq "DeepSeek Harness") {
            return "DSH"
        }
    }

    # Signal 0b: tool_use_id contains "__vscode-" -> VS Code Local agent (decisive)
    # The deprecated VS Code Local harness shares Claude Code's protocol
    # (PascalCase, ISO timestamp, tool_use_id present) but its tool_use_id
    # always ends with __vscode-<uuid>. F1 (2026-11-14) relabels this "Local"
    # (was "Copilot" pre-split) so the log suffix becomes ".local" and the
    # workspace_roots gate keeps covering it (amendment 7.3.1).
    # This must fire BEFORE the Codex signals to avoid misdetection.
    if ($InputObject.PSObject.Properties.Name -contains "tool_use_id" -and
        $InputObject.tool_use_id -match '__vscode-') {
        return "Local"
    }

    # Signal 5: turn_id field ? unique to Codex CLI (decisive)
    if ($InputObject.PSObject.Properties.Name -contains "turn_id" -and $InputObject.turn_id) {
        return "Codex"
    }

    # Signal 6: model field ? unique to Codex CLI (decisive)
    if ($InputObject.PSObject.Properties.Name -contains "model" -and $InputObject.model) {
        return "Codex"
    }

    $signals = @{ Claude = 0; Copilot = 0 }

    # Signal 1: hook_event_name
    if ($InputObject.hook_event_name) {
        if ($InputObject.hook_event_name -ceq "PreToolUse") {
            $signals.Claude++
        }
        elseif ($InputObject.hook_event_name -ceq "preToolUse") {
            $signals.Copilot++
        }
    }

    # Signal 2: tool_use_id presence
    if ($InputObject.PSObject.Properties.Name -contains "tool_use_id" -and $InputObject.tool_use_id) {
        $signals.Claude++
    }
    else {
        $signals.Copilot++
    }

    # Signal 3: timestamp format
    $ts = $InputObject.timestamp
    if ($ts -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z?$') {
        $signals.Claude++
    }
    elseif ($ts -match '^\d{10,13}$') {
        $signals.Copilot++
    }

    # Signal 4: transcript_path - decisive when present
    # VS Code Copilot sets transcript_path to ...\GitHub.copilot-chat\transcripts\...
    # Claude Code sets it to ...\.claude\projects\...
    if ($InputObject.transcript_path) {
        if ($InputObject.transcript_path -match 'GitHub\.copilot-chat') {
            return "Copilot"
        }
        elseif ($InputObject.transcript_path -match '\.claude') {
            return "ClaudeCode"
        }
    }

    # Signal 8: ISO-8601 "timestamp" present AND "permission_mode" absent
    #   -> Copilot (decisive). Replaces the 1.141-era Signal 7 rule
    #   ("timestamp AND NOT tool_use_id"): VS Code 1.148 started injecting a
    #   Claude-style "call_<24hex>" tool_use_id (no "__vscode-" suffix) into the
    #   Copilot payload while still omitting transcript_path, which made the old
    #   pairing dead and sent every Copilot decision to .claude.log.
    #   Checked by property PRESENCE (not truthiness) because ConvertFrom-Json
    #   turns an ISO timestamp into a System.DateTime and an epoch 0 is falsy.
    $hasTimestamp = $InputObject.PSObject.Properties.Name -contains "timestamp"
    $tsValue = if ($hasTimestamp) { $InputObject.timestamp } else { $null }
    $tsIsIso = ($tsValue -is [datetime]) -or
               ($tsValue -is [string] -and $tsValue -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}')
    $hasPermissionMode = $InputObject.PSObject.Properties.Name -contains "permission_mode"
    # A `dsh` marker - even with an unrecognized harness value - means the
    # payload came from a bridge, not from the Copilot harness (the documented
    # Copilot payload has no `dsh` field). Let those fall through to the
    # majority vote instead of re-labelling them.
    $hasDshMarker = $InputObject.PSObject.Properties.Name -contains "dsh"
    if ($tsIsIso -and -not $hasPermissionMode -and -not $hasDshMarker) {
        return "Copilot"
    }

    # Fallback: majority vote of signals 1-3 (used when transcript_path is absent)
    # Majority vote; tie goes to ClaudeCode
    if ($signals.Claude -ge $signals.Copilot) {
        return "ClaudeCode"
    }
    else {
        return "Copilot"
    }
}

# =============================================================================
# Boundary normalizer (quad-contract migration F1, 2026-11-14)
#
# The Copilot harness speaks camelCase (toolName/toolArgs/sessionId, and the
# PascalCase-alias shape may also carry tool_use_id + ISO timestamp). Every
# internal consumer (command extraction, tool gates, path policy, logging)
# reads snake_case. ConvertTo-CanonicalPayload rewrites the PARSED payload
# in place right after JSON parse (Hook.ps1 Step 3.5), so the rest of the
# pipeline never sees camelCase field names. The tool NAME value stays raw
# (kebabing applies to lookup keys only - see ConvertTo-ToolNameLookupKey).
# snake_case payloads pass through untouched.
# =============================================================================

function ConvertTo-CanonicalPayload {
    param([PSCustomObject]$InputObject)

    if ($null -eq $InputObject) { return $null }

    # camel -> snake field renames. 'timestamp' is deliberately NOT touched:
    # detection reads only its presence/format, and ConvertFrom-Json already
    # coerces it (ISO -> DateTime, epoch -> number).
    $renames = [ordered]@{
        toolName  = 'tool_name'
        toolArgs  = 'tool_input'
        sessionId = 'session_id'
        turnId    = 'turn_id'   # defensive: camel alias of the Codex field
    }
    $props = $InputObject.PSObject.Properties
    foreach ($camel in $renames.Keys) {
        if (-not $props[$camel]) { continue }
        $snake = $renames[$camel]
        # Fail-closed on a mixed payload: an existing non-null snake field
        # wins over the camel duplicate (the canonical spelling is authoritative).
        if (-not $props[$snake] -or $null -eq $props[$snake].Value) {
            $InputObject | Add-Member -MemberType NoteProperty -Name $snake -Value $props[$camel].Value -Force
        }
        $InputObject.PSObject.Properties.Remove($camel)
    }
    return $InputObject
}

function ConvertTo-ToolNameLookupKey {
    <#
    Kebab-cases a tool name for config LOOKUP only (intercept/ignore/gated
    lists, tool_name_mapping, path_tool_mapping): camelCase boundaries become
    '_-' splits and the result is lowercased (runInTerminal -> run_in_terminal,
    Bash -> bash). Names already in snake_case (mcp__server__tool) pass
    through lowercased. Log lines and records keep the RAW name.
    #>
    param([string]$ToolName)
    if ([string]::IsNullOrWhiteSpace($ToolName)) { return $ToolName }
    # -creplace: the boundary regex is case-SENSITIVE on purpose (-replace would
    # treat [A-Z] as case-insensitive and split every letter pair).
    return (($ToolName -creplace '([a-z0-9])([A-Z])', '$1_$2').ToLowerInvariant())
}

function Test-ToolNameListMatch {
    <#
    Membership test for intercept/ignore/gated tool lists (F1): matches the
    RAW name OR its kebab'd lookup key, case-insensitively (-in). Raw-first
    keeps every existing PascalCase config entry (Bash, Write, MultiEdit)
    matching exactly as before; the kebab leg lets camelCase harness names
    (runInTerminal) hit snake_case config entries (run_in_terminal).
    #>
    param([string]$ToolName, $List)
    if (-not $List -or [string]::IsNullOrWhiteSpace($ToolName)) { return $false }
    if ($ToolName -in $List) { return $true }
    $key = ConvertTo-ToolNameLookupKey $ToolName
    return ($key -ne $ToolName -and $key -in $List)
}

function Get-MappedToolNameField {
    <#
    Resolves the config mapping value (tool_name_mapping / path_tool_mapping)
    for a tool name (F1): exact raw key first (case-insensitive, exactly the
    pre-F1 '$mappingKeys -contains $toolName' test), then the kebab'd lookup
    key. Returns $null when neither key is present.
    #>
    param([string]$ToolName, $Mapping)
    if (-not $Mapping -or [string]::IsNullOrWhiteSpace($ToolName)) { return $null }
    $names = @($Mapping.PSObject.Properties.Name)
    if ($names -contains $ToolName) { return $Mapping.$ToolName }
    $key = ConvertTo-ToolNameLookupKey $ToolName
    if ($key -ne $ToolName -and $names -contains $key) { return $Mapping.$key }
    return $null
}

# =============================================================================
# Answer deadline (F3, quad-contract migration 2026-11-14)
#
# config answer_deadline_ms keeps our verdict BELOW the harness's own kill
# timer so a produced verdict is never discarded. These helpers are the
# testable seam; Hook.ps1 Steps 8a/8b/8c apply them.
# =============================================================================

function Get-AnswerDeadlineBudgetMs {
    <#
    Effective answer budget in ms for a detected harness: the configured
    answer_deadline_ms entry for that harness, clamped to
    min(deadline, llm timeout_ms + 2000) when the LLM wait is enabled
    (the wait may not outlive the deadline). Returns 0 when no deadline
    applies (key absent / harness not listed) - the harness timer governs.
    #>
    param($Config, [string]$IDE)
    if (-not $Config) { return 0 }
    $props = $Config.PSObject.Properties
    if (-not $props['_answerDeadlines']) { return 0 }
    $ad = $props['_answerDeadlines'].Value
    if (-not $ad) { return 0 }
    $adProps = $ad.PSObject.Properties
    if (-not $adProps[$IDE]) { return 0 }
    $budget = 0
    try { $budget = [long]$adProps[$IDE].Value } catch { return 0 }
    if ($budget -lt 1) { return 0 }
    $llm = $null
    if ($props['_compiled'] -and $props['_compiled'].Value -and
        $props['_compiled'].Value.PSObject.Properties['llmSecondOpinion']) {
        $llm = $props['_compiled'].Value.llmSecondOpinion
    }
    if ($llm -and $llm.Enabled) {
        $wait = [long]$llm.TimeoutMs + 2000
        if ($wait -lt $budget) { $budget = $wait }
    }
    return $budget
}

function New-AnswerDeadlineAskResult {
    <#
    Fail-closed Decision when the answer deadline passed before a verdict
    was ready. Reason template is CONTRACTUAL (Update doc 7.3.3, pinned by
    HC-24): 'LLM assessment incomplete (<N> ms <Harness> answer deadline) -
    fail-closed'. ExitCode 0 - this is a Decision, not a Fatal failure.
    #>
    param([PSCustomObject]$ClassifyResult, [string]$IDE, [long]$BudgetMs)
    $reason = "LLM assessment incomplete ($BudgetMs ms $IDE answer deadline) - fail-closed"
    $base = if ($ClassifyResult) { $ClassifyResult } else { [PSCustomObject]@{} }
    return [PSCustomObject]@{
        Decision    = 'ask'
        Reason      = $reason
        ExitCode    = 0
        IDE         = $IDE
        ToolName    = $base.ToolName
        Command     = $base.Command
        SubResults  = @()
        IsSkipped   = $false
        IsUnknown   = $false
    }
}

function Get-InputFieldValue {
    <# Traverse a dot-path (e.g. 'tool_input.file_path') on the raw input object.
       Returns the trimmed string value, or $null if any segment is missing/empty. #>
    param([PSCustomObject]$RawInput, [string]$FieldPath)
    if (-not $FieldPath) { return $null }
    $current = $RawInput
    foreach ($part in ($FieldPath -split '\.')) {
        if ($null -eq $current) { return $null }
        if ($current.PSObject.Properties.Name -contains $part) {
            $current = $current.$part
        }
        else { return $null }
    }
    if ($current -is [string] -and $current.Trim().Length -gt 0) { return $current.Trim() }
    return $null
}

function Get-InputFieldValues {
    <# Like Get-InputFieldValue, but a mapping segment may end with [*] to
       enumerate a JSON array and collect a leaf from each element. Example:
       'tool_input.replacements[*].filePath' yields one filePath per replacement.
       Scalar dot-paths (no [*]) return a single-element array. Missing segments
       or a non-array at [*] collect nothing (caller treats empty as fail-safe). #>
    param([PSCustomObject]$RawInput, [string]$FieldPath)
    if ([string]::IsNullOrWhiteSpace($FieldPath) -or $null -eq $RawInput) { return }
    $collected = [System.Collections.Generic.List[string]]::new()
    $segments = @($FieldPath -split '\.')
    [void](Resolve-FieldPathLeaves -Node $RawInput -Index 0 -Segments $segments -Collected $collected)
    foreach ($s in $collected) { $s }
}

function Resolve-FieldPathLeaves {
    <# Recursive worker for Get-InputFieldValues. Walks $Segments from $Index;
       appends each non-empty string leaf to $Collected. A `name[*]` segment
       enumerates an array property (any other shape collects nothing). #>
    param($Node, [int]$Index, [string[]]$Segments, $Collected)
    if ($null -eq $Node) { return }
    if ($Index -ge $Segments.Count) { return }
    $seg = $Segments[$Index]
    if ($seg -match '^([^\[\]]+)\[\*\]$') {
        $name = $Matches[1]
        if (-not ($Node.PSObject.Properties.Name -contains $name)) { return }
        $child = $Node.$name
        if (-not ($child -is [System.Collections.IList])) { return }
        foreach ($el in $child) {
            Resolve-FieldPathLeaves -Node $el -Index ($Index + 1) -Segments $Segments -Collected $Collected
        }
        return
    }
    if (-not ($Node.PSObject.Properties.Name -contains $seg)) { return }
    if ($Index -eq $Segments.Count - 1) {
        $leaf = $Node.$seg
        if ($leaf -is [string] -and $leaf.Trim().Length -gt 0) { $Collected.Add($leaf.Trim()) }
        return
    }
    Resolve-FieldPathLeaves -Node $Node.$seg -Index ($Index + 1) -Segments $Segments -Collected $Collected
}

function Get-CommandFromInput {
    param([PSCustomObject]$RawInput, [PSCustomObject]$Config)

    # Edge case: null RawInput - return null immediately
    if ($null -eq $RawInput) {
        return $null
    }

    $toolName = $RawInput.tool_name
    $mapping = $Config.tool_name_mapping

    # Edge case: null/empty tool_name_mapping - skip mapping lookup
    $mappingKeys = @()
    if ($mapping) {
        try {
            $mappingKeys = @($mapping.PSObject.Properties.Name)
        }
        catch {
            # If we can't inspect mapping properties, skip mapping lookup
        }
    }

    # Look up tool_name in config.tool_name_mapping (only if mapping has keys).
    # F1: exact raw key first, then the kebab'd lookup key (runInTerminal ->
    # the run_in_terminal mapping entry).
    if ($mappingKeys.Count -gt 0 -and $toolName) {
        $fieldPath = Get-MappedToolNameField -ToolName $toolName -Mapping $mapping

        # If fieldPath is null/empty, skip mapping and fall through to heuristic
        if ($fieldPath) {
            $mapped = Get-InputFieldValue -RawInput $RawInput -FieldPath $fieldPath
            if ($mapped) { return $mapped }
            # Object at path with .command sub-field (VS Code Copilot pattern)
            $pathParts = $fieldPath -split '\.'
            $current = $RawInput
            foreach ($part in $pathParts) {
                if ($null -eq $current) { break }
                if ($current.PSObject.Properties.Name -contains $part) { $current = $current.$part } else { $current = $null; break }
            }
            if ($null -ne $current -and $current -isnot [string] -and ($current.PSObject.Properties.Name -contains 'command') -and $current.command -is [string]) {
                $trimmed = $current.command.Trim()
                if ($trimmed.Length -gt 0) { return $trimmed }
            }
        }
        # Fall through to heuristic - mapping path didn't yield a usable string
    }

    # Heuristic: walk the RawInput for any string field that looks like a command
    # (contains shell operators | ; &&, known command prefixes from config)
    $commandPattern = '[|;&]|&&|\|\|'
    $knownPrefixes = if ($Config.known_command_prefixes) {
        @($Config.known_command_prefixes)
    } else {
        # Minimal fallback if config key is missing
        @('docker', 'kubectl', 'aws', 'npm', 'git', 'terraform', 'helm', 'pwsh', 'powershell', 'cmd', 'bash', 'sh', 'curl', 'dir', 'ls', 'cat', 'ping', 'ps', 'type')
    }

    # Helper function to recursively walk an object and find command-like strings
    function _WalkForCommand {
        param($obj, $depth = 0)

        if ($depth -gt 10) { return $null }
        if ($null -eq $obj) { return $null }

        if ($obj -is [string]) {
            $trimmed = $obj.Trim()
            if ($trimmed.Length -eq 0) { return $null }

            # Check for shell operators
            if ($trimmed -match $commandPattern) {
                return $trimmed
            }

            # Check for known command prefixes
            foreach ($prefix in $knownPrefixes) {
                if ($trimmed -match "^\s*${prefix}\s") {
                    return $trimmed
                }
            }

            return $null
        }

        if ($obj -is [PSCustomObject] -or $obj -is [hashtable]) {
            foreach ($prop in $obj.PSObject.Properties) {
                $result = _WalkForCommand -obj $prop.Value -depth ($depth + 1)
                if ($result) { return $result }
            }
        }

        if ($obj -is [array]) {
            foreach ($item in $obj) {
                $result = _WalkForCommand -obj $item -depth ($depth + 1)
                if ($result) { return $result }
            }
        }

        return $null
    }

    return _WalkForCommand -obj $RawInput
}

function Format-Output {
    param([PSCustomObject]$ClassifyResult, [string]$IDE)

    # Quad-contract output (F2, 2026-11-14): EVERY Decision carries BOTH
    # envelopes so one payload satisfies all four harnesses:
    #   nested:  { "hookSpecificOutput": { "hookEventName": "PreToolUse",
    #              "permissionDecision": ..., "permissionDecisionReason": ... } }
    #            (Claude / Codex / DSH / Local read this)
    #   top-level: { "permissionDecision": ..., "permissionDecisionReason": ...,
    #              ["systemMessage": ...] }
    #            (the Copilot harness ignores the nested envelope and reads
    #            ONLY these top-level fields; {} = no decision)
    #
    # The DeepSeek Harness bridge (dsh-plugin-pretoolhook) consumes the nested
    # wrapper: it parses permissionDecision (allow|ask|deny) and the reason and
    # maps them onto DSH's tools/pre-execute decision. DSH supports ask natively
    # (the approval seam routes it to the user), so ask stays ask - only Codex
    # maps ask->deny.
    #
    # Codex parses "ask" but marks the hook failed and lets the tool run
    # (fail-open), so ask maps to deny there. The NESTED reason keeps the
    # original text (pinned by test-cases.codex.ps1 2b); the TOP-LEVEL reason
    # and the systemMessage carry the contractual mapping wording (Update doc
    # 7.3.3, pinned by HC-14).
    #
    # Return PSCustomObject (NOT JSON string - caller will ConvertTo-Json)

    $decision = $ClassifyResult.Decision
    $topReason = $ClassifyResult.Reason
    $systemMessage = $null
    if ($IDE -eq 'Codex' -and $decision -eq 'ask') {
        $decision  = 'deny'
        $topReason = "ask unsupported on Codex - denied fail-closed: $ClassifyResult.Reason"
        $systemMessage = "PreToolUse hook DENIED (Codex has no ask): $ClassifyResult.Reason. Tell the agent to proceed if intentional."
    }

    $out = [PSCustomObject]@{
        hookSpecificOutput = [PSCustomObject]@{
            hookEventName            = "PreToolUse"
            permissionDecision       = $decision
            permissionDecisionReason = $ClassifyResult.Reason
        }
        permissionDecision       = $decision
        permissionDecisionReason = $topReason
    }
    if ($null -ne $systemMessage) {
        $out | Add-Member -MemberType NoteProperty -Name 'systemMessage' -Value $systemMessage
    }
    return $out
}

# -----------------------------------------------------------------------------
# VS Code multi-root workspace folders (the "workspace_roots" feature)
#
# VS Code hands the hook a single cwd, but one window can open several folders.
# The folders of the workspace the cwd belongs to are treated exactly like the
# cwd by the path policy. No other IDE has this concept, so every entry point
# below is gated on $IDE -in @('Copilot','Local') (F1 amendment 7.3.1).
# -----------------------------------------------------------------------------

function ConvertFrom-VsCodeUri {
    <#
    Converts a VS Code path string into a plain filesystem path:
      file:///c%3A/git/cc/kimi -> c:\git\cc\kimi
      file://server/share/x    -> \\server\share\x
    A value without the file: scheme is passed through as a plain path.
    Separators are unified and no trailing separator is added. Returns $null
    for empty input.
    #>
    param([string]$Uri)

    if ([string]::IsNullOrWhiteSpace($Uri)) { return $null }
    $sep  = [System.IO.Path]::DirectorySeparatorChar
    $text = $Uri.Trim()

    if ($text -notmatch '^(?i)file:') {
        return ($text -replace '[/\\]', $sep)
    }

    $rest = $text.Substring(5)
    $rest = $rest -replace '^//', ''
    try { $rest = [System.Uri]::UnescapeDataString($rest) } catch { }
    $rest = $rest -replace '[/\\]', $sep

    $esc = [regex]::Escape($sep)
    if ($rest -match ('^' + $esc + '([A-Za-z]):(?:' + $esc + ')?(.*)$')) {
        $drive = $Matches[1]
        $tail  = $Matches[2]
        if ($tail) { return ($drive + ':' + $sep + $tail) }
        return ($drive + ':' + $sep)
    }
    if ($rest.StartsWith($sep)) { return $rest }
    if (-not $rest) { return $null }
    # file://server/share/x -> \\server\share\x
    return ($sep + $sep + $rest)
}

function Get-VsCodeStorageEntryRoots {
    <#
    Reads ONE workspaceStorage entry and returns the folders it declares.
    workspace.json holds either {"folder": <uri>} (single-folder window) or
    {"workspace": <uri of a .code-workspace file>} (multi-root window). The
    .code-workspace "folders" entries may be plain paths, file URIs, or objects
    with a path/uri property; relative paths resolve against the workspace file.
    Returns @() for empty/corrupt entries.
    #>
    param([string]$EntryDir)

    $sep = [System.IO.Path]::DirectorySeparatorChar
    $none = @()
    $roots = New-Object System.Collections.ArrayList

    $metaFile = [System.IO.Path]::Combine($EntryDir, 'workspace.json')
    if (-not [System.IO.File]::Exists($metaFile)) { return $none }

    $meta = $null
    try { $meta = ([System.IO.File]::ReadAllText($metaFile) | ConvertFrom-Json -ErrorAction Stop) }
    catch { return $none }
    if ($null -eq $meta) { return $none }

    # PSObject.Properties lookups instead of Get-Member: this runs once per
    # workspaceStorage entry on every hook call, and Get-Member is ~100x slower.
    $props = $meta.PSObject.Properties
    if ($props['folder']) {
        $folder = $props['folder'].Value
        if ($folder -isnot [string] -or -not $folder) { return $none }
        $p = ConvertFrom-VsCodeUri -Uri $folder
        if (-not $p) { return $none }
        $null = $roots.Add($p)
        return @($roots)
    }

    if (-not $props['workspace']) { return $none }
    $wsUri = $props['workspace'].Value
    if ($wsUri -isnot [string] -or -not $wsUri) { return $none }

    $wsFile = ConvertFrom-VsCodeUri -Uri $wsUri
    if (-not $wsFile -or -not [System.IO.File]::Exists($wsFile)) { return $none }

    $doc = $null
    try { $doc = ([System.IO.File]::ReadAllText($wsFile) | ConvertFrom-Json -ErrorAction Stop) }
    catch { return $none }
    if ($null -eq $doc) { return $none }
    $folders = $doc.PSObject.Properties['folders']
    if (-not $folders) { return $none }

    $wsDir = [System.IO.Path]::GetDirectoryName($wsFile)
    foreach ($f in @($folders.Value)) {
        if ($null -eq $f) { continue }
        $raw = $null
        if ($f -is [string]) {
            $raw = $f
        }
        else {
            $fp = $f.PSObject.Properties
            if ($fp['uri']) { $raw = $fp['uri'].Value }
            elseif ($fp['path']) { $raw = $fp['path'].Value }
        }
        if ($raw -isnot [string] -or [string]::IsNullOrWhiteSpace($raw)) { continue }

        $p = ConvertFrom-VsCodeUri -Uri $raw
        if (-not $p) { continue }
        if (-not [System.IO.Path]::IsPathRooted($p)) { $p = [System.IO.Path]::Combine($wsDir, $p) }
        try { $p = [System.IO.Path]::GetFullPath($p) } catch { }
        $null = $roots.Add(($p -replace '[/\\]', $sep))
    }
    return @($roots)
}

function Get-VsCodeWorkspaceRoots {
    <#
    Returns the folders of the VS Code workspace that CONTAINS $AnchorPath (or
    the current location). Entries are scanned newest-first and the first
    workspace that contains the anchor wins; unrelated workspaces are never
    adopted, so an untracked folder yields @().
    #>
    param(
        [string]$AnchorPath,
        [string[]]$StorageRoots
    )

    $sep = [System.IO.Path]::DirectorySeparatorChar

    if (-not $StorageRoots -or @($StorageRoots).Count -eq 0) {
        $StorageRoots = @()
        if ($env:APPDATA) {
            $StorageRoots += (Join-Path $env:APPDATA 'Code\User\workspaceStorage')
            $StorageRoots += (Join-Path $env:APPDATA 'Code - Insiders\User\workspaceStorage')
        }
    }

    $anchor = $AnchorPath
    if (-not $anchor) { $anchor = (Get-Location).Path }
    try { $anchor = [System.IO.Path]::GetFullPath($anchor) } catch { }
    $anchor = $anchor -replace '[/\\]', $sep
    if (-not $anchor.EndsWith($sep)) { $anchor += $sep }
    $anchorNorm = $anchor.ToLowerInvariant()

    # Recency keys are built as fixed-width-ticks + path strings so a plain
    # [Array]::Sort (ordinal) orders them newest-first. DirectoryInfo is used
    # because its LastWriteTimeUtc comes free with the enumeration buffer, and
    # GetFiles('workspace.json') replaces a File.Exists + GetLastWriteTimeUtc
    # pair - together they remove ~3 syscalls per entry, which is the bulk of
    # the per-call cost on a machine with ~80 stored workspaces.
    $keys = New-Object System.Collections.Generic.List[string]
    foreach ($store in @($StorageRoots)) {
        if (-not $store) { continue }
        $children = $null
        try { $children = (New-Object System.IO.DirectoryInfo($store)).GetDirectories() }
        catch { continue }
        foreach ($child in $children) {
            # A window's recency is the newer of its folder and its
            # workspace.json (rewriting that file may not bump the folder).
            $stamp = $child.LastWriteTimeUtc
            $metaFile = $null
            try { $metaFile = $child.GetFiles('workspace.json') } catch { $metaFile = $null }
            if ($metaFile -and $metaFile.Length -gt 0) {
                $mt = $metaFile[0].LastWriteTimeUtc
                if ($mt -gt $stamp) { $stamp = $mt }
            }
            $keys.Add($stamp.Ticks.ToString('D19') + '|' + $child.FullName)
        }
    }
    if ($keys.Count -eq 0) { return @() }

    $ordered = $keys.ToArray()
    [System.Array]::Sort($ordered, [System.StringComparer]::Ordinal)

    # Newest first: the window we are running in is almost always at the top, so
    # the scan normally stops after one or two entries.
    for ($i = $ordered.Length - 1; $i -ge 0; $i--) {
        $roots = @(Get-VsCodeStorageEntryRoots -EntryDir $ordered[$i].Substring(20))
        if ($roots.Count -eq 0) { continue }
        foreach ($r in $roots) {
            if (-not $r) { continue }
            $rn = $r -replace '[/\\]', $sep
            if (-not $rn.EndsWith($sep)) { $rn += $sep }
            if ($anchorNorm.StartsWith($rn.ToLowerInvariant())) { return $roots }
        }
    }
    return @()
}

function Add-WorkspaceRoots {
    <#
    Fills in $Config._workspaceRoots / _workspaceRootsNorm: the extra folders
    that must be treated exactly like the cwd. Sources are the explicit
    workspace_roots.paths list plus VS Code auto-discovery of the folders of the
    workspace the cwd belongs to (workspace_roots.discover, default ["vscode"]).
    Everything is opt-in (workspace_roots.enabled) and VS Code only. Returns the
    normalized roots that were adopted.
    #>
    param(
        $Config,
        [string]$IDE,
        [string[]]$ExtraRoots,
        [string[]]$StorageRoots,
        [string]$AnchorPath
    )

    if (-not $Config) { return @() }

    # F1 amendment 7.3.1: VS Code-origin payloads split into Copilot and Local
    # (deprecated) harnesses; BOTH get workspace roots. Claude/Codex/DSH keep
    # single-CWD semantics (a Claude-harness-in-VS-Code session is
    # payload-indistinguishable from Claude Code CLI - accepted degradation).
    if ($IDE -notin @('Copilot', 'Local')) { return @() }

    $props = $Config.PSObject.Properties
    $block = $null
    if ($props['workspace_roots']) { $block = $props['workspace_roots'].Value }
    if (-not $block) { return @() }

    $blockProps = $block.PSObject.Properties
    $enabled = $false
    if ($blockProps['enabled']) { $enabled = [bool]$blockProps['enabled'].Value }
    if (-not $enabled) { return @() }

    $sep = [System.IO.Path]::DirectorySeparatorChar
    $cwd = $null
    if ($props['_cwd']) { $cwd = $props['_cwd'].Value }
    $anchor = $AnchorPath
    if (-not $anchor) { $anchor = $cwd }

    $candidates = New-Object System.Collections.ArrayList
    if ($blockProps['paths']) {
        foreach ($p in @($blockProps['paths'].Value)) { $null = $candidates.Add($p) }
    }
    foreach ($p in @($ExtraRoots)) {
        if ($p) { $null = $candidates.Add($p) }
    }

    $discover = @('vscode')
    if ($blockProps['discover']) { $discover = @($blockProps['discover'].Value) }
    foreach ($src in @($discover)) {
        if ($src -isnot [string]) { continue }
        if ($src -match '^(?i)vscode$') {
            foreach ($r in @(Get-VsCodeWorkspaceRoots -AnchorPath $anchor -StorageRoots $StorageRoots)) {
                $null = $candidates.Add($r)
            }
        }
    }

    $roots = New-Object System.Collections.ArrayList
    $seen  = New-Object System.Collections.ArrayList
    foreach ($c in @($candidates)) {
        if ($c -isnot [string] -or [string]::IsNullOrWhiteSpace($c)) { continue }

        $p = ConvertFrom-VsCodeUri -Uri $c
        if (-not $p) { continue }
        if (-not [System.IO.Path]::IsPathRooted($p)) {
            if (-not $cwd) { continue }
            $p = Join-Path $cwd $p
        }
        try { $p = [System.IO.Path]::GetFullPath($p) } catch { }
        $p = $p -replace '[/\\]', $sep
        if (-not $p.EndsWith($sep)) { $p += $sep }

        $norm = $p.ToLowerInvariant()
        if ($seen -contains $norm) { continue }
        $null = $seen.Add($norm)
        $null = $roots.Add($p)
    }

    $Config | Add-Member -MemberType NoteProperty -Name '_workspaceRoots' -Value @($roots) -Force
    $Config | Add-Member -MemberType NoteProperty -Name '_workspaceRootsNorm' -Value @($seen) -Force
    return @($roots)
}
