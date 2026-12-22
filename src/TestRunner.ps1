param(
    [string]$XmlPath = "$PSScriptRoot\..\test\config\live\test-cases.xml",
    [string]$Filter = "",
    [string]$Strictness = "",
    [string]$Cwd = "",
    [string]$EditablePaths = "",
    [string]$ConfigPath = ""
)

$ErrorActionPreference = "Stop"

# Dot-source dependencies
. "$PSScriptRoot\ConfigLoader.ps1"
. "$PSScriptRoot\Parser.ps1"
. "$PSScriptRoot\Resolver.ps1"
. "$PSScriptRoot\HookAdapter.ps1"

# Classifier.ps1 doesn't exist yet -- gracefully handle if missing
$ClassifierLoaded = $false
if (Test-Path "$PSScriptRoot\Classifier.ps1") {
    . "$PSScriptRoot\Classifier.ps1"
    $ClassifierLoaded = $true
}

# Load config, optionally override strictness for testing
$configFile = if ($ConfigPath) { $ConfigPath } else { "$PSScriptRoot\..\config.json" }
if (-not $ConfigPath) {
    Write-Host "WARNING: -ConfigPath was not provided; falling back to repo-root config.json: $configFile"
}
$config = Load-Config -Path $configFile

# Test-only seams. They are script-scope values, never environment variables,
# and are cleared before every case so one case cannot steer the next one.
function Reset-TestSeams {
    $script:HostOsOverride = $null
    $script:OuterShellOverride = $null
    $script:BashAstOverride = $null
}
Reset-TestSeams

function Get-TestAttribute {
    param($TestCase, [string]$Name)
    if ($TestCase -is [System.Xml.XmlElement]) {
        return $TestCase.GetAttribute($Name).Trim()
    }
    return ''
}

function Set-TestBashAstClassifier {
    param($Config, [string]$Classifier)
    if (-not $Classifier) { return }
    if ($Config.PSObject.Properties['_compiled'] -and $Config._compiled.PSObject.Properties['bashAst']) {
        $Config._compiled.bashAst | Add-Member -MemberType NoteProperty -Name 'classifier' -Value $Classifier -Force
    }
    if ($Config.PSObject.Properties['bash_ast']) {
        $Config.bash_ast | Add-Member -MemberType NoteProperty -Name 'classifier' -Value $Classifier -Force
    }
}
if ($Strictness) {
    $config.global_modifying_strictness = $Strictness
}
# Optional CWD override (re-normalize like ConfigLoader does)
if ($Cwd) {
    $sep = [System.IO.Path]::DirectorySeparatorChar
    $cwdResolved = ($Cwd -replace '[/\\]', $sep)
    if (-not $cwdResolved.EndsWith($sep)) { $cwdResolved += $sep }
    $config._cwd = $cwdResolved
    $config._cwdNorm = $cwdResolved.ToLowerInvariant()
}
# Optional editable_paths override (comma-separated regex patterns)
if ($EditablePaths) {
    $epPatterns = @($EditablePaths -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($epPatterns.Count -gt 0) {
        $config._editablePathRegex = '^(' + ($epPatterns -join '|') + ')'
        $config._editablePathsEnabled = $true
    }
}

# Parse XML
[xml]$xml = Get-Content $XmlPath -Encoding UTF8
$testCases = @($xml.commands.'category-group'.'test-case')

if ($Filter) {
    $testCases = @($testCases | Where-Object { $_.category -like "*$Filter*" })
}

# Optional per-case runtime pin (Slice 0.5): runtime="pwsh7" or runtime="ps51".
# Cases pinned to the OTHER runtime are skipped entirely and excluded from Total.
$currentRuntime = if ($PSVersionTable.PSVersion.Major -ge 7) { 'pwsh7' } else { 'ps51' }
$runtimeFiltered = @()
foreach ($tc0 in $testCases) {
    $pin = ''
    if ($tc0 -is [System.Xml.XmlElement]) { $pin = $tc0.GetAttribute('runtime').Trim() }
    if ($pin -and ($pin -ne $currentRuntime)) { continue }
    $runtimeFiltered += $tc0
}
$testCases = @($runtimeFiltered)

$total = $testCases.Count
$passed = 0
$failed = 0
$failures = @()
$startTime = Get-Date

for ($i = 0; $i -lt $total; $i++) {
    $tc = $testCases[$i]
    $num = $i + 1
    $pct = [math]::Floor($num / $total * 100)
    $name = "$($tc.category) - $($tc.description)"

    # Resolve command text from XML (handles CDATA)
    $copilotCmd = $tc.'copilot-command'
    if ($null -eq $copilotCmd) {
        $command = ""
    }
    elseif ($copilotCmd -is [System.Xml.XmlElement]) {
        $command = $copilotCmd.InnerText
    }
    elseif ($copilotCmd -is [string]) {
        $command = $copilotCmd
    }
    else {
        $command = $copilotCmd.'#cdata-section'
        if ($null -eq $command) { $command = $copilotCmd.ToString() }
    }
    $command = $command.Trim()

    # Optional per-case tool name (default: run_in_terminal for backward compat)
    $toolName = "run_in_terminal"
    $toolNameNode = $tc.SelectSingleNode('tool-name')
    if ($toolNameNode -and $toolNameNode.InnerText.Trim()) {
        $toolName = $toolNameNode.InnerText.Trim()
    }

    # Optional per-case raw tool_input JSON (e.g. {"file_path":"C:\\x"} for Write)
    $toolInputJson = $null
    $toolInputNode = $tc.SelectSingleNode('tool-input-json')
    if ($toolInputNode -and $toolInputNode.InnerText.Trim()) {
        $toolInputJson = $toolInputNode.InnerText.Trim()
    }

    # Draw progress line — truncate to console width to avoid line wrapping
    $consoleWidth = [Math]::Max(80, $Host.UI.RawUI.BufferSize.Width - 1)
    $progressMsg = "[$num/$total $pct% - $name]"
    if ($progressMsg.Length -gt $consoleWidth) {
        $progressMsg = $progressMsg.Substring(0, $consoleWidth - 3) + "..."
    }
    Write-Host -NoNewline "`r$progressMsg"

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Reset-TestSeams

    $hostOs = Get-TestAttribute $tc 'host-os'
    if (-not $hostOs) { $hostOs = 'windows' }
    $caseIde = Get-TestAttribute $tc 'ide'
    if (-not $caseIde) { $caseIde = 'ClaudeCode' }
    $outerShell = Get-TestAttribute $tc 'outer-shell'
    if (-not $outerShell) { $outerShell = 'auto' }
    $bashClassifier = Get-TestAttribute $tc 'bash-classifier'
    $originalClassifier = $null
    if ($config.PSObject.Properties['bash_ast']) { $originalClassifier = "$($config.bash_ast.classifier)" }
    if ($config._compiled.PSObject.Properties['bashAst']) { $originalClassifier = "$($config._compiled.bashAst.classifier)" }

    try {
        if ($hostOs -notin @('windows', 'linux', 'macos')) {
            $result = [PSCustomObject]@{
                Decision = 'error'
                Reason   = "invalid host-os: $hostOs"
            }
        }
        elseif ($outerShell -notin @('auto', 'powershell', 'bash')) {
            $result = [PSCustomObject]@{
                Decision = 'error'
                Reason   = "invalid outer-shell: $outerShell"
            }
        }
        else {
            $script:HostOsOverride = $hostOs
            if ($outerShell -ne 'auto') { $script:OuterShellOverride = $outerShell }
            Set-TestBashAstClassifier $config $bashClassifier

            # Build a mock $rawInput PSCustomObject. Keep auto-IDE payloads free
            # of timestamp/permission_mode so majority-vote detection is exercised.
            if ($null -ne $toolInputJson) {
                $toolInput = ($toolInputJson | ConvertFrom-Json)
            }
            else {
                $toolInput = [PSCustomObject]@{ command = $command }
            }
            $rawInput = [PSCustomObject]@{
                tool_name  = $toolName
                tool_input = $toolInput
            }
            $effectiveIde = $caseIde
            $decisive = $true
            if ($caseIde -eq 'auto') {
                $detection = Get-IdeDetection -InputObject $rawInput
                $effectiveIde = "$($detection.IDE)"
                $decisive = [bool]$detection.Decisive
            }
            $shellInfo = Resolve-OuterShell -HostOs $hostOs -IDE $effectiveIde -Decisive $decisive -ToolName $toolName -Config $config
            if ($ClassifierLoaded) {
                $result = Invoke-Classify -RawInput $rawInput -IDE $effectiveIde -Config $config -OuterShell $shellInfo.Shell -ShellSource $shellInfo.Source
            }
            else {
                # Auto-fail: Classifier.ps1 not loaded (TDD red phase)
                $result = [PSCustomObject]@{
                    Decision = "fail"
                    Reason   = "Classifier.ps1 not loaded -- all tests expected to fail in TDD red phase"
                }
            }
        }
    }
    catch {
        $result = [PSCustomObject]@{
            Decision = "error"
            Reason   = $_.Exception.Message
        }
    }
    finally {
        if ($originalClassifier) { Set-TestBashAstClassifier $config $originalClassifier }
        Reset-TestSeams
    }

    $sw.Stop()
    $elapsed = $sw.ElapsedMilliseconds

    # Optional reason-contains assertion (pins reason TEXT, not just decision).
    # Absent on all pre-existing cases -> behavior unchanged (decision-only).
    $reasonContains = ""
    if ($tc -is [System.Xml.XmlElement]) {
        $reasonContains = $tc.GetAttribute('reason-contains').Trim()
    }

    # Optional subresult-tier assertion (pins a SubResult's Tier, not just the
    # top-level decision). Needed when two behaviors share the same Decision +
    # Reason but differ in per-sub-command tier (e.g. a trusted-script run that
    # must carry tier=trusted_program so the LLM merge can suppress a flag).
    # Absent on all pre-existing cases -> behavior unchanged (decision-only).
    $subresultTier = ""
    if ($tc -is [System.Xml.XmlElement]) {
        $subresultTier = $tc.GetAttribute('subresult-tier').Trim()
    }

    # Optional subresult-reason-contains assertion (pins a SubResult's Reason
    # text, not the top-level aggregated reason). Needed when the per-sub-command
    # wording matters but the top-level reason is a generic aggregate (e.g. an
    # all-allow command reports "read-only" at the top level while the trusted
    # sub-result carries "trusted program (regex): <pattern>"). Mirrors
    # subresult-tier: passes if ANY SubResult's Reason contains the substring.
    # Absent on all pre-existing cases -> behavior unchanged (decision-only).
    $subresultReasonContains = ""
    if ($tc -is [System.Xml.XmlElement]) {
        $subresultReasonContains = $tc.GetAttribute('subresult-reason-contains').Trim()
    }

    # Optional reason-not-contains assertion (Slice 0.5): fails when the
    # top-level Reason CONTAINS the substring (e.g. must not mention
    # "arbitration"). Absent on all pre-existing cases -> unchanged.
    $reasonNotContains = ""
    if ($tc -is [System.Xml.XmlElement]) {
        $reasonNotContains = $tc.GetAttribute('reason-not-contains').Trim()
    }

    # Optional subresult-count assertion (Slice 0.5): exact number of
    # SubResults, EXCLUDING redirection-target entries.
    $subresultCountAttr = ""
    if ($tc -is [System.Xml.XmlElement]) {
        $subresultCountAttr = $tc.GetAttribute('subresult-count').Trim()
    }

    # Optional subresult-no-tier assertion (Slice 0.5): ";"-separated list of
    # FORBIDDEN tier values; "(empty)" means tier ""/unlabeled. Fails when any
    # SubResult carries a forbidden tier.
    $subresultNoTierAttr = ""
    if ($tc -is [System.Xml.XmlElement]) {
        $subresultNoTierAttr = $tc.GetAttribute('subresult-no-tier').Trim()
    }

    # Optional subresult-matched-pattern assertion (Slice 0.5): passes when ANY
    # SubResult's MatchedPattern contains the substring.
    $subresultMatchedPatternAttr = ""
    if ($tc -is [System.Xml.XmlElement]) {
        $subresultMatchedPatternAttr = $tc.GetAttribute('subresult-matched-pattern').Trim()
    }

    $decisionOk = ($result.Decision -eq $tc.expected)
    $reasonOk   = (-not $reasonContains) -or ("$($result.Reason)" -like "*$reasonContains*")
    $tierOk     = (-not $subresultTier) -or (@($result.SubResults | Where-Object { "$($_.Tier)" -eq $subresultTier }).Count -gt 0)
    $subReasonOk = (-not $subresultReasonContains) -or (@($result.SubResults | Where-Object { "$($_.Reason)" -like "*$subresultReasonContains*" }).Count -gt 0)
    $reasonNotOk = (-not $reasonNotContains) -or ("$($result.Reason)" -notlike "*$reasonNotContains*")

    $subCountOk = $true
    $actualSubCount = -1
    if ($subresultCountAttr) {
        $actualSubCount = @($result.SubResults | Where-Object { "$($_.MatchedPattern)" -ne 'redirection-target' }).Count
        $subCountOk = ($actualSubCount -eq [int]$subresultCountAttr)
    }

    $noTierOk = $true
    if ($subresultNoTierAttr) {
        $forbidden = @($subresultNoTierAttr -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        foreach ($sr in @($result.SubResults)) {
            $t = "$($sr.Tier)"
            foreach ($fb in $forbidden) {
                $isMatch = if ($fb -eq '(empty)') { [string]::IsNullOrEmpty($t) } else { $t -eq $fb }
                if ($isMatch) { $noTierOk = $false; break }
            }
            if (-not $noTierOk) { break }
        }
    }

    $matchedPatternOk = (-not $subresultMatchedPatternAttr) -or (@($result.SubResults | Where-Object { "$($_.MatchedPattern)" -like "*$subresultMatchedPatternAttr*" }).Count -gt 0)

    # Bash AST harness assertions. Missing metadata is a failed assertion, not
    # an implicit pass: the meta suite uses this to prove the checks are real.
    $subresultOrigin = Get-TestAttribute $tc 'subresult-origin'
    $subresultDisplayContains = Get-TestAttribute $tc 'subresult-display-contains'
    $astDecision = Get-TestAttribute $tc 'ast-decision'
    $legacyDecision = Get-TestAttribute $tc 'legacy-decision'
    $shellSource = Get-TestAttribute $tc 'shell-source'
    $originOk = (-not $subresultOrigin) -or (@($result.SubResults | Where-Object { "$($_.Origin)" -eq $subresultOrigin }).Count -gt 0)
    $displayOk = (-not $subresultDisplayContains) -or (@($result.SubResults | Where-Object { "$($_.DisplayText)" -like "*$subresultDisplayContains*" }).Count -gt 0)
    $bashLog = $result.PSObject.Properties['BashAstLog']
    $astDecisionOk = (-not $astDecision) -or ($bashLog -and "$($bashLog.Value.ast_decision)" -eq $astDecision)
    $legacyDecisionOk = (-not $legacyDecision) -or ($bashLog -and "$($bashLog.Value.legacy_decision)" -eq $legacyDecision)
    $shellSourceOk = (-not $shellSource) -or ("$($result.ShellSource)" -eq $shellSource)

    if ($decisionOk -and $reasonOk -and $tierOk -and $subReasonOk -and $reasonNotOk -and $subCountOk -and $noTierOk -and $matchedPatternOk -and $originOk -and $displayOk -and $astDecisionOk -and $legacyDecisionOk -and $shellSourceOk) {
        $passed++
    }
    else {
        $failed++
        $fail = [PSCustomObject]@{
            Number   = $num
            Name     = $name
            Command  = $command
            Expected = $tc.expected
            Got      = $result.Decision
            Reason   = $result.Reason
            Time     = $elapsed
        }
        $failures += $fail

        # Print failure below progress line
        Write-Host ""
        Write-Host "FAIL [$num/$total $pct% - $name]  Time: ${elapsed}ms" -ForegroundColor Red
        Write-Host "  Command: $($fail.Command.Substring(0, [Math]::Min(200, $fail.Command.Length)))"
        if ($reasonContains) {
            Write-Host "  Reason must contain: '$reasonContains'"
        }
        if ($subresultTier) {
            $tiers = (@($result.SubResults | ForEach-Object { "$($_.Command)=$($_.Tier)" }) -join ', ')
            Write-Host "  SubResult tier must include: '$subresultTier'  (actual: $tiers)"
        }
        if ($subresultReasonContains) {
            $reasons = (@($result.SubResults | ForEach-Object { "$($_.Command)=$($_.Reason)" }) -join ', ')
            Write-Host "  SubResult reason must contain: '$subresultReasonContains'  (actual: $reasons)"
        }
        if ($reasonNotContains) {
            Write-Host "  Reason must NOT contain: '$reasonNotContains'"
        }
        if ($subresultCountAttr) {
            Write-Host "  SubResult count (excl. redirection-target) must be: $subresultCountAttr  (actual: $actualSubCount)"
        }
        if ($subresultNoTierAttr) {
            $tiers = (@($result.SubResults | ForEach-Object { "$($_.Command)=$($_.Tier)" }) -join ', ')
            Write-Host "  No SubResult tier may be in: '$subresultNoTierAttr'  (actual: $tiers)"
        }
        if ($subresultMatchedPatternAttr) {
            $pats = (@($result.SubResults | ForEach-Object { "$($_.Command)=$($_.MatchedPattern)" }) -join ', ')
            Write-Host "  SubResult MatchedPattern must contain: '$subresultMatchedPatternAttr'  (actual: $pats)"
        }
        if ($subresultOrigin) { Write-Host "  SubResult origin must include: '$subresultOrigin'" }
        if ($subresultDisplayContains) { Write-Host "  SubResult DisplayText must contain: '$subresultDisplayContains'" }
        if ($astDecision) { Write-Host "  ast-decision must be: '$astDecision'" }
        if ($legacyDecision) { Write-Host "  legacy-decision must be: '$legacyDecision'" }
        if ($shellSource) { Write-Host "  shell-source must be: '$shellSource' (actual: $($result.ShellSource))" }
        Write-Host "  Expected: $($fail.Expected)  Got: $($fail.Got)"
        Write-Host "  Classifier said: $($fail.Reason)"
        Write-Host ""
    }

    # Hard timeout check per test
    if ($elapsed -gt 1000) {
        Write-Host "  WARNING: Classification exceeded 1000ms hard cap (${elapsed}ms)" -ForegroundColor Yellow
    }
}

# Summary
$totalTime = (Get-Date) - $startTime
$pctPassed = if ($total -gt 0) { [math]::Round($passed / $total * 100, 1) } else { 0 }

Write-Host ""
Write-Host "========================================"
Write-Host "Test Run Complete"
Write-Host "========================================"
Write-Host "Total:    $total"
Write-Host "Passed:   $passed ($pctPassed%)"
Write-Host "Failed:   $failed"
Write-Host "Duration: $([math]::Round($totalTime.TotalSeconds, 1))s"
Write-Host "Config:   $configFile"
Write-Host ""

if ($failures.Count -gt 0) {
    Write-Host "Failed Tests:" -ForegroundColor Red
    foreach ($f in $failures) {
        Write-Host ("  [{0,4}] {1}" -f $f.Number, $f.Name) -ForegroundColor Red
    }
    Write-Host ""
}

Write-Host "========================================"

if ($failed -gt 0) {
    exit 1
}
else {
    exit 0
}
