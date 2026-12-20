# =============================================================================
# Dump-AliasTable.ps1 - prints the frozen PowerShell alias table and the
# PowerShell-only alias list as plain lines, for the ps-alias runner's
# cross-runtime parity check (PA-11). Invoked under powershell.exe 5.1 AND pwsh 7;
# both outputs must be byte-identical (design 3.1: "Keep the table identical on
# PS 5.1 and pwsh 7").
#
# Output lines (sorted, one per line):
#   canonical=<alias>=<cmdlet>
#   psonly=<alias>
#   headtoken=<HeadTokenRegex>
# =============================================================================

$ErrorActionPreference = "Stop"

$srcDir = Join-Path (Split-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) -Parent) 'src'
. (Join-Path $srcDir 'ConfigLoader.ps1')
. (Join-Path $srcDir 'Parser.ps1')

foreach ($k in @($script:PsAliasCanonical.Keys | Sort-Object)) {
    Write-Output ("canonical={0}={1}" -f $k, $script:PsAliasCanonical[$k])
}
foreach ($a in @($script:PowerShellOnlyAliases | Sort-Object)) {
    Write-Output ("psonly={0}" -f $a)
}
Write-Output ("headtoken={0}" -f $script:HeadTokenRegex.ToString())
