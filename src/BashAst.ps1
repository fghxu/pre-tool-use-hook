# Bash AST sidecar session and front end. Syntax stays in Python; policy stays
# in the existing PowerShell resolver and path-policy ladder.

function Resolve-BashAstInlinePython {
    <#
    .SYNOPSIS
        Review M5: in AST mode the -c code word is a proven-static argument, so
        hand it verbatim to the inline Python checker and skip the raw-token
        shell-invariance test. Returns $null when the invocation is not a -c
        form (script/stdin keep the normal Resolve-Command path).
    #>
    param($Invocation, [string[]]$Argv, [bool[]]$Static, $Config)
    $sp = Get-SafePythonConfig -Config $Config
    if (-not $sp -or -not $sp.Enabled) { return $null }
    $mode = 'none'
    $codeIndex = -1
    $bundledOffset = -1
    $isolated = $false
    $inspect = $false
    $i = 1
    while ($i -lt $Argv.Count) {
        $arg = "$($Argv[$i])"
        if ($arg -eq '-c') { $mode = 'c'; if (($i + 1) -lt $Argv.Count) { $codeIndex = $i + 1 }; break }
        if ($arg -eq '-m') { $mode = 'script'; break }
        if ($arg -eq '--') {
            if (($i + 1) -lt $Argv.Count) { $mode = 'script' }
            break
        }
        if ($arg.StartsWith('--')) { $i++; continue }
        if ($arg.StartsWith('-') -and $arg.Length -gt 1) {
            $chars = $arg.Substring(1)
            $found = $false
            for ($j = 0; $j -lt $chars.Length; $j++) {
                $ch = "$($chars[$j])"
                if ($ch -ceq 'c') {
                    $mode = 'c'
                    if ($j -lt ($chars.Length - 1)) {
                        # -cCODE bundled: the code is the remainder of this word.
                        $codeIndex = $i
                        $bundledOffset = $j + 2
                    }
                    elseif (($i + 1) -lt $Argv.Count) { $codeIndex = $i + 1 }
                    $found = $true
                    break
                }
                # -ceq: python flags are case-sensitive and PowerShell's -eq is not.
                if ($ch -ceq 'I' -or $ch -ceq 'P') { $isolated = $true }
                if ($ch -ceq 'i') { $inspect = $true }
            }
            if ($found) { break }
            $i++
            continue
        }
        $mode = 'script'
        break
    }
    if ($inspect) {
        return (New-BashAstAsk -Command $Invocation.canonical -Reason 'python -i reads further code from stdin (fail-closed)')
    }
    if ($mode -ne 'c') { return $null }
    if ($codeIndex -lt 0 -or $codeIndex -ge $Argv.Count) {
        return (New-BashAstAsk -Command $Invocation.canonical -Reason 'python -c has no code argument')
    }
    if (-not [bool]$Static[$codeIndex]) {
        return (New-BashAstAsk -Command $Invocation.canonical -Reason 'python -c code argument is dynamic')
    }
    $code = if ($bundledOffset -ge 0) { "$($Argv[$codeIndex])".Substring($bundledOffset) } else { "$($Argv[$codeIndex])" }
    $inv = @{ IsIsolated = [bool]$isolated }
    $res = Invoke-InlinePythonCheck -Command $Invocation.canonical -Code $code -Inv $inv -Config $Config
    return [PSCustomObject]@{
        Command        = $Invocation.canonical
        Decision       = $res.Decision
        Reason         = $res.Reason
        MatchedPattern = $res.MatchedPattern
        Risk           = $res.Risk
        Tier           = $res.Tier
        Origin         = 'bash-ast'
        Argv           = [string[]]$Invocation.argv
        ArgvStatic     = [bool[]]$Invocation.argv_static
        RemoteHost     = $Invocation.RemoteHost
        DisplayText    = $Invocation.DisplayText
        Line           = [int]$Invocation.line
    }
}

function Test-BashAstPythonIsolated {
    # Python -I/-P may be bundled in a cluster such as -Ic, so a plain
    # "-contains '-I'" test misses it.
    param([string[]]$Argv)
    foreach ($arg in @($Argv)) {
        $a = "$arg"
        if (-not $a.StartsWith('-') -or $a.StartsWith('--') -or $a.Length -lt 2) { continue }
        if ($a.Substring(1) -cmatch '[IP]') { return $true }
    }
    return $false
}

function New-BashAstSession {
    param($Config)
    $settings = $Config._compiled.bashAst
    $session = [PSCustomObject]@{
        Config = $Config
        Settings = $settings
        Process = $null
        Reader = $null
        Writer = $null
        Started = [DateTime]::UtcNow
        Requests = 0
        Failed = $false
        FailureReason = ''
        NextId = 0
        Cwd = "$($Config._cwd)"
        RemoteCwd = '~'
        LocalCwd = "$($Config._cwd)"
        Variables = @{}
        Functions = @{}
        FunctionBodies = @{}
        PipelineIndex = 0
        # Outer shell of the command being classified. ssh -o ProxyCommand and
        # friends run differently under bash ($SHELL -c) and PowerShell
        # (CreateProcess, no shell), so the ssh block needs to know (D-9 item 6).
        OuterShell = 'bash'
        # Passed to the PowerShell engine when bash text starts PowerShell
        # (Section 8.5.7), so the sub-results carry the right attribution.
        IDE = ''
        ToolName = ''
    }
    return $session
}

function Stop-BashAstSession {
    param($Session)
    if ($null -eq $Session) { return }
    try {
        if ($Session.Writer) { $Session.Writer.Dispose() }
    } catch { }
    try {
        if ($null -ne $Session.Process -and -not $Session.Process.HasExited) { $Session.Process.Kill() }
    } catch { }
    try {
        if ($Session.Process) { $Session.Process.Dispose() }
    } catch { }
}

function Invoke-BashAstRequest {
    param($Session, [string]$Text)
    if ($null -eq $Session -or $Session.Failed) { throw 'bash parser unavailable' }
    $settings = $Session.Settings
    $elapsed = [DateTime]::UtcNow - $Session.Started
    if ($elapsed.TotalMilliseconds -ge [int]$settings.max_wall_ms) {
        $Session.Failed = $true
        $Session.FailureReason = 'bash parser unavailable: wall-clock budget exceeded'
        throw $Session.FailureReason
    }
    if ($Session.Requests -ge [int]$settings.max_requests_per_call) {
        $Session.Failed = $true
        $Session.FailureReason = 'bash parser unavailable: request budget exceeded'
        throw $Session.FailureReason
    }
    if ($script:BashAstOverride) {
        $Session.Requests++
        try {
            $answer = & $script:BashAstOverride $Text
            if ($null -eq $answer) { throw 'empty sidecar answer' }
            return $answer
        }
        catch {
            $Session.Failed = $true
            $Session.FailureReason = "bash parser unavailable: $($_.Exception.Message)"
            throw $Session.FailureReason
        }
    }
    if ($null -eq $Session.Process) {
        $executable = "$($settings.executable)"
        if (-not $executable) {
            $defaultPython = Join-Path $HOME '.pretoolhook/venv-bash-ast/Scripts/python.exe'
            if (Test-Path $defaultPython) { $executable = $defaultPython }
        }
        if (-not $executable -or -not (Test-Path $executable)) {
            $Session.Failed = $true
            $Session.FailureReason = 'bash parser unavailable: Python interpreter not found'
            throw $Session.FailureReason
        }
        $sidecar = Join-Path $PSScriptRoot 'bash_ast.py'
        $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
        $startInfo.FileName = $executable
        $startInfo.Arguments = "-I -X utf8 `"$sidecar`""
        $startInfo.UseShellExecute = $false
        $startInfo.RedirectStandardInput = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $startInfo.CreateNoWindow = $true
        $process = [System.Diagnostics.Process]::new()
        $process.StartInfo = $startInfo
        try {
            if (-not $process.Start()) { throw 'sidecar start failed' }
            $Session.Process = $process
            $Session.Writer = $process.StandardInput
            $utf8 = [System.Text.UTF8Encoding]::new($false)
            $Session.Reader = [System.IO.StreamReader]::new($process.StandardOutput.BaseStream, $utf8)
            $hello = '{"op":"hello"}'
            $bytes = $utf8.GetBytes($hello + "`n")
            $Session.Writer.BaseStream.Write($bytes, 0, $bytes.Length)
            $Session.Writer.BaseStream.Flush()
            $readTask = $Session.Reader.ReadLineAsync()
            if (-not $readTask.Wait([int]$settings.startup_timeout_ms)) { throw 'sidecar startup timeout' }
            $helloAnswer = $readTask.Result | ConvertFrom-Json
            if (-not $helloAnswer.ok -or $helloAnswer.protocol -ne 1) { throw 'sidecar handshake failed' }
            foreach ($name in @('tree_sitter', 'tree_sitter_bash')) {
                if ("$($helloAnswer.versions.$name)" -ne "$($settings.expected_versions.$name)") {
                    throw "sidecar version mismatch for $name"
                }
            }
            if ($settings.tree_sitter_bash_path) {
                $versionFile = Join-Path $settings.tree_sitter_bash_path 'tree-sitter.json'
                if (Test-Path $versionFile) {
                    $clone = Get-Content $versionFile -Raw | ConvertFrom-Json
                    if ("$($clone.version)" -ne "$($settings.expected_versions.tree_sitter_bash)") {
                        throw 'tree-sitter-bash clone version mismatch'
                    }
                }
            }
        }
        catch {
            try { if (-not $process.HasExited) { $process.Kill() } } catch { }
            $Session.Failed = $true
            $Session.FailureReason = "bash parser unavailable: $($_.Exception.Message)"
            throw $Session.FailureReason
        }
    }
    $Session.Requests++
    $Session.NextId++
    $id = "r$($Session.NextId)"
    $request = [PSCustomObject]@{ id = $id; text = $Text } | ConvertTo-Json -Compress -Depth 5
    try {
        $utf8 = [System.Text.UTF8Encoding]::new($false)
        $bytes = $utf8.GetBytes($request + "`n")
        $Session.Writer.BaseStream.Write($bytes, 0, $bytes.Length)
        $Session.Writer.BaseStream.Flush()
        $readTask = $Session.Reader.ReadLineAsync()
        $remaining = [int]$settings.max_wall_ms - [int][Math]::Floor(([DateTime]::UtcNow - $Session.Started).TotalMilliseconds)
        $timeout = [Math]::Min([int]$settings.request_timeout_ms, $remaining)
        if ($timeout -lt 1 -or -not $readTask.Wait($timeout)) { throw 'sidecar request timeout' }
        $line = $readTask.Result
        if ($null -eq $line) { throw 'sidecar closed output' }
        $answer = $line | ConvertFrom-Json
        if ("$($answer.id)" -ne $id) { throw 'sidecar response id mismatch' }
        return $answer
    }
    catch {
        try { if (-not $Session.Process.HasExited) { $Session.Process.Kill() } } catch { }
        $Session.Failed = $true
        $Session.FailureReason = "bash parser unavailable: $($_.Exception.Message)"
        throw $Session.FailureReason
    }
}

function ConvertTo-BashAstInvocation {
    param($Invocation)
    return $Invocation
}

function Get-BashAst {
    param($Session, [string]$Text)
    $answer = Invoke-BashAstRequest -Session $Session -Text $Text
    if ($answer.ok) {
        $normalized = @()
        foreach ($invocation in @($answer.invocations)) {
            $normalized += ConvertTo-BashAstInvocation -Invocation $invocation
        }
        $answer.invocations = $normalized
    }
    return $answer
}

function New-BashAstAsk {
    param([string]$Command, [string]$Reason, [string]$DisplayText = '', [int]$Line = 1)
    return [PSCustomObject]@{
        Command = $Command
        Decision = 'ask'
        Reason = $Reason
        MatchedPattern = 'bash-ast'
        Risk = 'unknown'
        Tier = 'unclassified'
        Origin = 'bash-ast'
        Argv = @()
        ArgvStatic = @()
        RemoteHost = $null
        DisplayText = $DisplayText
        Line = $Line
    }
}

function New-BashAstResult {
    param($Invocation, [string]$Command, [string]$Decision, [string]$Reason, [string]$Tier = 'read_only', [string]$MatchedPattern = $null, [string]$Risk = 'none', [string]$Source = '')
    $display = "$($Invocation.DisplayText) $Command".Trim()
    return [PSCustomObject]@{
        Command = $Command
        Decision = $Decision
        Reason = $Reason
        MatchedPattern = $MatchedPattern
        Risk = $Risk
        Tier = $Tier
        Origin = 'bash-ast'
        # 'structural' when Resolve-Command allowed the word through a
        # shell-shape fallback (heredoc marker, user function, ...) rather than
        # a config pattern. Callers that must fail closed check this.
        Source = $Source
        Argv = [string[]]@($Invocation.argv)
        ArgvStatic = [bool[]]@($Invocation.argv_static)
        RemoteHost = $Invocation.RemoteHost
        DisplayText = $display
        Line = [int]$Invocation.line
    }
}

function New-BashAstAllow {
    param($Invocation, [string]$Command, [string]$Reason, [string]$Tier = 'read_only', [string]$MatchedPattern = $null, [string]$Risk = 'none')
    return New-BashAstResult -Invocation $Invocation -Command $Command -Decision 'allow' -Reason $Reason -Tier $Tier -MatchedPattern $MatchedPattern -Risk $Risk
}

# =============================================================================
# Script drilldown for the bash runner (bash-ast design Section 8.8)
#
# The drilldown ENGINE (Expand-ScriptFile, Parser.ps1) is shared with the
# PowerShell runner; these helpers are the bash-side adapters: they decide when
# a bash invocation's script operand / stdin carries inspectable code, call the
# engine, and convert its entries into bash-ast result entries.
# =============================================================================

function Test-BashAstDrilldownArmed {
    # True only when the gate exists, is enabled, and lists the bash runner.
    # Everything else (no gate, disabled, powershell-only) keeps today's
    # fail-closed "not inspected" asks byte-identical.
    $gate = $script:ScriptDrilldown
    if (-not $gate -or -not [bool]$gate.Enabled) { return $false }
    return (@($gate.Runners) -contains 'bash')
}

function Test-BashAstArgLiteral {
    # Is argv[Index] a fully static, non-glob, non-indirect word? (The sidecar
    # already proved it, but the arrays can be shorter than argv.)
    param($Invocation, [int]$Index)
    $static = @($Invocation.argv_static)
    $glob = @($Invocation.argv_glob)
    $indirect = @($Invocation.argv_indirect)
    if ($Index -lt 0 -or $Index -ge $static.Count) { return $false }
    if (-not [bool]$static[$Index]) { return $false }
    if ($Index -lt $glob.Count -and [bool]$glob[$Index]) { return $false }
    if ($Index -lt $indirect.Count -and [bool]$indirect[$Index]) { return $false }
    return $true
}

function Resolve-BashAstPipelineProducer {
    # Section 8.8 item 3: 'cat <literal> | bash' carries the script on stdin even
    # though the sidecar models a pipe as no stdin at all. The producer must be
    # the stage DIRECTLY before the sink, a single static cat/type/Get-Content of
    # exactly one literal path (no wildcard, no expansion, no redirect). Anything
    # else stays a pipe and asks.
    param($Session)
    $prev = $Session.PrevInvocation
    if ($null -eq $prev) { return $null }
    if (@($prev.context) -notcontains 'pipeline stage') { return $null }
    if (@($prev.stdin).Count -gt 0 -or @($prev.redirects).Count -gt 0 -or @($prev.assignments).Count -gt 0) { return $null }
    $h = "$($prev.head)".ToLowerInvariant()
    if ($h -notin @('cat', 'type', 'get-content', 'gc')) { return $null }
    if (@($prev.argv).Count -ne 2) { return $null }
    if (-not (Test-BashAstArgLiteral -Invocation $prev -Index 1)) { return $null }
    $path = "$(@($prev.argv)[1])"
    if (-not $path -or $path -match '[*?\[\]{}$|&<>`''"()]') { return $null }
    return $path
}

function Resolve-BashAstStdinCode {
    # What (if anything) arrives on this invocation's stdin that could be code?
    #   file  - an explicit '<' read redirect, or a static cat/Get-Content producer
    #   text  - a fully quoted (non-expanding) heredoc / herestring
    # Anything dynamic returns $null so the caller keeps the fail-closed ask.
    param($Invocation, $Session)
    foreach ($sd in @($Invocation.stdin)) {
        $kind = "$($sd.kind)"
        if ($kind -eq 'file' -and [bool]$sd.static) {
            return [PSCustomObject]@{ Kind = 'file'; Value = "$($sd.path)" }
        }
        if ($kind -eq 'heredoc' -and [bool]$sd.static) {
            return [PSCustomObject]@{ Kind = 'text'; Value = "$($sd.text)" }
        }
        if ($kind -eq 'herestring' -and [bool]$sd.static) {
            return [PSCustomObject]@{ Kind = 'text'; Value = "$($sd.text)" }
        }
    }
    if (@($Invocation.stdin).Count -eq 0 -and @($Invocation.context) -contains 'pipeline stage') {
        $p = Resolve-BashAstPipelineProducer -Session $Session
        if ($p) { return [PSCustomObject]@{ Kind = 'file'; Value = $p } }
    }
    return $null
}

function Resolve-BashAstPowerShellProducer {
    # PowerShell-outer-shell twin of Resolve-BashAstPipelineProducer (8.8 item 3):
    # 'Get-Content .\f.sh | bash -s' feeds f.sh to the sink's stdin. Returns the
    # path, or $null when the stage before the sink is not exactly one static
    # cat/type/Get-Content of one literal, wildcard-free path.
    param($PipelineAst, [int]$SinkIndex)
    if ($SinkIndex -lt 1) { return $null }
    $prev = $PipelineAst.PipelineElements[$SinkIndex - 1]
    if (-not ($prev -is [System.Management.Automation.Language.CommandAst])) { return $null }
    $els = @($prev.CommandElements)
    if ($els.Count -ne 2) { return $null }
    if (-not ($els[0] -is [System.Management.Automation.Language.StringConstantExpressionAst])) { return $null }
    if ("$($els[0].Value)".ToLowerInvariant() -notin @('cat', 'type', 'get-content', 'gc')) { return $null }
    if (-not ($els[1] -is [System.Management.Automation.Language.StringConstantExpressionAst])) { return $null }
    $path = "$($els[1].Value)"
    if (-not $path -or $path -match '[*?\[\]{}$|&<>`''"()]') { return $null }
    return $path
}

function Resolve-BashAstStdinDrilldown {
    # A shell that reads its code from stdin (bash -s, ssh 'sh -s' < f, cat f |
    # bash). When the stdin is inspectable the drilldown classifies the CONTENT
    # instead of asking: a static file (explicit '<' or a cat/Get-Content
    # producer) is read through the engine; a fully quoted heredoc/herestring is
    # parsed directly. Dynamic heredocs, expansions and real pipes stay asks.
    param(
        $Invocation,
        $Session,
        $Config,
        [bool]$Remote = $false,
        [string]$RemoteHost = $null,
        [int]$Depth = 0,
        [string]$Cwd = '',
        # The content runs on the far side (ssh forwards stdin to the remote
        # shell), so the script file is read locally but classified remotely.
        [bool]$ContentRemote = $false,
        [string]$ContentCwd = ''
    )
    if (-not (Test-BashAstDrilldownArmed)) { return $null }
    $sd = Resolve-BashAstStdinCode -Invocation $Invocation -Session $Session
    if (-not $sd) { return $null }
    if ($sd.Kind -eq 'file') {
        $cwd = if ($ContentCwd) { $ContentCwd } elseif ($ContentRemote) { '~' } else { '' }
        return Invoke-BashAstDrilldown -Path $sd.Value -WrapperText $Invocation.canonical -Session $Session `
            -Remote $ContentRemote -RemoteHost $RemoteHost -Depth $Depth -ContentCwd $cwd
    }
    # Quoted heredoc / herestring: the shell performs no expansion, so the text
    # IS the code. It runs in the shell the invocation starts, so scope cwd.
    $text = $sd.Value
    if (-not $text.Trim()) { return $null }
    $nested = BashFrontEnd -Text $text -IsRemote $Remote -Cwd $Cwd -Depth ($Depth + 1) -Config $Config -Session $Session -RemoteHost $RemoteHost -Scoped
    if (@($nested).Count -eq 0) { return $null }
    return @($nested)
}

function Invoke-BashAstDrilldown {
    # Run the shared drilldown engine on a bash script file and hand back
    # bash-ast-shaped entries. $null => the caller must keep today's ask (gate
    # off, runner not listed, path trusted, or nothing inspectable).
    param(
        [string]$Path,
        [string]$WrapperText,
        $Session,
        [bool]$Remote = $false,
        [string]$RemoteHost = $null,
        [int]$Depth = 0,
        [string]$ContentCwd = ''
    )
    if (-not (Test-BashAstDrilldownArmed)) { return $null }
    if (-not $Path) { return $null }
    # A script's OWN statements resolve their relative paths against the script's
    # directory; Expand-ScriptFile publishes that anchor on the session while it
    # classifies the content (8.8 item 5), so a nested 'source ./loop-b.sh' finds
    # its sibling instead of the project cwd.
    $baseCwd = ''
    if ($Session.PSObject.Properties['DrilldownBaseCwd']) { $baseCwd = "$($Session.DrilldownBaseCwd)" }
    $entries = Expand-ScriptFile -ScriptPath $Path -WrapperText $WrapperText -Runner 'bash' -BashAst `
        -Remote $Remote -RemoteHost $RemoteHost -Depth $Depth -Session $Session -Cwd $ContentCwd -BaseCwd $baseCwd
    if ($null -eq $entries) { return $null }
    $out = @()
    foreach ($e in @($entries)) {
        if ($e.PSObject.Properties['AtomicReason']) {
            # Engine FAILURE entry: the reason is a complete diagnostic (loop,
            # cap, size, not-found) and must reach the user VERBATIM, so it is
            # not run through the §6-2 script template.
            $out += [PSCustomObject]@{
                Command        = "$($e.CommandText)"
                Decision       = 'ask'
                Reason         = "$($e.AtomicReason)"
                MatchedPattern = 'script-drilldown'
                Risk           = 'unknown'
                Tier           = 'unclassified'
                Origin         = 'bash-ast'
                Source         = ''
                Argv           = @()
                ArgvStatic     = @()
                RemoteHost     = $RemoteHost
                DisplayText    = "$($e.CommandText)"
                Line           = 1
                DrilldownFailure = $true
            }
            continue
        }
        $out += $e
    }
    if (@($out).Count -eq 0) { return $null }
    return $out
}

function Resolve-BashAstPath {
    param([string]$Path, $Config, [bool]$Remote, [string]$Cwd, [string]$Verb = 'file write to')
    if ($Path -match '^/dev/(null|stdout|stderr|fd/[0-9]+)$') {
        return [PSCustomObject]@{ Decision = 'allow'; Risk = 'none'; Reason = "discard target $Path"; Target = $Path }
    }
    if (-not $Remote -and $Config._systemPathRegex -and $Path -match '^(?i)nul$') {
        return [PSCustomObject]@{ Decision = 'allow'; Risk = 'none'; Reason = "discard target $Path"; Target = $Path }
    }
    $normalized = $Path -replace '\\', '/'
    if ($normalized -match '^/dev/(null|stdout|stderr|fd/[0-9]+)$') {
        return [PSCustomObject]@{ Decision = 'allow'; Risk = 'none'; Reason = "discard target $Path"; Target = $Path }
    }
    $homePrefix = $false
    $absolute = $normalized.StartsWith('/')
    if ($normalized -eq '~' -or $normalized.StartsWith('~/')) {
        $homePrefix = $true
        $normalized = $normalized.Substring(1)
        $absolute = $false
    }
    elseif (-not $absolute -and $Remote -and $Cwd) {
        $normalized = "$Cwd/$normalized"
        $absolute = $normalized.StartsWith('/')
        $homePrefix = $normalized -eq '~' -or $normalized.StartsWith('~/')
        if ($homePrefix) { $normalized = $normalized.Substring(1); $absolute = $false }
    }
    elseif (-not $absolute -and -not $Remote -and $Cwd -and -not ($normalized -match '^[A-Za-z]:')) {
        $normalized = "$Cwd/$normalized"
        $absolute = $normalized.StartsWith('/')
    }
    $parts = @()
    foreach ($part in ($normalized -split '/')) {
        if (-not $part -or $part -eq '.') { continue }
        if ($part -eq '..') {
            if ($parts.Count -eq 0) {
                if ($homePrefix -or $absolute) { return [PSCustomObject]@{ Decision = 'ask'; Risk = 'high'; Reason = "path climbs above allowed root: $Path"; Target = $Path } }
                $parts += '..'
            }
            elseif ($parts[-1] -ne '..') { $parts = @($parts | Select-Object -SkipLast 1) }
            else { $parts += '..' }
        }
        else { $parts += $part }
    }
    $normalized = ($parts -join '/')
    if ($homePrefix) { $normalized = "~/$normalized" }
    elseif ($absolute) { $normalized = "/$normalized" }
    if ($normalized.StartsWith('/')) {
        if ($Config._systemPathRegex -and $normalized -match $Config._systemPathRegex) {
            return [PSCustomObject]@{ Decision = 'ask'; Risk = 'high'; Reason = "redirect to system path ($normalized) (high risk)"; Target = $normalized }
        }
        if ($normalized -match '^/tmp/|^/var/tmp/') {
            return [PSCustomObject]@{ Decision = 'allow'; Risk = 'low'; Reason = "redirect to temp path ($normalized) (low risk)"; Target = $normalized }
        }
        $policyPath = $normalized
    }
    elseif ($normalized -match '^[A-Za-z]:') {
        $policyPath = $normalized -replace '/', '\'
    }
    else {
        $policyPath = $normalized
    }
    if ($Remote) {
        if ($normalized -match '^/tmp/|^/var/tmp/') {
            return [PSCustomObject]@{ Decision = 'allow'; Risk = 'low'; Reason = "redirect to temp path ($normalized) (low risk)"; Target = $normalized }
        }
        if ($Config._systemPathRegex -and $normalized -match $Config._systemPathRegex) {
            return [PSCustomObject]@{ Decision = 'ask'; Risk = 'high'; Reason = "redirect to system path ($normalized) (high risk)"; Target = $normalized }
        }
        if ($normalized -match '^/tmp/|^~/' -or ($normalized -notmatch '^/' -and $Cwd -eq '~')) {
            return [PSCustomObject]@{ Decision = 'allow'; Risk = 'low'; Reason = "redirect to editable path ($normalized)"; Target = $normalized }
        }
        if ($normalized -match '^/tmp/') {
            return [PSCustomObject]@{ Decision = 'allow'; Risk = 'low'; Reason = "redirect to temp path ($normalized) (low risk)"; Target = $normalized }
        }
        return [PSCustomObject]@{ Decision = 'ask'; Risk = 'medium'; Reason = "redirect to non-editable path ($normalized) (modifying)"; Target = $normalized }
    }
    return Resolve-PathPolicy -Path $policyPath -Config $Config -Verb $Verb
}

function Resolve-BashAstRedirects {
    param($Invocation, $Config, [bool]$Remote, [string]$Cwd)
    $results = @()
    foreach ($redirect in @($Invocation.redirects)) {
        if ($redirect.kind -in @('heredoc', 'herestring', 'read', 'dup')) { continue }
        if (-not $redirect.target_static) {
            $results += New-BashAstAsk -Command $Invocation.canonical -Reason "dynamic redirect target: $($redirect.target)"
            continue
        }
        $policy = Resolve-BashAstPath -Path $redirect.target -Config $Config -Remote $Remote -Cwd $Cwd -Verb 'output redirect to'
        $pseudo = [PSCustomObject]@{
            Command = $Invocation.canonical
            Decision = $policy.Decision
            Reason = $policy.Reason
            MatchedPattern = 'redirection-target'
            Risk = $policy.Risk
            Tier = if ($policy.Decision -eq 'ask') { 'modifying' } elseif ($policy.Reason -match 'temp|editable|current') { 'editable_path' } else { 'read_only' }
            Origin = 'bash-ast'
            DisplayText = $Invocation.DisplayText
            Line = [int]$redirect.line
        }
        $results += $pseudo
    }
    return $results
}

function Resolve-BashAstDeletion {
    param($Invocation, $Config, [bool]$Remote, [string]$Cwd)
    if ($Invocation.head -notin @('rm', 'rmdir', 'unlink')) { return @() }
    $targets = @()
    $options = $true
    for ($i = 1; $i -lt @($Invocation.argv).Count; $i++) {
        $arg = "$($Invocation.argv[$i])"
        if ($arg -eq '--') { $options = $false; continue }
        if ($options -and $arg.StartsWith('-')) { continue }
        $targets += $arg
    }
    if ($targets.Count -eq 0) { return @() }
    $results = @()
    foreach ($target in $targets) {
        $index = -1
        for ($argIndex = 1; $argIndex -lt @($Invocation.argv).Count; $argIndex++) {
            if ("$($Invocation.argv[$argIndex])" -ceq $target) { $index = $argIndex; break }
        }
        $static = if ($index -ge 0 -and $index -lt @($Invocation.argv_static).Count) { [bool]$Invocation.argv_static[$index] } else { $true }
        $glob = if ($index -ge 0 -and $index -lt @($Invocation.argv_glob).Count) { [bool]$Invocation.argv_glob[$index] } else { $false }
        if (-not $static -or $glob -or $target -match '[$*?\[\]{}]') {
            $results += New-BashAstAsk -Command $Invocation.canonical -Reason "dynamic or glob deletion target: $target" -Line ([int]$Invocation.line)
            continue
        }
        $policy = Resolve-BashAstPath -Path $target -Config $Config -Remote $Remote -Cwd $Cwd -Verb 'delete of'
        if ($policy.Decision -eq 'ask') {
            $results += New-BashAstAsk -Command $Invocation.canonical -Reason $policy.Reason -Line ([int]$Invocation.line)
        }
        else {
            $results += New-BashAstAllow -Invocation $Invocation -Command $Invocation.canonical -Reason $policy.Reason -Tier 'editable_delete' -MatchedPattern $Invocation.head -Risk 'low'
        }
    }
    return $results
}

function Copy-BashAstArgvSlice {
    param($Invocation, [int]$Start)
    $argv = @($Invocation.argv)
    $static = @($Invocation.argv_static)
    $glob = @($Invocation.argv_glob)
    $count = [Math]::Max(0, $argv.Count - $Start)
    $outArgv = @(); $outStatic = @(); $outGlob = @()
    for ($i = 0; $i -lt $count; $i++) {
        $outArgv += $argv[$Start + $i]
        $outStatic += $(if ($Start + $i -lt $static.Count) { [bool]$static[$Start + $i] } else { $false })
        $outGlob += $(if ($Start + $i -lt $glob.Count) { [bool]$glob[$Start + $i] } else { $false })
    }
    return [PSCustomObject]@{ argv = $outArgv; argv_static = $outStatic; argv_glob = $outGlob; argv_indirect = @($Invocation.argv_indirect | Select-Object -Skip $Start) }
}

function New-BashAstInnerInvocation {
    param($Invocation, [int]$Start, [string]$DisplayText = '', [string]$RemoteHost = $null)
    $slice = Copy-BashAstArgvSlice -Invocation $Invocation -Start $Start
    $args = $slice.argv
    return [PSCustomObject]@{
        head = $(if ($args.Count) { $args[0] } else { '' })
        argv = [string[]]$args
        argv_static = [bool[]]$slice.argv_static
        argv_glob = [bool[]]$slice.argv_glob
        argv_indirect = [bool[]]$slice.argv_indirect
        head_static = $(if ($args.Count) { [bool]$slice.argv_static[0] } else { $false })
        canonical = ($args -join ' ')
        assignments = @()
        redirects = @($Invocation.redirects)
        stdin = @($Invocation.stdin)
        context = @($Invocation.context)
        arith = @($Invocation.arith)
        test_names = @($Invocation.test_names)
        DisplayText = $DisplayText
        line = $Invocation.line
        RemoteHost = $RemoteHost
    }
}

function New-BashAstNativeInvocation {
    # Builds an Invocation object from a PowerShell-computed native argv list so
    # Expand-BashInvocation can classify a bash wrapper without a Python re-parse
    # (the argv already reflects PowerShell's real argument passing, including the
    # dynamic placeholders Get-NativeArgv produced).
    param([string[]]$Argv, [bool[]]$Dynamic, [bool]$IsPipelineSink = $false)
    $argv = @($Argv)
    $dyn = @($Dynamic)
    $static = @()
    $glob = @()
    $indirect = @()
    for ($i = 0; $i -lt $argv.Count; $i++) {
        $d = if ($i -lt $dyn.Count) { [bool]$dyn[$i] } else { $false }
        $static += (-not $d)
        $glob += $false
        $indirect += $false
    }
    $stdin = @()
    $context = @()
    if ($IsPipelineSink) {
        $stdin = @(@{ kind = 'pipe'; text = $null; static = $false })
        $context = @('pipeline stage')
    }
    return [PSCustomObject]@{
        kind          = 'command'
        head          = $(if ($argv.Count) { "$($argv[0])" } else { '' })
        argv          = [string[]]$argv
        argv_static   = [bool[]]$static
        argv_glob     = [bool[]]$glob
        argv_indirect = [bool[]]$indirect
        head_static   = $(if ($argv.Count) { -not ($dyn.Count -gt 0 -and [bool]$dyn[0]) } else { $false })
        canonical     = ($argv -join ' ')
        assignments   = @()
        redirects     = @()
        stdin         = $stdin
        context       = $context
        arith         = @()
        test_names    = @()
        DisplayText   = ''
        line          = 1
        RemoteHost    = $null
    }
}

function Split-BashAstSshOption {
    # D-9 item 8: OpenSSH reads an -o value as a key, then "=" or whitespace,
    # then the rest of the text. The key is case-insensitive.
    param([string]$Value)
    if ($Value -match '^(?<k>[A-Za-z][A-Za-z0-9]*)[=\s](?<v>.*)$') {
        return @{ Key = $Matches['k'].ToLowerInvariant(); Value = $Matches['v']; Ask = $false; Reason = '' }
    }
    return @{ Key = ''; Value = ''; Ask = $true; Reason = "ssh -o option key cannot be read: $Value" }
}

function Test-BashAstSshHostToken {
    # D-9 item 6d: a substituted host or user must be a plain host token.
    # Anything else is the CVE-2023-51385 shell-injection pattern.
    param([string]$Value)
    if ([string]::IsNullOrEmpty($Value)) { return $false }
    if ($Value.StartsWith('-')) { return $false }
    if ($Value -match '^\[[0-9A-Fa-f:.]+\]$') { return $true }
    return ($Value -cmatch '^[A-Za-z0-9._@:-]+$')
}

function Resolve-BashAstSshPercent {
    # D-9 item 6d: substitute the OpenSSH %-tokens with their static values
    # before classification. Returns @{ Value; Ask; Reason }.
    param([string]$Value, [string]$HostName, [string]$Port, [string]$User, [bool]$PortUnknown, [bool]$UserUnknown)
    # Documented tokens that carry no classifiable content: replaced with a
    # fixed placeholder word.
    $placeholder = @('d', 'i', 'l', 'u', 'C', 'c', 's', 'f', 'K', 'k', 'j', 'J', 'T', 'R', 'L')
    $out = New-Object System.Text.StringBuilder
    $i = 0
    while ($i -lt $Value.Length) {
        $ch = $Value[$i]
        if ($ch -ne '%') { [void]$out.Append($ch); $i++; continue }
        if (($i + 1) -ge $Value.Length) {
            return @{ Value = ''; Ask = $true; Reason = 'ssh option value ends with a bare %' }
        }
        $t = "$($Value[$i + 1])"
        $i += 2
        if ($t -ceq '%') { [void]$out.Append('%') }
        elseif ($t -ceq 'h' -or $t -ceq 'n') {
            if (-not (Test-BashAstSshHostToken -Value $HostName)) {
                return @{ Value = ''; Ask = $true; Reason = "ssh %-token %$t substitutes an unusable host: $HostName" }
            }
            [void]$out.Append($HostName)
        }
        elseif ($t -ceq 'p') {
            if ($PortUnknown) { return @{ Value = ''; Ask = $true; Reason = 'ssh %p port is dynamic' } }
            [void]$out.Append($Port)
        }
        elseif ($t -ceq 'r') {
            if ($UserUnknown) { return @{ Value = ''; Ask = $true; Reason = 'ssh %r user is dynamic' } }
            if (-not (Test-BashAstSshHostToken -Value $User)) {
                return @{ Value = ''; Ask = $true; Reason = "ssh %r substitutes an unusable user: $User" }
            }
            [void]$out.Append($User)
        }
        elseif ($placeholder -ccontains $t) { [void]$out.Append('TOKEN') }
        else { return @{ Value = ''; Ask = $true; Reason = "unknown ssh %-token %$t in option value" } }
    }
    return @{ Value = $out.ToString(); Ask = $false; Reason = '' }
}

function Resolve-BashAstSshLocalCommand {
    # D-9 item 6b: under outer shell PowerShell OpenSSH runs the option value
    # with CreateProcess (no shell). Split with the Windows rules, reduce the
    # program word to its name and classify the list as one local command.
    param([string]$Value, [string]$Canonical, $Session, [int]$Depth, [string]$Cwd)
    $results = [System.Collections.Generic.List[object]]::new()
    $words = @(ConvertFrom-CommandLineToArgvW -CmdLine $Value)
    $words = @($words | Where-Object { "$_" -ne '' })
    if ($words.Count -eq 0) {
        $results.Add((New-BashAstAsk -Command $Canonical -Reason 'ssh option command is empty')) | Out-Null
        return $results.ToArray()
    }
    $progRaw = "$($words[0])"
    if ($progRaw -cmatch '(?i)[.](bat|cmd)$') {
        $results.Add((New-BashAstAsk -Command $Canonical -Reason "ssh option command is a batch file (cmd.exe runs it): $progRaw")) | Out-Null
        return $results.ToArray()
    }
    $name = $progRaw -replace '^.*[\\/]', ''
    if ($name -cmatch '(?i)[.](exe|com)$') { $name = $name.Substring(0, $name.Length - 4) }
    $name = $name.ToLowerInvariant()
    if (-not $name) {
        $results.Add((New-BashAstAsk -Command $Canonical -Reason 'ssh option command has no program word')) | Out-Null
        return $results.ToArray()
    }
    $interpreters = @('cmd', 'powershell', 'pwsh', 'bash', 'sh', 'dash', 'zsh', 'ksh', 'ash', 'mksh', 'wsl', 'python', 'python3', 'py', 'node', 'nodejs', 'perl', 'ruby')
    if ($name -in $interpreters) {
        $results.Add((New-BashAstAsk -Command $Canonical -Reason "ssh option command runs a shell or interpreter ($name)")) | Out-Null
        return $results.ToArray()
    }
    $argv = @($name)
    for ($k = 1; $k -lt $words.Count; $k++) { $argv += "$($words[$k])" }
    $dyn = @()
    for ($k = 0; $k -lt $argv.Count; $k++) { $dyn += $false }
    $inv = New-BashAstNativeInvocation -Argv ([string[]]$argv) -Dynamic ([bool[]]$dyn)
    $entries = @(Expand-BashInvocation -Invocation $inv -Session $Session -Remote $false -RemoteHost $null -Depth ($Depth + 1) -Cwd $Cwd)
    foreach ($e in $entries) {
        # D-9 item 6e: the option value must never be allowed by a legacy
        # structural fallback ("heredoc delimiter or marker", "user function
        # call"). Only a real config pattern may allow it.
        if ($e.Decision -eq 'allow' -and "$($e.Source)" -eq 'structural') {
            $results.Add((New-BashAstAsk -Command $Canonical -Reason "ssh option command is not a known program: $name")) | Out-Null
            continue
        }
        $results.Add($e) | Out-Null
    }
    return $results.ToArray()
}

function Test-BashAstVariableName {
    param([string]$Name, [bool]$AllowSubscript = $false)
    if ($Name -match '^[A-Za-z_][A-Za-z0-9_]*$') { return $true }
    if ($AllowSubscript -and $Name -match '^[A-Za-z_][A-Za-z0-9_]*\[[0-9]+\]$') { return $true }
    return $false
}

function Record-BashAstVariable {
    param($Session, [string]$Name, [string]$Value, [bool]$Static, [string]$Via = 'assignment', [bool]$Subscript = $false, [bool]$Numeric = $false)
    $numeric = ($Numeric -or ($Static -and $Value -match '^-?[0-9]+([.][0-9]+)?$'))
    $Session.Variables[$Name] = [PSCustomObject]@{
        name = $Name
        value = $Value
        static = $Static
        via = $Via
        subscript = $Subscript
        numeric = $numeric
    }
}

function Test-BashAstArithmetic {
    param($Invocation, $Session, [string]$Command)
    $asks = @()
    $settings = $Session.Settings
    $numericSpecial = @('#', '?', '$$', '!', 'RANDOM', 'SRANDOM', 'SECONDS', 'EPOCHSECONDS', 'LINENO', 'BASHPID', 'PPID', 'UID', 'EUID', 'OPTIND')
    # test/[ with -eq -gt ... are integer comparisons, not arithmetic contexts
    # (design 8.4.8 "Not affected"). The sidecar emits test_arith for both forms.
    $head = "$($Invocation.head)"
    $skipTestArith = ($head -eq '[' -or $head -eq 'test')
    foreach ($arith in @($Invocation.arith)) {
        if ($skipTestArith -and "$($arith.kind)" -eq 'test_arith') { continue }
        if ($Invocation.kind -eq 'arith' -and "$($arith.kind)" -eq 'for (( ))') {
            foreach ($operand in @($arith.operands)) {
                if ($operand.type -eq 'name') {
                    Record-BashAstVariable -Session $Session -Name $operand.value -Value '0' -Static $true -Via 'for_counter'
                }
            }
        }
        foreach ($operand in @($arith.operands)) {
            $type = "$($operand.type)"
            $value = "$($operand.value)"
            if ($type -in @('string', 'substitution', 'indirect')) {
                $asks += New-BashAstAsk -Command $Command -Reason 'text is evaluated as arithmetic'
                continue
            }
            if ($type -eq 'name') {
                $name = $value
                if ($Session.Variables.ContainsKey($name)) {
                    $assigned = $Session.Variables[$name]
                    if ($assigned.via -in @('printf', 'read', 'mapfile', 'readarray', 'getopts', 'wait')) {
                        $asks += New-BashAstAsk -Command $Command -Reason "value of $name is evaluated as arithmetic"
                        continue
                    }
                    if ($settings.arithmetic_values -eq 'strict') {
                        if (-not $assigned.numeric) {
                            $asks += New-BashAstAsk -Command $Command -Reason "value of $name is evaluated as arithmetic"
                            continue
                        }
                    }
                    elseif ($assigned.static -and "$($assigned.value)" -match '\[|\$|`') {
                        # lenient: static text containing [ $ or backtick asks
                        $asks += New-BashAstAsk -Command $Command -Reason "value of $name is evaluated as arithmetic"
                        continue
                    }
                }
                elseif ($settings.arithmetic_values -eq 'strict' -and $name -notin $numericSpecial) {
                    $asks += New-BashAstAsk -Command $Command -Reason "value of $name is evaluated as arithmetic"
                }
            }
        }
    }
    return $asks
}

function Expand-BashInvocation {
    param($Invocation, $Session, [bool]$Remote = $false, [string]$RemoteHost = $null, [int]$Depth = 0, [AllowNull()][string]$Cwd = '')
    $config = $Session.Config
    $settings = $Session.Settings
    $cwdProvided = $PSBoundParameters.ContainsKey('Cwd')
    $workingCwd = if ($cwdProvided -and $null -ne $Cwd) { $Cwd } elseif ($Remote) { $Session.RemoteCwd } else { $Session.LocalCwd }
    if ($Depth -gt [int]$settings.max_depth) {
        return ,(New-BashAstAsk -Command $Invocation.canonical -Reason "bash wrapper depth exceeded (max_depth=$($settings.max_depth))")
    }
    $argv = @($Invocation.argv)
    $static = @($Invocation.argv_static)
    $glob = @($Invocation.argv_glob)
    $indirect = @($Invocation.argv_indirect)
    $results = [System.Collections.Generic.List[object]]::new()

    foreach ($assignment in @($Invocation.assignments)) {
        $name = "$($assignment.name)"
        if (Test-DeniedEnvVarName -Name $name) {
            $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason "denied env var assignment: $name")) | Out-Null
        }
        if ($assignment.subscript) {
            $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'array subscript assignment is arithmetic')) | Out-Null
        }
        if ($name -in @('RANDOM', 'SRANDOM', 'OPTIND', 'HISTCMD') -and "$($assignment.value)" -match '\[|\$|`|\(') {
            $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason "assignment-time arithmetic on $name")) | Out-Null
        }
        Record-BashAstVariable -Session $Session -Name $name -Value "$($assignment.value)" -Static ([bool]$assignment.static) -Via $(if ($assignment.via) { $assignment.via } else { 'assignment' }) -Subscript ([bool]$assignment.subscript)
    }

    if ($Invocation.kind -eq 'declaration') {
        $isNameReference = $false
        for ($i = 1; $i -lt $argv.Count; $i++) {
            if ($argv[$i] -in @('-n', '--name')) { $isNameReference = $true }
        }
        if ($isNameReference) {
            $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'declare name reference is dynamic')) | Out-Null
        }
        for ($i = 1; $i -lt $argv.Count; $i++) {
            $arg = "$($argv[$i])"
            if ($arg.StartsWith('-')) { continue }
            if (-not $static[$i]) {
                $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'dynamic declaration argument')) | Out-Null
                continue
            }
            if ($arg -match '^([A-Za-z_][A-Za-z0-9_]*)(\[.*\])?(\+?=)(.*)$') {
                $name = $Matches[1]
                if (Test-DeniedEnvVarName -Name $name) {
                    $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason "denied env var declaration: $name")) | Out-Null
                }
                if ($Matches[2]) {
                    $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'declaration name has a subscript')) | Out-Null
                }
                $value = $Matches[4]
                Record-BashAstVariable -Session $Session -Name $name -Value $value -Static $true -Via $Invocation.head
                if ($Invocation.head -in @('declare', 'typeset', 'local') -and $argv -contains '-i' -and $value -match '\[|\$|`|\(') {
                    $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'text is evaluated as arithmetic')) | Out-Null
                }
            }
            elseif (-not (Test-BashAstVariableName -Name $arg -AllowSubscript $true)) {
                $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'variable name with subscript or expansion')) | Out-Null
            }
        }
    }

    if ($Invocation.head -in @('printf', 'read', 'mapfile', 'readarray', 'getopts')) {
        for ($i = 1; $i -lt $argv.Count; $i++) {
            $option = "$($argv[$i])"
            $takesName = ($option -eq '-v') -or ($Invocation.head -eq 'read' -and $option -eq '-a') -or ($Invocation.head -in @('mapfile', 'readarray') -and $option -eq '-C')
            if ($takesName) {
                if (($i + 1) -ge $argv.Count) {
                    $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'missing variable assignment name')) | Out-Null
                }
                else {
                    $name = "$($argv[$i + 1])"
                    if (-not $static[$i + 1] -or -not (Test-BashAstVariableName -Name $name -AllowSubscript $true) -or (Test-DeniedEnvVarName -Name $name)) {
                        $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason "invalid or denied variable assignment name: $name")) | Out-Null
                    }
                    $value = if ($Invocation.head -eq 'printf' -and ($i + 2) -lt $argv.Count) { "$($argv[$i + 2])" } else { '' }
                    $valueStatic = if ($Invocation.head -eq 'printf' -and ($i + 2) -lt $argv.Count) { [bool]$static[$i + 2] } else { $false }
                    Record-BashAstVariable -Session $Session -Name $name -Value $value -Static $valueStatic -Via $Invocation.head
                    $i++
                }
            }
            elseif ($Invocation.head -eq 'read' -and -not $option.StartsWith('-')) {
                $name = $option
                if (-not $static[$i] -or -not (Test-BashAstVariableName -Name $name -AllowSubscript $true) -or (Test-DeniedEnvVarName -Name $name)) {
                    $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason "invalid or denied variable assignment name: $name")) | Out-Null
                }
                Record-BashAstVariable -Session $Session -Name $name -Value '' -Static $false -Via 'read'
            }
        }
    }

    if ($Invocation.kind -eq 'test' -or $Invocation.head -in @('test', '[', '[[')) {
        $names = @($Invocation.test_names)
        if ($names.Count -eq 0) {
            for ($i = 1; $i -lt $argv.Count; $i++) {
                if ($argv[$i] -in @('-v', '-R') -and ($i + 1) -lt $argv.Count) {
                    $names += [PSCustomObject]@{ op = $argv[$i]; value = "$($argv[$i + 1])"; static = [bool]$static[$i + 1] }
                    $i++
                }
            }
        }
        foreach ($name in $names) {
            $value = "$($name.value)"
            if (-not $name.static -or -not (Test-BashAstVariableName -Name $value -AllowSubscript $true) -or $value -match '\[|\$|\(') {
                $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason "dynamic test name: $value")) | Out-Null
            }
        }
    }

    for ($i = 0; $i -lt $indirect.Count; $i++) {
        if ($indirect[$i]) {
            $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'indirect variable reference')) | Out-Null
        }
    }
    foreach ($arithAsk in @(Test-BashAstArithmetic -Invocation $Invocation -Session $Session -Command $Invocation.canonical)) {
        $results.Add($arithAsk) | Out-Null
    }

    if ($Invocation.kind -in @('assignment', 'test', 'arith', 'bare_redirect')) {
        foreach ($redirectResult in @(Resolve-BashAstRedirects -Invocation $Invocation -Config $config -Remote $Remote -Cwd $workingCwd)) { $results.Add($redirectResult) | Out-Null }
        return $results.ToArray()
    }

    if ($Invocation.kind -eq 'command' -and -not $Invocation.head_static) {
        $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason "dynamic command name: $($Invocation.head)")) | Out-Null
        return $results.ToArray()
    }
    if ($Invocation.head -notmatch '^[A-Za-z0-9_@%+=:,./\[\]-]+$') {
        $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason "invalid command name: $($Invocation.head)")) | Out-Null
        return $results.ToArray()
    }

    if ($Session.Functions.ContainsKey($Invocation.head)) {
        if ($argv.Count -gt 1) {
            $body = $Session.FunctionBodies[$Invocation.head]
            if ($body -and $body -match '\$([1-9]|@|\*|#)|\bshift\b') {
                $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason "shell function $($Invocation.head) called with arguments")) | Out-Null
            }
            else {
                $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'function arguments require expansion')) | Out-Null
            }
        }
        return $results.ToArray()
    }

    if ($Invocation.head -eq 'cd') {
        if ($argv.Count -gt 1 -and $static[1]) {
            $newCwd = "$($argv[1])"
            if ($newCwd -eq '-') { $newCwd = $null }
            elseif (-not $newCwd.StartsWith('/') -and -not $newCwd.StartsWith('~') -and $newCwd -notmatch '^[A-Za-z]:') {
                $newCwd = if ($workingCwd) { "$workingCwd/$newCwd" } else { $null }
            }
        }
        else { $newCwd = $null }
        if ($Remote) { $Session.RemoteCwd = $newCwd } else { $Session.LocalCwd = $newCwd }
        $results.Add((New-BashAstAllow -Invocation $Invocation -Command $Invocation.canonical -Reason 'cd (read-only)' -Tier 'read_only' -MatchedPattern 'cd')) | Out-Null
        return $results.ToArray()
    }

    if ($Invocation.head -eq 'env' -and $argv.Count -gt 1) {
        $splitIndex = -1
        $splitCode = $null
        for ($i = 1; $i -lt $argv.Count; $i++) {
            $arg = "$($argv[$i])"
            if ($arg -eq '-S' -or $arg -eq '--split-string') {
                if (($i + 1) -lt $argv.Count) { $splitIndex = $i + 1; $splitCode = "$($argv[$i + 1])" }
                break
            }
            if ($arg -match '^-S(.+)$') { $splitIndex = $i; $splitCode = $Matches[1]; break }
            if ($arg -match '^--split-string=(.*)$') { $splitIndex = $i; $splitCode = $Matches[1]; break }
        }
        if ($null -ne $splitCode) {
            if ($splitIndex + 1 -lt $argv.Count -and $splitIndex -eq ($argv.Count - 2)) { $splitCode = ($argv[$splitIndex..($argv.Count - 1)] -join ' ') }
            $nested = BashFrontEnd -Text $splitCode -IsRemote $Remote -Cwd $workingCwd -Depth ($Depth + 1) -Config $config -Session $Session -RemoteHost $RemoteHost -Scoped
            foreach ($item in $nested) { $results.Add($item) | Out-Null }
            return $results.ToArray()
        }
        $index = 1
        $commandCwd = $workingCwd
        while ($index -lt $argv.Count) {
            if ($argv[$index] -in @('-C', '--chdir')) {
                if (($index + 1) -lt $argv.Count -and $static[$index + 1] -and "$($argv[$index + 1])".StartsWith('/')) { $commandCwd = "$($argv[$index + 1])" }
                else { $commandCwd = $null }
                $index += 2
                continue
            }
            if ("$($argv[$index])" -match '^--chdir=') {
                $commandCwd = if ("$($argv[$index])" -match '^--chdir=(/.*)$') { $Matches[1] } else { $null }
                $index++
                continue
            }
            if ("$($argv[$index])" -match '^[A-Za-z_][A-Za-z0-9_]*=') {
                $name = ("$($argv[$index])" -split '=', 2)[0]
                if (Test-DeniedEnvVarName -Name $name) { $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason "denied env var assignment: $name")) | Out-Null }
                $index++
                continue
            }
            break
        }
        if ($index -lt $argv.Count) {
            $inner = New-BashAstInnerInvocation -Invocation $Invocation -Start $index -DisplayText $Invocation.DisplayText -RemoteHost $RemoteHost
            $expanded = Expand-BashInvocation -Invocation $inner -Session $Session -Remote $Remote -RemoteHost $RemoteHost -Depth ($Depth + 1) -Cwd $commandCwd
            foreach ($item in $expanded) { $results.Add($item) | Out-Null }
        }
        return $results.ToArray()
    }

    if ($Invocation.head -in @('sudo', 'doas')) {
        $index = 1
        $login = $false
        $commandCwd = $workingCwd
        $userSwitch = $false
        $chdirGiven = $false
        while ($index -lt $argv.Count) {
            $arg = "$($argv[$index])"
            if ($arg -in @('-s', '-i', '--login')) { $login = $true; $userSwitch = $true; $index++; continue }
            if ($arg -in @('-u', '--user')) { $userSwitch = $true; $index += 2; continue }
            if ($arg -in @('-D', '--chdir')) {
                $chdirGiven = $true
                if (($index + 1) -lt $argv.Count -and $static[$index + 1] -and "$($argv[$index + 1])".StartsWith('/')) { $commandCwd = "$($argv[$index + 1])" }
                else { $commandCwd = $null }
                $index += 2
                continue
            }
            if ($arg -match '^--chdir=') {
                $chdirGiven = $true
                $commandCwd = if ($arg -match '^--chdir=(/.*)$') { $Matches[1] } else { $null }
                $index++
                continue
            }
            if ($arg -match '^-') { $index++; continue }
            break
        }
        # sudo -i/-u runs as another user, so the working directory is unknown
        # unless sudo itself was told where to run (-D/--chdir).
        if ($userSwitch -and -not $chdirGiven) {
            if ($Remote) { $Session.RemoteCwd = $null } else { $Session.LocalCwd = $null }
            $workingCwd = $null
            $commandCwd = $null
        }
        if ($index -lt $argv.Count) {
            if ($login) {
                $code = ($argv[$index..($argv.Count - 1)] -join ' ')
                if ($commandCwd) {
                    $nested = BashFrontEnd -Text $code -IsRemote $Remote -Cwd $commandCwd -Depth ($Depth + 1) -Config $config -Session $Session -RemoteHost $RemoteHost -Scoped
                }
                else {
                    $nested = BashFrontEnd -Text $code -IsRemote $Remote -CwdUnknown -Depth ($Depth + 1) -Config $config -Session $Session -RemoteHost $RemoteHost -Scoped
                }
                foreach ($item in $nested) { $results.Add($item) | Out-Null }
            }
            else {
                $inner = New-BashAstInnerInvocation -Invocation $Invocation -Start $index -DisplayText $Invocation.DisplayText -RemoteHost $RemoteHost
                $expanded = Expand-BashInvocation -Invocation $inner -Session $Session -Remote $Remote -RemoteHost $RemoteHost -Depth ($Depth + 1) -Cwd $commandCwd
                foreach ($item in $expanded) { $results.Add($item) | Out-Null }
            }
        }
        return $results.ToArray()
    }

    if ($Invocation.head -in @('bash', 'sh', 'dash', 'zsh', 'ksh', 'ash', 'mksh')) {
        $index = 1
        $code = $null
        $scriptOperand = $null
        $scriptIndex = -1
        while ($index -lt $argv.Count) {
            $arg = "$($argv[$index])"
            if ($arg -eq '--') { $index++; if ($index -lt $argv.Count) { $scriptOperand = "$($argv[$index])"; $scriptIndex = $index }; break }
            if ($arg -in @('--rcfile', '--init-file')) {
                $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'shell startup file is not inspected')) | Out-Null
                return $results.ToArray()
            }
            if ($arg -in @('-o', '+o', '-O', '+O')) { $index += 2; continue }
            if ($arg -match '^-.*c') {
                if (($index + 1) -lt $argv.Count) { $code = "$($argv[$index + 1])" }
                break
            }
            if (-not $arg.StartsWith('-')) { $scriptOperand = "$arg"; $scriptIndex = $index; break }
            $index++
        }
        if ($scriptOperand) {
            # 8.8 item 4: the first non-option word IS the script, so the
            # drilldown can read it. Otherwise (gate off, dynamic path, trusted)
            # the fail-closed ask below stays exactly as before.
            $dd = $null
            if ($scriptIndex -ge 0 -and (Test-BashAstArgLiteral -Invocation $Invocation -Index $scriptIndex)) {
                $dd = Invoke-BashAstDrilldown -Path $scriptOperand -WrapperText $Invocation.canonical -Session $Session -Remote $Remote -RemoteHost $RemoteHost -Depth $Depth
            }
            if ($dd) { foreach ($item in @($dd)) { $results.Add($item) | Out-Null }; return $results.ToArray() }
            $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason "shell script file execution not inspected: $scriptOperand")) | Out-Null
        }
        elseif ($code) {
            $nested = BashFrontEnd -Text $code -IsRemote $Remote -Cwd $workingCwd -Depth ($Depth + 1) -Config $config -Session $Session -RemoteHost $RemoteHost -Scoped
            foreach ($item in $nested) { $results.Add($item) | Out-Null }
        }
        elseif (@($Invocation.stdin).Count -gt 0 -or $Invocation.context -contains 'pipeline stage') {
            $dd = Resolve-BashAstStdinDrilldown -Invocation $Invocation -Session $Session -Config $config -Remote $Remote -RemoteHost $RemoteHost -Depth $Depth -Cwd $workingCwd
            if ($dd) { foreach ($item in @($dd)) { $results.Add($item) | Out-Null }; return $results.ToArray() }
            $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason "$($Invocation.head) script code from stdin is not inspected (fail-closed)")) | Out-Null
        }
        return $results.ToArray()
    }

    if ($Invocation.head -eq 'ssh') {
        $remoteHostName = $null
        $remoteUser = $null
        $remotePort = '22'
        $portUnknown = $false
        $userUnknown = $false
        $remoteParts = @()
        $localCmdOpts = @()
        $index = 1
        # D-9 / 8.5.6 item 4: a dynamic value is accepted only for these
        # value-taking options. Anywhere else a dynamic word => ask.
        $valueOptions = @('i', 'l', 'p', 'b', 'B', 'c', 'D', 'e', 'I', 'J', 'L', 'm', 'O', 'P', 'Q', 'R', 'S', 'W', 'w')
        # D-9 item 6: options whose value OpenSSH runs as a LOCAL command.
        $localCommandOptions = @('proxycommand', 'localcommand', 'knownhostscommand')
        $outerPowerShell = ($Session.OuterShell -eq 'powershell')
        while ($index -lt $argv.Count) {
            $arg = "$($argv[$index])"
            $argDyn = -not [bool]$static[$index]
            if ($argDyn) {
                $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'ssh option or host is a PowerShell-expanded value')) | Out-Null
                return $results.ToArray()
            }
            if ($arg -eq '--') { $index++; break }
            if ($arg.StartsWith('-') -and $arg.Length -gt 1) {
                $cluster = $arg.Substring(1)
                for ($j = 0; $j -lt $cluster.Length; $j++) {
                    $letter = "$($cluster[$j])"
                    if ($letter -in @('F', 'E', 'o')) {
                        $value = if ($j + 1 -lt $cluster.Length) { $cluster.Substring($j + 1) } elseif (($index + 1) -lt $argv.Count) { $argv[++$index] } else { $null }
                        $valueDyn = if ($j + 1 -lt $cluster.Length) { $argDyn } else { -not [bool]$static[$index] }
                        if ($valueDyn) {
                            $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason "ssh -$letter value is a PowerShell-expanded value")) | Out-Null
                            return $results.ToArray()
                        }
                        if ($letter -eq 'F') { $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'ssh -F config file is not inspected')) | Out-Null }
                        if ($letter -eq 'E' -and $value) {
                            $policy = Resolve-BashAstPath -Path $value -Config $config -Remote $false -Cwd $workingCwd
                            if ($policy.Decision -eq 'ask') { $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason $policy.Reason)) | Out-Null }
                        }
                        if ($letter -eq 'o' -and $value) {
                            $opt = Split-BashAstSshOption -Value "$value"
                            if ($opt.Ask) {
                                $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason $opt.Reason)) | Out-Null
                                return $results.ToArray()
                            }
                            $key = $opt.Key
                            $oval = $opt.Value
                            if ($key -eq 'remotecommand') {
                                # D-9 item 7: RemoteCommand runs on the server.
                                $remoteParts += $oval
                            }
                            elseif ($localCommandOptions -contains $key) {
                                # D-9 item 6: the value runs a local command. The
                                # host is only known after the option scan, so the
                                # values are classified once the loop has finished.
                                $localCmdOpts += @{ Key = $key; Value = $oval }
                            }
                        }
                        break
                    }
                    if ($letter -eq 'p' -and $j + 1 -eq $cluster.Length -and ($index + 1) -lt $argv.Count) {
                        $remotePort = "$($argv[$index + 1])"
                        if (-not $remotePort -cmatch '^[0-9]+$') { $portUnknown = $true }
                    }
                    if ($letter -eq 'l' -and $j + 1 -eq $cluster.Length -and ($index + 1) -lt $argv.Count) {
                        $remoteUser = "$($argv[$index + 1])"
                    }
                    if ($valueOptions -contains $letter) {
                        if ($j + 1 -eq $cluster.Length) { $index++ }
                        break
                    }
                }
                $index++
                continue
            }
            $remoteHostName = $arg
            $index++
            break
        }
        if ($index -lt $argv.Count) {
            # 8.6 item 9: under outer shell PowerShell a dynamic word is the
            # placeholder text, which the remote shell would receive literally,
            # so it must ask. Under outer shell bash the joined text is re-parsed
            # by the bash front end below, which classifies the expansion itself.
            if ($outerPowerShell) {
                for ($k = $index; $k -lt $argv.Count; $k++) {
                    if (-not [bool]$static[$k]) {
                        $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'remote command contains PowerShell-expanded values')) | Out-Null
                        return $results.ToArray()
                    }
                }
            }
            $remoteParts += @($argv[$index..($argv.Count - 1)])
        }
        # D-9 item 6d: the substituted host and user must be plain tokens.
        $hostName = if ($remoteHostName) { ($remoteHostName -replace '^[^@]+@', '') } else { '' }
        if ($remoteHostName -and $remoteHostName -match '^(?<u>[^@]+)@') { $remoteUser = $Matches['u'] }
        if (@($localCmdOpts).Count -gt 0) {
            if (-not (Test-BashAstSshHostToken -Value $hostName)) {
                $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason "ssh host is not a plain host token: $hostName")) | Out-Null
                return $results.ToArray()
            }
            if (-not $remoteUser) { $remoteUser = 'USER' }
            if (-not (Test-BashAstSshHostToken -Value $remoteUser)) {
                $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason "ssh user is not a plain user token: $remoteUser")) | Out-Null
                return $results.ToArray()
            }
        }
        foreach ($opt in @($localCmdOpts)) {
            $key = $opt.Key
            $sub = Resolve-BashAstSshPercent -Value $opt.Value -HostName $hostName -Port $remotePort -User $remoteUser -PortUnknown $portUnknown -UserUnknown $userUnknown
            if ($sub.Ask) {
                $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason $sub.Reason)) | Out-Null
                continue
            }
            $canonical = "$($Invocation.canonical)"
            if ($outerPowerShell -and $key -in @('localcommand', 'knownhostscommand')) {
                # D-9 item 6c: unverified path; accept only a value that behaves
                # the same whether OpenSSH starts it directly or through cmd.exe.
                if ($sub.Value -cmatch '[&|<>^%()"]') {
                    $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason "ssh -o $key value contains cmd characters")) | Out-Null
                    continue
                }
            }
            if ($outerPowerShell) {
                $entries = @(Resolve-BashAstSshLocalCommand -Value $sub.Value -Canonical $canonical -Session $Session -Depth $Depth -Cwd $workingCwd)
            }
            else {
                # D-9 item 6a: OpenSSH runs the value with $SHELL -c.
                $entries = @(BashFrontEnd -Text $sub.Value -IsRemote $false -Cwd $workingCwd -Depth ($Depth + 1) -Config $config -Session $Session -Scoped)
            }
            foreach ($e in $entries) { $results.Add($e) | Out-Null }
        }
        $wrapper = [PSCustomObject]@{
            Command = if ($remoteHostName) { "ssh $remoteHostName" } else { 'ssh' }
            Decision = if ($config.global_modifying_strictness -eq 'strict') { 'ask' } else { 'allow' }
            Reason = 'ssh (strictness-gated)'
            MatchedPattern = 'ssh'
            Risk = 'low'
            Tier = 'strictness_gated'
            Origin = 'bash-ast'
            Argv = [string[]]$argv
            ArgvStatic = [bool[]]$static
            RemoteHost = $remoteHostName
            DisplayText = "<ssh:$remoteHostName>"
            Line = [int]$Invocation.line
        }
        $results.Add($wrapper) | Out-Null
        if ($remoteParts.Count -gt 0) {
            $remoteText = $remoteParts -join ' '
            $nested = BashFrontEnd -Text $remoteText -IsRemote $true -Cwd '~' -Depth ($Depth + 1) -Config $config -Session $Session -RemoteHost $remoteHostName -Scoped
            foreach ($item in $nested) { $results.Add($item) | Out-Null }
        }
        if (@($Invocation.stdin).Count -gt 0 -or $Invocation.context -contains 'pipeline stage') {
            # ssh forwards stdin to the remote side, where it can be code. The
            # file is read LOCALLY but its statements run REMOTELY (8.8 item 3).
            $dd = Resolve-BashAstStdinDrilldown -Invocation $Invocation -Session $Session -Config $config -Remote $true -RemoteHost $remoteHostName -Depth $Depth -Cwd '~' -ContentRemote $true -ContentCwd '~'
            if ($dd) { foreach ($item in @($dd)) { $results.Add($item) | Out-Null }; return $results.ToArray() }
            $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'ssh script code from stdin is not inspected (fail-closed)')) | Out-Null
        }
        return $results.ToArray()
    }

    # D-3 / 8.5.7: bash text that starts PowerShell (Claude Code's Bash tool on
    # Windows runs Git Bash, and wraps PowerShell as pwsh -NoProfile -Command '...').
    if ($Invocation.head -in @('pwsh', 'powershell')) {
        $index = 1
        $hasCommand = $false
        while ($index -lt $argv.Count) {
            $arg = "$($argv[$index])"
            $lower = $arg.ToLowerInvariant()
            if ($lower -in @('-command', '-c')) { $hasCommand = $true; $index++; break }
            if ($lower -in @('-encodedcommand', '-enc', '-e')) {
                $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'PowerShell -EncodedCommand content is not decoded')) | Out-Null
                return $results.ToArray()
            }
            if ($lower -in @('-file', '-f')) {
                $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason "PowerShell script file execution not inspected: $arg")) | Out-Null
                return $results.ToArray()
            }
            if ($arg.StartsWith('-')) { $index++; continue }
            break
        }
        if ($hasCommand) {
            if ($index -ge $argv.Count) {
                $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'PowerShell -Command has no code argument')) | Out-Null
                return $results.ToArray()
            }
            for ($k = $index; $k -lt $argv.Count; $k++) {
                if (-not [bool]$static[$k]) {
                    $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'PowerShell -Command code is a shell-expanded value')) | Out-Null
                    return $results.ToArray()
                }
            }
            # 8.5.7 item 1: the arguments after the flag are joined with one
            # space and classified by the existing PowerShell engine.
            $inner = $argv[$index..($argv.Count - 1)] -join ' '
            $engine = Invoke-ClassifyEngine -command $inner -Config $config -ForceDomain powershell -IsRemote $Remote -Depth ($Depth + 1) -AllowArbitration $false -IDE "$($Session.IDE)" -toolName "$($Session.ToolName)" -OuterShell 'powershell'
            foreach ($sr in @($engine.SubResults)) { $results.Add($sr) | Out-Null }
            if (@($engine.SubResults).Count -eq 0) {
                $results.Add([PSCustomObject]@{
                    Command = $inner; Decision = $engine.Decision; Reason = $engine.Reason
                    MatchedPattern = $engine.MatchedPattern; Risk = 'unknown'; Tier = 'unclassified'
                    Origin = 'bash-ast'; Source = ''; Argv = [string[]]$argv; ArgvStatic = [bool[]]$static
                    RemoteHost = $RemoteHost; DisplayText = $Invocation.DisplayText; Line = [int]$Invocation.line
                }) | Out-Null
            }
            return $results.ToArray()
        }
        if (@($Invocation.stdin).Count -gt 0 -or $Invocation.context -contains 'pipeline stage') {
            $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason "$($Invocation.head) reads code from stdin (fail-closed)")) | Out-Null
        }
        else {
            $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'PowerShell invocation without -Command is not analysed')) | Out-Null
        }
        return $results.ToArray()
    }

    if ($Invocation.head -eq 'docker' -and $argv.Count -gt 1 -and $argv[1] -eq 'exec') {
        $index = 2
        while ($index -lt $argv.Count -and "$($argv[$index])".StartsWith('-')) { $index += 2 }
        if ($index -lt $argv.Count) { $index++ }
        if ($index -lt $argv.Count) {
            $inner = New-BashAstInnerInvocation -Invocation $Invocation -Start $index -DisplayText "<docker:$($argv[2])>" -RemoteHost $argv[2]
            $expanded = Expand-BashInvocation -Invocation $inner -Session $Session -Remote $true -RemoteHost $argv[2] -Depth ($Depth + 1)
            foreach ($item in $expanded) { $results.Add($item) | Out-Null }
        }
        return $results.ToArray()
    }

    if ($Invocation.head -in @('timeout', 'nohup', 'nice', 'ionice', 'stdbuf', 'setsid', 'time', 'exec', 'builtin', 'coproc')) {
        $index = 1
        while ($index -lt $argv.Count -and "$($argv[$index])".StartsWith('-')) { $index++ }
        if ($Invocation.head -eq 'timeout' -and $index -lt $argv.Count) { $index++ }
        if ($index -lt $argv.Count) {
            $inner = New-BashAstInnerInvocation -Invocation $Invocation -Start $index -DisplayText $Invocation.DisplayText -RemoteHost $RemoteHost
            $expanded = Expand-BashInvocation -Invocation $inner -Session $Session -Remote $Remote -RemoteHost $RemoteHost -Depth ($Depth + 1) -Cwd $workingCwd
            foreach ($item in $expanded) { $results.Add($item) | Out-Null }
        }
        return $results.ToArray()
    }

    if ($Invocation.head -eq 'command') {
        if ($argv.Count -gt 1 -and "$($argv[1])" -match '^-([vV]|[a-zA-Z]*[vV][a-zA-Z]*)$') {
            return ,(New-BashAstAllow -Invocation $Invocation -Command $Invocation.canonical -Reason 'command lookup (read-only)' -Tier 'read_only')
        }
        $index = 1
        while ($index -lt $argv.Count -and "$($argv[$index])".StartsWith('-')) { $index++ }
        if ($index -lt $argv.Count) {
            $inner = New-BashAstInnerInvocation -Invocation $Invocation -Start $index -DisplayText $Invocation.DisplayText -RemoteHost $RemoteHost
            $expanded = Expand-BashInvocation -Invocation $inner -Session $Session -Remote $Remote -RemoteHost $RemoteHost -Depth ($Depth + 1) -Cwd $workingCwd
            foreach ($item in $expanded) { $results.Add($item) | Out-Null }
        }
        return $results.ToArray()
    }

    if ($Invocation.head -eq 'xargs') {
        $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'xargs input comes from stdin')) | Out-Null
        return $results.ToArray()
    }
    if ($Invocation.head -eq 'eval') {
        $nested = BashFrontEnd -Text (@($argv | Select-Object -Skip 1) -join ' ') -IsRemote $Remote -Cwd $workingCwd -Depth ($Depth + 1) -Config $config -Session $Session -RemoteHost $RemoteHost
        foreach ($item in $nested) { $results.Add($item) | Out-Null }
        return $results.ToArray()
    }
    if ($Invocation.head -in @('mapfile', 'trap')) {
        $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'command string is executed by shell builtin')) | Out-Null
        return $results.ToArray()
    }

    $pythonIsolated = $false
    if ($Invocation.head -in @('python', 'python3', 'py')) { $pythonIsolated = Test-BashAstPythonIsolated -Argv $argv }
    if ($Invocation.head -in @('python', 'python3', 'py') -and $Remote) {
        if (-not $pythonIsolated) { $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'remote Python without isolated mode')) | Out-Null }
    }

    # Inline Python (review M5): the AST already proved the -c code word is a
    # static argument, so hand the exact word to the checker and skip the raw
    # token shell-invariance test (which the canonical re-quoting would fail).
    # Remote python reaches here only when isolated (checked above), because the
    # remote working folder cannot be inspected for shadowing modules.
    if ($Invocation.head -in @('python', 'python3', 'py') -and ((-not $Remote) -or $pythonIsolated)) {
        $pyRes = Resolve-BashAstInlinePython -Invocation $Invocation -Argv $argv -Static $static -Config $config
        if ($null -ne $pyRes) {
            foreach ($item in @($pyRes)) { $results.Add($item) | Out-Null }
            return $results.ToArray()
        }
    }

    $safeDynamic = @($settings.dynamic_args_safe)
    $builtinHeads = @('', ':', '[', '[[', 'test', 'pwd', 'set', 'true', 'false', 'cd', 'export', 'declare', 'local', 'readonly', 'typeset', 'unset', 'printf', 'read', 'mapfile', 'readarray', 'getopts', 'trap', 'command', 'eval', 'exec', 'builtin', 'source', '.')
    if ($Invocation.head -notin $safeDynamic -and $Invocation.head -notin $builtinHeads) {
        for ($i = 1; $i -lt $argv.Count; $i++) {
            if (-not $static[$i]) {
                $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason "dynamic argument to $($Invocation.head)")) | Out-Null
                break
            }
        }
    }

    $deletionResults = @(Resolve-BashAstDeletion -Invocation $Invocation -Config $config -Remote $Remote -Cwd $workingCwd)
    foreach ($redirectResult in @(Resolve-BashAstRedirects -Invocation $Invocation -Config $config -Remote $Remote -Cwd $workingCwd)) { $results.Add($redirectResult) | Out-Null }
    if ($deletionResults.Count -gt 0) {
        foreach ($item in $deletionResults) { $results.Add($item) | Out-Null }
        return $results.ToArray()
    }

    if ($Invocation.head -in @(':', 'true', 'false', 'test', 'pwd', 'break', 'continue', 'return', 'exit', 'shift')) {
        if ($Invocation.head -eq 'set' -and $argv -contains '--') {
            $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'set -- overwrites positional parameters')) | Out-Null
        }
        else {
            $results.Add((New-BashAstAllow -Invocation $Invocation -Command $Invocation.canonical -Reason "$($Invocation.head) (read-only)" -Tier 'read_only' -MatchedPattern $Invocation.head)) | Out-Null
        }
        return $results.ToArray()
    }
    if ($Invocation.head -eq 'set') {
        if ($argv -contains '--') {
            $results.Add((New-BashAstAsk -Command $Invocation.canonical -Reason 'set -- overwrites positional parameters')) | Out-Null
        }
        else {
            $results.Add((New-BashAstAllow -Invocation $Invocation -Command $Invocation.canonical -Reason 'set (option flags only)' -Tier 'read_only' -MatchedPattern 'set')) | Out-Null
        }
        return $results.ToArray()
    }
    if ($Invocation.head -eq 'read') {
        $results.Add((New-BashAstAllow -Invocation $Invocation -Command $Invocation.canonical -Reason 'read (read-only)' -Tier 'read_only' -MatchedPattern 'read')) | Out-Null
        return $results.ToArray()
    }
    if ($argv.Count -eq 1 -and $Invocation.head -in $safeDynamic) {
        $results.Add((New-BashAstAllow -Invocation $Invocation -Command $Invocation.canonical -Reason "$($Invocation.head) (read-only)" -Tier 'read_only' -MatchedPattern $Invocation.head)) | Out-Null
        return $results.ToArray()
    }

    if ($Invocation.head -in @('source', '.')) {
        # 8.8 item 2: 'source FILE' / '. FILE' run FILE in THIS shell, so the
        # drilldown reads it. A dynamic or multi-argument operand stays the
        # unknown-command fallthrough below.
        $dd = $null
        if ($argv.Count -eq 2 -and (Test-BashAstArgLiteral -Invocation $Invocation -Index 1)) {
            $dd = Invoke-BashAstDrilldown -Path "$($argv[1])" -WrapperText $Invocation.canonical -Session $Session -Remote $Remote -RemoteHost $RemoteHost -Depth $Depth
        }
        if ($dd) { foreach ($item in @($dd)) { $results.Add($item) | Out-Null }; return $results.ToArray() }
    }

    $commandText = $Invocation.canonical
    $domain = Get-CommandDomain -Command $commandText
    if ($domain -eq 'powershell') { $domain = 'linux' }
    $pipeStdin = @($Invocation.stdin | Where-Object { $_.kind -eq 'pipe' })
    $ctx = New-ResolveContext -HasStdinSource (@($Invocation.stdin).Count -gt 0) -StdinText $(if (@($Invocation.stdin).Count) { $Invocation.stdin[0].text } else { $null }) -StdinIsLiteral $(if (@($Invocation.stdin).Count) { [bool]$Invocation.stdin[0].static } else { $false }) -IsPipelineSink ($pipeStdin.Count -gt 0) -IsRemote $Remote -Depth $Depth -Cwd ([string]$workingCwd)
    $resolved = Resolve-Command -Command $commandText -Domain $domain -Config $config -IsRemote $Remote -Ctx $ctx
    $tier = $resolved.Tier
    if ($resolved.Decision -eq 'allow' -and $tier -in @('', 'read_only') -and @($Invocation.redirects | Where-Object { $_.kind -in @('write', 'append', 'readwrite') }).Count -gt 0) { $tier = 'editable_path' }
    $results.Add((New-BashAstResult -Invocation $Invocation -Command $commandText -Decision $resolved.Decision -Reason $resolved.Reason -Tier $tier -MatchedPattern $resolved.MatchedPattern -Risk $resolved.Risk -Source "$($resolved.Source)")) | Out-Null
    return $results.ToArray()
}

function BashFrontEnd {
    param(
        [string]$Text,
        [bool]$IsRemote = $false,
        [AllowNull()][string]$Cwd = '',
        [int]$Depth = 0,
        $Config,
        $Session,
        [string]$RemoteHost = $null,
        # Marks a nested call that runs in its own shell (bash -c, sudo -i, ssh
        # remote text): cwd changes made inside are reverted when we return.
        [switch]$Scoped,
        # The working directory inside this scope is unknown (e.g. sudo -i runs
        # in another user's home), so relative paths cannot be resolved.
        [switch]$CwdUnknown
    )
    if ($Depth -gt [int]$Session.Settings.max_depth) { return ,(New-BashAstAsk -Command $Text -Reason "bash wrapper depth exceeded (max_depth=$($Session.Settings.max_depth))") }
    $answer = Get-BashAst -Session $Session -Text $Text
    if (-not $answer.ok) {
        $kind = if (@($answer.errors).Count) { $answer.errors[0].kind } else { 'error' }
        $line = if (@($answer.errors).Count) { $answer.errors[0].line } else { 1 }
        $gap = if (@($answer.errors).Count -and $answer.errors[0].gap) { " ($($answer.errors[0].gap))" } else { '' }
        $kindText = if ($kind -eq 'grammar_gap') { 'grammar gap' } else { $kind }
        return ,(New-BashAstAsk -Command $Text -Reason "bash parse error ($kindText at line $line$gap)")
    }
    if ($Depth -eq 0) {
        $Session.Functions = @{}
        $Session.FunctionBodies = @{}
        $Session.Variables = @{}
    }
    $savedLocalCwd = $Session.LocalCwd
    $savedRemoteCwd = $Session.RemoteCwd
    # PrevInvocation is scoped to THIS text's invocation list; a nested
    # BashFrontEnd (bash -c, ssh remote text) must not leave its own tail behind.
    $savedPrevInv = $Session.PrevInvocation
    try {
        $scopeCwd = if ($CwdUnknown) { $null }
                    elseif ($Cwd) { $Cwd }
                    elseif ($IsRemote) { '~' }
                    else { $Config._cwd }
        if ($IsRemote) { $Session.RemoteCwd = $scopeCwd } else { $Session.LocalCwd = $scopeCwd }
        foreach ($name in @($answer.functions)) { $Session.Functions[$name] = $true }
        $loopWrites = @($answer.loop_writes)
        $loopWriteIdx = 0
        $prevInv = $null
        $results = [System.Collections.Generic.List[object]]::new()
        foreach ($invocation in @($answer.invocations)) {
            $invocation | Add-Member -MemberType NoteProperty -Name 'DisplayText' -Value $(if ($IsRemote -and $RemoteHost) { "<ssh:$RemoteHost>" } else { '' }) -Force
            $invocation | Add-Member -MemberType NoteProperty -Name 'RemoteHost' -Value $RemoteHost -Force
            # Record for-loop variable writes before the first invocation inside their body.
            while ($loopWriteIdx -lt $loopWrites.Count -and @($loopWrites[$loopWriteIdx].span).Count -eq 2 -and [int]$loopWrites[$loopWriteIdx].span[0] -le [int]$invocation.span[0]) {
                $lw = $loopWrites[$loopWriteIdx]
                $value = (@($lw.values) -join ' ')
                Record-BashAstVariable -Session $Session -Name "$($lw.name)" -Value $value -Static ([bool]$lw.static) -Via 'for_loop' -Numeric ([bool]$lw.numeric)
                $loopWriteIdx++
            }
            # A command inside a subshell/substitution scope cannot leak a cwd
            # change to the enclosing shell, so snapshot cwd around scoped work.
            $invScoped = @($invocation.scope).Count -eq 2
            if ($invScoped) {
                $prevLocalCwd = $Session.LocalCwd
                $prevRemoteCwd = $Session.RemoteCwd
            }
            # The sidecar models 'cat f | bash' as two stages with NO stdin on
            # either, so a shell stage must be able to look at the stage directly
            # before it (8.8 item 3 producer rule).
            $Session | Add-Member -Force NoteProperty 'PrevInvocation' $prevInv
            $prevInv = $invocation
            $expanded = Expand-BashInvocation -Invocation $invocation -Session $Session -Remote $IsRemote -RemoteHost $RemoteHost -Depth $Depth
            if ($invScoped) {
                $Session.LocalCwd = $prevLocalCwd
                $Session.RemoteCwd = $prevRemoteCwd
            }
            foreach ($item in $expanded) { $results.Add($item) | Out-Null }
        }
        return $results.ToArray()
    }
    finally {
        # A nested shell (bash -c, sudo -i, ssh remote text) cannot change the
        # cwd of the shell that invoked it.
        if ($Scoped) {
            $Session.LocalCwd = $savedLocalCwd
            $Session.RemoteCwd = $savedRemoteCwd
        }
        $Session | Add-Member -Force NoteProperty 'PrevInvocation' $savedPrevInv
    }
}

function Invoke-BashAstClassification {
    param([string]$Command, $Config, [string]$OuterShell = 'bash')
    $session = New-BashAstSession -Config $Config
    try {
        $entries = @(BashFrontEnd -Text $Command -IsRemote ($OuterShell -eq 'bash') -Cwd "$($Config._cwd)" -Depth 0 -Config $Config -Session $session)
        $blocking = @($entries | Where-Object { $_.Decision -eq 'ask' })
        $decision = if ($blocking.Count) { 'ask' } else { 'allow' }
        $reason = if ($blocking.Count) { ($blocking.Reason -join '; ') } else { 'read-only' }
        return [PSCustomObject]@{ Decision = $decision; Reason = $reason; ExitCode = 0; Command = $Command; SubResults = $entries; IsSkipped = $false; IsUnknown = $false }
    }
    finally { Stop-BashAstSession -Session $session }
}
