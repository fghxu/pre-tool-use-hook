# =============================================================================
# Run-Tests.ps1 - RED TDD suite for AST-structural PowerShell routing, CLI_Tools
# consolidation, and inline Python AST certification (2026-12-18 design v6 / spec v6)
# =============================================================================
#
# WHAT THIS FILE IS
#   The dedicated TDD runner for Slices 0.5, 1a, 1b, 1c, 2 and 3. It deliberately
#   starts RED. All fixture configs live in THIS directory (except the two tiny
#   generated XML files written to %TEMP%); the repo-root config.json is NEVER
#   loaded here.
#
# HOW TO RUN
#   pwsh -NoProfile -File test/config/ast-cli-python/Run-Tests.ps1              (all slices)
#   pwsh -NoProfile -File test/config/ast-cli-python/Run-Tests.ps1 -Slice 1a    (one slice)
#   Slice values: 0.5, 1a, 1b, 1c, 2, 3
#   Exit code 0 = all selected checks green; 1 = at least one failed.
#
# SLICE MAP
#   0.5 : TestRunner.ps1 new attributes (reason-not-contains, subresult-count,
#         subresult-no-tier, subresult-matched-pattern, runtime) via meta XML.
#   1a  : Parser.ps1 Split-BashTopLevel/Get-CommandViews/Test-IsPowerShellCmdletName
#         + test-cases.domain.xml.
#   1b  : Invoke-ClassifyEngine + New-ResolveContext + Resolve-Command -Ctx source
#         scan + test-cases.stdin-gate.xml.
#   1c  : _memberNameAllowlist + _deniedEnvVarRegex + Test-AwkSedSafety +
#         test-cases.ps-safety.xml + test-cases.wrappers.xml.
#   2   : ConfigLoader new schema (_compiledRegexes, _cliToolsParameterLookup,
#         ConfiguredCliHeads) + bad configs + precedence + cli-tools/legacy/ps-only XML.
#   3   : src/py_ast_check.py unittest + safe_expressions.python validation +
#         $script:PyAstCheckOverride seam + python/cwd/trusted/bounds XML.
#
# PYTHON CHECKER MOCK SEAM CONTRACT (used by the Slice 3 unit checks below):
#   $script:PyAstCheckOverride is $null (normal) or a [hashtable] with:
#     Mode = 'Safe' | 'Unsafe' | 'Timeout' | 'MalformedJson' | 'MissingPython' | 'SyntaxError'
#     Offense = '<text>'   (used when Mode = 'Unsafe')
#     Log = [System.Collections.ArrayList]  (optional: each request JSON is appended)
#   The hook reads it INSTEAD of spawning py_ast_check.py. Mode mapping:
#     Safe -> {"parse_ok":true,"safe":true} -> allow, tier read_only
#     Unsafe -> {"parse_ok":true,"safe":false,"offense":Offense} -> ask, tier modifying
#     Timeout / MalformedJson / MissingPython / SyntaxError -> ask, tier unclassified
#
# NOTE: keep this file pure ASCII - powershell.exe 5.1 misreads UTF-8 punctuation.
# =============================================================================

param(
    [string]$Slice = ""
)

$ErrorActionPreference = "Stop"

$fixtureDir = $PSScriptRoot
$repoRoot = Split-Path (Split-Path (Split-Path $fixtureDir -Parent) -Parent) -Parent
$srcDir = Join-Path $repoRoot 'src'
$runner = Join-Path $srcDir 'TestRunner.ps1'
$ps51Exe = 'powershell.exe'
$pwsh7Exe = $null
$pwshCmd = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($pwshCmd) { $pwsh7Exe = $pwshCmd.Source }

# Mirror TestRunner dot-source order so unit checks exercise the real engine.
. (Join-Path $srcDir 'ConfigLoader.ps1')
. (Join-Path $srcDir 'Parser.ps1')
. (Join-Path $srcDir 'Resolver.ps1')
. (Join-Path $srcDir 'HookAdapter.ps1')
. (Join-Path $srcDir 'Classifier.ps1')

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

function Invoke-TestRunnerProcess {
    param(
        [string]$Exe,
        [string]$XmlPath,
        [string]$ConfigPath,
        [string]$Cwd,
        [string[]]$ExtraArgs = @()
    )
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $runner, '-XmlPath', $XmlPath, '-ConfigPath', $ConfigPath)
    if ($Cwd) { $a += @('-Cwd', $Cwd) }
    if ($ExtraArgs.Count -gt 0) { $a += $ExtraArgs }
    $out = & $Exe @a 2>&1 | Out-String
    $code = $LASTEXITCODE
    $o = [PSCustomObject]@{
        Exe = $Exe; ExitCode = $code; Output = $out
        Total = 0; Passed = 0; Failed = 0; Parsed = $false
    }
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

function Invoke-XmlSuiteCheck {
    param([string]$Name, [string]$Exe, [string]$XmlPath, [string]$ConfigPath, [string]$Cwd)
    $r = Invoke-TestRunnerProcess -Exe $Exe -XmlPath $XmlPath -ConfigPath $ConfigPath -Cwd $Cwd
    if (-not $r.Parsed) {
        $tail = $r.Output
        if ($tail.Length -gt 900) { $tail = $tail.Substring($tail.Length - 900) }
        Record-Result $false $Name ("could not parse TestRunner summary (exit=" + $r.ExitCode + "). Output tail: " + ($tail -replace "`r?`n", ' | '))
        return
    }
    if ($r.Failed -gt 0) {
        $names = @(Get-FailedNames -Output $r.Output)
        Record-Result $false $Name ((("" + $r.Failed + "/" + $r.Total + " XML cases failed: ") + ($names -join '; ')))
    }
    else {
        Record-Result $true $Name ((("" + $r.Passed + "/" + $r.Total + " XML cases passed")))
    }
}

function Test-FunctionDefinedInFile {
    param([string]$Path, [string]$FuncName)
    if (-not (Test-Path $Path)) { return $false }
    $t = Get-Content -Path $Path -Raw
    return [bool]($t -match ('(?m)^\s*function\s+' + [regex]::Escape($FuncName) + '\b'))
}

function Invoke-ClassifyCommand {
    param($Config, [string]$Command, [string]$ToolName = 'Bash')
    $raw = [PSCustomObject]@{
        tool_name = $ToolName
        tool_input = [PSCustomObject]@{ command = $Command }
    }
    return Invoke-Classify -RawInput $raw -IDE 'ClaudeCode' -Config $Config
}

function Get-TierHit {
    param($Result, [string]$Tier)
    foreach ($sr in @($Result.SubResults)) {
        if ("$($sr.Tier)" -eq $Tier) { return $true }
    }
    return $false
}

function Get-PythonExe {
    $names = @('python', 'python3', 'py')
    foreach ($n in $names) {
        $cmds = @(Get-Command $n -CommandType Application -All -ErrorAction SilentlyContinue)
        foreach ($c in $cmds) {
            $src = $null
            if ($c.Source) { $src = $c.Source } elseif ($c.Path) { $src = $c.Path }
            if (-not $src) { continue }
            if ($src -like '*WindowsApps*') { continue }
            if (-not (Test-Path $src)) { continue }
            $item = Get-Item $src -ErrorAction SilentlyContinue
            if ($null -eq $item -or $item.Length -le 0) { continue }
            return $src
        }
    }
    return $null
}

function Expand-TemplateXml {
    param([string]$TemplatePath, [string]$OutPath, [hashtable]$Replacements)
    $t = Get-Content -Path $TemplatePath -Raw -Encoding UTF8
    foreach ($k in $Replacements.Keys) {
        $t = $t.Replace($k, [string]$Replacements[$k])
    }
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($OutPath, $t, $enc)
}

function Test-ResolveCommandCtxForwarding {
    param([string]$Path)
    $violations = @()
    if (-not (Test-Path $Path)) { return @("missing file: " + $Path) }
    $lines = @(Get-Content -Path $Path)
    $callPattern = 'Resolve-Command\s+-Command\b'
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($line -match '^\s*#') { continue }
        if ($line -match 'function\s+Resolve-Command\b') { continue }
        if ($line -match 'Resolve-Command\s+-Command\s+"Get-Process"\s+-Domain') { continue }
        if ($line -notmatch $callPattern) { continue }
        $chunk = $line
        $j = $i
        while ($true) {
            $open = ([regex]::Matches($chunk, '\(')).Count
            $close = ([regex]::Matches($chunk, '\)')).Count
            $needsCont = ($chunk.TrimEnd().EndsWith('`')) -or ($open -gt $close)
            if (-not $needsCont) { break }
            if ($j -ge ($lines.Count - 1)) { break }
            if (($j - $i) -gt 12) { break }
            $j++
            $chunk = $chunk + "`n" + $lines[$j]
        }
        if ($chunk -notmatch '-Ctx\b') {
            $violations += ("line " + ($i + 1) + ": " + $line.Trim())
        }
    }
    return $violations
}

# -----------------------------------------------------------------------------
# Temp directories (clean CWD + empty csv\ namespace dir, shadow CWD)
# -----------------------------------------------------------------------------
$workRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("pretoolhook-ast-cli-python-" + $PID)
if (Test-Path $workRoot) { Remove-Item $workRoot -Recurse -Force }
$cleanCwd = Join-Path $workRoot 'clean'
$shadowCwd = Join-Path $workRoot 'shadow'
$genDir = Join-Path $workRoot 'generated'
[void](New-Item -ItemType Directory -Path $cleanCwd -Force)
[void](New-Item -ItemType Directory -Path (Join-Path $cleanCwd 'csv') -Force)   # namespace dir without __init__
[void](New-Item -ItemType Directory -Path $shadowCwd -Force)
[void](New-Item -ItemType Directory -Path (Join-Path $shadowCwd 'json') -Force)
[void](New-Item -ItemType Directory -Path $genDir -Force)
[System.IO.File]::WriteAllText((Join-Path $shadowCwd 'enum.py'), "x = 1`n", (New-Object System.Text.UTF8Encoding($false)))
[System.IO.File]::WriteAllBytes((Join-Path $shadowCwd 're.cp313-win_amd64.pyd'), [byte[]]@(0))
[System.IO.File]::WriteAllText((Join-Path $shadowCwd 'json\__init__.py'), "x = 1`n", (New-Object System.Text.UTF8Encoding($false)))

$pyExe = Get-PythonExe

$xmlDomain    = Join-Path $fixtureDir 'test-cases.domain.xml'
$xmlPsSafety  = Join-Path $fixtureDir 'test-cases.ps-safety.xml'
$xmlGate      = Join-Path $fixtureDir 'test-cases.stdin-gate.xml'
$xmlWrappers  = Join-Path $fixtureDir 'test-cases.wrappers.xml'
$xmlPython    = Join-Path $fixtureDir 'test-cases.python.xml'
$xmlPyCwd     = Join-Path $fixtureDir 'test-cases.python-cwd.xml'
$xmlCliTools  = Join-Path $fixtureDir 'test-cases.cli-tools.xml'
$xmlLegacy    = Join-Path $fixtureDir 'test-cases.legacy.xml'
$xmlPsOnly    = Join-Path $fixtureDir 'test-cases.ps-only.xml'
$xmlMeta      = Join-Path $fixtureDir 'meta-runner-checks.xml'

$cfgMain      = Join-Path $fixtureDir 'config.json'
$cfgCliTools  = Join-Path $fixtureDir 'config.cli-tools.json'
$cfgTrustedPy = Join-Path $fixtureDir 'config.trusted-py.json'
$cfgLegacy    = Join-Path $fixtureDir 'config.legacy-lowercase.json'
$cfgPsOnly    = Join-Path $fixtureDir 'config.ps-only.json'
$cfgPrec      = Join-Path $fixtureDir 'config.precedence.json'
$cfgMeta      = Join-Path $fixtureDir 'config.meta.json'

$runAll = [string]::IsNullOrEmpty($Slice)

# =============================================================================
# SLICE 0.5 - TestRunner assertion attributes + runtime filtering (meta tests)
# =============================================================================
if ($runAll -or $Slice -eq '0.5') {
    Write-Host ""
    Write-Host "=== Slice 0.5: TestRunner attribute meta-tests ===" -ForegroundColor Cyan

    $metaPs51 = Invoke-TestRunnerProcess -Exe $ps51Exe -XmlPath $xmlMeta -ConfigPath $cfgMeta -Cwd $cleanCwd
    $okPs51Counts = ($metaPs51.Parsed -and $metaPs51.Total -eq 10 -and $metaPs51.Passed -eq 5 -and $metaPs51.Failed -eq 5)
    Record-Result $okPs51Counts 'META-ps51-counts' ("expected Total=10 Passed=5 Failed=5 under powershell.exe; got Parsed=" + $metaPs51.Parsed + " Total=" + $metaPs51.Total + " Passed=" + $metaPs51.Passed + " Failed=" + $metaPs51.Failed)
    if ($metaPs51.Parsed) {
        $names51 = @(Get-FailedNames -Output $metaPs51.Output)
        $joined51 = ($names51 -join ' | ')
        $okNames51 = ($joined51 -like '*META-02*') -and ($joined51 -like '*META-04*') -and ($joined51 -like '*META-06*') -and ($joined51 -like '*META-08*') -and ($joined51 -like '*META-10*') -and ($joined51 -notlike '*META-11*')
        Record-Result $okNames51 'META-ps51-failed-set' ("must fail 02,04,06,08,10 and NOT 11; got: " + $joined51)
    }
    else {
        Record-Result $false 'META-ps51-failed-set' 'runner output unparseable'
    }

    if ($pwsh7Exe) {
        $metaPwsh = Invoke-TestRunnerProcess -Exe $pwsh7Exe -XmlPath $xmlMeta -ConfigPath $cfgMeta -Cwd $cleanCwd
        $okPwshCounts = ($metaPwsh.Parsed -and $metaPwsh.Total -eq 10 -and $metaPwsh.Passed -eq 5 -and $metaPwsh.Failed -eq 5)
        Record-Result $okPwshCounts 'META-pwsh7-counts' ("expected Total=10 Passed=5 Failed=5 under pwsh 7; got Parsed=" + $metaPwsh.Parsed + " Total=" + $metaPwsh.Total + " Passed=" + $metaPwsh.Passed + " Failed=" + $metaPwsh.Failed)
        if ($metaPwsh.Parsed) {
            $names7 = @(Get-FailedNames -Output $metaPwsh.Output)
            $joined7 = ($names7 -join ' | ')
            $okNames7 = ($joined7 -like '*META-02*') -and ($joined7 -like '*META-04*') -and ($joined7 -like '*META-06*') -and ($joined7 -like '*META-08*') -and ($joined7 -like '*META-11*') -and ($joined7 -notlike '*META-10*')
            Record-Result $okNames7 'META-pwsh7-failed-set' ("must fail 02,04,06,08,11 and NOT 10; got: " + $joined7)
        }
        else {
            Record-Result $false 'META-pwsh7-failed-set' 'runner output unparseable'
        }
    }
    else {
        Record-Result $false 'META-pwsh7-counts' 'pwsh 7 executable not found - cannot run dual-runtime meta checks'
        Record-Result $false 'META-pwsh7-failed-set' 'pwsh 7 executable not found'
    }
}

# =============================================================================
# SLICE 1a - dual-view tokenization & domain routing
# =============================================================================
if ($runAll -or $Slice -eq '1a') {
    Write-Host ""
    Write-Host "=== Slice 1a: dual-view tokenization & domain routing ===" -ForegroundColor Cyan
    $parserPath = Join-Path $srcDir 'Parser.ps1'
    Record-Result (Test-FunctionDefinedInFile -Path $parserPath -FuncName 'Split-BashTopLevel') 'SRC-1a-Split-BashTopLevel' 'Parser.ps1 must define Split-BashTopLevel'
    Record-Result (Test-FunctionDefinedInFile -Path $parserPath -FuncName 'Get-CommandViews') 'SRC-1a-Get-CommandViews' 'Parser.ps1 must define Get-CommandViews'
    Record-Result (Test-FunctionDefinedInFile -Path $parserPath -FuncName 'Test-IsPowerShellCmdletName') 'SRC-1a-Test-IsPowerShellCmdletName' 'Parser.ps1 must define Test-IsPowerShellCmdletName'
    $parserText = ''
    if (Test-Path $parserPath) { $parserText = Get-Content -Path $parserPath -Raw }
    Record-Result ([bool]($parserText -match '\$script:StandardPsVerbs')) 'SRC-1a-StandardPsVerbs' 'Parser.ps1 must declare $script:StandardPsVerbs (104-entry frozen verb set)'

    Invoke-XmlSuiteCheck 'XML-1a-domain-powershell51' $ps51Exe $xmlDomain $cfgMain $cleanCwd
    if ($pwsh7Exe) { Invoke-XmlSuiteCheck 'XML-1a-domain-pwsh7' $pwsh7Exe $xmlDomain $cfgMain $cleanCwd }
    else { Record-Result $false 'XML-1a-domain-pwsh7' 'pwsh 7 executable not found' }
}

# =============================================================================
# SLICE 1b - Invoke-ClassifyEngine + $Ctx at Step 0a + all-stdin gate
# =============================================================================
if ($runAll -or $Slice -eq '1b') {
    Write-Host ""
    Write-Host "=== Slice 1b: Invoke-ClassifyEngine, `$Ctx forwarding, stdin gate ===" -ForegroundColor Cyan
    $resolverPath = Join-Path $srcDir 'Resolver.ps1'
    $classifierPath = Join-Path $srcDir 'Classifier.ps1'
    Record-Result (Test-FunctionDefinedInFile -Path $classifierPath -FuncName 'Invoke-ClassifyEngine') 'SRC-1b-Invoke-ClassifyEngine' 'Classifier.ps1 must define Invoke-ClassifyEngine'
    Record-Result (Test-FunctionDefinedInFile -Path $resolverPath -FuncName 'New-ResolveContext') 'SRC-1b-New-ResolveContext' 'Resolver.ps1 must define New-ResolveContext'
    Record-Result (Test-FunctionDefinedInFile -Path $resolverPath -FuncName 'Expand-CommandWrapper') 'SRC-1b-Expand-CommandWrapper' 'Resolver.ps1 must define Expand-CommandWrapper'

    $ctxViolations = @(Test-ResolveCommandCtxForwarding -Path $resolverPath)
    $ctxOk = ($ctxViolations.Count -eq 0)
    Record-Result $ctxOk 'SRC-1b-Ctx-forwarding-scan' ("every Resolve-Command invocation in Resolver.ps1 must forward -Ctx; violations: " + ($ctxViolations -join ' ; '))

    Invoke-XmlSuiteCheck 'XML-1b-stdin-gate-powershell51' $ps51Exe $xmlGate $cfgMain $cleanCwd
    if ($pwsh7Exe) { Invoke-XmlSuiteCheck 'XML-1b-stdin-gate-pwsh7' $pwsh7Exe $xmlGate $cfgMain $cleanCwd }
    else { Record-Result $false 'XML-1b-stdin-gate-pwsh7' 'pwsh 7 executable not found' }
}

# =============================================================================
# SLICE 1c - Test-SafeAst, ForEach binder, wrappers/awk/sed, provider gate, env
# =============================================================================
if ($runAll -or $Slice -eq '1c') {
    Write-Host ""
    Write-Host "=== Slice 1c: PS safety, proxies, wrappers, awk/sed, provider, env ===" -ForegroundColor Cyan
    $resolverPath = Join-Path $srcDir 'Resolver.ps1'
    Record-Result (Test-FunctionDefinedInFile -Path $resolverPath -FuncName 'Test-AwkSedSafety') 'SRC-1c-Test-AwkSedSafety' 'Resolver.ps1 must define Test-AwkSedSafety'

    # Config compile checks (member_name_allowlist + denied_env_vars_regex)
    try {
        $cfg1c = Load-Config -Path $cfgMain
        $hasMember = $null -ne $cfg1c.PSObject.Properties['_memberNameAllowlist']
        $memberHasName = $false
        if ($hasMember -and $null -ne $cfg1c._memberNameAllowlist) { $memberHasName = $cfg1c._memberNameAllowlist.Contains('name') }
        Record-Result ($hasMember -and $memberHasName) 'CFG-1c-memberNameAllowlist' 'config._memberNameAllowlist (OrdinalIgnoreCase) must exist and contain Name'

        $deniedProps = $null -ne $cfg1c.PSObject.Properties['_deniedEnvVarRegex']
        $deniedPatterns = @()
        if ($deniedProps) { $deniedPatterns = @($cfg1c._deniedEnvVarRegex) }
        $scriptDeniedOk = ($null -ne (Get-Variable -Name 'DeniedEnvVarRegex' -Scope Script -ErrorAction SilentlyContinue))

        $mustMatch = @(
            'PATH', 'PATHEXT', 'PSModulePath', 'PYTHONPATH', 'PYTHONUSERBASE', 'PYTHONWARNINGS',
            'LD_PRELOAD', 'NODE_OPTIONS', 'GIT_PAGER', 'GIT_CONFIG_COUNT', 'GIT_CONFIG_KEY_0',
            'GIT_CONFIG_VALUE_0', 'GIT_CONFIG_PARAMETERS', 'HOME', 'USERPROFILE', 'APPDATA',
            'LOCALAPPDATA', 'XDG_CONFIG_HOME', 'KUBECONFIG', 'AWS_CONFIG_FILE', 'DOCKER_CONFIG',
            'TF_CLI_CONFIG_FILE', 'NPM_CONFIG_SCRIPT_SHELL', 'CURL_HOME', 'WGETRC', 'MY_FORBIDDEN_VAR'
        )
        $missed = @()
        foreach ($n in $mustMatch) {
            $hit = $false
            foreach ($re in $deniedPatterns) { if ($re.IsMatch($n)) { $hit = $true; break } }
            if (-not $hit) { $missed += $n }
        }
        Record-Result ($deniedProps -and $scriptDeniedOk -and $missed.Count -eq 0) 'CFG-1c-deniedEnvVarRegex' ("_deniedEnvVarRegex + `$script:DeniedEnvVarRegex must exist and match all denied vars; missed: " + ($missed -join ', ') + "; scriptVar=" + $scriptDeniedOk)

        $benign = @('PYTHONDONTWRITEBYTECODE', 'FOO', 'LC_ALL', 'MY_VAR')
        $falsePos = @()
        foreach ($n in $benign) {
            foreach ($re in $deniedPatterns) { if ($re.IsMatch($n)) { $falsePos += $n; break } }
        }
        Record-Result ($deniedProps -and $falsePos.Count -eq 0) 'CFG-1c-deniedEnvVarRegex-benign' ("benign vars must not match: " + ($falsePos -join ', ') + "; deniedRegexPresent=" + $deniedProps)
    }
    catch {
        Record-Result $false 'CFG-1c-memberNameAllowlist' ("Load-Config failed: " + $_.Exception.Message)
        Record-Result $false 'CFG-1c-deniedEnvVarRegex' 'skipped: Load-Config failed'
        Record-Result $false 'CFG-1c-deniedEnvVarRegex-benign' 'skipped: Load-Config failed'
    }

    # denied_env_vars_regex validation: unanchored user entry must throw
    $threw = $false
    try { $null = Load-Config -Path (Join-Path $fixtureDir 'config.bad-denied-env-unanchored.json') }
    catch { $threw = $true }
    Record-Result $threw 'CFG-1c-bad-denied-env-unanchored' 'unanchored safe_expressions.denied_env_vars_regex entry must throw at load'

    Invoke-XmlSuiteCheck 'XML-1c-ps-safety-powershell51' $ps51Exe $xmlPsSafety $cfgMain $cleanCwd
    Invoke-XmlSuiteCheck 'XML-1c-wrappers-powershell51' $ps51Exe $xmlWrappers $cfgMain $cleanCwd
    if ($pwsh7Exe) {
        Invoke-XmlSuiteCheck 'XML-1c-ps-safety-pwsh7' $pwsh7Exe $xmlPsSafety $cfgMain $cleanCwd
        Invoke-XmlSuiteCheck 'XML-1c-wrappers-pwsh7' $pwsh7Exe $xmlWrappers $cfgMain $cleanCwd
    }
    else {
        Record-Result $false 'XML-1c-ps-safety-pwsh7' 'pwsh 7 executable not found'
        Record-Result $false 'XML-1c-wrappers-pwsh7' 'pwsh 7 executable not found'
    }
}

# =============================================================================
# SLICE 2 - CLI_Tools, regex_outside, position=global, legacy fixtures
# =============================================================================
if ($runAll -or $Slice -eq '2') {
    Write-Host ""
    Write-Host "=== Slice 2: CLI_Tools, global-scoped git, legacy fixtures ===" -ForegroundColor Cyan

    try {
        $cfg2 = Load-Config -Path $cfgCliTools
        $hasLookup = $null -ne $cfg2.PSObject.Properties['_cliToolsParameterLookup']
        $lookupOk = $false
        if ($hasLookup -and $null -ne $cfg2._cliToolsParameterLookup) {
            $lookupOk = ($cfg2._cliToolsParameterLookup.ContainsKey('git') -and $cfg2._cliToolsParameterLookup.ContainsKey('curl') -and $cfg2._cliToolsParameterLookup.ContainsKey('python'))
        }
        Record-Result ($hasLookup -and $lookupOk) 'CFG-2-cliToolsParameterLookup' 'config._cliToolsParameterLookup must exist and map git/curl/python'

        $headsVar = Get-Variable -Name 'ConfiguredCliHeads' -Scope Script -ErrorAction SilentlyContinue
        $headsOk = $false
        if ($null -ne $headsVar -and $null -ne $headsVar.Value) {
            $h = $headsVar.Value
            $headsOk = ($h.Contains('git') -and $h.Contains('docker') -and $h.Contains('ssh-keyscan') -and $h.Contains('python'))
        }
        Record-Result $headsOk 'CFG-2-ConfiguredCliHeads' '$script:ConfiguredCliHeads must contain git/docker/ssh-keyscan/python'

        $gitEntry = $cfg2.commands.CLI_Tools.parameter_commands.git
        $gvf = @($gitEntry.global_value_flags)
        $execPathOmitted = ($gvf -notcontains '--exec-path')
        Record-Result $execPathOmitted 'CFG-2-git-exec-path-omitted' ('git.global_value_flags must omit --exec-path; got: ' + ($gvf -join ','))

        $outerRule = $null
        foreach ($rule in $gitEntry.rules) {
            if ("$($rule.param -join ',')" -eq '-c,--config-env') { $outerRule = $rule; break }
        }
        $compiledOk = $false
        if ($null -ne $outerRule -and $outerRule.PSObject.Properties['_compiledRegexes']) {
            $compiledOk = (@($outerRule._compiledRegexes).Count -ge 1)
        }
        Record-Result $compiledOk 'CFG-2-regex_outside-compiled' 'regex/regex_outside rule must carry pre-compiled _compiledRegexes'
    }
    catch {
        Record-Result $false 'CFG-2-cliToolsParameterLookup' ('Load-Config(config.cli-tools.json) failed: ' + $_.Exception.Message)
        Record-Result $false 'CFG-2-ConfiguredCliHeads' 'skipped: config load failed'
        Record-Result $false 'CFG-2-git-exec-path-omitted' 'skipped: config load failed'
        Record-Result $false 'CFG-2-regex_outside-compiled' 'skipped: config load failed'
    }

    $badConfigs = @(
        @{ Name = 'CFG-2-bad-match'; File = 'config.bad-match.json'; Why = 'parameter rule match=bogus must throw' },
        @{ Name = 'CFG-2-bad-regex-no-values'; File = 'config.bad-regex-no-values.json'; Why = 'match=regex without values must throw' },
        @{ Name = 'CFG-2-bad-position'; File = 'config.bad-position.json'; Why = 'position=bogus must throw' },
        @{ Name = 'CFG-2-bad-regex-invalid'; File = 'config.bad-regex-invalid.json'; Why = 'invalid regex value must throw' }
    )
    foreach ($bc in $badConfigs) {
        $threw = $false
        try { $null = Load-Config -Path (Join-Path $fixtureDir $bc.File) }
        catch { $threw = $true }
        Record-Result $threw $bc.Name ($bc.Why + ' at load time')
    }

    # Precedence: read_only (CLI_Tools + Linux) > strictness_gated (both) > modifying (both)
    try {
        $cfgP = Load-Config -Path $cfgPrec
        $cfgP.global_modifying_strictness = 'normal'
        $normalCases = @(
            @('preca list x', 'allow', 'read_only'),
            @('precb go x', 'allow', 'strictness_gated'),
            @('precc go x', 'allow', 'read_only'),
            @('precd go x', 'allow', 'strictness_gated'),
            @('prece go x', 'allow', 'read_only'),
            @('precf go x', 'allow', 'read_only')
        )
        foreach ($nc in $normalCases) {
            $r = Invoke-ClassifyCommand -Config $cfgP -Command $nc[0]
            $ok = ($r.Decision -eq $nc[1]) -and (Get-TierHit -Result $r -Tier $nc[2])
            Record-Result $ok ('PREC-normal-' + ($nc[0] -replace ' ', '-')) ("expected " + $nc[1] + " with tier " + $nc[2] + "; got " + $r.Decision + " / " + ((@($r.SubResults | ForEach-Object { $_.Tier })) -join ','))
        }
        $cfgP2 = Load-Config -Path $cfgPrec
        $cfgP2.global_modifying_strictness = 'strict'
        $strictCases = @(
            @('preca list x', 'allow', 'read_only'),
            @('precb go x', 'ask', 'strictness_gated'),
            @('precc go x', 'allow', 'read_only'),
            @('precd go x', 'ask', 'strictness_gated'),
            @('prece go x', 'allow', 'read_only'),
            @('precf go x', 'allow', 'read_only')
        )
        foreach ($sc in $strictCases) {
            $r = Invoke-ClassifyCommand -Config $cfgP2 -Command $sc[0]
            $ok = ($r.Decision -eq $sc[1]) -and (Get-TierHit -Result $r -Tier $sc[2])
            Record-Result $ok ('PREC-strict-' + ($sc[0] -replace ' ', '-')) ("expected " + $sc[1] + " with tier " + $sc[2] + "; got " + $r.Decision + " / " + ((@($r.SubResults | ForEach-Object { $_.Tier })) -join ','))
        }
    }
    catch {
        Record-Result $false 'PREC-load' ('failed: ' + $_.Exception.Message)
    }

    Invoke-XmlSuiteCheck 'XML-2-cli-tools-powershell51' $ps51Exe $xmlCliTools $cfgCliTools $cleanCwd
    if ($pwsh7Exe) { Invoke-XmlSuiteCheck 'XML-2-cli-tools-pwsh7' $pwsh7Exe $xmlCliTools $cfgCliTools $cleanCwd }
    else { Record-Result $false 'XML-2-cli-tools-pwsh7' 'pwsh 7 executable not found' }
    Invoke-XmlSuiteCheck 'XML-2-legacy-powershell51' $ps51Exe $xmlLegacy $cfgLegacy $cleanCwd
    Invoke-XmlSuiteCheck 'XML-2-ps-only-powershell51' $ps51Exe $xmlPsOnly $cfgPsOnly $cleanCwd
}

# =============================================================================
# SLICE 3 - py_ast_check.py, safe_expressions.python, override seam, python XML
# =============================================================================
if ($runAll -or $Slice -eq '3') {
    Write-Host ""
    Write-Host "=== Slice 3: inline Python AST certification ===" -ForegroundColor Cyan

    $checkerPath = Join-Path $srcDir 'py_ast_check.py'
    Record-Result (Test-Path $checkerPath) 'SRC-3-py_ast_check-exists' 'src/py_ast_check.py must exist'

    $testPyPath = Join-Path $fixtureDir 'test_py_ast_check.py'
    if ($pyExe) {
        $pyOut = & $pyExe -I -B $testPyPath 2>&1 | Out-String
        $pyCode = $LASTEXITCODE
        $tail = $pyOut
        if ($tail.Length -gt 1200) { $tail = $tail.Substring($tail.Length - 1200) }
        Record-Result ($pyCode -eq 0) 'PY-3-unittest' ("python -I -B test_py_ast_check.py exited " + $pyCode + "; tail: " + ($tail -replace "`r?`n", ' | '))
    }
    else {
        Record-Result $false 'PY-3-unittest' 'no usable python executable found on PATH'
    }

    # Config: safe_expressions.python validation/compile
    try {
        $cfg3 = Load-Config -Path $cfgMain
        $sp = $null
        if ($cfg3._compiled -and $cfg3._compiled.PSObject.Properties['safePython']) { $sp = $cfg3._compiled.safePython }
        $spOk = $false
        $detail = 'safePython compiled object missing'
        if ($null -ne $sp) {
            $tOk = ("$($sp.TimeoutMs)" -eq '1500')
            $bOk = ("$($sp.MaxCodeBytes)" -eq '32768')
            $mOk = ("$($sp.MaxChecksPerCommand)" -eq '4')
            $rOk = ($sp.RequireIsolated -eq $false)
            $chkPath = "$($sp.CheckerExecutablePath)"
            $pOk = (-not [string]::IsNullOrEmpty($chkPath)) -and (Test-Path $chkPath)
            $spOk = ($tOk -and $bOk -and $mOk -and $rOk -and $pOk)
            $detail = ("TimeoutMs=" + $sp.TimeoutMs + " MaxCodeBytes=" + $sp.MaxCodeBytes + " MaxChecksPerCommand=" + $sp.MaxChecksPerCommand + " RequireIsolated=" + $sp.RequireIsolated + " CheckerExecutablePath=" + $chkPath)
        }
        Record-Result $spOk 'CFG-3-safePython' $detail
    }
    catch {
        Record-Result $false 'CFG-3-safePython' ('Load-Config failed: ' + $_.Exception.Message)
    }

    $badPyConfigs = @(
        @{ Name = 'CFG-3-bad-trusted-unanchored'; File = 'config.bad-trusted-unanchored.json'; Why = 'unanchored trusted_interpreters regex must throw' },
        @{ Name = 'CFG-3-bad-trusted-unc'; File = 'config.bad-trusted-unc.json'; Why = 'UNC python executable must throw' },
        @{ Name = 'CFG-3-bad-allowed-calls-star'; File = 'config.bad-allowed-calls-star.json'; Why = 'wildcard allowed_calls_extra must throw' },
        @{ Name = 'CFG-3-bad-timeout-low'; File = 'config.bad-timeout-low.json'; Why = 'timeout_ms < 50 must throw' },
        @{ Name = 'CFG-3-bad-max-checks-zero'; File = 'config.bad-max-checks-zero.json'; Why = 'max_checks_per_command < 1 must throw' }
    )
    foreach ($bc in $badPyConfigs) {
        $threw = $false
        try { $null = Load-Config -Path (Join-Path $fixtureDir $bc.File) }
        catch { $threw = $true }
        Record-Result $threw $bc.Name ($bc.Why + ' at load time')
    }

    # $script:PyAstCheckOverride seam checks
    function Invoke-WithPyOverride {
        param($Config, $Override, [string]$Command)
        $script:PyAstCheckOverride = $Override
        try {
            return Invoke-ClassifyCommand -Config $Config -Command $Command
        }
        finally {
            $script:PyAstCheckOverride = $null
        }
    }

    try {
        $cfgOv = Load-Config -Path $cfgMain

        $r = Invoke-WithPyOverride -Config $cfgOv -Override @{ Mode = 'Safe' } -Command "python -c 'print(1)'"
        Record-Result (($r.Decision -eq 'allow') -and (Get-TierHit -Result $r -Tier 'read_only')) 'PY-3-override-Safe' ("expected allow/read_only; got " + $r.Decision + " / " + ((@($r.SubResults | ForEach-Object { $_.Tier })) -join ',') + " / " + $r.Reason)

        $r = Invoke-WithPyOverride -Config $cfgOv -Override @{ Mode = 'Unsafe'; Offense = 'os.system at line 1' } -Command "python -c 'print(1)'"
        Record-Result (($r.Decision -eq 'ask') -and (Get-TierHit -Result $r -Tier 'modifying')) 'PY-3-override-Unsafe' ("expected ask/modifying; got " + $r.Decision + " / " + ((@($r.SubResults | ForEach-Object { $_.Tier })) -join ',') + " / " + $r.Reason)

        foreach ($mode in @('Timeout', 'MalformedJson', 'MissingPython', 'SyntaxError')) {
            $r = Invoke-WithPyOverride -Config $cfgOv -Override @{ Mode = $mode } -Command "python -c 'print(1)'"
            $notUnknown = ($r.Reason -notlike '*unknown command*')
            Record-Result (($r.Decision -eq 'ask') -and (Get-TierHit -Result $r -Tier 'unclassified') -and $notUnknown) ('PY-3-override-' + $mode) ("expected ask/unclassified from the python hook (not unknown command); got " + $r.Decision + " / " + ((@($r.SubResults | ForEach-Object { $_.Tier })) -join ',') + " / " + $r.Reason)
        }
    }
    catch {
        Record-Result $false 'PY-3-override' ('override checks failed: ' + $_.Exception.Message)
    }

    Invoke-XmlSuiteCheck 'XML-3-python-powershell51' $ps51Exe $xmlPython $cfgMain $cleanCwd
    if ($pwsh7Exe) { Invoke-XmlSuiteCheck 'XML-3-python-pwsh7' $pwsh7Exe $xmlPython $cfgMain $cleanCwd }
    else { Record-Result $false 'XML-3-python-pwsh7' 'pwsh 7 executable not found' }
    Invoke-XmlSuiteCheck 'XML-3-python-cwd-powershell51' $ps51Exe $xmlPyCwd $cfgMain $shadowCwd
    if ($pwsh7Exe) { Invoke-XmlSuiteCheck 'XML-3-python-cwd-pwsh7' $pwsh7Exe $xmlPyCwd $cfgMain $shadowCwd }
    else { Record-Result $false 'XML-3-python-cwd-pwsh7' 'pwsh 7 executable not found' }

    if (-not $pyExe) {
        Record-Result $false 'XML-3-python-trusted' 'no usable python executable found on PATH'
        Record-Result $false 'XML-3-python-bounds' 'no usable python executable found on PATH'
    }
    else {
        $pyAbs = (Get-Item $pyExe).FullName
        $trustedXml = Join-Path $genDir 'test-cases.python-trusted.generated.xml'
        Expand-TemplateXml -TemplatePath (Join-Path $fixtureDir 'test-cases.python-trusted.xml.tpl') -OutPath $trustedXml -Replacements @{ '{{PYTHON_ABS}}' = $pyAbs }

        $oversize = 'print("' + ('x' * 33000) + '")'
        $small = 'print("' + ('y' * 980) + '")'
        $boundsXml = Join-Path $genDir 'test-cases.python-bounds.generated.xml'
        Expand-TemplateXml -TemplatePath (Join-Path $fixtureDir 'test-cases.python-bounds.xml.tpl') -OutPath $boundsXml -Replacements @{ '{{OVERSIZE_CODE}}' = $oversize; '{{SMALL_CODE}}' = $small }

        Invoke-XmlSuiteCheck 'XML-3-python-trusted-powershell51' $ps51Exe $trustedXml $cfgTrustedPy $cleanCwd
        if ($pwsh7Exe) { Invoke-XmlSuiteCheck 'XML-3-python-trusted-pwsh7' $pwsh7Exe $trustedXml $cfgTrustedPy $cleanCwd }
        else { Record-Result $false 'XML-3-python-trusted-pwsh7' 'pwsh 7 executable not found' }

        Invoke-XmlSuiteCheck 'XML-3-python-bounds-powershell51' $ps51Exe $boundsXml $cfgMain $cleanCwd
        if ($pwsh7Exe) { Invoke-XmlSuiteCheck 'XML-3-python-bounds-pwsh7' $pwsh7Exe $boundsXml $cfgMain $cleanCwd }
        else { Record-Result $false 'XML-3-python-bounds-pwsh7' 'pwsh 7 executable not found' }
    }
}

# -----------------------------------------------------------------------------
# Summary (machine-parseable: Total: N  Passed: N  Failed: N)
# -----------------------------------------------------------------------------
Write-Host ""
Write-Host ("Total: " + $script:total + "  Passed: " + $script:passed + "  Failed: " + $script:failed)
if ($script:failed -gt 0) {
    Write-Host "Failed checks:"
    foreach ($f in $script:failures) {
        Write-Host ("  - " + $f.Name + ": " + $f.Detail)
    }
}

try {
    if (Test-Path $workRoot) { Remove-Item $workRoot -Recurse -Force }
}
catch { }

if ($script:failed -gt 0) { exit 1 }
exit 0
