# Capture-NativeArgv.ps1 - capture the REAL native argument lists for the
# BA-S4 golden cases under Windows PowerShell 5.1 (Legacy) and pwsh 7
# (Standard).  Writes test/config/bash-ast/argv-golden/BA-S4-G0n.json.
#
# Usage (run with pwsh 7; the script spawns BOTH child runtimes itself):
#   pwsh -NoProfile -File test\config\bash-ast\Capture-NativeArgv.ps1
#
# The real command head (ssh/docker) is replaced by the Python argument
# printer.  Native argument passing is a property of the PowerShell host, not
# of the program name, so the printer sees exactly the list the real program
# would receive.  Needs python on PATH (or -PythonPath).

param(
    [string]$PythonPath = ""
)

$ErrorActionPreference = "Stop"

$here = $PSScriptRoot
$printer = Join-Path $here 'Print-Argv.py'
$goldenDir = Join-Path $here 'argv-golden'

if (-not $PythonPath) {
    $cmd = Get-Command python -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd) { throw 'python.exe not found; pass -PythonPath' }
    $PythonPath = $cmd.Source
}
if (-not (Test-Path $printer)) { throw "printer not found: $printer" }

$ps51 = 'powershell.exe'
$pwshCmd = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $pwshCmd) { throw 'pwsh 7 not found - both runtimes are required to capture golden argv lists' }
$pwsh7 = $pwshCmd.Source

$cases = @(
    @{ Id = 'BA-S4-G01'; Cmd = "ssh -i 'C:\my dir\' 'dummy web1 rm -rf /opt/app'" }
    @{ Id = 'BA-S4-G02'; Cmd = "docker '' exec app1 rm -rf /opt/app" }
    @{ Id = 'BA-S4-G03'; Cmd = 'ssh -oProxyCommand=calc.exe web1 uptime' }
    @{ Id = 'BA-S4-G04'; Cmd = 'ssh -o:ProxyCommand="calc.exe" web1 uptime' }
    @{ Id = 'BA-S4-G05'; Cmd = 'ssh -p 2222 web1 head -n 20 /var/log/messages' }
    @{ Id = 'BA-S4-G06'; Cmd = "ssh web1 'echo `"a; rm -rf /opt/app`"'" }
)

if (-not (Test-Path $goldenDir)) { New-Item -Path $goldenDir -ItemType Directory -Force | Out-Null }

function Get-ArgvForRuntime {
    param([string]$Exe, [string]$Expr)
    $raw = @(& $Exe -NoProfile -Command $Expr 2>&1 | ForEach-Object { "$_" })
    $jsonLine = $raw | Where-Object { $_.Trim().StartsWith('[') } | Select-Object -First 1
    if (-not $jsonLine) { throw "no argv JSON captured from $Exe : $raw" }
    return @($jsonLine | ConvertFrom-Json | ForEach-Object { "$_" })
}

foreach ($c in $cases) {
    $line = $c.Cmd
    $idx = $line.IndexOf(' ')
    if ($idx -lt 1) { throw "bad command: $line" }
    $argsPart = $line.Substring($idx + 1)
    $expr = "& '" + $PythonPath + "' '" + $printer + "' " + $argsPart
    $std = Get-ArgvForRuntime -Exe $pwsh7 -Expr $expr
    $leg = Get-ArgvForRuntime -Exe $ps51 -Expr $expr
    $obj = [ordered]@{
        case     = $c.Id
        command  = $c.Cmd
        legacy   = @($leg)
        standard = @($std)
    }
    $path = Join-Path $goldenDir ($c.Id + '.json')
    $obj | ConvertTo-Json -Depth 6 | Set-Content -Path $path -Encoding UTF8
    Write-Host ("captured {0}: legacy={1} args, standard={2} args" -f $c.Id, $leg.Count, $std.Count)
}
