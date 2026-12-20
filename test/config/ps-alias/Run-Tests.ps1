# =============================================================================
# Run-Tests.ps1 - PowerShell alias routing suite (design 2026-12-20:
#   docs/superpowers/specs/2026-12-20/powershell-alias-routing-design.md)
#
# WHAT THIS FILE IS
#   Dedicated suite for the '% { ... }' / '? { ... }' false asks. Isolated
#   fixture config (config.json in this folder), no network, no GUI, seconds.
#
# LAYOUT
#   1. UNIT PRE-FLIGHTS (in-process, real engine modules): the frozen alias
#      table, the '?' PowerShell-only alias + head-token routing, the "no
#      runtime Get-Alias" rule, SubResult.Command text preservation (design
#      3.4), the Resolve-Command alias note, and 5.1 <-> 7 table parity.
#   2. XML CASES via the real TestRunner under BOTH runtimes:
#         powershell.exe 5.1 (production) and pwsh 7 (when installed).
#
# HOW TO RUN
#   pwsh -NoProfile -File test/config/ps-alias/Run-Tests.ps1
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File test/config/ps-alias/Run-Tests.ps1
#   Exit code 0 = all green. Exit code 1 = at least one check failed.
#
# TDD NOTE
#   Committed RED on purpose: before the fix every PsAlias-Allow / -Tight /
#   -Complex / -Ask-Body case fails on "unknown command: % ..." and the '?'
#   routing pre-flights fail. Only the NonInterference / NoNormalize / Parity /
#   Ask-Member categories pass today (they pin UNCHANGED behavior).
#
# NOTE: keep this file pure ASCII - powershell.exe 5.1 misreads UTF-8
# punctuation (em-dash etc.) as smart quotes and fails to parse.
# =============================================================================

param()

$ErrorActionPreference = "Stop"

$fixtureDir = $PSScriptRoot
$repoRoot   = Split-Path (Split-Path (Split-Path $fixtureDir -Parent) -Parent) -Parent
$srcDir     = Join-Path $repoRoot 'src'
$runner     = Join-Path $srcDir 'TestRunner.ps1'
$xml        = Join-Path $fixtureDir 'test-cases.xml'
$cfgJson    = Join-Path $fixtureDir 'config.json'
$dumpScript = Join-Path $fixtureDir 'Dump-AliasTable.ps1'

$ps51Exe = 'powershell.exe'
$pwsh7Exe = $null
$pwshCmd = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($pwshCmd) { $pwsh7Exe = $pwshCmd.Source }

# Mirror TestRunner dot-source order so the unit checks exercise the real engine.
. (Join-Path $srcDir 'ConfigLoader.ps1')
. (Join-Path $srcDir 'Parser.ps1')
. (Join-Path $srcDir 'Resolver.ps1')
. (Join-Path $srcDir 'HookAdapter.ps1')
. (Join-Path $srcDir 'Classifier.ps1')

$config = Load-Config -Path $cfgJson

$script:total = 0
$script:passed = 0
$script:failed = 0
$script:failures = New-Object System.Collections.ArrayList

function Record-Result {
    param([bool]$Ok, [string]$Name, [string]$Detail)
    $script:total++
    if ($Ok) {
        $script:passed++
        Write-Host ("PASS  " + $Name)
    }
    else {
        $script:failed++
        [void]$script:failures.Add([PSCustomObject]@{ Name = $Name; Detail = $Detail })
        Write-Host ("FAIL  " + $Name) -ForegroundColor Red
        Write-Host ("      " + $Detail)
    }
}

function Invoke-ClassifyText {
    param([string]$Command)
    $raw = [PSCustomObject]@{
        tool_name  = 'Bash'
        tool_input = [PSCustomObject]@{ command = $Command }
    }
    return (Invoke-Classify -RawInput $raw -IDE 'ClaudeCode' -Config $config)
}

function Find-SubResult {
    param($Result, [string]$CommandText)
    foreach ($sr in @($Result.SubResults)) {
        if ("$($sr.Command)" -ceq $CommandText) { return $sr }
    }
    return $null
}

# =============================================================================
# PRE-FLIGHT 1: PA-01 Table-Frozen - the four alias heads this design relies on
# =============================================================================
$expectTable = @{ '%' = 'ForEach-Object'; 'foreach' = 'ForEach-Object'; 'where' = 'Where-Object'; '?' = 'Where-Object' }
$bad = @()
foreach ($k in $expectTable.Keys) {
    if (-not $script:PsAliasCanonical.ContainsKey($k)) { $bad += "missing '$k'"; continue }
    if ($script:PsAliasCanonical[$k] -ne $expectTable[$k]) { $bad += "'$k' -> '$($script:PsAliasCanonical[$k])' (want '$($expectTable[$k])')" }
}
Record-Result -Ok ($bad.Count -eq 0) -Name 'PA-01-Table-Frozen' -Detail $(if ($bad.Count) { ($bad -join '; ') } else { "%/foreach -> ForEach-Object, where/? -> Where-Object" })

# =============================================================================
# PRE-FLIGHT 2: PA-02 Table-NoProgramColliders - real program names never enter
# the table (design 3.1). sort/echo are pre-existing entries and are not guarded.
# =============================================================================
$colliders = @('ls','cat','rm','cp','mv','curl','wget','diff','tee','kill','ps','sleep','dir','del','type')
$present = @($colliders | Where-Object { $script:PsAliasCanonical.ContainsKey($_) })
Record-Result -Ok ($present.Count -eq 0) -Name 'PA-02-Table-NoProgramColliders' -Detail $(if ($present.Count) { "table contains real program names: $($present -join ', ')" } else { 'no ls/cat/rm/... colliders in the table' })

# =============================================================================
# PRE-FLIGHT 3: PA-03 PsOnlyAlias-Q - '?' is a PowerShell-only alias (design 3.2)
# =============================================================================
Record-Result -Ok ($script:PowerShellOnlyAliases -contains '?') -Name 'PA-03-PsOnlyAlias-Q' -Detail $("PowerShellOnlyAliases = $($script:PowerShellOnlyAliases -join ',')")

# =============================================================================
# PRE-FLIGHT 4: PA-04 CmdletName-Q - the head-token test accepts '?' and '%',
# rejects near-miss tokens
# =============================================================================
$okQ  = [bool](Test-IsPowerShellCmdletName -Token '?')
$okP  = [bool](Test-IsPowerShellCmdletName -Token '%')
$badQ = @('?x','?1','%%','%x','%.exe',"'%'",'$') | Where-Object { Test-IsPowerShellCmdletName -Token $_ }
Record-Result -Ok ($okQ -and $okP -and @($badQ).Count -eq 0) -Name 'PA-04-CmdletName-Q' -Detail ("'?' -> {0}; '%' -> {1}; near-misses accepted: {2}" -f $okQ, $okP, (@($badQ) -join ','))

# =============================================================================
# PRE-FLIGHT 5: PA-05 Domain-Q-Routes-PowerShell - a '?' head routes 'powershell'
# on its own (no $_ marker needed)
# =============================================================================
$mustRoute = @('? Length -gt 0', '? Name', '? { $_.Length -gt 0 }', '?', "?`tLength -gt 0", '? -Filter *.txt')
$notRouted = @($mustRoute | Where-Object { (Get-CommandDomain -Command $_) -ne 'powershell' })
Record-Result -Ok ($notRouted.Count -eq 0) -Name 'PA-05-Domain-Q-Routes-PowerShell' -Detail $(if ($notRouted.Count) { "still not powershell: $(($notRouted | ForEach-Object { "'$_'" }) -join ', ')" } else { "$($mustRoute.Count) '?' heads route powershell" })

# =============================================================================
# PRE-FLIGHT 6: PA-06 Domain-NearMiss-StaysLinux - the head boundary is exact:
# ?x / ?1 / %% / %x / %.exe are NOT alias heads and keep their routing
# =============================================================================
$nearMiss = @('?x Name', '?1 Name', '%% Name', '%x Name', '%.exe Name')
$wrong = @($nearMiss | Where-Object { (Get-CommandDomain -Command $_) -eq 'powershell' })
Record-Result -Ok ($wrong.Count -eq 0) -Name 'PA-06-Domain-NearMiss-StaysLinux' -Detail $(if ($wrong.Count) { "over-captured as powershell: $($wrong -join ', ')" } else { 'near-miss heads keep their non-powershell routing' })

# =============================================================================
# PRE-FLIGHT 7: PA-07 No-Runtime-Alias-Resolution - design 3.1: the table is
# frozen; no Get-Alias / Get-Command -CommandType Alias in the engine sources
# =============================================================================
$hits = @(Get-ChildItem -Path $srcDir -Filter '*.ps1' -File | Select-String -Pattern 'Get-Alias\b|Get-Command\b[^\r\n]*-CommandType\s+Alias|\bAliasInfo\b')
Record-Result -Ok ($hits.Count -eq 0) -Name 'PA-07-No-Runtime-Alias-Resolution' -Detail $(if ($hits.Count) { (($hits | ForEach-Object { "$($_.Filename):$($_.LineNumber)" }) -join ', ') } else { 'no runtime alias resolution in src/*.ps1' })

# =============================================================================
# PRE-FLIGHT 8: PA-08 SubResult-Command-Kept-Allow - design 3.4: SubResult.Command
# keeps the ORIGINAL alias text while the decision/reason come from the cmdlet
# =============================================================================
$cmd8 = 'Get-ChildItem | % { $_.Name }'
try {
    $r8 = Invoke-ClassifyText -Command $cmd8
    $sub8 = Find-SubResult -Result $r8 -CommandText '% { $_.Name }'
    $detail8 = "decision=$($r8.Decision) reason=$($r8.Reason)"
    if ($null -eq $sub8) {
        Record-Result -Ok $false -Name 'PA-08-SubResult-Command-Kept-Allow' -Detail "no SubResult with Command '% { $_.Name }' (rewritten?). $detail8"
    }
    elseif ($r8.Decision -ne 'allow' -or $sub8.Decision -ne 'allow' -or "$($sub8.Tier)" -ne 'read_only' -or "$($sub8.Reason)" -notlike '*ForEach-Object*' -or "$($sub8.Reason)" -notlike '*%*') {
        Record-Result -Ok $false -Name 'PA-08-SubResult-Command-Kept-Allow' -Detail "sub allow=$($sub8.Decision) tier=$($sub8.Tier) reason=$($sub8.Reason); top=$($r8.Decision) $($r8.Reason)"
    }
    else {
        Record-Result -Ok $true -Name 'PA-08-SubResult-Command-Kept-Allow' -Detail "Command kept as '% { $_.Name }'; $($sub8.Reason)"
    }
}
catch { Record-Result -Ok $false -Name 'PA-08-SubResult-Command-Kept-Allow' -Detail "threw: $($_.Exception.Message)" }

# =============================================================================
# PRE-FLIGHT 9: PA-09 SubResult-Command-Kept-Ask - the % stage itself ALLOWS
# (original text kept) while the decomposed Remove-Item body still blocks
# =============================================================================
$cmd9 = 'Get-ChildItem | % { Remove-Item $_.FullName }'
try {
    $r9 = Invoke-ClassifyText -Command $cmd9
    $sub9 = Find-SubResult -Result $r9 -CommandText '% { Remove-Item $_.FullName }'
    $block9 = @($r9.SubResults | Where-Object { "$($_.Command)" -like 'Remove-Item *' -and $_.Decision -eq 'ask' })
    $ok9 = ($r9.Decision -eq 'ask') -and ($null -ne $sub9) -and ($sub9.Decision -eq 'allow') -and ("$($sub9.Tier)" -eq 'read_only') -and ($block9.Count -gt 0) -and ("$($r9.Reason)" -notlike '*unknown command*')
    Record-Result -Ok $ok9 -Name 'PA-09-SubResult-Command-Kept-Ask' -Detail "top=$($r9.Decision) $($r9.Reason); % sub=$(if ($sub9) { "$($sub9.Decision)/$($sub9.Tier)" } else { '<missing>' }); blockers=$($block9.Count)"
}
catch { Record-Result -Ok $false -Name 'PA-09-SubResult-Command-Kept-Ask' -Detail "threw: $($_.Exception.Message)" }

# =============================================================================
# PRE-FLIGHT 10: PA-10 Resolve-Command-AliasNote - the unit under test itself
# =============================================================================
$c10 = 'ForEach-Object { $_.Name }'
$a10 = Resolve-Command -Command '% { $_.Name }' -Domain 'powershell' -Config $config
$w10 = Resolve-Command -Command '? Length -gt 0' -Domain 'powershell' -Config $config
$k10 = Resolve-Command -Command $c10 -Domain 'powershell' -Config $config
$ok10 = ($a10.Decision -eq 'allow') -and ("$($a10.Command)" -ceq '% { $_.Name }') -and ("$($a10.Reason)" -like '*ForEach-Object (alias %)*') -and ("$($a10.Tier)" -eq 'read_only') -and
       ($w10.Decision -eq 'allow') -and ("$($w10.Command)" -ceq '? Length -gt 0') -and ("$($w10.Reason)" -like '*Where-Object (alias ?)*') -and
       ($k10.Decision -eq 'allow') -and ("$($k10.Reason)" -ceq 'ForEach-Object (read-only verb: ForEach-)')
Record-Result -Ok $ok10 -Name 'PA-10-Resolve-Command-AliasNote' -Detail "% -> $($a10.Decision) [$($a10.Command)] $($a10.Reason); ? -> $($w10.Decision) [$($w10.Command)] $($w10.Reason); canonical -> $($k10.Reason)"

# =============================================================================
# PRE-FLIGHT 11: PA-11 Table-Parity-BothRuntimes - design 3.1: the table (and the
# head-token regex) is byte-identical under powershell.exe 5.1 and pwsh 7
# =============================================================================
if (-not $pwsh7Exe) {
    Record-Result -Ok $false -Name 'PA-11-Table-Parity-BothRuntimes' -Detail 'pwsh not found - the ps-alias suite requires PowerShell 7+ for the parity check and the pwsh7 XML run'
}
else {
    try {
        $d51 = (& $ps51Exe -NoProfile -ExecutionPolicy Bypass -File $dumpScript 2>&1 | Out-String).Trim()
        $d7  = (& $pwsh7Exe -NoProfile -ExecutionPolicy Bypass -File $dumpScript 2>&1 | Out-String).Trim()
        $l51 = @($d51 -split "`r?`n"); $l7 = @($d7 -split "`r?`n")
        $diff = @(Compare-Object $l51 $l7)
        Record-Result -Ok ($diff.Count -eq 0 -and $l51.Count -gt 0) -Name 'PA-11-Table-Parity-BothRuntimes' -Detail $(if ($diff.Count) { (($diff | ForEach-Object { "$($_.SideIndicator) $($_.InputObject)" }) -join '; ') } else { "$($l51.Count) identical lines (table + PS-only aliases + head-token regex)" })
    }
    catch { Record-Result -Ok $false -Name 'PA-11-Table-Parity-BothRuntimes' -Detail "threw: $($_.Exception.Message)" }
}

# =============================================================================
# XML CASES via the real TestRunner - BOTH runtimes (design 5)
# =============================================================================
function Invoke-TestRunnerProcess {
    param([string]$Exe)
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $runner, '-XmlPath', $xml, '-ConfigPath', $cfgJson)
    $out = & $Exe @a 2>&1 | Out-String
    $code = $LASTEXITCODE
    $o = [PSCustomObject]@{ Exe = $Exe; ExitCode = $code; Output = $out; Total = 0; Passed = 0; Failed = 0; Parsed = $false }
    $mt = [regex]::Match($out, '(?m)^Total:\s+(\d+)')
    $mp = [regex]::Match($out, '(?m)^Passed:\s+(\d+)')
    $mf = [regex]::Match($out, '(?m)^Failed:\s+(\d+)')
    if ($mt.Success -and $mp.Success -and $mf.Success) {
        $o.Total = [int]$mt.Groups[1].Value
        $o.Passed = [int]$mp.Groups[1].Value
        $o.Failed = [int]$mf.Groups[1].Value
        $o.Parsed = $true
    }
    return $o
}

function Get-FailedNames {
    param([string]$Output)
    $names = @()
    $idx = $Output.IndexOf('Failed Tests:')
    if ($idx -lt 0) { return $names }
    $tail = $Output.Substring($idx)
    foreach ($line in ($tail -split "`n")) {
        $m = [regex]::Match($line, '^\s*\[\s*\d+\]\s+(.+?)\s*$')
        if ($m.Success) { $names += $m.Groups[1].Value.Trim() }
    }
    return $names
}

$runtimes = @(@{ Name = 'XML-ps51'; Exe = $ps51Exe })
if ($pwsh7Exe) { $runtimes += @{ Name = 'XML-pwsh7'; Exe = $pwsh7Exe } }
foreach ($rt in $runtimes) {
    Write-Host ""
    Write-Host "--- $($rt.Name) (TestRunner, $($rt.Exe)) ---" -ForegroundColor Cyan
    try {
        $o = Invoke-TestRunnerProcess -Exe $rt.Exe
        if (-not $o.Parsed) {
            Record-Result -Ok $false -Name $rt.Name -Detail "could not parse TestRunner summary (exit=$($o.ExitCode)). Output tail: $($o.Output.Substring([Math]::Max(0, $o.Output.Length - 600)))"
        }
        elseif ($o.Failed -gt 0) {
            $names = Get-FailedNames -Output $o.Output
            $show = @($names | Select-Object -First 12)
            $more = if ($names.Count -gt 12) { " (+$($names.Count - 12) more)" } else { '' }
            Record-Result -Ok $false -Name $rt.Name -Detail "$($o.Failed)/$($o.Total) XML cases failed: $($show -join ' | ')$more"
        }
        else {
            Record-Result -Ok $true -Name $rt.Name -Detail "$($o.Passed)/$($o.Total) XML cases passed"
        }
    }
    catch { Record-Result -Ok $false -Name $rt.Name -Detail "threw: $($_.Exception.Message)" }
}

# =============================================================================
# Summary (ONE line - Run-AllTests.ps1 parses the first Total: match)
# =============================================================================
Write-Host ""
Write-Host "Total: $($script:total)  Passed: $($script:passed)  Failed: $($script:failed)"
if ($script:failed -gt 0) {
    Write-Host "Failed checks:"
    $script:failures | ForEach-Object { Write-Host "  - $($_.Name): $($_.Detail)" }
    exit 1
}
exit 0
