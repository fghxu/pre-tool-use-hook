# Run-AllTests.ps1 - one-shot runner for every test suite under test/config/live/
#                    plus the zero-quota llm-review fixture suites.
#
# Discovers test/config/live/*.xml automatically and runs each with its required
# invocation (some suites need -Strictness/-Cwd/-ConfigPath or the full-pipe runner).
# Then runs the llm-review suites (small/large/phase-I/http-mock - mocked verdicts,
# no network). The LIVE LLM suite (real gateway, ~2k tokens) is NOT run here.
#
# Documented pre-existing failures are encoded per suite (KnownFails) so the
# overall verdict is meaningful: a suite is OK when its failures match the
# baseline, REGRESSION when it has more, IMPROVED when it has fewer (update
# the baseline then). Baselines are tracked in PROGRESS.md.
#
# NOTE: keep this file pure ASCII - powershell.exe 5.1 misreads UTF-8
# punctuation (em-dash etc.) as smart quotes and fails to parse.
#
# Usage:
#   powershell.exe -ExecutionPolicy Bypass -File src/Run-AllTests.ps1
#   powershell.exe -ExecutionPolicy Bypass -File src/Run-AllTests.ps1 -Filter strictness
#   powershell.exe -ExecutionPolicy Bypass -File src/Run-AllTests.ps1 -ShowOutput
#
# Exit code: 1 if any suite regresses or errors, 0 otherwise.

param(
    [string]$Filter = "",   # only run suite files whose name contains this
    [switch]$ShowOutput     # stream each suite's full output, not just the result line
)

$ErrorActionPreference = "Stop"

$repoRoot = Split-Path $PSScriptRoot -Parent
$testDir  = Join-Path $repoRoot 'test\config\live'

# Per-suite invocation + documented failure baseline (see PROGRESS.md).
# Any *.xml NOT listed here runs with default TestRunner args and KnownFails 0,
# so new suites are picked up automatically.
# Suites run against the TEST COPY $testDir\config.json (refresh with
# test/config/live/Sync-Fixtures.ps1 after editing the repo-root config.json),
# NOT the repo-root config.json directly.
$suiteConfig = @{
    'test-cases.xml' = @{
        Args       = @('-ConfigPath', (Join-Path $testDir 'config.json'))
        KnownFails = 0
    }
    'test-cases.strictness-gated.normal.xml' = @{
        Args       = @('-ConfigPath', (Join-Path $testDir 'config.json'))
        KnownFails = 0
    }
    'test-cases.redirect-strict.xml' = @{
        Args       = @('-ConfigPath', (Join-Path $testDir 'config.strict.json'))
        KnownFails = 0
    }
    'test-cases.trustedpattern.xml' = @{
        Args       = @('-ConfigPath', (Join-Path $testDir 'config.json'), '-Cwd', 'C:\git\repo')   # CWD-dependent cases (see xml header)
        KnownFails = 0
    }
    'test-cases.strictness-gated.strict.xml' = @{
        Args       = @('-ConfigPath', (Join-Path $testDir 'config.json'), '-Strictness', 'strict')
        KnownFails = 0
    }
    'test-cases.trustedpattern-strict.xml' = @{
        Args       = @('-ConfigPath', (Join-Path $testDir 'config.json'), '-Cwd', 'C:\git\repo', '-Strictness', 'strict')
        KnownFails = 0
    }
    'test-fullpipe.xml' = @{
        Runner     = 'FullPipe'                 # pwsh + spawns Hook.ps1 per case
        Args       = @('-ConfigPath', (Join-Path $testDir 'config.json'))
        KnownFails = 0
    }
    'test-cases-regression.xml' = @{
        Args       = @('-ConfigPath', (Join-Path $testDir 'config.json'))
        KnownFails = 0
    }
    'test-cases.git-param.xml' = @{
        Args       = @('-ConfigPath', (Join-Path $testDir 'config.json'))
        KnownFails = 0
    }
    'test-cases.git-param-strict.xml' = @{
        Args       = @('-ConfigPath', (Join-Path $testDir 'config.json'), '-Strictness', 'strict')
        KnownFails = 0
    }
}

$xmlFiles = @(Get-ChildItem -Path $testDir -Filter '*.xml' -File | Sort-Object Name)
if ($Filter) {
    $xmlFiles = @($xmlFiles | Where-Object { $_.Name -like "*$Filter*" })
}

# Extra zero-quota suites with their own runners (no TestRunner XML form).
# The llm-review fixture suites inject verdicts via the mock env var / a local
# mock server - no network, no quota. Two llm-review suites are deliberately
# NOT here: the 80-check large matrix (user call 2026-08-03 - kept as an
# opt-in -XmlPath run) and the LIVE suite (real gateway, ~2k tokens, user-run
# only).
$extraSuites = @(
    @{ Name = 'llm-review.small';    File = (Join-Path $repoRoot 'test\config\llm-review\Run-Tests.ps1'); Args = @() },
    @{ Name = 'llm-review.phase-I';  File = (Join-Path $repoRoot 'test\config\llm-review\Run-Tests.ps1'); Args = @('-XmlPath', (Join-Path $repoRoot 'test\config\llm-review\test-cases.xml')) },
    @{ Name = 'llm-review.check-blindspot'; File = (Join-Path $repoRoot 'test\config\llm-review\Run-Tests.ps1'); Args = @('-XmlPath', (Join-Path $repoRoot 'test\config\llm-review\test-cases.check-blindspot.xml')) },
    @{ Name = 'llm-review.http-mock'; File = (Join-Path $repoRoot 'test\config\llm-review\http\Run-LlmCallTests.ps1'); Args = @() },
    @{ Name = 'dsh-hook.unit';       File = (Join-Path $repoRoot 'test\config\live\test-cases.dsh.ps1'); Args = @() },
    @{ Name = 'ide-detect.unit';     File = (Join-Path $repoRoot 'test\config\live\test-cases.ide-detect.ps1'); Args = @() },
    # Quad-contract harness migration (2026-11-14): committed RED on purpose -
    # 39 checks, 24 fail until slices F1-F4 land. See
    # docs/Updates/Update-2026-11-14-copilot-harness-migration.md (section 7).
    @{ Name = 'harness-contracts';   File = (Join-Path $repoRoot 'test\config\harness-contracts\Run-Tests.ps1'); Args = @() },
    @{ Name = 'dsh-plugin.node';     File = (Join-Path $repoRoot 'dsh-plugin\test\Run-NodeTests.ps1'); Args = @() },
    @{ Name = 'tool-gate';           File = (Join-Path $repoRoot 'test\config\tool-gate\Run-Tests.ps1'); Args = @() },
    @{ Name = 'tool-gate.strictness'; File = (Join-Path $repoRoot 'test\config\test-strictness-gate\tool-gate\Run-Tests.ps1'); Args = @() },
    # R1/R2/R3 (2026-09-18): regex allowlists + editable_paths deletion authority.
    # trusted-programs-regex (R1) and safe-expr-regex (R3) are self-contained runners.
    # editable-delete (R2) is the Step 0g-delete XML fixture (wrapper runs TestRunner
    # under powershell.exe with Cwd=d:\work); editable-delete.llm is the R2 LLM
    # sub-suite run by the llm-review fixture runner (mock verdicts, no network).
    @{ Name = 'trusted-programs-regex'; File = (Join-Path $repoRoot 'test\config\trusted-programs-regex\Run-Tests.ps1'); Args = @() },
    @{ Name = 'safe-expr-regex';        File = (Join-Path $repoRoot 'test\config\safe-expr-regex\Run-Tests.ps1'); Args = @() },
    @{ Name = 'editable-delete';        File = (Join-Path $repoRoot 'test\config\editable-delete\Run-Tests.ps1'); Args = @() },
    @{ Name = 'editable-delete.llm';    File = (Join-Path $repoRoot 'test\config\llm-review\Run-Tests.ps1'); Args = @('-XmlPath', (Join-Path $repoRoot 'test\config\editable-delete\test-cases.llm.xml')) },
    # script_drilldown (2026-09-20): untrusted `pwsh -File <script>.ps1` is opened,
    # split into statements, and classified as if typed on the command line.
    # Self-contained runner (preflights + TestRunner under powershell.exe with
    # Cwd=fixture dir); script-drilldown.llm is the llm_scope sub-suite run by the
    # llm-review fixture runner (mock verdicts, no network).
    @{ Name = 'script-drilldown';       File = (Join-Path $repoRoot 'test\config\script-drilldown\Run-Tests.ps1'); Args = @() },
    @{ Name = 'script-drilldown.llm';   File = (Join-Path $repoRoot 'test\config\llm-review\Run-Tests.ps1'); Args = @('-XmlPath', (Join-Path $repoRoot 'test\config\script-drilldown\test-cases.llm.xml'), '-ConfigPath', (Join-Path $repoRoot 'test\config\script-drilldown\config.llm.json'), '-Cwd', (Join-Path $repoRoot 'test\config\script-drilldown')) },
    # llm_third_opinion (2026-09-30): the LLM2 pair path - identical prompt to a
    # second endpoint in parallel, disagreement forces ask. PF-1..PF-8 config
    # preflights fire automatically (the runner detects the sibling
    # config.pair.json); mock2 env var drives LLM2's verdict, no network.
    @{ Name = 'llm-third-opinion.llm';  File = (Join-Path $repoRoot 'test\config\llm-review\Run-Tests.ps1'); Args = @('-XmlPath', (Join-Path $repoRoot 'test\config\llm-third-opinion\test-cases.llm.xml'), '-ConfigPath', (Join-Path $repoRoot 'test\config\llm-third-opinion\config.pair.json'), '-Cwd', (Join-Path $repoRoot 'test\config\llm-third-opinion')) },
    # normal_override_llm (2026-10-16): the 4th strictness value. ov-preflights =
    # config/validator/guard preflights; llm-review.override = the 32-case decision
    # suite (mock verdicts, no network); llm-override-tools = the T33 tool-gate
    # suites proving strictness_gated_tool_name is UNAFFECTED by the new global.
    @{ Name = 'ov-preflights';          File = (Join-Path $repoRoot 'test\config\llm-review\Run-Ov-Preflights.ps1'); Args = @() },
    @{ Name = 'llm-review.override';    File = (Join-Path $repoRoot 'test\config\llm-review\Run-Tests.ps1'); Args = @('-XmlPath', (Join-Path $repoRoot 'test\config\llm-review\test-cases.override.xml'), '-ConfigPath', (Join-Path $repoRoot 'test\config\llm-review\config.ov.json')) },
    @{ Name = 'llm-override-tools';     File = (Join-Path $repoRoot 'test\config\llm-override-tools\Run-Tests.ps1'); Args = @() },
    # workspace_roots (2026-10-21): VS Code multi-root workspace folders are
    # treated exactly like the CWD by the path policy (opt-in, Copilot only).
    # Self-contained runner (fixture configs + a fake workspaceStorage tree).
    @{ Name = 'workspace-roots';        File = (Join-Path $repoRoot 'test\config\workspace-roots\Run-Tests.ps1'); Args = @() },
    # ps-alias (2026-12-20): a bare '%' / '?' / 'foreach' / 'where' command head
    # resolves through the frozen alias table, so '% { ... }' / '? { ... }'
    # classify exactly like ForEach-Object / Where-Object (no more false
    # "unknown command: % ..." asks). Unit pre-flights (table frozen, '?'
    # PowerShell-only routing, SubResult.Command text kept, 5.1/7 table parity)
    # + the XML suite under powershell.exe 5.1 AND pwsh 7.
    # Design: docs/superpowers/specs/2026-12-20/powershell-alias-routing-design.md
    @{ Name = 'ps-alias';              File = (Join-Path $repoRoot 'test\config\ps-alias\Run-Tests.ps1'); Args = @() },
    # Bash AST suite (S0-S7). Its own runner executes every XML slice under
    # powershell.exe 5.1 and pwsh 7; register it exactly once here.
    @{ Name = 'bash-ast';              File = (Join-Path $repoRoot 'test\config\bash-ast\Run-Tests.ps1'); Args = @() }
)
if ($Filter) {
    $extraSuites = @($extraSuites | Where-Object { $_.Name -like "*$Filter*" })
}

if ($xmlFiles.Count -eq 0 -and $extraSuites.Count -eq 0) {
    Write-Host "No test suites found under $testDir (filter: '$Filter')" -ForegroundColor Red
    exit 1
}

$results = [System.Collections.Generic.List[PSCustomObject]]::new()
$anyRegression = $false

foreach ($file in $xmlFiles) {
    $cfg        = $suiteConfig[$file.Name]
    $runner     = if ($cfg -and $cfg.Runner) { $cfg.Runner } else { 'TestRunner' }
    $extraArgs  = if ($cfg) { @($cfg.Args) } else { @() }
    $knownFails = if ($cfg) { $cfg.KnownFails } else { 0 }

    Write-Host ""
    Write-Host "=== $($file.Name) ===" -ForegroundColor Cyan

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $output = $null
    $runError = $null
    try {
        if ($runner -eq 'FullPipe') {
            if (-not (Get-Command pwsh -ErrorAction SilentlyContinue)) {
                $runError = "pwsh not found - full-pipe suite requires PowerShell 7+"
            }
            else {
                $output = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $testDir 'FullPipeTestRunner.ps1') -XmlPath $file.FullName @extraArgs 2>&1 | Out-String
            }
        }
        else {
            $output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'TestRunner.ps1') -XmlPath $file.FullName @extraArgs 2>&1 | Out-String
        }
    }
    catch {
        $runError = $_.Exception.Message
    }
    $sw.Stop()

    if ($ShowOutput -and $output) { Write-Host $output }

    $status = $null
    $color = 'Green'
    $total = 0; $passed = 0; $failed = 0

    if ($runError) {
        $status = "ERROR: $runError"
        $color = 'Red'
        $anyRegression = $true
    }
    else {
        $mTotal  = [regex]::Match($output, '(?m)^Total:\s+(\d+)')
        $mPassed = [regex]::Match($output, '(?m)^Passed:\s+(\d+)')
        $mFailed = [regex]::Match($output, '(?m)^Failed:\s+(\d+)')

        if (-not ($mTotal.Success -and $mPassed.Success -and $mFailed.Success)) {
            $status = "ERROR: could not parse suite summary"
            $color = 'Red'
            $anyRegression = $true
        }
        else {
            $total  = [int]$mTotal.Groups[1].Value
            $passed = [int]$mPassed.Groups[1].Value
            $failed = [int]$mFailed.Groups[1].Value

            if ($failed -gt $knownFails) {
                $status = "REGRESSION ($failed > $knownFails known)"
                $color = 'Red'
                $anyRegression = $true
                # Show which tests failed - this is what you need on a regression
                $idx = $output.IndexOf('Failed Tests:')
                if ($idx -ge 0) { Write-Host ($output.Substring($idx)) -ForegroundColor Red }
            }
            elseif ($failed -eq $knownFails) {
                if ($failed -eq 0) { $status = 'PASS' }
                else { $status = "OK ($failed known)"; $color = 'Yellow' }
            }
            else {
                $status = "IMPROVED ($failed < $knownFails known - update baseline)"
                $color = 'Yellow'
            }
        }
    }

    $results.Add([PSCustomObject]@{
        Suite = $file.Name; Total = $total; Passed = $passed; Failed = $failed
        Known = $knownFails; Status = $status; Color = $color
        Seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    })
    Write-Host ("  {0}/{1} passed, {2} failed ({3}s) - {4}" -f $passed, $total, $failed, $sw.Elapsed.TotalSeconds.ToString('n1'), $status) -ForegroundColor $color
}

# --- Extra runner-owned suites (llm-review fixture; zero quota) --------------
foreach ($suite in $extraSuites) {
    Write-Host ""
    Write-Host "=== $($suite.Name) ===" -ForegroundColor Cyan

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $output = $null
    $runError = $null
    try {
        if (-not (Get-Command pwsh -ErrorAction SilentlyContinue)) {
            $runError = "pwsh not found - llm-review suites require PowerShell 7+"
        }
        else {
            $output = & pwsh -NoProfile -ExecutionPolicy Bypass -File $suite.File @($suite.Args) 2>&1 | Out-String
        }
    }
    catch {
        $runError = $_.Exception.Message
    }
    $sw.Stop()

    if ($ShowOutput -and $output) { Write-Host $output }

    $status = $null
    $color = 'Green'
    $total = 0; $passed = 0; $failed = 0

    if ($runError) {
        $status = "ERROR: $runError"
        $color = 'Red'
        $anyRegression = $true
    }
    else {
        # The llm-review runners print "Total: X  Passed: Y  Failed: Z" on ONE
        # line (unlike TestRunner's one-value-per-line), so these are
        # deliberately NOT ^-anchored.
        $mTotal  = [regex]::Match($output, 'Total:\s+(\d+)')
        $mPassed = [regex]::Match($output, 'Passed:\s+(\d+)')
        $mFailed = [regex]::Match($output, 'Failed:\s+(\d+)')

        if (-not ($mTotal.Success -and $mPassed.Success -and $mFailed.Success)) {
            $status = "ERROR: could not parse suite summary"
            $color = 'Red'
            $anyRegression = $true
        }
        else {
            $total  = [int]$mTotal.Groups[1].Value
            $passed = [int]$mPassed.Groups[1].Value
            $failed = [int]$mFailed.Groups[1].Value

            if ($failed -gt 0) {
                $status = "REGRESSION ($failed > 0 known)"
                $color = 'Red'
                $anyRegression = $true
                $idx = $output.IndexOf('Failed:')
                if ($idx -ge 0) { Write-Host ($output.Substring($idx)) -ForegroundColor Red }
            }
            else {
                $status = 'PASS'
            }
        }
    }

    $results.Add([PSCustomObject]@{
        Suite = $suite.Name; Total = $total; Passed = $passed; Failed = $failed
        Known = 0; Status = $status; Color = $color
        Seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    })
    Write-Host ("  {0}/{1} passed, {2} failed ({3}s) - {4}" -f $passed, $total, $failed, $sw.Elapsed.TotalSeconds.ToString('n1'), $status) -ForegroundColor $color
}

Write-Host ""
Write-Host "========================================"
Write-Host "All Suites Summary"
Write-Host "========================================"
Write-Host ("{0,-46} {1,5} {2,7} {3,7} {4,6} {5,7}  {6}" -f 'Suite', 'Total', 'Passed', 'Failed', 'Known', 'Seconds', 'Status')
foreach ($r in $results) {
    Write-Host ("{0,-46} {1,5} {2,7} {3,7} {4,6} {5,7}  {6}" -f $r.Suite, $r.Total, $r.Passed, $r.Failed, $r.Known, $r.Seconds, $r.Status) -ForegroundColor $r.Color
}

$gTotal  = ($results | Measure-Object Total -Sum).Sum
$gPassed = ($results | Measure-Object Passed -Sum).Sum
$gFailed = ($results | Measure-Object Failed -Sum).Sum
$gKnown  = ($results | Measure-Object Known -Sum).Sum
Write-Host "----------------------------------------"
Write-Host ("{0,-46} {1,5} {2,7} {3,7} {4,6}" -f 'GRAND TOTAL', $gTotal, $gPassed, $gFailed, $gKnown)

Write-Host ""
if ($anyRegression) {
    Write-Host "OVERALL: REGRESSION - at least one suite exceeds its known-failure baseline" -ForegroundColor Red
    exit 1
}
Write-Host "OVERALL: all suites match expectations ($gPassed/$gTotal passed, $gFailed failures all within baseline)" -ForegroundColor Green
exit 0
