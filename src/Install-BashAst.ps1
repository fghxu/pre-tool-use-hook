param(
    [string]$VenvPath = (Join-Path $HOME '.pretoolhook/venv-bash-ast'),
    [string]$FromClone = ''
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path $PSScriptRoot -Parent
$lockPath = Join-Path $repoRoot 'tools/bash-ast/requirements.lock'

if (-not [System.IO.Path]::IsPathRooted($VenvPath)) { throw 'VenvPath must be rooted' }
if ($FromClone -and (-not [System.IO.Path]::IsPathRooted($FromClone) -or $FromClone.StartsWith('\\'))) { throw 'FromClone must be a rooted, non-UNC path' }

$python = Get-Command python -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $python) { $python = Get-Command py -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 }
if (-not $python) { throw 'Python 3.10 or newer is required' }
$version = & $python.Source -c 'import sys; print("%d.%d" % sys.version_info[:2])'
if ([version]$version -lt [version]'3.10') { throw "Python 3.10 or newer is required (found $version)" }

if (-not (Test-Path $VenvPath)) { & $python.Source -m venv $VenvPath }
$isWindows = [System.IO.Path]::DirectorySeparatorChar -eq '\'
$venvPython = if ($isWindows) { Join-Path $VenvPath 'Scripts/python.exe' } else { Join-Path $VenvPath 'bin/python' }
if (-not (Test-Path $venvPython)) { throw "Virtual environment Python not found: $venvPython" }

if ($FromClone) {
    foreach ($name in @('src/parser.c','src/scanner.c','tree-sitter.json')) {
        if (-not (Test-Path (Join-Path $FromClone $name))) { throw "Clone is missing $name" }
    }
    & $venvPython -m pip install --require-hashes --only-binary=:all: -r $lockPath
    & $venvPython -m pip install --no-deps --no-build-isolation $FromClone
}
else {
    & $venvPython -m pip install --require-hashes --only-binary=:all: -r $lockPath
}
if ($LASTEXITCODE -ne 0) { throw 'bash AST dependency installation failed' }

Write-Host "bash_ast.executable = `"$venvPython`""
