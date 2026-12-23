<#
.SYNOPSIS
    Loads, validates, and pre-compiles the config.json configuration file.

.DESCRIPTION
    ConfigLoader.ps1 provides two functions:
    - Load-Config: Main entry point that reads the JSON config file, validates it,
      pre-compiles all regex patterns, and returns the validated config object.
    - Test-ConfigSchema: Validates the structure of the parsed config object,
      normalizes misspelled keys, and verifies all regex patterns compile.

    The config.json file may contain legacy typos (intecept_tool_name,
    ingore_tool_name) which are normalized to the correct spellings in the output.
#>

function Test-LlmBlockSchema {
    <#
    .SYNOPSIS
        Shared schema validator for the "llm_second_opinion" and
        "llm_third_opinion" config blocks (2026-09-30 pair design 3.2). The
        checks were moved VERBATIM from the inline llm_second_opinion pass;
        only the message prefix is parameterized so LLM1's throw messages stay
        byte-identical (tests match on 'llm_second_opinion.').
        Every key is validated even when the block is disabled - and for
        llm_third_opinion even when the key is IGNORED at runtime (a typo must
        throw at load, not at first use).
    #>
    param(
        [Parameter(Mandatory = $true)]$Block,
        [Parameter(Mandatory = $true)][string]$Prefix
    )
    $llm = $Block
    if ($llm -isnot [PSCustomObject] -and $llm -isnot [hashtable]) {
        throw "Configuration validation failed: '$Prefix' must be an object"
    }
    if ((Get-Member -InputObject $llm -Name 'enabled' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
        $llm.enabled -isnot [bool]) {
        throw "Configuration validation failed: '$Prefix.enabled' must be a boolean"
    }
    if ((Get-Member -InputObject $llm -Name 'attributed_verdicts' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
        $llm.attributed_verdicts -isnot [bool]) {
        throw "Configuration validation failed: '$Prefix.attributed_verdicts' must be a boolean"
    }
    if ((Get-Member -InputObject $llm -Name 'json_mode' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
        $llm.json_mode -isnot [bool]) {
        throw "Configuration validation failed: '$Prefix.json_mode' must be a boolean"
    }
    # enforce_disagree (2026-10-10): only llm_third_opinion READS this at runtime,
    # but it is validated for BOTH blocks so a stray key on llm_second_opinion is a
    # load-time throw, not a silent no-op (same "ignored keys are still validated"
    # philosophy as level/temperature). true (default) = a pair disagreement forces
    # ask (*** LLM-DISAGREE ***, D5); false = the disagreement is still DETECTED and
    # recorded (llm2.compare='disagree') but never changes the decision - the flow
    # falls through to the regular pre-pair classification (LLM1's merge drives it).
    if ((Get-Member -InputObject $llm -Name 'enforce_disagree' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
        $llm.enforce_disagree -isnot [bool]) {
        throw "Configuration validation failed: '$Prefix.enforce_disagree' must be a boolean"
    }
    if ((Get-Member -InputObject $llm -Name 'level' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
        $llm.level -notin @('all', 'complex_commands', 'complex_remote')) {
        throw "Configuration validation failed: '$Prefix.level' must be 'all', 'complex_commands', or 'complex_remote', got '$($llm.level)'"
    }
    $intFields = @('complex_min_subcommands', 'timeout_ms', 'llm_response_max_tokens')
    foreach ($f in $intFields) {
        if (Get-Member -InputObject $llm -Name $f -MemberType NoteProperty -ErrorAction SilentlyContinue) {
            $v = 0
            if (-not [int]::TryParse("$($llm.$f)", [ref]$v) -or $v -lt 1) {
                throw "Configuration validation failed: '$Prefix.$f' must be an integer >= 1, got '$($llm.$f)'"
            }
        }
    }
    if (Get-Member -InputObject $llm -Name 'temperature' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
        $tv = 0.0
        if (-not [double]::TryParse("$($llm.temperature)", [ref]$tv) -or $tv -lt 0.0 -or $tv -gt 2.0) {
            throw "Configuration validation failed: '$Prefix.temperature' must be a number between 0.0 and 2.0, got '$($llm.temperature)'"
        }
    }
    if ((Get-Member -InputObject $llm -Name 'api_key' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
        $null -ne $llm.api_key -and $llm.api_key -isnot [string]) {
        throw "Configuration validation failed: '$Prefix.api_key' must be a string"
    }
    if (Get-Member -InputObject $llm -Name 'remote_indicators' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
        if ($llm.remote_indicators -isnot [array]) {
            throw "Configuration validation failed: '$Prefix.remote_indicators' must be an array of regex strings"
        }
        foreach ($p in $llm.remote_indicators) {
            try { $null = [regex]::new($p.ToString()) }
            catch { throw "Invalid regex in $Prefix.remote_indicators: $p" }
        }
    }
    # Validate optional "check_blindspot" sub-block (LLM second-opinion for
    # local-unknown tiers). OPTIONAL: absent = check_blindspot off. When present
    # it is validated even when the parent feature is disabled, so bad
    # values surface at load time. CHECK_BLINDSPOT NEVER CHANGES THE DECISION -
    # it only enriches the reason text the human sees at approval time.
    if (Get-Member -InputObject $llm -Name 'check_blindspot' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
        $cb = $llm.check_blindspot
        if ($cb -isnot [PSCustomObject] -and $cb -isnot [hashtable]) {
            throw "Configuration validation failed: '$Prefix.check_blindspot' must be an object"
        }
        if ((Get-Member -InputObject $cb -Name 'enabled' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
            $cb.enabled -isnot [bool]) {
            throw "Configuration validation failed: '$Prefix.check_blindspot.enabled' must be a boolean"
        }
        if ((Get-Member -InputObject $cb -Name 'tiers' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
            $cb.tiers -isnot [array]) {
            throw "Configuration validation failed: '$Prefix.check_blindspot.tiers' must be an array of tier strings"
        }
    }
    # base_uri and model are required only when the feature is enabled
    if ($llm.enabled -eq $true) {
        if (-not (Get-Member -InputObject $llm -Name 'base_uri' -MemberType NoteProperty) -or [string]::IsNullOrWhiteSpace($llm.base_uri)) {
            throw "Configuration validation failed: '$Prefix.base_uri' is required when enabled is true"
        }
        if (-not (Get-Member -InputObject $llm -Name 'model' -MemberType NoteProperty) -or [string]::IsNullOrWhiteSpace($llm.model)) {
            throw "Configuration validation failed: '$Prefix.model' is required when enabled is true"
        }
    }
}

function Get-DefaultShellRules {
    return @(
        @{ os = 'windows'; ide = 'Copilot'; tool = '*'; shell = 'powershell' },
        @{ os = 'windows'; ide = 'Local'; tool = '*'; shell = 'powershell' },
        @{ os = 'windows'; ide = 'ClaudeCode'; tool = 'PowerShell'; shell = 'powershell' },
        @{ os = 'windows'; ide = 'ClaudeCode'; tool = 'Bash'; shell = 'bash' },
        @{ os = 'windows'; ide = 'DSH'; tool = 'pwsh'; shell = 'powershell' },
        @{ os = 'windows'; ide = 'DSH'; tool = 'bash'; shell = 'bash' },
        @{ os = 'windows'; ide = 'Codex'; tool = '*'; shell = 'powershell' },
        @{ os = 'linux'; ide = '*'; tool = '*'; shell = 'bash' },
        @{ os = 'macos'; ide = '*'; tool = '*'; shell = 'bash' }
    )
}

function Test-ShellResolutionBlock {
    param($Block)
    if ($Block -isnot [PSCustomObject] -and $Block -isnot [hashtable]) {
        throw 'Configuration validation failed: shell_resolution must be an object'
    }
    foreach ($name in $Block.PSObject.Properties.Name) {
        if ($name -notin @('powershell_native_args', 'rules', 'default')) {
            throw "Configuration validation failed: shell_resolution has unknown key '$name'"
        }
    }
    if ($Block.PSObject.Properties['powershell_native_args'] -and $Block.powershell_native_args -notin @('standard', 'legacy', 'both')) {
        throw "Configuration validation failed: shell_resolution.powershell_native_args must be 'standard', 'legacy', or 'both'"
    }
    if ($Block.PSObject.Properties['rules']) {
        if ($Block.rules -isnot [array]) { throw 'Configuration validation failed: shell_resolution.rules must be an array' }
        foreach ($rule in $Block.rules) {
            foreach ($name in @('os', 'ide', 'tool', 'shell')) {
                if (-not $rule.PSObject.Properties[$name]) { throw "Configuration validation failed: shell_resolution rule is missing '$name'" }
            }
            if ("$($rule.os)" -notin @('windows', 'linux', 'macos', '*')) { throw "Configuration validation failed: invalid shell_resolution rule os '$($rule.os)'" }
            if ("$($rule.shell)" -notin @('powershell', 'bash')) { throw "Configuration validation failed: invalid shell_resolution rule shell '$($rule.shell)'" }
        }
    }
    if ($Block.PSObject.Properties['default']) {
        $default = $Block.default
        if ($default -isnot [PSCustomObject] -and $default -isnot [hashtable]) { throw 'Configuration validation failed: shell_resolution.default must be an object' }
        foreach ($name in $default.PSObject.Properties.Name) {
            if ($name -notin @('windows', 'linux', 'macos')) { throw "Configuration validation failed: invalid shell_resolution default OS '$name'" }
            if ("$($default.$name)" -notin @('powershell', 'bash')) { throw "Configuration validation failed: invalid shell_resolution default shell '$($default.$name)'" }
        }
    }
}

function Get-BashAstDefaults {
    return [PSCustomObject]@{
        classifier = 'ast'
        log_both = $true
        executable = ''
        tree_sitter_bash_path = ''
        expected_versions = [PSCustomObject]@{ tree_sitter = '0.25.2'; tree_sitter_bash = '0.25.1' }
        startup_timeout_ms = 2000
        request_timeout_ms = 500
        max_wall_ms = 2200
        max_text_bytes = 65536
        max_requests_per_call = 64
        max_depth = 4
        arithmetic_values = 'strict'
        on_unavailable = 'ask'
        dynamic_args_safe = @('cat','head','tail','wc','ls','stat','file','du','df','echo','grep','egrep','fgrep','zgrep','basename','dirname','readlink','realpath','test','[')
    }
}

function Test-BashAstBlock {
    param($Block)
    if ($Block -isnot [PSCustomObject] -and $Block -isnot [hashtable]) {
        throw 'Configuration validation failed: bash_ast must be an object'
    }
    $allowed = @('classifier','log_both','executable','tree_sitter_bash_path','expected_versions','startup_timeout_ms','request_timeout_ms','max_wall_ms','max_text_bytes','max_requests_per_call','max_depth','arithmetic_values','on_unavailable','dynamic_args_safe')
    foreach ($name in $Block.PSObject.Properties.Name) {
        if ($name -notin $allowed) { throw "Configuration validation failed: bash_ast has unknown key '$name'" }
    }
    if ($Block.PSObject.Properties['classifier'] -and $Block.classifier -notin @('ast','legacy')) {
        throw "Configuration validation failed: bash_ast.classifier must be 'ast' or 'legacy'"
    }
    if ($Block.PSObject.Properties['log_both'] -and $Block.log_both -isnot [bool]) {
        throw 'Configuration validation failed: bash_ast.log_both must be a boolean'
    }
    foreach ($name in @('executable','tree_sitter_bash_path')) {
        if ($Block.PSObject.Properties[$name]) {
            $value = "$($Block.$name)"
            if ($value -and (-not [System.IO.Path]::IsPathRooted($value) -or $value.StartsWith('\\'))) {
                throw "Configuration validation failed: bash_ast.$name must be a rooted, non-UNC path"
            }
        }
    }
    if ($Block.PSObject.Properties['expected_versions']) {
        $versions = $Block.expected_versions
        if ($versions -isnot [PSCustomObject] -and $versions -isnot [hashtable]) { throw 'Configuration validation failed: bash_ast.expected_versions must be an object' }
        foreach ($name in @('tree_sitter','tree_sitter_bash')) {
            if ($versions.PSObject.Properties[$name] -and "$($versions.$name)" -notmatch '^\d+\.\d+\.\d+$') { throw "Configuration validation failed: bash_ast.expected_versions.$name must be a version string" }
        }
    }
    foreach ($name in @('startup_timeout_ms','request_timeout_ms','max_wall_ms','max_text_bytes','max_requests_per_call','max_depth')) {
        if ($Block.PSObject.Properties[$name]) {
            $value = $Block.$name
            $minimum = if ($name -eq 'max_wall_ms') { 500 } else { 1 }
            if (($value -is [bool]) -or ($value -isnot [int] -and $value -isnot [long]) -or [int]$value -lt $minimum) {
                throw "Configuration validation failed: bash_ast.$name must be an integer >= $minimum"
            }
        }
    }
    if ($Block.PSObject.Properties['arithmetic_values'] -and $Block.arithmetic_values -notin @('strict','lenient')) {
        throw "Configuration validation failed: bash_ast.arithmetic_values must be 'strict' or 'lenient'"
    }
    if ($Block.PSObject.Properties['on_unavailable'] -and $Block.on_unavailable -notin @('ask','legacy')) {
        throw "Configuration validation failed: bash_ast.on_unavailable must be 'ask' or 'legacy'"
    }
    if ($Block.PSObject.Properties['dynamic_args_safe']) {
        if ($Block.dynamic_args_safe -isnot [array]) { throw 'Configuration validation failed: bash_ast.dynamic_args_safe must be an array' }
        foreach ($entry in $Block.dynamic_args_safe) {
            if ($entry -isnot [string] -or $entry -notmatch '^[A-Za-z_][A-Za-z0-9_]*$|^\[$') { throw "Configuration validation failed: invalid bash_ast.dynamic_args_safe entry '$entry'" }
        }
    }
}

function Test-ConfigSchema {
    <#
    .SYNOPSIS
        Validates the structure and contents of a parsed configuration object.

    .DESCRIPTION
        Checks that all required keys are present, validates regex patterns compile,
        handles legacy typo keys by normalizing them, and ensures the commands
        section contains at least one domain with read_only or modifying entries.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [PSCustomObject]$Config
    )

    if (Get-Member -InputObject $Config -Name 'bash_ast' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
        Test-BashAstBlock -Block $Config.bash_ast
    }
    if (Get-Member -InputObject $Config -Name 'shell_resolution' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
        Test-ShellResolutionBlock -Block $Config.shell_resolution
    }

    # Validate "version" exists and is a string
    if (-not (Get-Member -InputObject $Config -Name 'version' -MemberType NoteProperty)) {
        throw "Configuration validation failed: 'version' key is required"
    }
    if ($Config.version -isnot [string]) {
        throw "Configuration validation failed: 'version' must be a string"
    }

    # Validate "commands" exists and has at least one domain key
    if (-not (Get-Member -InputObject $Config -Name 'commands' -MemberType NoteProperty)) {
        throw "Configuration validation failed: 'commands' key is required"
    }
    if ($Config.commands -isnot [PSCustomObject] -and $Config.commands -isnot [hashtable]) {
        throw "Configuration validation failed: 'commands' must be an object with domain keys"
    }
    $commandKeys = $Config.commands.PSObject.Properties.Name
    if ($commandKeys.Count -eq 0) {
        throw "Configuration validation failed: 'commands' must have at least one domain key"
    }

    # Validate "trusted_pattern" exists and is an array
    if (-not (Get-Member -InputObject $Config -Name 'trusted_pattern' -MemberType NoteProperty)) {
        throw "Configuration validation failed: 'trusted_pattern' key is required"
    }
    if ($Config.trusted_pattern -isnot [array]) {
        throw "Configuration validation failed: 'trusted_pattern' must be an array"
    }

    # Validate "untrusted_pattern" exists and is an array
    if (-not (Get-Member -InputObject $Config -Name 'untrusted_pattern' -MemberType NoteProperty)) {
        throw "Configuration validation failed: 'untrusted_pattern' key is required"
    }
    if ($Config.untrusted_pattern -isnot [array]) {
        throw "Configuration validation failed: 'untrusted_pattern' must be an array"
    }

    # Validate optional "trusted_programs" (decomposed-level program allowlist).
    # Unlike trusted_pattern/untrusted_pattern this key is OPTIONAL; if absent it
    # is treated as an empty list. If present it must be an array of strings
    # (full path, partial path, or bare program name).
    $hasTrustedPrograms = Get-Member -InputObject $Config -Name 'trusted_programs' -MemberType NoteProperty -ErrorAction SilentlyContinue
    if ($hasTrustedPrograms -and $Config.trusted_programs -isnot [array]) {
        throw "Configuration validation failed: 'trusted_programs' must be an array"
    }

    # Validate optional "trusted_programs_regex" (R1, 2026-09-18): regex entries
    # matched AFTER the literal trusted_programs list, against the normalized
    # program token (lowercased, '/' -> '\'), unanchored -match. OPTIONAL: absent
    # = byte-identical behavior to before this key existed. If present it must be
    # an array of non-empty strings; each entry is compile-checked here so a bad
    # regex surfaces at load time, not at first tool call.
    $hasTrustedProgramsRegex = Get-Member -InputObject $Config -Name 'trusted_programs_regex' -MemberType NoteProperty -ErrorAction SilentlyContinue
    if ($hasTrustedProgramsRegex) {
        if ($Config.trusted_programs_regex -isnot [array]) {
            throw "Configuration validation failed: 'trusted_programs_regex' must be an array"
        }
        foreach ($p in $Config.trusted_programs_regex) {
            if ($null -eq $p -or "$($p)".Trim() -eq '') {
                throw "Configuration validation failed: 'trusted_programs_regex' entries must be non-empty strings"
            }
            try {
                [void][regex]::new("$($p)")
            }
            catch {
                throw "Invalid regex in trusted_programs_regex: $($p)"
            }
        }
    }

    # Validate optional "llm_second_opinion" block (second-opinion LLM cross-check).
    # OPTIONAL: absent = feature off. When present it is validated even with
    # enabled=false so bad values surface at load time, not at first use.
    $hasLlm = Get-Member -InputObject $Config -Name 'llm_second_opinion' -MemberType NoteProperty -ErrorAction SilentlyContinue
    if ($hasLlm) {
        # 2026-09-30 pair design 3.2: checks moved VERBATIM into the shared
        # Test-LlmBlockSchema helper (message prefix parameterized so LLM1's
        # messages stay byte-identical - existing tests match on the prefix).
        Test-LlmBlockSchema -Block $Config.llm_second_opinion -Prefix 'llm_second_opinion'
    }

    # Validate optional "llm_third_opinion" block (2026-09-30 pair design):
    # the parallel second-LLM A/B comparison partner. Same schema as LLM1
    # (identical validation, 'llm_third_opinion.' message prefix). NO
    # cross-block rule: this block present/enabled while llm_second_opinion is
    # absent/disabled is VALID - that combination is the logged-skip case (D3).
    $hasLlm2 = Get-Member -InputObject $Config -Name 'llm_third_opinion' -MemberType NoteProperty -ErrorAction SilentlyContinue
    if ($hasLlm2) {
        Test-LlmBlockSchema -Block $Config.llm_third_opinion -Prefix 'llm_third_opinion'
    }

    # Normalize intercept_tool_name (handle typo "intecept_tool_name")
    $hasIntercept = Get-Member -InputObject $Config -Name 'intercept_tool_name' -MemberType NoteProperty
    $hasInterceptTypo = Get-Member -InputObject $Config -Name 'intecept_tool_name' -MemberType NoteProperty
    if ($hasIntercept) {
        if ($Config.intercept_tool_name -isnot [array]) {
            throw "Configuration validation failed: 'intercept_tool_name' must be an array"
        }
    }
    elseif ($hasInterceptTypo) {
        if ($Config.intecept_tool_name -isnot [array]) {
            throw "Configuration validation failed: 'intecept_tool_name' must be an array"
        }
        # Normalize: copy typo value to correct key
        $Config | Add-Member -MemberType NoteProperty -Name 'intercept_tool_name' -Value $Config.intecept_tool_name -Force
    }
    else {
        throw "Configuration validation failed: 'intercept_tool_name' key is required"
    }

    # Validate optional "ask_notification" block (toast popup + sound on ask decisions).
    # OPTIONAL: absent = feature on with defaults. When present it is validated
    # even with enabled=false so bad values surface at load time.
    $hasAskNotify = Get-Member -InputObject $Config -Name 'ask_notification' -MemberType NoteProperty -ErrorAction SilentlyContinue
    if ($hasAskNotify) {
        $an = $Config.ask_notification
        if ($an -isnot [PSCustomObject] -and $an -isnot [hashtable]) {
            throw "Configuration validation failed: 'ask_notification' must be an object"
        }
        if ((Get-Member -InputObject $an -Name 'enabled' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
            $an.enabled -isnot [bool]) {
            throw "Configuration validation failed: 'ask_notification.enabled' must be a boolean"
        }
        if ((Get-Member -InputObject $an -Name 'popup' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
            $an.popup -isnot [bool]) {
            throw "Configuration validation failed: 'ask_notification.popup' must be a boolean"
        }
        if ((Get-Member -InputObject $an -Name 'sound' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
            $an.sound -isnot [bool]) {
            throw "Configuration validation failed: 'ask_notification.sound' must be a boolean"
        }
        if ((Get-Member -InputObject $an -Name 'sound_file' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
            $null -ne $an.sound_file -and $an.sound_file -isnot [string]) {
            throw "Configuration validation failed: 'ask_notification.sound_file' must be a string"
        }
    }

    # Validate optional "workspace_roots" block (VS Code multi-root workspace
    # folders treated like the CWD). OPTIONAL: absent = feature off. When present
    # it is validated even with enabled=false so bad values surface at load time.
    $hasWorkRoots = Get-Member -InputObject $Config -Name 'workspace_roots' -MemberType NoteProperty -ErrorAction SilentlyContinue
    if ($hasWorkRoots) {
        $wr = $Config.workspace_roots
        if ($wr -isnot [PSCustomObject] -and $wr -isnot [hashtable]) {
            throw "Configuration validation failed: 'workspace_roots' must be an object"
        }
        if ((Get-Member -InputObject $wr -Name 'enabled' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
            $wr.enabled -isnot [bool]) {
            throw "Configuration validation failed: 'workspace_roots.enabled' must be a boolean"
        }
        if (Get-Member -InputObject $wr -Name 'discover' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
            if ($wr.discover -isnot [array]) {
                throw "Configuration validation failed: 'workspace_roots.discover' must be an array"
            }
            foreach ($src in $wr.discover) {
                if ($src -isnot [string] -or $src -notmatch '^(?i)vscode$') {
                    throw "Configuration validation failed: 'workspace_roots.discover' contains an unsupported source '$src' (supported: vscode)"
                }
            }
        }
        if (Get-Member -InputObject $wr -Name 'paths' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
            if ($wr.paths -isnot [array]) {
                throw "Configuration validation failed: 'workspace_roots.paths' must be an array"
            }
            foreach ($p in $wr.paths) {
                if ($p -isnot [string] -or [string]::IsNullOrWhiteSpace($p)) {
                    throw "Configuration validation failed: 'workspace_roots.paths' entries must be non-empty strings"
                }
            }
        }
    }

    # Validate optional "answer_deadline_ms" block (F3, quad-contract migration
    # 2026-11-14): hook-enforced per-harness answer deadlines, kept BELOW the
    # harness's own kill timer so a verdict is never discarded. OPTIONAL:
    # absent = no hook-side deadline (harness timer governs). When present it
    # is validated even if every value is generous. Fail-closed rules:
    #   - the block must be an object of harness -> integer ms
    #   - keys must be known harness names (a typo would silently disable the
    #     deadline, which is fail-open -> rejected)
    #   - values must be integers >= 1 (a string/bool/float is a config error)
    #   - Copilot/Local entries must be < 30000 (both bare registrations die at
    #     the 30 s default kill timer; a >= 30000 deadline can never answer in
    #     time -> rejected)
    # Compiled to $Config._answerDeadlines (PSCustomObject harness -> int ms).
    if (Get-Member -InputObject $Config -Name 'answer_deadline_ms' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
        $ad = $Config.answer_deadline_ms
        if ($ad -isnot [PSCustomObject] -and $ad -isnot [hashtable]) {
            throw "Configuration validation failed: 'answer_deadline_ms' must be an object of harness -> integer ms"
        }
        $knownHarnesses = @('Copilot', 'Local', 'ClaudeCode', 'Codex', 'DSH')
        $deadlinePairs = @{}
        foreach ($prop in $ad.PSObject.Properties) {
            if ($prop.Name -notin $knownHarnesses) {
                throw "Configuration validation failed: 'answer_deadline_ms' has unknown harness key '$($prop.Name)' (supported: $($knownHarnesses -join ', '))"
            }
            $v = $prop.Value
            if ($v -is [bool] -or ($v -isnot [int] -and $v -isnot [long])) {
                throw "Configuration validation failed: 'answer_deadline_ms.$($prop.Name)' must be an integer number of milliseconds, got '$v'"
            }
            if ($v -lt 1) {
                throw "Configuration validation failed: 'answer_deadline_ms.$($prop.Name)' must be >= 1 ms, got $v"
            }
            if (($prop.Name -eq 'Copilot' -or $prop.Name -eq 'Local') -and $v -ge 30000) {
                throw "Configuration validation failed: 'answer_deadline_ms.$($prop.Name)' must be < 30000 ms (the bare-registration kill timer) so the verdict is never discarded, got $v"
            }
            $deadlinePairs[$prop.Name] = [long]$v
        }
        $adCompiled = [PSCustomObject]@{}
        foreach ($k in $deadlinePairs.Keys) {
            $adCompiled | Add-Member -MemberType NoteProperty -Name $k -Value $deadlinePairs[$k]
        }
        $Config | Add-Member -MemberType NoteProperty -Name '_answerDeadlines' -Value $adCompiled -Force
    }

    # Normalize ignore_tool_name (handle typo "ingore_tool_name")
    $hasIgnore = Get-Member -InputObject $Config -Name 'ignore_tool_name' -MemberType NoteProperty
    $hasIgnoreTypo = Get-Member -InputObject $Config -Name 'ingore_tool_name' -MemberType NoteProperty
    if ($hasIgnore) {
        if ($Config.ignore_tool_name -isnot [array]) {
            throw "Configuration validation failed: 'ignore_tool_name' must be an array"
        }
    }
    elseif ($hasIgnoreTypo) {
        if ($Config.ingore_tool_name -isnot [array]) {
            throw "Configuration validation failed: 'ingore_tool_name' must be an array"
        }
        # Normalize: copy typo value to correct key
        $Config | Add-Member -MemberType NoteProperty -Name 'ignore_tool_name' -Value $Config.ingore_tool_name -Force
    }
    else {
        throw "Configuration validation failed: 'ignore_tool_name' key is required"
    }

    # Validate optional "strictness_gated_tool_name" (strictness-gated tool gate).
    # OPTIONAL: absent = feature off. When present it must be an array of tool
    # names that must NOT overlap intercept_tool_name or ignore_tool_name
    # (overlap = ambiguous gate behavior, rejected at load time). Semantics:
    # global_modifying_strictness normal|loose => gated tools skip like
    # ignore_tool_name; strict => classified like intercept_tool_name.
    $hasGatedTools = Get-Member -InputObject $Config -Name 'strictness_gated_tool_name' -MemberType NoteProperty -ErrorAction SilentlyContinue
    if ($hasGatedTools) {
        if ($Config.strictness_gated_tool_name -isnot [array]) {
            throw "Configuration validation failed: 'strictness_gated_tool_name' must be an array"
        }
        foreach ($gatedName in $Config.strictness_gated_tool_name) {
            if ($gatedName -in $Config.intercept_tool_name) {
                throw "Configuration validation failed: '$gatedName' appears in both 'intercept_tool_name' and 'strictness_gated_tool_name' - keep the lists disjoint"
            }
            if ($gatedName -in $Config.ignore_tool_name) {
                throw "Configuration validation failed: '$gatedName' appears in both 'ignore_tool_name' and 'strictness_gated_tool_name' - keep the lists disjoint"
            }
        }
    }

    # Validate optional "tool_name_modifying_strictness" (governs gated tools).
    # OPTIONAL: absent = 'normal'. strict|normal|loose. Effective gate mode =
    # strict if EITHER global_modifying_strictness OR this is strict; else this
    # value. Global loose NEVER loosens the tool gate. system_paths is absolute
    # (asks in every mode, even loose).
    if (-not (Get-Member -InputObject $Config -Name 'tool_name_modifying_strictness' -MemberType NoteProperty)) {
        $Config | Add-Member -MemberType NoteProperty -Name 'tool_name_modifying_strictness' -Value 'normal' -Force
    }
    else {
        if ($Config.tool_name_modifying_strictness -notin @('normal', 'strict', 'loose')) {
            throw "Configuration validation failed: 'tool_name_modifying_strictness' must be 'normal', 'strict', or 'loose', got '$($Config.tool_name_modifying_strictness)'"
        }
    }

    # Validate "tool_name_mapping" exists and is non-empty
    if (-not (Get-Member -InputObject $Config -Name 'tool_name_mapping' -MemberType NoteProperty)) {
        throw "Configuration validation failed: 'tool_name_mapping' key is required"
    }
    if ($Config.tool_name_mapping -isnot [PSCustomObject] -and $Config.tool_name_mapping -isnot [hashtable]) {
        throw "Configuration validation failed: 'tool_name_mapping' must be an object"
    }
    $mappingKeys = $Config.tool_name_mapping.PSObject.Properties.Name
    if ($mappingKeys.Count -eq 0) {
        throw "Configuration validation failed: 'tool_name_mapping' must be non-empty"
    }

    # Default path_tool_mapping if missing. Maps tool_name -> dot-path of the
    # payload field holding a FILE PATH (not a command). Tools listed here are
    # decided by Resolve-PathPolicy (system_paths/editable_paths/CWD/strictness)
    # instead of the command classifier.
    if (-not (Get-Member -InputObject $Config -Name 'path_tool_mapping' -MemberType NoteProperty)) {
        $Config | Add-Member -MemberType NoteProperty -Name 'path_tool_mapping' -Value ([PSCustomObject]@{}) -Force
    }
    if ($Config.path_tool_mapping -isnot [PSCustomObject]) {
        throw "Configuration validation failed: 'path_tool_mapping' must be an object"
    }

    # Default log_file_path to empty string if missing
    if (-not (Get-Member -InputObject $Config -Name 'log_file_path' -MemberType NoteProperty)) {
        $Config | Add-Member -MemberType NoteProperty -Name 'log_file_path' -Value '' -Force
    }

    # Reject the legacy global key (renamed to global_modifying_strictness 2026-07-28):
    # fail-closed rather than silently default a stale 'strict' config to 'normal' (fail-open).
    # NOTE: the per-domain commands.<domain>.modifying_strictness key is UNCHANGED.
    if (Get-Member -InputObject $Config -Name 'modifying_strictness' -MemberType NoteProperty) {
        throw "Configuration validation failed: the global 'modifying_strictness' key was renamed to 'global_modifying_strictness' - please rename it (per-domain commands.<domain>.modifying_strictness keeps its name)"
    }
    # Default global_modifying_strictness to "normal" if missing, validate value
    if (-not (Get-Member -InputObject $Config -Name 'global_modifying_strictness' -MemberType NoteProperty)) {
        $Config | Add-Member -MemberType NoteProperty -Name 'global_modifying_strictness' -Value 'normal' -Force
    }
    else {
        if ($Config.global_modifying_strictness -notin @('normal', 'strict', 'loose', 'normal_override_llm')) {
            throw "Configuration validation failed: 'global_modifying_strictness' must be 'normal', 'strict', 'loose', or 'normal_override_llm', got '$($Config.global_modifying_strictness)'"
        }
    }

    # Default editable_paths if missing, compile into _editablePathRegex (string;
    # used with PowerShell's case-insensitive -match, like _systemPathRegex).
    # Structure mirrors system_paths {linux, windows}, BUT both sides are treated
    # as raw regex (unlike system_paths, linux is NOT escaped to a literal) so
    # users can use regex on linux paths too. _editablePathsEnabled is true only
    # when at least one pattern is declared (opt-in).
    if (-not (Get-Member -InputObject $Config -Name 'editable_paths' -MemberType NoteProperty)) {
        $Config | Add-Member -MemberType NoteProperty -Name 'editable_paths' -Value ([PSCustomObject]@{linux=@();windows=@()}) -Force
    }
    $editablePatterns = @()
    if ($Config.editable_paths.linux) {
        foreach ($p in $Config.editable_paths.linux) { $editablePatterns += $p.ToString() }
    }
    if ($Config.editable_paths.windows) {
        foreach ($p in $Config.editable_paths.windows) { $editablePatterns += $p.ToString() }
    }
    $editableRegex = if ($editablePatterns.Count -gt 0) { '^(' + ($editablePatterns -join '|') + ')' } else { '^\b$' }
    $Config | Add-Member -MemberType NoteProperty -Name '_editablePathRegex' -Value $editableRegex -Force
    $Config | Add-Member -MemberType NoteProperty -Name '_editablePathsEnabled' -Value ([bool]($editablePatterns.Count -gt 0)) -Force
    try { $null = [regex]::new($editableRegex) } catch { throw "Invalid editable_paths regex: $editableRegex" }

    # Capture the current working directory. CWD (and everything under it) is
    # always editable, in every strictness mode. Stored with unified separators
    # and a trailing separator; _cwdNorm is the lowercased form for prefix
    # comparison.
    $script:_cwdSep = [System.IO.Path]::DirectorySeparatorChar
    $script:_cwdUnified = ((Get-Location).Path -replace '[/\\]', $script:_cwdSep)
    if (-not $script:_cwdUnified.EndsWith($script:_cwdSep)) { $script:_cwdUnified += $script:_cwdSep }
    $Config | Add-Member -MemberType NoteProperty -Name '_cwd' -Value $script:_cwdUnified -Force
    $Config | Add-Member -MemberType NoteProperty -Name '_cwdNorm' -Value $script:_cwdUnified.ToLowerInvariant() -Force

    # Extra workspace folders (VS Code multi-root) that must be treated exactly
    # like the CWD. Always present and empty here: the hook fills them in at
    # runtime via Add-WorkspaceRoots, so config loading never invents roots.
    $Config | Add-Member -MemberType NoteProperty -Name '_workspaceRoots' -Value @() -Force
    $Config | Add-Member -MemberType NoteProperty -Name '_workspaceRootsNorm' -Value @() -Force

    # Default system_paths if missing, compile into _systemPathRegex
    if (-not (Get-Member -InputObject $Config -Name 'system_paths' -MemberType NoteProperty)) {
        $Config | Add-Member -MemberType NoteProperty -Name 'system_paths' -Value ([PSCustomObject]@{linux=@();windows=@()}) -Force
    }
    $sysPaths = $Config.system_paths
    $linuxPatterns = @()
    if ($sysPaths.linux) {
        foreach ($p in $sysPaths.linux) { $linuxPatterns += [regex]::Escape($p.ToString()) }
    }
    $winPatterns = @()
    if ($sysPaths.windows) {
        foreach ($p in $sysPaths.windows) { $winPatterns += $p.ToString() }
    }
    $allPatterns = $linuxPatterns + $winPatterns
    $sysRegex = if ($allPatterns.Count -gt 0) { '^(' + ($allPatterns -join '|') + ')' } else { '^\b$' }
    $Config | Add-Member -MemberType NoteProperty -Name '_systemPathRegex' -Value $sysRegex -Force
    try { $null = [regex]::new($sysRegex) } catch { throw "Invalid system_paths regex: $sysRegex" }

    # safe_expressions: .NET method allowlist for the safe-expression certifier.
    # Optional; defaults to a built-in conservative list when absent.
    $defaultDotNetMethods = @(
        'readalltext','readalllines','readlines','openread',
        'substring','split','replace','tostring','toupper','tolower',
        'trim','trimstart','trimend','contains','startswith','endswith',
        'indexof','lastindexof','padleft','padright',
        'max','min','abs','round','floor','ceiling','sqrt','pow',
        'compare','equals','gethashcode','gettype'
    )
    $methodNames = $defaultDotNetMethods
    $hasSafeExprs = Get-Member -InputObject $Config -Name 'safe_expressions' -MemberType NoteProperty -ErrorAction SilentlyContinue
    if ($hasSafeExprs -and $Config.safe_expressions -and
        (Get-Member -InputObject $Config.safe_expressions -Name 'dotnet_method_allowlist' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
        $Config.safe_expressions.dotnet_method_allowlist) {
        $methodNames = @($Config.safe_expressions.dotnet_method_allowlist | ForEach-Object { "$_".ToLowerInvariant() })
    }
    $methodSet = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($m in $methodNames) { [void]$methodSet.Add($m) }
    $Config | Add-Member -MemberType NoteProperty -Name '_dotnetMethodAllowlist' -Value $methodSet -Force

    # safe_expressions: type-qualified STATIC .NET method allowlist
    # ('TypeName::Method') for [Type]::Method(...) calls in expression position.
    # Optional; defaults to an EMPTY set (fail-closed) when absent — unlike
    # dotnet_method_allowlist above, there is no built-in default list.
    $staticSet = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $hasStaticExprs = Get-Member -InputObject $Config -Name 'safe_expressions' -MemberType NoteProperty -ErrorAction SilentlyContinue
    if ($hasStaticExprs -and $Config.safe_expressions -and
        (Get-Member -InputObject $Config.safe_expressions -Name 'dotnet_static_method_allowlist' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
        $Config.safe_expressions.dotnet_static_method_allowlist) {
        if ($Config.safe_expressions.dotnet_static_method_allowlist -isnot [array]) {
            throw "Configuration validation failed: 'safe_expressions.dotnet_static_method_allowlist' must be an array"
        }
        foreach ($m in $Config.safe_expressions.dotnet_static_method_allowlist) {
            [void]$staticSet.Add(("$m").ToLowerInvariant())
        }
    }
    $Config | Add-Member -MemberType NoteProperty -Name '_dotnetStaticMethodAllowlist' -Value $staticSet -Force

    # safe_expressions: REGEX allowlists (R3, 2026-09-18). Sibling regex arrays
    # tried AFTER the exact HashSets above miss. OPTIONAL: absent = empty array =
    # byte-identical behavior to before R3. Compiled IgnoreCase; invalid pattern
    # throws at load time (fail-fast, like trusted_programs_regex).
    $methodRegexes = @()
    if ($hasSafeExprs -and $Config.safe_expressions -and
        (Get-Member -InputObject $Config.safe_expressions -Name 'dotnet_method_allowlist_regex' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
        $Config.safe_expressions.dotnet_method_allowlist_regex) {
        if ($Config.safe_expressions.dotnet_method_allowlist_regex -isnot [array]) {
            throw "Configuration validation failed: 'safe_expressions.dotnet_method_allowlist_regex' must be an array"
        }
        foreach ($p in $Config.safe_expressions.dotnet_method_allowlist_regex) {
            try {
                $methodRegexes += [regex]::new("$($p)", [System.Text.RegularExpressions.RegexOptions]::Compiled -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
            }
            catch {
                throw "Invalid regex in safe_expressions.dotnet_method_allowlist_regex: $($p)"
            }
        }
    }
    $Config | Add-Member -MemberType NoteProperty -Name '_dotnetMethodAllowlistRegex' -Value $methodRegexes -Force

    $staticRegexes = @()
    if ($hasSafeExprs -and $Config.safe_expressions -and
        (Get-Member -InputObject $Config.safe_expressions -Name 'dotnet_static_method_allowlist_regex' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
        $Config.safe_expressions.dotnet_static_method_allowlist_regex) {
        if ($Config.safe_expressions.dotnet_static_method_allowlist_regex -isnot [array]) {
            throw "Configuration validation failed: 'safe_expressions.dotnet_static_method_allowlist_regex' must be an array"
        }
        foreach ($p in $Config.safe_expressions.dotnet_static_method_allowlist_regex) {
            try {
                $staticRegexes += [regex]::new("$($p)", [System.Text.RegularExpressions.RegexOptions]::Compiled -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
            }
            catch {
                throw "Invalid regex in safe_expressions.dotnet_static_method_allowlist_regex: $($p)"
            }
        }
    }
    $Config | Add-Member -MemberType NoteProperty -Name '_dotnetStaticMethodAllowlistRegex' -Value $staticRegexes -Force

    # safe_expressions: STATIC denylist (2026-09-19). Checked FIRST in Test-SafeAst
    # and outranks every allow path (exact + regex). Exact entries may be
    # 'Type::Method' OR bare 'Method' (matches the method on ANY type — closes the
    # alias-spelling gap where a type cannot be reflection-resolved). Both keys are
    # OPTIONAL: absent = empty = byte-identical behavior to before this change.
    $staticDenySet = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    if ($hasSafeExprs -and $Config.safe_expressions -and
        (Get-Member -InputObject $Config.safe_expressions -Name 'dotnet_static_method_denylist' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
        $Config.safe_expressions.dotnet_static_method_denylist) {
        if ($Config.safe_expressions.dotnet_static_method_denylist -isnot [array]) {
            throw "Configuration validation failed: 'safe_expressions.dotnet_static_method_denylist' must be an array"
        }
        foreach ($d in $Config.safe_expressions.dotnet_static_method_denylist) {
            [void]$staticDenySet.Add(("$d").ToLowerInvariant())
        }
    }
    $Config | Add-Member -MemberType NoteProperty -Name '_dotnetStaticMethodDenylist' -Value $staticDenySet -Force

    # safe_expressions: STATIC denylist REGEX (2026-09-19). Compiled IgnoreCase;
    # invalid pattern throws at load time (fail-fast, parity with the allow regexes —
    # config load failure = total hook outage). TAIL-anchored patterns are expected
    # so they catch both reflected full names and non-canonical written spellings.
    $staticDenyRegexes = @()
    if ($hasSafeExprs -and $Config.safe_expressions -and
        (Get-Member -InputObject $Config.safe_expressions -Name 'dotnet_static_method_denylist_regex' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
        $Config.safe_expressions.dotnet_static_method_denylist_regex) {
        if ($Config.safe_expressions.dotnet_static_method_denylist_regex -isnot [array]) {
            throw "Configuration validation failed: 'safe_expressions.dotnet_static_method_denylist_regex' must be an array"
        }
        foreach ($p in $Config.safe_expressions.dotnet_static_method_denylist_regex) {
            try {
                $staticDenyRegexes += [regex]::new("$($p)", [System.Text.RegularExpressions.RegexOptions]::Compiled -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
            }
            catch {
                throw "Invalid regex in safe_expressions.dotnet_static_method_denylist_regex: $($p)"
            }
        }
    }
    $Config | Add-Member -MemberType NoteProperty -Name '_dotnetStaticMethodDenylistRegex' -Value $staticDenyRegexes -Force

    # safe_expressions: member_name_allowlist (Slice 1c). Instance members reachable
    # via ForEach-Object -MemberName. Built-in default when the key is absent; an
    # explicit list REPLACES the default.
    $builtinMemberNames = @('Name','FullName','BaseName','Extention','DirectoryName','Directory','Parent','Root','Exists')
    $memberNameList = $builtinMemberNames
    if ($hasSafeExprs -and $Config.safe_expressions -and
        (Get-Member -InputObject $Config.safe_expressions -Name 'member_name_allowlist' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
        $null -ne $Config.safe_expressions.member_name_allowlist) {
        $memberNameList = @($Config.safe_expressions.member_name_allowlist)
    }
    $memberNameSet = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($mn in $memberNameList) { [void]$memberNameSet.Add("$mn") }
    $Config | Add-Member -MemberType NoteProperty -Name '_memberNameAllowlist' -Value $memberNameSet -Force

    # safe_expressions: denied_env_vars_regex (Slice 1c). Built-in D5-class anchored
    # patterns UNIONED with user entries. Every user entry must be fully anchored
    # (^...$); an unanchored entry throws at load time (fail-fast).
    $builtinDeniedEnvPatterns = @(
        '^PATH$','^PATHEXT$','^PSMODULEPATH$','^PYTHONPATH$','^PYTHONSTARTUP$',
        '^PYTHONHOME$','^PYTHONUSERBASE$','^PYTHONWARNINGS$','^LD_PRELOAD$',
        '^LD_LIBRARY_PATH$','^NODE_OPTIONS$','^NODE_PATH$','^GIT_PAGER$',
        '^GIT_SSH$','^GIT_SSH_COMMAND$','^GIT_EXEC_PATH$','^GIT_CONFIG_COUNT$',
        '^GIT_CONFIG_(?:KEY|VALUE)_\d+$','^GIT_CONFIG_PARAMETERS$','^GIT_DIR$',
        '^GIT_WORK_TREE$','^GIT_INDEX_FILE$','^GIT_OBJECT_DIRECTORY$',
        '^GIT_ALTERNATE_OBJECT_DIRECTORIES$','^HOME$','^USERPROFILE$','^APPDATA$',
        '^LOCALAPPDATA$','^XDG_CONFIG_HOME$','^KUBECONFIG$','^AWS_CONFIG_FILE$',
        '^AWS_SHARED_CREDENTIALS_FILE$','^DOCKER_CONFIG$','^TF_CLI_CONFIG_FILE$',
        '^NPM_CONFIG_.*$','^CURL_HOME$','^WGETRC$',
        '^PAGER$','^BASH_ENV$','^ENV$','^PROMPT_COMMAND$','^PS4$','^CDPATH$'
    )
    $userDeniedEnvPatterns = @()
    if ($hasSafeExprs -and $Config.safe_expressions -and
        (Get-Member -InputObject $Config.safe_expressions -Name 'denied_env_vars_regex' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
        $Config.safe_expressions.denied_env_vars_regex) {
        if ($Config.safe_expressions.denied_env_vars_regex -isnot [array]) {
            throw "Configuration validation failed: 'safe_expressions.denied_env_vars_regex' must be an array"
        }
        foreach ($entry in @($Config.safe_expressions.denied_env_vars_regex)) {
            $entryText = "$entry"
            if ($entryText -notmatch '^\^.*\$$') {
                throw "Configuration validation failed: safe_expressions.denied_env_vars_regex entry '$entryText' must be anchored with ^ and $"
            }
            try { $null = [regex]::new($entryText) } catch {
                throw "Invalid regex in safe_expressions.denied_env_vars_regex: $entryText"
            }
            $userDeniedEnvPatterns += $entryText
        }
    }
    $allDeniedEnvPatterns = @($builtinDeniedEnvPatterns + $userDeniedEnvPatterns)
    $deniedEnvCombined = '^(?:' + (($allDeniedEnvPatterns | ForEach-Object { "(?:$_)" }) -join '|') + ')$'
    try {
        $deniedEnvRegex = [regex]::new($deniedEnvCombined, [System.Text.RegularExpressions.RegexOptions]::Compiled -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    } catch {
        throw "Invalid regex in safe_expressions.denied_env_vars_regex: $_"
    }
    $Config | Add-Member -MemberType NoteProperty -Name '_deniedEnvVarRegex' -Value $deniedEnvRegex -Force
    $script:DeniedEnvVarRegex = $deniedEnvRegex

    # safe_expressions.python (Slice 3): inline Python AST certification contract.
    # Optional section; validated fail-fast at load time and compiled into
    # _compiled.safePython. Defaults per spec v6 section 2.2 / line 151.
    $pyEnabled = $false
    $pyRequireIsolated = $false
    $pyExecutable = ''
    $pyTrustedInterpreters = @()
    $pyTimeoutMs = 1500
    $pyMaxCodeBytes = 32768
    $pyMaxChecks = 4
    $pyAllowedModules = @()
    $pyAllowedCallsExtra = @()
    $pyDeniedCalls = @()
    if ($hasSafeExprs -and $Config.safe_expressions -and
        (Get-Member -InputObject $Config.safe_expressions -Name 'python' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
        $null -ne $Config.safe_expressions.python) {
        $py = $Config.safe_expressions.python
        if ($null -ne $py.enabled) {
            if ($py.enabled -isnot [bool]) {
                throw "Configuration validation failed: 'safe_expressions.python.enabled' must be a boolean"
            }
            $pyEnabled = [bool]$py.enabled
        }
        if ($null -ne $py.require_isolated) {
            if ($py.require_isolated -isnot [bool]) {
                throw "Configuration validation failed: 'safe_expressions.python.require_isolated' must be a boolean"
            }
            $pyRequireIsolated = [bool]$py.require_isolated
        }
        if ($null -ne $py.executable -and "$($py.executable)" -ne '') {
            $exe = "$($py.executable)"
            if ($exe.StartsWith('\\') -or $exe.StartsWith('\\?\')) {
                throw "Configuration validation failed: safe_expressions.python.executable must not be a UNC or extended-length path: $exe"
            }
            if (-not [System.IO.Path]::IsPathRooted($exe)) {
                throw "Configuration validation failed: safe_expressions.python.executable must be a rooted path: $exe"
            }
            $pyExecutable = $exe
        }
        if ($null -ne $py.trusted_interpreters) {
            if ($py.trusted_interpreters -isnot [array]) {
                throw "Configuration validation failed: 'safe_expressions.python.trusted_interpreters' must be an array"
            }
            foreach ($ti in @($py.trusted_interpreters)) {
                $tiText = "$ti"
                if ($tiText -notmatch '^\^.*\$$') {
                    throw "Configuration validation failed: safe_expressions.python.trusted_interpreters entry '$tiText' must be anchored with ^ and `$"
                }
                try { $null = [regex]::new($tiText, [System.Text.RegularExpressions.RegexOptions]::Compiled -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase) } catch {
                    throw "Invalid regex in safe_expressions.python.trusted_interpreters: $tiText"
                }
                $pyTrustedInterpreters += $tiText
            }
        }
        if ($null -ne $py.timeout_ms) {
            $pyTimeoutMs = [int]$py.timeout_ms
            if ($pyTimeoutMs -lt 50) {
                throw "Configuration validation failed: safe_expressions.python.timeout_ms must be >= 50 (got $pyTimeoutMs)"
            }
        }
        if ($null -ne $py.max_code_bytes) {
            $pyMaxCodeBytes = [int]$py.max_code_bytes
            if ($pyMaxCodeBytes -lt 1) {
                throw "Configuration validation failed: safe_expressions.python.max_code_bytes must be >= 1 (got $pyMaxCodeBytes)"
            }
        }
        if ($null -ne $py.max_checks_per_command) {
            $pyMaxChecks = [int]$py.max_checks_per_command
            if ($pyMaxChecks -lt 1) {
                throw "Configuration validation failed: safe_expressions.python.max_checks_per_command must be >= 1 (got $pyMaxChecks)"
            }
        }
        if ($null -ne $py.allowed_modules) { $pyAllowedModules = @($py.allowed_modules | ForEach-Object { "$_" }) }
        if ($null -ne $py.allowed_calls_extra) {
            foreach ($ace in @($py.allowed_calls_extra)) {
                $aceText = "$ace"
                if ($aceText.Contains('*')) {
                    throw "Configuration validation failed: safe_expressions.python.allowed_calls_extra must not contain wildcards: $aceText"
                }
                $pyAllowedCallsExtra += $aceText
            }
        }
        if ($null -ne $py.denied_calls) { $pyDeniedCalls = @($py.denied_calls | ForEach-Object { "$_" }) }
    }
    $pyCompiledInterpreters = @()
    foreach ($ti in $pyTrustedInterpreters) {
        $pyCompiledInterpreters += [regex]::new($ti, [System.Text.RegularExpressions.RegexOptions]::Compiled -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    }
    $pyCheckerPath = Join-Path $PSScriptRoot 'py_ast_check.py'
    # B10: resolve the checker interpreter ONCE at load time. Never the CWD;
    # skip Microsoft Store stubs (0-byte WindowsApps aliases) and UNC paths.
    $pyInterpreterPath = ''
    if ($pyExecutable) {
        if (Test-Path -LiteralPath $pyExecutable) {
            $pyInterpreterPath = (Resolve-Path -LiteralPath $pyExecutable).Path
        }
    }
    else {
        $pyCwdFull = ''
        try { $pyCwdFull = [System.IO.Path]::GetFullPath((Get-Location -PSProvider FileSystem).ProviderPath) } catch { }
        foreach ($pyName in @('python', 'python3', 'py')) {
            $pyCands = @()
            try { $pyCands = @(Get-Command -Name $pyName -CommandType Application -ErrorAction SilentlyContinue) } catch { $pyCands = @() }
            foreach ($pyCand in $pyCands) {
                $pySrc = "$($pyCand.Source)"
                if (-not $pySrc) { continue }
                if ($pySrc.StartsWith('\\')) { continue }
                if ($pySrc -imatch '\\WindowsApps(\\|$)') { continue }
                try { if ((Get-Item -LiteralPath $pySrc -ErrorAction SilentlyContinue).Length -eq 0) { continue } } catch { continue }
                try {
                    $pySrcDir = [System.IO.Path]::GetDirectoryName($pySrc)
                    if ($pyCwdFull -and $pySrcDir -and
                        ($pySrcDir.Equals($pyCwdFull, [System.StringComparison]::OrdinalIgnoreCase))) { continue }
                } catch { }
                $pyInterpreterPath = $pySrc
                break
            }
            if ($pyInterpreterPath) { break }
        }
    }
    $safePython = [PSCustomObject]@{
        Enabled              = $pyEnabled
        RequireIsolated      = $pyRequireIsolated
        Executable           = $pyExecutable
        InterpreterPath      = $pyInterpreterPath
        TrustedInterpreters  = $pyTrustedInterpreters
        CompiledInterpreters = $pyCompiledInterpreters
        TimeoutMs            = $pyTimeoutMs
        MaxCodeBytes         = $pyMaxCodeBytes
        MaxChecksPerCommand  = $pyMaxChecks
        AllowedModules       = $pyAllowedModules
        AllowedCallsExtra    = $pyAllowedCallsExtra
        DeniedCalls          = $pyDeniedCalls
        CheckerExecutablePath = $pyCheckerPath
    }
    $Config | Add-Member -MemberType NoteProperty -Name '_safePython' -Value $safePython -Force

    # Validate regex patterns in trusted_pattern compile successfully
    foreach ($pattern in $Config.trusted_pattern) {
        try {
            $null = [regex]::new($pattern, [System.Text.RegularExpressions.RegexOptions]::Compiled)
        }
        catch {
            throw "Invalid regex pattern in config: $pattern"
        }
    }

    # Validate regex patterns in untrusted_pattern compile successfully
    foreach ($pattern in $Config.untrusted_pattern) {
        try {
            $null = [regex]::new($pattern, [System.Text.RegularExpressions.RegexOptions]::Compiled)
        }
        catch {
            throw "Invalid regex pattern in config: $pattern"
        }
    }

    # Validate commands section: each domain must have read_only or modifying array
    foreach ($domainKey in $commandKeys) {
        $domain = $Config.commands.$domainKey
        $hasReadOnly = Get-Member -InputObject $domain -Name 'read_only' -MemberType NoteProperty
        $hasModifying = Get-Member -InputObject $domain -Name 'modifying' -MemberType NoteProperty
        # v6 Slice 2 (spec 3.1.1): strictness_gated / parameter_commands also qualify a domain.
        $hasGatedDom = Get-Member -InputObject $domain -Name 'strictness_gated' -MemberType NoteProperty -ErrorAction SilentlyContinue
        $hasParamDom = Get-Member -InputObject $domain -Name 'parameter_commands' -MemberType NoteProperty -ErrorAction SilentlyContinue

        if (-not $hasReadOnly -and -not $hasModifying -and -not $hasGatedDom -and -not $hasParamDom) {
            throw "Configuration validation failed: domain '$domainKey' must have 'read_only' and/or 'modifying' entries"
        }

        # Validate read_only entry patterns compile
        if ($hasReadOnly) {
            foreach ($entry in $domain.read_only) {
                if (Get-Member -InputObject $entry -Name 'patterns' -MemberType NoteProperty) {
                    foreach ($pattern in $entry.patterns) {
                        try {
                            $null = [regex]::new($pattern, [System.Text.RegularExpressions.RegexOptions]::Compiled)
                        }
                        catch {
                            throw "Invalid regex pattern in config (domain '$domainKey', read_only entry '$($entry.name)'): $pattern"
                        }
                    }
                }
            }
        }

        # Validate modifying entry patterns compile
        if ($hasModifying) {
            foreach ($entry in $domain.modifying) {
                if (Get-Member -InputObject $entry -Name 'patterns' -MemberType NoteProperty) {
                    foreach ($pattern in $entry.patterns) {
                        try {
                            $null = [regex]::new($pattern, [System.Text.RegularExpressions.RegexOptions]::Compiled)
                        }
                        catch {
                            throw "Invalid regex pattern in config (domain '$domainKey', modifying entry '$($entry.name)'): $pattern"
                        }
                    }
                }
            }
        }

        # Validate optional per-domain modifying_strictness (consulted when the
        # global value is in the normal family — see Get-EffectiveStrictness).
        if (Get-Member -InputObject $domain -Name 'modifying_strictness' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
            if ($domain.modifying_strictness -notin @('strict', 'normal', 'loose', 'normal_override_llm')) {
                throw "Configuration validation failed: domain '$domainKey' modifying_strictness must be 'strict', 'normal', 'loose', or 'normal_override_llm', got '$($domain.modifying_strictness)'"
            }
        }

        # Validate strictness_gated entry patterns compile (optional middle tier)
        $hasGated = Get-Member -InputObject $domain -Name 'strictness_gated' -MemberType NoteProperty -ErrorAction SilentlyContinue
        if ($hasGated) {
            foreach ($entry in $domain.strictness_gated) {
                if (Get-Member -InputObject $entry -Name 'patterns' -MemberType NoteProperty) {
                    foreach ($pattern in $entry.patterns) {
                        try {
                            $null = [regex]::new($pattern, [System.Text.RegularExpressions.RegexOptions]::Compiled)
                        }
                        catch {
                            throw "Invalid regex pattern in config (domain '$domainKey', strictness_gated entry '$($entry.name)'): $pattern"
                        }
                    }
                }
            }
        }

        # Validate parameter_commands (optional, per-domain)
        $hasParamCmds = Get-Member -InputObject $domain -Name 'parameter_commands' -MemberType NoteProperty -ErrorAction SilentlyContinue
        if ($hasParamCmds) {
            foreach ($cmdName in $domain.parameter_commands.PSObject.Properties.Name) {
                $pEntry = $domain.parameter_commands.$cmdName
                if (-not (Get-Member -InputObject $pEntry -Name 'rules' -MemberType NoteProperty) -or -not $pEntry.rules) {
                    throw "Configuration validation failed: parameter_commands entry '$cmdName' (domain '$domainKey') must have a non-empty 'rules' array"
                }
                if (-not (Get-Member -InputObject $pEntry -Name 'default' -MemberType NoteProperty) -or $pEntry.default -notin @('read-only','modifying')) {
                    throw "Configuration validation failed: parameter_commands entry '$cmdName' (domain '$domainKey') must have 'default' of 'read-only' or 'modifying'"
                }
                # Entry-level modifying_strictness (optional): per-entry strictness
                # mode, consulted when the global value is in the normal family.
                if (Get-Member -InputObject $pEntry -Name 'modifying_strictness' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
                    if ($pEntry.modifying_strictness -notin @('strict','normal','loose','normal_override_llm')) {
                        throw "Configuration validation failed: parameter_commands entry '$cmdName' (domain '$domainKey') modifying_strictness must be 'strict', 'normal', 'loose', or 'normal_override_llm', got '$($pEntry.modifying_strictness)'"
                    }
                }
                # Entry-level global_value_flags (optional): dash-tokens that consume
                # the following token as their value during subcommand detection.
                if ((Get-Member -InputObject $pEntry -Name 'global_value_flags' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and $pEntry.global_value_flags) {
                    foreach ($g in $pEntry.global_value_flags) {
                        if (-not "$g".StartsWith('-')) {
                            throw "Configuration validation failed: parameter_commands entry '$cmdName' (domain '$domainKey') global_value_flags must be dash-tokens (start with '-'), got '$g'"
                        }
                    }
                }
                # Entry-level double_dash_ends_options (optional, default true, D-8 /
                # review v2 V2-B1): when false (find), '--' does NOT end option
                # scanning, because GNU find still runs predicates after '--'.
                if (Get-Member -InputObject $pEntry -Name 'double_dash_ends_options' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
                    if ($pEntry.double_dash_ends_options -isnot [bool]) {
                        throw "Configuration validation failed: parameter_commands entry '$cmdName' (domain '$domainKey') double_dash_ends_options must be a boolean"
                    }
                }
                foreach ($rule in $pEntry.rules) {
                    # Rule forms (2026-09-16 subcommand framework):
                    #   A: subcommand only            (prefix match on positionals)
                    #   B: subcommand + param         (prefix AND flag condition)
                    #   C: param only                 (legacy flag-only rule)
                    $hasSub = Get-Member -InputObject $rule -Name 'subcommand' -MemberType NoteProperty -ErrorAction SilentlyContinue
                    $hasParam = Get-Member -InputObject $rule -Name 'param' -MemberType NoteProperty -ErrorAction SilentlyContinue
                    if (-not $hasSub -and -not $hasParam) {
                        throw "Configuration validation failed: rule in '$cmdName' (domain '$domainKey') must have a 'subcommand' list and/or a 'param' list"
                    }
                    if ($hasSub) {
                        if (-not $rule.subcommand -or @($rule.subcommand).Count -eq 0) {
                            throw "Configuration validation failed: subcommand rule in '$cmdName' (domain '$domainKey') must have a non-empty 'subcommand' list"
                        }
                    }
                    if ($hasParam) {
                        # v6 Slice 2 (spec 3.1.1): match gains 'regex' and 'regex_outside'.
                        # D-8: match gains 'write_path' (every value of the option goes
                        # through the path ladder).
                        if (-not (Get-Member -InputObject $rule -Name 'match' -MemberType NoteProperty) -or $rule.match -notin @('present','values','regex','regex_outside','write_path')) {
                            throw "Configuration validation failed: rule in '$cmdName' (domain '$domainKey') must have 'match' of 'present', 'values', 'regex', 'regex_outside' or 'write_path'"
                        }
                        # write_path rules (D-8 item 6 / review v2 V2-B4): they must NOT
                        # carry 'values' or 'regex' (the value is a path, not a choice),
                        # and 'dash_is_stdout' is meaningful ONLY on a write_path rule.
                        if ($rule.match -eq 'write_path') {
                            if (Get-Member -InputObject $rule -Name 'values' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
                                throw "Configuration validation failed: write_path rule in '$cmdName' (domain '$domainKey') must not have 'values'"
                            }
                            if (Get-Member -InputObject $rule -Name 'regex' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
                                throw "Configuration validation failed: write_path rule in '$cmdName' (domain '$domainKey') must not have 'regex'"
                            }
                            if (Get-Member -InputObject $rule -Name 'dash_is_stdout' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
                                if ($rule.dash_is_stdout -isnot [bool]) {
                                    throw "Configuration validation failed: write_path rule in '$cmdName' (domain '$domainKey') dash_is_stdout must be a boolean"
                                }
                            }
                        }
                        elseif (Get-Member -InputObject $rule -Name 'dash_is_stdout' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
                            throw "Configuration validation failed: rule in '$cmdName' (domain '$domainKey') dash_is_stdout is only allowed on a write_path rule"
                        }
                        if ($rule.match -in @('values','regex','regex_outside')) {
                            if (-not (Get-Member -InputObject $rule -Name 'values' -MemberType NoteProperty) -or -not $rule.values) {
                                throw "Configuration validation failed: values-rule in '$cmdName' (domain '$domainKey') must have a non-empty 'values' array"
                            }
                        }
                        if ($rule.match -in @('regex','regex_outside')) {
                            foreach ($rv in @($rule.values)) {
                                try { $null = [regex]::new("$rv") }
                                catch {
                                    throw "Configuration validation failed: invalid regex '$rv' in $rule.match rule of '$cmdName' (domain '$domainKey')"
                                }
                            }
                        }
                        # Optional position (v4-M2): restrict matching to pre-subcommand flags.
                        if (Get-Member -InputObject $rule -Name 'position' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
                            if ($rule.position -notin @('global','subcommand')) {
                                throw "Configuration validation failed: rule in '$cmdName' (domain '$domainKey') position must be 'global' or 'subcommand', got '$($rule.position)'"
                            }
                        }
                        # Optional case_sensitive_param (v2-M1): match flag names case-sensitively.
                        if ((Get-Member -InputObject $rule -Name 'case_sensitive_param' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
                            $rule.case_sensitive_param -isnot [bool]) {
                            throw "Configuration validation failed: rule in '$cmdName' (domain '$domainKey') case_sensitive_param must be a boolean"
                        }
                    }
                    if ($hasParam -and $rule.match -eq 'write_path') {
                        # D-8 item 4: 'decision' is OPTIONAL on a write_path rule; if
                        # given it must be 'modifying'. Load-Config STAMPS 'modifying'
                        # when missing so Evaluate-ParameterRules handles it in its
                        # modifying pass (which only looks at decision -eq 'modifying').
                        if (Get-Member -InputObject $rule -Name 'decision' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
                            if ($rule.decision -ne 'modifying') {
                                throw "Configuration validation failed: write_path rule in '$cmdName' (domain '$domainKey') decision must be 'modifying' when given"
                            }
                        }
                        else {
                            $rule | Add-Member -MemberType NoteProperty -Name 'decision' -Value 'modifying' -Force
                        }
                    }
                    elseif (-not (Get-Member -InputObject $rule -Name 'decision' -MemberType NoteProperty) -or $rule.decision -notin @('read-only','modifying','strictness_gated')) {
                        throw "Configuration validation failed: rule in '$cmdName' (domain '$domainKey') must have 'decision' of 'read-only', 'modifying', or 'strictness_gated'"
                    }
                }
            }
        }
    }
}

function Load-Config {
    <#
    .SYNOPSIS
        Loads, validates, and pre-compiles the config.json configuration file.

    .DESCRIPTION
        Loads the JSON configuration file at the specified path, validates its structure
        and contents via Test-ConfigSchema, pre-compiles all regex patterns for runtime
        performance, and returns the validated, compiled configuration object.

        Compiled patterns are stored under a top-level _compiled key:
        - _compiled.trusted: array of compiled [regex] from trusted_pattern
        - _compiled.untrusted: array of compiled [regex] from untrusted_pattern
        - Each domain entry in commands receives a _compiledPatterns array of [regex]
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    # 1. Check file exists
    if (-not (Test-Path -Path $Path -PathType Leaf)) {
        throw "Configuration file not found: $Path"
    }

    # 2. Read file and parse JSON
    $jsonContent = $null
    try {
        $jsonContent = Get-Content -Path $Path -Raw -ErrorAction Stop
    }
    catch {
        throw "Configuration file not found: $Path"
    }

    $config = $null
    try {
        $config = $jsonContent | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "Invalid JSON in configuration file: $($_.Exception.Message)"
    }

    # 3. Validate structure via Test-ConfigSchema
    Test-ConfigSchema -Config $config

    # 4. Pre-compile ALL regex patterns for performance

    # Create _compiled container on the config object
    $compiledContainer = [PSCustomObject]@{}
    $config | Add-Member -MemberType NoteProperty -Name '_compiled' -Value $compiledContainer -Force

    # Compile bash_ast. An absent block preserves the legacy classifier; a
    # present block fills every omitted key from the design defaults.
    $bashAst = Get-BashAstDefaults
    if (-not $config.PSObject.Properties['bash_ast']) {
        $bashAst.classifier = 'legacy'
        $bashAst.log_both = $false
    }
    else {
        if ($config.bash_ast.PSObject.Properties['classifier']) { $bashAst.classifier = "$($config.bash_ast.classifier)" }
        if ($config.bash_ast.PSObject.Properties['log_both']) { $bashAst.log_both = [bool]$config.bash_ast.log_both }
        foreach ($name in @('executable','tree_sitter_bash_path','startup_timeout_ms','request_timeout_ms','max_wall_ms','max_text_bytes','max_requests_per_call','max_depth','arithmetic_values','on_unavailable','dynamic_args_safe')) {
            if ($config.bash_ast.PSObject.Properties[$name]) { $bashAst.$name = $config.bash_ast.$name }
        }
        if ($config.bash_ast.PSObject.Properties['expected_versions']) {
            foreach ($name in @('tree_sitter','tree_sitter_bash')) {
                if ($config.bash_ast.expected_versions.PSObject.Properties[$name]) { $bashAst.expected_versions.$name = "$($config.bash_ast.expected_versions.$name)" }
            }
        }
    }
    $config._compiled | Add-Member -MemberType NoteProperty -Name 'bashAst' -Value $bashAst -Force

    $shellResolution = [PSCustomObject]@{
        powershell_native_args = 'both'
        rules = Get-DefaultShellRules
        default = [PSCustomObject]@{ windows = 'powershell'; linux = 'bash'; macos = 'bash' }
    }
    if ($config.PSObject.Properties['shell_resolution']) {
        $rawResolution = $config.shell_resolution
        if ($rawResolution.PSObject.Properties['powershell_native_args']) { $shellResolution.powershell_native_args = "$($rawResolution.powershell_native_args)" }
        if ($rawResolution.PSObject.Properties['rules'] -and $null -ne $rawResolution.rules) { $shellResolution.rules = @($rawResolution.rules) }
        if ($rawResolution.PSObject.Properties['default']) {
            foreach ($os in @('windows', 'linux', 'macos')) {
                if ($rawResolution.default.PSObject.Properties[$os]) { $shellResolution.default.$os = "$($rawResolution.default.$os)" }
            }
        }
    }
    $config._compiled | Add-Member -MemberType NoteProperty -Name 'shellResolution' -Value $shellResolution -Force

    # Bridge validated safe_expressions.python (compiled in Test-ConfigSchema)
    if ($config.PSObject.Properties['_safePython']) {
        $config._compiled | Add-Member -MemberType NoteProperty -Name 'safePython' -Value $config._safePython -Force
    }

    # Compile trusted_pattern (Singleline so . matches \n for multi-line commands)
    $compiledTrusted = @()
    foreach ($pattern in $config.trusted_pattern) {
        $compiledTrusted += [regex]::new($pattern, [System.Text.RegularExpressions.RegexOptions]::Compiled -bor [System.Text.RegularExpressions.RegexOptions]::Singleline)
    }
    $config._compiled | Add-Member -MemberType NoteProperty -Name 'trusted' -Value $compiledTrusted -Force

    # Compile untrusted_pattern (Singleline so . matches \n for multi-line commands)
    $compiledUntrusted = @()
    foreach ($pattern in $config.untrusted_pattern) {
        $compiledUntrusted += [regex]::new($pattern, [System.Text.RegularExpressions.RegexOptions]::Singleline -bor [System.Text.RegularExpressions.RegexOptions]::Compiled)
    }
    $config._compiled | Add-Member -MemberType NoteProperty -Name 'untrusted' -Value $compiledUntrusted -Force

    # Compile trusted_programs (optional): normalized (lowercased, '/' -> '\')
    # program path/name specs stored as a plain string array for O(n) lookup by
    # Test-TrustedProgram. Empty array when the key is absent. These are NOT
    # regexes (unlike trusted/untrusted above) - they are path/name specs.
    $compiledTrustedPrograms = @()
    if (Get-Member -InputObject $config -Name 'trusted_programs' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
        foreach ($p in $config.trusted_programs) {
            $compiledTrustedPrograms += ($p.ToString().ToLowerInvariant() -replace '/', '\')
        }
    }
    $config._compiled | Add-Member -MemberType NoteProperty -Name 'trustedPrograms' -Value $compiledTrustedPrograms -Force

    # Compile trusted_programs_regex (R1, 2026-09-18; optional): [regex] array
    # matched AFTER the literal list by Test-TrustedProgram. Unanchored +
    # IgnoreCase (the token is already lowercased). Empty array when absent -
    # consumers treat an empty array as "feature off" (byte-identical behavior).
    $compiledTrustedProgramRegexes = @()
    if (Get-Member -InputObject $config -Name 'trusted_programs_regex' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
        foreach ($p in $config.trusted_programs_regex) {
            try {
                $compiledTrustedProgramRegexes += [regex]::new("$($p)", [System.Text.RegularExpressions.RegexOptions]::Compiled -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
            }
            catch {
                throw "Invalid regex in trusted_programs_regex: $($p)"
            }
        }
    }
    $config._compiled | Add-Member -MemberType NoteProperty -Name 'trustedProgramRegexes' -Value $compiledTrustedProgramRegexes -Force

    # Compile llm_second_opinion (optional): normalized runtime block.
    # $null when the block is absent (feature off; every consumer null-checks).
    $llmCompiled = $null
    if (Get-Member -InputObject $config -Name 'llm_second_opinion' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
        $llmRaw = $config.llm_second_opinion
        $defaultIndicators = @(
            '\baws\b', '\bkubectl\b', '\bhelm\b', '\bterraform\b',
            '\bssh\b', '\bscp\b', '\bsftp\b',
            '\bdocker\b', '\bcurl\b', '\bwget\b',
            '\bInvoke-RestMethod\b', '\birm\b',
            '\bInvoke-WebRequest\b', '\biwr\b',
            '\bEnter-PSSession\b', '\bNew-PSSession\b',
            'Invoke-Command.*-ComputerName'
        )
        $indicatorSrc = $defaultIndicators
        if ((Get-Member -InputObject $llmRaw -Name 'remote_indicators' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and $llmRaw.remote_indicators) {
            $indicatorSrc = @($llmRaw.remote_indicators | ForEach-Object { $_.ToString() })
        }
        $indicatorRegexes = @()
        foreach ($p in $indicatorSrc) {
            $indicatorRegexes += [regex]::new($p, [System.Text.RegularExpressions.RegexOptions]::Compiled -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        }
        # Pre-compute each field (PS 5.1-safe; hashtable values cannot hold if-statements)
        $llmEnabled = $false
        if (Get-Member -InputObject $llmRaw -Name 'enabled' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $llmEnabled = [bool]$llmRaw.enabled }
        $llmLevel = 'complex_remote'
        if (Get-Member -InputObject $llmRaw -Name 'level' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $llmLevel = "$($llmRaw.level)" }
        $llmBaseUri = ''
        if (Get-Member -InputObject $llmRaw -Name 'base_uri' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $llmBaseUri = "$($llmRaw.base_uri)" }
        $llmModel = ''
        if (Get-Member -InputObject $llmRaw -Name 'model' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $llmModel = "$($llmRaw.model)" }
        $llmApiKey = ''
        if (Get-Member -InputObject $llmRaw -Name 'api_key' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $llmApiKey = "$($llmRaw.api_key)" }
        $llmTimeoutMs = 12000
        if (Get-Member -InputObject $llmRaw -Name 'timeout_ms' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $llmTimeoutMs = [int]$llmRaw.timeout_ms }
        $llmTemperature = 0.0
        if (Get-Member -InputObject $llmRaw -Name 'temperature' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $llmTemperature = [double]$llmRaw.temperature }
        $llmRespMaxTokens = 16
        if (Get-Member -InputObject $llmRaw -Name 'llm_response_max_tokens' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $llmRespMaxTokens = [int]$llmRaw.llm_response_max_tokens }
        $llmMinSubs = 2
        if (Get-Member -InputObject $llmRaw -Name 'complex_min_subcommands' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $llmMinSubs = [int]$llmRaw.complex_min_subcommands }
        $llmAttributed = $true
        if (Get-Member -InputObject $llmRaw -Name 'attributed_verdicts' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $llmAttributed = [bool]$llmRaw.attributed_verdicts }
        $llmJsonMode = $false
        if (Get-Member -InputObject $llmRaw -Name 'json_mode' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $llmJsonMode = [bool]$llmRaw.json_mode }
        # strict_gate_override_llm (2026-09-16, default false): when true, a local
        # strictness_gated decision UNCONDITIONALLY overpowers an online-LLM veto in
        # the attributed merge (trusted_program-style; path guard bypassed). When
        # false/absent, today's reconciliation stands (path guard decides).
        $llmGateOverride = $false
        if (Get-Member -InputObject $llmRaw -Name 'strict_gate_override_llm' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $llmGateOverride = [bool]$llmRaw.strict_gate_override_llm }
        # check_blindspot sub-block (optional). Compiled into a sibling CheckBlindspot
        # object the scope engine consults after the normal scope gate fails.
        # Default tiers = all local-unknown tiers. CHECK_BLINDSPOT NEVER CHANGES THE
        # DECISION; it only enriches the reason text.
        $cbEnabled = $false
        $cbTiers = @('unclassified', 'unregistered_verb', 'unregistered_static', 'unregistered', 'unknown_domain')
        if (Get-Member -InputObject $llmRaw -Name 'check_blindspot' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
            $cbRaw = $llmRaw.check_blindspot
            if (Get-Member -InputObject $cbRaw -Name 'enabled' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $cbEnabled = [bool]$cbRaw.enabled }
            if ((Get-Member -InputObject $cbRaw -Name 'tiers' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and $cbRaw.tiers) {
                $cbTiers = @($cbRaw.tiers | ForEach-Object { "$_".Trim().ToLowerInvariant() } | Where-Object { $_ })
            }
        }
        $cbCompiled = [PSCustomObject]@{ Enabled = $cbEnabled; Tiers = $cbTiers }
        # LlmScope (script_drilldown, 2026-09-20): 'count' | 'exclude'. Read by
        # Test-LlmReviewScope to decide whether script-origin sub-commands count
        # toward complex_min_subcommands and appear in the numbered LLM list.
        # Default 'count'; the drilldown block (validated below) may set 'exclude'.
        $llmScope = 'count'
        if ((Get-Member -InputObject $config -Name 'script_drilldown' -MemberType NoteProperty -ErrorAction SilentlyContinue) -and
            (Get-Member -InputObject $config.script_drilldown -Name 'llm_scope' -MemberType NoteProperty -ErrorAction SilentlyContinue)) {
            $llmScope = "$($config.script_drilldown.llm_scope)"
        }
        $llmCompiled = [PSCustomObject]@{
            Enabled               = $llmEnabled
            Level                 = $llmLevel
            BaseUri               = $llmBaseUri
            Model                 = $llmModel
            ApiKey                = $llmApiKey
            TimeoutMs             = $llmTimeoutMs
            Temperature           = $llmTemperature
            LlmResponseMaxTokens  = $llmRespMaxTokens
            ComplexMinSubcommands = $llmMinSubs
            AttributedVerdicts      = $llmAttributed
            JsonMode                = $llmJsonMode
            StrictGateOverrideLlm   = $llmGateOverride
            RemoteIndicators      = $indicatorRegexes
            CheckBlindspot        = $cbCompiled
            LlmScope              = $llmScope
        }
    }
    # NOTE: when the llm_second_opinion block is absent, $llmCompiled stays $null
    # (feature off; every consumer null-checks it). LlmScope is only consulted by
    # Test-LlmReviewScope, which reads it with a property-existence fallback to
    # 'count' - so the absent-block path needs no LlmScope member at all.
    $config._compiled | Add-Member -MemberType NoteProperty -Name 'llmSecondOpinion' -Value $llmCompiled -Force

    # Compile llm_third_opinion (2026-09-30 pair design 3.3): the parallel
    # second-LLM A/B partner. Only TRANSPORT identity is compiled here
    # (BaseUri/Model/ApiKey/TimeoutMs) - scope and prompt/sampling always come
    # from llmSecondOpinion for BOTH endpoints (D2 identical-prompt contract).
    # $null when the block is absent; consumers null-check.
    # EffectiveTimeoutMs is the D11 clamp: min(raw, llm1.timeout_ms) so the pair
    # always finishes inside LLM1's wait budget (Hook's hard cap is unchanged).
    # Raw when the LLM1 block is absent (the logged-skip case, D3 - no clamp
    # partner exists).
    $llm2Compiled = $null
    if (Get-Member -InputObject $config -Name 'llm_third_opinion' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
        $l2Raw = $config.llm_third_opinion
        # Pre-compute each field (PS 5.1-safe; same idiom as llmSecondOpinion).
        $l2Enabled = $false
        if (Get-Member -InputObject $l2Raw -Name 'enabled' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $l2Enabled = [bool]$l2Raw.enabled }
        $l2BaseUri = ''
        if (Get-Member -InputObject $l2Raw -Name 'base_uri' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $l2BaseUri = "$($l2Raw.base_uri)" }
        $l2Model = ''
        if (Get-Member -InputObject $l2Raw -Name 'model' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $l2Model = "$($l2Raw.model)" }
        $l2ApiKey = ''
        if (Get-Member -InputObject $l2Raw -Name 'api_key' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $l2ApiKey = "$($l2Raw.api_key)" }
        $l2TimeoutMs = 12000
        if (Get-Member -InputObject $l2Raw -Name 'timeout_ms' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $l2TimeoutMs = [int]$l2Raw.timeout_ms }
        $l2EffectiveTimeoutMs = $l2TimeoutMs
        if ($llmCompiled) { $l2EffectiveTimeoutMs = [math]::Min($l2TimeoutMs, $llmCompiled.TimeoutMs) }
        # enforce_disagree (2026-10-10): DEFAULT TRUE - absent key keeps today's
        # forced-ask-on-disagreement behavior (byte-identical for every existing
        # config). false = detect + record the disagreement but never let it change
        # the decision (fall through to the regular pre-pair flow).
        $l2EnforceDisagree = $true
        if (Get-Member -InputObject $l2Raw -Name 'enforce_disagree' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $l2EnforceDisagree = [bool]$l2Raw.enforce_disagree }
        $llm2Compiled = [PSCustomObject]@{
            Enabled            = $l2Enabled
            BaseUri            = $l2BaseUri
            Model              = $l2Model
            ApiKey             = $l2ApiKey
            TimeoutMs          = $l2TimeoutMs          # raw config value
            EffectiveTimeoutMs = $l2EffectiveTimeoutMs # min(raw, llm1.timeout_ms)
            EnforceDisagree    = $l2EnforceDisagree    # default true (2026-10-10 switch)
        }
    }
    $config._compiled | Add-Member -MemberType NoteProperty -Name 'llmThirdOpinion' -Value $llm2Compiled -Force


    # Compile ask_notification (optional): toast popup + sound on ask decisions.
    # Defaults: enabled=true, popup=true, sound=true, sound_file='' (system beep).
    $anEnabled = $true
    $anPopup = $true
    $anSound = $true
    $anSoundFile = ''
    if (Get-Member -InputObject $config -Name 'ask_notification' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
        $anRaw = $config.ask_notification
        if (Get-Member -InputObject $anRaw -Name 'enabled' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $anEnabled = [bool]$anRaw.enabled }
        if (Get-Member -InputObject $anRaw -Name 'popup' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $anPopup = [bool]$anRaw.popup }
        if (Get-Member -InputObject $anRaw -Name 'sound' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $anSound = [bool]$anRaw.sound }
        if (Get-Member -InputObject $anRaw -Name 'sound_file' -MemberType NoteProperty -ErrorAction SilentlyContinue) { $anSoundFile = "$($anRaw.sound_file)" }
    }
    $anCompiled = [PSCustomObject]@{
        Enabled   = $anEnabled
        Popup     = $anPopup
        Sound     = $anSound
        SoundFile = $anSoundFile
    }
    $config._compiled | Add-Member -MemberType NoteProperty -Name 'askNotification' -Value $anCompiled -Force

    # Compile script_drilldown (2026-09-20): when the agent runs `pwsh -File
    # <script>.ps1`, the hook opens the file, splits it into statements via the
    # existing AST walker, and classifies each as if typed on the command line.
    # OPTIONAL: absent OR enabled=false => behavior identical to before this
    # feature (spec D2 / invariant I1). When PRESENT it is validated even with
    # enabled=false so bad values surface at load time (fail-closed throw, same
    # philosophy as trusted_programs_regex bad regex). _comment_* props ignored.
    $drill = $null
    if (Get-Member -InputObject $config -Name 'script_drilldown' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
        $sdRaw = $config.script_drilldown
        if ($sdRaw -isnot [PSCustomObject] -and $sdRaw -isnot [hashtable]) {
            throw "Configuration validation failed: script_drilldown must be an object"
        }
        # enabled: bool, default false.
        $sdEnabled = $false
        if (Get-Member -InputObject $sdRaw -Name 'enabled' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
            if ($sdRaw.enabled -isnot [bool]) { throw "Configuration validation failed: script_drilldown.enabled must be a boolean" }
            $sdEnabled = [bool]$sdRaw.enabled
        }
        # runners: array of strings; every entry in the implemented set. The set
        # MUST stay in sync with $script:ScriptRunnerMatchers (Parser.ps1) -
        # 'powershell' (pwsh -File) and 'bash' (bash-ast design 8.8). Omitted =>
        # the legacy default 'powershell' ONLY (bash must be opted in explicitly,
        # design 8.8 item 1). An explicitly EMPTY array throws: it would arm zero
        # matchers and silently turn enabled:true into a no-op (RUL-6).
        $sdImplementedRunners = @('powershell', 'bash')
        $sdRunners = @('powershell')
        if (Get-Member -InputObject $sdRaw -Name 'runners' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
            if ($sdRaw.runners -isnot [array]) { throw "Configuration validation failed: script_drilldown.runners must be an array" }
            $sdRunners = @()
            foreach ($r in $sdRaw.runners) {
                $rn = "$($r)".Trim().ToLowerInvariant()
                if ($sdImplementedRunners -notcontains $rn) {
                    throw "Configuration validation failed: script_drilldown.runners: unknown runner '$($r)' (implemented: $($sdImplementedRunners -join ', '))"
                }
                if ($sdRunners -notcontains $rn) { $sdRunners += $rn }
            }
            if ($sdRunners.Count -eq 0) {
                throw "Configuration validation failed: script_drilldown.runners must list at least one implemented runner"
            }
        }
        # max_chained_files: integer >= 1, default 3. NOTE: ConvertFrom-Json
        # yields [int] under powershell.exe 5.1 but [long] under pwsh 7 for the
        # same JSON number - accept both (a double like 3.0 is NOT an integer
        # and must fail closed).
        $sdMaxChained = 3
        if (Get-Member -InputObject $sdRaw -Name 'max_chained_files' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
            $sdMcVal = $sdRaw.max_chained_files
            if (($sdMcVal -isnot [int] -and $sdMcVal -isnot [long]) -or ([int]$sdMcVal -lt 1)) {
                throw "Configuration validation failed: script_drilldown.max_chained_files must be an integer >= 1"
            }
            $sdMaxChained = [int]$sdMcVal
        }
        # max_file_bytes: integer >= 1, default 4096 (same int/long duality).
        $sdMaxBytes = 4096
        if (Get-Member -InputObject $sdRaw -Name 'max_file_bytes' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
            $sdMbVal = $sdRaw.max_file_bytes
            if (($sdMbVal -isnot [int] -and $sdMbVal -isnot [long]) -or ([int]$sdMbVal -lt 1)) {
                throw "Configuration validation failed: script_drilldown.max_file_bytes must be an integer >= 1"
            }
            $sdMaxBytes = [int]$sdMbVal
        }
        # llm_scope: 'count' | 'exclude', default 'count'.
        $sdLlmScope = 'count'
        if (Get-Member -InputObject $sdRaw -Name 'llm_scope' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
            $sdLlmScope = "$($sdRaw.llm_scope)".Trim().ToLowerInvariant()
            if ($sdLlmScope -ne 'count' -and $sdLlmScope -ne 'exclude') {
                throw "Configuration validation failed: script_drilldown.llm_scope must be 'count' or 'exclude'"
            }
        }
        # Compile ONLY when present AND enabled; otherwise $null (feature off).
        if ($sdEnabled) {
            $drill = [PSCustomObject]@{
                Enabled         = $true
                Runners         = $sdRunners
                MaxChainedFiles = $sdMaxChained
                MaxFileBytes    = $sdMaxBytes
                LlmScope        = $sdLlmScope
            }
            # Reference members (spec 6.3): Parser-side functions take no $Config
            # parameter, so the engine reads the live config through these. Cwd is
            # a REFRESHED copy of $config._cwd at each classify (Reset-ScriptDrilldownState)
            # because TestRunner -Cwd rewrites _cwd AFTER Load-Config returns.
            $drill | Add-Member -MemberType NoteProperty -Name 'Config' -Value $config -Force
            $drill | Add-Member -MemberType NoteProperty -Name 'Cwd' -Value "$($config._cwd)" -Force
        }
    }
    $config._compiled | Add-Member -MemberType NoteProperty -Name 'scriptDrilldown' -Value $drill -Force
    # Publish the gate as shared session state (all modules dot-source into one
    # scope, F8). Load-Config is the ONLY writer. OFF is an EXPLICIT assignment:
    # fixture runners load several configs in ONE process (preflights!), and a
    # stale gate from a previous Load-Config would leak the feature into an OFF run.
    if ($drill) { $script:ScriptDrilldown = $drill } else { $script:ScriptDrilldown = $null }

    # Compile patterns for each domain's read_only and modifying entries
    $commandKeys = $config.commands.PSObject.Properties.Name
    foreach ($domainKey in $commandKeys) {
        $domain = $config.commands.$domainKey

        # Regex options are DOMAIN-AWARE: PowerShell is a case-insensitive
        # language (cmdlet names 'format-table' == 'Format-Table'), so its
        # patterns compile case-insensitive. Linux/DOS/POSIX-style tools are
        # genuinely case-sensitive ('cat' != 'CAT'), so they keep the default
        # case-sensitive match to avoid false allows. (2026-08-03 user report:
        # lowercase 'convertfrom-json' missed the case-sensitive 'ConvertFrom-Json'
        # read_only pattern and fell through to 'unregistered PowerShell verb'.)
        $isPowerShell = ($domainKey -ieq 'PowerShell')
        $regexOptions = if ($isPowerShell) {
            [System.Text.RegularExpressions.RegexOptions]::Compiled -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
        } else {
            [System.Text.RegularExpressions.RegexOptions]::Compiled
        }

        # Compile read_only entry patterns
        if (Get-Member -InputObject $domain -Name 'read_only' -MemberType NoteProperty) {
            foreach ($entry in $domain.read_only) {
                $compiledPatterns = @()
                if (Get-Member -InputObject $entry -Name 'patterns' -MemberType NoteProperty) {
                    foreach ($pattern in $entry.patterns) {
                        # Auto-anchor with ^ to prevent substring false positives
                        # e.g., "sc *" must not match "sc" inside "-Descending"
                        # Also convert glob-style * to regex .* (accept after first literal token)
                        $anchoredPattern = if ($pattern.StartsWith('^')) { $pattern } else { '^' + $pattern }
                        # Convert glob * to .* only when * follows a non-special character
                        # to avoid breaking patterns that already use proper regex like .*
                        $anchoredPattern = $anchoredPattern -replace '(?<![.*\\])\*(?!\?|\*|\{)', '.*'
                        $compiledPatterns += [regex]::new($anchoredPattern, $regexOptions)
                    }
                }
                $entry | Add-Member -MemberType NoteProperty -Name '_compiledPatterns' -Value $compiledPatterns -Force
            }
        }

        # Compile modifying entry patterns
        if (Get-Member -InputObject $domain -Name 'modifying' -MemberType NoteProperty) {
            foreach ($entry in $domain.modifying) {
                $compiledPatterns = @()
                if (Get-Member -InputObject $entry -Name 'patterns' -MemberType NoteProperty) {
                    foreach ($pattern in $entry.patterns) {
                        # Auto-anchor with ^ to prevent substring false positives
                        $anchoredPattern = if ($pattern.StartsWith('^')) { $pattern } else { '^' + $pattern }
                        # Convert glob * to .* only when * follows a non-special character
                        $anchoredPattern = $anchoredPattern -replace '(?<![.*\\])\*(?!\?|\*|\{)', '.*'
                        $compiledPatterns += [regex]::new($anchoredPattern, $regexOptions)
                    }
                }
                $entry | Add-Member -MemberType NoteProperty -Name '_compiledPatterns' -Value $compiledPatterns -Force
            }
        }

        # Compile strictness_gated entry patterns
        if (Get-Member -InputObject $domain -Name 'strictness_gated' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
            foreach ($entry in $domain.strictness_gated) {
                $compiledPatterns = @()
                if (Get-Member -InputObject $entry -Name 'patterns' -MemberType NoteProperty) {
                    foreach ($pattern in $entry.patterns) {
                        # Auto-anchor with ^ to prevent substring false positives
                        $anchoredPattern = if ($pattern.StartsWith('^')) { $pattern } else { '^' + $pattern }
                        # Convert glob * to .* only when * follows a non-special character
                        $anchoredPattern = $anchoredPattern -replace '(?<![.*\\])\*(?!\?|\*|\{)', '.*'
                        $compiledPatterns += [regex]::new($anchoredPattern, $regexOptions)
                    }
                }
                $entry | Add-Member -MemberType NoteProperty -Name '_compiledPatterns' -Value $compiledPatterns -Force
            }
        }

        # Build parameter_commands lookup: lowercased command-name + each alias -> entry
        if (Get-Member -InputObject $domain -Name 'parameter_commands' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
            $paramLookup = @{}
            foreach ($cmdName in $domain.parameter_commands.PSObject.Properties.Name) {
                $pEntry = $domain.parameter_commands.$cmdName
                $paramLookup[$cmdName.ToLowerInvariant()] = $pEntry
                if (Get-Member -InputObject $pEntry -Name 'aliases' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
                    foreach ($alias in $pEntry.aliases) {
                        $paramLookup[$alias.ToString().ToLowerInvariant()] = $pEntry
                    }
                }
                # v6 Slice 2 (spec 3.1.1): pre-compile regex / regex_outside rule values.
                foreach ($rule in $pEntry.rules) {
                    if ($rule.match -in @('regex','regex_outside')) {
                        $compiledRuleRegexes = @()
                        foreach ($rv in @($rule.values)) {
                            $compiledRuleRegexes += [regex]::new("$rv", [System.Text.RegularExpressions.RegexOptions]::Compiled)
                        }
                        $rule | Add-Member -MemberType NoteProperty -Name '_compiledRegexes' -Value $compiledRuleRegexes -Force
                    }
                }
            }
            $domain | Add-Member -MemberType NoteProperty -Name '_parameterCommandLookup' -Value $paramLookup -Force
        }
    }

    # v6 Slice 2 (spec 3.1.3): CLI_Tools cross-domain parameter index.
    # Case-insensitively locate CLI_Tools (and Linux as a secondary source);
    # CLI_Tools entries win over Linux entries with the same key.
    $cliToolsDomain = $null
    $linuxDomainSec = $null
    foreach ($key in $config.commands.PSObject.Properties.Name) {
        $kl = $key.ToLowerInvariant()
        if ($kl -eq 'cli_tools') { $cliToolsDomain = $config.commands.$key }
        elseif ($kl -eq 'linux') { $linuxDomainSec = $config.commands.$key }
    }
    $cliLookupAll = @{}
    if ($linuxDomainSec -and (Get-Member -InputObject $linuxDomainSec -Name 'parameter_commands' -MemberType NoteProperty -ErrorAction SilentlyContinue)) {
        foreach ($cmdName in $linuxDomainSec.parameter_commands.PSObject.Properties.Name) {
            $pEntry = $linuxDomainSec.parameter_commands.$cmdName
            $cliLookupAll[$cmdName.ToLowerInvariant()] = $pEntry
            if (Get-Member -InputObject $pEntry -Name 'aliases' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
                foreach ($alias in $pEntry.aliases) { $cliLookupAll[$alias.ToString().ToLowerInvariant()] = $pEntry }
            }
        }
    }
    if ($cliToolsDomain -and (Get-Member -InputObject $cliToolsDomain -Name 'parameter_commands' -MemberType NoteProperty -ErrorAction SilentlyContinue)) {
        foreach ($cmdName in $cliToolsDomain.parameter_commands.PSObject.Properties.Name) {
            $pEntry = $cliToolsDomain.parameter_commands.$cmdName
            $cliLookupAll[$cmdName.ToLowerInvariant()] = $pEntry
            if (Get-Member -InputObject $pEntry -Name 'aliases' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
                foreach ($alias in $pEntry.aliases) { $cliLookupAll[$alias.ToString().ToLowerInvariant()] = $pEntry }
            }
        }
    }
    $config | Add-Member -MemberType NoteProperty -Name '_cliToolsParameterLookup' -Value $cliLookupAll -Force

    # v6 Slice 2 (spec 3.1.3 / design 4.2.2): publish $script:ConfiguredCliHeads
    # (HashSet, OrdinalIgnoreCase) = known_command_prefixes + CLI_Tools
    # parameter_commands keys/aliases + literal first tokens of CLI_Tools tier
    # patterns. Load-Config is the ONLY writer; Test-CliHeadToken falls back to
    # the built-in bootstrap set when this stays $null (unit tests without config).
    $cliHeads = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    if (Get-Member -InputObject $config -Name 'known_command_prefixes' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
        foreach ($p in @($config.known_command_prefixes)) {
            if ($p) { [void]$cliHeads.Add("$p".Trim().ToLowerInvariant()) }
        }
    }
    foreach ($srcDomain in @($cliToolsDomain, $linuxDomainSec)) {
        if (-not $srcDomain) { continue }
        if (Get-Member -InputObject $srcDomain -Name 'parameter_commands' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
            foreach ($cmdName in $srcDomain.parameter_commands.PSObject.Properties.Name) {
                [void]$cliHeads.Add($cmdName.ToLowerInvariant())
                $pEntry = $srcDomain.parameter_commands.$cmdName
                if (Get-Member -InputObject $pEntry -Name 'aliases' -MemberType NoteProperty -ErrorAction SilentlyContinue) {
                    foreach ($alias in $pEntry.aliases) { [void]$cliHeads.Add("$alias".ToString().ToLowerInvariant()) }
                }
            }
        }
        foreach ($tierName in @('read_only','strictness_gated','modifying')) {
            if (-not (Get-Member -InputObject $srcDomain -Name $tierName -MemberType NoteProperty -ErrorAction SilentlyContinue)) { continue }
            foreach ($entry in $srcDomain.$tierName) {
                if (-not (Get-Member -InputObject $entry -Name 'patterns' -MemberType NoteProperty -ErrorAction SilentlyContinue)) { continue }
                foreach ($pattern in $entry.patterns) {
                    $pt = "$pattern"
                    if (-not $pt) { continue }
                    # Literal first token only: strip a leading ^, then take the
                    # leading [A-Za-z][\w-]* run. Patterns starting with a regex
                    # metachar or '-' contribute nothing.
                    $ptTrim = $pt -replace '^\^', ''
                    if ($ptTrim -match '^([A-Za-z][A-Za-z0-9_-]*)') {
                        [void]$cliHeads.Add($Matches[1].ToLowerInvariant())
                    }
                }
            }
        }
    }
    $script:ConfiguredCliHeads = $cliHeads

    # 5. Return the config object
    return $config
}
