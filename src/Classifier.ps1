# Classifier.ps1 - Top-Level Classification Pipeline Orchestrator
#
# Purpose:    Implements the sequential gate pipeline (steps 0-4 from the
#             architecture design spec section 1.2). Dot-sources all dependent
#             modules and exports the main Invoke-Classify function plus the
#             helper filter functions Test-ToolNameFilter and Test-TrustedUntrusted.
#
# Input:      $RawInput (PSCustomObject), $IDE (string), $Config (PSCustomObject)
# Output:     Result object with keys: Decision, Reason, ExitCode, IDE, ToolName,
#             Command, SubResults, IsSkipped, IsUnknown
#
# Exported functions:
#   - Invoke-Classify         Main entry - runs the full pipeline
#   - Test-ToolNameFilter     Returns "skip" | "classify" | "unknown" for tool_name
#   - Test-TrustedUntrusted   Runs steps 2-3 (untrusted/trusted pattern checks)

# =============================================================================
# Dot-source dependencies
# =============================================================================
. "$PSScriptRoot\ConfigLoader.ps1"
. "$PSScriptRoot\Parser.ps1"
. "$PSScriptRoot\Resolver.ps1"
. "$PSScriptRoot\HookAdapter.ps1"
. "$PSScriptRoot\Logger.ps1"
if (Test-Path "$PSScriptRoot\BashAst.ps1") { . "$PSScriptRoot\BashAst.ps1" }

# =============================================================================
# Test-ToolNameFilter
#
# STEP 0 of the classification pipeline. Determines whether the tool name
# should be skipped (ignored), classified (intercepted), or is unknown.
#
# Handles legacy config key typos:
#   - "ingore_tool_name" is normalized to "ignore_tool_name"
#   - "intecept_tool_name" is normalized to "intercept_tool_name"
# =============================================================================

# =============================================================================
# Get-ToolGatePaths (helper)
#
# Extracts candidate write-target paths for a gated/ignored tool:
#   1. path_tool_mapping exact dot-path (incl. [*] array form) via
#      Get-InputFieldValues.
#   2. Best-effort patch-TEXT scan for apply_patch / edit_files: absolute-path
#      tokens (Windows drive / POSIX-rooted) pulled out of the patch string.
# Returns an array of raw path strings (may be empty).
# =============================================================================

function Get-ToolGatePaths {
    param(
        [string]$ToolName,
        [PSCustomObject]$RawInput,
        [PSCustomObject]$Config
    )

    $paths = [System.Collections.Generic.List[string]]::new()

    # 1) exact mapping (F1: raw key first, then kebab'd lookup key)
    if (Get-Member -InputObject $Config -Name 'path_tool_mapping' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
        $ptm = $Config.path_tool_mapping
        $ptmField = Get-MappedToolNameField -ToolName $ToolName -Mapping $ptm
        if ($ptmField) {
            foreach ($p in @(Get-InputFieldValues -RawInput $RawInput -FieldPath $ptmField)) {
                if ($p) { $paths.Add([string]$p) }
            }
        }
    }

    # 2) best-effort patch-text scan (paths live in patch text, not a JSON field)
    if ($paths.Count -eq 0 -and $ToolName -in @('apply_patch', 'edit_files')) {
        $text = $null
        if ($RawInput -and $RawInput.tool_input) {
            foreach ($propName in @('patch','content','text','input')) {
                $v = $RawInput.tool_input.$propName
                if ($v -is [string] -and $v.Trim()) { $text = $v; break }
            }
            if (-not $text) {
                # any string field is fair game for a patch payload
                foreach ($prop in $RawInput.tool_input.PSObject.Properties) {
                    if ($prop.Value -is [string] -and $prop.Value -match '(?i)(\*\*\*|[A-Za-z]:[\\/]|^|\s)/?[A-Za-z0-9_.-]') { $text = [string]$prop.Value; break }
                }
            }
        }
        if ($text) {
            foreach ($m in [regex]::Matches($text, '[A-Za-z]:[\\/][^\s"''<>|]+')) { $paths.Add($m.Value) }
            foreach ($m in [regex]::Matches($text, '(?m)(?<=^|[\s"''])/(?:etc|var|usr|boot|sys|proc|opt|tmp|home)[^\s"''<>|]*')) { $paths.Add($m.Value) }
        }
    }

    return $paths.ToArray()
}

# =============================================================================
# Test-SystemPathsOnly (helper)
#
# The ABSOLUTE rule: any candidate path resolving into system_paths -> ask.
# Returns a result PSCustomObject (Decision=ask) on the first system path, or
# $null when no candidate is a system path.
# =============================================================================

function Test-SystemPathsOnly {
    param(
        [string[]]$Paths,
        [PSCustomObject]$Config,
        [string]$ToolName
    )
    foreach ($p in $Paths) {
        $resolved = ConvertTo-CanonicalWritePath -TargetPath ([string]$p) -Config $Config
        if ($resolved -and $Config._systemPathRegex -and ($resolved -match $Config._systemPathRegex)) {
            return [PSCustomObject]@{
                Decision = "ask"
                Reason   = "gated/ignored tool $ToolName targets system path: $resolved (system_paths is absolute - no tool may write here without approval)"
                ExitCode = 0
            }
        }
    }
    return $null
}

# =============================================================================
# Resolve-ToolGate
#
# Decides a tool in strictness_gated_tool_name. Effective mode = strict if
# EITHER global_modifying_strictness OR tool_name_modifying_strictness is
# strict, else the tool value (default normal). Global loose never loosens.
#
#   strict -> full path policy: system/foreign ask; editable+CWD allow;
#             unextractable path asks (fail-closed)
#   normal -> system_paths ask; all other paths allow; unextractable allows
#   loose  -> system_paths ask; all other paths allow; unextractable allows
#
# Returns a PSCustomObject @{ Action = 'skip' | 'ask' | 'allow'; Reason }
#   'skip'  -> allow, IsSkipped (gate passed, not classified further)
#   'allow' -> allow, NOT skipped (strict-mode editable/CWD allow)
#   'ask'   -> ask result
# =============================================================================

function Resolve-ToolGate {
    param(
        [string]$ToolName,
        [PSCustomObject]$RawInput,
        [PSCustomObject]$Config
    )

    $global = if ($Config.global_modifying_strictness) { $Config.global_modifying_strictness } else { 'normal' }
    $tool   = if ($Config.tool_name_modifying_strictness) { $Config.tool_name_modifying_strictness } else { 'normal' }
    $mode   = if ($global -eq 'strict' -or $tool -eq 'strict') { 'strict' } else { $tool }

    $paths = @(Get-ToolGatePaths -ToolName $ToolName -RawInput $RawInput -Config $Config)

    # ABSOLUTE: system_paths ask in every mode.
    $sysHit = Test-SystemPathsOnly -Paths $paths -Config $Config -ToolName $ToolName
    if ($sysHit) { return [PSCustomObject]@{ Action = 'ask'; Reason = $sysHit.Reason } }

    if ($paths.Count -eq 0) {
        if ($mode -eq 'strict') {
            return [PSCustomObject]@{ Action = 'ask'; Reason = "gated tool ${ToolName}: no write-target path extractable (strict mode fails closed)" }
        }
        return [PSCustomObject]@{ Action = 'skip'; Reason = "gated tool: $ToolName (no path; $mode mode)" }
    }

    if ($mode -eq 'strict') {
        # full path policy: editable/CWD allow; anything else (foreign) ask.
        foreach ($p in $paths) {
            $resolved = ConvertTo-CanonicalWritePath -TargetPath ([string]$p) -Config $Config
            $writable = $null
            if ($resolved) { $writable = Test-EditableOrCwd -TargetPath $resolved -Config $Config }
            if (-not $writable) {
                return [PSCustomObject]@{ Action = 'ask'; Reason = "gated tool $ToolName targets non-editable path (strict mode): $resolved" }
            }
        }
        return [PSCustomObject]@{ Action = 'allow'; Reason = "gated tool $ToolName (strict mode, editable/CWD target)" }
    }

    # normal/loose: non-system paths pass.
    return [PSCustomObject]@{ Action = 'skip'; Reason = "gated tool: $ToolName ($mode mode, non-system target)" }
}

function Test-ToolNameFilter {
    param(
        [string]$ToolName,
        [PSCustomObject]$Config
    )

    # F1 (2026-11-14): list membership matches the RAW name OR its kebab'd
    # lookup key (runInTerminal hits the run_in_terminal entry). The raw name
    # flows through the rest of the pipeline and the logs unchanged.

    # -- Check ignore list (handle both "ignore_tool_name" and typo "ingore_tool_name") --
    $ignoreList = $null
    if ($Config.ignore_tool_name) {
        $ignoreList = $Config.ignore_tool_name
    }
    elseif ($Config.ingore_tool_name) {
        $ignoreList = $Config.ingore_tool_name
    }

    if (Test-ToolNameListMatch -ToolName $ToolName -List $ignoreList) {
        return "skip"
    }

    # -- Check intercept list (handle both "intercept_tool_name" and typo "intecept_tool_name") --
    $interceptList = $null
    if ($Config.intercept_tool_name) {
        $interceptList = $Config.intercept_tool_name
    }
    elseif ($Config.intecept_tool_name) {
        $interceptList = $Config.intecept_tool_name
    }

    if (Test-ToolNameListMatch -ToolName $ToolName -List $interceptList) {
        return "classify"
    }

    # -- Check strictness-gated list (strictness_gated_tool_name) --
    # v2 (2026-08-26): returns "gated" so Invoke-Classify can run the path-aware
    # gate (Resolve-ToolGate) with the raw payload. system_paths is absolute.
    if (Test-ToolNameListMatch -ToolName $ToolName -List $Config.strictness_gated_tool_name) {
        return "gated"
    }

    # -- Neither list matched --
    return "unknown"
}

# =============================================================================
# Test-TrustedUntrusted
#
# STEPS 2-3 of the classification pipeline.
#
# STEP 2: Check untrusted_pattern FIRST. If any compiled regex matches the
#         raw command, return an ask result immediately.
# STEP 3: Check trusted_pattern SECOND. If any compiled regex matches the
#         raw command, return an allow result immediately.
#
# Returns a PSCustomObject with Decision, Reason, ExitCode on match,
# or $null if no pattern matched (continue to full classification).
# =============================================================================

function Test-TrustedUntrusted {
    param(
        [string]$Command,
        [PSCustomObject]$Config
    )

    # -------------------------------------------------
    # STEP 2: Check untrusted_pattern FIRST (most restrictive gate)
    # -------------------------------------------------
    if ($Config._compiled.untrusted) {
        foreach ($regex in $Config._compiled.untrusted) {
            if ($regex.IsMatch($Command)) {
                $patternText = $regex.ToString()
                return [PSCustomObject]@{
                    Decision = "ask"
                    Reason   = "matched untrusted pattern: $patternText"
                    ExitCode = 0
                }
            }
        }
    }

    # -------------------------------------------------
    # STEP 3: Check trusted_pattern SECOND
    # -------------------------------------------------
    if ($Config._compiled.trusted) {
        foreach ($regex in $Config._compiled.trusted) {
            if ($regex.IsMatch($Command)) {
                $patternText = $regex.ToString()
                return [PSCustomObject]@{
                    Decision = "allow"
                    Reason   = "matched trusted pattern: $patternText"
                    ExitCode = 0
                }
            }
        }
    }

    # No match - continue to full classification
    return $null
}

# =============================================================================
# Invoke-Classify (THE MAIN FUNCTION)
#
# Runs the full classification pipeline:
#   STEP 0: Tool name filtering
#   STEP 1: Extract command from input
#   STEPS 2-3: Trusted/untrusted gate checks
#   STEP 4: Classification engine (domain detection, split, nested lookup,
#           per-sub-command classification, aggregation)
#
# Every return path produces a consistent result object with ALL standard fields.
# =============================================================================

# =============================================================================
# Repair-ResultProperties (helper)
#
# Validates that a classification result object has all 7 required properties:
# Decision, Reason, ExitCode, IDE, ToolName, Command, SubResults.
# If any are missing, they are added with safe defaults.
# Also ensures IsSkipped and IsUnknown are present for downstream consumers.
# =============================================================================

function Repair-ResultProperties {
    param([PSCustomObject]$Result)

    $defaults = @{
        Decision   = "ask"
        Reason     = "unexpected error: missing result properties"
        ExitCode   = 2
        IDE        = "ClaudeCode"
        ToolName   = "unknown"
        Command    = ""
        SubResults = @()
        IsSkipped  = $false
        IsUnknown  = $false
    }

    foreach ($prop in $defaults.Keys) {
        if (-not (Get-Member -InputObject $Result -Name $prop -MemberType NoteProperty)) {
            $Result | Add-Member -MemberType NoteProperty -Name $prop -Value $defaults[$prop] -Force
        }
    }

    return $Result
}

# =============================================================================
# Add-OverrideLlmActiveStamp (helper, 2026-10-16 A5)
#
# Stamps ClassifyResult.OverrideLlmActive for the LLM merge's index-0 carve-out
# (design D3). Primary-domain approximation for whole-command (unlisted) flags;
# per-sub gated flags carry their own OverrideLlm stamp (Resolver A4). Only the
# full-pipeline return sites are stamped - the merge's scope gate already excludes
# the fast paths (no sub-commands => out of scope).
# =============================================================================

function Add-OverrideLlmActiveStamp {
    param(
        [PSCustomObject]$Result,
        [PSCustomObject]$Config,
        [string]$Domain
    )
    $active = (Get-EffectiveStrictness -Config $Config -Domain $Domain) -eq 'normal_override_llm'
    $Result | Add-Member -MemberType NoteProperty -Name 'OverrideLlmActive' -Value $active -Force
    return $Result
}

# =============================================================================
# Invoke-BashBridge (S4, design 8.7 item 3)
#
# Outer shell PowerShell + classifier "ast": parse the command with the
# PowerShell parser FIRST (whatever Get-CommandDomain says). A PowerShell parse
# error => ask (no regex fallback). Every CommandAst whose head is a bash
# wrapper (ssh; bash/sh/dash/zsh/ksh with -c, a script or stdin; docker exec)
# goes through Get-NativeArgv + the bash front end; PowerShell redirects on a
# wrapper are checked with the local path ladder. Non-wrapper commands keep the
# existing engine, run per-command so a wrapper elsewhere in the line cannot
# taint them remote (BA-S4-36 keeps Remove-Item local).
# =============================================================================

function Invoke-BashBridge {
    param(
        [string]$command,
        [PSCustomObject]$Config,
        [string]$IDE = '',
        [string]$toolName = '',
        [string]$ShellSource = ''
    )

    $askResult = {
        param([string]$reason)
        return (Repair-ResultProperties ([PSCustomObject]@{
            Decision = 'ask'; Reason = $reason; ExitCode = 0
            IDE = $IDE; ToolName = $toolName; Command = $command
            SubResults = @(); IsSkipped = $false; IsUnknown = $false
        }))
    }

    $astType = 'System.Management.Automation.Language.Parser' -as [type]
    if (-not $astType) { return $null }

    $tokens = $null; $errors = $null
    try { $ast = $astType::ParseInput($command, [ref]$tokens, [ref]$errors) }
    catch { return & $askResult ("PowerShell parse error (outer shell powershell via $ShellSource)") }
    if ($errors -and @($errors).Count -gt 0) {
        return & $askResult ("PowerShell parse error (outer shell powershell via $ShellSource)")
    }
    if (-not $ast) { return $null }

    $mode = 'both'
    if ($Config._compiled -and $Config._compiled.shellResolution -and $Config._compiled.shellResolution.powershell_native_args) {
        $mode = "$($Config._compiled.shellResolution.powershell_native_args)"
    }
    $modes = if ($mode -eq 'both') { @('standard', 'legacy') } else { @($mode) }

    $wrappers = @('ssh', 'bash', 'sh', 'dash', 'zsh', 'ksh', 'ash', 'mksh')
    $allCmds = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))

    # A CommandAst is top-level when no ancestor up to the script block is itself
    # a command (commands inside $(...) or a script block are handled by their own
    # path, not re-classified here).
    $isTopLevel = {
        param($n)
        $p = $n.Parent
        while ($p -and -not ($p -is [System.Management.Automation.Language.ScriptBlockAst])) {
            if ($p -is [System.Management.Automation.Language.CommandAst]) { return $false }
            $p = $p.Parent
        }
        return $true
    }

    $hasWrapper = $false
    foreach ($c in $allCmds) {
        if (-not (& $isTopLevel $c)) { continue }
        $h = ''
        if ($c.CommandElements.Count -gt 0 -and $c.CommandElements[0] -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
            $h = "$($c.CommandElements[0].Value)".ToLowerInvariant()
        }
        if ($h -in $wrappers) { $hasWrapper = $true; break }
        if ($h -eq 'docker' -and @($c.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.StringConstantExpressionAst] -and "$($_.Value)".ToLowerInvariant() -eq 'exec' }).Count -gt 0) { $hasWrapper = $true; break }
    }
    if (-not $hasWrapper) { return $null }

    $session = New-BashAstSession -Config $Config
    $session.OuterShell = 'powershell'
    $session.IDE = $IDE
    $session.ToolName = $toolName
    $subResults = [System.Collections.Generic.List[object]]::new()
    try {
        foreach ($cmdAst in $allCmds) {
            if (-not (& $isTopLevel $cmdAst)) { continue }
            $head = ''
            if ($cmdAst.CommandElements.Count -gt 0 -and
                $cmdAst.CommandElements[0] -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
                $head = "$($cmdAst.CommandElements[0].Value)".ToLowerInvariant()
            }
            $isWrapper = ($head -in $wrappers)
            if ($head -eq 'docker') {
                $isWrapper = @($cmdAst.CommandElements | Where-Object {
                    $_ -is [System.Management.Automation.Language.StringConstantExpressionAst] -and "$($_.Value)".ToLowerInvariant() -eq 'exec'
                }).Count -gt 0
            }
            if (-not $isWrapper) {
                # Non-wrapper command in a line that also carries a bash wrapper:
                # classify it LOCALLY (design 8.7 3f) so the wrapper's remote flag
                # never taints it. Run the engine on just this command's text.
                $localRes = Invoke-ClassifyEngine -command "$($cmdAst.Extent.Text)" -Config $Config -IDE $IDE -toolName $toolName -OuterShell 'powershell' -IsRemote $false
                foreach ($sr in @($localRes.SubResults)) { $subResults.Add($sr) | Out-Null }
                if (@($localRes.SubResults).Count -eq 0) {
                    $subResults.Add([PSCustomObject]@{
                        Command = "$($cmdAst.Extent.Text)".Trim(); Decision = $localRes.Decision; Reason = $localRes.Reason
                        MatchedPattern = $localRes.MatchedPattern; Risk = 'unknown'; Tier = 'unclassified'
                        Origin = 'engine'; Argv = @(); ArgvStatic = @(); RemoteHost = $null; DisplayText = ''; Line = 1
                    }) | Out-Null
                }
                continue
            }

            # Pipeline sink detection: the last stage of a multi-stage pipeline.
            $isSink = $false
            $sinkPipeline = $null
            $sinkIndex = -1
            $parent = $cmdAst.Parent
            if ($parent -is [System.Management.Automation.Language.PipelineAst] -and $parent.PipelineElements.Count -gt 1) {
                $sinkIndex = $parent.PipelineElements.IndexOf($cmdAst)
                if ($sinkIndex -eq ($parent.PipelineElements.Count - 1)) { $isSink = $true; $sinkPipeline = $parent }
            }

            # PowerShell redirect on a wrapper is a LOCAL write (design 8.7 3d).
            foreach ($red in @($cmdAst.Redirections)) {
                if ($red -is [System.Management.Automation.Language.FileRedirectionAst]) {
                    # FileRedirectionAst exposes the target as Location (there is
                    # no File property) and the append flag as Append.
                    $target = $null
                    $loc = $red.Location
                    if ($loc -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $target = $loc.Value }
                    elseif ($loc) { $target = "$($loc.Extent.Text)" }
                    $verb = if ($red.Append) { 'append redirect to' } else { 'output redirect to' }
                    $policy = Resolve-PathPolicy -Path $target -Config $Config -Verb $verb
                    $subResults.Add([PSCustomObject]@{
                        Command = "$($red.Extent.Text)".Trim(); Decision = $policy.Decision; Reason = $policy.Reason
                        MatchedPattern = 'redirection-target'; Risk = $policy.Risk; Tier = 'editable_path'
                        Origin = 'bash-ast'; Argv = @(); ArgvStatic = @(); RemoteHost = $null
                        DisplayText = "$($red.Extent.Text)".Trim(); Line = 1
                    }) | Out-Null
                }
            }

            foreach ($m in $modes) {
                # 'both' mode parses the SAME wrapper twice (standard + legacy argv
                # rules). Each parse is a complete alternative view of the command,
                # so each must start from a clean drilldown baseline - otherwise the
                # second parse re-reads a script the first already claimed and mints
                # a spurious "recursive script invocation detected".
                Reset-ScriptDrilldownState
                $native = Get-NativeArgv -CommandAst $cmdAst -Mode $m
                if ($native.Reject) {
                    $subResults.Add((New-BashAstAsk -Command $command -Reason "PowerShell native argument passing not analysable ($($native.Reject))")) | Out-Null
                    continue
                }
                # Get-NativeArgv returns the arguments WITHOUT the program head
                # (element[0]); prepend the head so the invocation is complete.
                $fullArgv = @($head) + @($native.Argv)
                $fullDyn = @($false) + @($native.Dynamic)
                $inv = New-BashAstNativeInvocation -Argv $fullArgv -Dynamic $fullDyn -IsPipelineSink $isSink
                if ($isSink -and $sinkPipeline) {
                    # 'Get-Content .\f.sh | bash -s': PowerShell's own AST proves
                    # the producer is one static file read, so the sink's stdin is
                    # a FILE the drilldown can inspect (8.8 item 3).
                    $producer = Resolve-BashAstPowerShellProducer -PipelineAst $sinkPipeline -SinkIndex $sinkIndex
                    if ($producer) {
                        $inv.stdin = @([PSCustomObject]@{ kind = 'file'; path = $producer; static = $true })
                    }
                }
                $entries = @(Expand-BashInvocation -Invocation $inv -Session $session -Remote $false -RemoteHost $null -Depth 0 -Cwd "$($Config._cwd)")
                foreach ($e in $entries) { $subResults.Add($e) | Out-Null }
            }
        }
    }
    catch {
        Stop-BashAstSession -Session $session
        if ($Config._compiled.bashAst.on_unavailable -eq 'legacy') { return $null }
        return & $askResult ("bash parser unavailable: $($_.Exception.Message)")
    }
    Stop-BashAstSession -Session $session

    if ($subResults.Count -eq 0) { return $null }

    $blocking = @($subResults | Where-Object { $_.Decision -eq 'ask' })
    $decision = if ($blocking.Count) { 'ask' } else { 'allow' }
    $reason = if ($blocking.Count) { (($blocking | ForEach-Object { $_.Reason }) -join '; ') } else { 'read-only' }
    return (Repair-ResultProperties ([PSCustomObject]@{
        Decision = $decision; Reason = $reason; ExitCode = 0
        IDE = $IDE; ToolName = $toolName; Command = $command
        SubResults = @($subResults); IsSkipped = $false; IsUnknown = $false
    }))
}

function Invoke-Classify {
    param(
        [PSCustomObject]$RawInput,
        [string]$IDE,
        [PSCustomObject]$Config,
        [string]$OuterShell = '',
        [string]$ShellSource = ''
    )

    $hostOs = if ($script:HostOsOverride) { $script:HostOsOverride } elseif ($IsWindows) { 'windows' } elseif ($IsLinux) { 'linux' } elseif ($IsMacOS) { 'macos' } else { 'windows' }
    if (-not $OuterShell) {
        $shellInfo = Resolve-OuterShell -HostOs $hostOs -IDE $IDE -Decisive $true -ToolName $RawInput.tool_name -Config $Config
        $OuterShell = $shellInfo.Shell
        $ShellSource = $shellInfo.Source
    }
    elseif (-not $ShellSource) {
        $ShellSource = 'override'
    }

    # =========================================================================
    # Edge case: null RawInput
    # =========================================================================
    if ($null -eq $RawInput) {
        $safeIDE = if ([string]::IsNullOrWhiteSpace($IDE)) { "ClaudeCode" } else { $IDE }
        return (Repair-ResultProperties ([PSCustomObject]@{
            Decision    = "ask"
            Reason      = "null input"
            ExitCode    = 2
            IDE         = $safeIDE
            ToolName    = "unknown"
            Command     = ""
            SubResults  = @()
            IsSkipped   = $false
            IsUnknown   = $false
        }))
    }

    # =========================================================================
    # Edge case: null Config
    # =========================================================================
    if ($null -eq $Config) {
        $safeIDE = if ([string]::IsNullOrWhiteSpace($IDE)) { "ClaudeCode" } else { $IDE }
        return (Repair-ResultProperties ([PSCustomObject]@{
            Decision    = "ask"
            Reason      = "no configuration loaded"
            ExitCode    = 2
            IDE         = $safeIDE
            ToolName    = "unknown"
            Command     = ""
            SubResults  = @()
            IsSkipped   = $false
            IsUnknown   = $false
        }))
    }

    # =========================================================================
    # Edge case: null/empty IDE → default to "ClaudeCode"
    # =========================================================================
    if ([string]::IsNullOrWhiteSpace($IDE)) {
        $IDE = "ClaudeCode"
    }

    # =========================================================================
    # STEP 0: Tool name filtering
    # =========================================================================
    $toolName = $RawInput.tool_name
    if (-not $toolName) {
        $toolName = "unknown"
    }

    $filterResult = Test-ToolNameFilter -ToolName $toolName -Config $Config

    # -- Ignored tool: skip, UNLESS a payload path resolves into system_paths --
    # -- (the ABSOLUTE rule applies to ignored tools too).                   --
    if ($filterResult -eq "skip") {
        $igPaths = @(Get-ToolGatePaths -ToolName $toolName -RawInput $RawInput -Config $Config)
        $igSys = Test-SystemPathsOnly -Paths $igPaths -Config $Config -ToolName $toolName
        if ($igSys) {
            return (Repair-ResultProperties ([PSCustomObject]@{
                Decision    = "ask"
                Reason      = $igSys.Reason
                ExitCode    = 0
                IDE         = $IDE
                ToolName    = $toolName
                Command     = ($igPaths -join "; ")
                SubResults  = @()
                IsSkipped   = $false
                IsUnknown   = $false
            }))
        }
        return (Repair-ResultProperties ([PSCustomObject]@{
            Decision    = "allow"
            Reason      = "ignored tool: $toolName"
            ExitCode    = 0
            IDE         = $IDE
            ToolName    = $toolName
            Command     = ""
            SubResults  = @()
            IsSkipped   = $true
            IsUnknown   = $false
        }))
    }

    # -- Gated tool: path-aware gate (strictness_gated_tool_name). system_paths --
    # -- is absolute; effective mode from global + tool_name_modifying_strictness. --
    if ($filterResult -eq "gated") {
        $gate = Resolve-ToolGate -ToolName $toolName -RawInput $RawInput -Config $Config
        $gPaths = @(Get-ToolGatePaths -ToolName $toolName -RawInput $RawInput -Config $Config)
        # Gated tools are decided ENTIRELY by the gate (skip / ask / strict-allow);
        # they never fall through to the command tiers or the generic path branch.
        return (Repair-ResultProperties ([PSCustomObject]@{
            Decision    = $(if ($gate.Action -eq 'ask') { "ask" } else { "allow" })
            Reason      = $gate.Reason
            ExitCode    = 0
            IDE         = $IDE
            ToolName    = $toolName
            Command     = ($gPaths -join "; ")
            SubResults  = @()
            IsSkipped   = ($gate.Action -eq 'skip')
            IsUnknown   = $false
        }))
    }

    if ($filterResult -eq "unknown") {
        # F2 policy flip (2026-11-14, quad-contract migration Q3): an unknown
        # tool name is a DECISION (ask), not a Fatal failure. Exit 0 so every
        # harness parses the JSON verdict and prompts; exit 2 is reserved for
        # Fatal failures (unparseable input, bad config, no extractable
        # command). Codex maps the ask to deny+systemMessage in Format-Output.
        return (Repair-ResultProperties ([PSCustomObject]@{
            Decision    = "ask"
            Reason      = "unknown tool: $toolName - not in intercept or ignore list"
            ExitCode    = 0
            IDE         = $IDE
            ToolName    = $toolName
            Command     = ""
            SubResults  = @()
            IsSkipped   = $false
            IsUnknown   = $true
        }))
    }

    # =========================================================================
    # STEP 1.5: File-tool path-branch — write targets decided by path policy
    # (system_paths / editable_paths / CWD / strictness), not the command DB.
    # =========================================================================
    $pathMapping = $null
    if (Get-Member -InputObject $Config -Name 'path_tool_mapping' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
        $pathMapping = $Config.path_tool_mapping
    }
    $fieldPath = $null
    if ($pathMapping) {
        $fieldPath = Get-MappedToolNameField -ToolName $toolName -Mapping $pathMapping
    }
    if ($fieldPath) {
        # Extract ALL target paths. A mapping segment may end with [*] to
        # enumerate a JSON array (multi_replace_string_in_file ->
        # tool_input.replacements[*].filePath); scalar dot-paths yield one path.
        $writePaths = @(Get-InputFieldValues -RawInput $RawInput -FieldPath $fieldPath)
        if ($writePaths.Count -eq 0) {
            return (Repair-ResultProperties ([PSCustomObject]@{
                Decision    = "ask"
                Reason      = "file-tool path not extractable ($toolName)"
                ExitCode    = 2
                IDE         = $IDE
                ToolName    = $toolName
                Command     = ""
                SubResults  = @()
                IsSkipped   = $false
                IsUnknown   = $false
            }))
        }
        # Worst-case-wins: resolve every path; any ask => ask (same aggregation
        # rule as chained commands, STEP 4f). The reason joins the deciding
        # policy reasons. ExitCode is ALWAYS 0 here: a decision was produced, so
        # the IDE parses the JSON verdict. Exit 2 hard-blocks instead of
        # prompting and is reserved for fatal failures in Hook.ps1.
        $decision     = "allow"
        $blockReasons = [System.Collections.Generic.List[string]]::new()
        $allowReasons = [System.Collections.Generic.List[string]]::new()
        foreach ($p in $writePaths) {
            $policy = Resolve-PathPolicy -Path $p -Config $Config -Verb 'file write to'
            if ($policy.Decision -eq "ask") {
                $decision = "ask"
                $blockReasons.Add($policy.Reason)
            }
            else {
                $allowReasons.Add($policy.Reason)
            }
        }
        $reason = if ($decision -eq "ask") { $blockReasons -join "; " } else { $allowReasons -join "; " }
        return (Repair-ResultProperties ([PSCustomObject]@{
            Decision    = $decision
            Reason      = $reason
            ExitCode    = 0
            IDE         = $IDE
            ToolName    = $toolName
            Command     = ($writePaths -join "; ")
            SubResults  = @()
            IsSkipped   = $false
            IsUnknown   = $false
        }))
    }

    # =========================================================================
    # STEP 1: Extract command from input
    # =========================================================================
    $command = Get-CommandFromInput -RawInput $RawInput -Config $Config

    if (-not $command -or [string]::IsNullOrWhiteSpace($command)) {
        return (Repair-ResultProperties ([PSCustomObject]@{
            Decision    = "ask"
            Reason      = "could not extract command from input"
            ExitCode    = 2
            IDE         = $IDE
            ToolName    = $toolName
            Command     = ""
            SubResults  = @()
            IsSkipped   = $false
            IsUnknown   = $false
        }))
    }

    # =========================================================================
    # STEPS 2-3: Trusted/untrusted gate checks
    # =========================================================================
    $gateResult = Test-TrustedUntrusted -Command $command -Config $Config

    if ($gateResult) {
        # Add the standard result fields on top of the gate result
        $gateResult | Add-Member -MemberType NoteProperty -Name 'IDE'        -Value $IDE -Force
        $gateResult | Add-Member -MemberType NoteProperty -Name 'ToolName'   -Value $toolName -Force
        $gateResult | Add-Member -MemberType NoteProperty -Name 'SubResults' -Value @() -Force
        $gateResult | Add-Member -MemberType NoteProperty -Name 'Command'    -Value $command -Force
        $gateResult | Add-Member -MemberType NoteProperty -Name 'IsSkipped'  -Value $false -Force
        $gateResult | Add-Member -MemberType NoteProperty -Name 'IsUnknown'  -Value $false -Force
        return (Repair-ResultProperties $gateResult)
    }

    # =========================================================================
    # STEP 4: Classification engine
    # =========================================================================

    # Script drilldown state reset (2026-09-20): clear the visited-file HT and
    # refresh the gate's Cwd from $Config._cwd (TestRunner -Cwd rewrites it AFTER
    # Load-Config). Called unconditionally at the top of STEP 4 — cheap, and it is
    # what makes TestRunner cases independent (one process, many cases). Engine
    # idempotence (§7) means any re-entry within this classify hits the loop-check
    # and returns a FAILURE into a discarded list; the reset only runs ONCE here.
    Reset-ScriptDrilldownState

    $bashSettings = $Config._compiled.bashAst
    $classifier = if ($bashSettings) { "$($bashSettings.classifier)" } else { 'legacy' }
    $logBoth = if ($bashSettings) { [bool]$bashSettings.log_both } else { $false }
    $astResult = $null
    $legacyResult = $null
    $astError = $null
    $astPassRan = $false
    if ($OuterShell -eq 'bash' -and $classifier -in @('ast', 'legacy') -and (Get-Command BashFrontEnd -ErrorAction SilentlyContinue)) {
        $astPassRan = $true
        $session = New-BashAstSession -Config $Config
        $session.IDE = $IDE
        $session.ToolName = $toolName
        try {
            $entries = @(BashFrontEnd -Text $command -IsRemote $false -Cwd "$($Config._cwd)" -Depth 0 -Config $Config -Session $session)
            $blocking = @($entries | Where-Object { $_.Decision -eq 'ask' })
            $astResult = [PSCustomObject]@{
                Decision = if ($blocking.Count) { 'ask' } else { 'allow' }
                Reason = if ($blocking.Count) { ($blocking.Reason -join '; ') } else { 'read-only' }
                ExitCode = 0
                IDE = $IDE
                ToolName = $toolName
                Command = $command
                SubResults = $entries
                IsSkipped = $false
                IsUnknown = $false
            }
        }
        catch {
            $astError = $_.Exception.Message
            if ($bashSettings.on_unavailable -eq 'ask') {
                $astResult = [PSCustomObject]@{
                    Decision = 'ask'
                    Reason = "bash parser unavailable: $astError"
                    ExitCode = 0
                    IDE = $IDE
                    ToolName = $toolName
                    Command = $command
                    SubResults = @()
                    IsSkipped = $false
                    IsUnknown = $false
                }
            }
        }
        finally { Stop-BashAstSession -Session $session }
    }
    if ($OuterShell -eq 'bash' -and ($classifier -eq 'legacy' -or $logBoth -or $null -eq $astResult)) {
        # The AST pass may have mutated per-call drilldown state; the legacy
        # engine must start from the same clean baseline (S3.3 item 3).
        if ($astPassRan) { Reset-ScriptDrilldownState }
        $legacyResult = Invoke-ClassifyEngine -command $command -Config $Config -IDE $IDE -toolName $toolName -OuterShell $OuterShell
    }
    if ($OuterShell -ne 'bash') {
        $engineResult = $null
        if ($classifier -eq 'ast' -and (Get-Command BashFrontEnd -ErrorAction SilentlyContinue)) {
            $engineResult = Invoke-BashBridge -command $command -Config $Config -IDE $IDE -toolName $toolName -ShellSource $ShellSource
        }
        if ($null -eq $engineResult) {
            $engineResult = Invoke-ClassifyEngine -command $command -Config $Config -IDE $IDE -toolName $toolName -OuterShell $OuterShell
        }
    }
    elseif ($classifier -eq 'legacy') {
        $engineResult = $legacyResult
    }
    elseif ($astResult) {
        $engineResult = $astResult
    }
    else {
        # AST pass ran but failed and on_unavailable=legacy: use the legacy verdict.
        $engineResult = $legacyResult
    }
    if ($null -eq $engineResult) {
        $engineResult = [PSCustomObject]@{ Decision = 'ask'; Reason = "bash parser unavailable: $astError"; ExitCode = 0; IDE = $IDE; ToolName = $toolName; Command = $command; SubResults = @(); IsSkipped = $false; IsUnknown = $false }
    }
    $engineResult | Add-Member -MemberType NoteProperty -Name 'OuterShell' -Value $OuterShell -Force
    $engineResult | Add-Member -MemberType NoteProperty -Name 'ShellSource' -Value $ShellSource -Force
    if ($OuterShell -eq 'bash' -and $logBoth) {
        $astDecision = if ($astResult) { $astResult.Decision } else { 'unavailable' }
        $legacyDecision = if ($legacyResult) { $legacyResult.Decision } else { 'not-run' }
        $bashLog = [PSCustomObject]@{ ast_decision = $astDecision; legacy_decision = $legacyDecision; agree = ($astDecision -eq $legacyDecision); error = $astError }
        $engineResult | Add-Member -MemberType NoteProperty -Name 'BashAstLog' -Value $bashLog -Force
    }
    return $engineResult
}

# =============================================================================
# Invoke-ClassifyEngine (v6 Slice 1b: zero-diff extraction of STEP 4)
#
# The full STEP 4 classification pipeline, callable recursively for stdin
# bodies (Stdin-Consumer Gate, spec 3.4.1) and nested shell bodies.
# Invoke-Classify calls it once after STEPS 0-3 + Reset-ScriptDrilldownState;
# nested engine calls deliberately do NOT reset per-call state (idempotence).
#   -ForceDomain  skip Get-CommandDomain (gate knows the interpreter domain)
#   -IsRemote     propagate remote-host context into sub-command resolution
#   -Depth        nested-body depth; > 3 fails closed (no unbounded recursion)
#   -AllowArbitration  $false locks out the AST arbiter for stdin bodies
#                     (V2-B1/V4-B2: a body parsed out of stdin must not be
#                     re-arbitrated through the outer command line)
# =============================================================================

function Invoke-ClassifyEngine {
    param(
        [string]$command,
        [PSCustomObject]$Config,
        [string]$ForceDomain = '',
        [bool]$IsRemote = $false,
        [int]$Depth = 0,
        [bool]$AllowArbitration = $true,
        [string]$IDE = '',
        [string]$toolName = '',
        [string]$OuterShell = ''
    )

    # Depth guard (spec 3.3): nested shell bodies beyond 3 levels fail closed.
    if ($Depth -gt 3) {
        return (Repair-ResultProperties ([PSCustomObject]@{
            Decision       = 'ask'
            Reason         = 'nested shell body depth exceeded (> 3)'
            MatchedPattern = 'stdin-consumer-gate'
            ExitCode       = 0
            Command        = $command
            SubResults     = @()
            IsSkipped      = $false
            IsUnknown      = $false
        }))
    }

    # -- 4a: Domain detection (content-based) --
    $domain = if ($ForceDomain) { $ForceDomain } else { Get-CommandDomain -Command $command }
    $overrideLlmActive = (Get-EffectiveStrictness -Config $Config -Domain $domain) -eq 'normal_override_llm'

    # -- 4b: Split into sub-commands --
    $subCommands = @(Split-Commands -Command $command -Domain $domain)

    # -- 4b-1s: Bash-view stdin metadata (v6 1b, spec 3.3 F2) --
    # Split-BashTopLevel is the authoritative stdin view: it consumes heredocs
    # into ONE segment (Split-Commands leaks body lines as fake top-level
    # commands) and records HasStdinSource/StdinText/StdinIsLiteral/
    # IsPipelineSink per segment.
    $stdinMeta = [System.Collections.Generic.List[object]]::new()
    $bashSegs1s = @(Split-BashTopLevel -Text $command)
    foreach ($bs in $bashSegs1s) {
        [void]$stdinMeta.Add(@{
            Text           = "$($bs.CommandText)".Trim()
            Head           = (Get-SinkHeadInfo -Command "$($bs.CommandText)").Head
            HasStdinSource = [bool]$bs.HasStdinSource
            StdinText      = $bs.StdinText
            StdinIsLiteral = [bool]$bs.StdinIsLiteral
            IsPipelineSink = [bool]$bs.IsPipelineSink
            PipeIndex      = [int]$bs.PipeIndex
            IsProducer     = $false
            StdinLiteralDouble = $false
        })
    }
    # v6 Slice 3 (M4, design 6.6): Form 2 prior literal bindings. A TOP-LEVEL
    # unconditional single-quoted assignment ($s = 'literal') binds literal
    # text for a later pipeline stage that starts with $s, unless the variable
    # is mentioned anywhere else in a rebinding context (second assignment,
    # foreach iterator, [ref], -OutVariable/-PipelineVariable/-ErrorVariable/
    # -WarningVariable/-InformationVariable, Set-/New-/Clear-/Remove-Variable).
    $pyLitProducer = @{}
    $consumedBindingTexts = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    if ($domain -eq 'powershell') {
        $toksM4 = $null; $errsM4 = $null
        $astM4 = $null
        try { $astM4 = [System.Management.Automation.Language.Parser]::ParseInput($command, [ref]$toksM4, [ref]$errsM4) } catch { $astM4 = $null }
        if ($astM4 -and @($errsM4).Count -eq 0) {
            $pyBindMap = @{}
            foreach ($stM4 in $astM4.EndBlock.Statements) {
                if ($stM4 -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                    $stM4.Left -is [System.Management.Automation.Language.VariableExpressionAst]) {
                    $nmM4 = "$($stM4.Left.VariablePath.UserPath)"
                    # A bare string on the RHS arrives wrapped in a
                    # CommandExpressionAst; unwrap before the type test.
                    $rhsM4 = $stM4.Right
                    if ($rhsM4 -is [System.Management.Automation.Language.CommandExpressionAst]) { $rhsM4 = $rhsM4.Expression }
                    if ($rhsM4 -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
                        "$($rhsM4.StringConstantType)" -eq 'SingleQuoted' -and
                        -not $pyBindMap.Contains($nmM4)) {
                        $pyBindMap[$nmM4] = @{
                            Text = "$($stM4.Extent.Text)"
                            Rhs  = "$($rhsM4.Extent.Text)"
                            Body = "$($rhsM4.Value)"
                        }
                    }
                    else { $pyBindMap[$nmM4] = $null }
                }
            }
            foreach ($nmM4 in @($pyBindMap.Keys)) {
                if (-not $pyBindMap[$nmM4]) { continue }
                $escM4 = [regex]::Escape($nmM4)
                $restM4 = $command.Replace($pyBindMap[$nmM4].Text, ' ')
                # NOTE: build the regexes by concatenation so a literal '\$'
                # (regex-escaped dollar) reaches the engine. In a double-quoted
                # string "\`$$var" yields a raw '$' which the regex engine reads
                # as an end-anchor, silently disabling every rule.
                $disqM4 = @(
                    ('\$' + $escM4 + '\s*(\+|\-|\*|/|%)?='),
                    ('-(OutVariable|PipelineVariable|ErrorVariable|WarningVariable|InformationVariable|ov|pv|ev|wv|iv)(\s|:)\$?' + $escM4 + '\b'),
                    ('\bforeach\s*\(\s*\$' + $escM4 + '\b'),
                    ('\[ref\]\s*\$' + $escM4 + '\b'),
                    ('\b(Set|New|Clear|Remove)-Variable\s+(-Name\s+)?\$?' + $escM4 + '\b')
                )
                $badM4 = $false
                foreach ($dpM4 in $disqM4) { if ($restM4 -imatch $dpM4) { $badM4 = $true; break } }
                if ($badM4) { $pyBindMap[$nmM4] = $null; continue }
                $bStartM4 = $command.IndexOf($pyBindMap[$nmM4].Text)
                $bEndM4 = $bStartM4 + $pyBindMap[$nmM4].Text.Length
                for ($jM4 = 0; $jM4 -lt $stdinMeta.Count - 1; $jM4++) {
                    # The bound variable is the pipeline HEAD; the sink is the
                    # next segment (PipeIndex >= 1).
                    if ([int]$stdinMeta[$jM4 + 1].PipeIndex -lt 1) { continue }
                    $tM4 = "$($stdinMeta[$jM4].Text)"
                    if (-not $tM4) { continue }
                    if ($tM4 -imatch ('^\$' + $escM4 + '(\s|$)')) {
                        # PRIOR binding only: the consumer must occur after the
                        # assignment in the raw command (PY-71: binding after use).
                        if ($command.IndexOf($tM4, $bEndM4, [System.StringComparison]::Ordinal) -lt 0) { continue }
                        $pyLitProducer[$jM4 + 1] = $pyBindMap[$nmM4].Body
                        [void]$consumedBindingTexts.Add($pyBindMap[$nmM4].Text)
                        [void]$consumedBindingTexts.Add($pyBindMap[$nmM4].Rhs)
                        # The bare-variable pipeline head is also dead code.
                        [void]$consumedBindingTexts.Add($tM4.Trim())
                    }
                }
            }
        }
    }
    # v6 Slice 3 (FIX 8): inert literal-producer segments (PY-06/PY-70) get a
    # synthetic read_only sub-result in 4e instead of a Resolve-Command pass
    # (which would hand them the empty-tier case-pattern arm). Only producers
    # whose text cannot execute anything count: single-quoted forms, or
    # double-quoted forms with no '$'/backtick substitution.
    $producerLiteralTexts = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    # Literal-producer propagation: a pipeline segment that is a quoted string,
    # a here-string, or a file-less cat heredoc feeds LITERAL text to the next
    # segment. Any other stdin-consuming stage breaks the literal chain
    # (SG-42: cat <<EOF | sed | bash must stay fail-closed at bash).
    for ($i1s = 0; $i1s -lt $stdinMeta.Count - 1; $i1s++) {
        $m1s = $stdinMeta[$i1s]; $n1s = $stdinMeta[$i1s + 1]
        $body1s = $null
        $dbl1s = $false
        if ($m1s.Text -match "(?s)^@'\r?\n([\s\S]*?)\r?\n'@") { $body1s = $Matches[1] }
        elseif ($m1s.Text -match '(?s)^@"\r?\n([\s\S]*?)\r?\n"@') { $body1s = $Matches[1]; $dbl1s = $true }
        elseif ($m1s.Text -match "^'[^'\r\n]*'$") { $body1s = $m1s.Text.Substring(1, $m1s.Text.Length - 2) }
        elseif ($m1s.Text -match '^"[^"\r\n]*"$') { $body1s = $m1s.Text.Substring(1, $m1s.Text.Length - 2); $dbl1s = $true }
        elseif ($m1s.Head -eq 'cat' -and $m1s.HasStdinSource -and $m1s.StdinIsLiteral) {
            $catFileOp = $false
            foreach ($t1s in @((Get-SinkHeadInfo -Command $m1s.Text).Tokens | Select-Object -Skip 1)) {
                if (-not "$t1s".StartsWith('-') -and -not "$t1s".StartsWith('<')) { $catFileOp = $true; break }
            }
            if (-not $catFileOp) { $body1s = $m1s.StdinText }
        }
        # Only a PIPELINE continuation ('| next') consumes the producer's text;
        # adjacent segments on separate lines are independent statements
        # (CASE-492: a quoted string statement must not "feed" the next line).
        if ($null -ne $body1s -and "$body1s".Trim() -and [int]$n1s.PipeIndex -ge 1) {
            $m1s.IsProducer = $true
            $n1s.HasStdinSource = $true
            if (-not $dbl1s -or ("$body1s" -notmatch '[\x24`]')) {
                [void]$producerLiteralTexts.Add($m1s.Text.Trim())
            }
            if (-not $n1s.StdinIsLiteral) { $n1s.StdinText = $body1s; $n1s.StdinIsLiteral = $true; $n1s.StdinLiteralDouble = $dbl1s }
        }
    }
    # v6 Slice 3 (M4): apply certified prior variable bindings as literal stdin
    # producers for their consumer segments.
    foreach ($kM4 in $pyLitProducer.Keys) {
        $nM4 = $stdinMeta[[int]$kM4]
        $nM4.HasStdinSource = $true
        $nM4.StdinText = $pyLitProducer[$kM4]
        $nM4.StdinIsLiteral = $true
        $nM4.StdinLiteralDouble = $false
    }
    # Structural fragments never consume stdin as CODE: 'done < file' is a
    # data redirect feeding the whole loop, and a '|' inside a case pattern
    # is not a pipeline (CASE-210/214). Clear stdin flags on flow-control
    # keywords, braces, and case-arm fragments so neither the gate nor the
    # sovereignty append fires on them.
    foreach ($m1s in $stdinMeta) {
        $h1s = $m1s.Head
        if ($h1s -in @('done', 'fi', 'esac', 'do', 'then', 'else', 'elif', 'end', '}', '{', ';;', '(', ')') -or
            $h1s -match '\)$' -or $h1s -match '^\*') {
            $m1s.HasStdinSource = $false
            $m1s.IsPipelineSink = $false
            $m1s.StdinText = $null
        }
    }
    # Heredoc present: the Bash view replaces the leaky Split-Commands view so
    # body lines never reach classification as standalone commands.
    if ($command -match '(?<!<)<<-?[ \t]*(?!<)[\w''"]' -and $stdinMeta.Count -gt 0) {
        $subCommands = @(foreach ($m1s in $stdinMeta) {
            [PSCustomObject]@{
                CommandText = $m1s.Text
                Domain      = (Get-CommandDomain -Command $m1s.Text)
                IsPipeline  = [bool]($m1s.PipeIndex -ge 1)
            }
        })
    }
    # v6 1b (P6): texts of segments that carry a stdin source, and a marker
    # stripper used to feed Find-NestedCommands clean wrapper text (the raw
    # 'ssh host ''cmd'' <<EOF' form makes the ssh/docker peel manufacture
    # quote-mangled artifacts like "bash -s' <<'EOF").
    $stdinSegTexts = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($m1s2 in $stdinMeta) {
        if ($m1s2.HasStdinSource -and $m1s2.Text) { [void]$stdinSegTexts.Add($m1s2.Text) }
    }
    $stripStdinMarkers = {
        param([string]$Text)
        $t = [regex]::Replace($Text, '<<<\s*(?:"[^"]*"|''[^'']*''|\S+)', ' ')
        $t = [regex]::Replace($t, "<<-?\s*\\?(?:'[^']+'|`"[^`"]+`"|\w+)[\s\S]*$", ' ')
        $t = [regex]::Replace($t, "(?<![0-9<&])<(?![<&(])\s*[^\s<>&|]+", ' ')
        return (($t -replace '\s{2,}', ' ').Trim())
    }

    # -- 4b-2: PowerShell AST extraction (preferred when available) --
    # When the domain is powershell, use the AST parser to extract actual
    # cmdlet invocations while skipping variable assignments, loop structures,
    # and flow-control scaffolding.  If AST parsing fails, fall back to the
    # regex-based Split-Commands results (already in $subCommands).
    $astCommands = @()
    $safeExpressions = @()
    if ($domain -eq 'powershell') {
        $astCommands = @(Get-PowerShellCommands -Command $command)
        # Zero cmdlet invocations but a successful parse: the line may be pure
        # safe expressions (assignments, hashtables, .NET reads). Certify it so
        # we don't fall back to regex splitting.
        if ($astCommands.Count -eq 0) {
            $safeExpressions = @(Get-PowerShellSafeExpressions -Command $command -Config $Config)
        }
    }

    # -- 4c: Find nested commands (pwsh -Command, ssh, docker exec, kubectl exec) --
    # Run per sub-command SEGMENT, not on the full command string. The wrapper
    # patterns inside Find-NestedCommands are anchored (^pwsh..., ^ssh..., ...),
    # so calling it on a compound command ('cd x; pwsh -File y.ps1') never
    # matches — the string starts with 'cd'. That left the whole 'pwsh -File'
    # segment to the generic pwsh read_only pattern: a trusted script lost its
    # trusted_program tier (LLM could veto a trusted run) and an UNTRUSTED
    # script was allowed instead of asked (2026-09-17 production incident).
    # Per-segment, the anchored patterns match the wrapper segment itself. For
    # single-segment commands this is identical to the old full-string call.
    # Each nested entry's ParentCommand is the SEGMENT text, so the combination
    # step below suppresses exactly that segment (not the whole compound).
    $nestedCommands = @()
    foreach ($seg in $subCommands) {
        $segText4c = "$($seg.CommandText)".Trim()
        $probe4c = $segText4c
        $segStdin4c = $stdinSegTexts.Contains($segText4c)
        if ($segStdin4c) {
            $probe4c = & $stripStdinMarkers $segText4c
        }
        $nested4c = @(Find-NestedCommands -Command $probe4c -ParentDomain $seg.Domain)
        if ($segStdin4c -and $probe4c -ne $segText4c) {
            # Keep ParentCommand on the RAW segment text so the 4e stdin-context
            # matcher can attach the heredoc/pipe stdin to the peeled inner.
            foreach ($nn4c in $nested4c) { $nn4c.ParentCommand = $segText4c }
        }
        $nestedCommands += $nested4c
    }

    # -- 4c-2: Extract subshell commands $(command), <(...), >(...), `...` --
    $subshellCommands = @(Split-SubshellCommands -Command $command -ParentDomain $domain)

    # -- 4c-3: Check redirection targets --
    $redirectionResult = Test-RedirectionTarget -Command $command -Config $Config

    # Combine all commands to classify.
    # Prefer AST-extracted commands for PowerShell; fall back to regex split.
    if ($astCommands.Count -gt 0) {
        # AST walker already decomposed all wrappers/scriptblocks natively
        # (Get-AstWrapperInnerCommands + ScriptBlockAst recursion). Appending
        # Find-NestedCommands results would add phantom "commands" from data
        # expressions like [pscustomobject]@{...} that the AST correctly
        # identified as non-commands (2026-09-15: production log showed
        # unclassified [pscustomobject] fragments forcing unnecessary ask).
        $allCommands = $astCommands + $subshellCommands

        # -- 4b-2-unsafe: unsafe expressions nested inside allowed cmdlet calls --
        # v6 1c (design Stage-2): the command walker only sees CommandAsts, so
        # an unsafe expression embedded in an OTHERWISE-ALLOWED cmdlet call
        # (ForEach-Object { $_.Delete() }, Write-Output ($svc.Stop()), a
        # hashtable calculated property, a provider/env write beside a command)
        # never reaches Resolve-Command. Surface each such site as an atomic-ask
        # entry carrying the truthful diagnostic (Tier/MatchedPattern included).
        $unsafeExprs = @(Get-PowerShellUnsafeExpressions -Command $command -Config $Config)
        if ($unsafeExprs.Count -gt 0) {
            $allCommands = @($allCommands) + $unsafeExprs
        }

        # -- 4b-2b: CommandAst-free top-level statement certification (v6 1a) --
        # A top-level statement with NO CommandAst (e.g. '$null =
        # [System.IO.File]::WriteAllText(...)') is invisible to the command
        # walker, so it never reaches Resolve-Command and the arbiter never
        # runs (no blockers). Certify every such statement with Test-SafeAst
        # (the same gate the arbiter's Pass 2 uses); a failing statement
        # becomes an atomic-unknown entry so the decision stays ask with the
        # truthful static-method reason. Statements that DO contain a
        # CommandAst are skipped -- the walker already covers them.
        $astType4b2 = 'System.Management.Automation.Language.Parser' -as [type]
        if ($astType4b2) {
            $tok4b2 = $null; $err4b2 = $null
            try { $root4b2 = $astType4b2::ParseInput($command, [ref]$tok4b2, [ref]$err4b2) }
            catch { $root4b2 = $null }
            if ($root4b2 -and $root4b2.EndBlock -and -not ($err4b2 -and $err4b2.Count -gt 0)) {
                $ownCmds4b2 = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
                foreach ($st4b2 in $root4b2.EndBlock.Statements) {
                    foreach ($c4b2 in $st4b2.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true)) {
                        [void]$ownCmds4b2.Add($c4b2.Extent.Text.Trim())
                    }
                }
                foreach ($st4b2 in $root4b2.EndBlock.Statements) {
                    $cmdCount4b2 = @($st4b2.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true)).Count
                    if ($cmdCount4b2 -gt 0) { continue }
                    if (Test-SafeAst -Ast $st4b2 -AllowedCommands $ownCmds4b2 -Config $Config) { continue }
                    $stText4b2 = $st4b2.Extent.Text
                    # v6 1c: stamp the truthful diagnostic (provider-write /
                    # denied-env-var / static-method / ForEach member) when the
                    # AST helpers can name it; fall back to the generic wording.
                    $diag4b2 = Get-UnsafeAstDiagnostic -Text $stText4b2 -Config $Config
                    $entry4b2 = [PSCustomObject]@{
                        CommandText   = $stText4b2
                        Domain        = 'powershell'
                        IsPipeline    = $false
                        ParentCommand = $null
                        AtomicReason  = (Get-AtomicUnknownReason -Text $stText4b2 -Config $Config)
                        Tier          = 'unclassified'
                        MatchedPattern = $null
                    }
                    if ($diag4b2) {
                        $entry4b2.AtomicReason = $diag4b2.Reason
                        if ($diag4b2.Tier) { $entry4b2.Tier = $diag4b2.Tier }
                        $entry4b2.MatchedPattern = $diag4b2.MatchedPattern
                    }
                    $allCommands = @($allCommands) + $entry4b2
                }
            }
        }
    }
    elseif ($safeExpressions.Count -gt 0) {
        $allCommands = $safeExpressions + $nestedCommands + $subshellCommands
    }
    # -- 4b-3: Atomic unknown (2026-09-17 Layer 2) --
    # Zero cmdlets AND zero safe expressions, but the AST parse SUCCEEDED:
    # the input is one coherent unsafe expression (unlisted .NET method call,
    # property set, unlisted static). Do NOT regex-split it — Split-Commands
    # misreads ':' inside string interpolation and manufactures phantom
    # sub-command fragments (incident 2026-09-17 MiobuildHeaders: 2 garbage
    # fragments instead of the one real statement). Classify the WHOLE
    # statement as ONE atomic unknown. Nested/subshell commands are still
    # extracted and unioned (edge case 2/3 in the design doc). Parse FAILURE
    # (e.g. a bash for-loop) falls through to the legacy regex path below.
    # NOTE: call Get-PowerShellCommands DIRECTLY here — do NOT rely on
    # $astCommands, which is only populated for powershell-domain inputs. For
    # every non-powershell command (git, curl, docker, while-loops...) it stays
    # @(), so "$astCommands.Count -eq 0" would be true for ALL of them and —
    # since most shell text parses as valid PowerShell syntax — this branch
    # would wrongly turn real commands into atomic unknowns. Parsing the text
    # directly yields the TRUE cmdlet count for any domain: a real command has
    # >=1 CommandAst and is excluded; only pure expressions (0 cmdlets) pass.
    elseif ((@(Get-PowerShellCommands -Command $command)).Count -eq 0 -and
            $safeExpressions.Count -eq 0 -and
            (Test-PowerShellParses -Command $command)) {
        $atomicReason = Get-AtomicUnknownReason -Text $command -Config $Config
        # v6 1c: prefer the truthful AST diagnostic (provider/env write, ++/--
        # write, static method, ForEach member) over the generic regex wording.
        $atomicTier = 'unclassified'
        $atomicMp = $null
        $diag4b3 = Get-UnsafeAstDiagnostic -Text $command -Config $Config
        if ($diag4b3) {
            $atomicReason = $diag4b3.Reason
            if ($diag4b3.Tier) { $atomicTier = $diag4b3.Tier }
            $atomicMp = $diag4b3.MatchedPattern
        }
        # One synthetic entry carrying the pre-computed reason. It stays in
        # $allCommands (so count >= 1, no 4d early-return) and STEP 4e honors
        # its AtomicReason instead of re-resolving (Resolve-Command would emit
        # the generic 'unknown command' fallback). Nested/subshell commands are
        # still unioned so a wrapped modifying inner is not lost.
        $atomicEntry = [PSCustomObject]@{
            CommandText    = $command
            Domain         = 'powershell'
            IsPipeline     = $false
            ParentCommand  = $null
            AtomicReason   = $atomicReason
            Tier           = $atomicTier
            MatchedPattern = $atomicMp
        }
        $allCommands = @($atomicEntry) + $nestedCommands + $subshellCommands
    }
    elseif ($nestedCommands.Count -gt 0) {
        $parentTexts = [System.Collections.Generic.HashSet[string]]::new()
        foreach ($nc in $nestedCommands) {
            if ($nc.ParentCommand) {
                [void]$parentTexts.Add($nc.ParentCommand)
            }
        }
        $filteredSubCommands = @($subCommands | Where-Object {
            -not $parentTexts.Contains($_.CommandText)
        })
        $allCommands = $filteredSubCommands + $nestedCommands + $subshellCommands
    }
    else {
        $allCommands = $subCommands + $nestedCommands + $subshellCommands
    }

    # -- v6 1b (P6/P3): stdin-carrying segment sovereignty --
    # Every Bash-view segment that carries a stdin source MUST reach
    # Resolve-Command as its own entry, so the Step 0a gate sees the sink
    # (with its ctx). The AST branch drops wrapper entries (it keeps only
    # CommandAsts), and the parentTexts filter suppresses peeled wrappers;
    # both would hide 'ssh host <<EOF' or 'x | pwsh -NoExit -Command ...'
    # from the gate. Append any such segment that is not already an entry.
    foreach ($m1s3 in $stdinMeta) {
        if (-not $m1s3.HasStdinSource -or -not $m1s3.Text) { continue }
        $already = $false
        foreach ($ac3 in $allCommands) {
            if ("$($ac3.CommandText)".Trim() -ieq $m1s3.Text) { $already = $true; break }
        }
        if ($already) { continue }
        $allCommands = @($allCommands) + [PSCustomObject]@{
            CommandText   = $m1s3.Text
            Domain        = (Get-CommandDomain -Command $m1s3.Text)
            IsPipeline    = [bool]($m1s3.PipeIndex -ge 1)
            ParentCommand = $null
        }
    }
    # -- 4b-1t: per-entry stdin context matcher (v6 1b, spec 3.3 STEP 4e, P3) --
    # Map every entry in $allCommands to its Bash-view stdin segment:
    #   - direct entry: exact trimmed-text match; else a stdin-carrying
    #     segment that is a leading prefix of the entry text (Split-Commands
    #     keeps 'bash < evil.sh' whole while the Bash view strips the marker
    #     to 'bash').
    #   - nested entry: ParentCommand match. A code-source wrapper segment
    #     (shell -c, pwsh -Command, cmd /c) passes its stdin DOWN to every
    #     extracted inner command (P3 inheritance: 'bash -c bash' and
    #     'pwsh -Command ''pwsh -'' must gate-ask their inner sinks).
    $findStdinMeta = {
        param([string]$Text)
        $tt = "$Text".Trim()
        if (-not $tt) { return $null }
        foreach ($mm in $stdinMeta) {
            if ($mm.Text -and $mm.Text -ieq $tt) { return $mm }
        }
        foreach ($mm in $stdinMeta) {
            if (-not $mm.Text -or -not $mm.HasStdinSource) { continue }
            if ($tt.Length -gt $mm.Text.Length -and
                $tt.StartsWith($mm.Text, [System.StringComparison]::OrdinalIgnoreCase)) {
                $nx = $tt.Substring($mm.Text.Length)
                if ($nx -match '^\s*<') { return $mm }
            }
        }
        return $null
    }

    # P3 (v6 1b): a code-source wrapper segment passes its stdin down to the
    # commands extracted from its code operand. True for shell -c/bundle-c,
    # pwsh/powershell -Command/-c/-CommandWithArgs/-cwa, and cmd /c.
    $testCodeWrapper = {
        param([string]$Text)
        $hiW = Get-SinkHeadInfo -Command $Text
        $hW = $hiW.Head
        $tkW = @($hiW.Tokens)
        if ($hW -in @('bash', 'sh', 'zsh', 'dash', 'ash', 'ksh', 'mksh', 'fish', 'csh', 'tcsh')) {
            return [bool](@($tkW | Where-Object { $_ -cmatch '^-[a-zA-Z]*c[a-zA-Z]*$' }).Count)
        }
        if ($hW -in @('pwsh', 'powershell')) {
            return [bool](@($tkW | Where-Object { $_ -imatch '^(?:-command|-c|-commandwithargs|-cwa)$' }).Count)
        }
        if ($hW -eq 'cmd') {
            return [bool](@($tkW | Where-Object { $_ -imatch '^/[cC]$' }).Count)
        }
        return $false
    }

    # P6 (v6 1b): a REMOTE wrapper segment (ssh / docker exec / kubectl exec)
    # also passes its stdin down to the inner command it carries ('ssh host
    # ''bash -s'' <<EOF' runs the heredoc through bash on the remote host).
    $testRemoteWrapper = {
        param([string]$Text)
        $hiR = Get-SinkHeadInfo -Command $Text
        $hR = $hiR.Head
        $tkR = @($hiR.Tokens)
        if ($hR -eq 'ssh') { return $true }
        if ($hR -in @('docker', 'kubectl')) {
            return [bool](@($tkR | Where-Object { $_ -imatch '^exec$' }).Count)
        }
        return $false
    }

    # -- F8 (v6 1b, spec 3.3): whole-call CWD-change taint. Any command in the
    # call whose head changes the location poisons CWD-relative decisions for
    # the WHOLE call (and for nested engine calls via the script variable). --
    if (-not $script:CwdChangedInCall) {
        foreach ($scF8 in $allCommands) {
            $hF8 = (Get-SinkHeadInfo -Command "$($scF8.CommandText)").Head
            if ($hF8 -in @('cd', 'chdir', 'set-location', 'sl', 'push-location', 'pushd', 'pop-location', 'popd')) {
                $script:CwdChangedInCall = $true
                break
            }
        }
    }

    # -- 4d: Edge case - if no commands were extracted, classify raw command directly --
    if ($allCommands.Count -eq 0) {
        $meta4d = & $findStdinMeta $command
        $ctx4d = $null
        if ($meta4d -and ($meta4d.HasStdinSource -or $meta4d.IsPipelineSink -or $null -ne $meta4d.StdinText)) {
            $ctx4d = New-ResolveContext -HasStdinSource $meta4d.HasStdinSource -StdinText $meta4d.StdinText `
                -StdinIsLiteral $meta4d.StdinIsLiteral -IsPipelineSink $meta4d.IsPipelineSink `
                -IsRemote $IsRemote -Depth $Depth
        }
        $directResult = Resolve-Command -Command $command -Domain $domain -Config $Config -Ctx $ctx4d

        return (Add-OverrideLlmMarker -Result (Repair-ResultProperties ([PSCustomObject]@{
            Decision    = $directResult.Decision
            Reason      = $directResult.Reason
            # Always 0: a decision was produced (see STEP 1.5 note); exit 2 would
            # hard-block instead of prompting.
            ExitCode    = 0
            IDE         = $IDE
            ToolName    = $toolName
            Command     = $command
            SubResults  = @($directResult)
            IsSkipped   = $false
            IsUnknown   = $false
        })) -Active $overrideLlmActive)
    }

    # -- 4e: Classify each sub-command --
    $subResults = [System.Collections.Generic.List[PSCustomObject]]::new()
    $blockingCommands = [System.Collections.Generic.List[PSCustomObject]]::new()

    # R2 (2026-09-18): a sub-command that executes on a REMOTE host must not be
    # auto-allowed by this machine's editable_paths/CWD/temp policy. If the command
    # contains a remote wrapper, treat its sub-commands as remote so Resolve-Command's
    # Step 0g-delete skips them (pre-change ask behavior preserved). Remote wrappers:
    # ssh / docker exec / kubectl exec / Invoke-Command -ComputerName. Local wrappers
    # (pwsh -Command, bash -c, cmd /c, plain Invoke-Command) run on this machine and
    # are NOT remote. Command-level (not per-sub-command) because the AST path drops
    # ParentCommand; this is fail-closed — it can only over-ask a rare mixed local+
    # remote compound, never under-ask (a security hole).
    $remoteWrapperRe = '(?:\bssh\s|\bdocker\s+exec\b|\bkubectl\s+exec\b|\bInvoke-Command\s+.*?-ComputerName\b)'

    foreach ($sc in $allCommands) {
        $isRemote = [bool]($IsRemote -or ($command -match $remoteWrapperRe))
        # Atomic-unknown marker (2026-09-17 Layer 2): the reason was computed
        # at the combination step for the WHOLE statement. Re-resolving would
        # emit the generic 'unknown command' fallback, so use it verbatim.
        if ($sc.PSObject.Properties['AtomicReason']) {
            $r = [PSCustomObject]@{
                Command        = $sc.CommandText
                Decision       = 'ask'
                Reason         = $sc.AtomicReason
                MatchedPattern = $null
                Risk           = 'unknown'
                Tier           = 'unclassified'
            }
            # v6 1c: unsafe-expression entries (Get-PowerShellUnsafeExpressions,
            # 4b-2b diagnostics) stamp their own Tier/MatchedPattern so the
            # 4f arbitration gate sees a known blocker (e.g. denied-env-var)
            # and the subresult-tier assertions hold.
            if ($sc.PSObject.Properties['MatchedPattern'] -and $sc.MatchedPattern) {
                $r.MatchedPattern = $sc.MatchedPattern
            }
            if ($sc.PSObject.Properties['Tier'] -and $sc.Tier) {
                $r.Tier = $sc.Tier
            }
            # Script drilldown FAILURE entry (2026-09-20, §8.3): stamp a KNOWN
            # blocker pattern so the AST-arbiter gate stays closed for drilldown
            # asks — the arbiter only re-parses the original command line and cannot
            # see file contents, so letting it run would waste a parse and re-enter
            # the engine (F6) before inevitably returning 'NO'. Decision is ask
            # either way; this only keeps the reason truthful and the gate honest.
            if ($sc.PSObject.Properties['DrilldownMarker']) {
                $r.MatchedPattern = 'script-drilldown'
            }
        }
        else {
            # v6 1b (spec 3.3 STEP 4e): build this entry's stdin context from its
            # Bash-view segment, with P3 inheritance through code-source wrappers.
            $ctx4e = $null
            $inhMeta4e = $null
            $metaE = & $findStdinMeta $sc.CommandText
            if ($metaE -and ($metaE.HasStdinSource -or $metaE.IsPipelineSink -or $null -ne $metaE.StdinText)) {
                $inhMeta4e = $metaE
            }
            else {
                $parTxt4e = "$($sc.ParentCommand)"
                if ($parTxt4e) {
                    $pm4e = & $findStdinMeta $parTxt4e
                    if ($pm4e -and $pm4e.HasStdinSource -and
                        ((& $testCodeWrapper $parTxt4e) -or (& $testRemoteWrapper $parTxt4e))) { $inhMeta4e = $pm4e }
                }
                if (-not $inhMeta4e) {
                    # AST-extracted entries can lose ParentCommand (e.g. inside a
                    # here-string body): fall back to containment inside a
                    # stdin-carrying code-wrapper segment.
                    $tt4e = "$($sc.CommandText)".Trim()
                    if ($tt4e) {
                        foreach ($mm4e in $stdinMeta) {
                            if (-not $mm4e.HasStdinSource -or -not $mm4e.Text) { continue }
                            if (-not ((& $testCodeWrapper $mm4e.Text) -or (& $testRemoteWrapper $mm4e.Text))) { continue }
                            if ($mm4e.Text.IndexOf($tt4e, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                                $inhMeta4e = $mm4e
                                break
                            }
                        }
                    }
                }
            }
            if ($inhMeta4e) {
                $ctx4e = New-ResolveContext -HasStdinSource ([bool]$inhMeta4e.HasStdinSource) -StdinText $inhMeta4e.StdinText `
                    -StdinIsLiteral ([bool]$inhMeta4e.StdinIsLiteral) -IsPipelineSink ([bool]$inhMeta4e.IsPipelineSink) `
                    -IsRemote $isRemote -Depth $Depth -StdinLiteralDouble ([bool]$inhMeta4e.StdinLiteralDouble)
            }
            # v6 Slice 3 (M4): a top-level literal-binding assignment whose
            # variable is certified-consumed by a later python stdin sink is a
            # dead statement; suppress its 'unknown command' sub-result so the
            # aggregate tier stays read_only (PY-70).
            $scTxt4e = "$($sc.CommandText)".Trim()
            if ($scTxt4e -and ($consumedBindingTexts.Contains($scTxt4e) -or $producerLiteralTexts.Contains($scTxt4e))) {
                $r = [PSCustomObject]@{
                    Command        = $sc.CommandText
                    Decision       = 'allow'
                    Reason         = 'literal stdin producer certified by consumer gate'
                    MatchedPattern = 'python-literal-binding'
                    Risk           = 'none'
                    Tier           = 'read_only'
                }
                $subResults.Add($r) | Out-Null
                continue
            }
            $r = Resolve-Command -Command $sc.CommandText -Domain $sc.Domain -Config $Config -IsRemote $isRemote -Ctx $ctx4e

            # v6 1b (SG-24): process substitution feeding a shell is an uninspected
            # script file - the gate never sees it (no stdin source), so ask here.
            $psTxt = "$($sc.CommandText)"
            $psHi = Get-SinkHeadInfo -Command $psTxt
            if ($psHi.Head -in @('bash', 'sh', 'zsh', 'dash', 'ash', 'ksh', 'mksh', 'fish', 'csh', 'tcsh') -and
                ($psTxt -match '<\(' -or $psTxt -match '>\(')) {
                $r = ConvertTo-GateAsk -Command $sc.CommandText -Reason "shell script file execution not inspected: process substitution (fail-closed)"
            }

            # Script drilldown origin stamping (2026-09-20, §8.3): a STATEMENT entry
            # carries OriginScript/LineNumber/DisplayText from the engine. Copy them
            # onto the SubResult so 4f can format script-origin reasons and the LLM
            # scope filter sees the origin. For a BLOCKING statement (modifying OR
            # unknown) rewrite Reason to the §6-2 template; allow statements keep
            # their normal reason (they never reach 4f).
            if ($sc.PSObject.Properties['OriginScript']) {
                $r | Add-Member -Force NoteProperty 'OriginScript' "$($sc.OriginScript)"
                # NOTE (2026-09-21 fix): build the int in a variable first. In
                # ARGUMENT mode PowerShell does NOT treat a leading [int] as a cast -
                # '[int]$sc.LineNumber' was parsed as an expandable string and stored
                # the literal text '[int]<entry dump>.LineNumber' as the property
                # value. An assignment (expression mode) performs a real conversion.
                if ($sc.PSObject.Properties['LineNumber']) {
                    $scLineNumber = [int]$sc.LineNumber
                    $r | Add-Member -Force NoteProperty 'LineNumber' $scLineNumber
                }
                if ($sc.PSObject.Properties['DisplayText']) { $r | Add-Member -Force NoteProperty 'DisplayText' "$($sc.DisplayText)" }
                if ($r.Decision -eq 'ask') {
                    $stmt = "$($sc.CommandText)"
                    if ($stmt.Length -gt 80) { $stmt = $stmt.Substring(0, 80) + '...' }
                    $kind = if ($r.MatchedPattern) { 'modifying command' } else { 'unknown command' }
                    $line = if ($sc.PSObject.Properties['LineNumber']) { " (line $($sc.LineNumber))" } else { '' }
                    $r.Reason = "script $($sc.OriginScript) contains ${kind}: ${stmt}${line}"
                }
            }
        }

        # R2 tier stamp (§4.3, merge-relevant): if this segment is an allow with a
        # redirect whose target is editable/CWD/temp, stamp Tier='editable_path' so
        # the LLM merge can suppress vetoes on it (INV-2 for writes). Never overwrite
        # an existing MEANINGFUL tier (e.g. 'trusted_program', 'safe_expr'). A plain
        # 'read_only' tier is NOT meaningful here — a read-only cmdlet that also writes
        # to an editable/temp target via redirect IS path-policy-governed, so upgrade it
        # to 'editable_path' (this is what makes INV-2-for-writes work: the segment the
        # LLM's flagged index points at must carry the suppressible tier).
        $curTier = "$($r.Tier)"
        if ($r.Decision -eq 'allow' -and ($curTier -eq '' -or $curTier -eq 'read_only')) {
            $segRedir = Test-RedirectionTarget -Command $sc.CommandText -Config $Config
            if ($segRedir.HasRedirection -and $segRedir.Decision -eq 'allow') {
                $rr = "$($segRedir.Reason)"
                if ($rr -match 'temp path|under current directory|editable path') {
                    $r | Add-Member -MemberType NoteProperty -Name 'Tier' -Value 'editable_path' -Force
                }
            }
        }

        $subResults.Add($r)

        if ($r.Decision -eq "ask") {
            $blockingCommands.Add($r)
        }
    }

    # -- 4e-2: Integrate redirection target classification --
    if ($redirectionResult.HasRedirection) {
        # R2 tier stamp (§4.3, display/logging only): this entry is EXCLUDED from the
        # LLM's indexed list (scope filter drops MatchedPattern='redirection-target'),
        # so the stamp changes nothing in the merge — it makes logs, subresult-tier
        # assertions, and check_blindspot tier display truthful. ask -> modifying;
        # allow with a real path-write target (temp/CWD/editable) -> editable_path.
        $redirTier = ''
        if ($redirectionResult.Decision -eq 'ask') {
            $redirTier = 'modifying'
        } elseif ($redirectionResult.Decision -eq 'allow') {
            $rr = "$($redirectionResult.Reason)"
            if ($rr -match 'temp path|under current directory|editable path') {
                $redirTier = 'editable_path'
            } else {
                # Plain-allow fd/input redirects (2>&1, <<, <<<) write no file:
                # stamp read_only so no SubResult is left unlabeled (DOM-31).
                $redirTier = 'read_only'
            }
        }
        $redirSubResult = [PSCustomObject]@{
            Command        = $command
            Decision       = $redirectionResult.Decision
            Reason         = $redirectionResult.Reason
            MatchedPattern = "redirection-target"
            Risk           = $redirectionResult.Risk
            Tier           = $redirTier
        }
        $subResults.Add($redirSubResult)

        if ($redirectionResult.Decision -eq "ask") {
            $blockingCommands.Add($redirSubResult)
        }
    }

    # =========================================================================
    # STEP 4f: Aggregate
    # =========================================================================

    if ($blockingCommands.Count -gt 0) {
        # -------------------------------------------------
        # AST-as-arbiter gate: only when EVERY blocker is the unknown-command
        # fallback. Known modifying matches and redirection blocks (both have
        # a MatchedPattern) bypass arbitration entirely.
        # -------------------------------------------------
        $knownBlockers = @($blockingCommands | Where-Object { $_.MatchedPattern })
        if ($knownBlockers.Count -eq 0 -and $AllowArbitration) {
            $arbiterResult = Invoke-PowerShellArbitration -Command $command -Config $Config
            if ($arbiterResult.Conclusive) {
                # Tier stamp-back (G5 fix): arbitration just proved every
                # statement safe, but the SubResults emitted BEFORE it ran
                # still carry the unknown-command fallback's empty tier
                # (e.g. the Invoke-Command -ScriptBlock { ... } wrapper).
                # Stamp the arbiter-resolved tiers onto those entries so
                # downstream consumers (the LLM second-opinion merge) see the
                # truthful tier. Existing non-empty tiers are never touched;
                # empty stamps are skipped.
                if ($arbiterResult.TierMap) {
                    foreach ($sr in $subResults) {
                        if ($sr.MatchedPattern -eq 'redirection-target') { continue }
                        $hasTierProp = $null -ne $sr.PSObject.Properties['Tier']
                        if ($hasTierProp -and -not [string]::IsNullOrEmpty($sr.Tier)) { continue }
                        $key = "$($sr.Command)".Trim()
                        $stamped = $arbiterResult.TierMap[$key]
                        if ($stamped) {
                            if ($hasTierProp) { $sr.Tier = $stamped }
                            else { $sr | Add-Member -NotePropertyName Tier -NotePropertyValue $stamped }
                        }
                    }
                }
                # Tier upgrade (2026-09-17): Conclusive=true means Test-SafeAst
                # passed on EVERY statement — they are provably read-only. The
                # TierMap above only covers entries with a CommandAst node; pure
                # expressions (atomic unknowns, subshell fragments) have no map
                # entry and still carry the pre-arbitration 'unclassified' tier.
                # Upgrade those to 'read_only' so downstream consumers (LLM merge,
                # check_blindspot, log display) see the truthful tier. Only
                # 'unclassified' is touched — never strictness_gated, read_only,
                # safe_expr, or other meaningful tiers.
                foreach ($sr in $subResults) {
                    if ($sr.MatchedPattern -eq 'redirection-target') { continue }
                    if ($sr.Tier -eq 'unclassified') { $sr.Tier = 'read_only' }
                }
                $r = Add-OverrideLlmActiveStamp (Repair-ResultProperties ([PSCustomObject]@{
                    Decision    = "allow"
                    Reason      = "read-only (PowerShell AST arbitration)"
                    ExitCode    = 0
                    IDE         = $IDE
                    ToolName    = $toolName
                    Command     = $command
                    SubResults  = $subResults.ToArray()
                    IsSkipped   = $false
                    IsUnknown   = $false
                })) $Config $domain
                return $r
            }
        }

        # Build reason string listing ALL blocking commands
        $blockingReasons = [System.Collections.Generic.List[string]]::new()
        foreach ($bc in $blockingCommands) {
            # Script drilldown (2026-09-20, §8.4): two blocker shapes must print
            # their pre-formatted Reason VERBATIM instead of the 'pattern (risk)'
            # form — both carry a non-null MatchedPattern, so without this FIRST
            # branch they would fall into the arm below and lose the reason text:
            #   - a STATEMENT entry with OriginScript: 4e rewrote Reason to the §6-2
            #     template ('script x.ps1 contains modifying command: Copy-Item (line 6)')
            #   - a FAILURE entry (MatchedPattern='script-drilldown'): Reason is the
            #     fail-closed AtomicReason ('script file not found: ...', 'recursive
            #     script invocation detected', ...).
            if (($bc.MatchedPattern -eq 'script-drilldown') -or ($bc.PSObject.Properties['OriginScript'] -and $bc.Reason)) {
                $blockingReasons.Add("$($bc.Reason)")
            }
            elseif ($bc.MatchedPattern -and $bc.Risk) {
                $blockingReasons.Add("$($bc.MatchedPattern) ($($bc.Risk))")
            }
            elseif ($bc.MatchedPattern) {
                $blockingReasons.Add($bc.MatchedPattern)
            }
            else {
                $blockingReasons.Add($bc.Reason)
            }
        }
        $reason = ($blockingReasons -join ", ")

        # Add pipeline context with richer description
        # Collect pipeline segments from Split-Commands results
        $pipelineParts = [System.Collections.Generic.List[string]]::new()
        foreach ($sc in $subCommands) {
            if ($sc.IsPipeline) {
                $pipelineParts.Add($sc.CommandText)
            }
        }

        # Fallback: if no pipeline parts from sub-commands, check raw command
        # for pipe characters (handles linux/dos domain pipelines)
        if ($pipelineParts.Count -eq 0 -and $command -match '\|') {
            $rawParts = @($command -split '\|' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            if ($rawParts.Count -gt 1) {
                foreach ($rp in $rawParts) {
                    $pipelineParts.Add($rp)
                }
            }
        }

        if ($pipelineParts.Count -gt 1) {
            # Build a rich pipeline chain that includes the modifying command
            $pipelineChain = $pipelineParts -join " -> "
            $reason += ". Pipeline: $pipelineChain"
        }

        $askResult = Add-OverrideLlmActiveStamp (Repair-ResultProperties ([PSCustomObject]@{
            Decision    = "ask"
            Reason      = $reason
            ExitCode    = 0
            IDE         = $IDE
            ToolName    = $toolName
            Command     = $command
            SubResults  = $subResults.ToArray()
            IsSkipped   = $false
            IsUnknown   = $false
        })) $Config $domain
        return $askResult
    }

    # All commands are read-only - allow
    $allowResult = Add-OverrideLlmActiveStamp (Repair-ResultProperties ([PSCustomObject]@{
        Decision    = "allow"
        Reason      = "read-only"
        ExitCode    = 0
        IDE         = $IDE
        ToolName    = $toolName
        Command     = $command
        SubResults  = $subResults.ToArray()
        IsSkipped   = $false
        IsUnknown   = $false
    })) $Config $domain
    return $allowResult
}

# =============================================================================
# Invoke-PowerShellArbitration  (AST-as-arbiter)
#
# Activated ONLY when the primary pipeline's final decision is ask AND every
# blocking sub-result is the unknown-command fallback (MatchedPattern = null).
# Re-parses the whole original line with the PowerShell AST and returns
# CONCLUSIVE-ALLOW only when every top-level statement is fully accounted for:
#   - every CommandAst resolves to a KNOWN allow (directly, or as a wrapper
#     whose extracted inner commands all allow), and
#   - every remaining node passes Test-SafeAst with those allowed commands.
# Any gap => NOT conclusive => caller keeps the original ask unchanged.
# On conclusive allow, TierMap carries the arbiter-resolved tier per command
# extent text (worst-tier-wins across a wrapper's inner commands) so the
# caller can stamp truthful tiers back onto the pre-arbitration sub-results.
# =============================================================================

function Get-AtomicUnknownReason {
    <#
    .SYNOPSIS
        Computes the atomic-unknown ask reason for one unsafe PowerShell
        expression (2026-09-17 Layer 2 wording; shared by the 4b-3 whole-
        statement branch and the 4b-2b CommandAst-free statement gate).
        Denylist wording wins over not-on-allowlist, which wins over the
        generic fail-closed text.
    #>
    param(
        [string]$Text,
        [PSCustomObject]$Config
    )
    # Unanchored: the static call may sit behind an assignment LHS
    # ($x = [Type]::Method(...)).
    # Truthfulness guard: only name it "not on allowlist" when the matched
    # Type::Method is genuinely absent from the static allowlist -- an
    # allowlisted static inside a partially-unsafe expression would
    # otherwise get a misleading message (decision stays ask either way).
    $staticSet = $null
    if ($Config -and (Get-Member -InputObject $Config -Name '_dotnetStaticMethodAllowlist' -MemberType NoteProperty -ErrorAction SilentlyContinue)) {
        $staticSet = $Config._dotnetStaticMethodAllowlist
    }
    # R3 (2026-09-18): static regex array for the miss-then-regex fallback.
    $staticRegexes = @()
    if ($Config -and (Get-Member -InputObject $Config -Name '_dotnetStaticMethodAllowlistRegex' -MemberType NoteProperty -ErrorAction SilentlyContinue)) {
        $staticRegexes = @($Config._dotnetStaticMethodAllowlistRegex)
    }
    $isUnlistedStatic = $false
    $isDeniedStatic = $false
    $atomType = $null
    $atomMethod = $null
    if ($Text -match '\[([^\]]+)\]\s*::\s*([A-Za-z_]\w*)\s*\(') {
        # Capture $Matches into locals IMMEDIATELY: the allow-regex loop
        # below re-runs -match on $writtenKey and CLOBBERS $Matches (rows
        # without capture groups, e.g. the Class-C families, leave
        # $Matches[1] null -> method call on null crashed - caught by the
        # F5 red/green run 2026-09-19).
        $atomType = $Matches[1].Trim()
        $atomMethod = $Matches[2]
        $writtenKey = "$atomType::$atomMethod"
        $onExact = $staticSet -and $staticSet.Contains($writtenKey)
        # Regex fallback: an allowlisted-by-regex static is "on the allowlist"
        # for truthfulness purposes (avoids a misleading 'not on allowlist'
        # message). Decision stays ask either way.
        $onRegex = $false
        if (-not $onExact) {
            foreach ($re in $staticRegexes) {
                if ($null -eq $re) { continue }
                if ($writtenKey -match $re) { $onRegex = $true; break }
            }
        }
        $isUnlistedStatic = (-not $onExact) -and (-not $onRegex)
        # F5 (2026-09-19): a DENIED static outranks both wordings - name the
        # denylist so the ask reason says WHY (deny beats allow by design).
        # Decision stays ask either way; wording only.
        $isDeniedStatic = Test-StaticDeniedByText -Config $Config -TypeName $atomType -MethodName $atomMethod
    }
    if ($isDeniedStatic) {
        return "static method denied by denylist: [$atomType]::$atomMethod (see safe_expressions.dotnet_static_method_denylist)"
    }
    elseif ($isUnlistedStatic) {
        return "static method not on allowlist: [$atomType]::$atomMethod (see safe_expressions.dotnet_static_method_allowlist)"
    }
    else {
        $truncatedAtomic = $Text.Substring(0, [Math]::Min(80, $Text.Length))
        return "unsafe PowerShell expression (fail-closed): $truncatedAtomic"
    }
}

function Invoke-PowerShellArbitration {
    param(
        [string]$Command,
        [PSCustomObject]$Config
    )

    $result = [PSCustomObject]@{ Conclusive = $false; TierMap = $null }

    $astType = 'System.Management.Automation.Language.Parser' -as [type]
    if (-not $astType) { return $result }

    $tokens = $null
    $errors = $null
    try {
        $ast = $astType::ParseInput($Command, [ref]$tokens, [ref]$errors)
    }
    catch { return $result }
    if ($errors -and $errors.Count -gt 0) { return $result }
    if (-not $ast -or -not $ast.EndBlock) { return $result }
    if ($ast.BeginBlock -and $ast.BeginBlock.Statements.Count -gt 0) { return $result }
    if ($ast.ProcessBlock -and $ast.ProcessBlock.Statements.Count -gt 0) { return $result }

    $statements = $ast.EndBlock.Statements
    if ($statements.Count -eq 0) { return $result }

    $allowed = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $tierMap = @{}

    # Pass 1: every embedded command must resolve ALLOW (Resolve-AsArbiter
    # returns the resolved TIER on success, 'NO' on failure). Tiers are
    # collected per command-extent so the caller can stamp them back onto
    # the sub-results the pipeline emitted BEFORE arbitration ran (wrappers
    # like Invoke-Command -ScriptBlock { ... } are otherwise left with the
    # unknown-command fallback's empty tier).
    foreach ($stmt in $statements) {
        $cmdAsts = $stmt.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true)
        foreach ($c in $cmdAsts) {
            $tier = Resolve-AsArbiter -CommandAst $c -Config $Config -Depth 0
            if ($tier -eq 'NO') { return $result }
            [void]$allowed.Add($c.Extent.Text.Trim())
            $key = $c.Extent.Text.Trim()
            if ($tierMap.ContainsKey($key)) { $tierMap[$key] = Merge-WorstTier $tierMap[$key] $tier }
            else { $tierMap[$key] = $tier }
        }
    }

    # Pass 2: every statement must certify as a safe expression (commands in
    # $allowed are treated as pre-approved leaves).
    foreach ($stmt in $statements) {
        if (-not (Test-SafeAst -Ast $stmt -AllowedCommands $allowed -Config $Config)) { return $result }
    }

    $result.Conclusive = $true
    $result.TierMap = $tierMap
    return $result
}

# Merge-WorstTier: strictness_gated outranks read_only outranks '' — the
# tier of a wrapper is the tier of its most user-accepted-risky inner
# command (gated is the bucket the user already accepts at normal
# strictness, so a wrapper over gated + read-only inners stamps gated).
function Merge-WorstTier {
    param([string]$A, [string]$B)
    if (-not $A) { $A = '' }
    if (-not $B) { $B = '' }
    $rank = @{ 'strictness_gated' = 2; 'read_only' = 1; '' = 0 }
    $ra = 0; $rb = 0
    if ($rank.ContainsKey($A)) { $ra = $rank[$A] }
    if ($rank.ContainsKey($B)) { $rb = $rank[$B] }
    if ($rb -gt $ra) { return $B }
    return $A
}

function Resolve-FunctionDefinitionAsArbiter {
    <#
    .SYNOPSIS
        Arbiter-side decomposition of a function-definition text
        ('function X { cmd }'). Returns the worst body tier on success,
        'NO' when the text is not a single function definition or any body
        command cannot be shown safe. Body commands use PLAIN Resolve-Command
        (not the arbiter) so script drilldown still inspects -File targets.
    #>
    param(
        [string]$Text,
        [PSCustomObject]$Config,
        [int]$Depth
    )
    if ($Depth -gt 5) { return 'NO' }
    $astType = 'System.Management.Automation.Language.Parser' -as [type]
    if (-not $astType) { return 'NO' }
    $tokens = $null; $errors = $null
    try { $ast = $astType::ParseInput($Text, [ref]$tokens, [ref]$errors) }
    catch { return 'NO' }
    if ($errors -and $errors.Count -gt 0) { return 'NO' }
    if (-not $ast -or -not $ast.EndBlock) { return 'NO' }
    $stmts = @($ast.EndBlock.Statements)
    if ($stmts.Count -ne 1) { return 'NO' }
    $fn = $stmts[0] -as [System.Management.Automation.Language.FunctionDefinitionAst]
    if (-not $fn -or -not $fn.Body -or -not $fn.Body.EndBlock) { return 'NO' }

    $bodyAllowed = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $worst = ''
    foreach ($bstmt in $fn.Body.EndBlock.Statements) {
        foreach ($bc in $bstmt.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true)) {
            $btext = $bc.Extent.Text.Trim()
            if (-not $btext) { return 'NO' }
            $bdom = Get-CommandDomain -Command $btext
            $br = Resolve-Command -Command $btext -Domain $bdom -Config $Config
            if ($br.Decision -ne 'allow') { return 'NO' }
            $worst = Merge-WorstTier $worst "$($br.Tier)"
            [void]$bodyAllowed.Add($btext)
        }
    }
    foreach ($bstmt in $fn.ScriptBlock.EndBlock.Statements) {
        if (-not (Test-SafeAst -Ast $bstmt -AllowedCommands $bodyAllowed -Config $Config)) { return 'NO' }
    }
    return $worst
}

function Resolve-AsArbiter {
    <#
    .SYNOPSIS
        Arbiter-side resolution of one CommandAst. Returns the resolved TIER
        string ('strictness_gated' / 'read_only' / '' when the allow carries
        no tier) on success, 'NO' when the command cannot be shown safe.
        For wrappers the tier is Merge-WorstTier over the inner commands.
    #>
    param(
        $CommandAst,
        [PSCustomObject]$Config,
        [int]$Depth
    )

    if ($Depth -gt 5) { return 'NO' }

    # Call-operator scriptblock: recurse into the scriptblock body.
    if (($CommandAst.InvocationOperator -eq 'Ampersand' -or $CommandAst.InvocationOperator -eq 'Dot') -and
        $CommandAst.CommandElements.Count -eq 1 -and
        $CommandAst.CommandElements[0] -is [System.Management.Automation.Language.ScriptBlockExpressionAst]) {
        $sb = $CommandAst.CommandElements[0].ScriptBlock
        if (-not $sb -or -not $sb.EndBlock) { return 'NO' }
        $innerAllowed = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $worst = ''
        foreach ($istmt in $sb.EndBlock.Statements) {
            $icmds = $istmt.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true)
            foreach ($ic in $icmds) {
                $itier = Resolve-AsArbiter -CommandAst $ic -Config $Config -Depth ($Depth + 1)
                if ($itier -eq 'NO') { return 'NO' }
                $worst = Merge-WorstTier $worst $itier
                [void]$innerAllowed.Add($ic.Extent.Text.Trim())
            }
        }
        foreach ($istmt in $sb.EndBlock.Statements) {
            if (-not (Test-SafeAst -Ast $istmt -AllowedCommands $innerAllowed -Config $Config)) { return 'NO' }
        }
        return $worst
    }

    $text = $CommandAst.Extent.Text.Trim()
    if (-not $text) { return 'NO' }
    $dom = Get-CommandDomain -Command $text

    # v6 1b (spec 3.3 STEP 4f, V2-B1/V4-B2): arbitration lockout. A command
    # that is a pipeline sink (element index >= 1) or whose extent carries a
    # stdin redirect marker ('<<', '<<<', '<') may only be arbitrated when
    # the wrapper-peeled head is a closed DATA_STDIN_CONSUMER. This stops
    # arbitration from certifying commands that execute piped-in code.
    $pipeIdxArb = -1
    $ancArb = $CommandAst.Parent
    while ($ancArb) {
        if ($ancArb -is [System.Management.Automation.Language.PipelineBaseAst]) {
            $elemsArb = @($ancArb.Elements)
            $ixArb = 0
            foreach ($eArb in $elemsArb) {
                if ($eArb -eq $CommandAst) { $pipeIdxArb = $ixArb; break }
                $ixArb++
            }
            break
        }
        $ancArb = $ancArb.Parent
    }
    $stdinMarkArb = ($text -match '<<') -or ($text -match '(?<![0-9<&])<(?![<&=])')
    if ($pipeIdxArb -ge 1 -or $stdinMarkArb) {
        $peelArb = Expand-CommandWrapper -Command $text -Ctx (New-ResolveContext) -Config $Config
        $headArb = (Get-SinkHeadInfo -Command "$($peelArb.CommandText)").Head
        $dataArb = $script:DataStdinConsumers -contains $headArb
        if (-not $dataArb) {
            foreach ($pfxArb in $script:DataStdinConsumerPrefixes) {
                if ($headArb.StartsWith($pfxArb)) { $dataArb = $true; break }
            }
        }
        if (-not $dataArb) { return 'NO' }
    }

    # Wrapper / nested extraction FIRST: if this command wraps inner commands
    # (pwsh -Command, ssh, bash -c, docker exec, ...), the inner commands are
    # what matters — the wrapper is explained by its children (mirrors the
    # existing parent-filter semantics). The wrapper's own resolution is NOT
    # sufficient: "pwsh" is read_only precisely because "inner commands are
    # classified separately" — so we must classify them here.
    # NOTE: use the regex-based Find-NestedCommands only — it has the full
    # value-taking-flag table (e.g., ssh -W/-i/-o consume the next token).
    # The AST wrapper helper skips flags but not their values, which would
    # misread "ssh -W internal:80 user@bastion" as having a remote command.
    $nested = @(Find-NestedCommands -Command $text -ParentDomain $dom)
    if ($nested.Count -gt 0) {
        $worst = ''
        foreach ($n in $nested) {
            $nr = Resolve-Command -Command $n.CommandText -Domain $n.Domain -Config $Config
            if ($nr.Decision -eq 'allow') { $worst = Merge-WorstTier $worst $nr.Tier; continue }
            # Function-definition nested text ('function X { cmd }') routes
            # 'powershell' and Resolve-Command cannot allow a definition.
            # Decompose it: every command in the body must resolve allow
            # (plain resolution -- drilldown must still see the bodies), and
            # every body statement must certify via Test-SafeAst.
            $ftier = Resolve-FunctionDefinitionAsArbiter -Text $n.CommandText -Config $Config -Depth $Depth
            if ($ftier -ne 'NO') { $worst = Merge-WorstTier $worst $ftier; continue }
            # Try finer decomposition of the nested text.
            $leaves = @(Split-Commands -Command $n.CommandText -Domain $n.Domain)
            $leafOk = $true
            $leafWorst = ''
            foreach ($leaf in $leaves) {
                $lr = Resolve-Command -Command $leaf.CommandText -Domain $leaf.Domain -Config $Config
                if ($lr.Decision -ne 'allow') { $leafOk = $false; break }
                $leafWorst = Merge-WorstTier $leafWorst $lr.Tier
            }
            if (-not $leafOk) { return 'NO' }
            $worst = Merge-WorstTier $worst $leafWorst
        }
        return $worst
    }

    # Not a wrapper: plain resolution must be allow.
    $r = Resolve-Command -Command $text -Domain $dom -Config $Config
    if ($r.Decision -eq 'allow') { return "$($r.Tier)" }
    return 'NO'
}
