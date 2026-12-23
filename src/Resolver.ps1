<#
.SYNOPSIS
    Pattern matching engine — classifies a single sub-command against config.json.

.DESCRIPTION
    Resolver.ps1 provides Resolve-Command, which takes a sub-command string, its
    detected domain, and the pre-compiled Config object (from ConfigLoader.ps1).
    It matches the command against explicit read_only/modifying regex patterns first,
    then falls back to verb-based classification (PowerShell) or prefix-based
    classification (AWS CLI), and finally returns an allow/ask decision.

    Match order per domain:
      1. Explicit "read_only" entries (compiled regex)
      1a.5. Explicit "strictness_gated" entries (allow in normal/loose, ask in strict
            per Get-EffectiveStrictness)
      2. Explicit "modifying" entries (compiled regex)
      3. Verb-based classification (PowerShell / AWS domains only)
      4. Fallback: ask with reason "unknown command" (or "static method not on
         allowlist: [Type]::Method (...)" when the command is an unallowlisted
         static .NET method call)
#>

# Step 0g-delete (R2, 2026-09-18): canonical list of deletion commands. A
# sub-command whose first token (basename, extension stripped, case-insensitive)
# is in this set enters the path-aware deletion branch: if EVERY extracted target
# canonicalizes under an editable path / CWD / temp form it is allowed (tier
# editable_delete); system/foreign/unresolvable targets still ask. Domain-agnostic
# — 'rm' (Linux) and 'Remove-Item' (PowerShell) both enter the branch. Single
# obvious place to extend (same pattern as $script:LlmGuardWriterCommands).
$script:PathPolicyDeleters = @(
    'remove-item', 'rm', 'del', 'ri', 'erase', 'rd', 'rmdir', 'unlink', 'clear-content'
)

function Get-EffectiveStrictness {
    <#
    .SYNOPSIS
        Resolve the effective modifying_strictness for a command domain.
    .DESCRIPTION
        Guard rule: a global 'strict' or 'loose' (global_modifying_strictness)
        forces ALL domains. The normal family ('normal' and 'normal_override_llm',
        2026-10-16) defers: a domain's own modifying_strictness applies when
        present; domains without one INHERIT the global normal-family value
        (so a 'normal_override_llm' global turns the mode ON everywhere unless
        a domain/entry opts out explicitly).
        Used by the strictness_gated tier, AWS flag-stripping, and
        parameter_commands unrecognized-value handling.
        Path policy (Parser.ps1) intentionally stays on the global value.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [PSCustomObject]$Config,

        [Parameter(Mandatory = $true)]
        [string]$Domain,

        # Optional parameter_commands entry carrying its own modifying_strictness.
        # Consulted AFTER the global guard and BEFORE the domain value (2026-09-16
        # subcommand framework). Existing callers pass nothing -> unchanged behavior.
        $Entry = $null
    )

    # strict/loose still FORCE every domain (unchanged law); the normal family
    # ('normal' | 'normal_override_llm') defers to entry -> domain -> global.
    $g = if ($Config.global_modifying_strictness) { $Config.global_modifying_strictness } else { 'normal' }
    if ($g -eq 'strict' -or $g -eq 'loose') { return $g }

    if ($Entry -and (Get-Member -InputObject $Entry -Name 'modifying_strictness' -MemberType NoteProperty -ErrorAction SilentlyContinue)) {
        return $Entry.modifying_strictness
    }

    foreach ($key in $Config.commands.PSObject.Properties.Name) {
        if ($key.ToLowerInvariant() -eq $Domain.ToLowerInvariant()) {
            $dom = $Config.commands.$key
            if (Get-Member -InputObject $dom -Name 'modifying_strictness' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
                return $dom.modifying_strictness
            }
            break
        }
    }
    # CHANGED (D4, 2026-10-16): absent domain key INHERITS the global normal-family
    # value (was hardcoded 'normal'). Identical for legacy configs (global 'normal').
    return $g
}

# =============================================================================
# Slice 1b (v6 spec 3.4): Stdin-Consumer Gate machinery
#
# New-ResolveContext: per-sub-command stdin context carried through every
# Resolve-Command recursion (INV: every recursive call forwards -Ctx).
# Expand-CommandWrapper: local + remote wrapper peeling (F6/P4/P6).
# ConvertTo-GateAsk: canonical fail-closed gate ask (MatchedPattern
# 'stdin-consumer-gate', Tier 'unclassified').
# Invoke-StdinConsumerGate: Step 0a branches 1-7 (spec 3.4.1).
# =============================================================================

# Always-ask code/DB/JVM/command-language stdin sinks (spec 3.4.1 branch 5, P8).
$script:StdinProgramSinks = @(
    'node','ruby','perl','php','groovy','lua','rscript','osascript','cscript','wscript',
    'psql','mysql','sqlcmd','sqlite3','mongosh','diskpart','wmic','netsh','ftp','sftp',
    'telnet','dc','ed','ex','openssl','tclsh','wish','expect','irb','jshell','julia',
    'deno','bun','r','gdb','lldb','sqlplus','at','batch','crontab','mail','mailx',
    'redis-cli','parallel'
)

# Closed DATA_STDIN_CONSUMERS allowlist (spec 3.4.1 branch 6, F9). Prefix groups
# (ConvertFrom-*, ConvertTo-*, Select-*, Format-*, Out-*, Write-*, Export-*) are
# matched separately via $script:DataStdinConsumerPrefixes.
$script:DataStdinConsumers = @(
    'foreach-object','where-object','get-member','get-unique','measure-object',
    'sort-object','group-object','compare-object','tee-object','set-content',
    'add-content',
    'cat','head','tail','grep','egrep','fgrep','rg','findstr','sort','uniq','wc',
    'cut','tr','paste','column','fold','fmt','nl','od','xxd','hexdump','sha256sum',
    'sha1sum','md5sum','base64','jq','yq','more','less','clip','tee',
    'sed','awk','gawk','mawk','nawk'
)
$script:DataStdinConsumerPrefixes = @(
    'convertfrom-','convertto-','select-','format-','out-','write-','export-'
)

# Interpreter/wrapper heads (spec 3.4.2 xargs taint, P4; also 2.5h reject list).
$script:ShellInterpWrapperHeads = @(
    'bash','sh','zsh','dash','ksh','mksh','fish','csh','tcsh','pwsh','powershell',
    'cmd','iex','invoke-expression','python','python3','py','node','ruby','perl',
    'php','groovy','lua','rscript','osascript','cscript','wscript','env','sudo',
    'doas','xargs','nohup','timeout','nice','ionice','stdbuf','setsid','exec',
    'command','wsl','busybox','ssh','docker','kubectl'
)

# Unicode dash chars for flag normalization (ASCII-only source file).
$script:UnicodeDashRegex = [regex]::new('[' + [char]0x2013 + [char]0x2014 + [char]0x2015 + ']')

function New-ResolveContext {
    <#
    .SYNOPSIS
        Build the per-sub-command stdin context (spec 3.4.1).
    #>
    param(
        [bool]$HasStdinSource = $false,
        $StdinText = $null,
        [bool]$StdinIsLiteral = $false,
        [bool]$IsPipelineSink = $false,
        [string]$ResolvedExecutable = '',
        [bool]$IsRemote = $false,
        [int]$Depth = 0,
        [bool]$ArgsFromStdin = $false,
        [bool]$StdinLiteralDouble = $false,
        [string]$Cwd = ''
    )
    return [PSCustomObject]@{
        HasStdinSource     = $HasStdinSource
        StdinText          = $StdinText
        StdinIsLiteral     = $StdinIsLiteral
        IsPipelineSink     = $IsPipelineSink
        ResolvedExecutable = $ResolvedExecutable
        IsRemote           = $IsRemote
        Depth              = $Depth
        ArgsFromStdin      = $ArgsFromStdin
        StdinLiteralDouble = $StdinLiteralDouble
        Cwd                = $Cwd
    }
}

function Copy-ResolveContext {
    param([PSCustomObject]$Ctx)
    if (-not $Ctx) { return New-ResolveContext }
    return New-ResolveContext -HasStdinSource $Ctx.HasStdinSource -StdinText $Ctx.StdinText `
        -StdinIsLiteral $Ctx.StdinIsLiteral -IsPipelineSink $Ctx.IsPipelineSink `
        -ResolvedExecutable $Ctx.ResolvedExecutable -IsRemote $Ctx.IsRemote `
        -Depth $Ctx.Depth -ArgsFromStdin $Ctx.ArgsFromStdin `
        -StdinLiteralDouble ([bool]$Ctx.StdinLiteralDouble) `
        -Cwd ([string]$Ctx.Cwd)
}

function ConvertTo-GateAsk {
    param([string]$Command, [string]$Reason)
    return [PSCustomObject]@{
        Command        = $Command
        Decision       = 'ask'
        Reason         = $Reason
        MatchedPattern = 'stdin-consumer-gate'
        Risk           = 'unknown'
        Tier           = 'unclassified'
    }
}

function Get-SinkHeadInfo {
    # Head token of a (possibly path/extension-quoted) program, canonicalized
    # through $script:PsAliasCanonical, with Unicode dashes normalized on flags.
    param([string]$Command)
    $toks = @(Get-ShellTokens -Text $Command)
    if ($toks.Count -eq 0) { return @{ Head = ''; Tokens = @() } }
    # A quoted wrapper string can arrive as ONE token ("'sudo bash -s'"): the
    # head is its first whitespace-delimited word. Use the shared head boundary
    # so tight alias forms ('%{$_}', '?{...}') are recognized as aliases too.
    $headMatch = $script:HeadTokenRegex.Match("$($toks[0])")
    if ($headMatch.Success) { $head = $headMatch.Groups[1].Value }
    else { $head = "$($toks[0])" -split '\s+' | Select-Object -First 1 }
    $head = $head -replace '(?i)\\$', ''
    $head = $head -replace '(?i)\.(exe|bat|cmd)$', ''
    $head = $head -replace '^.*[\\/]', ''
    $hl = $head.ToLowerInvariant()
    if ($script:PsAliasCanonical.ContainsKey($hl)) { $hl = $script:PsAliasCanonical[$hl].ToLowerInvariant() }
    $norm = @($toks | ForEach-Object { $script:UnicodeDashRegex.Replace("$_", '-') })
    return @{ Head = $hl; Tokens = $norm }
}

function Get-RawShellTokens {
    # v6 Slice 3: whitespace tokenizer that PRESERVES surrounding quotes.
    # Get-ShellTokens strips them, but the Form 1 -c eligibility check must see
    # the RAW token (quotes are part of the shell-invariance contract).
    param([string]$Text)
    $tokens = New-Object System.Collections.Generic.List[string]
    if (-not $Text) { return $tokens.ToArray() }
    $cur = ''
    $inSingle = $false
    $inDouble = $false
    for ($i = 0; $i -lt $Text.Length; $i++) {
        $ch = $Text[$i]
        if ($ch -eq "'" -and -not $inDouble) { $inSingle = -not $inSingle; $cur += $ch; continue }
        if ($ch -eq '"' -and -not $inSingle) { $inDouble = -not $inDouble; $cur += $ch; continue }
        if ((-not $inSingle -and -not $inDouble) -and ($ch -eq ' ' -or $ch -eq "`t")) {
            if ($cur.Length -gt 0) { $tokens.Add($cur); $cur = '' }
            continue
        }
        $cur += $ch
    }
    if ($cur.Length -gt 0) { $tokens.Add($cur) }
    return $tokens.ToArray()
}

function Remove-ShellQuotes {
    param([string]$Token)
    return ("$Token" -replace "['`"]", '')
}

function Get-PythonInvocation {
    <#
    .SYNOPSIS
        v6 Slice 3 (spec 3.4.4, F8/P3): parse a python-family command line.
        Interpreter flags are counted STRICTLY before the first of -c, -m, -,
        --, or a script positional (V3-R11: 'python - -I' has -I as a script
        arg). Short bundles expand (-BI -> B,I; -ic -> i + -c); -W/-X consume a
        value. Case-sensitive: lowercase i = inspect, uppercase I/P = isolated.
    #>
    param([string]$Command)
    $toks = @(Get-RawShellTokens -Text $Command)
    $flags = New-Object System.Collections.Generic.List[string]
    $mode = 'none'
    $rawCode = ''
    $positional = ''
    $i = 1
    while ($i -lt $toks.Count) {
        $raw = "$($toks[$i])"
        $u = Remove-ShellQuotes -Token $raw
        if ($u -eq '-') { $mode = 'stdin'; break }
        if ($u -eq '-c') {
            $mode = 'c'
            if (($i + 1) -lt $toks.Count) { $rawCode = "$($toks[$i + 1])" }
            break
        }
        if ($u -eq '-m') { $mode = 'script'; break }
        if ($u -eq '--') {
            if (($i + 1) -lt $toks.Count) {
                $nx = Remove-ShellQuotes -Token "$($toks[$i + 1])"
                if ($nx -eq '-') { $mode = 'stdin' }
                else { $mode = 'script'; $positional = $nx }
            }
            break
        }
        if ($u.StartsWith('--')) { $i++; continue }   # long option: never a bundle
        if ($u.StartsWith('-') -and $u.Length -gt 1) {
            $chars = $u.Substring(1)
            $skipNext = $false
            for ($j = 0; $j -lt $chars.Length; $j++) {
                $ch = $chars[$j]
                if ($ch -eq 'c') {
                    $mode = 'c'
                    if ($j -lt ($chars.Length - 1)) { $rawCode = $chars.Substring($j + 1) }
                    elseif (($i + 1) -lt $toks.Count) { $rawCode = "$($toks[$i + 1])" }
                    $skipNext = $true
                    break
                }
                if ($ch -eq 'W' -or $ch -eq 'X') {
                    if ($j -eq ($chars.Length - 1) -and ($i + 1) -lt $toks.Count) { $skipNext = $true }
                    $flags.Add("$ch") | Out-Null
                    break
                }
                $flags.Add("$ch") | Out-Null
            }
            if ($mode -eq 'c') { break }
            if ($skipNext) { $i++ }
            $i++
            continue
        }
        # non-flag positional: script operand
        $mode = 'script'
        $positional = $u
        break
    }
    # -ccontains: case-SENSITIVE membership (i vs I distinction, D4/V3-R11).
    $isolated = ($flags -ccontains 'I') -or ($flags -ccontains 'P')
    $inspect = $flags -ccontains 'i'
    return @{
        Mode          = $mode
        RawCodeToken  = $rawCode
        InterpFlags   = $flags.ToArray()
        IsIsolated    = [bool]$isolated
        Inspect       = [bool]$inspect
        Positional    = $positional
    }
}

function Test-PythonForm1Invariant {
    <#
    .SYNOPSIS
        v6 Slice 3 (D3, V2-B5/V3-B1): the raw -c token is shell-invariant only
        when it excludes smart quotes (U+2018..U+201E) and matches exactly one
        of the two Form 1 regexes (single-quoted also rejects a trailing \').
    #>
    param([string]$RawToken)
    $t = "$RawToken"
    if (-not $t) { return $false }
    if ($t -match "[\u2018-\u201E]") { return $false }
    # Single-quoted form: an inner ' (incl. bash '' concatenation) or a
    # trailing \' breaks shell invariance. An inner " is shell-invariant
    # inside single quotes (bash performs no substitution there) and is
    # certified by the AST checker itself -- the pinned checker-verdict
    # cases (PY-13..PY-66) all use single-quoted -c code with inner "
    # (JSON literals etc.), so the spec sample's negated-class " is a
    # typo relative to the executable contract. Deviation recorded in
    # PROGRESS.md.
    if ($t -match "^'[^'\u2018-\u201E]*'$") {
        if ($t.EndsWith("\'")) { return $false }
        return $true
    }
    if ($t -match '^"[^$`\\"!%\u2018-\u201E]*"$') { return $true }
    return $false
}

function Get-PythonForm1Code {
    # Extract the code text from a Form-1-validated raw token. The double-quoted
    # regex already forbids $ ` \ " ! %, so no unescaping is required.
    param([string]$RawToken)
    $t = "$RawToken"
    if ($t.Length -lt 2) { return '' }
    return $t.Substring(1, $t.Length - 2)
}

function Test-PythonInterpreterTrusted {
    <#
    .SYNOPSIS
        v6 Slice 3 Gate 2 (D2/B9/V2-M5): bare python/python3/py(.exe) always
        trusted; otherwise GetFullPath-canonicalized non-UNC / non-\\?\ /
        non-WindowsApps path must match an anchored trusted_interpreters regex.
    #>
    param([string]$RawProgram, $SafePython)
    $p = "$RawProgram".Trim().Trim('"', "'")
    if (-not $p) { return $false }
    if ($p -imatch '^(python|python3|py)(\.exe)?$') { return $true }
    if ($p.StartsWith('\\')) { return $false }
    $full = $p
    try { $full = [System.IO.Path]::GetFullPath($p) } catch { return $false }
    if ($full.StartsWith('\\')) { return $false }
    if ($full -imatch '\\WindowsApps(\\|$)') { return $false }
    if ($SafePython -and $SafePython.CompiledInterpreters) {
        foreach ($rx in $SafePython.CompiledInterpreters) {
            if ($rx.IsMatch($full)) { return $true }
        }
    }
    return $false
}

function Get-SafePythonConfig {
    # Return the compiled safe_expressions.python object, or $null.
    param($Config)
    if ($Config -and $Config._compiled -and
        $Config._compiled.PSObject.Properties['safePython']) {
        return $Config._compiled.safePython
    }
    return $null
}

function Invoke-InlinePythonCheck {
    <#
    .SYNOPSIS
        v6 Slice 3 (spec 3.4.4): certify $Code via py_ast_check.py. Honors the
        $script:PyAstCheckOverride mock seam FIRST, then bounds / per-call cap /
        isolation / cd-taint guards, then spawns the checker with a timeout.
        Tier map (INV-6): certified -> read_only allow; concrete offense ->
        modifying ask; indeterminate -> unclassified ask.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Command,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Code,
        [Parameter(Mandatory = $true)]$Inv,
        [Parameter(Mandatory = $true)]$Config
    )
    $sp = Get-SafePythonConfig -Config $Config
    $mk = {
        param($d, $r, $mp, $t)
        [PSCustomObject]@{
            Command        = $Command
            Decision       = $d
            Reason         = $r
            MatchedPattern = $mp
            Risk           = $(if ($d -eq 'allow') { 'none' } else { 'unknown' })
            Tier           = $t
        }
    }
    if (-not $sp -or -not $sp.Enabled) {
        return & $mk 'ask' 'python inline check unavailable (fail-closed)' 'python-disabled' 'unclassified'
    }

    $cwdVal = ''
    if (-not $Inv.IsIsolated) { $cwdVal = "$($Config._cwd)" }
    $req = @{
        code                = $Code
        cwd                 = $cwdVal
        allowed_modules     = @($sp.AllowedModules)
        allowed_calls_extra = @($sp.AllowedCallsExtra)
        denied_calls        = @($sp.DeniedCalls)
    }
    $reqJson = ConvertTo-Json -InputObject $req -Compress -Depth 4

    # -- Mock seam (Run-Tests.ps1 contract): replaces the whole checker call --
    $ov = $script:PyAstCheckOverride
    if ($ov) {
        if ($ov.Contains('Log')) { [void]$ov['Log'].Add($reqJson) }
        switch ("$($ov['Mode'])") {
            'Safe' { return & $mk 'allow' 'python inline code certified read-only (override)' 'python-ast' 'read_only' }
            'Unsafe' { return & $mk 'ask' "python inline code unsafe: $($ov['Offense'])" 'python-ast' 'modifying' }
            'SyntaxError' { return & $mk 'ask' 'python inline check indeterminate: SyntaxError' 'python-ast' 'unclassified' }
            'Timeout' { return & $mk 'ask' 'python inline check indeterminate: checker timed out' 'python-ast' 'unclassified' }
            'MalformedJson' { return & $mk 'ask' 'python inline check indeterminate: malformed checker output' 'python-ast' 'unclassified' }
            'MissingPython' { return & $mk 'ask' 'python inline check indeterminate: checker interpreter missing' 'python-ast' 'unclassified' }
            default { return & $mk 'ask' 'python inline check indeterminate: unknown override mode' 'python-ast' 'unclassified' }
        }
    }

    # -- Guards (INV-6: every indeterminate outcome is unclassified) --
    if ([System.Text.Encoding]::UTF8.GetByteCount($Code) -gt [int]$sp.MaxCodeBytes) {
        return & $mk 'ask' "python code exceeds max_code_bytes=$($sp.MaxCodeBytes)" 'python-bounds' 'unclassified'
    }
    if ([int]$script:PyAstChecksUsed -ge [int]$sp.MaxChecksPerCommand) {
        return & $mk 'ask' "inline python check budget exceeded (max_checks_per_command=$($sp.MaxChecksPerCommand))" 'python-budget' 'unclassified'
    }
    if ($sp.RequireIsolated -and -not $Inv.IsIsolated) {
        return & $mk 'ask' 'python invocation not isolated (require_isolated)' 'python-isolation' 'unclassified'
    }
    if (-not $Inv.IsIsolated -and $script:CwdChangedInCall) {
        return & $mk 'ask' 'working directory changed in this tool call (CwdChangedInCall)' 'python-cwd-taint' 'unclassified'
    }
    $interp = "$($sp.InterpreterPath)"
    if (-not $interp -or -not (Test-Path -LiteralPath $interp)) {
        return & $mk 'ask' 'python inline check indeterminate: checker interpreter not found' 'python-missing-interpreter' 'unclassified'
    }
    [int]$script:PyAstChecksUsed = [int]$script:PyAstChecksUsed + 1

    # -- Spawn: <interp> -I -S -X utf8 <checker> (B10, UTF-8 streams) --
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $interp
    $psi.Arguments = '-I -S -X utf8 "' + $sp.CheckerExecutablePath + '"'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    # StandardInputEncoding/StandardOutputEncoding/StandardErrorEncoding exist
    # only on .NET Core (pwsh 7). powershell.exe 5.1 lacks the properties, so
    # guard them; stdout is decoded explicitly via a UTF-8 StreamReader below
    # so both runtimes read the checker's -X utf8 output identically.
    if ($psi.PSObject.Properties['StandardInputEncoding']) {
        $psi.StandardInputEncoding = $utf8
        $psi.StandardOutputEncoding = $utf8
        $psi.StandardErrorEncoding = $utf8
    }
    $proc = $null
    $out = ''
    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
        $inBytes = $utf8.GetBytes($reqJson)
        $proc.StandardInput.BaseStream.Write($inBytes, 0, $inBytes.Length)
        $proc.StandardInput.BaseStream.Flush()
        $proc.StandardInput.Close()
        if (-not $proc.WaitForExit([int]$sp.TimeoutMs)) {
            try { $proc.Kill() } catch { }
            return & $mk 'ask' 'python inline check indeterminate: checker timed out' 'python-timeout' 'unclassified'
        }
        $reader = New-Object System.IO.StreamReader($proc.StandardOutput.BaseStream, $utf8)
        $out = $reader.ReadToEnd()
        $reader.Dispose()
    }
    catch {
        return & $mk 'ask' ('python inline check indeterminate: ' + $_.Exception.Message) 'python-spawn-error' 'unclassified'
    }
    finally {
        if ($proc) { try { $proc.Dispose() } catch { } }
    }

    $obj = $null
    try { $obj = ConvertFrom-Json "$out" } catch { $obj = $null }
    if (-not $obj -or -not $obj.PSObject.Properties['parse_ok']) {
        return & $mk 'ask' 'python inline check indeterminate: malformed checker output' 'python-malformed' 'unclassified'
    }
    if (-not [bool]$obj.parse_ok) {
        $off = "$($obj.offense)"
        if (-not $off) { $off = 'SyntaxError' }
        return & $mk 'ask' "python inline check indeterminate: $off" 'python-ast' 'unclassified'
    }
    if ([bool]$obj.safe) {
        return & $mk 'allow' 'python inline code certified read-only' 'python-ast' 'read_only'
    }
    $off2 = "$($obj.offense)"
    if (-not $off2) { $off2 = 'unspecified offense' }
    return & $mk 'ask' "python inline code unsafe: $off2" 'python-ast' 'modifying'
}

function Invoke-PythonInlinePath {
    <#
    .SYNOPSIS
        v6 Slice 3 normal-path Form 1 interception (before the CLI_Tools
        parameter lookup): python-family head + Mode 'c' -> inspect guard,
        trust check, Form 1 quoting check, then the AST hook. Returns $null to
        fall through (Mode none/script/stdin keep the existing resolution).
    #>
    param([string]$Command, $Config)
    $sp = Get-SafePythonConfig -Config $Config
    if (-not $sp -or -not $sp.Enabled) { return $null }
    $hi = Get-SinkHeadInfo -Command $Command
    $headLc = "$($hi.Head)".ToLowerInvariant()
    $headIsPy = ($headLc -in @('python', 'python3', 'py'))
    if (-not $headIsPy) {
        # Path-shaped interpreter heads (C:\Python314\python.exe, ./python3,
        # /usr/bin/python) are still the python family; they must reach the
        # trust check (python-untrusted ask) rather than 'unknown command'.
        if ($headLc -match '(?:^|[/\\])(python|python3|py)(\.exe|\.cmd|\.bat)?$') { $headIsPy = $true }
    }
    if (-not $headIsPy) { return $null }
    $rawToks = @(Get-RawShellTokens -Text $Command)
    $rawProg = ''
    if ($rawToks.Count -gt 0) { $rawProg = "$($rawToks[0])" }
    $inv = Get-PythonInvocation -Command $Command
    $mkAsk = {
        param($r, $mp)
        [PSCustomObject]@{
            Command        = $Command
            Decision       = 'ask'
            Reason         = $r
            MatchedPattern = $mp
            Risk           = 'unknown'
            Tier           = 'unclassified'
        }
    }
    if ($inv.Inspect) {
        return & $mkAsk 'python -i reads further code from stdin (fail-closed)' 'python-inspect'
    }
    if (-not (Test-PythonInterpreterTrusted -RawProgram $rawProg -SafePython $sp)) {
        return & $mkAsk "python interpreter not trusted: $rawProg" 'python-untrusted'
    }
    if ($inv.Mode -ne 'c') { return $null }
    if (-not (Test-PythonForm1Invariant -RawToken $inv.RawCodeToken)) {
        return & $mkAsk 'python -c quoting is not shell-invariant (fail-closed)' 'python-noninvariant'
    }
    $code = Get-PythonForm1Code -RawToken $inv.RawCodeToken
    return Invoke-InlinePythonCheck -Command $Command -Code $code -Inv $inv -Config $Config
}

function ConvertTo-AwkBlankedProgram {
    <#
    .SYNOPSIS
        v6 Slice 1c (spec P5): blank string literals, comments, and REGEX-POSITION
        /.../ literals in an awk program so the reject-pattern scan cannot be
        fooled by payloads hidden inside strings/comments, while division
        (4 / 2) and regex-position slashes are told apart.
    .OUTPUTS
        The blanked program (same length; blanks are spaces).
    #>
    param([string]$Program)
    $sb = New-Object System.Text.StringBuilder
    $n = $Program.Length
    $lastSig = ''
    $lastWord = ''
    $i = 0
    while ($i -lt $n) {
        $c = $Program[$i]
        if ($c -eq '"' -or $c -eq "'") {
            $q = $c
            [void]$sb.Append(' '); $i++
            while ($i -lt $n -and $Program[$i] -ne $q) {
                if ($Program[$i] -eq '\' -and ($i + 1) -lt $n) { [void]$sb.Append(' '); $i++ }
                [void]$sb.Append(' '); $i++
            }
            if ($i -lt $n) { [void]$sb.Append(' '); $i++ }
            $lastSig = '"'; $lastWord = ''
            continue
        }
        if ($c -eq '#') {
            while ($i -lt $n -and $Program[$i] -ne "`n") { [void]$sb.Append(' '); $i++ }
            continue
        }
        if ($c -eq '/') {
            $regexPos = ($lastSig -eq '' -or $lastSig -in @('(', ',', '{', '}', ';', '!', '~', '?', ':', '[', '&', '|', "`n"))
            if (-not $regexPos -and $lastWord -in @('print', 'printf', 'return', 'in')) { $regexPos = $true }
            if ($regexPos) {
                $j = $i + 1; $ok = $false
                while ($j -lt $n) {
                    $cj = $Program[$j]
                    if ($cj -eq '\') { $j += 2; continue }
                    if ($cj -eq "`n") { break }
                    if ($cj -eq '/') { $ok = $true; break }
                    $j++
                }
                if ($ok) {
                    for ($k = $i; $k -le $j; $k++) { [void]$sb.Append(' ') }
                    $i = $j + 1; $lastSig = '/'; $lastWord = ''
                    continue
                }
            }
            [void]$sb.Append($c); $i++; $lastSig = '/'; $lastWord = ''
            continue
        }
        if ($c -match '[A-Za-z_]') {
            $wb = New-Object System.Text.StringBuilder
            while ($i -lt $n -and $Program[$i] -match '[A-Za-z0-9_]') {
                [void]$wb.Append($Program[$i]); [void]$sb.Append($Program[$i]); $i++
            }
            $lastWord = $wb.ToString(); $lastSig = 'w'
            continue
        }
        [void]$sb.Append($c)
        if ($c -match '\S') { $lastSig = "$c"; $lastWord = '' }
        $i++
    }
    return $sb.ToString()
}

function Test-AwkPrintRedirect {
    <#
    .SYNOPSIS
        True when a blanked awk program contains an UNPARENTHESIZED print/printf
        followed (at paren depth 0, before ';' or newline) by a single '|' (pipe
        to command) or '>' (file redirect). 'print (expr)' and 'a || b' are safe.
    #>
    param([string]$Text)
    $mm = [regex]::Matches($Text, '\bprint(?:f)?\b')
    foreach ($m in $mm) {
        $depth = 0
        $j = $m.Index + $m.Length
        $n = $Text.Length
        while ($j -lt $n) {
            $c = $Text[$j]
            if ($c -eq '(') { $depth++ }
            elseif ($c -eq ')') { if ($depth -eq 0) { break }; $depth-- }
            elseif ($depth -eq 0) {
                if ($c -eq ';' -or $c -eq "`n") { break }
                if ($c -eq '|') {
                    if (($j + 1) -lt $n -and $Text[$j + 1] -eq '|') { $j += 2; continue }
                    return $true
                }
                if ($c -eq '>') { return $true }
            }
            $j++
        }
    }
    return $false
}

function Test-SedProgramSafety {
    <#
    .SYNOPSIS
        v6 Slice 1c (spec P5): delimiter-aware sed program scanner. Rejects
        command-position e/w/W (execute / write) and s/// commands carrying the
        e or w flag. Returns $null when safe, else a reason string.
    #>
    param([string]$Program)
    $n = $Program.Length
    $i = 0
    $cmdPos = $true
    while ($i -lt $n) {
        $c = $Program[$i]
        if ($c -match '\s') { $i++; continue }
        if ($c -eq ';' -or $c -eq "`n" -or $c -eq '{' -or $c -eq '}') { $cmdPos = $true; $i++; continue }
        if ($cmdPos) {
            if ($c -eq '#') {
                while ($i -lt $n -and $Program[$i] -ne "`n") { $i++ }
                continue
            }
            if ($c -match '[0-9$,+~%]' -or $c -eq '$') { $i++; continue }
            if ($c -eq '/') {
                $j = $i + 1
                while ($j -lt $n -and $Program[$j] -ne '/') { if ($Program[$j] -eq '\') { $j++ }; $j++ }
                $i = $j + 1
                continue
            }
            if ($c -eq 'e' -or $c -eq 'w' -or $c -eq 'W') {
                return "sed command '$c' executes or writes (fail-closed)"
            }
            if ($c -eq 's') {
                $i++
                if ($i -ge $n) { break }
                $del = $Program[$i]
                $j = $i + 1
                while ($j -lt $n -and $Program[$j] -ne $del) { if ($Program[$j] -eq '\') { $j++ }; $j++ }
                if ($j -ge $n) { break }
                $j++
                while ($j -lt $n -and $Program[$j] -ne $del) { if ($Program[$j] -eq '\') { $j++ }; $j++ }
                if ($j -ge $n) { break }
                $j++
                $flags = ''
                while ($j -lt $n -and $Program[$j] -match '[0-9a-zA-Z]') { $flags += $Program[$j]; $j++ }
                if ($flags -match '[ew]') { return 'sed s command with e or w flag (fail-closed)' }
                $i = $j
                $cmdPos = $false
                continue
            }
            $cmdPos = $false
            $i++
            continue
        }
        $i++
    }
    return $null
}

function Test-AwkSedSafety {
    <#
    .SYNOPSIS
        v6 Slice 1c (spec P5): awk/sed program gate. Inspects the program text
        (flags first, then the program) for execution/write constructs.
    .OUTPUTS
        $null when safe (fall through to normal tiers), else
        @{ Tier; MatchedPattern; Reason } for the fail-closed ask.
    #>
    param([string[]]$Tokens, [int]$StartIdx, [string]$Head)
    $toks = @($Tokens | Select-Object -Skip $StartIdx)

    if ($Head -in @('awk', 'gawk', 'mawk', 'nawk')) {
        $programs = @(); $seenDD = $false; $firstPos = $null
        for ($i = 0; $i -lt $toks.Count; $i++) {
            $t = "$($toks[$i])"
            if ($seenDD) { if ($null -eq $firstPos) { $firstPos = $t }; continue }
            if ($t -eq '--') { $seenDD = $true; continue }
            if ($t.StartsWith('-') -and $t.Length -gt 1) {
                if ($t -cmatch '^-[fElioD]' -or $t -match '^--(file|exec|load|include|pretty-print|dump-variables)(=|$)') {
                    return @{ Tier = 'unclassified'; MatchedPattern = 'awk-program-file'; Reason = "awk program loaded from external source: $t (fail-closed)" }
                }
                if ($t -cmatch '^-e' -or $t -match '^--source(=|$)') {
                    if ($t -match '^--source=(.+)$') { $programs += $Matches[1] }
                    elseif ($t.Length -gt 2) { $programs += $t.Substring(2) }
                    elseif (($i + 1) -lt $toks.Count) { $i++; $programs += "$($toks[$i])" }
                    continue
                }
                if ($t -eq '-v' -or $t -eq '-F') { if (($i + 1) -lt $toks.Count) { $i++ }; continue }
                if ($t -cmatch '^-[vF]') { continue }
                continue
            }
            if ($null -eq $firstPos) { $firstPos = $t }
        }
        $prog = $null
        if ($programs.Count -gt 0) { $prog = ($programs -join ' ') }
        elseif ($null -ne $firstPos) { $prog = $firstPos }
        if ($null -eq $prog) { return $null }
        $blanked = ConvertTo-AwkBlankedProgram -Program $prog
        if ($blanked -match '@[A-Za-z_][A-Za-z0-9_]*\s*\(' -or $blanked -match '@(include|load)\b') {
            return @{ Tier = 'modifying'; MatchedPattern = 'awk-exec-or-write'; Reason = 'awk dynamic function invocation (fail-closed)' }
        }
        if ($blanked -match '\bsystem\s*\(') {
            return @{ Tier = 'modifying'; MatchedPattern = 'awk-exec-or-write'; Reason = 'awk system() invocation (fail-closed)' }
        }
        if ($blanked -match '\bclose\s*\(') {
            return @{ Tier = 'modifying'; MatchedPattern = 'awk-exec-or-write'; Reason = 'awk close() invocation (fail-closed)' }
        }
        if ($blanked -match '\|\&' -or $blanked -match '\|\s*getline\b') {
            return @{ Tier = 'modifying'; MatchedPattern = 'awk-exec-or-write'; Reason = 'awk getline from pipe (fail-closed)' }
        }
        if (Test-AwkPrintRedirect -Text $blanked) {
            return @{ Tier = 'modifying'; MatchedPattern = 'awk-exec-or-write'; Reason = 'awk print redirection (fail-closed)' }
        }
        return $null
    }

    # -- sed --
    $programs = @(); $seenDD = $false; $firstPos = $null
    for ($i = 0; $i -lt $toks.Count; $i++) {
        $t = "$($toks[$i])"
        if ($seenDD) { if ($null -eq $firstPos) { $firstPos = $t }; continue }
        if ($t -eq '--') { $seenDD = $true; continue }
        if ($t.StartsWith('--')) {
            if ($t -match '^--in-place(=|$)') {
                return @{ Tier = 'modifying'; MatchedPattern = 'sed -i'; Reason = 'sed in-place edit (fail-closed)' }
            }
            if ($t -match '^--(file|script)(=|$)') {
                return @{ Tier = 'unclassified'; MatchedPattern = 'sed-program-file'; Reason = 'sed script loaded from file (fail-closed)' }
            }
            continue
        }
        if ($t.StartsWith('-') -and $t.Length -gt 1) {
            $body = $t.Substring(1)
            if ($body -cmatch '^[a-zA-Z][a-zA-Z.]*$' -and $body.Contains('i')) {
                return @{ Tier = 'modifying'; MatchedPattern = 'sed -i'; Reason = 'sed in-place edit (fail-closed)' }
            }
            if ($body -cmatch '^f') {
                return @{ Tier = 'unclassified'; MatchedPattern = 'sed-program-file'; Reason = 'sed script loaded from file (fail-closed)' }
            }
            if ($body -cmatch '^e' -and $body.Length -gt 1) { $programs += $body.Substring(1); continue }
            if ($t -eq '-e') { if (($i + 1) -lt $toks.Count) { $i++; $programs += "$($toks[$i])" }; continue }
            continue
        }
        if ($null -eq $firstPos) { $firstPos = $t }
    }
    $prog = $null
    if ($programs.Count -gt 0) { $prog = ($programs -join ' ') }
    elseif ($null -ne $firstPos) { $prog = $firstPos }
    if ($null -eq $prog) { return $null }
    $bad = Test-SedProgramSafety -Program $prog
    if ($bad) {
        return @{ Tier = 'modifying'; MatchedPattern = 'sed-exec-or-write'; Reason = $bad }
    }
    return $null
}

function Expand-CommandWrapper {
    <#
    .SYNOPSIS
        Peel local (and, with -ForSinkNormalization, remote) command wrappers
        (spec 3.4.2, F6/P4/P6). Loops up to 5 layers.
    .OUTPUTS
        @{ CommandText; Ctx; Ask } - Ask is a resolution result to propagate
        (denied-env-var / xargs-stdin-args fail-closed asks), else $null.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Command,
        [PSCustomObject]$Ctx,
        [Parameter(Mandatory = $true)][PSCustomObject]$Config,
        [switch]$ForSinkNormalization
    )
    $cur = "$Command".Trim()
    # Strip stdin MARKERS (heredoc/here-string/input-redirect) before wrapper
    # peeling: the stdin SOURCE is already recorded in $Ctx; leaving the marker
    # tokens in makes the sink head/operand analysis see '<<EOF' as an operand.
    $cur = [regex]::Replace($cur, '<<<\s*(?:"[^"]*"|''[^'']*''|\S+)', ' ')
    $cur = [regex]::Replace($cur, "<<-?\s*\\?(?:'[^']+'|`"[^`"]+`"|\w+)[\s\S]*$", ' ')
    $cur = [regex]::Replace($cur, "(?<![0-9<&])<(?![<&(])\s*[^\s<>&|]+", ' ')
    $cur = $cur -replace '\s{2,}', ' '
    $cur = $cur.Trim()
    $curCtx = Copy-ResolveContext -Ctx $Ctx
    for ($layer = 0; $layer -lt 5; $layer++) {
        $toks = @(Get-ShellTokens -Text $cur)
        if ($toks.Count -eq 0) { break }
        # Quoted wrapper strings arrive as one token ("'sudo bash -s'"): split
        # the head token into head + implicit rest tokens.
        $headParts = @("$($toks[0])" -split '\s+')
        $head = $headParts[0] -replace '(?i)\.(exe|bat|cmd)$', ''
        $head = $head -replace '^.*[\\/]', ''
        $hl = $head.ToLowerInvariant()
        $rest = @(@($headParts | Select-Object -Skip 1) + @($toks | Select-Object -Skip 1))
        $next = $null

        # ---- local wrappers ----
        if ($hl -in @('sudo','doas')) {
            $valueFlags = @('-u','-g','-p','-c','-h','--user','--group','--prompt','--chdir','--host','--close-from','--login-class','--other-user')
            $i = 0
            while ($i -lt $rest.Count -and $rest[$i].StartsWith('-')) {
                $f = $rest[$i]; $i++
                if ($valueFlags -contains $f -and $i -lt $rest.Count) { $i++ }
            }
            if ($i -lt $rest.Count -and $rest[$i] -eq '--') { $i++ }
            if ($i -lt $rest.Count) { $cur = ($rest[$i..($rest.Count - 1)] -join ' '); continue }
            break
        }
        if ($hl -eq 'env') {
            $i = 0
            while ($i -lt $rest.Count) {
                $t = $rest[$i]
                if ($t -match '^([A-Za-z_][A-Za-z0-9_]*)=') {
                    if (Test-DeniedEnvVarName -Name $Matches[1]) {
                        return @{ CommandText = $cur; Ctx = $curCtx; Ask = [PSCustomObject]@{
                            Command = $Command; Decision = 'ask'
                            Reason = "denied env var in env wrapper: $($Matches[1]) (fail-closed)"
                            MatchedPattern = 'denied-env-var'; Risk = 'unknown'; Tier = 'modifying'
                        } }
                    }
                    $i++; continue
                }
                if ($t -eq '-S' -or $t -eq '--split-string') {
                    if (($i + 1) -lt $rest.Count) { $cur = $rest[$i + 1]; break }
                    break
                }
                if ($t.StartsWith('-')) { $i++; continue }
                break
            }
            if ($i -lt $rest.Count -and -not $rest[$i].StartsWith('-')) {
                $cur = ($rest[$i..($rest.Count - 1)] -join ' '); continue
            }
            if ($cur -ne "$Command".Trim()) { continue }
            break
        }
        if ($hl -in @('nohup','time','setsid','builtin','exec')) {
            $i = 0
            while ($i -lt $rest.Count -and $rest[$i].StartsWith('-') -and $rest[$i].Length -gt 1) { $i++ }
            if ($i -lt $rest.Count) { $cur = ($rest[$i..($rest.Count - 1)] -join ' '); continue }
            break
        }
        if ($hl -eq 'command') {
            if ($rest.Count -ge 2 -and $rest[0] -in @('-v','-V')) {
                return @{ CommandText = $cur; Ctx = $curCtx; Ask = [PSCustomObject]@{
                    Command = $Command; Decision = 'allow'
                    Reason = "command $($rest[0]) lookup (read-only)"
                    MatchedPattern = 'command'; Risk = 'none'; Tier = 'read_only'
                } }
            }
            $i = 0
            while ($i -lt $rest.Count -and $rest[$i].StartsWith('-')) { $i++ }
            if ($i -lt $rest.Count) { $cur = ($rest[$i..($rest.Count - 1)] -join ' '); continue }
            break
        }
        if ($hl -eq 'nice') {
            $i = 0
            while ($i -lt $rest.Count) {
                if ($rest[$i] -eq '-n' -and ($i + 1) -lt $rest.Count) { $i += 2; continue }
                if ($rest[$i] -match '^-n\d+$' -or $rest[$i] -match '^-\d+$') { $i++; continue }
                if ($rest[$i].StartsWith('-')) { $i++; continue }
                break
            }
            if ($i -lt $rest.Count) { $cur = ($rest[$i..($rest.Count - 1)] -join ' '); continue }
            break
        }
        if ($hl -eq 'ionice') {
            $i = 0
            while ($i -lt $rest.Count) {
                if ($rest[$i] -in @('-c','-n') -and ($i + 1) -lt $rest.Count) { $i += 2; continue }
                if ($rest[$i].StartsWith('-')) { $i++; continue }
                break
            }
            if ($i -lt $rest.Count) { $cur = ($rest[$i..($rest.Count - 1)] -join ' '); continue }
            break
        }
        if ($hl -eq 'stdbuf') {
            $i = 0
            while ($i -lt $rest.Count) {
                if ($rest[$i] -match '^-[ioe]' -and $rest[$i] -notmatch '=') { $i++; if ($i -lt $rest.Count -and -not $rest[$i].StartsWith('-')) { $i++ }; continue }
                if ($rest[$i].StartsWith('-')) { $i++; continue }
                break
            }
            if ($i -lt $rest.Count) { $cur = ($rest[$i..($rest.Count - 1)] -join ' '); continue }
            break
        }
        if ($hl -eq 'timeout') {
            $i = 0
            while ($i -lt $rest.Count) {
                if ($rest[$i] -in @('-k','-s') -and ($i + 1) -lt $rest.Count) { $i += 2; continue }
                if ($rest[$i].StartsWith('-')) { $i++; continue }
                break
            }
            if ($i -lt $rest.Count -and $rest[$i] -match '^[\d.]+[smhd]?$') { $i++ }
            if ($i -lt $rest.Count) { $cur = ($rest[$i..($rest.Count - 1)] -join ' '); continue }
            break
        }
        if ($hl -eq 'busybox') {
            if ($rest.Count -ge 1) { $cur = ($rest -join ' '); continue }
            break
        }
        if ($hl -eq 'wsl') {
            $i = 0
            while ($i -lt $rest.Count) {
                $t = $rest[$i]
                if ($t -in @('-d','-u','--cd','--user','--distribution') -and ($i + 1) -lt $rest.Count) { $i += 2; continue }
                if ($t -in @('-e','--exec','--')) {
                    $i++
                    if ($i -lt $rest.Count) { $cur = ($rest[$i..($rest.Count - 1)] -join ' ') }
                    break
                }
                if ($t.StartsWith('-')) { $i++; continue }
                break
            }
            if ($cur -ne "$Command".Trim()) { continue }
            if ($i -lt $rest.Count) { $cur = ($rest[$i..($rest.Count - 1)] -join ' '); continue }
            break
        }

        # ---- xargs (P4, V5-B4) ----
        if ($hl -eq 'xargs') {
            $i = 0
            $replace = $null
            while ($i -lt $rest.Count) {
                $t = $rest[$i]
                if ($t -match '^--replace(?:=(.*))?$') { if ($Matches[1]) { $replace = $Matches[1] } else { $replace = '{}' }; $i++; continue }
                if ($t -eq '-I' -and ($i + 1) -lt $rest.Count) { $replace = $rest[$i + 1]; $i += 2; continue }
                if ($t -match '^-I(.+)$') { $replace = $Matches[1]; $i++; continue }
                if ($t -match '^-i(?:\[(.*)\])?$') { if ($Matches[1]) { $replace = $Matches[1] } else { $replace = '{}' }; $i++; continue }
                if ($t -in @('-n','-L','-P','-d','-E','-s','-a') -and ($i + 1) -lt $rest.Count) { $i += 2; continue }
                if ($t -in @('-l','0','--null','--verbose','--no-run-if-empty','-r')) { $i++; continue }
                if ($t.StartsWith('-')) { $i++; continue }
                break
            }
            $inner = if ($i -lt $rest.Count) { ($rest[$i..($rest.Count - 1)] -join ' ') } else { 'echo' }
            $curCtx.ArgsFromStdin = $true
            $curCtx.HasStdinSource = $false
            $curCtx.StdinText = $null
            $curCtx.IsPipelineSink = $false
            $cur = $inner
            # P4 / V5-B4 taint rules: (a) the replace-string lands in the inner
            # PROGRAM token (xargs -I{} {} ...) or in ANY argument of an inner
            # command whose head is an interpreter/wrapper; (b) the inner
            # program is itself an interpreter/wrapper head (stdin lines get
            # appended as arguments: 'echo evil.sh | xargs sh').
            $ih = Get-SinkHeadInfo -Command $inner
            $innerHead = $ih.Head
            if ($innerHead -eq '') { $innerHead = 'echo' }
            $tainted = ($script:ShellInterpWrapperHeads -contains $innerHead)
            if (-not $tainted -and $replace) {
                $ihToks = @($ih.Tokens)
                $progTok = if ($ihToks.Count -gt 0) { "$($ihToks[0])" } else { '' }
                if ($progTok -like "*$replace*") { $tainted = $true }
                if (-not $tainted -and ($script:ShellInterpWrapperHeads -contains $innerHead)) {
                    foreach ($at in @($ihToks | Select-Object -Skip 1)) {
                        if ("$at" -like "*$replace*") { $tainted = $true; break }
                    }
                }
            }
            if ($tainted) {
                return @{ CommandText = $cur; Ctx = $curCtx; Ask = [PSCustomObject]@{
                    Command = $Command; Decision = 'ask'
                    Reason = 'xargs builds command or code from stdin (fail-closed)'
                    MatchedPattern = 'xargs-stdin-args'; Risk = 'high'; Tier = 'modifying'
                } }
            }
            continue
        }

        # ---- remote wrappers (P6) - only for sink normalization ----
        if ($ForSinkNormalization) {
            if ($hl -eq 'ssh') {
                $valueFlags = @('-p','-i','-l','-o','-F','-J','-L','-R','-D','-W','-b','-c','-E','-e','-m','-O','-Q','-S','-w')
                $i = 0
                while ($i -lt $rest.Count) {
                    $t = $rest[$i]
                    if ($valueFlags -contains $t) { $i += 2; continue }
                    if ($t.StartsWith('-')) { $i++; continue }
                    break
                }
                if ($i -lt $rest.Count -and $rest[$i] -eq '--') { $i++ }
                if ($i -lt $rest.Count) { $i++ }   # host token
                if ($i -lt $rest.Count) {
                    $cmdStr = ($rest[$i..($rest.Count - 1)] -join ' ')
                    $curCtx.IsRemote = $true
                    $cur = $cmdStr
                    continue
                }
                if ($curCtx.HasStdinSource) {
                    $curCtx.IsRemote = $true
                    $cur = 'bash'
                    continue
                }
                break
            }
            if ($hl -eq 'docker' -and $rest.Count -ge 1 -and $rest[0] -eq 'exec') {
                $r2 = @($rest | Select-Object -Skip 1)
                $i = 0
                while ($i -lt $r2.Count) {
                    $t = $r2[$i]
                    if ($t -in @('-i','--interactive','-t','-ti','-it','--tty')) { $i++; continue }
                    if ($t -in @('-u','-w','-e','--user','--workdir','--env') -and ($i + 1) -lt $r2.Count) { $i += 2; continue }
                    if ($t.StartsWith('-')) { $i++; continue }
                    break
                }
                if ($i -lt $r2.Count) { $i++ }   # container token
                if ($i -lt $r2.Count) {
                    $curCtx.IsRemote = $true
                    $cur = ($r2[$i..($r2.Count - 1)] -join ' ')
                    continue
                }
                break
            }
            if ($hl -eq 'kubectl' -and $rest.Count -ge 1 -and $rest[0] -eq 'exec') {
                $r2 = @($rest | Select-Object -Skip 1)
                $i = 0
                while ($i -lt $r2.Count) {
                    $t = $r2[$i]
                    if ($t -eq '--') { $i++; break }
                    if ($t -in @('-i','--interactive','-t','--tty','-ti','-it')) { $i++; continue }
                    if ($t -in @('-n','-c','--namespace','--container') -and ($i + 1) -lt $r2.Count) { $i += 2; continue }
                    if ($t.StartsWith('-')) { $i++; continue }
                    break
                }
                if ($i -lt $r2.Count -and $r2[$i] -ne '--') { $i++ }   # pod token
                if ($i -lt $r2.Count -and $r2[$i] -eq '--') { $i++ }
                if ($i -lt $r2.Count) {
                    $curCtx.IsRemote = $true
                    $cur = ($r2[$i..($r2.Count - 1)] -join ' ')
                    continue
                }
                break
            }
        }

        break
    }
    return @{ CommandText = $cur; Ctx = $curCtx; Ask = $null }
}

function Invoke-StdinConsumerGate {
    <#
    .SYNOPSIS
        Step 0a Stdin-Consumer Gate (spec 3.4.1, branches 1-7).
    .OUTPUTS
        $null when the gate is inactive (continue normal resolution), else the
        resolution result (ask or certified allow) to return.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Command,
        [Parameter(Mandatory = $true)][string]$DomainLower,
        [Parameter(Mandatory = $true)][PSCustomObject]$Ctx,
        [Parameter(Mandatory = $true)][PSCustomObject]$Config
    )

    $sw = Expand-CommandWrapper -Command $Command -Ctx $Ctx -Config $Config -ForSinkNormalization
    if ($sw.Ask) { return $sw.Ask }
    $sinkCmd = $sw.CommandText
    $sinkCtx = $sw.Ctx
    if (-not $sinkCmd) { return ConvertTo-GateAsk -Command $Command -Reason 'empty stdin consumer (fail-closed)' }

    $hi = Get-SinkHeadInfo -Command $sinkCmd
    $head = $hi.Head
    $toks = @($hi.Tokens)
    $flags = @($toks | Select-Object -Skip 1)
    if (-not $head) { return ConvertTo-GateAsk -Command $Command -Reason 'unresolvable stdin consumer head (fail-closed)' }

    # A literal body is inspected even for REMOTE sinks (SG-35/36/39): the body
    # classification runs with -IsRemote so local path policy cannot allow it.
    $literalBody = [bool]($Ctx.StdinIsLiteral -and "$($Ctx.StdinText)".Trim())

    # -- Branch 1: python family (v6 Slice 3: inline AST certification) --
    if ($head -in @('python','python3','py')) {
        $spG = Get-SafePythonConfig -Config $Config
        if (-not $spG -or -not $spG.Enabled) {
            return ConvertTo-GateAsk -Command $Command -Reason 'python reads code from stdin (fail-closed)'
        }
        $invG = Get-PythonInvocation -Command $Command
        if ($invG.Inspect) {
            return ConvertTo-GateAsk -Command $Command -Reason 'python -i reads further code from stdin (fail-closed)'
        }
        $litG = [bool]($Ctx.StdinIsLiteral -and -not [bool]$Ctx.StdinLiteralDouble -and
                        -not $Ctx.IsRemote -and "$($Ctx.StdinText)".Trim())
        if ($litG -and ($invG.Mode -eq 'stdin' -or $invG.Mode -eq 'none')) {
            return Invoke-InlinePythonCheck -Command $Command -Code "$($Ctx.StdinText)" -Inv $invG -Config $Config
        }
        return ConvertTo-GateAsk -Command $Command -Reason 'python reads code from stdin (fail-closed)'
    }

    # -- Branch 2: POSIX/Unix shells --
    if ($head -in @('bash','sh','zsh','dash','ash','ksh','mksh','fish','csh','tcsh')) {
        $hasC = $false; $hasS = $false; $ops = @(); $seenDD = $false
        foreach ($t in $flags) {
            if ($seenDD) { $ops += $t; continue }
            if ($t -eq '--') { $seenDD = $true; continue }
            if ($t.StartsWith('-') -and $t.Length -gt 1) {
                if ($t -cmatch '^-[a-zA-Z]*c[a-zA-Z]*$') { $hasC = $true }
                if ($t -eq '-s' -or $t -eq '--stdin') { $hasS = $true }
                continue
            }
            $ops += $t
        }
        if ($hasC) {
            $Ctx | Add-Member -Force NoteProperty 'GateOffCodeWrapper' $true
            return $null   # code-source flag: gate off (P3 inheritance in engine)
        }
        $op = $null
        if ($hasS) { $op = $null }
        elseif ($ops.Count -eq 1 -and $ops[0] -eq '-') { $op = $null }
        elseif ($ops.Count -gt 0) { $op = $ops[0] }
        if ($op -and $op -ne '-') {
            return ConvertTo-GateAsk -Command $Command -Reason "shell script file execution not inspected: $op (fail-closed)"
        }
        if ($Ctx.StdinIsLiteral -and "$($Ctx.StdinText)".Trim()) {
            $bodyRes = Invoke-ClassifyEngine -Command "$($Ctx.StdinText)" -Config $Config -ForceDomain 'linux' -IsRemote $sinkCtx.IsRemote -Depth ($Ctx.Depth + 1) -AllowArbitration $false
            if ($bodyRes.Decision -eq 'allow') {
                return [PSCustomObject]@{
                    Command = $Command; Decision = 'allow'
                    Reason = "$head stdin body: $($bodyRes.Reason)"
                    MatchedPattern = $null; Risk = 'none'; Tier = 'read_only'
                }
            }
            return ConvertTo-GateAsk -Command $Command -Reason "$head stdin body not read-only: $($bodyRes.Reason)"
        }
        return ConvertTo-GateAsk -Command $Command -Reason "$head reads code from stdin (fail-closed)"
    }

    # -- Branch 3: pwsh/powershell & Invoke-Expression/iex --
    if ($head -in @('pwsh','powershell','iex','invoke-expression')) {
        if ($head -in @('iex','invoke-expression')) {
            if ($literalBody) {
                $bodyRes = Invoke-ClassifyEngine -Command "$($Ctx.StdinText)" -Config $Config -ForceDomain 'powershell' -IsRemote $sinkCtx.IsRemote -Depth ($Ctx.Depth + 1) -AllowArbitration $false
                if ($bodyRes.Decision -eq 'allow') {
                    return [PSCustomObject]@{
                        Command = $Command; Decision = 'allow'
                        Reason = "$head stdin body: $($bodyRes.Reason)"
                        MatchedPattern = $null; Risk = 'none'; Tier = 'read_only'
                    }
                }
            }
            return ConvertTo-GateAsk -Command $Command -Reason "$head executes stdin code (fail-closed)"
        }
        # pwsh/powershell token walk
        $noExit = $false; $hasCodeFlag = $false; $codeArgDash = $false
        $fileArg = $null; $positional = $null
        $valueFlags = @('-executionpolicy','-ep','-ex','-workingdirectory','-wd','-configurationname','-config','-outputformat','-of','-inputformat','-if','-custompipename','-settingsfile','-windowstyle','-w')
        $codeFlags = @('-command','-c','-commandwithargs','-cwa')
        $exitFlags = @('-encodedcommand','-e','-ec','-enc','-version','-v','-help','-h','-?')
        $seenDD = $false
        for ($i = 1; $i -lt $toks.Count; $i++) {
            $t = "$($toks[$i])"
            if ($t -match '^(?:--|[-/])noe(?:x(?:i(?:t)?)?)?$') { $noExit = $true; continue }
            if ($t -eq '--') { $seenDD = $true; continue }
            if (-not $seenDD -and $t.StartsWith('-') -and $t.Length -gt 1) {
                $fl = $t.ToLowerInvariant()
                if ($codeFlags -contains $fl) {
                    $hasCodeFlag = $true
                    if (($i + 1) -lt $toks.Count -and "$($toks[$i + 1])" -eq '-') { $codeArgDash = $true }
                    $i++
                    continue
                }
                if ($exitFlags -contains $fl) { $hasCodeFlag = $true; if ($fl -in @('-encodedcommand','-e','-ec','-enc')) { $i++ }; continue }
                if ($fl -in @('-file','-f')) { if (($i + 1) -lt $toks.Count) { $fileArg = "$($toks[$i + 1])" }; $i++; continue }
                if ($valueFlags -contains $fl) { $i++; continue }
                continue
            }
            if (-not $positional) { $positional = $t }
        }
        if (-not $noExit) {
            $scriptOperand = $null
            if ($fileArg -and $fileArg -ne '-') { $scriptOperand = $fileArg }
            elseif ($positional -and $positional -ne '-') { $scriptOperand = $positional }
            if ($scriptOperand) {
                if (Test-TrustedProgram -Token $scriptOperand -Config $Config) { return $null }
                return ConvertTo-GateAsk -Command $Command -Reason "PowerShell script file execution not inspected: $scriptOperand (fail-closed)"
            }
            if ($hasCodeFlag -and -not $codeArgDash) {
                $Ctx | Add-Member -Force NoteProperty 'GateOffCodeWrapper' $true
                return $null   # gate off (P3 inheritance in engine)
            }
        }
        if ($literalBody) {
            $bodyRes = Invoke-ClassifyEngine -Command "$($Ctx.StdinText)" -Config $Config -ForceDomain 'powershell' -IsRemote $sinkCtx.IsRemote -Depth ($Ctx.Depth + 1) -AllowArbitration $false
            if ($bodyRes.Decision -eq 'allow') {
                return [PSCustomObject]@{
                    Command = $Command; Decision = 'allow'
                    Reason = "$head stdin body: $($bodyRes.Reason)"
                    MatchedPattern = $null; Risk = 'none'; Tier = 'read_only'
                }
            }
            return ConvertTo-GateAsk -Command $Command -Reason "$head stdin body not read-only: $($bodyRes.Reason)"
        }
        return ConvertTo-GateAsk -Command $Command -Reason "$head reads code from stdin (fail-closed)"
    }

    # -- Branch 4: cmd (active whenever /c is absent; /k keeps the gate ON) --
    if ($head -eq 'cmd') {
        $hasSlashC = $false
        foreach ($t in $flags) { if ($t -match '^/[cC]$') { $hasSlashC = $true; break } }
        if ($hasSlashC) {
            $Ctx | Add-Member -Force NoteProperty 'GateOffCodeWrapper' $true
            return $null
        }
        if ($literalBody) {
            $bodyRes = Invoke-ClassifyEngine -Command "$($Ctx.StdinText)" -Config $Config -ForceDomain 'dos_cmd' -Depth ($Ctx.Depth + 1) -AllowArbitration $false
            if ($bodyRes.Decision -eq 'allow') {
                return [PSCustomObject]@{
                    Command = $Command; Decision = 'allow'
                    Reason = "cmd stdin body: $($bodyRes.Reason)"
                    MatchedPattern = $null; Risk = 'none'; Tier = 'read_only'
                }
            }
            return ConvertTo-GateAsk -Command $Command -Reason "cmd stdin body not read-only: $($bodyRes.Reason)"
        }
        return ConvertTo-GateAsk -Command $Command -Reason 'cmd reads commands from stdin (fail-closed)'
    }

    # -- Branch 5: always-ask code/DB/JVM/command-language sinks --
    if ($script:StdinProgramSinks -contains $head) {
        $reasonExtra = ''
        if ($Ctx.StdinIsLiteral -and "$($Ctx.StdinText)".Trim()) {
            $bodyRes = Invoke-ClassifyEngine -Command "$($Ctx.StdinText)" -Config $Config -IsRemote $sinkCtx.IsRemote -Depth ($Ctx.Depth + 1) -AllowArbitration $false
            if ($bodyRes.Decision -eq 'allow') { $reasonExtra = " (stdin body: $($bodyRes.Reason))" }
        }
        return ConvertTo-GateAsk -Command $Command -Reason "$head reads commands or code from stdin (fail-closed)$reasonExtra"
    }

    # -- Branch 6: closed DATA_STDIN_CONSUMERS allowlist --
    $isData = $false
    if ($script:DataStdinConsumers -contains $head) {
        if ($head -in @('sed','awk','gawk','mawk','nawk')) {
            $bad = $false
            foreach ($t in $flags) { if ($t -match '^-[fE]' -or $t -match '^--(file|exec)$') { $bad = $true; break } }
            if (-not $bad) { $isData = $true }
        }
        elseif ($head -eq 'cat') {
            $hasFileOp = $false
            foreach ($t in $flags) { if (-not $t.StartsWith('-') -and -not $t.StartsWith('<')) { $hasFileOp = $true; break } }
            if (-not $hasFileOp) { $isData = $true }
        }
        else { $isData = $true }
    }
    if (-not $isData) {
        foreach ($pfx in $script:DataStdinConsumerPrefixes) {
            if ($head.StartsWith($pfx)) { $isData = $true; break }
        }
    }
    if ($isData) {
        $Ctx.HasStdinSource = $false
        $Ctx.StdinText = $null
        $Ctx.IsPipelineSink = $false
        return $null
    }

    # -- Branch 7: non-interpreter fallback (explicit read_only only) --
    $clearCtx = New-ResolveContext -IsRemote $sinkCtx.IsRemote -Depth $Ctx.Depth
    $res = Resolve-Command -Command $sinkCmd -Domain $DomainLower -Config $Config -IsRemote $sinkCtx.IsRemote -Ctx $clearCtx
    $srcVal = ''
    if ($res.PSObject.Properties['Source']) { $srcVal = "$($res.Source)" }
    if ($res.Decision -eq 'allow' -and "$($res.Tier)" -eq 'read_only' -and $srcVal -ne 'structural') {
        # Spec 3.4.1 branch 7: a literal stdin body may ONLY enrich the Reason.
        # The certification is that the CONSUMER itself is an explicit
        # read_only program; a body allow can never flip a non-certified
        # consumer into an allow (that path is the ConvertTo-GateAsk below).
        if ($Ctx.StdinIsLiteral -and "$($Ctx.StdinText)".Trim()) {
            $bodyRes = Invoke-ClassifyEngine -Command "$($Ctx.StdinText)" -Config $Config -IsRemote $sinkCtx.IsRemote -Depth ($Ctx.Depth + 1) -AllowArbitration $false
            if ($bodyRes.Decision -eq 'allow') {
                $res | Add-Member -Force NoteProperty 'Reason' "$($res.Reason) (stdin body: $($bodyRes.Reason))"
            }
        }
        return $res
    }
    return ConvertTo-GateAsk -Command $Command -Reason "$head stdin consumer not certified read-only (fail-closed)"
}

# =============================================================================
# Resolve-ShellBody
#
# Shared fail-closed body classifier for shell structural fragments
# (Resolver steps 2.5b/2.5c). A fragment keyword/prefix can carry REAL
# commands ('for ... do BODY done', 'then BODY', '( BODY )' subshells);
# this splits the body text into segments, resolves each, and returns:
#   - an ASK result naming the first offender ('... (inside LABEL)')
#     when any body segment asks;
#   - an ALLOW result ('LABEL (shell fragment with safe body)') when
#     every segment allows;
#   - $null when the body is empty (caller keeps its structural allow).
# Nested loops/conditionals stay whole and re-enter 2.5c, so the unwrap
# recurses; the text strictly shrinks per level, guaranteeing termination.
# =============================================================================
function Resolve-ShellBody {
    param(
        [string]$Body,
        [string]$Domain,
        [string]$Label,
        [Parameter(Mandatory = $true)][PSCustomObject]$Config,
        [PSCustomObject]$Ctx = $null
    )
    $trim = "$Body".Trim()
    if ($trim -eq '') { return $null }
    $segs = @(Split-Commands -Command $trim -Domain $Domain)
    foreach ($seg in $segs) {
        $segText = "$($seg.CommandText)".Trim()
        if (-not $segText) { continue }
        # A structural fragment left over by the split (done/fi/then/else)
        # is inert and resolves to its own allow; a nested loop or
        # conditional chunk re-enters step 2.5c.
        $r = Resolve-Command -Command $segText -Domain $seg.Domain -Config $Config -Ctx $Ctx
        if ($r.Decision -eq 'ask') {
            return New-ResolutionResult -Decision "ask" -Reason "$($r.Reason) (inside $Label)" -MatchedPattern $r.MatchedPattern -Risk $r.Risk -Tier $r.Tier
        }
    }
    return New-ResolutionResult -Decision "allow" -Reason "$Label (shell fragment with safe body)" -MatchedPattern $Label -Risk "none" -Tier "read_only" -Source 'structural'
}

function Resolve-Command {
    <#
    .SYNOPSIS
        Classify a single sub-command against config.json patterns.

    .DESCRIPTION
        Takes a command string, its detected domain, and the pre-loaded/pre-compiled
        Config object. Checks explicit read_only and modifying pattern entries first
        (first match wins), then performs verb-based or prefix-based classification
        for PowerShell and AWS CLI domains, and finally returns an allow/ask decision.

    .PARAMETER Command
        The sub-command string to classify (e.g., "Get-Process -Name pwsh",
        "aws s3 ls my-bucket", "kubectl get pods").

    .PARAMETER Domain
        The detected domain tag for this command. Case-insensitive. Expected values:
        "powershell", "aws", "linux", "dos", "docker", "kubernetes", "terraform".

    .PARAMETER Config
        The pre-loaded PSCustomObject from Load-Config. Must contain the
        validated "commands" section with compiled `_compiledPatterns` on each
        pattern entry.

    .OUTPUTS
        PSCustomObject with keys:
        - Command   (string)  : The original sub-command string.
        - Decision  (string)  : "allow" or "ask".
        - Reason    (string)  : Human-readable explanation.
        - MatchedPattern (string|null) : Name of the matched entry, or $null.
        - Risk      (string)  : "none", "low", "medium", "high", or "unknown".

    .EXAMPLE
        $result = Resolve-Command -Command "Get-Process" -Domain "powershell" -Config $config
        # Returns: allow, reason "Get-Process (read-only verb: Get-*)"
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Command,

        [Parameter(Mandatory = $true)]
        [string]$Domain,

        [Parameter(Mandatory = $true)]
        [PSCustomObject]$Config,

        # R2 (2026-09-18): true when this sub-command executes on a REMOTE host
        # (ssh / docker exec / kubectl exec). Local path policy (editable_paths /
        # CWD / temp) must NOT auto-allow deletions that run remotely — the target
        # is not on this machine. Step 0g-delete skips remote sub-commands so they
        # fall through to the existing tiers (pre-change ask behavior preserved).
        [bool]$IsRemote = $false,

        # v6 Slice 1b (spec 3.4.1): per-sub-command stdin context. Every internal
        # recursion MUST forward it (enforced by SRC-1b-Ctx-forwarding-scan).
        [PSCustomObject]$Ctx = $null
    )

    if ($null -eq $Ctx) { $Ctx = New-ResolveContext -IsRemote $IsRemote }

    # Design 2026-12-20: keep the original text for SubResult.Command and for
    # AST-based checks; only the tier-matching copy is canonicalized below.
    $originalCommand = $Command
    $resolveCommand = $Command
    $aliasNote = ''

    # -------------------------------------------------
    # Helper: build the standard return object
    # -------------------------------------------------
    function New-ResolutionResult {
        param([string]$Decision, [string]$Reason, [string]$MatchedPattern, [string]$Risk, [string]$Tier = '', [switch]$OverrideLlm, [string]$Source = '')
        $obj = [PSCustomObject]@{
            Command        = $originalCommand
            Decision       = $Decision
            Reason         = $Reason
            MatchedPattern = $MatchedPattern
            Risk           = $Risk
            Tier           = $Tier
        }
        # v6 (spec 3.4.1 branch 7): structural-tier allows carry Source='structural'
        # so the gate fallback can reject them (only explicit config read_only may
        # certify a stdin consumer). Property ABSENT otherwise (byte-identical).
        if ($Source) {
            $obj | Add-Member -MemberType NoteProperty -Name 'Source' -Value $Source
        }
        # normal_override_llm (2026-10-16, A4): stamped ONLY on gated allow results
        # whose effective strictness is 'normal_override_llm'. Property ABSENT for
        # every other caller (falsy downstream; objects byte-identical otherwise).
        if ($OverrideLlm) {
            $obj | Add-Member -MemberType NoteProperty -Name 'OverrideLlm' -Value $true
        }
        return $obj
    }

    # -------------------------------------------------
    # Safe-expression synthetic marker from Parser.ps1
    # -------------------------------------------------
    if ($Command -eq '(safe expression)') {
        return New-ResolutionResult -Decision "allow" -Reason "safe expression" -MatchedPattern $null -Risk "none" -Tier "safe_expr"
    }

    # -------------------------------------------------
    # Step 0: Normalize domain name to lowercase, then case-insensitive lookup
    # -------------------------------------------------
    $domainLower = $Domain.ToLowerInvariant()
    # v6: Get-CommandDomain's legacy 'dos' tag (cmd /c prefix, DOS markers) maps
    # onto the DOS_CMD config domain; without this alias every cmd /c command
    # would die at unknown_domain before the Step 0c unwrap could normalize it.
    if ($domainLower -eq 'dos') { $domainLower = 'dos_cmd' }

    # Design 2026-12-20: canonicalize only a bare, unquoted PowerShell alias
    # head. The original command remains available for result objects and AST
    # matching; every later tier sees the canonical cmdlet name.
    if ($domainLower -eq 'powershell') {
        $aliasHeadMatch = $script:HeadTokenRegex.Match($resolveCommand)
        if ($aliasHeadMatch.Success) {
            $aliasHead = $aliasHeadMatch.Groups[1].Value
            $aliasKey = $aliasHead.ToLowerInvariant()
            if ($script:PsAliasCanonical.ContainsKey($aliasKey)) {
                $aliasNote = " (alias $aliasHead)"
                $resolveCommand = $script:PsAliasCanonical[$aliasKey] + $resolveCommand.Substring($aliasHeadMatch.Length)
                $Command = $resolveCommand
            }
        }
    }

    $domainKey = $null
    foreach ($key in $Config.commands.PSObject.Properties.Name) {
        if ($key.ToLowerInvariant() -eq $domainLower) {
            $domainKey = $key
            break
        }
    }

    # -------------------------------------------------
    # Step 0a (v6, spec 3.4.1): Stdin-Consumer Gate. Runs BEFORE the domain-key
    # lookup, variable-assignment strip, sudo strip, trusted-program and delete
    # tiers so no code-executing sink can be allowed by a later tier while stdin
    # carries code (and so remote wrappers like 'docker exec -i ctr sh <<EOF'
    # reach the gate's wrapper peeling instead of dying at unknown_domain).
    # -------------------------------------------------
    if ($Ctx.HasStdinSource -or $Ctx.IsPipelineSink -or $null -ne $Ctx.StdinText) {
        $gateResult = Invoke-StdinConsumerGate -Command $resolveCommand -DomainLower $domainLower -Ctx $Ctx -Config $Config
        if ($gateResult) { return $gateResult }
    }

    # v6 Slice 2 (design 4.2.3): the fixture 5-section topology retires the
    # Docker/Kubernetes/Terraform domain keys (their tiers fold into CLI_Tools).
    # When Get-CommandDomain returns one of those legacy tags but the config has
    # no such section, remap onto the linux family so the CLI_Tools tiers, the
    # Step 7 parameter lookup and the Step 3 unregistered wording all apply.
    # Live configs DO have the sections, so live behavior is unchanged.
    if (-not $domainKey -and $domainLower -in @('docker', 'kubernetes', 'terraform')) {
        $hasCliTools = $false
        foreach ($k2 in $Config.commands.PSObject.Properties.Name) {
            if ($k2.ToLowerInvariant() -eq 'cli_tools') { $hasCliTools = $true; break }
        }
        if ($hasCliTools) {
            $domainLower = 'linux'
            foreach ($key in $Config.commands.PSObject.Properties.Name) {
                if ($key.ToLowerInvariant() -eq 'linux') {
                    $domainKey = $key
                    break
                }
            }
        }
    }

    if (-not $domainKey) {
        return New-ResolutionResult -Decision "ask" -Reason "unknown domain: $Domain" -MatchedPattern $null -Risk "unknown" -Tier "unknown_domain"
    }

    $domainConfig = $Config.commands.$domainKey

    # -------------------------------------------------
    # Step 0c-unwrap (v6): cmd /c <inner> -> re-detect domain of the inner command.
    # The legacy 'dos' domain tag never resolves (config key is DOS_CMD), so an
    # unquoted "cmd /c echo hi" must unwrap here (Find-NestedCommands only handles
    # quoted inners).
    # -------------------------------------------------
    if ($resolveCommand -match '^\s*cmd\s+/c\s+(.+)$') {
        $innerCmd = $Matches[1].Trim()
        if ($innerCmd -match '^"(.+)"$') { $innerCmd = $Matches[1] }
        if ($innerCmd) {
            # cmd /c <string> executes the STRING, not stdin: the outer stdin
            # is not forwarded as code, so clear the stdin context (SG-07).
            $Ctx.HasStdinSource = $false
            $Ctx.StdinText = $null
            $Ctx.StdinIsLiteral = $false
            $Ctx.IsPipelineSink = $false
            $redetectedDomain = Get-CommandDomain -Command $innerCmd
            return Resolve-Command -Command $innerCmd -Domain $redetectedDomain -Config $Config -IsRemote $IsRemote -Ctx $Ctx
        }
    }

    # -------------------------------------------------
    # Step 0c-wrap (v6 F6): general local wrapper unwrap. Peel sudo/env/nohup/
    # nice/timeout/xargs/... layers via Expand-CommandWrapper. A wrapper-level
    # fail-closed Ask (denied env var, xargs stdin taint) propagates directly;
    # otherwise the peeled inner command re-resolves with the updated context.
    # Skipped for bare-word commands (2.5h marker territory) and when nothing
    # peeled, so plain commands keep their existing path unchanged.
    # -------------------------------------------------
    if ($resolveCommand -match '\s' -and $domainLower -in @('linux', 'dos_cmd')) {
        $wrapRes = Expand-CommandWrapper -Command $resolveCommand -Ctx $Ctx -Config $Config
        if ($wrapRes.Ask) {
            return New-ResolutionResult -Decision $wrapRes.Ask.Decision -Reason $wrapRes.Ask.Reason `
                -MatchedPattern $wrapRes.Ask.MatchedPattern -Risk $wrapRes.Ask.Risk -Tier $wrapRes.Ask.Tier
        }
        $peeled = "$($wrapRes.CommandText)".Trim()
        if ($peeled -and $peeled -ne $resolveCommand.Trim()) {
            $redetectedDomain = Get-CommandDomain -Command $peeled
            return Resolve-Command -Command $peeled -Domain $redetectedDomain -Config $Config -IsRemote $wrapRes.Ctx.IsRemote -Ctx $wrapRes.Ctx
        }
    }

    # -------------------------------------------------
    # Step 0b: Variable assignment strip (domain-agnostic)
    #   "$computers = Get-Content ..." → "Get-Content ..."
    #   "$creds = aws sts get-caller-identity" → "aws sts get-caller-identity"
    #   After stripping, re-detect domain and recurse.
    # -------------------------------------------------
    if ($resolveCommand -match '^\s*\$[\w:]+\s*=\s*') {
        $strippedCmd = $resolveCommand -replace '^\s*\$[\w:]+\s*=\s*', ''
        if ($strippedCmd -and $strippedCmd -ne $resolveCommand) {
            $redetectedDomain = Get-CommandDomain -Command $strippedCmd
            return Resolve-Command -Command $strippedCmd -Domain $redetectedDomain -Config $Config -IsRemote $IsRemote -Ctx $Ctx
        }
    }

    # -------------------------------------------------
    # Step 0c: Linux/DOS sudo prefix stripping
    #   "sudo cat /opt/a.txt" → "cat /opt/a.txt"
    #   "sudo -u root cat /opt/a.txt" → "cat /opt/a.txt"
    # -------------------------------------------------
    if ($domainLower -in @('linux', 'dos_cmd') -and $resolveCommand -match '^\s*sudo\s') {
        $stripped = $resolveCommand -replace '^\s*sudo\s+', ''
        $tokens = @($stripped -split '\s+')
        $startIdx = 0
        $valueFlags = @('-u', '-g', '-p', '-c', '-h',
                        '--user', '--group', '--prompt', '--chdir',
                        '--host', '--close-from', '--login-class', '--other-user')
        while ($startIdx -lt $tokens.Count -and $tokens[$startIdx].StartsWith('-')) {
            $flag = $tokens[$startIdx]
            $startIdx++
            if ($valueFlags -contains $flag -and $startIdx -lt $tokens.Count) {
                $startIdx++
            }
        }
        if ($startIdx -lt $tokens.Count -and $tokens[$startIdx] -eq '--') {
            $startIdx++
        }
        if ($startIdx -lt $tokens.Count) {
            $remainingCommand = ($tokens[$startIdx..($tokens.Count - 1)] -join ' ').Trim()
            if ($remainingCommand) {
                $redetectedDomain = Get-CommandDomain -Command $remainingCommand
                return Resolve-Command -Command $remainingCommand -Domain $redetectedDomain -Config $Config -IsRemote $IsRemote -Ctx $Ctx
            }
        }
    }

    # NOTE: the former "Step 0d: Git global option stripping" block was REMOVED
    # (2026-09-16 parameter_commands rework). git no longer routes to a 'git'
    # domain, so it classifies via Linux.parameter_commands.git (Step 7), whose
    # subcommand walker consumes global_value_flags (-C/-c/--git-dir/...) directly.

    # -------------------------------------------------
    # Step 0e: AWS flag stripping (normal mode)
    #   In "normal" mode, strip --flags from AWS CLI commands so only
    #   the service + verb determine classification.
    #   "aws --profile prod ec2 --region us-east-1 describe-instances --filters ..."
    #     → "aws ec2 describe-instances"
    #   In "strict" mode, current behavior is preserved (unknown flags → ask).
    # -------------------------------------------------
    if ($domainLower -eq 'aws_cli' -and (Get-EffectiveStrictness -Config $Config -Domain $domainKey) -in @('normal','normal_override_llm') -and $resolveCommand -match '^aws\s') {
        $awsTokens = @($resolveCommand.Trim() -split '\s+')
        $awsFiltered = [System.Collections.Generic.List[string]]::new()
        $i = 0
        while ($i -lt $awsTokens.Count) {
            $tok = $awsTokens[$i]
            if ($tok.StartsWith('--') -and $tok -ne '--') {
                # --flag: strip it (and its value if not embedded with =)
                if ($tok -match '=') {
                    # --flag=value, value is embedded, skip this token
                    $i++
                }
                elseif (($i + 1) -lt $awsTokens.Count -and -not $awsTokens[$i + 1].StartsWith('-') -and -not $awsTokens[$i + 1].StartsWith('(')) {
                    # --flag value, skip both the flag and its value.
                    # A value starting with '(' is a PowerShell subexpression
                    # (e.g. --request-id (aws ... ).Prop), NOT a flag value -
                    # consuming it mangles the command and hides the inner
                    # command from classification (2026-08-02 hole).
                    $i += 2
                }
                else {
                    # boolean --flag, skip this token
                    $i++
                }
            }
            else {
                $awsFiltered.Add($tok)
                $i++
            }
        }
        $awsNormalized = ($awsFiltered -join ' ').Trim()
        # Guard: stripping must leave at least a service + operation (2+ tokens).
        # If it would leave bare "aws" (e.g., "aws --version"), keep the original
        # command so explicit read_only entries like "aws --version" can match.
        if ($awsNormalized -ne $resolveCommand.Trim() -and ($awsNormalized -split '\s+').Count -ge 2) {
            return Resolve-Command -Command $awsNormalized -Domain $Domain -Config $Config -IsRemote $IsRemote -Ctx $Ctx
        }
    }

    # v6 (Slice 3): inline Python Form 1 interception. Runs BEFORE Step 0f so a
    # full-path interpreter (C:\Users\Public\python.exe) is still visible in its
    # ORIGINAL form - after 0f's stripping it would look like a bare trusted
    # 'python'. Returns $null (fall through) for Mode none/script/stdin and for
    # non-python heads.
    $pyInlineEarly = Invoke-PythonInlinePath -Command $resolveCommand -Config $Config
    if ($pyInlineEarly) { return $pyInlineEarly }

    # -------------------------------------------------
    # Step 0f: Full-path stripping (domain-agnostic)
    #   "C:\Program Files\Git\bin\git.exe" status → "git status"
    #   "/usr/bin/grep pattern file" → "grep pattern file"
    #   Strips directory prefix, strips .exe/.com extensions,
    #   re-detects domain, and recurses.
    # -------------------------------------------------
    $trimmedForPath = $resolveCommand.Trim()

    # Strip PowerShell call operator & (e.g., & "C:\tools\tool.exe" args)
    $trimmedForPath = $trimmedForPath -replace '^\s*&\s+', ''

    # Strip PowerShell dot-source operator . (e.g., . 'C:\scripts\helper.ps1' args)
    # The dot-source operator runs a script in the current scope; it is not a
    # command itself — the script path is the real program token.
    $trimmedForPath = $trimmedForPath -replace '^\s*\.\s+', ''

    # Extract first token (handling quoted paths with spaces, both " and ')
    $firstToken = $null
    $rest = ''
    if ($trimmedForPath -match '^"([^"]+)"\s*(.*)$') {
        $firstToken = $matches[1]
        $rest = $matches[2]
    }
    elseif ($trimmedForPath -match "^'([^']+)'\s*(.*)`$") {
        $firstToken = $matches[1]
        $rest = $matches[2]
    }
    else {
        if ($trimmedForPath -match '^(\S+)\s*(.*)$') {
            $firstToken = $matches[1]
            $rest = $matches[2]
        }
    }

    # -------------------------------------------------
    # Step 0f-trust: Trusted-program allowlist (Option B, post-decomposition)
    #   If the program token ($firstToken, in its ORIGINAL form before the
    #   full-path recursion below) matches a trusted_programs entry, allow THIS
    #   sub-command unless a modifying command appears among its arguments.
    #   Placed before the recursion (:298) so full-path program tokens are
    #   matchable, and before the read_only/modifying tiers so a trusted program
    #   is not reported as unknown. The Classifier's worst-case-wins aggregation
    #   still forces 'ask' when a modifying SIBLING statement is present, so this
    #   only decides the trusted invocation itself.
    # -------------------------------------------------
    if ($firstToken) {
        $trustedProg = Test-TrustedProgram -Token $firstToken -Config $Config
        if ($trustedProg) {
            # R1: a regex hit is returned as 'regex:<pattern>'. Report the
            # pattern (not the 'regex:' marker) in the human-facing reason.
            $isRegexTrust = $trustedProg.StartsWith('regex:')
            $trustDisplay = if ($isRegexTrust) { $trustedProg.Substring(6) } else { $trustedProg }
            $modToken = Test-StatementContainsModifying -ArgsText $rest -Config $Config -Ctx $Ctx
            if ($modToken) {
                return New-ResolutionResult -Decision "ask" `
                    -Reason "trusted program '$trustDisplay' invoked with modifying arg '$modToken'" `
                    -MatchedPattern $trustedProg -Risk "unknown" -Tier "trusted_program"
            }
            $trustReason = if ($isRegexTrust) { "trusted program (regex): $trustDisplay" } else { "trusted program: $trustDisplay" }
            return New-ResolutionResult -Decision "allow" `
                -Reason $trustReason -MatchedPattern "trusted-program:$trustedProg" -Risk "none" -Tier "trusted_program"
        }
    }

    $isFullPath = $false
    $programName = $null

    # Windows full path: starts with drive letter + colon + backslash
    if ($firstToken -and $firstToken -match '^[A-Za-z]:\\') {
        $isFullPath = $true
        $basename = $firstToken -replace '^.*\\', ''
        # Strip .exe and .com extensions (keep .bat/.cmd/.ps1 — they are scripts)
        if ($basename -match '^(.+)\.(exe|com)$') {
            $programName = $matches[1]
        }
        else {
            $programName = $basename
        }
    }
    # Linux full path: starts with /, has at least one directory separator
    elseif ($firstToken -and $firstToken -match '^/(?:[^/\s]+/)+[^/\s]+$') {
        $isFullPath = $true
        $programName = $firstToken -replace '^.*/', ''
    }

    if ($isFullPath -and $programName) {
        $newCmd = if ($rest) { "$programName $rest" } else { $programName }
        if ($newCmd -ne $resolveCommand.Trim()) {
            $redetectedDomain = Get-CommandDomain -Command $newCmd
            return Resolve-Command -Command $newCmd -Domain $redetectedDomain -Config $Config -IsRemote $IsRemote -Ctx $Ctx
        }
    }

    # -------------------------------------------------
    # Step 0g-delete: path-aware deletion classification (R2, 2026-09-18)
    #   If the program token is a known deleter, extract its filesystem targets
    #   and decide by the path-policy ladder (system -> fail-closed -> editable/
    #   CWD/temp allow -> foreign ask). Placed AFTER full-path recursion so
    #   'c:\tools\rm.exe x' normalizes to 'rm x' first, and BEFORE the pattern
    #   tiers so a modifying DB entry never fires when the path policy already
    #   decided. Mirrors how redirects bypass command tiers via a dedicated
    #   path check. If NO target can be extracted the branch does NOT decide —
    #   the command falls through to the existing tiers (today's behavior).
    # -------------------------------------------------
    if ($firstToken -and -not $IsRemote -and -not $Ctx.ArgsFromStdin -and -not $script:TokenizerDivergence) {
        # R2: local deletions only. A remote sub-command (ssh / docker exec /
        # kubectl exec) deletes on ANOTHER host, so this machine's editable_paths /
        # CWD / temp policy must not auto-allow it — skip the carve-out and let the
        # existing tiers decide (pre-change ask behavior preserved).
        # v6 DOM-22/24/27: when the tokenizer saw a divergence trigger (smart
        # quotes, backticks, bash \', lone &), the segment boundaries feeding this
        # branch may themselves be wrong, so the path-policy auto-allow is locked
        # out; the deleter falls through to the modifying tiers (ask blocker).
        # Preserve the ORIGINAL casing of the program token for MatchedPattern: the
        # Classifier's top-level reason is built as "<MatchedPattern> (<Risk>)", so
        # 'Remove-Item' must keep its capital to read naturally and to match the
        # pre-change modifying-tier convention (the config entry name). A lowercased
        # copy drives only the $script:PathPolicyDeleters membership test.
        $delName = $firstToken.Trim()
        try { $delName = [System.IO.Path]::GetFileNameWithoutExtension($delName) } catch { }
        $delNameLower = $delName.ToLowerInvariant()
        # Section 9.3 item 2 (D-10 item 4): for the POSIX deleters rm/rmdir/
        # unlink every remaining word is a target (no path-signal filter), a
        # target containing '$' or a glob character asks, and a relative target
        # asks when the call also changed folder. Remove-Item/del/erase/ri/rd/
        # clear-content keep today's rules (there "rm" may be the alias).
        $isPosixDeleter = $delNameLower -in @('rm', 'rmdir', 'unlink')
        if ($script:PathPolicyDeleters -contains $delNameLower) {
            # --- Target extraction (quote-aware tokenizer, shared from Parser.ps1) ---
            $argTokens = @(Split-GuardTokens $rest)
            $pathParams  = @('path', 'literalpath', 'lp', 'p')
            $nonTargets  = @('filter', 'include', 'exclude')
            $targets = @()
            $i = 0
            while ($i -lt $argTokens.Count) {
                $t = $argTokens[$i]
                if (-not $t) { $i++; continue }
                # Path-bearing parameter: its VALUE (next token, or :value same-token) is a target.
                if ($t.StartsWith('-') -and $t.Length -gt 1) {
                    $pname = $t.Substring(1).ToLowerInvariant()
                    if ($pathParams -contains $pname) {
                        if ($t.Contains(':')) {
                            $val = $t.Substring($t.IndexOf(':') + 1)
                            if ($val) { $targets += $val }
                        } elseif (($i + 1) -lt $argTokens.Count) {
                            $targets += $argTokens[$i + 1]; $i++
                        }
                    }
                    # Non-target params (-Filter/-Include/-Exclude): skip their value too.
                    elseif ($nonTargets -contains $pname) {
                        if (-not $t.Contains(':') -and (($i + 1) -lt $argTokens.Count)) { $i++ }
                    }
                    # Other flags (-Recurse, -Force, ...): ignored data.
                }
                else {
                    if ($isPosixDeleter) {
                        # Section 9.3 item 2: every remaining word is a target.
                        $targets += $t
                    }
                    # Bare token: a target only if it carries a path signal.
                    elseif ($t -match '^[A-Za-z]:[\\/]' -or $t.Contains('\') -or $t.Contains('/') -or $t.StartsWith('~') -or $t -match '\.[A-Za-z0-9]+$') {
                        $targets += $t
                    }
                }
                $i++
            }
            # Split comma lists into separate targets.
            $splitTargets = @()
            foreach ($tg in $targets) {
                foreach ($part in ($tg -split ',')) {
                    $p = $part.Trim()
                    if ($p) { $splitTargets += $p }
                }
            }
            # R2: drop PowerShell PROVIDER paths (HKLM:\, HKCU:\, env:, function:,
            # registry:, cert:, ...) — they are NOT filesystem locations, so the
            # editable/CWD/temp policy must not govern them. A provider path has a
            # word+colon prefix that is NOT a drive letter (single letter + \ or /).
            $fsTargets = @()
            foreach ($tg in $splitTargets) {
                if ($tg -match '^[A-Za-z][A-Za-z0-9_]*:' -and $tg -notmatch '^[A-Za-z]:[\\/]') { continue }
                $fsTargets += $tg
            }
            $targets = $fsTargets

            # Section 9.3 item 2 (D-10 item 4): POSIX-deleter hard asks. A glob
            # or '$' operand has an unknown expansion, and a relative operand is
            # unresolvable once the call has changed folder.
            if ($isPosixDeleter) {
                foreach ($tg in $targets) {
                    if ($tg.Contains('$') -or $tg -match '[*?\[\]{}]') {
                        return New-ResolutionResult -Decision "ask" `
                            -Reason "delete of dynamic or globbed target: $tg (high risk)" `
                            -MatchedPattern $delName -Risk "high" -Tier "modifying"
                    }
                    if ($script:CwdChangedInCall -and $tg -notmatch '^/' -and $tg -notmatch '^[A-Za-z]:[\\/]' -and -not $tg.StartsWith('~')) {
                        return New-ResolutionResult -Decision "ask" `
                            -Reason "delete of relative target after folder change: $tg (high risk)" `
                            -MatchedPattern $delName -Risk "high" -Tier "modifying"
                    }
                }
            }

            # No target extracted -> do NOT decide; fall through to existing tiers.
            if ($targets.Count -gt 0) {
            # --- Decision ladder (order matters: system before editable = INV-3 structural) ---
            $canonicals = @()
            foreach ($tg in $targets) {
                $c = ConvertTo-CanonicalWritePath -TargetPath $tg -Config $Config
                if (-not $c) { $canonicals += $null } else { $canonicals += $c }
            }

            # Row 1: any canonical matches a system path -> ask/high/modifying.
            foreach ($c in $canonicals) {
                if ($c -and $Config._systemPathRegex -and ($c -match $Config._systemPathRegex)) {
                    return New-ResolutionResult -Decision "ask" `
                        -Reason "delete of system path: $c (high risk)" `
                        -MatchedPattern $delName -Risk "high" -Tier "modifying"
                }
            }

            # Row 2: drive root / bare UNC root / canonicalization failure / variable-only -> ask/high/modifying.
            foreach ($tg in $targets) {
                if ($tg -match '^\$' -or $tg -match '^%') {
                    return New-ResolutionResult -Decision "ask" `
                        -Reason "delete of unresolvable target: $tg (high risk)" `
                        -MatchedPattern $delName -Risk "high" -Tier "modifying"
                }
            }
            foreach ($c in $canonicals) {
                if (-not $c) {
                    return New-ResolutionResult -Decision "ask" `
                        -Reason "delete of unresolvable target (canonicalization failed) (high risk)" `
                        -MatchedPattern $delName -Risk "high" -Tier "modifying"
                }
                if ($c -match '^[A-Za-z]:\\?$') {
                    return New-ResolutionResult -Decision "ask" `
                        -Reason "delete of drive root: $c (high risk)" `
                        -MatchedPattern $delName -Risk "high" -Tier "modifying"
                }
                if ($c -match '^\\\\[^\\]+\\?$') {
                    return New-ResolutionResult -Decision "ask" `
                        -Reason "delete of UNC root: $c (high risk)" `
                        -MatchedPattern $delName -Risk "high" -Tier "modifying"
                }
            }

            # Row 3: EVERY target passes editable/CWD or the temp-form check -> allow/low/editable_delete.
            $allSafe = $true
            foreach ($tg in $targets) {
                $isTemp = [bool]($tg -match '^/tmp/|^/var/tmp/|^%TEMP%|^%TMP%|^\$env:TEMP|^\$env:TMP')
                $writableReason = Test-EditableOrCwd -TargetPath $tg -Config $Config
                if (-not $isTemp -and -not $writableReason) { $allSafe = $false; break }
            }
            if ($allSafe) {
                # Reason reflects the first target's classification (editable vs CWD).
                $firstReason = Test-EditableOrCwd -TargetPath $targets[0] -Config $Config
                $isFirstTemp = [bool]($targets[0] -match '^/tmp/|^/var/tmp/|^%TEMP%|^%TMP%|^\$env:TEMP|^\$env:TMP')
                if ($firstReason -eq 'under current directory') {
                    $delReason = "delete under current directory: $($canonicals[0])"
                } elseif ($isFirstTemp) {
                    $delReason = "delete under temp path: $($targets[0])"
                } else {
                    $delReason = "delete under editable path: $($canonicals[0])"
                }
                return New-ResolutionResult -Decision "allow" `
                    -Reason $delReason `
                    -MatchedPattern $delName -Risk "low" -Tier "editable_delete"
            }

            # Row 4: otherwise (foreign non-system target, or mixed sets) -> ask/high/modifying.
            return New-ResolutionResult -Decision "ask" `
                -Reason "delete of non-editable path: $($canonicals[0]) (high risk)" `
                -MatchedPattern $delName -Risk "high" -Tier "modifying"
            }  # end if ($targets.Count -gt 0) — no target => fall through to existing tiers
        }
    }

    # -------------------------------------------------
    # Step 7: parameter_commands (value/presence-aware classification)
    #   If this command (by name or alias) has a parameter_commands entry, classify
    #   it SOLELY from its parameter rules: modifying rules -> read-only rules ->
    #   no-match resolution (absent param => default; present-but-unrecognized
    #   value => ask in strict/normal, default in loose). On parse/tokenize
    #   failure, SKIP this step (fail-safe).
    #
    #   Looked up first in the detected domain's _parameterCommandLookup. As a
    #   cross-domain fallback, PowerShell cmdlet ALIASES (irm, iwr) that are NOT
    #   Verb-Noun may misdetect as linux/dos — so if the detected domain misses,
    #   also try the PowerShell domain's lookup and, on a hit, use the AST parser.
    # -------------------------------------------------
    $paramLookup = $null
    if (Get-Member -InputObject $domainConfig -Name '_parameterCommandLookup' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
        $paramLookup = $domainConfig._parameterCommandLookup
    }
    # Resolve the PowerShell domain's lookup once (for the alias fallback).
    $psLookup = $null
    if ($domainLower -ne 'powershell') {
        foreach ($pk in $Config.commands.PSObject.Properties.Name) {
            if ($pk.ToLowerInvariant() -eq 'powershell') {
                $psDom = $Config.commands.$pk
                if (Get-Member -InputObject $psDom -Name '_parameterCommandLookup' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
                    $psLookup = $psDom._parameterCommandLookup
                }
                break
            }
        }
    }
    # v6 (Slice 1c): CLI_Tools cross-domain fallback. Cross-platform CLI heads
    # (git, curl, python...) can misdetect as linux/dos/powershell depending on
    # the fixture's domain tables; when the detected domain AND the PowerShell
    # alias fallback both miss, try the CLI_Tools lookup too.
    $cliLookup = $null
    foreach ($ck in $Config.commands.PSObject.Properties.Name) {
        if ($ck.ToLowerInvariant() -eq 'cli_tools') {
            $cliDom = $Config.commands.$ck
            if (Get-Member -InputObject $cliDom -Name '_parameterCommandLookup' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
                $cliLookup = $cliDom._parameterCommandLookup
            }
            break
        }
    }

    # NOTE (v6 Slice 3): the inline Python Form 1 interception moved BEFORE
    # Step 0f (see Invoke-PythonInlinePath call above) so full-path
    # interpreters are seen in their original form.

    $firstToken = ($Command.Trim() -split '\s+')[0]
    if ($firstToken) {
        $ftLower = $firstToken.ToLowerInvariant()
        # strip trailing .exe/.com so bare-basename windows binaries (curl.exe python.exe)
        # matches parameter_commands entries keyed by their POSIX name.  Mirrors the 
        # full-path stripping in step 6 for the no-directory case.
        $ftLower =$firstToken.ToLowerInvariant() -replace '\.(exe|com)$', ''
        $entry = $null
        $asPowerShell = $false
        $entryDomainKey = $domainKey
        # v6 M5 precedence: for the linux family, CLI_Tools.parameter_commands
        # wins over Linux.parameter_commands; the PowerShell alias fallback
        # stays last everywhere.
        if ($domainLower -eq 'linux' -and $cliLookup -and $cliLookup.ContainsKey($ftLower)) {
            $entry = $cliLookup[$ftLower]
            $entryDomainKey = 'CLI_Tools'
        }
        elseif ($paramLookup -and $paramLookup.ContainsKey($ftLower)) {
            $entry = $paramLookup[$ftLower]
        }
        elseif ($psLookup -and $psLookup.ContainsKey($ftLower)) {
            $entry = $psLookup[$ftLower]
            $asPowerShell = $true
            $entryDomainKey = 'PowerShell'
        }
        elseif ($cliLookup -and $cliLookup.ContainsKey($ftLower)) {
            $entry = $cliLookup[$ftLower]
            $entryDomainKey = 'CLI_Tools'
        }

        if ($entry) {
            if ($domainLower -eq 'powershell' -or $asPowerShell) {
                $paramMap = Get-PowerShellParameterMap -Command $Command -FirstToken $firstToken
            }
            else {
                $paramMap = Get-ShellParameterMap -Command $Command -Entry $entry
            }
            # A $null map means the AST parse failed -> skip (fall through).
            # An empty map (no flags) is valid -> evaluate -> default.
            if ($null -ne $paramMap) {
                $owningDomain = $entryDomainKey
                $pResult = Evaluate-ParameterRules -Entry $entry -ParamMap $paramMap -Config $Config -Command $Command -DisplayName $firstToken -Domain $owningDomain -Ctx $Ctx
                if ($pResult) { return $pResult }
            }
        }
    }

    # -------------------------------------------------
    # Step 1a-f4 (v6 1c, design 6.1.1): ForEach-Object -MemberName gate.
    # The bareword member form (ForEach-Object Delete) and -MemberName Stop
    # invoke an arbitrary instance member and bypass the dotnet method
    # allowlist unless checked here. Runs BEFORE Step 1a so the fixture's
    # 'ForEach-Object*' read_only pattern cannot blanket-allow `.Delete`.
    # Allowlisted members (member_name_allowlist UNION dotnet_method_allowlist)
    # allow as read_only; every other member form asks with a KNOWN
    # MatchedPattern so the 4f arbitration gate stays locked out.
    # -------------------------------------------------
    if ($domainLower -eq 'powershell' -and -not [string]::IsNullOrWhiteSpace($Command)) {
        $f4Head = ($Command.Trim() -split '\s+')[0].ToLowerInvariant()
        if ($script:PsAliasCanonical -and $script:PsAliasCanonical.ContainsKey($f4Head)) {
            $f4Head = $script:PsAliasCanonical[$f4Head].ToLowerInvariant()
        }
        if ($f4Head -eq 'foreach-object') {
            $f4AstType = 'System.Management.Automation.Language.Parser' -as [type]
            if ($f4AstType) {
                $f4Tok = $null; $f4Err = $null
                try { $f4Root = $f4AstType::ParseInput($Command, [ref]$f4Tok, [ref]$f4Err) } catch { $f4Root = $null }
                if ($f4Root -and (-not $f4Err -or $f4Err.Count -eq 0)) {
                    $f4 = Find-ForEachMemberNameViolation -Ast $f4Root -Config $Config
                    if ($f4) {
                        if ($f4.Dynamic) {
                            return New-ResolutionResult -Decision 'ask' `
                                -Reason 'ForEach-Object -MemberName value is not a constant string' `
                                -MatchedPattern 'foreach-member' -Risk 'unknown' -Tier 'unclassified'
                        }
                        if (Test-ForEachMemberAllowlisted -Member $f4.Member -Config $Config) {
                            return New-ResolutionResult -Decision 'allow' `
                                -Reason ('ForEach-Object -MemberName .{0}() allowlisted' -f $f4.Member) `
                                -MatchedPattern 'foreach-member' -Risk 'none' -Tier 'read_only'
                        }
                        return New-ResolutionResult -Decision 'ask' `
                            -Reason ('instance member via ForEach-Object -MemberName not on allowlist: .{0}()' -f $f4.Member) `
                            -MatchedPattern 'foreach-member' -Risk 'unknown' -Tier 'unclassified'
                    }
                }
            }
        }
    }

    # -------------------------------------------------
    # Step 1a-gates (v6 Slice 1c, spec P1/P5): fail-closed asks that must run
    # BEFORE the explicit read_only / strictness_gated tiers, because those
    # tiers blanket-allow the heads involved (bash/sh, pwsh, awk/sed,
    # Set-Content). Every ask here carries a non-null MatchedPattern so the
    # 4f arbitration gate stays locked out (reason never mentions arbitration).
    # -------------------------------------------------

    # (a) POSIX shell script-operand rule: bash/sh/zsh/... with a positional
    # script-file operand (no -c anywhere) executes an uninspected file.
    if ($domainLower -eq 'linux') {
        $shInfo = Get-SinkHeadInfo -Command $Command
        if ($shInfo.Head -in @('bash', 'sh', 'zsh', 'dash', 'ash', 'ksh', 'mksh', 'fish', 'csh', 'tcsh')) {
            $shToks = @($shInfo.Tokens | Select-Object -Skip 1)
            $shSeenDD = $false; $shRuleOff = $false; $shOperand = $null
            for ($i = 0; $i -lt $shToks.Count; $i++) {
                $t = "$($shToks[$i])"
                if ($shSeenDD) {
                    if ($t -ne '-' -and $null -eq $shOperand) { $shOperand = $t }
                    continue
                }
                if ($t -eq '--') { $shSeenDD = $true; continue }
                if ($t.StartsWith('-') -and $t.Length -gt 1) {
                    if ($t -cmatch '^-[a-zA-Z]*c[a-zA-Z]*$') { $shRuleOff = $true; break }
                    continue
                }
                if ($t -eq '-') { continue }
                if ($null -eq $shOperand) { $shOperand = $t }
            }
            if (-not $shRuleOff -and $shOperand) {
                return New-ResolutionResult -Decision 'ask' `
                    -Reason "shell script file execution not inspected: $shOperand (fail-closed)" `
                    -MatchedPattern 'shell-script-operand' -Risk 'unknown' -Tier 'unclassified'
            }
        }
    }

    # (b) pwsh/powershell invocation rules: positional script operand (only
    # when -File was NOT given; trailing args after -File are script args),
    # bare-variable -Command argument, and -EncodedCommand. Skipped entirely
    # when -ScriptBlock or '{' is present (script-block bodies are classified
    # by the AST path, not here).
    $pwInfo = Get-SinkHeadInfo -Command $Command
    if ($pwInfo.Head -in @('pwsh', 'powershell') -and
        $Command -notmatch '(?i)-scriptblock' -and $Command -notmatch '\{') {
        $pwToks = @($pwInfo.Tokens | Select-Object -Skip 1)
        $pwValueFlags = @('-executionpolicy', '-ep', '-ex', '-workingdirectory', '-wd',
            '-configurationname', '-config', '-outputformat', '-of', '-inputformat', '-if',
            '-custompipename', '-settingsfile', '-windowstyle', '-w')
        $pwCodeFlags = @('-command', '-c', '-commandwithargs', '-cwa')
        $pwExitFlags = @('-encodedcommand', '-e', '-ec', '-enc', '-version', '-v', '-help', '-h', '-?')
        $pwSeenDD = $false; $pwFileArg = $false; $pwPositional = $null; $pwCodeArg = $null; $pwEncoded = $null
        for ($i = 0; $i -lt $pwToks.Count; $i++) {
            $t = "$($pwToks[$i])"
            $tl = $t.ToLowerInvariant()
            if ($pwSeenDD) {
                if (-not $pwFileArg -and $null -eq $pwPositional -and -not $t.StartsWith('-')) { $pwPositional = $t }
                continue
            }
            if ($t -eq '--') { $pwSeenDD = $true; continue }
            if ($t.StartsWith('-') -and $t.Length -gt 1) {
                if ($tl -match '^(?:--|[-/])noe(?:x(?:i(?:t)?)?)?$') { continue }
                if ($tl -in @('-file', '-f')) {
                    $pwFileArg = $true
                    if (($i + 1) -lt $pwToks.Count) { $i++ }
                    continue
                }
                if ($pwValueFlags -contains $tl) { if (($i + 1) -lt $pwToks.Count) { $i++ }; continue }
                if ($pwCodeFlags -contains $tl) {
                    if ((-not $pwFileArg) -and $null -eq $pwCodeArg -and ($i + 1) -lt $pwToks.Count) {
                        $i++; $pwCodeArg = "$($pwToks[$i])"
                    } elseif (($i + 1) -lt $pwToks.Count) { $i++ }
                    continue
                }
                if ($pwExitFlags -contains $tl) {
                    if ($tl -in @('-encodedcommand', '-e', '-ec', '-enc') -and ($i + 1) -lt $pwToks.Count) {
                        $i++
                        if ($null -eq $pwEncoded) { $pwEncoded = "$($pwToks[$i])" }
                    }
                    continue
                }
                continue
            }
            if (-not $pwFileArg -and $null -eq $pwPositional) { $pwPositional = $t }
        }
        if ($pwEncoded) {
            return New-ResolutionResult -Decision 'ask' `
                -Reason 'PowerShell encoded command not inspected (fail-closed)' `
                -MatchedPattern 'pwsh-encoded-command' -Risk 'unknown' -Tier 'unclassified'
        }
        if ($pwPositional -and -not $pwFileArg) {
            if (-not (Test-TrustedProgram -Token $pwPositional -Config $Config)) {
                return New-ResolutionResult -Decision 'ask' `
                    -Reason "PowerShell script file execution not inspected: $pwPositional (fail-closed)" `
                    -MatchedPattern 'pwsh-script-operand' -Risk 'unknown' -Tier 'unclassified'
            }
        }
        if ($pwCodeArg -and $pwCodeArg -match '^\$[A-Za-z_][A-Za-z0-9_]*$') {
            return New-ResolutionResult -Decision 'ask' `
                -Reason "PowerShell -Command argument is a dynamic value: $pwCodeArg (fail-closed)" `
                -MatchedPattern 'pwsh-dynamic-command' -Risk 'unknown' -Tier 'unclassified'
        }
    }

    # (c) Provider-path cmdlet write gate (P1): write cmdlets targeting the
    # env:/function:/alias:/variable: providers or a provider-qualified '::'
    # path. Runs BEFORE strictness_gated, which blanket-allows Set-Content in
    # normal mode. Registry drives are deliberately excluded (live pin:
    # New-Item HKLM:\SOFTWARE\MyApp stays allowed). A literal, non-denied
    # env: target is skipped so normal resolution (strictness_gated) applies.
    $pwWriterMap = @{
        'set-content' = 'Set-Content'; 'sc' = 'Set-Content'; 'add-content' = 'Add-Content'; 'ac' = 'Add-Content'
        'clear-content' = 'Clear-Content'; 'clc' = 'Clear-Content'; 'set-item' = 'Set-Item'; 'si' = 'Set-Item'
        'new-item' = 'New-Item'; 'ni' = 'New-Item'; 'copy-item' = 'Copy-Item'; 'copy' = 'Copy-Item'
        'cp' = 'Copy-Item'; 'cpi' = 'Copy-Item'; 'move-item' = 'Move-Item'; 'move' = 'Move-Item'
        'mv' = 'Move-Item'; 'mi' = 'Move-Item'; 'rename-item' = 'Rename-Item'; 'ren' = 'Rename-Item'
        'rni' = 'Rename-Item'; 'remove-item' = 'Remove-Item'; 'ri' = 'Remove-Item'; 'rm' = 'Remove-Item'
        'del' = 'Remove-Item'; 'erase' = 'Remove-Item'; 'rd' = 'Remove-Item'; 'rmdir' = 'Remove-Item'
        'out-file' = 'Out-File'; 'file' = 'Out-File'; 'tee-object' = 'Tee-Object'
    }
    $wInfo = Get-SinkHeadInfo -Command $Command
    $wCmdlet = $null
    if ($pwWriterMap.ContainsKey($wInfo.Head)) { $wCmdlet = $pwWriterMap[$wInfo.Head] }
    elseif ($wInfo.Head -like 'export-*') { $wCmdlet = $wInfo.Head }
    if ($wCmdlet) {
        $wToks = @($wInfo.Tokens | Select-Object -Skip 1)
        $wTargets = @()
        for ($i = 0; $i -lt $wToks.Count; $i++) {
            $t = "$($wToks[$i])"
            if ($t -match '(?i)^-(?:Path|LiteralPath|FilePath|Destination|NewName)$') {
                if (($i + 1) -lt $wToks.Count) { $i++; $wTargets += "$($wToks[$i])" }
                continue
            }
            if ($t.StartsWith('-') -and $t.Length -gt 1) { continue }
            $wTargets += $t
        }
        foreach ($tgt in $wTargets) {
            if ($tgt -match '^(?:env|function|alias|variable):' -or $tgt -match '[A-Za-z][A-Za-z0-9_.]*(?:\\[A-Za-z][A-Za-z0-9_]*)?::') {
                if ($tgt -match '^env:([A-Za-z_][A-Za-z0-9_]*)$' -and -not (Test-DeniedEnvVarName -Name $Matches[1])) { continue }
                return New-ResolutionResult -Decision 'ask' `
                    -Reason "provider write via cmdlet: $wCmdlet $tgt (fail-closed)" `
                    -MatchedPattern 'provider-write' -Risk 'unknown' -Tier 'modifying'
            }
        }
    }

    # (d) awk/sed program gate (P5): inspect the program text for exec/write
    # constructs and program-loading flags before the read_only blanket.
    if ($domainLower -eq 'linux') {
        $asInfo = Get-SinkHeadInfo -Command $Command
        if ($asInfo.Head -in @('awk', 'gawk', 'mawk', 'nawk', 'sed')) {
            $asBad = Test-AwkSedSafety -Tokens @($asInfo.Tokens) -StartIdx 1 -Head $asInfo.Head
            if ($asBad) {
                return New-ResolutionResult -Decision 'ask' `
                    -Reason $asBad.Reason -MatchedPattern $asBad.MatchedPattern -Risk 'unknown' -Tier $asBad.Tier
            }
        }
    }

    # -------------------------------------------------
    # Step 1 (v6 M5): explicit tier entries, tier-first across sections.
    # For the linux family the CLI_Tools section participates alongside Linux:
    #   read_only (CLI_Tools, Linux) -> strictness_gated (CLI_Tools, Linux)
    #   -> modifying (CLI_Tools, Linux)
    # so a read_only hit in either section always beats a modifying hit in the
    # other. Other domains scan only their own section (unchanged behavior).
    # -------------------------------------------------
    $tierSections = @(@{ Key = $domainKey; Cfg = $domainConfig })
    if ($domainLower -eq 'linux') {
        $cliToolsKey = $null
        foreach ($key in $Config.commands.PSObject.Properties.Name) {
            if ($key.ToLowerInvariant() -eq 'cli_tools') {
                $cliToolsKey = $key
                break
            }
        }
        if ($cliToolsKey) {
            $tierSections = @(
                @{ Key = $cliToolsKey; Cfg = $Config.commands.$cliToolsKey },
                @{ Key = $domainKey; Cfg = $domainConfig }
            )
        }
    }

    foreach ($tier in @('read_only', 'strictness_gated', 'modifying')) {
        foreach ($sec in $tierSections) {
            $secCfg = $sec.Cfg
            $hasTier = Get-Member -InputObject $secCfg -Name $tier -MemberType NoteProperty -ErrorAction SilentlyContinue
            if (-not $hasTier) { continue }
            foreach ($entry in $secCfg.$tier) {
                if (-not (Get-Member -InputObject $entry -Name '_compiledPatterns' -MemberType NoteProperty -ErrorAction SilentlyContinue)) { continue }
                foreach ($regex in $entry._compiledPatterns) {
                    if (-not $regex.IsMatch($Command)) { continue }
                    if ($tier -eq 'read_only') {
                        return New-ResolutionResult -Decision "allow" -Reason "$($entry.name) (read-only)" -MatchedPattern $entry.name -Risk "none" -Tier "read_only"
                    }
                    if ($tier -eq 'strictness_gated') {
                        $effective = Get-EffectiveStrictness -Config $Config -Domain $sec.Key
                        if ($effective -eq 'strict') {
                            $risk = "unknown"
                            if (Get-Member -InputObject $entry -Name 'risk' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
                                $risk = $entry.risk
                            }
                            return New-ResolutionResult -Decision "ask" -Reason "$($entry.name)" -MatchedPattern $entry.name -Risk $risk -Tier "strictness_gated"
                        }
                        return New-ResolutionResult -Decision "allow" -Reason "$($entry.name) (strictness-gated)" -MatchedPattern $entry.name -Risk "none" -Tier "strictness_gated" -OverrideLlm:($effective -eq 'normal_override_llm')
                    }
                    # modifying
                    $risk = "unknown"
                    if (Get-Member -InputObject $entry -Name 'risk' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
                        $risk = $entry.risk
                    }
                    return New-ResolutionResult -Decision "ask" -Reason "$($entry.name)" -MatchedPattern $entry.name -Risk $risk -Tier "modifying"
                }
            }
        }
    }

    # -------------------------------------------------
    # Step 2: Verb-based classification — PowerShell domain
    # -------------------------------------------------
    if ($domainLower -eq "powershell") {
        # Extract the cmdlet name (first word of command)
        $cmdlet = ($Command -split '\s+')[0]

        # PowerShell verb lists. read_only_verbs is a flat array. Some entries
        # have trailing "*" (prefix patterns like "Get-*"), some are exact
        # two-word cmdlet names ("Out-GridView", "Write-Host").
        # modifying_verbs is an object keyed by risk tier: high/medium/low,
        # each containing arrays of verb patterns.
        #
        # We build two representations:
        #   1. Exact cmdlet names (two-word check)
        #   2. Verb prefix -> (decision, risk) map (single-word check)

        # -- Build read-only lookup structures --
        $roExact = @{}      # cmdlet name -> $true
        $roPrefix = @{}     # verb prefix (e.g., "Get-") -> $true
        $hasReadOnlyVerbs = Get-Member -InputObject $domainConfig -Name 'read_only_verbs' -MemberType NoteProperty -ErrorAction SilentlyContinue
        if ($hasReadOnlyVerbs) {
            foreach ($verbEntry in $domainConfig.read_only_verbs) {
                $verbEntry = $verbEntry.ToString()
                if ($verbEntry.EndsWith('*')) {
                    $roPrefix[$verbEntry.TrimEnd('*')] = $true
                }
                else {
                    $roExact[$verbEntry] = $true
                }
            }
        }

        # -- Build modifying lookup structures --
        $modExact = @{}     # cmdlet name -> risk
        $modPrefix = @{}    # verb prefix -> risk
        $hasModifyingVerbs = Get-Member -InputObject $domainConfig -Name 'modifying_verbs' -MemberType NoteProperty -ErrorAction SilentlyContinue
        if ($hasModifyingVerbs) {
            foreach ($riskTier in $domainConfig.modifying_verbs.PSObject.Properties) {
                $riskLabel = $riskTier.Name
                foreach ($verbEntry in $riskTier.Value) {
                    $verbEntry = $verbEntry.ToString()
                    if ($verbEntry.EndsWith('*')) {
                        $modPrefix[$verbEntry.TrimEnd('*')] = $riskLabel
                    }
                    else {
                        $modExact[$verbEntry] = $riskLabel
                    }
                }
            }
        }

        # -- Two-word check (exact cmdlet name match) --
        if ($roExact.ContainsKey($cmdlet)) {
            return New-ResolutionResult -Decision "allow" -Reason "$cmdlet (read-only verb)" -MatchedPattern $cmdlet -Risk "none" -Tier "read_only"
        }
        if ($modExact.ContainsKey($cmdlet)) {
            $risk = $modExact[$cmdlet]
            return New-ResolutionResult -Decision "ask" -Reason "$cmdlet (modifying verb)" -MatchedPattern $cmdlet -Risk $risk -Tier "modifying"
        }

        # -- Single-word verb prefix check --
        # For Verb-Noun cmdlets, extract "Verb-" prefix
        if ($cmdlet -match '^(\w+)-') {
            $verbPrefix = $matches[1] + "-"
        }
        else {
            $verbPrefix = $cmdlet + "-"
        }

        if ($roPrefix.ContainsKey($verbPrefix)) {
            return New-ResolutionResult -Decision "allow" -Reason "$cmdlet$aliasNote (read-only verb: $verbPrefix)" -MatchedPattern $verbPrefix -Risk "none" -Tier "read_only"
        }
        if ($modPrefix.ContainsKey($verbPrefix)) {
            $risk = $modPrefix[$verbPrefix]
            return New-ResolutionResult -Decision "ask" -Reason "$cmdlet$aliasNote (modifying verb: $verbPrefix)" -MatchedPattern $verbPrefix -Risk $risk -Tier "modifying"
        }

        # Verb-Noun shape but no verb tier claimed it: the cmdlet presented
        # like a real PowerShell command, but its verb is unregistered. Fail
        # closed with a precise reason (mirrors the AWS unregistered-verb
        # fallback) instead of the generic "unknown command". MatchedPattern/
        # Tier stay empty - identical downstream treatment.
        if ($cmdlet -match '^[A-Za-z][\w]*-') {
            return New-ResolutionResult -Decision "ask" -Reason "$cmdlet (unregistered PowerShell verb: $verbPrefix - fail-closed)" -MatchedPattern "" -Risk "medium" -Tier "unregistered_verb"
        }
    }

    # -------------------------------------------------
    # Step 2: Verb-based classification — AWS CLI domain
    # -------------------------------------------------
    if ($domainLower -eq "aws_cli") {
        # Extract: aws <service> <verb-*> (or more sub-verbs)
        if ($Command -match '^aws\s+(\S+)\s+(\S+)') {
            $service = $matches[1]
            $verb = $matches[2]

            # AWS uses read_only_prefixes and modifying_prefixes in the config
            # (the original spec names may differ from the JSON keys)

            # -- Build read-only prefix lookup --
            $roPrefixLookup = @{}  # prefix -> $true
            $hasReadOnlyVerbs = Get-Member -InputObject $domainConfig -Name 'read_only_verbs' -MemberType NoteProperty -ErrorAction SilentlyContinue
            $hasReadOnlyPrefixes = Get-Member -InputObject $domainConfig -Name 'read_only_prefixes' -MemberType NoteProperty -ErrorAction SilentlyContinue

            if ($hasReadOnlyPrefixes) {
                foreach ($prefix in $domainConfig.read_only_prefixes) {
                    $roPrefixLookup[$prefix.ToString()] = $true
                }
            }
            elseif ($hasReadOnlyVerbs) {
                foreach ($prefix in $domainConfig.read_only_verbs) {
                    $roPrefixLookup[$prefix.ToString()] = $true
                }
            }

            # -- Build modifying prefix lookup --
            $modPrefixLookup = @{}  # prefix -> risk
            $hasModifyingVerbs = Get-Member -InputObject $domainConfig -Name 'modifying_verbs' -MemberType NoteProperty -ErrorAction SilentlyContinue
            $hasModifyingPrefixes = Get-Member -InputObject $domainConfig -Name 'modifying_prefixes' -MemberType NoteProperty -ErrorAction SilentlyContinue

            if ($hasModifyingPrefixes) {
                foreach ($riskTier in $domainConfig.modifying_prefixes.PSObject.Properties) {
                    $riskLabel = $riskTier.Name
                    foreach ($prefix in $riskTier.Value) {
                        $modPrefixLookup[$prefix.ToString()] = $riskLabel
                    }
                }
            }
            elseif ($hasModifyingVerbs) {
                foreach ($riskTier in $domainConfig.modifying_verbs.PSObject.Properties) {
                    $riskLabel = $riskTier.Name
                    foreach ($prefix in $riskTier.Value) {
                        $modPrefixLookup[$prefix.ToString()] = $riskLabel
                    }
                }
            }

            # Check read-only prefixes
            foreach ($readPrefix in $roPrefixLookup.Keys) {
                if ($verb -like "$readPrefix*") {
                    return New-ResolutionResult -Decision "allow" -Reason "aws $service $verb (read-only verb: $readPrefix)" -MatchedPattern $readPrefix -Risk "none" -Tier "read_only"
                }
            }

            # Check modifying prefixes
            foreach ($modPrefix in $modPrefixLookup.Keys) {
                if ($verb -like "$modPrefix*") {
                    $risk = $modPrefixLookup[$modPrefix]
                    return New-ResolutionResult -Decision "ask" -Reason "aws $service $verb (modifying verb: $modPrefix)" -MatchedPattern $modPrefix -Risk $risk -Tier "modifying"
                }
            }

            # Parsed service+verb but no prefix matched: this IS an aws command
            # whose verb is simply unregistered. Fail closed (ask) but say so
            # precisely - the generic "unknown command" fallback hides that the
            # engine recognized the service and verb (2026-08-02 user report:
            # "aws sso-admin provision-permission-set" said 'unknown command').
            # MatchedPattern/Tier stay empty so downstream (arbiter gate, LLM
            # merge) treats it exactly like the generic unknown fallback.
            return New-ResolutionResult -Decision "ask" -Reason "aws $service $verb (unregistered AWS verb - fail-closed)" -MatchedPattern "" -Risk "medium" -Tier "unregistered_verb"
        }
    }

    # -------------------------------------------------
    # Step 2.5: Shell flow-control keywords and safe constructs
    #   (Linux/DOS domains only). Recognizes shell keywords, comments,
    #   variable assignments, case patterns, and function definitions.
    # -------------------------------------------------
    $shellFlowKeywords = @(
        'for', 'while', 'until', 'if', 'case', 'select',
        'do', 'done', 'then', 'else', 'elif', 'fi', 'esac',
        'function', 'foreach', 'in'
    )
    $shellSafeKeywords = @('break', 'return', 'local', 'declare', 'readonly', 'continue', 'exit')

    if ($domainLower -in @('linux', 'dos_cmd')) {
        $firstWord = ($Command.Trim() -split '\s+')[0]

        # 2.5a: Comment lines are always safe
        if ($firstWord.StartsWith('#')) {
            return New-ResolutionResult -Decision "allow" -Reason "shell comment" -MatchedPattern '#' -Risk "none" -Tier "read_only" -Source 'structural'
        }

        # 2.5b: Case pattern arms (e.g., *"error"*), "pattern"), *) etc.)
        if ($firstWord -match '^(\*|"|\()') {
            # '('-leading fragments are usually POSIX SUBSHELLS, not case
            # arms: '(rm -rf x)' EXECUTES rm. A genuine pattern arm carries
            # no interior whitespace ('(*)', '("error")'); anything else is
            # subshell-shaped and gets its contents classified fail-closed
            # (2026-10-19 fix, same incident class as 2.5c below).
            if ($firstWord.StartsWith('(')) {
                $subInner = (($Command.Trim() -replace '^\(', '') -replace '\)$', '')
                if ($subInner -match '\s') {
                    $subResult = Resolve-ShellBody -Body $subInner -Domain $Domain -Label '(...)' -Config $Config -Ctx $Ctx
                    if ($null -ne $subResult) { return $subResult }
                }
            }
            return New-ResolutionResult -Decision "allow" -Reason "$firstWord (case pattern arm)" -MatchedPattern $firstWord -Risk "none" -Source 'structural'
        }

        # 2.5c: Shell flow-control keywords
        if ($firstWord -in $shellFlowKeywords) {
            # BODY EXTRACTION (2026-10-19 fix). Several of these keywords can
            # carry REAL commands on the same fragment. The blanket allow at
            # the bottom must only fire for the structural fragment itself
            # (bare 'do', 'done', 'then', 'fi' ... left over after line/';'
            # splitting), never for an unchecked body.
            #
            # Production incident 2026-10-19 21:07: a loop written WITHOUT
            # ';' separators ('for f in /var/log do getover -u -f "$f | seedy
            # -n "1p:$p"; done' inside an ssh wrapper) is kept as ONE unit by
            # Split-Commands, reached this resolution whole, and was allowed
            # as 'for (shell flow-control keyword)' - the unknown body
            # commands were never classified. Well-formed one-liners were
            # already safe ('; do X' splits into a 'do X' fragment the old
            # do-handler recursed into); the whole-unit shape bypassed it.
            $bodyText = ''

            if ($firstWord -in @('do', 'then', 'else')) {
                # do BODY / then BODY / else BODY - strip the keyword.
                $bodyText = ($Command.Trim() -replace ("^$firstWord\s+"), '')
            }
            elseif ($firstWord -eq 'elif') {
                # elif COND; then BODY - the body follows 'then' (the
                # condition is a test; the arm is what executes).
                if ($Command -match '(?s)\bthen\s+(.+)$') { $bodyText = $Matches[1] }
            }
            elseif ($firstWord -in @('for', 'while', 'until', 'select')) {
                # for V in LIST do BODY done - body between the first 'do'
                # and the trailing 'done'. A nested loop inside the body
                # stays whole and re-enters this branch; the text shrinks
                # every level, so the recursion terminates.
                if ($Command -match '(?s)\bdo\s+(.+)$') {
                    $bodyText = ($Matches[1] -replace '(?s)\s*;?\s*done["'']?\s*$', '')
                }
            }
            elseif ($firstWord -eq 'if') {
                # if COND; then BODY (else BODY | elif C; then BODY)* fi -
                # arm keywords become statement separators so every arm
                # gets classified.
                if ($Command -match '(?s)\bthen\s+(.+)$') {
                    $bodyText = ($Matches[1] -replace '(?s)\s*;?\s*fi["'']?\s*$', '')
                    $bodyText = ($bodyText -replace '\belif\b[^;]*;\s*then\b', ';')
                    $bodyText = ($bodyText -replace '\belse\b', ';')
                }
            }
            elseif ($firstWord -eq 'case') {
                # case SUBJ in PAT) BODY;; ... esac - body after the first
                # ')' (the first pattern arm); ';;' becomes a separator.
                if ($Command -match '(?s)^[^)]*\)\s*(.+)$') {
                    $bodyText = ($Matches[1] -replace '(?s)\s*;?\s*esac["'']?\s*$', '')
                    $bodyText = ($bodyText -replace ';;', ';')
                }
            }

            $bodyTrim = "$bodyText".Trim()
            if ($bodyTrim -ne '' -and $bodyTrim -ne $firstWord -and $bodyTrim -ne $Command.Trim()) {
                $bodyResult = Resolve-ShellBody -Body $bodyTrim -Domain $Domain -Label $firstWord -Config $Config -Ctx $Ctx
                if ($null -ne $bodyResult) { return $bodyResult }
            }

            return New-ResolutionResult -Decision "allow" -Reason "$firstWord (shell flow-control keyword)" -MatchedPattern $firstWord -Risk "none" -Tier "read_only" -Source 'structural'
        }

        # 2.5d: Shell safe builtins
        if ($firstWord -in $shellSafeKeywords) {
            return New-ResolutionResult -Decision "allow" -Reason "$firstWord (shell builtin)" -MatchedPattern $firstWord -Risk "none" -Tier "read_only" -Source 'structural'
        }

        # 2.5e: Function definition header: func_name() { or function name {
        # v6 F7: standalone-token brace rule. Blank quoted spans, then find a '{'
        # that starts a token (preceded by start/space/;/) and is followed by
        # whitespace/EOF). Never matches ${VAR:-a b} or {1..10} (V3-R10). A
        # header-only trailing '{' allows read_only (V3-R9); interior content is
        # classified fail-closed through the shared body classifier (R16).
        if ($firstWord -match '^\w+\(\)' -or ($Command.Trim() -match '^function\s+\w+\s*\{')) {
            $f7Blank = [regex]::Replace($Command, '"[^"]*"|''[^'']*''', '""')
            $f7Brace = [regex]::Match($f7Blank, '(?<=^|[\s;)])\{(?=\s|$)')
            if ($f7Brace.Success) {
                $f7Body = $Command.Substring($f7Brace.Index + 1).Trim()
                if ($f7Body.EndsWith('}')) { $f7Body = $f7Body.Substring(0, $f7Body.Length - 1).Trim() }
                if ($f7Body -ne '') {
                    $f7Result = Resolve-ShellBody -Body $f7Body -Domain $Domain -Label 'function body' -Config $Config -Ctx $Ctx
                    if ($null -ne $f7Result) { return $f7Result }
                }
            }
            return New-ResolutionResult -Decision "allow" -Reason "$firstWord (function definition)" -MatchedPattern $firstWord -Risk "none" -Tier "read_only" -Source 'structural'
        }

        # 2.5f: Closing braces / standalone braces (function body delimiters)
        if ($firstWord -eq '}') {
            return New-ResolutionResult -Decision "allow" -Reason "closing brace (function end)" -MatchedPattern '}' -Risk "none" -Tier "read_only" -Source 'structural'
        }

        # 2.5g: Linux variable assignment stripping: VAR=value, VAR="...", VAR=$(...)
        if ($firstWord -match '^[A-Za-z_]\w*=') {
            # v6 F10: check EVERY leading VAR= name against denied_env_vars_regex
            # BEFORE stripping. Execution/config-hijacking vars (GIT_PAGER,
            # GIT_CONFIG_*, NODE_OPTIONS, LD_PRELOAD, HOME, ...) must ask even
            # when the wrapped command itself is read-only.
            $envPrefixDenied = $null
            foreach ($t in @($Command.Trim() -split '\s+')) {
                if ($t -match '^([A-Za-z_][A-Za-z0-9_]*)=') {
                    if (Test-DeniedEnvVarName -Name $Matches[1]) { $envPrefixDenied = $Matches[1]; break }
                    continue
                }
                break
            }
            if ($envPrefixDenied) {
                return New-ResolutionResult -Decision 'ask' `
                    -Reason "denied env var in command prefix: $envPrefixDenied (fail-closed)" `
                    -MatchedPattern 'denied-env-var' -Risk 'unknown' -Tier 'modifying'
            }
            $stripped = $Command.Trim() -replace '^[A-Za-z_]\w*=(("[^"]*"|''[^'']*''|\$\([^)]*\)|\S*)\s*)+', ''
            if (-not $stripped) {
                return New-ResolutionResult -Decision "allow" -Reason "$firstWord (variable assignment)" -MatchedPattern $firstWord -Risk "none" -Tier "read_only" -Source 'structural'
            }
            # Re-classify the command after variable assignment
            $innerResult = Resolve-Command -Command $stripped -Domain $Domain -Config $Config -IsRemote $IsRemote -Ctx $Ctx
            if ($innerResult.Decision -eq 'ask') {
                return New-ResolutionResult -Decision "ask" -Reason "$($innerResult.Reason) (after var assignment)" -MatchedPattern $innerResult.MatchedPattern -Risk $innerResult.Risk -Tier $innerResult.Tier
            }
            return New-ResolutionResult -Decision "allow" -Reason "$firstWord $($innerResult.Reason) (after var assignment)" -MatchedPattern $firstWord -Risk "none" -Tier $innerResult.Tier -Source 'structural'
        }

        # 2.5d-export (v6 F10): 'export VAR=value' / 'export VAR' assignment rules.
        # Denied vars ask (denied-env-var, modifying); plain exports allow read_only.
        if ($firstWord -in @('export', 'declare', 'typeset', 'local', 'readonly')) {
            $expRest = ($Command.Trim() -replace "^$firstWord\s+", '').Trim()
            if ($expRest -match '^-') {
                # Flag forms (export -f/-p etc.) are not value assignments; keep the
                # existing builtin allow but tiered read_only.
                return New-ResolutionResult -Decision "allow" -Reason "$firstWord (shell builtin)" -MatchedPattern $firstWord -Risk "none" -Tier "read_only" -Source 'structural'
            }
            foreach ($t in @($expRest -split '\s+')) {
                if ($t -match '^([A-Za-z_][A-Za-z0-9_]*)=') {
                    if (Test-DeniedEnvVarName -Name $Matches[1]) {
                        return New-ResolutionResult -Decision 'ask' `
                            -Reason "denied env var in ${firstWord}: $($Matches[1]) (fail-closed)" `
                            -MatchedPattern 'denied-env-var' -Risk 'unknown' -Tier 'modifying'
                    }
                }
            }
            return New-ResolutionResult -Decision "allow" -Reason "$firstWord (shell builtin)" -MatchedPattern $firstWord -Risk "none" -Tier "read_only" -Source 'structural'
        }

        # 2.5d-set (v6 F10): CMD 'set' on the Linux path.
        #   set /p X=            -> ask modifying (reads stdin, writes env)
        #   set "VAR=val"        -> denied_env_vars_regex check -> modifying ask
        #   set /a expr          -> allow read_only (arithmetic on local vars)
        #   set / VAR / set VAR  -> allow read_only (query)
        if ($firstWord -eq 'set') {
            $setRest = ($Command.Trim() -replace '^set\s+', '').Trim()
            if ($setRest -match '^/p(\s|$)') {
                return New-ResolutionResult -Decision 'ask' `
                    -Reason 'set /p reads stdin into an environment variable' `
                    -MatchedPattern 'set' -Risk 'unknown' -Tier 'modifying'
            }
            if ($setRest -match '^/a(\s|$)') {
                return New-ResolutionResult -Decision 'allow' -Reason 'set /a arithmetic (read-only)' -MatchedPattern 'set' -Risk 'none' -Tier 'read_only' -Source 'structural'
            }
            $setDenied = $null
            foreach ($t in @($setRest -split '\s+')) {
                $tv = $t.Trim('"')
                if ($tv -match '^([A-Za-z_][A-Za-z0-9_]*)=') {
                    if (Test-DeniedEnvVarName -Name $Matches[1]) { $setDenied = $Matches[1]; break }
                }
            }
            if ($setDenied) {
                return New-ResolutionResult -Decision 'ask' `
                    -Reason "denied env var in set: $setDenied (fail-closed)" `
                    -MatchedPattern 'denied-env-var' -Risk 'unknown' -Tier 'modifying'
            }
            return New-ResolutionResult -Decision 'allow' -Reason 'set (environment query)' -MatchedPattern 'set' -Risk 'none' -Tier 'read_only' -Source 'structural'
        }

        # 2.5h: Standalone heredoc delimiters / markers (single bare word, no args).
        # Keeps allowing whitespace-free tokens ($true, $i++, }, EOF, ...).
        # Excludes .NET/method invocations — anything with parens or '::' such as
        # [Type]::Method(...), $var.Method(), $proc.Kill() — which must fall
        # through to normal classification. Also excludes hyphenated tokens
        # (DOM-07: 'memo-companion' is a command NAME, not a heredoc marker;
        # heredoc tags conventionally never contain '-'), so unknown hyphenated
        # binaries reach the generic 'unknown command' ask fail-closed.
        $bareToken = $Command.Trim()
        # v6 P8: a bare interpreter/wrapper/sink head (python, node, ssh, xargs,
        # iex, ...) must never get the marker allow -- it would let Branch 7's
        # certification see a read_only structural allow for a code sink.
        $bareLower = $bareToken.ToLowerInvariant()
        # Remote nested tokens (e.g. the subsystem NAME in 'ssh -s host sftp')
        # never execute locally and never read local stdin, so the P8 sink
        # reject (a LOCAL stdin-code-execution concern) does not apply to them.
        $bareIsSink = (-not $IsRemote) -and (
                      ($script:StdinProgramSinks -contains $bareLower) -or
                      ($script:ShellInterpWrapperHeads -contains $bareLower) -or
                      ($bareLower -in @('iex', 'invoke-expression', 'sal', 'nal', '%')))
        if (-not $bareIsSink -and $bareToken -notmatch '\s' -and $bareToken -notmatch '[()]' -and $bareToken -notmatch '::' -and $bareToken -notmatch '\.' -and $bareToken -notmatch '-') {
            # v6 P8: marker allows are stamped Source='structural' so Step 0a
            # Branch 7 can never use them to certify a stdin-carrying command,
            # and are explicitly read_only so every subresult carries a tier
            # (DOM-22 trailing-quote segment).
            return New-ResolutionResult -Decision "allow" -Reason "$firstWord (heredoc delimiter or marker)" -MatchedPattern $firstWord -Risk "none" -Tier "read_only" -Source 'structural'
        }

        # 2.5i: User-defined shell function calls — when the first word looks
        # like a conventional function name with snake_case convention and the
        # remaining arguments start with a path, number, or flag (not a
        # command), assume it's a user-defined function call.
        # Underscore is the key differentiator: standard system commands (touch,
        # find, move, mklink, cipher, etc.) never use underscores, but user-defined
        # functions almost always use snake_case.
        if ($firstWord -match '^[a-z][a-z0-9_]*_[a-z0-9_]+$') {
            $funcArgs = ($Command.Trim() -replace "^$firstWord\s*", '')
            if (-not $funcArgs) {
                return New-ResolutionResult -Decision "allow" -Reason "$firstWord (user function call, no args)" -MatchedPattern $firstWord -Risk "none" -Source 'structural'
            }
            $firstArg = ($funcArgs.Trim() -split '\s+')[0]
            if ($firstArg -match '^[/~.]' -or $firstArg -match '^\d+$' -or $firstArg -match '^-') {
                return New-ResolutionResult -Decision "allow" -Reason "$firstWord (user function call)" -MatchedPattern $firstWord -Risk "none" -Source 'structural'
            }
        }
    }

    # Also check for variable-assignment-like patterns in PowerShell that
    # still contain multi-line constructs starting with flow-control keywords
    if ($domainLower -eq 'powershell') {
        # Strip leading variable assignments ($var = ..., [type]$var = ...)
        $stripped = $Command.Trim() -replace '^\s*(\[.+\]\s+)?(\$\w[\w:]*)\s*=\s*', ''
        if ($stripped -ne $Command.Trim()) {
            # Extract first real command word after stripping
            $firstWord = ($stripped.Trim() -split '\s+')[0]
            # Skip past array initializer @(...) and keyword foreach
            if ($firstWord -match '^@\(') {
                # Array init followed by foreach -- find the foreach keyword
                if ($stripped -match 'foreach\s*\(') {
                    # Extract command after foreach block's opening brace
                    $stripped = $stripped -replace '^.*?foreach\s*\([^)]*\)\s*\{\s*', ''
                }
            }
            elseif ($firstWord -in @('foreach', 'for', 'while', 'if', 'do', 'switch', 'try')) {
                # PowerShell flow-control keyword -- strip to first cmdlet inside block
                if ($firstWord -in @('foreach', 'for', 'while', 'if', 'switch')) {
                    $stripped = $stripped -replace '^.*?\{\s*', ''
                }
                elseif ($firstWord -eq 'do') {
                    $stripped = $stripped -replace '^do\s*\{\s*', ''
                }
                elseif ($firstWord -eq 'try') {
                    $stripped = $stripped -replace '^try\s*\{\s*', ''
                }
            }
            # Re-extract first word and try verb-based classification on it
            $firstWord = ($stripped.Trim() -split '\s+')[0]
            if ($firstWord -match '^(\w+)-') {
                $verbPrefix = $matches[1] + "-"
                if ($roPrefix.ContainsKey($verbPrefix)) {
                    return New-ResolutionResult -Decision "allow" -Reason "$firstWord (read-only verb: $verbPrefix, reached via stripping)" -MatchedPattern $verbPrefix -Risk "none"
                }
                if ($modPrefix.ContainsKey($verbPrefix)) {
                    $risk = $modPrefix[$verbPrefix]
                    return New-ResolutionResult -Decision "ask" -Reason "$firstWord (modifying verb: $verbPrefix, reached via stripping)" -MatchedPattern $verbPrefix -Risk $risk
                }
            }
        }
    }

    # -------------------------------------------------
    # Step 3: Fallback — no pattern matched
    # -------------------------------------------------
    # If the unknown command is a STATIC .NET method call ([Type]::Method(...)),
    # say so precisely and point at the allowlist rather than the generic
    # 'unknown command'. These reach the fallback when a static call leads a
    # ;-chain or stands alone -> detected as linux -> regex-split -> unknown.
    if ($Command -match '^\s*\[([^\]]+)\]\s*::\s*([A-Za-z_]\w*)\s*\(') {
        $staticType = $Matches[1].Trim()
        $staticMethod = $Matches[2]
        # F5 (2026-09-19): a DENIED static outranks the "not on allowlist"
        # wording - name the denylist so the ask reason says WHY. Decision
        # and tier unchanged (fail-closed ask either way); wording only.
        if (Test-StaticDeniedByText -Config $Config -TypeName $staticType -MethodName $staticMethod) {
            return New-ResolutionResult -Decision "ask" `
                -Reason "static method denied by denylist: [$staticType]::$staticMethod (see safe_expressions.dotnet_static_method_denylist)" `
                -MatchedPattern $null -Risk "unknown" -Tier "unregistered_static"
        }
        return New-ResolutionResult -Decision "ask" `
            -Reason "static method not on allowlist: [$staticType]::$staticMethod (see safe_expressions.dotnet_static_method_allowlist)" `
            -MatchedPattern $null -Risk "unknown" -Tier "unregistered_static"
    }

    # Known first-token tool (docker/kubectl/terraform) whose subcommand is not
    # in the config lists: name the tool AND the subcommand instead of the
    # generic wording. Up to 3 leading global flags are skipped when locating
    # the subcommand (e.g. terraform -chdir=x frobnicate). Decision/tier
    # unchanged: fail-closed ask, empty tier (mirrors the AWS fallback).
    # NOTE: 'git' was trimmed from this list (2026-09-16 rework) — git now
    # classifies via Linux.parameter_commands.git and produces its own
    # equivalent unregistered-subcommand message in Evaluate-ParameterRules.
    # v6 Slice 2 (design 4.2.3): with Docker/Kubernetes/Terraform folded into
    # CLI_Tools, those heads can route to 'linux' (e.g. 'k frobnicate', or any
    # fixture without the legacy sections). Keep the tool-specific wording for
    # the folded tool heads regardless of which domain tag they landed on.
    $foldedToolHeads = @('docker', 'docker-compose', 'kubectl', 'k', 'helm', 'terraform')
    $step3Head = (($Command.Trim() -split '\s+')[0]).ToLowerInvariant()
    if (($domainLower -in @('docker', 'kubernetes', 'terraform') -or
         ($domainLower -eq 'linux' -and $step3Head -in $foldedToolHeads)) -and
        $Command -match '^\s*([a-zA-Z][\w-]*)\s+(?:-\S+\s+){0,3}([^\s-][\w-]*)') {
        $toolName = $Matches[1]
        $subName = $Matches[2]
        return New-ResolutionResult -Decision "ask" -Reason "$toolName subcommand '$subName' not registered (fail-closed)" -MatchedPattern "" -Risk "unknown" -Tier "unregistered"
    }
    $truncatedCommand = $Command.Substring(0, [Math]::Min(80, $Command.Length))
    return New-ResolutionResult -Decision "ask" -Reason "unknown command: $truncatedCommand" -MatchedPattern $null -Risk "unknown" -Tier "unclassified"
}

# =============================================================================
# Trusted-program helpers (Step 0f-trust)
#
# Test-TrustedProgram: does a program token match a trusted_programs entry?
# Test-StatementContainsModifying: does an argument string contain a modifying
# command? Together they implement Option B: a trusted program is allowed only
# if no modifying command appears in its statement (including its arguments).
# =============================================================================

function Test-TrustedProgram {
    <#
    .SYNOPSIS
        Returns the matched trusted_programs entry (normalized) if $Token matches,
        else $null.

    .DESCRIPTION
        Entries are read pre-normalized (lowercased, '/' -> '\') from
        $Config._compiled.trustedPrograms. Matching rules:
          - Entry containing '\' (a path): token EQUALS the entry, OR token ENDS
            WITH the entry preceded by a '\' (path-suffix). Covers full paths
            ('c:\temp\abc.ps1') and partial paths ('subdir\abc.ps1').
          - Bare entry (no '\'): the token's BASENAME (text after the last '\')
            equals the entry. Covers bare names ('abc.ps1').
        Case-insensitive; '/' and '\' are equivalent.

        R1 (2026-09-18): AFTER all literal entries miss, the regex entries from
        $Config._compiled.trustedProgramRegexes are tried in order against the
        normalized token with unanchored -match (substring semantics, like
        trusted_pattern). A match returns 'regex:<pattern>' so the caller can
        distinguish a regex hit from a literal one. Absent/empty key = no regex
        pass (byte-identical behavior to before R1).
    #>
    param([string]$Token, [PSCustomObject]$Config)

    if ([string]::IsNullOrWhiteSpace($Token)) { return $null }

    $entries = @()
    if ($Config._compiled -and
        (Get-Member -InputObject $Config._compiled -Name 'trustedPrograms' -MemberType NoteProperty -ErrorAction SilentlyContinue)) {
        $entries = @($Config._compiled.trustedPrograms)
    }

    $tok = $Token.ToLowerInvariant() -replace '/', '\'
    $basename = if ($tok.Contains('\')) { $tok -replace '^.*\\', '' } else { $tok }

    foreach ($e in $entries) {
        if ([string]::IsNullOrWhiteSpace($e)) { continue }
        if ($e.Contains('\')) {
            if ($tok -eq $e) { return $e }
            $eLen = $e.Length
            if ($tok.Length -gt $eLen -and $tok.EndsWith($e) -and $tok[$tok.Length - $eLen - 1] -eq '\') {
                return $e
            }
        }
        else {
            if ($basename -eq $e) { return $e }
        }
    }

    # R1 regex pass: literals exhausted. Unanchored, case-insensitive (the
    # token is already lowercased; the compiled regexes are IgnoreCase).
    $regexEntries = @()
    if ($Config._compiled -and
        (Get-Member -InputObject $Config._compiled -Name 'trustedProgramRegexes' -MemberType NoteProperty -ErrorAction SilentlyContinue)) {
        $regexEntries = @($Config._compiled.trustedProgramRegexes)
    }
    foreach ($re in $regexEntries) {
        if ($null -eq $re) { continue }
        if ($tok -match $re) { return "regex:$($re.ToString())" }
    }
    return $null
}

function Test-StatementContainsModifying {
    <#
    .SYNOPSIS
        Returns the first modifying token found in $ArgsText, else $null.

    .DESCRIPTION
        Tokenizes $ArgsText on whitespace and probes each suffix
        (tokens[i..end]) via Resolve-Command, re-detecting the domain per
        suffix (so a modifying PowerShell cmdlet inside a linux-detected
        invocation is still caught). A suffix is "modifying" iff Resolve-Command
        returns Decision='ask' WITH a non-null MatchedPattern — that signal
        covers modifying patterns/verbs/prefixes and parameter_commands
        modifying rules, plus strictness_gated-in-strict. UNKNOWN results
        (MatchedPattern=$null) are deliberately ignored so benign arguments
        (arbitrary paths, unrecognized tokens) do not over-block.

        Probes run full Resolve-Command (the trusted-program check inside it is
        a cheap no-match for non-trusted tokens, and a trusted program in the
        args correctly returns 'allow', not 'ask'). Termination is guaranteed:
        each suffix is strictly shorter than its parent.
    #>
    param([string]$ArgsText, [PSCustomObject]$Config, [PSCustomObject]$Ctx = $null)

    if ([string]::IsNullOrWhiteSpace($ArgsText)) { return $null }

    $tokens = @($ArgsText.Trim() -split '\s+')
    for ($i = 0; $i -lt $tokens.Count; $i++) {
        $suffix = (($tokens[$i..($tokens.Count - 1)]) -join ' ').Trim()
        if (-not $suffix) { continue }
        $dom = Get-CommandDomain -Command $suffix
        $r = Resolve-Command -Command $suffix -Domain $dom -Config $Config -Ctx $Ctx
        # "Modifying" iff ask AND a real (non-empty) MatchedPattern. The unknown
        # fallback carries Decision='ask' with an empty MatchedPattern; an empty
        # string is NOT $null, so IsNullOrWhiteSpace (not `$null -ne`) is required
        # to avoid treating benign unknown args as modifying.
        if ($r -and $r.Decision -eq 'ask' -and -not [string]::IsNullOrWhiteSpace($r.MatchedPattern)) {
            return $tokens[$i]
        }
    }
    return $null
}

# =============================================================================
# Parameter-commands helpers (Step 7)
#
# Build a {paramNameLower -> value} map for a command, then evaluate the
# command's parameter_rules. PowerShell uses the AST (position-independent,
# quote-safe); Linux/DOS use a quote-aware tokenizer. Both produce the same
# map shape so Evaluate-ParameterRules is shared.
# =============================================================================

function Get-AstLeafValue {
    param($Ast)
    if ($null -eq $Ast) { return $null }
    if ($Ast -is [System.Management.Automation.Language.StringConstantExpressionAst]) { return $Ast.Value }
    if ($Ast -is [System.Management.Automation.Language.ConstantExpressionAst]) { return $Ast.Value }
    return $Ast.Extent.Text
}

function Get-PowerShellParameterMap {
    param(
        [string]$Command,
        [string]$FirstToken
    )
    $astType = 'System.Management.Automation.Language.Parser' -as [type]
    if (-not $astType) { return $null }

    $tokens = $null
    $errors = $null
    try {
        $ast = $astType::ParseInput($Command, [ref]$tokens, [ref]$errors)
    }
    catch { return $null }
    if ($errors -and $errors.Count -gt 0) { return $null }
    if (-not $ast) { return $null }

    $commandAsts = $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true)
    $targetCmd = $null
    $ftLower = $FirstToken.ToLowerInvariant()
    foreach ($c in $commandAsts) {
        if ($c.CommandElements.Count -gt 0) {
            if ($c.CommandElements[0].Extent.Text.ToLowerInvariant() -eq $ftLower) { $targetCmd = $c; break }
        }
    }
    if (-not $targetCmd) { return $null }

    $map = @{}
    $elements = $targetCmd.CommandElements
    for ($i = 1; $i -lt $elements.Count; $i++) {
        $el = $elements[$i]
        if ($el -is [System.Management.Automation.Language.CommandParameterAst]) {
            $pName = $el.ParameterName.ToLowerInvariant()
            $val = $null
            if ($el.Argument) {
                # -Method:Post  (colon form binds the argument directly)
                $val = Get-AstLeafValue -Ast $el.Argument
            }
            elseif (($i + 1) -lt $elements.Count) {
                $nextEl = $elements[$i + 1]
                if (-not ($nextEl -is [System.Management.Automation.Language.CommandParameterAst])) {
                    # -Method Post  (value is the next element)
                    $val = Get-AstLeafValue -Ast $nextEl
                    $i++
                }
            }
            $map[$pName] = $val
        }
    }
    return $map
}

function Get-ShellTokens {
    # Quote-aware tokenizer; surrounding quotes are stripped from values.
    param([string]$Text)
    $tokens = New-Object System.Collections.Generic.List[string]
    if (-not $Text) { return $tokens.ToArray() }
    $cur = ''
    $inSingle = $false
    $inDouble = $false
    for ($i = 0; $i -lt $Text.Length; $i++) {
        $ch = $Text[$i]
        if ($ch -eq "'" -and -not $inDouble) { $inSingle = -not $inSingle; continue }
        if ($ch -eq '"' -and -not $inSingle) { $inDouble = -not $inDouble; continue }
        if ((-not $inSingle -and -not $inDouble) -and $ch -eq ' ') {
            if ($cur.Length -gt 0) { $tokens.Add($cur); $cur = '' }
            continue
        }
        $cur += $ch
    }
    if ($cur.Length -gt 0) { $tokens.Add($cur) }
    return $tokens.ToArray()
}

function Get-ShellParameterMap {
    param(
        [string]$Command,
        $Entry,
        [string[]]$Argv
    )
    # Legacy lowercase value-taking flag names (match='values' rules). Kept for
    # the flag-only-entry unrecognized-value path in Evaluate-ParameterRules.
    $valueTaking = @{}
    # v6 Slice 2 (spec 2.3): position-aware value-taking sets.
    #   globalValueTaking = entry global_value_flags + rules with position='global'
    #     and match values/regex_outside. They consume a SEPARATE value token ONLY
    #     while no positional token has been seen yet and before '--' (so a
    #     post-subcommand -c is never mistaken for the global config flag).
    #   subValueTaking = non-global rules with match values/regex_outside; active
    #     everywhere before '--' (same scope as the legacy $valueTaking).
    #   match='regex' rules do NOT consume separate values (git --exec-path is
    #     optional-valued: `git --exec-path log` must still see log as subcommand).
    $globalValueTaking = @{}
    $subValueTaking = @{}
    $recognized = @{}
    # Section 8.9.1 (review v2 V2-B1): single-dash whole-word options named by a
    # rule (find -delete/-exec/-fprint). Looked up before a word is split into
    # one-letter flags. write_path options always take a value.
    $wholeWord = @{}
    $hasSlashParams = $false
    $hasSubcommandRules = $false
    foreach ($rule in $Entry.rules) {
        if (Get-Member -InputObject $rule -Name 'subcommand' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
            $hasSubcommandRules = $true
        }
        $names = @($rule.param)
        if ($names -is [string]) { $names = @($names) }
        foreach ($n in $names) {
            $ln = "$n".ToLowerInvariant()
            $recognized[$ln] = $true
            if ($ln -match '^-(?!-)') { $wholeWord[$ln] = $true }
            if ("$n".StartsWith('/')) { $hasSlashParams = $true }
        }
        $m = "$($rule.match)"
        if ($m -eq 'values') {
            foreach ($n in $names) { $valueTaking["$n".ToLowerInvariant()] = $true }
        }
        if ($m -eq 'values' -or $m -eq 'regex_outside' -or $m -eq 'write_path') {
            $rpos = ''
            if (Get-Member -InputObject $rule -Name 'position' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $rpos = "$($rule.position)" }
            if ($rpos -eq 'global') {
                foreach ($n in $names) { $globalValueTaking["$n".ToLowerInvariant()] = $true }
            }
            else {
                foreach ($n in $names) { $subValueTaking["$n".ToLowerInvariant()] = $true }
            }
        }
    }
    if ((Get-Member -InputObject $Entry -Name 'global_value_flags' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and $Entry.global_value_flags) {
        foreach ($g in $Entry.global_value_flags) { $globalValueTaking["$g".ToLowerInvariant()] = $true }
    }
    # Section 8.9.1 item 2: an entry with "double_dash_ends_options": false (find)
    # keeps scanning options after "--". Default true preserves legacy behavior.
    $ddEndsOptions = $true
    if (Get-Member -InputObject $Entry -Name 'double_dash_ends_options' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
        $ddEndsOptions = [bool]$Entry.double_dash_ends_options
    }
    # Section 8.9.1 item 3: a "/"-prefixed word is a DOS-style option only when
    # the entry names at least one "/"-style parameter. Otherwise it is an operand
    # or an option value (so POSIX paths like /opt/app are never options and
    # value-taking options accept them).
    $looksLikeOption = {
        param($t)
        $ts = "$t"
        # A bare "-" is a value (stdin/stdout convention), never an option.
        if ($ts -ne '-' -and $ts -match '^-') { return $true }
        if ($hasSlashParams -and $ts -match '^/[^/]') { return $true }
        return $false
    }

    # Section 8.9.1 item 4: AST input passes the exact argument list so the map is
    # never built from a second tokenization of the canonical text.
    if ($PSBoundParameters.ContainsKey('Argv') -and $Argv) {
        $tokens = @($Argv)
    }
    else {
        $tokens = Get-ShellTokens -Text $Command
    }
    $map = @{}
    if ($tokens.Count -lt 2) { return $map }   # only program token (or none)

    # --- Single unified walk (v6 Slice 2) --------------------------------------
    # Collects, in one pass:
    #   - the legacy lowercase flag map (unchanged semantics for old consumers);
    #   - '_positionals' (subcommand + later positionals) for subcommand rules;
    #   - per-occurrence flag records in BOTH original and lower case, split into
    #     all-occurrence and pre-positional ("global") views, each with the list
    #     of collected values ($null = flag seen with no value). These power
    #     position='global', case_sensitive_param, match=regex/regex_outside.
    # Dash normalization: leading Unicode dashes (U+2010..U+2015, U+2212) become
    # ASCII '-' so `git grep -O vim` is still detected.
    # '--' terminates flag scanning: every later token is positional.
    $positionals = New-Object System.Collections.Generic.List[string]
    $sawFlag = $false
    $sawDoubleDash = $false
    $seenPositional = $false
    $flagsLower = New-Object System.Collections.Generic.List[string]
    $flagsOrig = New-Object System.Collections.Generic.List[string]
    $globalFlagsLower = New-Object System.Collections.Generic.List[string]
    $globalFlagsOrig = New-Object System.Collections.Generic.List[string]
    $valuesLower = @{}
    # Original-case views MUST be case-sensitive: PowerShell's @{} is
    # case-insensitive, which would merge `-c k=v` and `-C <path>` values under
    # one key and poison case_sensitive_param / regex_outside evaluation.
    $valuesOrig = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    $globalValuesLower = @{}
    $globalValuesOrig = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)

    $record = {
        param($nameOrig, $value, $isGlobalOcc)
        $nl = "$nameOrig".ToLowerInvariant()
        $flagsLower.Add($nl) | Out-Null
        $flagsOrig.Add("$nameOrig") | Out-Null
        if (-not $valuesLower.ContainsKey($nl)) { $valuesLower[$nl] = New-Object System.Collections.Generic.List[object] }
        $valuesLower[$nl].Add($value) | Out-Null
        if (-not $valuesOrig.ContainsKey("$nameOrig")) { $valuesOrig["$nameOrig"] = New-Object System.Collections.Generic.List[object] }
        $valuesOrig["$nameOrig"].Add($value) | Out-Null
        if ($isGlobalOcc) {
            $globalFlagsLower.Add($nl) | Out-Null
            $globalFlagsOrig.Add("$nameOrig") | Out-Null
            if (-not $globalValuesLower.ContainsKey($nl)) { $globalValuesLower[$nl] = New-Object System.Collections.Generic.List[object] }
            $globalValuesLower[$nl].Add($value) | Out-Null
            if (-not $globalValuesOrig.ContainsKey("$nameOrig")) { $globalValuesOrig["$nameOrig"] = New-Object System.Collections.Generic.List[object] }
            $globalValuesOrig["$nameOrig"].Add($value) | Out-Null
        }
    }

    for ($i = 1; $i -lt $tokens.Count; $i++) {
        $raw = "$($tokens[$i])"
        $tok = $raw
        if ($tok -match '^[\u2010-\u2015\u2212]') {
            $tok = ($tok -replace '[\u2010-\u2015\u2212]', '-')
        }
        $lower = $tok.ToLowerInvariant()

        if ($sawDoubleDash) {
            $positionals.Add($tok)
            continue
        }
        if ($tok -eq '--') {
            $sawFlag = $true
            # 8.9.1 item 2: only entries with double_dash_ends_options (default
            # true) stop option scanning here. find (false) keeps scanning, so
            # "find -- dir -delete" still sees -delete as an option.
            if ($ddEndsOptions) { $sawDoubleDash = $true }
            continue
        }

        if ($lower -match '^--') {
            # long flag: --name=value | --name value | --name (boolean)
            $sawFlag = $true
            $isGlobalOcc = (-not $seenPositional)
            if ($lower -match '^(--[^=]+)=(.*)$') {
                $map[$matches[1].ToLowerInvariant()] = $matches[2]
                $origPair = [regex]::Match($tok, '^(--[^=]+)=(.*)$')
                & $record $origPair.Groups[1].Value $origPair.Groups[2].Value $isGlobalOcc
            }
            else {
                $name = $lower
                $active = $subValueTaking.ContainsKey($name) -or ($isGlobalOcc -and $globalValueTaking.ContainsKey($name))
                if ($active -and ($i + 1) -lt $tokens.Count -and -not (& $looksLikeOption $tokens[$i + 1])) {
                    $map[$name] = $tokens[$i + 1]
                    & $record $tok $tokens[$i + 1] $isGlobalOcc
                    $i++
                }
                else {
                    $map[$name] = $null
                    & $record $tok $null $isGlobalOcc
                }
            }
        }
        elseif ($hasSlashParams -and $lower -match '^/[^/]') {
            # DOS-style: /name:value | /name value | /name (boolean). Only when
            # the entry names a "/"-style parameter (8.9.1 item 3); otherwise a
            # "/" word is an operand or an option value.
            $sawFlag = $true
            $isGlobalOcc = (-not $seenPositional)
            if ($lower -match '^(/[^=:]+)[:=](.*)$') {
                $map[$matches[1].ToLowerInvariant()] = $matches[2]
                $origPair = [regex]::Match($tok, '^(/[^=:]+)[:=](.*)$')
                & $record $origPair.Groups[1].Value $origPair.Groups[2].Value $isGlobalOcc
            }
            else {
                $name = $lower
                $active = $subValueTaking.ContainsKey($name) -or ($isGlobalOcc -and $globalValueTaking.ContainsKey($name))
                if ($active -and ($i + 1) -lt $tokens.Count -and -not (& $looksLikeOption $tokens[$i + 1])) {
                    $map[$name] = $tokens[$i + 1]
                    & $record $tok $tokens[$i + 1] $isGlobalOcc
                    $i++
                }
                else {
                    $map[$name] = $null
                    & $record $tok $null $isGlobalOcc
                }
            }
        }
        elseif ($lower -match '^-[^-]') {
            # short flag, cluster, or whole-word single-dash option (8.9.1 item 1)
            $sawFlag = $true
            $isGlobalOcc = (-not $seenPositional)
            # Whole-word lookup first: -delete, -exec, -fprint, -c, -C, etc.
            $wwName = $lower
            $wwHasValue = $false
            $wwValue = $null
            if ($lower -match '^(-[^=]+)=(.*)$') {
                $wwName = $matches[1]
                $wwValue = $matches[2]
                $wwHasValue = $true
            }
            if ($wholeWord.ContainsKey($wwName)) {
                if ($wwHasValue) {
                    $origPair = [regex]::Match($tok, '^(-[^=]+)=(.*)$')
                    $map[$wwName] = $wwValue
                    & $record $origPair.Groups[1].Value $origPair.Groups[2].Value $isGlobalOcc
                }
                else {
                    $active = $subValueTaking.ContainsKey($wwName) -or ($isGlobalOcc -and $globalValueTaking.ContainsKey($wwName))
                    if ($active -and ($i + 1) -lt $tokens.Count -and -not (& $looksLikeOption $tokens[$i + 1])) {
                        $map[$wwName] = $tokens[$i + 1]
                        & $record $tok $tokens[$i + 1] $isGlobalOcc
                        $i++
                    }
                    else {
                        $map[$wwName] = $null
                        & $record $tok $null $isGlobalOcc
                    }
                }
                continue
            }
            $rest = $tok.Substring(1)
            for ($j = 0; $j -lt $rest.Length; $j++) {
                $shortOrig = ('-' + $rest[$j])
                $shortLower = $shortOrig.ToLowerInvariant()
                $active = $subValueTaking.ContainsKey($shortLower) -or ($isGlobalOcc -and $globalValueTaking.ContainsKey($shortLower))
                if ($active) {
                    $remainder = $rest.Substring($j + 1)
                    if ($remainder -match '^=(.*)$') { $remainder = $matches[1] }
                    if ($remainder.Length -gt 0) {
                        $map[$shortLower] = $remainder
                        & $record $shortOrig $remainder $isGlobalOcc
                    }
                    elseif (($i + 1) -lt $tokens.Count -and -not (& $looksLikeOption $tokens[$i + 1])) {
                        $map[$shortLower] = $tokens[$i + 1]
                        & $record $shortOrig $tokens[$i + 1] $isGlobalOcc
                        $i++
                    }
                    else {
                        $map[$shortLower] = $null
                        & $record $shortOrig $null $isGlobalOcc
                    }
                    break   # remainder of cluster consumed as this flag's value
                }
                else {
                    $map[$shortLower] = $null   # boolean short flag; keep scanning cluster
                    & $record $shortOrig $null $isGlobalOcc
                }
            }
        }
        else {
            if (-not $seenPositional) { $seenPositional = $true }
            $positionals.Add($tok)   # subcommand (first) + all later positionals
        }
    }

    if ($hasSubcommandRules) {
        $map['_positionals'] = @($positionals.ToArray())
        # Distinguishes truly-bare (no flags, no subcommand => usage/allow) from
        # flags-without-subcommand (e.g. `git --online -3` => fail-closed ask).
        $map['_hadFlags'] = $sawFlag
    }
    $map['_flagsLower'] = $flagsLower
    $map['_flagsOrig'] = $flagsOrig
    $map['_globalFlagsLower'] = $globalFlagsLower
    $map['_globalFlagsOrig'] = $globalFlagsOrig
    $map['_valuesLower'] = $valuesLower
    $map['_valuesOrig'] = $valuesOrig
    $map['_globalValuesLower'] = $globalValuesLower
    $map['_globalValuesOrig'] = $globalValuesOrig
    $map['_recognizedFlags'] = $recognized
    return $map
}

function Test-ParamRule {
    # v6 Slice 2 (spec 2.3): supports match present|values|regex|regex_outside,
    # position=global (pre-subcommand occurrences only) and case_sensitive_param
    # (flag names and values compared with original case). Legacy 'present' and
    # 'values' keep their lowercase, last-write-wins semantics via the lowercase
    # legacy map keys.
    param($Rule, $ParamMap)
    $names = @($Rule.param)
    if ($names -is [string]) { $names = @($names) }

    # AST-built maps (PowerShell domain) carry only lowercase param keys and no
    # per-occurrence records -> keep the original lowercase lookup verbatim.
    if (-not $ParamMap.ContainsKey('_flagsLower')) {
        foreach ($nm in $names) {
            $key = "$nm".ToLowerInvariant()
            if ($ParamMap.ContainsKey($key)) {
                if ($Rule.match -eq 'present') { return $true }
                $val = $ParamMap[$key]
                if ($null -ne $val) {
                    $valLower = "$val".ToLowerInvariant()
                    foreach ($v in $Rule.values) {
                        if ("$v".ToLowerInvariant() -eq $valLower) { return $true }
                    }
                }
            }
        }
        return $false
    }

    $matchKind = "$($Rule.match)"
    $isGlobal = $false
    if (Get-Member -InputObject $Rule -Name 'position' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
        $isGlobal = ("$($Rule.position)" -eq 'global')
    }
    $caseSensitive = $false
    if (Get-Member -InputObject $Rule -Name 'case_sensitive_param' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
        $caseSensitive = [bool]$Rule.case_sensitive_param
    }

    # Occurrence views: global rules see only pre-positional occurrences.
    if ($isGlobal) {
        $flagList = @($ParamMap['_globalFlagsLower'])
        $flagListOrig = @($ParamMap['_globalFlagsOrig'])
        $valMap = $ParamMap['_globalValuesLower']
        $valMapOrig = $ParamMap['_globalValuesOrig']
    }
    else {
        $flagList = @($ParamMap['_flagsLower'])
        $flagListOrig = @($ParamMap['_flagsOrig'])
        $valMap = $ParamMap['_valuesLower']
        $valMapOrig = $ParamMap['_valuesOrig']
    }

    $regexes = @()
    if ($matchKind -eq 'regex' -or $matchKind -eq 'regex_outside') {
        if (Get-Member -InputObject $Rule -Name '_compiledRegexes' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
            $regexes = @($Rule._compiledRegexes)
        }
    }

    foreach ($nm in $names) {
        $key = "$nm".ToLowerInvariant()
        $present = $false
        $values = New-Object System.Collections.Generic.List[object]
        if ($caseSensitive) {
            for ($k = 0; $k -lt $flagListOrig.Count; $k++) {
                if ($flagListOrig[$k] -ceq "$nm") { $present = $true }
            }
            if ($present -and $valMapOrig -and $valMapOrig.ContainsKey("$nm")) {
                # NB: do not wrap in @() - PowerShell 7 throws "Argument types do
                # not match" when enumerating a List[object] holding only $null.
                foreach ($v in $valMapOrig["$nm"]) { $values.Add($v) | Out-Null }
            }
        }
        else {
            if ($flagList -contains $key) { $present = $true }
            if ($present -and $valMap -and $valMap.ContainsKey($key)) {
                foreach ($v in $valMap[$key]) { $values.Add($v) | Out-Null }
            }
        }
        if (-not $present) { continue }

        switch ($matchKind) {
            'present' { return $true }
            'write_path' { return $true }
            'values' {
                foreach ($val in $values) {
                    if ($null -eq $val) { continue }
                    if ($caseSensitive) {
                        foreach ($v in $Rule.values) { if ("$v" -ceq "$val") { return $true } }
                    }
                    else {
                        $valLower = "$val".ToLowerInvariant()
                        foreach ($v in $Rule.values) { if ("$v".ToLowerInvariant() -eq $valLower) { return $true } }
                    }
                }
            }
            'regex' {
                # Any collected value matching ANY regex fires the rule. A flag
                # present with no value never fires (bare `git --exec-path`).
                foreach ($val in $values) {
                    if ($null -eq $val) { continue }
                    foreach ($rx in $regexes) {
                        if ($rx.IsMatch("$val")) { return $true }
                    }
                }
            }
            'regex_outside' {
                # Fail-closed allowlist: fires when the flag carries no value, or
                # when ANY collected value fails ALL allowlist regexes.
                if ($values.Count -eq 0) { return $true }
                $anyNull = $false
                foreach ($val in $values) {
                    if ($null -eq $val) { $anyNull = $true; continue }
                    $ok = $false
                    foreach ($rx in $regexes) {
                        if ($rx.IsMatch("$val")) { $ok = $true; break }
                    }
                    if (-not $ok) { return $true }
                }
                if ($anyNull) { return $true }
            }
            default {
                # Legacy 'values'-style fallback for configs without explicit match.
                foreach ($val in $values) {
                    if ($null -eq $val) { continue }
                    $valLower = "$val".ToLowerInvariant()
                    foreach ($v in $Rule.values) {
                        if ("$v".ToLowerInvariant() -eq $valLower) { return $true }
                    }
                }
            }
        }
    }
    return $false
}

function Test-RuleMatch {
    # Unified rule matcher for parameter_commands rules (2026-09-16 subcommand
    # framework). A rule matches when BOTH of its present conditions hold:
    #   - if it has a 'subcommand' list: the positional sequence (_positionals)
    #     STARTS WITH one of the phrases (case-insensitive, multi-word OK); AND
    #   - if it has a 'param' list: Test-ParamRule passes (present / values).
    # A rule with neither subcommand nor param never matches. Flag-only rules
    # (no subcommand) reduce to the legacy Test-ParamRule behavior.
    param($Rule, $ParamMap)
    $hasSub = Get-Member -InputObject $Rule -Name 'subcommand' -MemberType NoteProperty -ErrorAction SilentlyContinue
    $hasParam = Get-Member -InputObject $Rule -Name 'param' -MemberType NoteProperty -ErrorAction SilentlyContinue
    if (-not $hasSub -and -not $hasParam) { return $false }

    if ($hasSub) {
        $pos = @()
        if ($ParamMap.ContainsKey('_positionals')) { $pos = @($ParamMap['_positionals']) }
        $phrases = @($Rule.subcommand)
        if ($phrases -is [string]) { $phrases = @($phrases) }
        $matched = $false
        foreach ($phrase in $phrases) {
            $words = @("$phrase".Trim().ToLowerInvariant() -split '\s+' | Where-Object { $_ })
            if ($words.Count -eq 0 -or $pos.Count -lt $words.Count) { continue }
            $ok = $true
            for ($w = 0; $w -lt $words.Count; $w++) {
                if ($pos[$w].ToLowerInvariant() -ne $words[$w]) { $ok = $false; break }
            }
            if ($ok) { $matched = $true; break }
        }
        if (-not $matched) { return $false }
    }

    if ($hasParam) {
        if (-not (Test-ParamRule $Rule $ParamMap)) { return $false }
    }
    return $true
}

function Resolve-WritePathRule {
    <#
    .SYNOPSIS
        Evaluate a match='write_path' parameter rule (Section 8.9 / 15 item 1).
        Every value of the option goes through the path ladder. Discard targets
        allow; "-" allows only when the rule sets dash_is_stdout (curl), else it
        is a relative file; an option present with no value asks. An allowed
        real file yields tier editable_path; an ask carries the ladder reason.
    #>
    param(
        $Rule,
        $ParamMap,
        $Config,
        [string]$Command,
        [string]$DisplayName,
        [bool]$Remote,
        [string]$Cwd
    )
    $names = @($Rule.param)
    if ($names -is [string]) { $names = @($names) }
    $dashIsStdout = $false
    if (Get-Member -InputObject $Rule -Name 'dash_is_stdout' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
        $dashIsStdout = [bool]$Rule.dash_is_stdout
    }

    # Collect the values recorded for this rule's parameters (lowercase view;
    # write_path rules are never position=global).
    $values = New-Object System.Collections.Generic.List[object]
    $flagList = @()
    if ($ParamMap.ContainsKey('_flagsLower')) { $flagList = @($ParamMap['_flagsLower']) }
    $valMap = $null
    if ($ParamMap.ContainsKey('_valuesLower')) { $valMap = $ParamMap['_valuesLower'] }
    $present = $false
    foreach ($nm in $names) {
        $key = "$nm".ToLowerInvariant()
        if ($flagList -contains $key) { $present = $true }
        if ($valMap -and $valMap.ContainsKey($key)) {
            foreach ($v in $valMap[$key]) { $values.Add($v) | Out-Null }
        }
    }
    if (-not $present) { return $null }

    $anyAsk = $null
    $anyRealAllow = $false
    foreach ($val in $values) {
        if ($null -eq $val) {
            # Option present with no value: cannot know the target -> ask.
            return [PSCustomObject]@{
                Command = $Command; Decision = 'ask'
                Reason = "$DisplayName write-path option with no target (modifying)"; MatchedPattern = $DisplayName; Risk = 'medium'; Tier = 'modifying'
            }
        }
        $path = "$val"
        if ($path -eq '-') {
            if ($dashIsStdout) { continue }   # curl -o - writes to stdout
            # else: "-" is a file literally named "-" -> fall through to ladder
        }
        $policy = Resolve-BashAstPath -Path $path -Config $Config -Remote $Remote -Cwd $Cwd -Verb 'file write to'
        if ($policy.Decision -eq 'ask') {
            if (-not $anyAsk) { $anyAsk = $policy }
        }
        elseif ($policy.Reason -notmatch 'discard target') {
            $anyRealAllow = $true
        }
    }
    if ($anyAsk) {
        return [PSCustomObject]@{
            Command = $Command; Decision = 'ask'
            Reason = $anyAsk.Reason; MatchedPattern = $DisplayName; Risk = $anyAsk.Risk; Tier = 'modifying'
        }
    }
    $tier = if ($anyRealAllow) { 'editable_path' } else { 'read_only' }
    $reason = if ($anyRealAllow) { "$DisplayName (write_path to allowed target)" } else { "$DisplayName (write_path to discard target)" }
    return [PSCustomObject]@{
        Command = $Command; Decision = 'allow'
        Reason = $reason; MatchedPattern = $DisplayName; Risk = 'none'; Tier = $tier
    }
}

function Evaluate-ParameterRules {
    param(
        $Entry,
        $ParamMap,
        $Config,
        [string]$Command,
        [string]$DisplayName,
        [string]$Domain,
        [PSCustomObject]$Ctx = $null
    )

    # Does this entry declare any subcommand rule? Drives the usage/unregistered
    # fallback (section 5.4). Flag-only entries (curl/python) keep the legacy path.
    $hasSubcommandRules = $false
    foreach ($rule in $Entry.rules) {
        if (Get-Member -InputObject $rule -Name 'subcommand' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
            $hasSubcommandRules = $true; break
        }
    }

    # Effective strictness for gated rules: global forces -> entry -> domain.
    $effectiveStrict = Get-EffectiveStrictness -Config $Config -Domain $Domain -Entry $Entry

    # 1. Modifying rules (compound + subcommand + flag-only), config order.
    #    write_path rules (Load-Config stamps them 'modifying') get the path
    #    ladder instead of a plain ask (Section 8.9 / 15 item 1).
    $wpRemote = [bool]($Ctx -and $Ctx.IsRemote)
    $wpCwd = if ($Ctx) { [string]$Ctx.Cwd } else { '' }
    $wpAllowResult = $null
    foreach ($rule in $Entry.rules) {
        if ($rule.decision -ne 'modifying') { continue }
        if (-not (Test-RuleMatch $rule $ParamMap)) { continue }
        if ("$($rule.match)" -eq 'write_path') {
            $wpRes = Resolve-WritePathRule -Rule $rule -ParamMap $ParamMap -Config $Config -Command $Command -DisplayName $DisplayName -Remote $wpRemote -Cwd $wpCwd
            if ($wpRes -and $wpRes.Decision -eq 'ask') { return $wpRes }
            if ($wpRes -and -not $wpAllowResult) { $wpAllowResult = $wpRes }
            continue
        }
        $risk = 'unknown'
        if (Get-Member -InputObject $rule -Name 'risk' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $risk = $rule.risk }
        return [PSCustomObject]@{
            Command = $Command; Decision = 'ask'
            Reason = "$DisplayName (parameter rule: modifying)"; MatchedPattern = $DisplayName; Risk = $risk; Tier = 'modifying'
        }
    }
    # A write_path rule that resolved to an allowed real path allows the command
    # (tier editable_path) once no other modifying rule fired.
    if ($wpAllowResult) { return $wpAllowResult }

    # 2. Strictness_gated rules: allow in normal/loose, ask when effective strict.
    foreach ($rule in $Entry.rules) {
        if ($rule.decision -eq 'strictness_gated' -and (Test-RuleMatch $rule $ParamMap)) {
            $risk = 'unknown'
            if (Get-Member -InputObject $rule -Name 'risk' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $risk = $rule.risk }
            if ($effectiveStrict -eq 'strict') {
                return [PSCustomObject]@{
                    Command = $Command; Decision = 'ask'
                    Reason = "$DisplayName (parameter rule: strictness-gated, strict mode)"; MatchedPattern = $DisplayName; Risk = $risk; Tier = 'strictness_gated'
                }
            }
            $paramGatedResult = [PSCustomObject]@{
                Command = $Command; Decision = 'allow'
                Reason = "$DisplayName (parameter rule: strictness-gated)"; MatchedPattern = $DisplayName; Risk = 'none'; Tier = 'strictness_gated'
            }
            # normal_override_llm (2026-10-16, A4): stamp the per-sub override marker
            # on gated allows under the new mode (property absent otherwise).
            if ($effectiveStrict -eq 'normal_override_llm') {
                $paramGatedResult | Add-Member -MemberType NoteProperty -Name 'OverrideLlm' -Value $true
            }
            return $paramGatedResult
        }
    }

    # 3. Read-only rules (compound + subcommand + flag-only).
    foreach ($rule in $Entry.rules) {
        if ($rule.decision -eq 'read-only' -and (Test-RuleMatch $rule $ParamMap)) {
            # Tier: read_only for subcommand/compound matches, param_rule for flag-only.
            $tier = 'param_rule'
            if (Get-Member -InputObject $rule -Name 'subcommand' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $tier = 'read_only' }
            return [PSCustomObject]@{
                Command = $Command; Decision = 'allow'
                Reason = "$DisplayName (parameter rule: read-only)"; MatchedPattern = $DisplayName; Risk = 'none'; Tier = $tier
            }
        }
    }

    # 4. No rule matched.
    if ($hasSubcommandRules) {
        $pos = @()
        if ($ParamMap.ContainsKey('_positionals')) { $pos = @($ParamMap['_positionals']) }
        if ($pos.Count -eq 0) {
            $hadFlags = $false
            if ($ParamMap.ContainsKey('_hadFlags')) { $hadFlags = [bool]$ParamMap['_hadFlags'] }
            if (-not $hadFlags) {
                # Truly bare (no flags, no subcommand) => usage/help semantics => allow.
                return [PSCustomObject]@{
                    Command = $Command; Decision = 'allow'
                    Reason = "$DisplayName (no subcommand: usage)"; MatchedPattern = $DisplayName; Risk = 'none'; Tier = 'read_only'
                }
            }
            # Flags present, no subcommand, no rule matched. If EVERY flag token
            # is a rule-declared parameter, this is a known usage form (e.g. bare
            # `git --exec-path`) => read_only allow. Unknown flag tokens (e.g.
            # `git --online -3`) stay fail-closed.
            $recognizedSet = $ParamMap['_recognizedFlags']
            $allKnown = ($recognizedSet -and @($recognizedSet.Keys).Count -gt 0)
            if ($allKnown) {
                foreach ($fl in @($ParamMap['_flagsLower'])) {
                    if (-not $recognizedSet.Contains($fl)) { $allKnown = $false; break }
                }
            }
            if ($allKnown) {
                return [PSCustomObject]@{
                    Command = $Command; Decision = 'allow'
                    Reason = "$DisplayName (no subcommand: usage)"; MatchedPattern = $DisplayName; Risk = 'none'; Tier = 'read_only'
                }
            }
            # Unknown flags and no subcommand => cannot positively classify as
            # safe (e.g. `git --online -3` is an invalid command) => fail closed.
            return [PSCustomObject]@{
                Command = $Command; Decision = 'ask'
                Reason = "$DisplayName invoked with flags but no recognized subcommand (fail-closed)"; MatchedPattern = ""; Risk = 'unknown'; Tier = 'unregistered'
            }
        }
        # Positional seen but no rule matched => unregistered, fail-closed ask.
        return [PSCustomObject]@{
            Command = $Command; Decision = 'ask'
            Reason = "$DisplayName subcommand '$($pos[0])' not registered (fail-closed)"; MatchedPattern = ""; Risk = 'unknown'; Tier = 'unregistered'
        }
    }

    # Flag-only entries (no subcommand rules): preserve the legacy behavior.
    $unrecognized = $false
    foreach ($rule in $Entry.rules) {
        if ($rule.match -eq 'values') {
            $names = @($rule.param)
            if ($names -is [string]) { $names = @($names) }
            foreach ($nm in $names) {
                if ($ParamMap.ContainsKey($nm.ToLowerInvariant())) { $unrecognized = $true; break }
            }
        }
        if ($unrecognized) { break }
    }
    if ($unrecognized -and (Get-EffectiveStrictness -Config $Config -Domain $Domain) -ne 'loose') {
        return [PSCustomObject]@{
            Command = $Command; Decision = 'ask'
            Reason = "$DisplayName (unrecognized parameter value)"; MatchedPattern = $DisplayName; Risk = 'unknown'; Tier = 'param_rule'
        }
    }
    # default (absent param, OR unrecognized in loose mode)
    if ($Entry.default -eq 'modifying') {
        $dr = 'unknown'
        if (Get-Member -InputObject $Entry -Name 'default_risk' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $dr = $Entry.default_risk }
        return [PSCustomObject]@{
            Command = $Command; Decision = 'ask'
            Reason = "$DisplayName (parameter rule: default modifying)"; MatchedPattern = $DisplayName; Risk = $dr; Tier = 'modifying'
        }
    }
    return [PSCustomObject]@{
        Command = $Command; Decision = 'allow'
        Reason = "$DisplayName (parameter rule: default read-only)"; MatchedPattern = $DisplayName; Risk = 'none'; Tier = 'param_rule'
    }
}
