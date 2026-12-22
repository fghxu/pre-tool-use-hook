# =============================================================================
# Run-Tests.ps1 - bash AST Linux parsing TDD suite (design + spec 2026-12-22)
#   docs/superpowers/specs/2026-12-22/bash-ast-linux-design.md
#   docs/superpowers/specs/2026-12-22/bash-ast-linux-parsing-spec.md
#
# COMMITTED RED ON PURPOSE (project TDD). Slice map:
#   S0  TestRunner dimensions/assertions (meta-runner-checks.xml) + pinned
#       bash_ast block in every existing Linux suite fixture (S0.6)
#   S1  sidecar contract tests (test_bash_ast.py + golden/) + bash_ast config
#       schema + Install-BashAst checks
#   S2  outer-shell resolution (test-cases.s2.xml) + shell_resolution schema +
#       OuterShell/ShellSource stamped on classify result and written to record
#   S3  BashFrontEnd / direct bash / ssh (test-cases.s3-*.xml) + dual-run log
#       and sidecar failure seams
#   S4  PowerShell->bash bridging, ssh wrapper, golden native argv lists
#       (test-cases.s4-*.xml + argv-golden/*.json)
#   S5  script_drilldown bash runner (test-cases.s5-*.xml + scripts/)
#   S6  write_path rule kind and command-knowledge rules (test-cases.s6.xml)
#   S7  rollout switch (root config classifier ast; suite fixtures switched)
#
# HOW TO RUN
#   pwsh -NoProfile -File test/config/bash-ast/Run-Tests.ps1
#   pwsh -NoProfile -File test/config/bash-ast/Run-Tests.ps1 -Slice S3
#   pwsh -NoProfile -File test/config/bash-ast/Run-Tests.ps1 -Slice S0
#   -BashAstPython <path to venv python>  (or env PRETOOLHOOK_TEST_BASHAST_PYTHON;
#   otherwise $HOME/.pretoolhook/venv-bash-ast is used)
#
# The runner NEVER reads the live config.json or config.local.json. Fixture
# configs are copied to a temporary work folder; bash_ast.executable is set
# there from the python resolution order above. If no python is configured,
# integration checks FAIL with "bash-ast test python not configured".
#
# Exit code 0 = all selected checks green; 1 = at least one failed.
#
# NOTE: keep this file pure ASCII - powershell.exe 5.1 misreads UTF-8 punctuation.
# =============================================================================

param(
    [string]$Slice = "",
    [string]$BashAstPython = ""
)

$ErrorActionPreference = "Stop"

$fixtureDir = $PSScriptRoot
$repoRoot = Split-Path (Split-Path (Split-Path $fixtureDir -Parent) -Parent) -Parent
$srcDir = Join-Path $repoRoot 'src'
$testRoot = Join-Path $repoRoot 'test\config'

$ps51Exe = 'powershell.exe'
$pwsh7Exe = $null
$pwshCmd = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($pwshCmd) { $pwsh7Exe = $pwshCmd.Source }

# Mirror Hook.ps1/TestRunner dot-source order so unit checks exercise the real engine.
. (Join-Path $srcDir 'ConfigLoader.ps1')
. (Join-Path $srcDir 'Parser.ps1')
. (Join-Path $srcDir 'Resolver.ps1')
. (Join-Path $srcDir 'HookAdapter.ps1')
if (Test-Path (Join-Path $srcDir 'Logger.ps1')) { . (Join-Path $srcDir 'Logger.ps1') }
if (Test-Path (Join-Path $srcDir 'BashAst.ps1')) { . (Join-Path $srcDir 'BashAst.ps1') }
if (Test-Path (Join-Path $srcDir 'Classifier.ps1')) { . (Join-Path $srcDir 'Classifier.ps1') }

$script:total = 0
$script:passed = 0
$script:failed = 0
$script:failures = New-Object System.Collections.ArrayList

function Reset-Seams {
    $script:HostOsOverride = $null
    $script:OuterShellOverride = $null
    $script:BashAstOverride = $null
}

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
        if ($Detail) { Write-Host ("      " + $Detail) }
    }
}

# -----------------------------------------------------------------------------
# Python resolution + temporary fixture config copies
# -----------------------------------------------------------------------------
function Resolve-BashAstPython {
    $cand = ''
    if ($BashAstPython) { $cand = $BashAstPython }
    elseif ($env:PRETOOLHOOK_TEST_BASHAST_PYTHON) { $cand = $env:PRETOOLHOOK_TEST_BASHAST_PYTHON }
    else {
        $venv = Join-Path $HOME '.pretoolhook/venv-bash-ast'
        if (Test-Path $venv -PathType Container) {
            $isWin = ([System.IO.Path]::DirectorySeparatorChar -eq '\')
            if ($isWin) { $cand = Join-Path $venv 'Scripts\python.exe' }
            else { $cand = Join-Path $venv 'bin/python' }
        }
    }
    if (-not $cand) { return $null }
    if (Test-Path $cand -PathType Container) {
        $isWin = ([System.IO.Path]::DirectorySeparatorChar -eq '\')
        if ($isWin) { $cand = Join-Path $cand 'Scripts\python.exe' }
        else { $cand = Join-Path $cand 'bin/python' }
    }
    if (Test-Path $cand -PathType Leaf) { return (Resolve-Path $cand).Path }
    return $null
}

function ConvertTo-JsonLiteral {
    param([string]$Value)
    return ($Value -replace '\\', '\\' -replace '"', '\"')
}

$pythonExe = Resolve-BashAstPython
$workDir = Join-Path ([System.IO.Path]::GetTempPath()) ('pretoolhook-bash-ast-' + [guid]::NewGuid().ToString('N'))
New-Item -Path $workDir -ItemType Directory -Force | Out-Null

# Copy fixture configs to the work folder and patch bash_ast.executable there.
Get-ChildItem -Path $fixtureDir -Filter 'config*.json' -File | ForEach-Object {
    $dst = Join-Path $workDir $_.Name
    Copy-Item -Path $_.FullName -Destination $dst -Force
    $name = $_.Name
    $txt = Get-Content -Path $dst -Raw
    $skipExec = ($name -match '^config\.bad-executable\.json$') -or ($name -match '^config\.unavail-')
    if ($pythonExe -and -not $skipExec -and $txt.Contains('"executable": ""')) {
        $esc = ConvertTo-JsonLiteral $pythonExe
        $txt = $txt.Replace('"executable": ""', '"executable": "' + $esc + '"')
    }
    if ($name -eq 'config.version-mismatch.json') {
        $fake = ConvertTo-JsonLiteral (Join-Path $fixtureDir 'fake-clone-0.24.0')
        $txt = $txt.Replace('"tree_sitter_bash_path": "C:\\does\\not\\exist"', '"tree_sitter_bash_path": "' + $fake + '"')
    }
    Set-Content -Path $dst -Value $txt -Encoding UTF8
}

function Get-WorkConfig {
    param([string]$Name)
    return (Join-Path $workDir $Name)
}

# -----------------------------------------------------------------------------
# TestRunner process helpers
# -----------------------------------------------------------------------------
function Invoke-TestRunnerProcess {
    param(
        [string]$Exe,
        [string]$XmlPath,
        [string]$ConfigPath,
        [string]$Cwd,
        [string[]]$ExtraArgs = @()
    )
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $srcDir 'TestRunner.ps1'),
           '-XmlPath', $XmlPath, '-ConfigPath', $ConfigPath)
    if ($Cwd) { $a += @('-Cwd', $Cwd) }
    if ($ExtraArgs.Count -gt 0) { $a += $ExtraArgs }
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

function Invoke-XmlSliceBothRuntimes {
    param(
        [string]$CheckPrefix,
        [string]$XmlName,
        [string]$ConfigName,
        [string]$Cwd = '',
        [string[]]$ExtraArgs = @()
    )
    $xmlPath = Join-Path $fixtureDir $XmlName
    $cfgPath = Get-WorkConfig $ConfigName
    $runtimes = @(@{ Name = $ps51Exe; Label = 'ps51' })
    if ($pwsh7Exe) { $runtimes += @{ Name = $pwsh7Exe; Label = 'pwsh7' } }
    foreach ($rt in $runtimes) {
        try {
            $o = Invoke-TestRunnerProcess -Exe $rt.Name -XmlPath $xmlPath -ConfigPath $cfgPath -Cwd $Cwd -ExtraArgs $ExtraArgs
            if (-not $o.Parsed) {
                $tail = $o.Output
                if ($tail.Length -gt 800) { $tail = $tail.Substring($tail.Length - 800) }
                Record-Result $false ($CheckPrefix + '-' + $rt.Label) ("unparseable TestRunner output (exit=" + $o.ExitCode + "): " + ($tail -replace "`r?`n", ' | '))
            }
            elseif ($o.Failed -gt 0) {
                $names = @(Get-FailedNames -Output $o.Output)
                $show = @($names | Select-Object -First 15)
                $more = if ($names.Count -gt 15) { " (+$($names.Count - 15) more)" } else { '' }
                Record-Result $false ($CheckPrefix + '-' + $rt.Label) ("$($o.Failed)/$($o.Total) XML cases failed: " + ($show -join ' | ') + $more)
            }
            else {
                Record-Result $true ($CheckPrefix + '-' + $rt.Label) ("$($o.Passed)/$($o.Total) XML cases passed")
            }
        }
        catch {
            Record-Result $false ($CheckPrefix + '-' + $rt.Label) ("threw: " + $_.Exception.Message)
        }
    }
    if (-not $pwsh7Exe) {
        Record-Result $false ($CheckPrefix + '-pwsh7') 'pwsh 7 executable not found - both-runtime requirement'
    }
}

function Invoke-ClassifyText {
    param(
        [string]$Command,
        [string]$ToolName = 'Bash',
        [string]$Ide = 'ClaudeCode',
        [string]$HostOs = 'linux',
        [string]$ConfigPath
    )
    Reset-Seams
    $script:HostOsOverride = $HostOs
    $raw = [PSCustomObject]@{
        tool_name  = $ToolName
        tool_input = [PSCustomObject]@{ command = $Command }
    }
    $cfg = Load-Config -Path $ConfigPath
    $res = Invoke-Classify -RawInput $raw -IDE $Ide -Config $cfg
    Reset-Seams
    return $res
}

# -----------------------------------------------------------------------------
# Shared S0.6 fixture discovery
# -----------------------------------------------------------------------------
function Get-PinnedConfigFiles {
    $skipDirs = @('bash-ast', 'workspace-roots', 'approval-interface-probe')
    $files = @()
    foreach ($f in (Get-ChildItem -Path $testRoot -Recurse -Filter 'config*.json' -File)) {
        $rel = $f.FullName.Substring($testRoot.Length).TrimStart('\')
        $parts = $rel -split '[\\/]'
        if ($parts.Length -ge 2 -and ($skipDirs -contains $parts[0])) { continue }
        $files += $f
    }
    return @($files | Sort-Object FullName)
}

function Get-CompiledBashAst {
    param($Cfg)
    if ($null -eq $Cfg) { return $null }
    if (-not (Get-Member -InputObject $Cfg -Name '_compiled' -MemberType NoteProperty -ErrorAction SilentlyContinue)) { return $null }
    $c = $Cfg._compiled
    if ($null -eq $c) { return $null }
    if (Get-Member -InputObject $c -Name 'bashAst' -MemberType NoteProperty -ErrorAction SilentlyContinue) { return $c.bashAst }
    if (Get-Member -InputObject $c -Name 'BashAst' -MemberType NoteProperty -ErrorAction SilentlyContinue) { return $c.BashAst }
    return $null
}

function Get-PropValue {
    param($Obj, [string]$Name)
    if ($null -eq $Obj) { return $null }
    foreach ($p in $Obj.PSObject.Properties) {
        if (($p.Name -replace '_', '') -ieq ($Name -replace '_', '')) { return $p.Value }
    }
    return $null
}

# =============================================================================
# S0: TestRunner meta dimensions + pinned bash_ast block
# =============================================================================
function Invoke-S0Checks {
    Write-Host ""
    Write-Host "=== S0: TestRunner meta + pinned fixture block ===" -ForegroundColor Cyan

    $xml = Join-Path $fixtureDir 'meta-runner-checks.xml'
    $cfg = Get-WorkConfig 'config.meta.json'
    foreach ($rt in @(@{ Exe = $ps51Exe; Label = 'ps51' }, @{ Exe = $pwsh7Exe; Label = 'pwsh7' })) {
        if (-not $rt.Exe) { Record-Result $false ('S0-meta-' + $rt.Label) 'runtime not found'; continue }
        try {
            $o = Invoke-TestRunnerProcess -Exe $rt.Exe -XmlPath $xml -ConfigPath $cfg
            $okCounts = ($o.Parsed -and $o.Total -eq 10 -and $o.Passed -eq 5 -and $o.Failed -eq 5)
            Record-Result $okCounts ('S0-meta-counts-' + $rt.Label) ("expected Total=10 Passed=5 Failed=5; got Parsed=$($o.Parsed) Total=$($o.Total) Passed=$($o.Passed) Failed=$($o.Failed)")
            if ($o.Parsed) {
                $names = @(Get-FailedNames -Output $o.Output)
                $j = ($names -join ' | ')
                $okSet = ($j -like '*META-S0-02*') -and ($j -like '*META-S0-03*') -and ($j -like '*META-S0-05*') -and ($j -like '*META-S0-07*') -and ($j -like '*META-S0-09*') -and ($j -notlike '*META-S0-01*') -and ($j -notlike '*META-S0-04*') -and ($j -notlike '*META-S0-06*') -and ($j -notlike '*META-S0-08*') -and ($j -notlike '*META-S0-10*')
                Record-Result $okSet ('S0-meta-failed-set-' + $rt.Label) ("unexpected failed set: " + $j)
            }
        }
        catch { Record-Result $false ('S0-meta-' + $rt.Label) ("threw: " + $_.Exception.Message) }
    }

    # BA-S0-08 raw pinned block in every existing Linux-suite fixture
    try {
        $files = Get-PinnedConfigFiles
        $bad = @()
        foreach ($f in $files) {
            try {
                $j = Get-Content -Path $f.FullName -Raw | ConvertFrom-Json
                $has = (Get-Member -InputObject $j -Name 'bash_ast' -MemberType NoteProperty -ErrorAction SilentlyContinue) -ne $null
                $cl = if ($has) { "$($j.bash_ast.classifier)" } else { '' }
                $lb = if ($has) { "$($j.bash_ast.log_both)" } else { '' }
                if (-not $has -or $cl -cne 'legacy' -or $lb -ne 'false') {
                    $bad += ($f.FullName.Substring($testRoot.Length).TrimStart('\') + " [$cl/$lb]")
                }
            }
            catch { $bad += ($f.FullName.Substring($testRoot.Length).TrimStart('\') + ' [parse error]') }
        }
        Record-Result ($bad.Count -eq 0 -and $files.Count -gt 0) 'BA-S0-08-pinned-block' ("checked $($files.Count) fixtures; missing/wrong: " + (($bad | Select-Object -First 8) -join ', '))
    }
    catch { Record-Result $false 'BA-S0-08-pinned-block' ("threw: " + $_.Exception.Message) }

    # BA-S0-08 load baseline: 54 valid fixtures still load, 33 invalid still throw their old error
    try {
        $files = Get-PinnedConfigFiles
        $okCount = 0; $badCount = 0
        foreach ($f in $files) {
            try { $null = Load-Config -Path $f.FullName; $okCount++ } catch { $badCount++ }
        }
        Record-Result ($okCount -eq 54 -and $badCount -eq 33) 'BA-S0-08-load-baseline' ("expected load=54 throw=33; got load=$okCount throw=$badCount")
    }
    catch { Record-Result $false 'BA-S0-08-load-baseline' ("threw: " + $_.Exception.Message) }
}

# =============================================================================
# Config validation XML checker (S1/S2/S5/S6)
# =============================================================================
function Invoke-ConfigValidationSlice {
    param([string]$SliceName)
    $xmlPath = Join-Path $fixtureDir 'config-validation.xml'
    [xml]$xml = Get-Content $xmlPath -Encoding UTF8
    $cases = @($xml.'config-validation'.case | Where-Object { $_.GetAttribute('slice') -eq $SliceName })
    foreach ($c in $cases) {
        $id = $c.GetAttribute('id')
        $kind = $c.GetAttribute('kind')
        if ($kind -eq 'pinned-files-compiled') {
            try {
                $files = Get-PinnedConfigFiles
                $bad = @(); $checked = 0
                foreach ($f in $files) {
                    try {
                        $cfg = Load-Config -Path $f.FullName
                        $checked++
                        $ba = Get-CompiledBashAst $cfg
                        $cl = Get-PropValue $ba 'classifier'
                        $lb = Get-PropValue $ba 'log_both'
                        if ("$cl" -cne 'legacy' -or "$lb" -ne 'False' -and "$lb" -ne 'false') {
                            $bad += ($f.FullName.Substring($testRoot.Length).TrimStart('\') + " [$cl/$lb]")
                        }
                    }
                    catch { }
                }
                Record-Result ($bad.Count -eq 0 -and $checked -gt 0) $id ("checked $checked valid fixtures; wrong compiled: " + (($bad | Select-Object -First 6) -join ', '))
            }
            catch { Record-Result $false $id ("threw: " + $_.Exception.Message) }
            continue
        }
        if ($kind -eq 'write-path-decision-stamped') {
            try {
                $cfg = Load-Config -Path (Get-WorkConfig 'config.wp-no-decision.json')
                $rules = @($cfg.commands.CLI_Tools.parameter_commands.curl.rules)
                $wp = @($rules | Where-Object { "$($_.match)" -eq 'write_path' -and @($_.param) -contains '-o' })
                $ok = ($wp.Count -gt 0) -and ("$($wp[0].decision)" -eq 'modifying')
                Record-Result $ok $id ("write_path rule decision = '" + $(if ($wp.Count) { "$($wp[0].decision)" } else { '<missing>' }) + "'")
            }
            catch { Record-Result $false $id ("threw: " + $_.Exception.Message) }
            continue
        }
        $fixture = $c.GetAttribute('fixture')
        $expect = $c.GetAttribute('expect')
        $msg = $c.GetAttribute('message-contains')
        $path = Get-WorkConfig $fixture
        if (-not (Test-Path $path)) { Record-Result $false $id ("fixture missing: " + $fixture); continue }
        if ($expect -eq 'throw') {
            $threw = $false; $err = ''
            try { $null = Load-Config -Path $path } catch { $threw = $true; $err = $_.Exception.Message }
            $ok = $threw -and ((-not $msg) -or ($err -like "*$msg*"))
            Record-Result $ok $id ("expected throw" + $(if ($msg) { " containing '$msg'" } else { '' }) + "; got " + $(if ($threw) { $err } else { 'load OK' }))
        }
        else {
            try {
                $cfg = Load-Config -Path $path
                $errs = @()
                $ba = Get-CompiledBashAst $cfg
                foreach ($attrName in @('compiled-classifier', 'compiled-log-both', 'compiled-arith')) {
                    $want = $c.GetAttribute($attrName)
                    if (-not $want) { continue }
                    $prop = if ($attrName -eq 'compiled-classifier') { 'classifier' } elseif ($attrName -eq 'compiled-log-both') { 'log_both' } else { 'arithmetic_values' }
                    $got = Get-PropValue $ba $prop
                    if (("$got" -ne $want) -and ("$got".ToLowerInvariant() -ne $want.ToLowerInvariant())) {
                        $errs += ("$prop='$got' want '$want'")
                    }
                }
                Record-Result ($errs.Count -eq 0) $id ("loaded; " + ($errs -join '; '))
            }
            catch { Record-Result $false $id ("expected load; threw: " + $_.Exception.Message) }
        }
    }
}

# =============================================================================
# S1: Python contract tests + schema
# =============================================================================
function Invoke-PythonContractTests {
    if (-not $pythonExe) {
        Record-Result $false 'BA-S1-python-contract' 'bash-ast test python not configured'
        return
    }
    $testScript = Join-Path $fixtureDir 'test_bash_ast.py'
    try {
        $out = & $pythonExe -I -B $testScript 2>&1 | Out-String
        $code = $LASTEXITCODE
        $mt = [regex]::Match($out, 'Total:\s+(\d+)\s+Passed:\s+(\d+)\s+Failed:\s+(\d+)')
        if (-not $mt.Success) {
            $tail = $out; if ($tail.Length -gt 700) { $tail = $tail.Substring($tail.Length - 700) }
            Record-Result $false 'BA-S1-python-contract' ("unparseable test_bash_ast.py output (exit=$code): " + ($tail -replace "`r?`n", ' | '))
        }
        elseif ([int]$mt.Groups[3].Value -gt 0 -or $code -ne 0) {
            $tail = $out; if ($tail.Length -gt 900) { $tail = $tail.Substring($tail.Length - 900) }
            Record-Result $false 'BA-S1-python-contract' ("$($mt.Groups[3].Value)/$($mt.Groups[1].Value) contract cases failed: " + ($tail -replace "`r?`n", ' | '))
        }
        else {
            Record-Result $true 'BA-S1-python-contract' ("$($mt.Groups[2].Value)/$($mt.Groups[1].Value) contract cases passed")
        }
    }
    catch { Record-Result $false 'BA-S1-python-contract' ("threw: " + $_.Exception.Message) }
}

function Invoke-S1Checks {
    Write-Host ""
    Write-Host "=== S1: sidecar contract + bash_ast config schema ===" -ForegroundColor Cyan
    Invoke-ConfigValidationSlice -SliceName 'S1'
    Invoke-PythonContractTests
}

# =============================================================================
# S2: outer shell resolution
# =============================================================================
function Invoke-S2Checks {
    Write-Host ""
    Write-Host "=== S2: outer shell resolution ===" -ForegroundColor Cyan
    Invoke-ConfigValidationSlice -SliceName 'S2'
    Invoke-XmlSliceBothRuntimes -CheckPrefix 'BA-S2-xml' -XmlName 'test-cases.s2.xml' -ConfigName 'config.meta.json'

    # BA-S2-14: classify result carries OuterShell/ShellSource
    try {
        $res = Invoke-ClassifyText -Command 'ls /tmp' -ToolName 'Bash' -Ide 'ClaudeCode' -HostOs 'windows' -ConfigPath (Get-WorkConfig 'config.meta.json')
        $os = Get-PropValue $res 'OuterShell'
        $ss = Get-PropValue $res 'ShellSource'
        Record-Result (("$os" -eq 'bash') -and ("$ss" -eq 'table')) 'BA-S2-14-result-fields' ("OuterShell='$os' ShellSource='$ss'")
    }
    catch { Record-Result $false 'BA-S2-14-result-fields' ("threw: " + $_.Exception.Message) }

    # BA-S2-13: record written contains outer_shell/shell_source
    try {
        $res = Invoke-ClassifyText -Command 'ls /tmp' -ToolName 'Bash' -Ide 'ClaudeCode' -HostOs 'windows' -ConfigPath (Get-WorkConfig 'config.meta.json')
        $raw = [PSCustomObject]@{ tool_name = 'Bash'; tool_input = [PSCustomObject]@{ command = 'ls /tmp' } }
        $logDir = Join-Path $workDir ('log-s2-' + [guid]::NewGuid().ToString('N'))
        Write-RecordEntry -RawInput $raw -ClassifyResult $res -LogDir $logDir -IDE 'ClaudeCode'
        $files = @(Get-ChildItem -Path $logDir -Recurse -File -ErrorAction SilentlyContinue)
        $text = ''
        foreach ($f in $files) { $text += (Get-Content -Path $f.FullName -Raw) }
        $ok = ($text -match 'outer_shell') -and ($text -match '"bash"') -and ($text -match 'shell_source') -and ($text -match 'table')
        Record-Result $ok 'BA-S2-13-record-fields' ("record text: " + $text.Substring(0, [Math]::Min(400, $text.Length)))
    }
    catch { Record-Result $false 'BA-S2-13-record-fields' ("threw: " + $_.Exception.Message) }

    # BA-S2-15: Get-IdeDetection camelCase Copilot payload is decisive
    try {
        $p = '{"toolName":"Bash","toolArgs":{"command":"Get-Date"}}' | ConvertFrom-Json
        $det = Get-IdeDetection -InputObject $p
        $ide = Get-PropValue $det 'IDE'
        $dec = Get-PropValue $det 'Decisive'
        Record-Result (("$ide" -eq 'Copilot') -and ($dec -eq $true)) 'BA-S2-15-get-ide-detection' ("IDE='$ide' Decisive='$dec'")
    }
    catch { Record-Result $false 'BA-S2-15-get-ide-detection' ("threw: " + $_.Exception.Message) }
}

# =============================================================================
# S3: bash front end / dual run / failure seams
# =============================================================================
function Invoke-S3SeamChecks {
    $cfgMain = Get-WorkConfig 'config.json'
    $cfgLegacy = Get-WorkConfig 'config.unavail-legacy.json'

    # BA-S3-53: sidecar unavailable, on_unavailable ask
    try {
        Reset-Seams
        $script:HostOsOverride = 'linux'
        $script:BashAstOverride = { param($Text) throw 'simulated sidecar crash' }
        $raw = [PSCustomObject]@{ tool_name = 'Bash'; tool_input = [PSCustomObject]@{ command = 'ls /tmp' } }
        $cfg = Load-Config -Path $cfgMain
        $res = Invoke-Classify -RawInput $raw -IDE 'ClaudeCode' -Config $cfg
        Reset-Seams
        $ok = ($res.Decision -eq 'ask') -and ("$($res.Reason)" -like '*bash parser unavailable*')
        Record-Result $ok 'BA-S3-53-sidecar-unavailable-ask' ("decision=$($res.Decision) reason=$($res.Reason)")
    }
    catch { Reset-Seams; Record-Result $false 'BA-S3-53-sidecar-unavailable-ask' ("threw: " + $_.Exception.Message) }

    # BA-S3-54: sidecar unavailable, on_unavailable legacy -> legacy decision
    try {
        Reset-Seams
        $script:HostOsOverride = 'linux'
        $script:BashAstOverride = { param($Text) throw 'simulated sidecar crash' }
        $raw = [PSCustomObject]@{ tool_name = 'Bash'; tool_input = [PSCustomObject]@{ command = 'ls /tmp' } }
        $cfg = Load-Config -Path $cfgLegacy
        $res = Invoke-Classify -RawInput $raw -IDE 'ClaudeCode' -Config $cfg
        Reset-Seams
        Record-Result ($res.Decision -eq 'allow') 'BA-S3-54-on-unavailable-legacy' ("decision=$($res.Decision) reason=$($res.Reason)")
    }
    catch { Reset-Seams; Record-Result $false 'BA-S3-54-on-unavailable-legacy' ("threw: " + $_.Exception.Message) }

    # BA-S3-57: parse error never falls back even when on_unavailable=legacy
    try {
        Reset-Seams
        $script:HostOsOverride = 'linux'
        $script:BashAstOverride = {
            param($Text)
            return [PSCustomObject]@{
                ok = $false
                errors = @([PSCustomObject]@{ kind = 'error'; line = 1 })
                invocations = @()
                functions = @()
            }
        }
        $raw = [PSCustomObject]@{ tool_name = 'Bash'; tool_input = [PSCustomObject]@{ command = 'ls "unterminated' } }
        $cfg = Load-Config -Path $cfgLegacy
        $res = Invoke-Classify -RawInput $raw -IDE 'ClaudeCode' -Config $cfg
        Reset-Seams
        $ok = ($res.Decision -eq 'ask') -and ("$($res.Reason)" -like '*parse error*')
        Record-Result $ok 'BA-S3-57-syntax-never-falls-back' ("decision=$($res.Decision) reason=$($res.Reason)")
    }
    catch { Reset-Seams; Record-Result $false 'BA-S3-57-syntax-never-falls-back' ("threw: " + $_.Exception.Message) }

    # BA-S3-50/51 dual-run log block + DIFF line
    try {
        $res = Invoke-ClassifyText -Command 'ssh web1 "ls /x 2>/dev/null"' -ToolName 'Bash' -Ide 'ClaudeCode' -HostOs 'linux' -ConfigPath $cfgMain
        $bal = Get-PropValue $res 'BashAstLog'
        $astDec = Get-PropValue $bal 'ast_decision'
        $legDec = Get-PropValue $bal 'legacy_decision'
        $agree = Get-PropValue $bal 'agree'
        $raw = [PSCustomObject]@{ tool_name = 'Bash'; tool_input = [PSCustomObject]@{ command = 'ssh web1 "ls /x 2>/dev/null"' } }
        $logDir = Join-Path $workDir ('log-s3-' + [guid]::NewGuid().ToString('N'))
        $balObj = Get-PropValue $res 'BashAstLog'
        $recParams = (Get-Command Write-RecordEntry).Parameters
        if ($recParams.ContainsKey('BashAstLog')) {
            Write-RecordEntry -RawInput $raw -ClassifyResult $res -LogDir $logDir -IDE 'ClaudeCode' -BashAstLog $balObj
        }
        else {
            Write-RecordEntry -RawInput $raw -ClassifyResult $res -LogDir $logDir -IDE 'ClaudeCode'
        }
        $logParams = (Get-Command Write-LogEntry).Parameters
        $elapsedTs = [TimeSpan]::FromMilliseconds(5)
        if ($logParams.ContainsKey('BashAstLog')) {
            Write-LogEntry -RawInput $raw -ClassifyResult $res -Elapsed $elapsedTs -LogDir $logDir -IDE 'ClaudeCode' -BashAstLog $balObj
        }
        else {
            Write-LogEntry -RawInput $raw -ClassifyResult $res -Elapsed $elapsedTs -LogDir $logDir -IDE 'ClaudeCode'
        }
        $files = @(Get-ChildItem -Path $logDir -Recurse -File -ErrorAction SilentlyContinue)
        $all = ''
        foreach ($f in $files) { $all += (Get-Content -Path $f.FullName -Raw) }
        $ok = ("$astDec" -eq 'allow') -and ("$legDec" -eq 'ask') -and ("$agree" -eq 'False' -or "$agree" -eq 'false') -and ($all -match 'BASH-AST-DIFF') -and ($all -match '"bash_ast"')
        Record-Result $ok 'BA-S3-50-dual-log-diff' ("ast=$astDec legacy=$legDec agree=$agree; log has bash_ast=" + ($all -match '"bash_ast"') + " diff=" + ($all -match 'BASH-AST-DIFF'))
    }
    catch { Record-Result $false 'BA-S3-50-dual-log-diff' ("threw: " + $_.Exception.Message) }

    # BA-S3-59: pure PowerShell command never needs the sidecar
    try {
        $res = Invoke-ClassifyText -Command 'Get-ChildItem C:\x' -ToolName 'run_in_terminal' -Ide 'Copilot' -HostOs 'windows' -ConfigPath (Get-WorkConfig 'config.unavail-ask.json')
        Record-Result ($res.Decision -eq 'allow') 'BA-S3-59-no-sidecar-for-powershell' ("decision=$($res.Decision) reason=$($res.Reason)")
    }
    catch { Record-Result $false 'BA-S3-59-no-sidecar-for-powershell' ("threw: " + $_.Exception.Message) }

    # BA-S3-55/58 real version cross-check (needs python)
    if (-not $pythonExe) {
        Record-Result $false 'BA-S3-58-version-crosscheck' 'bash-ast test python not configured'
    }
    else {
        try {
            $res = Invoke-ClassifyText -Command 'ls /tmp' -ToolName 'Bash' -Ide 'ClaudeCode' -HostOs 'linux' -ConfigPath (Get-WorkConfig 'config.version-mismatch.json')
            $ok = ($res.Decision -eq 'ask') -and ("$($res.Reason)" -like '*bash parser unavailable*')
            Record-Result $ok 'BA-S3-58-version-crosscheck' ("decision=$($res.Decision) reason=$($res.Reason)")
        }
        catch { Record-Result $false 'BA-S3-58-version-crosscheck' ("threw: " + $_.Exception.Message) }
    }

    # BA-S3-56 real request timeout (needs python)
    if (-not $pythonExe) {
        Record-Result $false 'BA-S3-56-request-timeout' 'bash-ast test python not configured'
    }
    else {
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $res = Invoke-ClassifyText -Command 'ls /tmp' -ToolName 'Bash' -Ide 'ClaudeCode' -HostOs 'linux' -ConfigPath (Get-WorkConfig 'config.timeout-small.json')
            $sw.Stop()
            $ok = ($res.Decision -eq 'ask') -and ("$($res.Reason)" -like '*bash parser unavailable*') -and ($sw.ElapsedMilliseconds -lt 3000)
            Record-Result $ok 'BA-S3-56-request-timeout' ("decision=$($res.Decision) ms=$($sw.ElapsedMilliseconds) reason=$($res.Reason)")
        }
        catch { Record-Result $false 'BA-S3-56-request-timeout' ("threw: " + $_.Exception.Message) }
    }
}

function Invoke-S3Checks {
    Write-Host ""
    Write-Host "=== S3: bash front end, expansion, paths, dual run ===" -ForegroundColor Cyan
    if (-not $pythonExe) { Record-Result $false 'BA-S3-python-not-configured' 'bash-ast test python not configured' }
    Invoke-XmlSliceBothRuntimes -CheckPrefix 'BA-S3-direct-xml' -XmlName 'test-cases.s3-direct.xml' -ConfigName 'config.json' -Cwd $fixtureDir
    Invoke-XmlSliceBothRuntimes -CheckPrefix 'BA-S3-ssh-xml' -XmlName 'test-cases.s3-ssh.xml' -ConfigName 'config.json' -Cwd $fixtureDir
    Invoke-XmlSliceBothRuntimes -CheckPrefix 'BA-S3-dual-xml' -XmlName 'test-cases.s3-dual.xml' -ConfigName 'config.json' -Cwd $fixtureDir
    Invoke-XmlSliceBothRuntimes -CheckPrefix 'BA-S3-lenient-xml' -XmlName 'test-cases.s3-arith-lenient.xml' -ConfigName 'config.arith-lenient.json' -Cwd $fixtureDir
    Invoke-S3SeamChecks
}

# =============================================================================
# S4: native argv golden + bridging XML
# =============================================================================
function Invoke-S4GoldenChecks {
    $goldenDir = Join-Path $fixtureDir 'argv-golden'
    $files = @(Get-ChildItem -Path $goldenDir -Filter 'BA-S4-G*.json' -File | Sort-Object Name)
    if ($files.Count -eq 0) { Record-Result $false 'BA-S4-argv-golden' 'argv-golden files missing'; return }
    foreach ($f in $files) {
        $id = $f.BaseName
        $g = Get-Content -Path $f.FullName -Raw | ConvertFrom-Json
        $cmd = "$($g.command)"
        $tok = $null; $err = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($cmd, [ref]$tok, [ref]$err)
        $cmdAst = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) | Select-Object -First 1
        if ($null -eq $cmdAst) { Record-Result $false ($id + '-parse') ("no CommandAst for: " + $cmd); continue }
        foreach ($mode in @('legacy', 'standard')) {
            try {
                $got = Get-NativeArgv -CommandAst $cmdAst -Mode $mode
                $want = @($g.$mode | ForEach-Object { "$_" })
                $actual = @($got.Argv | ForEach-Object { "$_" })
                $same = ($actual.Count -eq $want.Count)
                if ($same) { for ($i = 0; $i -lt $want.Count; $i++) { if ($actual[$i] -cne $want[$i]) { $same = $false; break } } }
                Record-Result $same ($id + '-' + $mode) ("want=[" + ($want -join '|') + "] got=[" + ($actual -join '|') + "]")
            }
            catch { Record-Result $false ($id + '-' + $mode) ("threw: " + $_.Exception.Message) }
        }
    }
    # BA-S4-26 / BA-S4-35 reject flags
    foreach ($rc in @(
        @{ Id = 'BA-S4-26-reject'; Cmd = 'ssh --% web1 "rm -rf /opt/app"'; Mode = 'standard' },
        @{ Id = 'BA-S4-35-reject'; Cmd = 'ssh @sshArgs web1 uptime'; Mode = 'standard' }
    )) {
        try {
            $tok = $null; $err = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($rc.Cmd, [ref]$tok, [ref]$err)
            $cmdAst = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) | Select-Object -First 1
            if ($null -eq $cmdAst) { Record-Result $false $rc.Id 'no CommandAst'; continue }
            $got = Get-NativeArgv -CommandAst $cmdAst -Mode $rc.Mode
            $rej = Get-PropValue $got 'Reject'
            Record-Result ([bool]$rej) $rc.Id ("Reject='" + $rej + "'")
        }
        catch { Record-Result $false $rc.Id ("threw: " + $_.Exception.Message) }
    }
}

function Invoke-S4Checks {
    Write-Host ""
    Write-Host "=== S4: PowerShell to bash bridging and ssh wrapper ===" -ForegroundColor Cyan
    if (-not $pythonExe) { Record-Result $false 'BA-S4-python-not-configured' 'bash-ast test python not configured' }
    Invoke-XmlSliceBothRuntimes -CheckPrefix 'BA-S4-both-xml' -XmlName 'test-cases.s4-both.xml' -ConfigName 'config.native-both.json' -Cwd $fixtureDir
    Invoke-XmlSliceBothRuntimes -CheckPrefix 'BA-S4-standard-xml' -XmlName 'test-cases.s4-standard.xml' -ConfigName 'config.native-standard.json' -Cwd $fixtureDir
    Invoke-XmlSliceBothRuntimes -CheckPrefix 'BA-S4-strict-xml' -XmlName 'test-cases.s4-strict.xml' -ConfigName 'config.native-standard.json' -Cwd $fixtureDir -ExtraArgs @('-Strictness', 'strict')
    Invoke-S4GoldenChecks
}

# =============================================================================
# S5 / S6 / S7
# =============================================================================
function Invoke-S5Checks {
    Write-Host ""
    Write-Host "=== S5: script drilldown bash runner ===" -ForegroundColor Cyan
    if (-not $pythonExe) { Record-Result $false 'BA-S5-python-not-configured' 'bash-ast test python not configured' }
    Invoke-ConfigValidationSlice -SliceName 'S5'
    Invoke-XmlSliceBothRuntimes -CheckPrefix 'BA-S5-drilldown-xml' -XmlName 'test-cases.s5-drilldown.xml' -ConfigName 'config.drilldown-bash.json' -Cwd $fixtureDir
    Invoke-XmlSliceBothRuntimes -CheckPrefix 'BA-S5-off-xml' -XmlName 'test-cases.s5-off.xml' -ConfigName 'config.drilldown-off.json' -Cwd $fixtureDir
    Invoke-XmlSliceBothRuntimes -CheckPrefix 'BA-S5-pwshonly-xml' -XmlName 'test-cases.s5-pwsh-only.xml' -ConfigName 'config.drilldown-pwsh-only.json' -Cwd $fixtureDir
}

function Invoke-S6Checks {
    Write-Host ""
    Write-Host "=== S6: write_path rule kind and command rules ===" -ForegroundColor Cyan
    if (-not $pythonExe) { Record-Result $false 'BA-S6-python-not-configured' 'bash-ast test python not configured' }
    Invoke-ConfigValidationSlice -SliceName 'S6'
    Invoke-XmlSliceBothRuntimes -CheckPrefix 'BA-S6-xml' -XmlName 'test-cases.s6.xml' -ConfigName 'config.s6.json' -Cwd $fixtureDir
}

function Invoke-S7Checks {
    Write-Host ""
    Write-Host "=== S7: live decider switch ===" -ForegroundColor Cyan
    try {
        $root = Get-Content -Path (Join-Path $repoRoot 'config.json') -Raw | ConvertFrom-Json
        $cl = "$($root.bash_ast.classifier)"
        Record-Result ($cl -eq 'ast') 'BA-S7-root-config-ast' ("root config.json bash_ast.classifier='$cl'")
    }
    catch { Record-Result $false 'BA-S7-root-config-ast' ("threw: " + $_.Exception.Message) }
    try {
        $files = Get-PinnedConfigFiles
        $legacy = @()
        foreach ($f in $files) {
            try {
                $j = Get-Content -Path $f.FullName -Raw | ConvertFrom-Json
                if ("$($j.bash_ast.classifier)" -cne 'ast') { $legacy += ($f.FullName.Substring($testRoot.Length).TrimStart('\') + " [$($j.bash_ast.classifier)]") }
            }
            catch { }
        }
        Record-Result ($legacy.Count -eq 0) 'BA-S7-all-fixtures-ast' ("fixtures still pinned/legacy: " + (($legacy | Select-Object -First 8) -join ', '))
    }
    catch { Record-Result $false 'BA-S7-all-fixtures-ast' ("threw: " + $_.Exception.Message) }
}

# =============================================================================
# Main
# =============================================================================
$runAll = [string]::IsNullOrEmpty($Slice) -or ($Slice -ieq 'all')

try {
    if ($runAll -or $Slice -ieq 'S0') { Invoke-S0Checks }
    if ($runAll -or $Slice -ieq 'S1') { Invoke-S1Checks }
    if ($runAll -or $Slice -ieq 'S2') { Invoke-S2Checks }
    if ($runAll -or $Slice -ieq 'S3') { Invoke-S3Checks }
    if ($runAll -or $Slice -ieq 'S4') { Invoke-S4Checks }
    if ($runAll -or $Slice -ieq 'S5') { Invoke-S5Checks }
    if ($runAll -or $Slice -ieq 'S6') { Invoke-S6Checks }
    if ($runAll -or $Slice -ieq 'S7') { Invoke-S7Checks }
}
finally {
    Reset-Seams
    try { Remove-Item -Path $workDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

Write-Host ""
Write-Host "Total: $($script:total)  Passed: $($script:passed)  Failed: $($script:failed)"
if ($script:failed -gt 0) {
    Write-Host "Failed checks:"
    $script:failures | ForEach-Object { Write-Host ("  - " + $_.Name + ": " + $_.Detail) }
    exit 1
}
exit 0
