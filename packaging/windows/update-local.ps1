param(
    [string]$Repository = 'https://github.com/Mingll22/wispterm.git',
    [string]$BuildDir = (Join-Path $env:LOCALAPPDATA 'WispTermBuild'),
    [string]$ZigExe,
    [string[]]$PreviewName
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Invoke-Git {
    & git.exe @args
    if ($LASTEXITCODE -ne 0) { throw "git $($args[0]) failed ($LASTEXITCODE)." }
}

function Install-LocalPackage([string]$Stage, [string]$Install, [string]$ExpectedHash, [string]$Version) {
    $stagedExe = Get-Item -LiteralPath (Join-Path $Stage 'wispterm.exe')
    $files = @(Get-ChildItem -LiteralPath $Stage -Recurse -File |
        Where-Object { $_.FullName -ine $stagedExe.FullName })
    # Put the main executable in place only after its supporting files.
    $files += $stagedExe
    $changes = New-Object 'Collections.Generic.List[object]'
    try {
        foreach ($file in $files) {
            $relative = $file.FullName.Substring($Stage.Length + 1)
            $target = Join-Path $Install $relative
            New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
            $change = @{ Source = $file.FullName; Target = $target; Aside = $null; Placed = $false }
            if (Test-Path -LiteralPath $target -PathType Leaf) {
                # Use the desktop updater's aside naming so startup can clean it.
                $aside = "$target.wispterm-old"
                for ($suffix = 2; Test-Path -LiteralPath $aside; $suffix++) {
                    $aside = "$target.wispterm-old-$suffix"
                }
                Move-Item -LiteralPath $target -Destination $aside
                $change.Aside = $aside
            }
            $changes.Add($change)
            Move-Item -LiteralPath $file.FullName -Destination $target
            $change.Placed = $true
        }
        $installedExe = Join-Path $Install 'wispterm.exe'
        if ((Get-FileHash -LiteralPath $installedExe).Hash -cne $ExpectedHash) {
            throw "Installed executable differs from the package: $installedExe"
        }
        if ((Get-Content -LiteralPath (Join-Path $Install 'version.txt') -Raw).Trim() -cne $Version) {
            throw "Installed version file does not match $Version."
        }
    } catch {
        for ($i = $changes.Count - 1; $i -ge 0; $i--) {
            $change = $changes[$i]
            try {
                if ($change.Placed) { Move-Item -LiteralPath $change.Target -Destination $change.Source }
                if ($change.Aside) { Move-Item -LiteralPath $change.Aside -Destination $change.Target }
            } catch {
                Write-Warning "Could not restore $($change.Target): $_"
            }
        }
        throw
    }
}

$BuildDir = [IO.Path]::GetFullPath($BuildDir)
$source = Join-Path $BuildDir 'source'
New-Item -ItemType Directory -Path $BuildDir -Force | Out-Null
$lock = [IO.File]::Open((Join-Path $BuildDir 'update.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
try {
    $lnk = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\WispTerm.lnk'
    if (!(Test-Path -LiteralPath $lnk -PathType Leaf)) { throw "WispTerm shortcut not found: $lnk" }
    $shell = New-Object -ComObject WScript.Shell
    $installedExe = $shell.CreateShortcut($lnk).TargetPath
    if ([IO.Path]::GetFileName($installedExe) -ine 'wispterm.exe' -or
        !(Test-Path -LiteralPath $installedExe -PathType Leaf)) {
        throw "WispTerm shortcut has no installed executable: $installedExe"
    }
    $install = Split-Path -Parent $installedExe

    if (!(Test-Path -LiteralPath (Join-Path $source '.git'))) {
        Invoke-Git clone -c core.autocrlf=false --single-branch --branch dev --depth 1 --no-tags $Repository $source
    }
    $remote = Invoke-Git -C $source remote get-url origin
    if ($remote -cne $Repository) { throw "Unexpected repository in $source : $remote" }
    if (Invoke-Git -C $source status --porcelain --untracked-files=no) {
        throw "The managed build checkout contains local edits: $source"
    }
    Invoke-Git -C $source fetch --no-tags --depth 1 origin dev
    $revision = Invoke-Git -C $source rev-parse FETCH_HEAD
    Invoke-Git -C $source checkout --detach $revision

    foreach ($name in $PreviewName) {
        & (Join-Path $source 'packaging\windows\preview-local.ps1') -Name $name -BuildDir $BuildDir -Close
    }

    $manifest = Get-Content -LiteralPath (Join-Path $source 'build.zig.zon') -Raw
    if ($manifest -notmatch '\.minimum_zig_version\s*=\s*"([^"]+)"') { throw 'Cannot read the required Zig version.' }
    $zigVersion = $Matches[1]
    if ($manifest -notmatch '\.version\s*=\s*"([^"]+)"') { throw 'Cannot read the desktop version.' }
    $version = "$($Matches[1])+dev.$($revision.Substring(0, 12))"
    if (!$ZigExe) {
        $ZigExe = Join-Path $BuildDir "toolchain\zig-x86_64-windows-$zigVersion\zig.exe"
        if (!(Test-Path -LiteralPath $ZigExe -PathType Leaf)) {
            $zigOnPath = Get-Command zig.exe -ErrorAction SilentlyContinue
            if (!$zigOnPath) { throw "Install Zig $zigVersion or pass -ZigExe." }
            $ZigExe = $zigOnPath.Source
        }
    }
    $ZigExe = (Get-Item -LiteralPath $ZigExe).FullName
    $actualZig = & $ZigExe version
    if ($LASTEXITCODE -ne 0 -or $actualZig -cne $zigVersion) {
        throw "Expected Zig $zigVersion; got $actualZig."
    }

    $env:PATH = "$(Split-Path -Parent $ZigExe);$env:PATH"
    $env:ZIG_GLOBAL_CACHE_DIR = Join-Path $BuildDir 'zig-cache'
    & (Join-Path $source 'packaging\windows\package.ps1') -Version $version -SkipOpenGLBundle -SkipCompatBundle
    $package = Join-Path $source 'zig-out\dist\portable'
    $expectedHash = (Get-FileHash -LiteralPath (Join-Path $package 'wispterm.exe')).Hash

    $staging = Join-Path $install ('.update-local-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $staging -Force | Out-Null
    try {
        Get-ChildItem -LiteralPath $package -Force | Copy-Item -Destination $staging -Recurse
        Install-LocalPackage $staging $install $expectedHash $version
    } finally { Remove-Item -LiteralPath $staging -Recurse -Force }
    Write-Host "Installed $version at $installedExe. Running windows keep their current version until next launch."
} finally { $lock.Dispose() }
