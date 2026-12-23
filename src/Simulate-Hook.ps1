# Simulate-Hook.ps1 - replay a corpus of commands through the classifier.
#
# Reads one command per line from -CommandsFile (blank lines and lines that
# start with '#' are skipped) and runs each through the full classification
# pipeline, printing "<decision>\t<command>\t<reason>" per line. This is the
# corpus-replay harness used by the S6/S7 release criteria (design 8.10 item 4,
# review M2).
#
# Two switches rewrite a TEMPORARY copy of the config so a Linux corpus can be
# replayed on a Windows PC deterministically, without an environment-variable
# seam in the hook itself:
#   -OuterShell powershell|bash  forces shell_resolution to that shell for every
#                                (os, ide, tool) so Resolve-OuterShell returns it.
#   -DisableLlm                  turns llm_second_opinion (and the third-opinion
#                                pair) off so the replay never calls a gateway.
#
# Usage:
#   pwsh -NoProfile -File src\Simulate-Hook.ps1 -CommandsFile C:\temp\logs\prehook\ssh.txt `
#        -OuterShell powershell -DisableLlm

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$CommandsFile,
    [string]$ConfigPath = '',
    [ValidateSet('', 'powershell', 'bash')][string]$OuterShell = '',
    [switch]$DisableLlm,
    [string]$ToolName = 'run_in_terminal',
    [string]$Ide = 'Copilot',
    [string]$HostOs = ''
)

$ErrorActionPreference = 'Stop'
$srcDir = $PSScriptRoot
if (-not $ConfigPath) { $ConfigPath = Join-Path (Split-Path $srcDir -Parent) 'config.json' }

if (-not (Test-Path -LiteralPath $CommandsFile)) { throw "CommandsFile not found: $CommandsFile" }
if (-not (Test-Path -LiteralPath $ConfigPath)) { throw "ConfigPath not found: $ConfigPath" }

# ---------------------------------------------------------------------------
# Build a temporary config copy with the requested overrides.
# ---------------------------------------------------------------------------
$raw = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json

if ($OuterShell) {
    # Force Resolve-OuterShell to return the requested shell for every host OS.
    $sr = $null
    if ($raw.PSObject.Properties['shell_resolution']) { $sr = $raw.shell_resolution }
    else {
        $sr = [PSCustomObject]@{}
        $raw | Add-Member -MemberType NoteProperty -Name 'shell_resolution' -Value $sr
    }
    $sr | Add-Member -MemberType NoteProperty -Name 'rules' -Value @() -Force
    $sr | Add-Member -MemberType NoteProperty -Name 'default' -Value ([PSCustomObject]@{
        windows = $OuterShell; linux = $OuterShell; macos = $OuterShell
    }) -Force
}

if ($DisableLlm) {
    foreach ($blockName in @('llm_second_opinion', 'llm_third_opinion')) {
        if ($raw.PSObject.Properties[$blockName]) {
            $raw.$blockName | Add-Member -MemberType NoteProperty -Name 'enabled' -Value $false -Force
        }
    }
}

$workDir = Join-Path ([System.IO.Path]::GetTempPath()) ('simulate-hook-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $workDir -Force | Out-Null
$workConfig = Join-Path $workDir 'config.json'
$raw | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $workConfig -Encoding UTF8

# ---------------------------------------------------------------------------
# Load the engine and replay.
# ---------------------------------------------------------------------------
. (Join-Path $srcDir 'ConfigLoader.ps1')
. (Join-Path $srcDir 'Parser.ps1')
. (Join-Path $srcDir 'Resolver.ps1')
. (Join-Path $srcDir 'HookAdapter.ps1')
. (Join-Path $srcDir 'Classifier.ps1')

if ($HostOs) { $script:HostOsOverride = $HostOs }

try {
    $config = Load-Config -Path $workConfig
    $lines = @(Get-Content -LiteralPath $CommandsFile)
    $n = 0
    $allow = 0; $ask = 0
    foreach ($line in $lines) {
        $n++
        if ($null -eq $line) { continue }
        $cmd = "$line".Trim()
        if (-not $cmd -or $cmd.StartsWith('#')) { continue }
        $rawInput = [PSCustomObject]@{
            tool_name      = $ToolName
            hook_event_name = 'PreToolUse'
            tool_input     = [PSCustomObject]@{ command = $cmd }
        }
        try {
            $res = Invoke-Classify -RawInput $rawInput -IDE $Ide -Config $config
            $dec = "$($res.Decision)"
            $reason = "$($res.Reason)"
        }
        catch {
            $dec = 'error'; $reason = $_.Exception.Message
        }
        if ($dec -eq 'allow') { $allow++ } elseif ($dec -eq 'ask') { $ask++ }
        Write-Output ("[$n] $dec`t$cmd`t$reason")
    }
    $llmState = if ($DisableLlm) { 'disabled' } else { 'config' }
    Write-Output ("# replayed lines=$n allow=$allow ask=$ask outer-shell='$OuterShell' llm=$llmState")
}
finally {
    Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
}
