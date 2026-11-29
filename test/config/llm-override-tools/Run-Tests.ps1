# =============================================================================
# Run-Tests.ps1 - T33 wrapper for the normal_override_llm tool-gate pin suite
# =============================================================================
#
# WHAT THIS FILE IS
#   The T33 deliverable of the normal_override_llm design (4.4 / D5): prove the
#   strictness_gated_tool_name gate is UNAFFECTED by the 4th global strictness
#   value. The fixture config pairs global normal_override_llm with
#   tool_name_modifying_strictness strict, so the effective gate is STRICT
#   (Resolve-ToolGate: only global 'strict' forces the gate; a normal-family
#   global defers to the tool value, exactly as 'normal' does). The XML cases
#   are pins of the strict gate's behavior - byte-identical to the
#   global='normal' twin suite in test/config/test-strictness-gate/tool-gate/.
#
# HOW TO RUN
#   From the repo root:
#       pwsh -NoProfile -File test/config/llm-override-tools/Run-Tests.ps1
#   (the wrapper itself shells out to powershell.exe 5.1 for production parity,
#   like the other tool-gate suites). Exit code 0 = all green, 1 = failures.
#
# NOTE: keep this file pure ASCII - powershell.exe 5.1 misreads UTF-8
# punctuation (em-dash etc.) as smart quotes and fails to parse.
# =============================================================================

param()

$ErrorActionPreference = "Stop"

$folder     = $PSScriptRoot
$repoRoot   = Split-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) -Parent
$testRunner = Join-Path $repoRoot 'src\TestRunner.ps1'
$xmlPath    = Join-Path $folder 'test-cases.xml'
$configPath = Join-Path $folder 'config.json'

# TestRunner prints its own "Total:/Passed:/Failed:" summary and exit code;
# forward both (its stdout streams through this wrapper's stdout so
# src/Run-AllTests.ps1 can parse it).
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $testRunner -XmlPath $xmlPath -ConfigPath $configPath
exit $LASTEXITCODE
