#Requires -Version 5.1
<#
.SYNOPSIS
    MRSV*Space Artist Plugin - installer / updater / rebuilder (Windows).

.DESCRIPTION
    The PowerShell twin of scripts/install.sh. One interactive entry point for:
      1. Install   clone the plugin into <Project>\Plugins\UEArtistPlugin
      2. Update    update or switch branch and re-apply the compatibility fixes
      3. Rebuild   build the project's Editor target with Unreal Engine

    This file is also published verbatim as the public bootstrap script:
      irm https://raw.githubusercontent.com/MRSV-SPACE/mrsv-space-artist-installer/main/install.ps1 | iex

.PARAMETER Action
    install, update or rebuild. Omit to get the interactive menu.

.PARAMETER Project
    Unreal project directory or .uproject path.

.PARAMETER Engine
    Unreal Engine root folder (the one containing Engine\).

.PARAMETER Branch
    Plugin branch (default: development).

.PARAMETER Repo
    Plugin repository URL.

.PARAMETER Yes
    Accept defaults without prompting (CI).

.PARAMETER NoPatch
    Skip the Modio/ModioUGC compatibility patch.

.PARAMETER NoColor
    Disable coloured output.

.EXAMPLE
    .\install.ps1
.EXAMPLE
    .\install.ps1 -Action update -Yes
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('install', 'update', 'rebuild')]
    [string]$Action,

    [string]$Project,
    [string]$Engine,
    [string]$Branch,
    [string]$Repo,
    [switch]$Yes,
    [switch]$NoPatch,
    [switch]$NoColor,
    [switch]$Help
)

$ErrorActionPreference = 'Continue'

$script:DefaultBranch  = 'development'
$script:InstallDirName = 'UEArtistPlugin'
$script:RepoHttps      = 'https://github.com/MRSV-SPACE/UEArtistPlugin.git'
$script:RepoSsh        = 'git@github.com:MRSV-SPACE/UEArtistPlugin.git'
$script:PatchMarker    = 'Modio/ModioUGC compatibility patches'

$script:UProject   = $null
$script:ProjectDir = $null
$script:EnginePath = $null
$script:RepoUrl    = $null
$script:PythonCmd  = $null
$script:PythonArgs = @()

# Locate this script's repository (empty when run through iex).
$script:ScriptDir = $null
if ($PSScriptRoot) { $script:ScriptDir = $PSScriptRoot }
$script:RepoRoot = $null
if ($script:ScriptDir) {
    $parent = Split-Path $script:ScriptDir -Parent
    if ((Test-Path (Join-Path $script:ScriptDir 'patch-modio.py')) -and
        (Test-Path (Join-Path $parent 'Modio'))) {
        $script:RepoRoot = $parent
    }
}

# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------
function Write-Say  { param([string]$Text) Write-Host $Text }
function Write-Bold { param([string]$Text) Write-Host $Text -ForegroundColor Cyan }
function Write-Warn { param([string]$Text) Write-Host "warning: $Text" -ForegroundColor Yellow }
function Write-Ok   { param([string]$Text) Write-Host $Text -ForegroundColor Green }
function Fail {
    param([string]$Text)
    Write-Host "error: $Text" -ForegroundColor Red
    exit 1
}

# ---------------------------------------------------------------------------
# Input
# ---------------------------------------------------------------------------
function Ask-Yn {
    param([string]$Prompt, [string]$Default = 'y')
    if ($Yes) { return ($Default -eq 'y') }
    $suffix = if ($Default -eq 'y') { '[Y/n]' } else { '[y/N]' }
    $answer = Read-Host "$Prompt $suffix"
    if ([string]::IsNullOrWhiteSpace($answer)) { $answer = $Default }
    return ($answer -match '^(y|yes)$')
}

function Ask-Value {
    param([string]$Prompt, [string]$Default = '')
    if ($Yes) { return $Default }
    $text = if ($Default) { "$Prompt [$Default]" } else { $Prompt }
    $answer = Read-Host $text
    if ([string]::IsNullOrWhiteSpace($answer)) { return $Default }
    return $answer
}

# ---------------------------------------------------------------------------
# Project discovery
# ---------------------------------------------------------------------------
function Get-UProjects {
    param([string]$Directory)
    Get-ChildItem -LiteralPath $Directory -Filter '*.uproject' -File -ErrorAction SilentlyContinue
}

function Normalize-ProjectDir {
    param([string]$InputPath)
    if (-not $InputPath) { return $null }
    if (Test-Path -LiteralPath $InputPath -PathType Leaf) {
        if ($InputPath -like '*.uproject') {
            return (Resolve-Path -LiteralPath (Split-Path $InputPath -Parent)).Path
        }
        return $null
    }
    if (Test-Path -LiteralPath $InputPath -PathType Container) {
        return (Resolve-Path -LiteralPath $InputPath).Path
    }
    return $null
}

function Pick-UProjectInDir {
    param([string]$Directory)
    $files = @(Get-UProjects $Directory)
    if ($files.Count -eq 0) { return $null }
    if ($files.Count -eq 1) { return $files[0].FullName }

    Write-Say "Multiple .uproject files found in $Directory:"
    for ($i = 0; $i -lt $files.Count; $i++) {
        Write-Say ("  {0}) {1}" -f ($i + 1), $files[$i].Name)
    }
    $choice = Ask-Value 'Select project number' '1'
    $index = 0
    if ([int]::TryParse($choice, [ref]$index) -and $index -ge 1 -and $index -le $files.Count) {
        return $files[$index - 1].FullName
    }
    return $files[0].FullName
}

function Walk-UpProject {
    $dir = (Get-Location).Path
    while ($true) {
        if (@(Get-UProjects $dir).Count -gt 0) { return $dir }
        $parent = Split-Path $dir -Parent
        if (-not $parent -or $parent -eq $dir) { return $null }
        $dir = $parent
    }
}

function Read-EngineAssociation {
    param([string]$UProject)
    try {
        $json = Get-Content -LiteralPath $UProject -Raw | ConvertFrom-Json
        return [string]$json.EngineAssociation
    } catch {
        return $null
    }
}

function Resolve-Project {
    if ($script:UProject -and $script:ProjectDir) { return }
    $candidate = $null
    if ($Project) {
        $candidate = Normalize-ProjectDir $Project
        if (-not $candidate) { Fail "Not an Unreal project: $Project" }
    } else {
        $candidate = Walk-UpProject
    }

    while ($true) {
        if (-not $candidate) {
            if ($Yes) { Fail 'No .uproject found. Pass -Project <dir>.' }
            Write-Say 'No Unreal Engine project found in or above the current folder.'
            $Project = Ask-Value 'Path to your Unreal project directory' ''
            if (-not $Project) { Fail 'No project selected.' }
            $candidate = Normalize-ProjectDir $Project
            if (-not $candidate) {
                Write-Warn "Not an Unreal project: $Project"
                $Project = ''
                continue
            }
        }

        $script:ProjectDir = $candidate
        $script:UProject = Pick-UProjectInDir $script:ProjectDir
        if (-not $script:UProject) {
            Write-Warn "No .uproject file in $($script:ProjectDir)"
            $candidate = $null
            continue
        }

        if (-not (Test-Path (Join-Path $script:ProjectDir 'Source'))) {
            Fail "$($script:ProjectDir) has no Source folder. This plugin needs a C++ Unreal project."
        }

        Write-Say ''
        Write-Bold 'Project'
        Write-Say "  file:   $($script:UProject)"
        Write-Say "  folder: $($script:ProjectDir)"
        $assoc = Read-EngineAssociation $script:UProject
        if ($assoc) { Write-Say "  engine: $assoc (from EngineAssociation)" }

        if (Ask-Yn 'Is this the project you want to use?' 'y') { return }

        $Project = ''
        $candidate = $null
        if ($Yes) { Fail 'Project confirmation declined.' }
    }
}

# ---------------------------------------------------------------------------
# Engine discovery
# ---------------------------------------------------------------------------
function Get-EngineVersion {
    param([string]$Root)
    $file = Join-Path $Root 'Engine\Build\Build.version'
    if (-not (Test-Path $file)) { return $null }
    try {
        $json = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
        return "$($json.MajorVersion).$($json.MinorVersion)"
    } catch {
        return $null
    }
}

function Get-EngineCandidates {
    $list = New-Object System.Collections.Generic.List[string]
    if ($Engine) { $list.Add($Engine) }
    if ($env:UE_ENGINE_PATH) { $list.Add($env:UE_ENGINE_PATH) }

    $dat = Join-Path $env:ProgramData 'Epic\UnrealEngineLauncher\LauncherInstalled.dat'
    if (Test-Path $dat) {
        try {
            $json = Get-Content -LiteralPath $dat -Raw | ConvertFrom-Json
            foreach ($item in $json.InstallationList) {
                if ($item.InstallLocation) { $list.Add([string]$item.InstallLocation) }
            }
        } catch { }
    }

    $builds = 'HKCU:\Software\Epic Games\Unreal Engine\Builds'
    if (Test-Path $builds) {
        try {
            $props = Get-ItemProperty -Path $builds
            foreach ($prop in $props.PSObject.Properties) {
                if ($prop.Name -notlike 'PS*' -and $prop.Value) {
                    $list.Add([string]$prop.Value)
                }
            }
        } catch { }
    }

    $assoc = Read-EngineAssociation $script:UProject
    if ($assoc -match '^\d+(\.\d+)*$') {
        $list.Add("C:\Program Files\Epic Games\UE_$assoc")
    }

    return @($list | Where-Object { $_ } | Select-Object -Unique)
}

function Resolve-Engine {
    if ($script:EnginePath) { return }

    $valid = @()
    if ($Engine) {
        if (-not (Get-EngineVersion $Engine)) {
            Fail "No Unreal Engine found at $Engine (missing Engine\Build\Build.version)."
        }
        $valid = @($Engine)
    } else {
        $candidates = @()
        $cached = Get-Config 'engine'
        if ($cached) { $candidates += $cached }
        $candidates += @(Get-EngineCandidates)
        foreach ($candidate in $candidates) {
            if (-not $candidate) { continue }
            if (Get-EngineVersion $candidate) { $valid += $candidate }
        }
        $valid = @($valid | Select-Object -Unique)
    }

    if ($valid.Count -eq 0) {
        if ($Yes) { Fail 'No Unreal Engine found. Pass -Engine <path>.' }
        Write-Say 'Could not find an Unreal Engine installation automatically.'
        while ($true) {
            $path = Ask-Value 'Path to your Unreal Engine folder (contains Engine\)' ''
            if (-not $path) { Fail 'No engine selected.' }
            if (Get-EngineVersion $path) { $valid = @($path); break }
            Write-Warn "No Unreal Engine at $path"
        }
    } elseif ($valid.Count -eq 1) {
        # keep it
    } else {
        Write-Say 'Found these Unreal Engine installations:'
        for ($i = 0; $i -lt $valid.Count; $i++) {
            Write-Say ("  {0}) {1} (UE {2})" -f ($i + 1), $valid[$i], (Get-EngineVersion $valid[$i]))
        }
        $choice = Ask-Value 'Path or number of the engine to use' '1'
        $index = 0
        if ([int]::TryParse($choice, [ref]$index) -and $index -ge 1 -and $index -le $valid.Count) {
            $script:EnginePath = $valid[$index - 1]
        } else {
            $script:EnginePath = $choice
        }
        if (-not (Get-EngineVersion $script:EnginePath)) {
            Fail "No Unreal Engine at $($script:EnginePath)"
        }
    }

    if (-not $script:EnginePath) { $script:EnginePath = $valid[0] }
    $script:EnginePath = (Resolve-Path -LiteralPath $script:EnginePath).Path
    $version = Get-EngineVersion $script:EnginePath

    Write-Say ''
    Write-Bold 'Unreal Engine'
    Write-Say "  folder:  $($script:EnginePath)"
    Write-Say "  version: $version"

    $assoc = Read-EngineAssociation $script:UProject
    if ($assoc -match '^\d+(\.\d+)*$') {
        if ($version -ne $assoc -and $version -notlike "$assoc.*" -and $version -ne "$assoc.0") {
            Write-Warn "Engine $version does not match EngineAssociation $assoc in the .uproject."
        }
    }

    if (-not (Ask-Yn 'Use this Unreal Engine installation?' 'y')) {
        if ($Yes) { Fail 'Engine confirmation declined.' }
        $script:EnginePath = $null
        while ($true) {
            $path = Ask-Value 'Path to your Unreal Engine folder (contains Engine\)' ''
            if (-not $path) { Fail 'No engine selected.' }
            if (Get-EngineVersion $path) {
                $script:EnginePath = (Resolve-Path -LiteralPath $path).Path
                break
            }
            Write-Warn "No Unreal Engine at $path"
        }
        $version = Get-EngineVersion $script:EnginePath
    }

    if (-not $script:EnginePath) { $script:EnginePath = $valid[0] }
    $script:EnginePath = (Resolve-Path -LiteralPath $script:EnginePath).Path
    $version = Get-EngineVersion $script:EnginePath

    Set-Config 'engine' $script:EnginePath
}

# ---------------------------------------------------------------------------
# Repository / branches
# ---------------------------------------------------------------------------
function Test-Repo {
    param([string]$Url)
    if ($Yes) {
        $previous = $env:GIT_TERMINAL_PROMPT
        $env:GIT_TERMINAL_PROMPT = '0'
        try { & git ls-remote --heads $Url *> $null } finally {
            if ($null -eq $previous) { Remove-Item Env:GIT_TERMINAL_PROMPT -ErrorAction SilentlyContinue }
            else { $env:GIT_TERMINAL_PROMPT = $previous }
        }
    } else {
        & git ls-remote --heads $Url *> $null
    }
    return ($LASTEXITCODE -eq 0)
}

function Show-AuthGuidance {
    Write-Say ''
    Write-Bold 'Could not read the plugin repository'
    Write-Say 'Check that your Git account can access:'
    Write-Say "  $script:RepoHttps"
    Write-Say ''
    Write-Say 'Windows:'
    Write-Say '  - Git Credential Manager should open a browser on first clone.'
    Write-Say '    If it does not: git config --global credential.helper manager'
    Write-Say '  - SSH: ssh -T git@github.com   (add the key to GitHub Settings > SSH keys)'
    Write-Say ''
}

function Resolve-Repo {
    if ($script:RepoUrl) { return $true }

    if ($Repo) {
        $script:RepoUrl = $Repo
        if (-not (Test-Repo $script:RepoUrl)) { Write-Warn "Repository did not answer: $($script:RepoUrl)" }
        return $true
    }

    $cached = Get-Config 'repo'
    foreach ($candidate in @($cached, $script:RepoHttps, $script:RepoSsh)) {
        if (-not $candidate) { continue }
        if (Test-Repo $candidate) {
            $script:RepoUrl = $candidate
            return $true
        }
    }

    Show-AuthGuidance
    if ($Yes) { return $false }
    while ($true) {
        $url = Ask-Value 'Repository URL (leave empty to quit)' $script:RepoHttps
        if (-not $url) { return $false }
        if (Test-Repo $url) {
            $script:RepoUrl = $url
            return $true
        }
        Write-Warn "Still could not read $url"
    }
}

function Get-Branches {
    $branches = @()
    if ($script:RepoUrl) {
        $output = & git ls-remote --heads $script:RepoUrl 2>$null
        foreach ($line in $output) {
            if ($line -match 'refs/heads/(.+)$') { $branches += $Matches[1] }
        }
    }
    if ($branches.Count -eq 0 -and $script:RepoRoot -and (Test-Path (Join-Path $script:RepoRoot '.git'))) {
        $output = & git -C $script:RepoRoot branch -r 2>$null
        foreach ($line in $output) {
            $name = ($line -replace '^\s*origin/', '').Trim()
            if ($name -and $name -ne 'HEAD') { $branches += $name }
        }
    }
    return @($branches | Sort-Object -Unique)
}

function Choose-Branch {
    $branches = @(Get-Branches)
    if ($branches.Count -eq 0) {
        Write-Warn 'No branches found.'
        return $null
    }

    if ($Branch) {
        if ($branches -notcontains $Branch) {
            Write-Warn "Branch '$Branch' is not in the remote branch list."
        }
        return $Branch
    }

    $default = Get-Config 'branch'
    if (-not $default) { $default = $script:DefaultBranch }
    if ($branches -notcontains $default) { $default = $branches[0] }

    if ($Yes) { return $default }

    Write-Say ''
    Write-Bold 'Branch'
    for ($i = 0; $i -lt $branches.Count; $i++) {
        $suffix = if ($branches[$i] -eq $default) { ' (default)' } else { '' }
        Write-Say ("  {0}) {1}{2}" -f ($i + 1), $branches[$i], $suffix)
    }
    $defaultIndex = [array]::IndexOf($branches, $default) + 1
    $choice = Ask-Value 'Select branch' ([string]$defaultIndex)
    $index = 0
    if ([int]::TryParse($choice, [ref]$index) -and $index -ge 1 -and $index -le $branches.Count) {
        return $branches[$index - 1]
    }
    return $default
}

# ---------------------------------------------------------------------------
# Config cache
# ---------------------------------------------------------------------------
function Get-ConfigPath {
    Join-Path $script:ProjectDir 'Saved\ArtistPlugin\config.ini'
}

function Get-Config {
    param([string]$Key)
    $file = Get-ConfigPath
    if (-not (Test-Path $file)) { return $null }
    $pattern = '^' + [regex]::Escape($Key) + '=(.*)$'
    foreach ($line in Get-Content -LiteralPath $file) {
        if ($line -match $pattern) { return $Matches[1] }
    }
    return $null
}

function Set-Config {
    param([string]$Key, [string]$Value)
    $file = Get-ConfigPath
    $dir = Split-Path $file -Parent
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    if (Test-Path $file) {
        $found = $false
        $lines = Get-Content -LiteralPath $file
        $out = foreach ($line in $lines) {
            if ($line -match ('^' + [regex]::Escape($Key) + '=')) {
                $found = $true
                "$Key=$Value"
            } else {
                $line
            }
        }
        if (-not $found) { $out = @($out) + "$Key=$Value" }
        Set-Content -LiteralPath $file -Value $out -Encoding ASCII
    } else {
        Set-Content -LiteralPath $file -Value "$Key=$Value" -Encoding ASCII
    }
}

# ---------------------------------------------------------------------------
# Python
# ---------------------------------------------------------------------------
function Find-Python {
    $candidates = @(
        @('python3'),
        @('python'),
        @('py', '-3')
    )
    foreach ($candidate in $candidates) {
        $exe = $candidate[0]
        if (-not (Get-Command $exe -ErrorAction SilentlyContinue)) { continue }
        $prefix = @()
        if ($candidate.Count -gt 1) { $prefix = $candidate[1..($candidate.Count - 1)] }
        $all = @()
        $all += $prefix
        $all += @('-c', 'import sys; raise SystemExit(0 if sys.version_info[:2] >= (3, 8) else 1)')
        & $exe @all *> $null
        if ($LASTEXITCODE -eq 0) {
            $script:PythonCmd = $exe
            $script:PythonArgs = $prefix
            return $true
        }
    }
    return $false
}

function Show-PythonGuidance {
    Write-Say ''
    Write-Bold 'Python 3.8+ is required for the compatibility patch'
    Write-Say 'Windows:'
    Write-Say '  winget install Python.Python.3.12'
    Write-Say '  or download it from https://www.python.org/downloads/windows/'
    Write-Say '  (tick "Add python.exe to PATH" in the installer)'
    Write-Say ''
    Write-Say 'Then run this script again, or re-run it with -NoPatch to skip patching.'
    Write-Say ''
}

function Invoke-PatchScript {
    param([string]$ScriptPath, [string[]]$Arguments)
    $all = @()
    $all += $script:PythonArgs
    $all += $Arguments
    & $script:PythonCmd @all
    return $LASTEXITCODE
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
function Get-TargetPath {
    Join-Path (Join-Path $script:ProjectDir 'Plugins') $script:InstallDirName
}

function Test-GitRepo {
    param([string]$Path)
    Test-Path (Join-Path $Path '.git')
}

function Test-PluginCollisions {
    $existing = @()
    foreach ($name in @('Modio', 'ModioUGC', 'MRSVSpaceArtistPlugin')) {
        if (Test-Path (Join-Path (Join-Path $script:ProjectDir 'Plugins') $name)) {
            $existing += $name
        }
    }
    if ($existing.Count -gt 0) {
        Write-Warn "This project already has: $($existing -join ', ') under $($script:ProjectDir)\Plugins."
        Write-Warn 'Unreal cannot load two plugins with the same name; remove the old copy first.'
        if (-not (Ask-Yn 'Continue anyway?' 'n')) {
            Fail 'Aborted to avoid a plugin name collision.'
        }
    }
}

function Get-InstalledRepo {
    $target = Get-TargetPath
    if (Test-GitRepo $target) { return $target }
    if ($script:RepoRoot -and (Test-GitRepo $script:RepoRoot)) { return $script:RepoRoot }
    return $null
}

function Setup-Env {
    if (-not $script:RepoRoot) { return }
    $envFile = Join-Path $script:ProjectDir '.env'
    $example = Join-Path $script:RepoRoot '.env.example'

    if (-not (Test-Path $envFile) -and (Test-Path $example)) {
        Copy-Item -LiteralPath $example -Destination $envFile
        Write-Ok "Created $envFile"
        if ((-not $Yes) -and (Ask-Yn 'Set your mod.io API key now?' 'y')) {
            $secure = Read-Host 'MODIO_API_KEY' -AsSecureString
            $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
            try {
                $key = [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
            } finally {
                [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
            }
            if ($key) {
                $lines = Get-Content -LiteralPath $envFile
                $out = foreach ($line in $lines) {
                    if ($line -match '^MODIO_API_KEY=') { "MODIO_API_KEY=$key" } else { $line }
                }
                Set-Content -LiteralPath $envFile -Value $out -Encoding ASCII
                Write-Ok "Stored MODIO_API_KEY in $envFile"
            } else {
                Write-Warn "No key entered; edit $envFile later."
            }
        }
    } elseif (Test-Path $envFile) {
        Write-Say "Found existing $envFile (left untouched)."
    }

    if (Test-Path (Join-Path $script:ProjectDir '.git')) {
        & git -C $script:ProjectDir check-ignore -q .env 2>$null
        if ($LASTEXITCODE -ne 0) {
            if (Ask-Yn "Add .env to the project's .gitignore?" 'y') {
                Add-Content -LiteralPath (Join-Path $script:ProjectDir '.gitignore') -Value '.env' -Encoding ASCII
                Write-Ok "Added .env to the project's .gitignore"
            }
        }
    }
}

function Invoke-CompatibilityPatch {
    if (-not $script:RepoRoot) {
        Write-Warn 'Compatibility patch skipped: plugin repository unknown.'
        return 0
    }
    $patchScript = Join-Path $script:RepoRoot 'scripts\patch-modio.py'

    if ($NoPatch) {
        Write-Warn 'Compatibility patches skipped (-NoPatch).'
        return 0
    }

    Write-Say ''
    Write-Bold $script:PatchMarker
    Write-Say 'This will edit:'
    Write-Say '  - Modio\ and ModioUGC\ source files (macOS SDK 26, -Werror, include case)'
    Write-Say '  - Config\DefaultGame.ini (exclude ModioUGC ActionRPG demo widgets from cook)'
    if (-not (Ask-Yn 'Apply the patches?' 'y')) {
        Write-Warn 'Patches skipped. The macOS build will most likely fail.'
        return 0
    }

    if (-not (Test-Path $patchScript)) {
        Write-Warn "Patch script not found: $patchScript"
        return 1
    }
    if (-not (Find-Python)) {
        Show-PythonGuidance
        return 1
    }

    Write-Say "Running $patchScript"
    return (Invoke-PatchScript $patchScript @('--project', $script:UProject))
}

function Invoke-GenerateProjectFiles {
    Write-Say 'Generating project files...'
    $ubt = Join-Path $script:EnginePath 'Engine\Binaries\DotNET\UnrealBuildTool\UnrealBuildTool.exe'
    if (-not (Test-Path $ubt)) { Write-Warn "UnrealBuildTool not found: $ubt"; return }
    & $ubt -projectfiles "-project=$($script:UProject)" -game -rocket -progress
}

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------
function Invoke-Install {
    Resolve-Project
    $target = Get-TargetPath

    if (Test-Path $target) {
        if (Test-GitRepo $target) {
            Write-Say "Plugin is already installed at $target."
            if (Ask-Yn 'Run Update instead?' 'y') { Invoke-Update $target }
            return
        }
        Fail "Target exists but is not a git clone: $target (move it away first)."
    }

    Test-PluginCollisions

    if (-not (Resolve-Repo)) { Fail 'No plugin repository available.' }
    $branch = Choose-Branch
    if (-not $branch) { Fail 'No branch selected.' }
    Resolve-Engine

    $pluginsDir = Join-Path $script:ProjectDir 'Plugins'
    New-Item -ItemType Directory -Force -Path $pluginsDir | Out-Null

    Write-Say ''
    Write-Bold 'Installing'
    Write-Say "  repository: $($script:RepoUrl)"
    Write-Say "  branch:     $branch"
    Write-Say "  target:     $target"

    & git clone --branch $branch --recurse-submodules $script:RepoUrl $target
    if ($LASTEXITCODE -ne 0) {
        Write-Warn 'Clone with submodules failed; retrying submodule initialisation separately.'
        if (Test-Path $target) { Remove-Item -LiteralPath $target -Recurse -Force }
        & git clone --branch $branch $script:RepoUrl $target
        if ($LASTEXITCODE -ne 0) { Fail 'git clone failed.' }
        & git -C $target submodule update --init --recursive
        if ($LASTEXITCODE -ne 0) { Fail 'Submodule init failed.' }
    }
    Write-Ok "Cloned into $target"

    $script:RepoRoot = $target
    Set-Config 'engine' $script:EnginePath
    Set-Config 'repo' $script:RepoUrl
    Set-Config 'branch' $branch

    Setup-Env
    $patchCode = Invoke-CompatibilityPatch
    if ($patchCode -ne 0) {
        Write-Warn "The compatibility patch step did not complete (exit $patchCode)."
    }

    if (Ask-Yn 'Generate IDE project files now?' 'y') { Invoke-GenerateProjectFiles }
    if (Ask-Yn 'Build the editor target now?' 'n') { Invoke-Rebuild }

    Write-Say ''
    Write-Ok 'Installation complete.'
    Write-Say "Open the project: $($script:UProject)"
}

function Invoke-Update {
    param([string]$RepoPath)

    Resolve-Project

    if (-not $RepoPath) {
        $RepoPath = Get-InstalledRepo
        if (-not $RepoPath) {
            Fail "No installation found at $(Get-TargetPath). Run Install first."
        }
    }
    if (-not (Test-GitRepo $RepoPath)) { Fail "Not a git checkout: $RepoPath" }
    $script:RepoRoot = $RepoPath

    if (-not (Resolve-Repo)) { Write-Warn 'Could not contact the remote; using locally known branches.' }
    Resolve-Engine

    $current = (& git -C $RepoPath rev-parse --abbrev-ref HEAD 2>$null | Select-Object -First 1)
    $switch = $false
    $targetBranch = $null

    if ($Branch) {
        $targetBranch = $Branch
        $switch = $true
    } elseif ($Yes -and $current) {
        $targetBranch = $current
    } elseif ($current -and (Ask-Yn "Update '$current' from origin?" 'y')) {
        $targetBranch = $current
    } else {
        $targetBranch = Choose-Branch
        if (-not $targetBranch) { Fail 'No branch selected.' }
        $switch = $true
    }
    if ($current -and $targetBranch -eq $current) { $switch = $false }

    $dirty = @(& git -C $RepoPath status --porcelain --ignore-submodules=all 2>$null)
    if ($dirty.Count -gt 0) {
        Write-Say ''
        Write-Bold "Local changes in $RepoPath"
        $dirty | ForEach-Object { Write-Say "  $_" }
        if (Ask-Yn 'Stash them and continue?' 'y') {
            & git -C $RepoPath stash push -u -m ("mrsv-installer " + (Get-Date -Format 'yyyyMMdd-HHmmss'))
            if ($LASTEXITCODE -ne 0) { Fail 'git stash failed.' }
        } elseif (Ask-Yn 'Discard local changes?' 'n') {
            & git -C $RepoPath checkout -- .
            if ($LASTEXITCODE -ne 0) { Fail 'git checkout failed.' }
        } else {
            Fail 'Aborted; the working tree has local changes.'
        }
    }

    Write-Say ''
    Write-Bold 'Updating'
    Write-Say "  repository: $RepoPath"
    Write-Say "  branch:     $targetBranch"

    & git -C $RepoPath fetch --all --prune --tags
    if ($LASTEXITCODE -ne 0) { Fail 'git fetch failed.' }

    if ($switch) {
        & git -C $RepoPath checkout -B $targetBranch "origin/$targetBranch"
        if ($LASTEXITCODE -ne 0) { Fail "Could not check out origin/$targetBranch." }
    } else {
        & git -C $RepoPath merge --ff-only "origin/$targetBranch"
        if ($LASTEXITCODE -ne 0) {
            if (Ask-Yn "Local branch has diverged. Reset to origin/$targetBranch?" 'n') {
                & git -C $RepoPath reset --hard "origin/$targetBranch"
                if ($LASTEXITCODE -ne 0) { Fail 'git reset failed.' }
            } else {
                Fail 'Update aborted.'
            }
        }
    }

    Write-Say 'Re-syncing submodules...'
    & git -C $RepoPath submodule sync --recursive
    if ($LASTEXITCODE -ne 0) { Write-Warn 'submodule sync reported an error.' }
    & git -C $RepoPath submodule foreach --recursive 'git reset --hard --quiet'
    if ($LASTEXITCODE -ne 0) { Write-Warn 'submodule reset reported an error.' }
    & git -C $RepoPath submodule update --init --recursive
    if ($LASTEXITCODE -ne 0) { Fail 'Submodule update failed.' }

    Set-Config 'branch' $targetBranch
    $patchCode = Invoke-CompatibilityPatch
    if ($patchCode -ne 0) {
        Write-Warn "The compatibility patch step did not complete (exit $patchCode)."
    }

    if (Ask-Yn 'Rebuild the editor target now?' 'n') { Invoke-Rebuild }

    Write-Say ''
    Write-Ok 'Update complete.'
}

function Invoke-Rebuild {
    Resolve-Project
    Resolve-Engine

    if (Get-Process -Name 'UnrealEditor' -ErrorAction SilentlyContinue) {
        Fail 'Unreal Editor is running. Close it and run Rebuild again.'
    }

    # If the plugin submodules were updated outside the installer, the
    # compatibility patches may be missing. Detect and offer to apply them.
    if (-not $script:RepoRoot) { $script:RepoRoot = Get-InstalledRepo }
    if (-not $NoPatch -and $script:RepoRoot) {
        $patchScript = Join-Path $script:RepoRoot 'scripts\patch-modio.py'
        if ((Test-Path $patchScript) -and (Find-Python)) {
            $checkArgs = @()
            $checkArgs += $script:PythonArgs
            $checkArgs += @($patchScript, '--project', $script:UProject, '--check')
            & $script:PythonCmd @checkArgs *> $null
            if ($LASTEXITCODE -ne 0) {
                Write-Warn 'The Modio/ModioUGC compatibility patches are not applied.'
                if (Ask-Yn 'Apply them before building?' 'y') {
                    $applyArgs = @()
                    $applyArgs += $script:PythonArgs
                    $applyArgs += @($patchScript, '--project', $script:UProject)
                    & $script:PythonCmd @applyArgs
                    if ($LASTEXITCODE -ne 0) { Fail 'Compatibility patch failed.' }
                }
            }
        }
    }

    $name = [System.IO.Path]::GetFileNameWithoutExtension($script:UProject)
    $logDir = Join-Path $script:ProjectDir 'Saved\Logs'
    New-Item -ItemType Directory -Force -Path $logDir | Out-Null
    $log = Join-Path $logDir ("ArtistPlugin-build-{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))

    $env:MODIO_DEVELOPMENT_MODE = '1'

    $buildBat = Join-Path $script:EnginePath 'Engine\Build\BatchFiles\Build.bat'
    if (-not (Test-Path $buildBat)) { Fail "Build.bat not found: $buildBat" }

    Write-Say ''
    Write-Bold "Building ${name}Editor"
    Write-Say "  engine:  $($script:EnginePath)"
    Write-Say "  project: $($script:UProject)"
    Write-Say "  log:     $log"
    Write-Say ''

    & $buildBat "${name}Editor" Win64 Development "-Project=$($script:UProject)" -WaitMutex -NoHotReload -Progress 2>&1 | Tee-Object -FilePath $log
    $code = $LASTEXITCODE

    if ($code -ne 0) { Fail "Build failed (exit $code). See $log" }

    if (-not (Select-String -LiteralPath $log -Pattern 'MRSVSpaceArtistPlugin|MRSVSpaceEditorPlugin' -Quiet)) {
        Write-Warn 'Build succeeded, but the plugin is not mentioned in the log.'
        Write-Warn "Check that $($script:UProject) enables MRSVSpaceArtistPlugin."
    }

    Write-Say ''
    Write-Ok 'Build complete.'
    Write-Say "Log: $log"
}

# ---------------------------------------------------------------------------
# Menu / usage
# ---------------------------------------------------------------------------
function Show-Menu {
    $target = Get-TargetPath
    Write-Say ''
    Write-Bold 'MRSV*Space Artist Plugin'
    Write-Say "  project: $($script:ProjectDir)"
    if (Test-GitRepo $target) {
        Write-Say "  status:  installed at $target"
    } else {
        Write-Say '  status:  not installed in this project'
    }
    Write-Say ''
    Write-Say '  1) Install'
    Write-Say '  2) Update'
    Write-Say '  3) Rebuild'
    Write-Say '  q) Quit'
    $choice = Ask-Value 'Select an option' '1'
    switch ($choice) {
        '1' { $script:Action = 'install' }
        'install' { $script:Action = 'install' }
        '2' { $script:Action = 'update' }
        'update' { $script:Action = 'update' }
        '3' { $script:Action = 'rebuild' }
        'rebuild' { $script:Action = 'rebuild' }
        { $_ -in @('q', 'Q', 'quit') } { exit 0 }
        default { Fail "Invalid option: $choice" }
    }
}

function Show-Usage {
    Write-Say 'MRSV*Space Artist Plugin installer / updater / rebuilder'
    Write-Say ''
    Write-Say 'Usage: install.ps1 [-Action install|update|rebuild] [options]'
    Write-Say ''
    Write-Say '  -Action <name>   install, update or rebuild (omit for the menu)'
    Write-Say '  -Project <path>  Unreal project directory or .uproject file'
    Write-Say '  -Engine <path>   Unreal Engine root folder (contains Engine\)'
    Write-Say '  -Branch <name>   plugin branch (default: development)'
    Write-Say '  -Repo <url>      plugin repository URL'
    Write-Say '  -Yes             accept defaults, never prompt (CI)'
    Write-Say '  -NoPatch         skip the Modio/ModioUGC compatibility patch'
    Write-Say '  -NoColor         disable coloured output'
    Write-Say '  -Help            show this help'
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
if ($Help) { Show-Usage; exit 0 }

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    Fail 'git is required but was not found in PATH.'
}

Write-Say ''
Write-Bold 'MRSV*Space Artist Plugin'

if (-not $Action) {
    Resolve-Project
    Show-Menu
}

switch ($Action) {
    'install' { Invoke-Install }
    'update' { Invoke-Update }
    'rebuild' { Invoke-Rebuild }
    default { Show-Usage; exit 1 }
}
