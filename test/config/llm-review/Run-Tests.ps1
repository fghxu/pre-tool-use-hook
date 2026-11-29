# =============================================================================
# Run-Tests.ps1 - llm_second_opinion fixture runner
# =============================================================================
#
# WHAT THIS FILE IS
#   The dedicated test suite for the llm_second_opinion feature (the
#   second-opinion LLM cross-check). It is deliberately SEPARATE from the main
#   suites (src/Run-AllTests.ps1, ~1000 cases): this suite runs in seconds and
#   NEVER calls the LLM, so it burns zero quota.
#
# HOW TO RUN
#   From the repo root:
#       pwsh -NoProfile -File test/config/llm-review/Run-Tests.ps1
#   Exit code 0 = all green. Exit code 1 = at least one check failed.
#
# HOW TO READ THE OUTPUT
#   - Silence = passing. Only failures print, as:
#         FAIL [<check-name>]
#           <one line: command, expected vs got, and why it failed>
#   - At the end a summary prints:  Total / Passed / Failed  and the list of
#     failed check names (empty list = everything green).
# THE CHECKS, IN THREE GROUPS (totals vary by -XmlPath; pre-flights always run)
#   1. Pre-flight (18 checks, no XML):
#      - LlmConfig-BadLevel / LlmConfig-BadType (2): invalid level / attributed
#        verdicts type MUST throw (proves config validation is fail-closed).
#      - LlmParser-* (12)   : unit checks for ConvertTo-LlmVerdict, the layered
#        parser that turns raw LLM text into modifying|read-only|unusable.
#      - LlmLog-* (4)       : unit checks for Format-LlmLogBlock - the LLM-SENT
#        line and the out-of-scope one-liner both carry the sub-command count
#        ([ N subcommand ]) so threshold tuning is auditable from the log; the
#        out-of-scope line must also carry level + scope reason; and the R2
#        trusted/editable pre-skip must render ONE self-documenting line
#        (tiers + local decision), never an empty SENT/RECV/LOCAL triple.
#   2. XML classify cases (16 checks, mode=classify, the default):
#      Each <test-case> in test-cases.xml is run IN-PROCESS: the command goes
#      through Invoke-Classify (the real local engine) and then Invoke-LlmReview
#      (the real merge), with the LLM verdict INJECTED by an environment
#      variable instead of an HTTP call.
#   3. XML fullpipe cases (2 checks, mode="fullpipe"):
#      The same idea but through the REAL hook process: we spawn src/Hook.ps1
#      as a child process, pipe a fake IDE payload to its stdin, and validate
#      the JSON it prints. This proves the end-to-end wiring (dot-sourcing,
#      the enabled gate, the merge, the output format, exit code 0).
#
# THE NO-NETWORK GUARANTEE (why this costs no quota)
#   Get-LlmReviewVerdict (in src/LlmReview.ps1) checks the env var
#   PRETOOLHOOK_LLMREVIEW_MOCK FIRST. If set to:
#       modifying  -> behaves as if the LLM answered "modifying" (raw 'true')
#       read-only  -> behaves as if the LLM answered "read-only" (raw 'false')
#       garbage    -> behaves as if the LLM rambled nonsense (parser => unusable)
#       down       -> behaves as if the LLM server were unreachable
#   ...and returns WITHOUT any HTTP call. Every XML case that would reach the
#   LLM sets one of these; out-of-scope cases never reach the call at all.
#   llm_third_opinion (2026-09-30 pair): PRETOOLHOOK_LLMREVIEW_MOCK2 injects
#   LLM2's verdict with the SAME grammar. UNSET MOCK2 falls back to MOCK (both
#   sides get the identical raw answer -> agree -> today's behavior, D12), so
#   every pre-existing case stays green without touching a single XML file.
#   MOCK2 set while MOCK unset is legal (LLM1 real HTTP, LLM2 mocked - LT3-22).
#
# PER-CASE XML ATTRIBUTES (what you can set on a <test-case>)
#   expected         allow|ask (required) - the final decision we assert
#   category         unique check name (required) - printed on failure
#   reason           free text shown on failure (documentation)
#   level            all|complex_commands|complex_remote (default complex_remote)
#   min              complex_min_subcommands override (default 2)
#   enabled          true|false (default true) - feature on/off for this case
#   mock             modifying|read-only|garbage|down (unset = env var cleared)
#   mock2            same grammar, LLM2's verdict (llm_third_opinion; unset =
#                    env var cleared -> engine falls back to mock, D12)
#   in-scope         true|false - asserted against Log.in_scope (optional)
#   verdict          asserted against Log.verdict (optional)
#   effect           asserted against Log.effect (optional)
#   reason-contains  substring asserted on the final Reason text (optional)
#   config           alternate fixture config file for THIS case only (2026-09-20;
#                    relative to the fixture dir or absolute; default: none)
#   sent-contains    substring that must appear in at least one entry of the
#                    numbered list sent to the LLM (Log.sent) (2026-09-20)
#   llm2-present     true|false - asserted against the Log.llm2 sub-object being
#                    non-null (2026-09-30 pair; "false" = the byte-identical
#                     feature-off guarantee)
#   llm2-verdict     asserted against Log.llm2.verdict (optional)
#   llm2-compare     asserted against Log.llm2.compare - agree|disagree|
#                    llm1-down|llm2-down|out-of-scope|skipped-trusted-editable|
#                    skipped-primary-disabled (optional)
#   llm2-mocked      true|false - asserted against Log.llm2.mocked (optional)
#   mode             classify (default) | fullpipe (spawns src/Hook.ps1)
#
# Spec: docs/superpowers/specs/2026-08-01-llm-second-opinion-design.md
#       docs/superpowers/specs/2026-09-30-llm-third-opinion-design.md (pair)
# Run from repo root:  pwsh -NoProfile -File test/config/llm-review/Run-Tests.ps1
# Wait-Debugger

param(
    # Default = the phase-II small file (fast typical pass). Point at
    # test-cases.xml (phase-I) or test-cases.p2.large.xml (opt-in matrix).
    [string]$XmlPath = "$PSScriptRoot\test-cases.p2.small.xml",
    # 2026-09-20 (script-drilldown spec 13.4): optional alternate fixture config.
    # Default = this fixture's own config.json (backward-compatible).
    [string]$ConfigPath = "",
    # Optional CWD anchor: when set, rewrites $config._cwd/_cwdNorm after
    # Load-Config exactly like TestRunner.ps1 L31-37, so relative script paths
    # in the commands resolve against this directory.
    [string]$Cwd = ""
)

# Stop on any unexpected error - a broken runner must not masquerade as green.
$ErrorActionPreference = "Stop"

# ---------------------------------------------------------------------------
# Paths. $PSScriptRoot = the folder this file lives in (test/config/llm-review).
# src/ is three levels up (test/config/llm-review -> repo root -> src).
# ---------------------------------------------------------------------------
$fixtureDir = $PSScriptRoot
$repoRoot   = (Resolve-Path (Join-Path $fixtureDir "..\..\..")).Path
$tempDir    = Join-Path $repoRoot "temp"
if (-not (Test-Path $tempDir)) { New-Item -ItemType Directory -Path $tempDir | Out-Null }
$tempConfigPaths = @()
$srcDir     = Join-Path $fixtureDir "..\..\..\src"
$hookPath   = Join-Path $srcDir "Hook.ps1"        # spawned by fullpipe cases
$configPath = if ($ConfigPath) { $ConfigPath } else { Join-Path $fixtureDir "config.json" }

# ---------------------------------------------------------------------------
# Dot-source the REAL engine modules (same files the production hook uses).
# This loads their functions into this script's scope:
#   ConfigLoader.ps1 -> Load-Config (JSON config -> validated+compiled object)
#   Parser.ps1       -> command splitting / domain detection / AST helpers
#   Resolver.ps1     -> per-command pattern matching against the config
#   HookAdapter.ps1  -> IDE detection + input extraction + output shaping
#   Classifier.ps1   -> Invoke-Classify, the full local classification pipeline
# ---------------------------------------------------------------------------
. (Join-Path $srcDir "ConfigLoader.ps1")
. (Join-Path $srcDir "Parser.ps1")
. (Join-Path $srcDir "Resolver.ps1")
. (Join-Path $srcDir "HookAdapter.ps1")
. (Join-Path $srcDir "Classifier.ps1")

# ---------------------------------------------------------------------------
# Dot-source the feature under test, IF it exists.
# TDD scaffold: while LlmReview.ps1 does not exist (red phase), classify cases
# fail with a clear "not loaded" reason instead of crashing the whole run.
# ---------------------------------------------------------------------------
$LlmReviewLoaded = $false
if (Test-Path (Join-Path $srcDir "LlmReview.ps1")) {
    . (Join-Path $srcDir "LlmReview.ps1")
    $LlmReviewLoaded = $true
}

# ---------------------------------------------------------------------------
# Load the fixture config through the REAL loader (validation + compilation).
# After this, $config._compiled.llmSecondOpinion holds the normalized feature
# block the scope engine reads (Enabled / Level / RemoteIndicators / ...).
# ---------------------------------------------------------------------------
$config = Load-Config -Path $configPath

# Optional CWD anchor (script-drilldown spec 13.4): rewrite _cwd/_cwdNorm
# exactly like TestRunner.ps1 L31-37 so relative script paths resolve against
# the given directory. No-op when -Cwd is not passed.
if ($Cwd) {
    $sep = [System.IO.Path]::DirectorySeparatorChar
    $cwdResolved = ($Cwd -replace '[/\\]', $sep)
    if (-not $cwdResolved.EndsWith($sep)) { $cwdResolved += $sep }
    $config._cwd = $cwdResolved
    $config._cwdNorm = $cwdResolved.ToLowerInvariant()
}

# Baseline global strictness from the fixture file; each case may override it
# via its strictness= attribute and is reset to this afterwards.
$fileStrictness = $config.global_modifying_strictness

# Per-run reconciliation log (spec P9): every case appends its outcome plus
# the shared LLM reconciliation block here, so a run leaves the same evidence
# a production call would. Lives beside the fullpipe hook logs (c:\temp).
$runLogDir = if ($config.log_file_path) { $config.log_file_path } else { 'c:\temp\pretoolhook-llm-review-testlogs\' }
if (-not (Test-Path $runLogDir)) { New-Item -ItemType Directory -Path $runLogDir -Force | Out-Null }
$runLogPath = Join-Path $runLogDir ('llm-review-run-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')

# ---------------------------------------------------------------------------
# TDD scaffold: if the loader does not yet compile the block (red phase),
# create a stub so the per-case override lines in the loop below have a
# non-null object to set properties on. Enabled=$false here is irrelevant -
# every case sets Enabled/Level/ComplexMinSubcommands explicitly anyway.
# ---------------------------------------------------------------------------
if (-not $config._compiled.llmSecondOpinion) {
    $config._compiled | Add-Member -MemberType NoteProperty -Name 'llmSecondOpinion' -Force -Value (
        [PSCustomObject]@{
            Enabled               = $false
            Level                 = 'complex_remote'
            BaseUri               = 'http://127.0.0.1:3030'
            Model                 = 'glm-5.2'
            ApiKey                = ''
            TimeoutMs             = 12000
            Temperature           = 0.0
            LlmResponseMaxTokens  = 16
            ComplexMinSubcommands = 2
            RemoteIndicators      = @()
            AttributedVerdicts    = $true
            JsonMode              = $false
            # check_blindspot (optional): compiled sibling block, mirrors production.
            CheckBlindspot        = [PSCustomObject]@{ Enabled = $false; Tiers = @() }
        })
}

# ---------------------------------------------------------------------------
# Pick the PowerShell executable used to spawn Hook.ps1 in fullpipe cases.
# Same family as the current process: pwsh (7+) runs pwsh, Windows PowerShell
# (5.1) runs powershell.exe - so the hook is exercised under the same engine.
# ---------------------------------------------------------------------------
$engine = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh' } else { 'powershell' }

# ---------------------------------------------------------------------------
# Load the XML suite. Structure:
#   <commands> -> <category-group> (3 groups: LlmScope, LlmMerge, LlmFullPipe)
#   -> <test-case> elements. The @(...) forces an array even for one case.
# ---------------------------------------------------------------------------
[xml]$xml = Get-Content $XmlPath -Encoding UTF8
$testCases = @($xml.commands.'category-group'.'test-case')

# Counters + failure list for the end-of-run summary.
$total = 0; $passed = 0; $failed = 0; $failures = @()

# ---------------------------------------------------------------------------
# Record-Result - the one place every check reports through.
#   -Ok $true  : silent pass (only counted).
#   -Ok $false : prints FAIL [<Name>] + a detail line immediately, and the name
#                is collected for the end-of-run failed list.
# $script: is required because functions get their own scope by default.
# ---------------------------------------------------------------------------
function Record-Result {
    param([bool]$Ok, [string]$Name, [string]$Detail)
    $script:total++
    if ($Ok) { $script:passed++ }
    else {
        $script:failed++
        $script:failures += [PSCustomObject]@{ Name = $Name; Detail = $Detail }
        Write-Host "FAIL [$Name]" -ForegroundColor Red
        Write-Host "  $Detail"
    }
}

# Write-CaseLog - append one case's reconciliation evidence to the run log.
# Uses the shared Format-LlmLogBlock when available (Task 5); until then a
# one-line fallback keeps the run log useful during TDD red phases.
function Write-CaseLog {
    param([string]$Name, [bool]$Ok, $Result, $LlmLog, [string]$Mode)
    $verdictText = if ($Ok) { 'PASS' } else { 'FAIL' }
    $block = "=== [$Name] $verdictText ($Mode) ===`n"
    if ($Mode -eq 'fullpipe') {
        $block += "  (spawned hook; see the hook .log in $runLogDir for LLM-SENT/RECV/RECONCILE)`n"
    }
    elseif ($null -eq $LlmLog) {
        $block += "  (no LLM call - feature disabled or out of scope)`n"
    }
    elseif (Get-Command Format-LlmLogBlock -ErrorAction SilentlyContinue) {
        $block += (Format-LlmLogBlock -Result $Result -LlmLog $LlmLog)
    }
    else {
        $block += "  decision=$($Result.Decision) reason=$($Result.Reason) verdict=$($LlmLog.verdict) effect=$($LlmLog.effect)`n"
    }
    Add-Content -Path $runLogPath -Value $block -Encoding UTF8
}

# =============================================================================
# PRE-FLIGHT CHECK 1 of 7 - LlmConfig-BadLevel
# config.badlevel.json is identical to config.json EXCEPT level="bogus".
# Load-Config MUST throw, and the message must name llm_second_opinion.level.
# Why: an unknown level is a config typo that would silently change behavior;
# the loader must reject it fail-closed (same philosophy as the legacy-key
# guard). "Did NOT throw" and "threw with the wrong message" are both failures.
# =============================================================================
try {
    $null = Load-Config -Path (Join-Path $fixtureDir "config.badlevel.json")
    Record-Result -Ok $false -Name "LlmConfig-BadLevel" -Detail "Load-Config did NOT throw for level='bogus'"
}
catch {
    $ok = $_.Exception.Message -match 'llm_second_opinion\.level'
    Record-Result -Ok $ok -Name "LlmConfig-BadLevel" -Detail "threw but unexpected message: $($_.Exception.Message)"
}

# ---- Pre-flight: bad attributed_verdicts type must be rejected (Task 2) ----
try {
    $null = Load-Config -Path (Join-Path $fixtureDir "config.badtype.json")
    Record-Result -Ok $false -Name "LlmConfig-BadType" -Detail "Load-Config did NOT throw for attributed_verdicts='yes'"
}
catch {
    $ok = $_.Exception.Message -match 'llm_second_opinion\.attributed_verdicts'
    Record-Result -Ok $ok -Name "LlmConfig-BadType" -Detail "threw but unexpected message: $($_.Exception.Message)"
}

# =============================================================================
# PRE-FLIGHT CHECKS 2-7 - LlmParser-* (ConvertTo-LlmVerdict unit checks)
# The layered parser (spec section 5.3) turns RAW LLM text into a verdict:
#   layer 1: the whole response is exactly 'true'/'false'      -> verdict
#   layer 2: the response is JSON with a verdict-ish key       -> verdict
#   layer 3: the LAST non-empty line is 'true'/'false'         -> verdict,
#            flagged Recovered (the model rambled, we salvaged the answer)
#   layer 4: anything else                                     -> 'unusable'
#            (a distinct state - garbage is NEVER read as "modifying")
# Each case pins one layer, plus case/whitespace tolerance and empty input.
# The guard keys on the FUNCTION existing (not the file) so a partial module
# still shows these as red during TDD.
# =============================================================================
$parserCases = @(
    # Layer 1: clean bare token, lower case.
    @{ Name = 'LlmParser-BareTrue';      Raw = 'true';                                 WantVerdict = 'modifying'; WantRecovered = $false },
    # Layer 1 with noise tolerance: uppercase + surrounding whitespace/newline.
    @{ Name = 'LlmParser-BareFalseCase'; Raw = "  FALSE`n";                            WantVerdict = 'read-only'; WantRecovered = $false },
    # Layer 2: a JSON object carrying the verdict (future gateways / JSON mode).
    @{ Name = 'LlmParser-Json';          Raw = '{"verdict":"modifying"}';              WantVerdict = 'modifying'; WantRecovered = $false },
    # Layer 3: reasoning text, but the final line is a bare token -> salvaged.
    @{ Name = 'LlmParser-LastLine';      Raw = "reasoning about the command`nfalse";   WantVerdict = 'read-only'; WantRecovered = $true },
    # Layer 4: pure ramble with no final token -> unusable, NOT "modifying".
    @{ Name = 'LlmParser-Garbage';       Raw = 'I think this is safe but I am unsure'; WantVerdict = 'unusable';  WantRecovered = $false },
    # Layer 4 edge: empty response -> unusable.
    @{ Name = 'LlmParser-Empty';         Raw = '';                                     WantVerdict = 'unusable';  WantRecovered = $false },
    # JSON attributed layer (phase II): valid index list -> attributed modifying
    @{ Name = 'LlmParser-AttrIdx';        Raw = '{"modifying":[2]}';        Count = 2; WantVerdict = 'modifying'; WantRecovered = $false; WantIndices = '2' },
    # empty array = all read-only
    @{ Name = 'LlmParser-AttrEmpty';      Raw = '{"modifying":[]}';        Count = 2; WantVerdict = 'read-only'; WantRecovered = $false; WantIndices = '' },
    # index 0 = "something not listed" (spec P3) - a valid flag
    @{ Name = 'LlmParser-AttrZero';       Raw = '{"modifying":[0]}';       Count = 2; WantVerdict = 'modifying'; WantRecovered = $false; WantIndices = '0' },
    # out of range (3 > Count=2) -> unusable
    @{ Name = 'LlmParser-AttrOutOfRange'; Raw = '{"modifying":[3]}';       Count = 2; WantVerdict = 'unusable';  WantRecovered = $false; WantIndices = '' },
    # wrong type (string, not array) -> unusable
    @{ Name = 'LlmParser-AttrWrongType';  Raw = '{"modifying":"yes"}';     Count = 2; WantVerdict = 'unusable';  WantRecovered = $false; WantIndices = '' },
    # ramble then JSON on the last line -> rescued (Recovered)
    @{ Name = 'LlmParser-AttrLastLine';   Raw = "reasoning`n{`"modifying`":[1]}"; Count = 2; WantVerdict = 'modifying'; WantRecovered = $true; WantIndices = '1' },

    # === Layer 3.5 (NEW, 2026-08-04): chatty-model rescue ===
    # Pinned from the A/B/C live runs: BOTH glm-5.2 and deepseek-v4-flash
    # ignore the output contract and glue the answer to prose (no clean line,
    # so shipped Layer 3 last-line can't see it). Layer 3.5 scans the WHOLE
    # response for the last schema-valid {"modifying":[...]} object, then the
    # last bare true/false token. Recovered=$true on all of these.
    # Prose then JSON glued on the SAME line (deepseek read-only answers).
    @{ Name = 'LlmParser-AttrProseGluedRO';  Raw = 'Both sub-commands are read-only (status and log).{"modifying":[]}'; Count = 2; WantVerdict = 'read-only'; WantRecovered = $true; WantIndices = '' },
    # Prose then JSON glued, modifying (deepseek docker mix).
    @{ Name = 'LlmParser-AttrProseGluedMod'; Raw = 'docker ps is read-only; docker rm -f removes a container, modifying.{"modifying":[2]}'; Count = 2; WantVerdict = 'modifying'; WantRecovered = $true; WantIndices = '2' },
    # Doubled JSON object (deepseek C1 - model emits the JSON twice).
    @{ Name = 'LlmParser-AttrDoubledObj';    Raw = '{"modifying":[]}{"modifying":[]}'; Count = 2; WantVerdict = 'read-only'; WantRecovered = $true; WantIndices = '' },
    # JSON embedded mid-response with prose after it (last JSON not at end).
    @{ Name = 'LlmParser-AttrEmbeddedMid';   Raw = 'The answer is {"modifying":[1]} as shown above.'; Count = 2; WantVerdict = 'modifying'; WantRecovered = $true; WantIndices = '1' },
    # V1 binary contract, prose then bare token glued (glm-5.2 / deepseek).
    @{ Name = 'LlmParser-BareProseGluedT';   Raw = 'The command is Remove-Item which deletes a file. This is modifying.true'; WantVerdict = 'modifying'; WantRecovered = $true },
    @{ Name = 'LlmParser-BareProseGluedF';   Raw = 'This is a read-only GET request with no data flags.false'; WantVerdict = 'read-only'; WantRecovered = $true },
    # Doubled bare token (glm-5.2 quirk: emits 'truetrue' / 'falsefalse').
    @{ Name = 'LlmParser-BareDoubledT';      Raw = 'truetrue'; WantVerdict = 'modifying'; WantRecovered = $true },
    @{ Name = 'LlmParser-BareDoubledF';      Raw = 'falsefalse'; WantVerdict = 'read-only'; WantRecovered = $true },

    # === Layer 3.5 (2026-09-15): stray double-quote inside single-quoted prose ===
    # Pinned from the 2026-09-15 14:00:24 production log: GLM-5.3 echoed a command
    # containing 'rg "stage' (a DOUBLE quote inside SINGLE-quoted text) in its
    # analysis prose. ConvertFrom-BalancedJsonObject tracks only double-quote
    # string state, so the stray " flipped it into "inside string" mode and the
    # valid {"modifying":[]} glued at the end was never seen -> 0 candidates ->
    # unusable -> fail-closed ask (local AND LLM both said read-only). Fix: when
    # the quote-aware scan finds nothing, fall back to a quote-blind balanced-
    # brace scan. Candidates still pass ConvertFrom-Json + schema validation.
    # Exact log shape: stray " in 'rg "stage' then read-only JSON glued on.
    @{ Name = 'LlmParser-StrayDqProseGluedRO'; Raw = 'Pattern ''rg "stage'' is a read-only search. Both are read-only.{"modifying":[]}'; Count = 2; WantVerdict = 'read-only'; WantRecovered = $true; WantIndices = '' },
    # Same desync shape, modifying answer glued on.
    @{ Name = 'LlmParser-StrayDqProseGluedMod'; Raw = 'Pattern ''rg "stage'' matches a write marker. Second sub-command modifies.{"modifying":[2]}'; Count = 2; WantVerdict = 'modifying'; WantRecovered = $true; WantIndices = '2' },
    # Safety guard: stray double-quote but NO JSON and no bare token -> the
    # fallback must NOT invent a verdict; stays unusable.
    @{ Name = 'LlmParser-StrayDqNoJson';      Raw = 'Pattern ''rg "stage'' is a read-only search.'; Count = 2; WantVerdict = 'unusable';  WantRecovered = $false }
)
foreach ($pc in $parserCases) {
    if (-not (Get-Command ConvertTo-LlmVerdict -ErrorAction SilentlyContinue)) {
        Record-Result -Ok $false -Name $pc.Name -Detail "ConvertTo-LlmVerdict not defined (TDD red phase)"
        continue
    }
    $cnt = if ($pc.ContainsKey('Count')) { $pc.Count } else { 0 }
    $wantIdx = if ($pc.ContainsKey('WantIndices')) { $pc.WantIndices } else { '' }
    try {
        $got = ConvertTo-LlmVerdict -RawContent $pc.Raw -SubCommandCount $cnt
    }
    catch {
        Record-Result -Ok $false -Name $pc.Name -Detail "threw: $($_.Exception.Message)"
        continue
    }
    $idxGot = if ($null -ne $got.Indices -and $got.Indices.Count -gt 0) { ($got.Indices -join ',') } else { '' }
    $ok = ($got.Verdict -eq $pc.WantVerdict) -and ($got.Recovered -eq $pc.WantRecovered) -and ($idxGot -eq $wantIdx)
    Record-Result -Ok $ok -Name $pc.Name -Detail "raw='$($pc.Raw)' => verdict=$($got.Verdict) recovered=$($got.Recovered) indices='$idxGot' (wanted $($pc.WantVerdict)/$($pc.WantRecovered)/'$wantIdx')"
}

# =============================================================================
# PRE-FLIGHT CHECKS 15-16 - LlmLog-* (Format-LlmLogBlock sub-command count)
# The reconciliation block must show HOW MANY sub-commands were recorded, so
# threshold tuning (complex_min_subcommands) is auditable from the log alone:
#   in-scope  : "LLM-SENT      : [ N subcommand ] | model=..."
#   out-scope : "LLM: [ N subcommand ] | in_scope=False | level=... | reason=... verdict=not_called ..."
# The out-of-scope one-liner MUST carry the level and the scope reason so the
# log alone explains WHY the LLM was skipped (user requirement 2026-08-04).
# =============================================================================
if (-not (Get-Command Format-LlmLogBlock -ErrorAction SilentlyContinue)) {
    Record-Result -Ok $false -Name "LlmLog-SentCount" -Detail "Format-LlmLogBlock not defined"
    Record-Result -Ok $false -Name "LlmLog-OutCount"  -Detail "Format-LlmLogBlock not defined"
    Record-Result -Ok $false -Name "LlmLog-OutScopeReason" -Detail "Format-LlmLogBlock not defined"
}
else {
    $inScopeLog = [PSCustomObject]@{
        in_scope = $true; sub_command_count = 3; model = 'm'; timeout_ms = 30000
        sent = @('a', 'b', 'c'); verdict = 'modifying'; raw_excerpt = '{"modifying":[1]}'
        latency_ms = 1; recovered = $false; mocked = $false; indices = @(1)
        local_decision = 'allow'; local_reason = 'r'; tiers = @('strictness_gated', 'read_only', 'read_only')
        flagged = @(1); suppressed = @(); path_guard_denied = @(); effect = 'veto'
    }
    $block = Format-LlmLogBlock -Result ([PSCustomObject]@{ Decision = 'ask' }) -LlmLog $inScopeLog
    Record-Result -Ok ($block.Contains('[ 3 subcommand ]')) -Name "LlmLog-SentCount" -Detail "LLM-SENT line missing count: $(($block -split "`n")[0])"

    $outScopeLog = [PSCustomObject]@{
        in_scope = $false; sub_command_count = 1; verdict = 'not_called'; effect = 'none'; latency_ms = $null
        level = 'complex_remote'; scope_reason = 'complex but local-only'
    }
    $line = Format-LlmLogBlock -Result ([PSCustomObject]@{ Decision = 'allow' }) -LlmLog $outScopeLog
    Record-Result -Ok ($line.Contains('[ 1 subcommand ]')) -Name "LlmLog-OutCount" -Detail "out-of-scope one-liner missing count: $line"
    # The out-of-scope line must state the level and the scope reason.
    $reasonOk = ($line.Contains('level=complex_remote') -and $line.Contains('reason=complex but local-only'))
    Record-Result -Ok $reasonOk -Name "LlmLog-OutScopeReason" -Detail "out-of-scope one-liner missing level/reason: $line"

    # ---- Pre-flight: R2 trusted/editable PRE-SKIP renders ONE self-documenting line
    # (2026-10-20 production-log defect). The skip path never calls the LLM, so the
    # generic SENT/RECV/LOCAL triple rendered an EMPTY exchange ('' raw, blank latency,
    # "LLM-LOCAL: decision= ()") that reads like a failed/empty LLM round-trip. The
    # block must instead name the skip, the tiers, and the local decision.
    $skipLog = [PSCustomObject]@{
        in_scope = $true; sub_command_count = 2; model = 'm'; timeout_ms = 30000
        sent = @(); verdict = 'not_called'; raw_excerpt = $null; raw_full = $null
        latency_ms = $null; recovered = $false; mocked = $false; indices = $null
        local_decision = 'allow'; local_reason = 'rm (editable_delete)'
        tiers = @('editable_delete', 'editable_delete')
        flagged = @(); suppressed = @(); path_guard_denied = @()
        effect = 'llm-skipped-trusted-editable'; level = 'all'; scope_reason = 'level all'
    }
    $skipBlock = Format-LlmLogBlock -Result ([PSCustomObject]@{ Decision = 'allow' }) -LlmLog $skipLog
    $skipOk = ($skipBlock.Contains('skipped (all tiers trusted/editable') -and
               $skipBlock.Contains('[1]=editable_delete') -and
               $skipBlock.Contains('local=allow') -and
               $skipBlock.Contains('-> FINAL: allow'))
    Record-Result -Ok $skipOk -Name "LlmLog-SkipCompact" -Detail "skip one-liner missing markers: $skipBlock"
    $skipNoFake = (-not $skipBlock.Contains('LLM-RECV') -and -not $skipBlock.Contains('LLM-SENT'))
    Record-Result -Ok $skipNoFake -Name "LlmLog-SkipNoFakeExchange" -Detail "skip path still renders the empty SENT/RECV triple: $skipBlock"
}

# =============================================================================
# PAIR PREFLIGHTS PF-1..PF-8 (llm_third_opinion design 7.4). These run ONLY
# when the XML suite lives in the llm-third-opinion fixture dir (detected by
# the sibling config.pair.json) so the pre-existing llm-review suites keep
# their exact check counts (baseline parity, acceptance #1).
# Bad-config preflights use the shipped bad-* fixture files in that dir -
# NEVER the repo-root config.json (project rule).
# =============================================================================
if (Test-Path (Join-Path (Split-Path $XmlPath -Parent) 'config.pair.json')) {
    $pairDir = Split-Path $XmlPath -Parent

    # PF-1: config.pair.json loads; llmThirdOpinion compiled, enabled, model
    # 'm2', raw timeout 60000, EFFECTIVE 30000 (clamped to LLM1's 30000, D11).
    try {
        $pf1 = Load-Config -Path (Join-Path $pairDir 'config.pair.json')
        $c2 = $pf1._compiled.llmThirdOpinion
        $ok = ($null -ne $c2) -and $c2.Enabled -and ("$($c2.Model)" -eq 'm2') -and ([int]$c2.TimeoutMs -eq 60000) -and ([int]$c2.EffectiveTimeoutMs -eq 30000)
        Record-Result -Ok $ok -Name 'PF-1-PairCompile-Clamp' -Detail "llmThirdOpinion = $(if ($c2) { "Enabled=$($c2.Enabled) Model=$($c2.Model) TimeoutMs=$($c2.TimeoutMs) Effective=$($c2.EffectiveTimeoutMs)" } else { 'NULL' }) (want enabled/m2/60000/30000)"
    }
    catch {
        Record-Result -Ok $false -Name 'PF-1-PairCompile-Clamp' -Detail "Load-Config threw: $($_.Exception.Message)"
    }

    # PF-2..PF-6: bad third-block values MUST throw with the llm_third_opinion
    # prefix (ignored keys are still validated - a typo throws at load).
    $pfBad = @(
        @{ Name = 'PF-2-NoBaseUri';  File = 'config.bad-nouri.json';   Pattern = 'llm_third_opinion\.base_uri' },
        @{ Name = 'PF-3-NoModel';    File = 'config.bad-nomodel.json'; Pattern = 'llm_third_opinion\.model' },
        @{ Name = 'PF-4-BadTimeout'; File = 'config.bad-timeout.json'; Pattern = 'llm_third_opinion\.timeout_ms' },
        @{ Name = 'PF-5-BadLevel';   File = 'config.bad-level.json';   Pattern = 'llm_third_opinion\.level' },
        @{ Name = 'PF-6-BadTemp';    File = 'config.bad-temp.json';    Pattern = 'llm_third_opinion\.temperature' }
    )
    foreach ($pb in $pfBad) {
        try {
            $null = Load-Config -Path (Join-Path $pairDir $pb.File)
            Record-Result -Ok $false -Name $pb.Name -Detail "Load-Config did NOT throw for $($pb.File)"
        }
        catch {
            $ok = $_.Exception.Message -match $pb.Pattern
            Record-Result -Ok $ok -Name $pb.Name -Detail "threw but unexpected message: $($_.Exception.Message)"
        }
    }

    # PF-7: llm_second_opinion ABSENT + third block enabled -> loads with NO
    # throw (no cross-block rule, D15) and compiles llmThirdOpinion (effective
    # timeout = raw 60000, no clamp partner).
    try {
        $pf7 = Load-Config -Path (Join-Path $pairDir 'config.llm1-absent.json')
        $c7 = $pf7._compiled.llmThirdOpinion
        $ok = ($null -ne $c7) -and $c7.Enabled -and ([int]$c7.EffectiveTimeoutMs -eq 60000)
        Record-Result -Ok $ok -Name 'PF-7-Llm1AbsentLoads' -Detail "llmThirdOpinion = $(if ($c7) { "Enabled=$($c7.Enabled) Effective=$($c7.EffectiveTimeoutMs)" } else { 'NULL' }) (want enabled/60000)"
    }
    catch {
        Record-Result -Ok $false -Name 'PF-7-Llm1AbsentLoads' -Detail "Load-Config threw: $($_.Exception.Message)"
    }

    # PF-8: disabled third block loads; compiled Enabled=false.
    try {
        $pf8 = Load-Config -Path (Join-Path $pairDir 'config.llm2-disabled.json')
        $c8 = $pf8._compiled.llmThirdOpinion
        $ok = ($null -ne $c8) -and (-not $c8.Enabled)
        Record-Result -Ok $ok -Name 'PF-8-DisabledBlock' -Detail "llmThirdOpinion = $(if ($c8) { "Enabled=$($c8.Enabled)" } else { 'NULL' }) (want present/Enabled=false)"
    }
    catch {
        Record-Result -Ok $false -Name 'PF-8-DisabledBlock' -Detail "Load-Config threw: $($_.Exception.Message)"
    }

    # ---- PF-9..PF-11: enforce_disagree switch (2026-10-10) ----------------
    # PF-9: non-boolean enforce_disagree MUST throw with the
    # llm_third_opinion.enforce_disagree prefix (fail-closed validation).
    try {
        $null = Load-Config -Path (Join-Path $pairDir 'config.bad-disagree.json')
        Record-Result -Ok $false -Name 'PF-9-BadEnforceDisagree' -Detail 'Load-Config did NOT throw for enforce_disagree="yes"'
    }
    catch {
        $ok = $_.Exception.Message -match 'llm_third_opinion\.enforce_disagree'
        Record-Result -Ok $ok -Name 'PF-9-BadEnforceDisagree' -Detail "threw but unexpected message: $($_.Exception.Message)"
    }

    # PF-10: enforce_disagree=false compiles to EnforceDisagree=false.
    try {
        $pf10 = Load-Config -Path (Join-Path $pairDir 'config.pair.disagree-off.json')
        $c10 = $pf10._compiled.llmThirdOpinion
        $ok = ($null -ne $c10) -and $c10.Enabled -and ($c10.EnforceDisagree -eq $false)
        Record-Result -Ok $ok -Name 'PF-10-EnforceOffCompile' -Detail "llmThirdOpinion.EnforceDisagree = $(if ($c10) { $c10.EnforceDisagree } else { 'NULL block' }) (want False)"
    }
    catch {
        Record-Result -Ok $false -Name 'PF-10-EnforceOffCompile' -Detail "Load-Config threw: $($_.Exception.Message)"
    }

    # PF-11: key ABSENT (config.pair.json) -> default EnforceDisagree=true
    # (today's forced ask stays the default for every existing config).
    try {
        $pf11 = Load-Config -Path (Join-Path $pairDir 'config.pair.json')
        $c11 = $pf11._compiled.llmThirdOpinion
        $ok = ($null -ne $c11) -and ($c11.EnforceDisagree -eq $true)
        Record-Result -Ok $ok -Name 'PF-11-EnforceDefaultTrue' -Detail "llmThirdOpinion.EnforceDisagree = $(if ($c11) { $c11.EnforceDisagree } else { 'NULL block' }) (want True)"
    }
    catch {
        Record-Result -Ok $false -Name 'PF-11-EnforceDefaultTrue' -Detail "Load-Config threw: $($_.Exception.Message)"
    }
}

# =============================================================================
# MAIN LOOP - the 16 XML cases
# Each case either runs fully in-process (mode=classify, the default) or
# through a real child hook process (mode=fullpipe). Per-case attributes reset
# the feature config and the mock env var BEFORE the case runs.
# =============================================================================
foreach ($tc in $testCases) {
    # Human-readable check name (printed on failure) + execution mode.
    $name = $tc.category
    $mode = if ($tc.HasAttribute('mode')) { $tc.GetAttribute('mode') } else { 'classify' }
    $reasonContains = if ($tc.HasAttribute('reason-contains')) { $tc.GetAttribute('reason-contains') } else { $null }

    # ------------------------------------------------------------------
    # Extract the command text. <copilot-command> usually wraps it in CDATA
    # (so commands may contain <, >, &, quotes). InnerText unwraps CDATA;
    # the string fallback covers a plain-text node.
    # ------------------------------------------------------------------
    $cmdNode = $tc.'copilot-command'
    if ($cmdNode -is [System.Xml.XmlElement]) { $command = $cmdNode.InnerText } else { $command = "$cmdNode" }
    $command = $command.Trim()

    # ------------------------------------------------------------------
    # Tool name the fake IDE payload claims (Bash by default; fullpipe cases
    # use run_in_terminal - both are in the fixture's intercept list).
    # ------------------------------------------------------------------
    $toolName = "Bash"
    $toolNameNode = $tc.SelectSingleNode('tool-name')
    if ($toolNameNode -and $toolNameNode.InnerText.Trim()) { $toolName = $toolNameNode.InnerText.Trim() }

    # ------------------------------------------------------------------
    # Arm the mock: the LLM verdict this case wants injected. Unset attribute
    # means CLEAR the env var (paranoia: never leak one case's mock into the
    # next). With no mock set, an in-scope case WOULD attempt a real HTTP
    # call - which fails the case and thereby flags the authoring mistake.
    # mock2 (llm_third_opinion, 2026-09-30): LLM2's verdict; UNSET falls back
    # to mock inside the engine (both agree = the regression baseline, D12).
    # ------------------------------------------------------------------
    if ($tc.HasAttribute('mock')) { $env:PRETOOLHOOK_LLMREVIEW_MOCK = $tc.GetAttribute('mock') }
    else { Remove-Item Env:\PRETOOLHOOK_LLMREVIEW_MOCK -ErrorAction SilentlyContinue }
    if ($tc.HasAttribute('mock2')) { $env:PRETOOLHOOK_LLMREVIEW_MOCK2 = $tc.GetAttribute('mock2') }
    else { Remove-Item Env:\PRETOOLHOOK_LLMREVIEW_MOCK2 -ErrorAction SilentlyContinue }

    # ==================================================================
    # MODE: fullpipe - spawn the REAL hook as a child process
    # Proves end-to-end wiring that in-process tests cannot:
    #   Hook.ps1 dot-sources LlmReview.ps1, the enabled gate fires,
    #   PRETOOLHOOK_CONFIG_PATH points the child at THIS fixture config,
    #   the merge changes the decision JSON on stdout, exit code stays 0
    #   (a decision was produced; exit 2 would mean a fatal hook error).
    # The payload mimics a VS Code Copilot preToolUse event (camelCase
    # event name, epoch-ms timestamp, no tool_use_id).
    # ==================================================================
    if ($mode -eq 'fullpipe') {
        # Build the one-line JSON payload the IDE would write to the hook's stdin.
        $payload = (@{
            tool_name       = $toolName
            tool_input      = @{ command = $command }
            hook_event_name = 'preToolUse'
            timestamp       = '1790000000000'
        } | ConvertTo-Json -Compress -Depth 5)

        # Point the child at the fixture config (production default is the
        # repo-root config.json) and hand it the mock verdict via inheritance.
        # Fullpipe config: the fixture file as-is, OR a strictness-overridden
        # temp copy when the case asks for one (the file default is strict).
        # 2026-09-30 pair: a case may also name an alternate fixture config via
        # its config= attribute (LT3-18 uses config.llm1-absent.json) - resolve
        # it the same way the classify branch does (relative to the base dir).
        $fpConfigPath = $configPath
        if ($tc.HasAttribute('config')) {
            $fpAlt = $tc.GetAttribute('config')
            if (-not [System.IO.Path]::IsPathRooted($fpAlt)) { $fpAlt = Join-Path (Split-Path $configPath -Parent) $fpAlt }
            $fpConfigPath = $fpAlt
        }
        if ($tc.HasAttribute('strictness')) {
            $fpCfg = Get-Content $fpConfigPath -Raw
            $fpCfg = $fpCfg -replace '"global_modifying_strictness": "\w+"', ('"global_modifying_strictness": "' + $tc.GetAttribute('strictness') + '"')
            $fpConfigPath = Join-Path $tempDir 'llm-review-fp-config.json'
            Set-Content $fpConfigPath $fpCfg -Encoding UTF8
            $tempConfigPaths += $fpConfigPath
        }
        $env:PRETOOLHOOK_CONFIG_PATH = $fpConfigPath

        # Pipe the payload to the child's stdin; capture stdout (the decision
        # JSON). stderr is discarded (the hook only writes warnings there).
        $stdout = $payload | & $engine -NoProfile -File $hookPath 2>$null
        $exitCode = $LASTEXITCODE

        # Clean up env vars immediately so later cases / the parent shell
        # are unaffected.
        Remove-Item Env:\PRETOOLHOOK_CONFIG_PATH -ErrorAction SilentlyContinue
        Remove-Item Env:\PRETOOLHOOK_LLMREVIEW_MOCK -ErrorAction SilentlyContinue
        Remove-Item Env:\PRETOOLHOOK_LLMREVIEW_MOCK2 -ErrorAction SilentlyContinue
        foreach ($tempConfigPath in $tempConfigPaths) {
            Remove-Item -LiteralPath $tempConfigPath -ErrorAction SilentlyContinue
        }

        # Assert: stdout parses as JSON, permissionDecision matches expected,
        # exit code is 0, and (if asked) the reason carries the eye-catch text.
        try {
            $out = $stdout | ConvertFrom-Json -ErrorAction Stop
            $decision = $out.hookSpecificOutput.permissionDecision
            $reason   = "$($out.hookSpecificOutput.permissionDecisionReason)"
            $ok = ($decision -eq $tc.expected) -and ($exitCode -eq 0)
            $detail = "cmd: $command | expected $($tc.expected)+exit0 got $decision+exit$exitCode | reason: $reason"
            if ($ok -and $reasonContains) {
                foreach ($want in ($reasonContains -split ';')) {
                    if (-not $reason.Contains($want.Trim())) { $ok = $false; $detail += " | reason missing '$($want.Trim())'" }
                }
            }
            if ($ok -and $tc.HasAttribute('log-contains')) {
                # Read the child hook's .log (fixture log_file_path dir) and
                # require every semicolon-separated marker in the newest entry.
                $latestLog = Get-ChildItem (Join-Path $runLogDir '*.log') | Sort-Object LastWriteTime -Descending | Select-Object -First 1
                $tail = (Get-Content $latestLog.FullName -Tail 40) -join "`n"
                foreach ($marker in ($tc.GetAttribute('log-contains') -split ';')) {
                    if (-not $tail.Contains($marker.Trim())) { $ok = $false; $detail += " | log missing '$($marker.Trim())'" }
                }
            }
            Record-Result -Ok $ok -Name $name -Detail $detail
            Write-CaseLog -Name $name -Ok $ok -Result $null -LlmLog $null -Mode 'fullpipe'
        }
        catch {
            Record-Result -Ok $false -Name $name -Detail "cmd: $command | stdout not JSON: $stdout"
        }
        continue
    }

    # ==================================================================
    # MODE: classify (default) - in-process classify + merge
    # ==================================================================

    # ------------------------------------------------------------------
    # Per-case CONFIG switch (script-drilldown spec 13.4): a case may name an
    # alternate fixture config file via its config= attribute (relative to the
    # BASE config's directory, or absolute). We load it, apply the same -Cwd
    # anchor, and use ITS compiled llm block + object for this one case only;
    # later cases without the attribute keep using the base config. Absent
    # attribute => the base config (backward-compatible).
    # ------------------------------------------------------------------
    $caseConfig = $config
    if ($tc.HasAttribute('config')) {
        $altCfgPath = $tc.GetAttribute('config')
        if (-not [System.IO.Path]::IsPathRooted($altCfgPath)) { $altCfgPath = Join-Path (Split-Path $configPath -Parent) $altCfgPath }
        try {
            $caseConfig = Load-Config -Path $altCfgPath
            if ($Cwd) {
                $sep2 = [System.IO.Path]::DirectorySeparatorChar
                $cwdResolved2 = ($Cwd -replace '[/\\]', $sep2)
                if (-not $cwdResolved2.EndsWith($sep2)) { $cwdResolved2 += $sep2 }
                $caseConfig._cwd = $cwdResolved2
                $caseConfig._cwdNorm = $cwdResolved2.ToLowerInvariant()
            }
        }
        catch {
            # A broken per-case config must fail THIS case, not abort the suite.
            Record-Result -Ok $false -Name $name -Detail "config='$($tc.GetAttribute('config'))' failed to load: $($_.Exception.Message)"
            continue
        }
    }

    # ------------------------------------------------------------------
    # Per-case feature-config overrides. We mutate the COMPILED block
    # directly (same object Test-LlmReviewScope reads) - equivalent to
    # editing config.json for just this one case. Every case sets all three,
    # so there is no cross-case leakage even though the object is shared.
    # ------------------------------------------------------------------
    $llmCfg = $caseConfig._compiled.llmSecondOpinion
    $llmCfg.Enabled               = if ($tc.HasAttribute('enabled')) { [bool]::Parse($tc.GetAttribute('enabled')) } else { $true }
    $llmCfg.Level                 = if ($tc.HasAttribute('level')) { $tc.GetAttribute('level') } else { 'complex_remote' }
    $llmCfg.ComplexMinSubcommands = if ($tc.HasAttribute('min')) { [int]$tc.GetAttribute('min') } else { 2 }
    # attributed_verdicts (phase II, default true). Add-Member -Force so this
    # works on the TDD stub and on the real compiled block alike.
    $attrWant = $true
    if ($tc.HasAttribute('attributed')) { $attrWant = [bool]::Parse($tc.GetAttribute('attributed')) }
    $llmCfg | Add-Member -MemberType NoteProperty -Name 'AttributedVerdicts' -Value $attrWant -Force
    # strict_gate_override_llm (2026-09-16). Per-case override; default false. When
    # true, a local strictness_gated decision overpowers the online LLM veto in the
    # attributed merge (trusted_program-style; path guard bypassed).
    $gateOverrideWant = $false
    if ($tc.HasAttribute('strict_gate_override')) { $gateOverrideWant = [bool]::Parse($tc.GetAttribute('strict_gate_override')) }
    $llmCfg | Add-Member -MemberType NoteProperty -Name 'StrictGateOverrideLlm' -Value $gateOverrideWant -Force
    # check_blindspot (optional). Default off. The compiled block always has a
    # CheckBlindspot sibling (the loader adds one); the per-case attribute toggles
    # Enabled on it so check_blindspot cases fire without editing config files.
    $cbEnabled = $false
    if ($tc.HasAttribute('check_blindspot')) { $cbEnabled = [bool]::Parse($tc.GetAttribute('check_blindspot')) }
    $cbBlock = $null
    if ($llmCfg.PSObject.Properties['CheckBlindspot']) { $cbBlock = $llmCfg.CheckBlindspot }
    if (-not $cbBlock) {
        $cbBlock = [PSCustomObject]@{ Enabled = $false; Tiers = @('unclassified','unregistered_verb','unregistered_static','unregistered','unknown_domain') }
        $llmCfg | Add-Member -MemberType NoteProperty -Name 'CheckBlindspot' -Value $cbBlock -Force
    }
    $cbBlock.Enabled = $cbEnabled
    # strictness override (suppression cases need normal so gated allows).
    if ($tc.HasAttribute('strictness')) { $caseConfig.global_modifying_strictness = $tc.GetAttribute('strictness') }
    else { $caseConfig.global_modifying_strictness = $fileStrictness }

    # Build the minimal fake IDE input: the shape HookAdapter expects after
    # tool_name_mapping ("Bash" -> tool_input.command in the fixture config).
    $rawInput = [PSCustomObject]@{
        tool_name  = $toolName
        tool_input = [PSCustomObject]@{ command = $command }
    }

    # ------------------------------------------------------------------
    # Run the REAL local classification, then mirror the Hook.ps1 Step 8b
    # gate exactly: only when the feature is enabled, call Invoke-LlmReview
    # and take its (possibly modified) result + the log object.
    # Any throw becomes Decision="error" so a single broken case cannot
    # abort the whole suite (and counts as a failure via mismatch).
    # ------------------------------------------------------------------
    $result = $null; $llmLog = $null
    try {
        $result = Invoke-Classify -RawInput $rawInput -IDE "ClaudeCode" -Config $caseConfig
        # Mirror the Hook.ps1 gate
        if ($llmCfg.Enabled) {
            if (-not $LlmReviewLoaded) { throw "LlmReview.ps1 not loaded (TDD red phase)" }
            $outcome = Invoke-LlmReview -ClassifyResult $result -Config $caseConfig
            $result = $outcome.Result
            $llmLog = $outcome.Log
        }
        elseif ($caseConfig._compiled.llmThirdOpinion -and $caseConfig._compiled.llmThirdOpinion.Enabled) {
            # Mirror of Hook.ps1 Step 8b skip-note (2026-09-30 pair): LLM1 off
            # + LLM2 on still produces the skip-note record (D3/D13, LT3-17).
            $llmLog = New-Llm2SkipLog -Config $caseConfig
        }
    }
    catch {
        $result = [PSCustomObject]@{ Decision = "error"; Reason = $_.Exception.Message }
    }

    # Disarm the mock right after the call (belt-and-braces cleanup).
    Remove-Item Env:\PRETOOLHOOK_LLMREVIEW_MOCK -ErrorAction SilentlyContinue
    Remove-Item Env:\PRETOOLHOOK_LLMREVIEW_MOCK2 -ErrorAction SilentlyContinue

    # ------------------------------------------------------------------
    # ASSERTIONS, in a chain - each only runs if all previous held, and the
    # first failure short-circuits the rest:
    #   1. decision         : final Decision == expected (allow|ask)
    #   2. reason-contains  : final Reason carries the eye-catch marker
    #   3. in-scope         : the scope engine's verdict (from the Log object;
    #                         no Log at all counts as in_scope=$false - that is
    #                         what a disabled feature looks like)
    #   4. verdict          : which LLM answer was seen (modifying|read-only|
    #                         unusable|down|not_called)
    #   5. effect           : what the merge did (veto|agree|disagree-kept-ask|
    #                         forced-ask|none)
    # ------------------------------------------------------------------
    $ok = ($result.Decision -eq $tc.expected)
    $detail = "cmd: $command | expected $($tc.expected) got $($result.Decision) | reason: $($result.Reason)"

    if ($ok -and $reasonContains) {
        foreach ($want in ($reasonContains -split ';')) {
            if (-not ("$($result.Reason)").Contains($want.Trim())) { $ok = $false; $detail += " | reason missing '$($want.Trim())'" }
        }
    }
    if ($ok -and $tc.HasAttribute('reason-not-contains')) {
        foreach ($bad in ($tc.GetAttribute('reason-not-contains') -split ';')) {
            if (("$($result.Reason)").Contains($bad.Trim())) { $ok = $false; $detail += " | reason unexpectedly contains '$($bad.Trim())'" }
        }
    }
    if ($ok -and $tc.HasAttribute('in-scope')) {
        $wantScope = [bool]::Parse($tc.GetAttribute('in-scope'))
        $gotScope = if ($llmLog) { [bool]$llmLog.in_scope } else { $false }
        $ok = ($gotScope -eq $wantScope)
        if (-not $ok) { $detail += " | in_scope expected $wantScope got $gotScope" }
    }
    if ($ok -and $tc.HasAttribute('verdict')) {
        # A null log (feature disabled) reads as 'not_called' - that is what
        # "no LLM call" looks like from the outside.
        $got = if ($llmLog) { "$($llmLog.verdict)" } else { 'not_called' }
        $ok = ($got -eq $tc.GetAttribute('verdict'))
        if (-not $ok) { $detail += " | verdict expected $($tc.GetAttribute('verdict')) got $got" }
    }
    if ($ok -and $tc.HasAttribute('effect')) {
        $got = if ($llmLog) { "$($llmLog.effect)" } else { 'none' }
        $ok = ($got -eq $tc.GetAttribute('effect'))
        if (-not $ok) { $detail += " | effect expected $($tc.GetAttribute('effect')) got $got" }
    }
    if ($ok -and $tc.HasAttribute('flagged')) {
        $got = if ($llmLog -and $null -ne $llmLog.flagged -and $llmLog.flagged.Count -gt 0) { ($llmLog.flagged -join ',') } else { '' }
        $ok = ($got -eq $tc.GetAttribute('flagged'))
        if (-not $ok) { $detail += " | flagged expected '$($tc.GetAttribute('flagged'))' got '$got'" }
    }
    if ($ok -and $tc.HasAttribute('suppressed')) {
        $got = if ($llmLog -and $null -ne $llmLog.suppressed -and $llmLog.suppressed.Count -gt 0) { ($llmLog.suppressed -join ',') } else { '' }
        $ok = ($got -eq $tc.GetAttribute('suppressed'))
        if (-not $ok) { $detail += " | suppressed expected '$($tc.GetAttribute('suppressed'))' got '$got'" }
    }
    if ($ok -and $tc.HasAttribute('check_blindspot-triggered')) {
        $wantCB = [bool]::Parse($tc.GetAttribute('check_blindspot-triggered'))
        $gotCB = if ($llmLog -and $null -ne $llmLog.check_blindspot_triggered) { [bool]$llmLog.check_blindspot_triggered } else { $false }
        $ok = ($gotCB -eq $wantCB)
        if (-not $ok) { $detail += " | check_blindspot_triggered expected $wantCB got $gotCB" }
    }
    if ($ok -and $tc.HasAttribute('sent-contains')) {
        # script-drilldown spec 13.4: assert the numbered list SENT to the LLM
        # (Log.sent) carries a marker in at least one entry (e.g. the
        # <script:basename> DisplayText prefix). No log => nothing was sent.
        $wantSent = $tc.GetAttribute('sent-contains')
        $sentItems = @()
        if ($llmLog -and $null -ne $llmLog.sent) { $sentItems = @($llmLog.sent | ForEach-Object { "$_" }) }
        $sentOk = ($sentItems | Where-Object { $_.Contains($wantSent) }).Count -gt 0
        if (-not $sentOk) {
            $ok = $false
            $detail += " | sent list missing '$wantSent' (sent: $(($sentItems -join ' | ')))"
        }
    }
    if ($ok -and $tc.HasAttribute('block-contains')) {
        # 2026-10-20: assert markers in the human-readable reconciliation block that
        # the run log AND the production .log would carry (Format-LlmLogBlock). A
        # marker prefixed with '!' must be ABSENT (guards against rendering a fake
        # empty LLM exchange for a path that never called the LLM).
        $blockText = ''
        if ($llmLog -and (Get-Command Format-LlmLogBlock -ErrorAction SilentlyContinue)) {
            $blockText = Format-LlmLogBlock -Result $result -LlmLog $llmLog
        }
        foreach ($marker in ($tc.GetAttribute('block-contains') -split ';')) {
            $m = $marker.Trim(); if (-not $m) { continue }
            if ($m.StartsWith('!')) {
                $bad = $m.Substring(1)
                if ($blockText.Contains($bad)) { $ok = $false; $detail += " | block unexpectedly contains '$bad'" }
            }
            elseif (-not $blockText.Contains($m)) { $ok = $false; $detail += " | block missing '$m'" }
        }
    }
    # ------------------------------------------------------------------
    # llm_third_opinion (2026-09-30 pair) assertions. The llm2 sub-object is
    # ABSENT (null) whenever the pair was not armed for this case - that is
    # the byte-identical-records guarantee - so llm2-present="false" is the
    # regression assertion, and the field assertions only make sense when it
    # is present.
    # ------------------------------------------------------------------
    if ($ok -and $tc.HasAttribute('llm2-present')) {
        $wantP = [bool]::Parse($tc.GetAttribute('llm2-present'))
        $gotP = ($llmLog -and $null -ne $llmLog.llm2)
        $ok = ($gotP -eq $wantP)
        if (-not $ok) { $detail += " | llm2-present expected $wantP got $gotP" }
    }
    if ($ok -and $tc.HasAttribute('llm2-verdict')) {
        $got = if ($llmLog -and $llmLog.llm2) { "$($llmLog.llm2.verdict)" } else { '<absent>' }
        $ok = ($got -eq $tc.GetAttribute('llm2-verdict'))
        if (-not $ok) { $detail += " | llm2-verdict expected $($tc.GetAttribute('llm2-verdict')) got $got" }
    }
    if ($ok -and $tc.HasAttribute('llm2-compare')) {
        $got = if ($llmLog -and $llmLog.llm2) { "$($llmLog.llm2.compare)" } else { '<absent>' }
        $ok = ($got -eq $tc.GetAttribute('llm2-compare'))
        if (-not $ok) { $detail += " | llm2-compare expected $($tc.GetAttribute('llm2-compare')) got $got" }
    }
    if ($ok -and $tc.HasAttribute('llm2-mocked')) {
        $wantM = [bool]::Parse($tc.GetAttribute('llm2-mocked'))
        $gotM = ($llmLog -and $llmLog.llm2 -and [bool]$llmLog.llm2.mocked)
        $ok = ($gotM -eq $wantM)
        if (-not $ok) { $detail += " | llm2-mocked expected $wantM got $gotM" }
    }
    Record-Result -Ok $ok -Name $name -Detail $detail
    Write-CaseLog -Name $name -Ok $ok -Result $result -LlmLog $llmLog -Mode 'classify'
}

# Final cleanup: never leave the mock armed in the caller's environment.
Remove-Item Env:\PRETOOLHOOK_LLMREVIEW_MOCK -ErrorAction SilentlyContinue
Remove-Item Env:\PRETOOLHOOK_LLMREVIEW_MOCK2 -ErrorAction SilentlyContinue

# =============================================================================
# SUMMARY - totals always print; the failed list prints only when non-empty.
# Exit 0 = all green, exit 1 = at least one failure (CI-friendly).
# =============================================================================
Write-Host ""
Write-Host "========================================"
Write-Host "LLM-Review Fixture Run Complete"
Write-Host "Total: $total  Passed: $passed  Failed: $failed"
Write-Host "Run log: $runLogPath"
if ($failures.Count -gt 0) {
    Write-Host "Failed:" -ForegroundColor Red
    foreach ($f in $failures) { Write-Host "  $($f.Name)" -ForegroundColor Red }
}
Write-Host "========================================"
if ($failed -gt 0) { exit 1 } else { exit 0 }
