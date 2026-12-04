param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$')]
    [string]$Name,
    [string]$Executable,
    [switch]$Close,
    [string]$BuildDir = (Join-Path $env:LOCALAPPDATA 'WispTermBuild')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Set-PreviewIcon([string]$Source, [string]$Exe) {
    Add-Type -AssemblyName System.Drawing
    $sourceIcon = [Drawing.Icon]::ExtractAssociatedIcon($Source)
    $bitmap = New-Object Drawing.Bitmap 48, 48
    $graphics = [Drawing.Graphics]::FromImage($bitmap)
    $amber = New-Object Drawing.SolidBrush ([Drawing.Color]::FromArgb(255, 255, 176, 56))
    $font = New-Object Drawing.Font 'Segoe UI', 10, ([Drawing.FontStyle]::Bold)
    $png = New-Object IO.MemoryStream
    try {
        $graphics.SmoothingMode = [Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $graphics.DrawIcon($sourceIcon, (New-Object Drawing.Rectangle 0, 0, 43, 43))
        $graphics.FillEllipse($amber, 25, 25, 23, 23)
        $graphics.DrawString('P', $font, [Drawing.Brushes]::Black, [single]30, [single]27)
        $bitmap.Save($png, [Drawing.Imaging.ImageFormat]::Png)

        [WispTermPreviewWindows]::Apply($Exe, $png.ToArray(), 48)
    } finally {
        $png.Dispose()
        $font.Dispose()
        $amber.Dispose()
        $graphics.Dispose()
        $bitmap.Dispose()
        $sourceIcon.Dispose()
    }
}

function Copy-PreviewConsoleHost([string]$InstallExe, [string]$Bin) {
    if (!(Test-Path -LiteralPath $InstallExe -PathType Leaf)) { return }
    $pair = @('conpty.dll', 'OpenConsole.exe')
    foreach ($file in $pair) {
        # Keep packaged inputs intact. Never mix files from different hosts.
        if (Test-Path -LiteralPath (Join-Path $Bin $file)) { return }
    }

    $installDir = Split-Path -Parent $InstallExe
    foreach ($file in $pair) {
        if (!(Test-Path -LiteralPath (Join-Path $installDir $file) -PathType Leaf)) { return }
    }
    foreach ($file in $pair) {
        Copy-Item -LiteralPath (Join-Path $installDir $file) -Destination $Bin
    }
}

$root = Join-Path ([IO.Path]::GetFullPath($BuildDir)) "previews\$Name"
$data = Join-Path $root 'appdata'
$statePath = Join-Path $root 'window.json'
$bin = Join-Path $root 'bin'
$previewExe = Join-Path $bin 'wispterm-preview.exe'
$label = $Name + ' | WispTerm Preview'
$shell = New-Object -ComObject WScript.Shell
$installedLink = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\WispTerm.lnk'
$installedExe = if (Test-Path -LiteralPath $installedLink) { $shell.CreateShortcut($installedLink).TargetPath }
$defaultInstall = Join-Path $env:LOCALAPPDATA 'Programs\WispTerm\wispterm.exe'
# Serialize opens and post-merge close for the same preview.
$mutex = New-Object Threading.Mutex $false, "Local\WispTermPreview-$Name"
$locked = $false
try {
    try { $locked = $mutex.WaitOne(10000) }
    catch [Threading.AbandonedMutexException] { $locked = $true }
    if (!$locked) { throw "Preview $Name is already being opened or closed." }

    $record = $null
    $preview = $null
    if (Test-Path -LiteralPath $statePath -PathType Leaf) {
        $record = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
        if ($record.ProcessId) {
            $running = Get-Process -Id $record.ProcessId -ErrorAction SilentlyContinue
            if ($running -and $running.Path -ieq $record.Executable) { $preview = $running }
        }
    }

    if ($Close) {
        if ($preview -and !$preview.HasExited) {
            if ($preview.Path -iin @($installedExe, $defaultInstall)) {
                throw 'Refusing to close the installed WispTerm as a preview.'
            }
            if (!$preview.CloseMainWindow() -or !$preview.WaitForExit(5000)) {
                if (!$preview.HasExited) { $preview.Kill() }
                $preview.WaitForExit()
            }
        }
        if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
        return
    }

    if (!$Executable -and $record) { $Executable = $record.Source }
    if (!$Executable) { throw 'Pass the isolated preview build with -Executable.' }
    $Executable = (Get-Item -LiteralPath $Executable).FullName
    if ($Executable -iin @($installedExe, $defaultInstall)) {
        throw 'Use a preview build outside the installed WispTerm directory.'
    }
    if ($preview -and $record.Source -ine $Executable) {
        throw "Preview $Name already uses a different source build."
    }

    if (!('WispTermPreviewWindows' -as [type])) {
        Add-Type -Path (Join-Path $PSScriptRoot 'preview-native.cs')
    }
    $launching = !$preview -or $preview.HasExited
    if ($launching) {
        . (Join-Path $PSScriptRoot 'preview-profile.ps1')
        if (Test-Path -LiteralPath $bin) { Remove-Item -LiteralPath $bin -Recurse -Force }
        $configDir = Join-Path $data 'wispterm'
        $config = Join-Path $configDir 'config'
        if (!(Test-Path -LiteralPath $config)) {
            $installedProfile = Join-Path $env:APPDATA 'wispterm'
            $installedConfig = Join-Path $installedProfile 'config'
            if ($installedExe) {
                $portable = Join-Path (Split-Path -Parent $installedExe) 'wispterm.conf'
                if (Test-Path -LiteralPath $portable -PathType Leaf) { $installedConfig = $portable }
            }
            Initialize-PreviewProfile $installedProfile $installedConfig $configDir
        }
        Copy-Item -LiteralPath (Split-Path -Parent $Executable) -Destination $bin -Recurse
        $install = if ($installedExe -and (Test-Path -LiteralPath $installedExe -PathType Leaf)) { $installedExe } else { $defaultInstall }
        Copy-PreviewConsoleHost $install $bin
        $copiedExe = Join-Path $bin (Split-Path -Leaf $Executable)
        Set-PreviewIcon $Executable $copiedExe
        Rename-Item -LiteralPath $copiedExe -NewName (Split-Path -Leaf $previewExe)
        $previousAppData = $env:APPDATA
        try {
            $env:APPDATA = $data
            $previewId = [WispTermPreviewWindows]::StartMinimized($previewExe, $config, $bin)
            $preview = Get-Process -Id $previewId
        } finally { $env:APPDATA = $previousAppData }
        @{
            ProcessId = $preview.Id
            Executable = $previewExe
            Source = $Executable
        } | ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding UTF8
    }

    if ($preview.Path -ine $previewExe) { throw "Unexpected executable for preview $Name." }
    $window = [IntPtr]::Zero
    for ($i = 0; $i -lt 40 -and !$preview.HasExited; $i++) {
        $window = [WispTermPreviewWindows]::FindPreviewWindow($preview.Id, !$launching)
        if ($window -ne [IntPtr]::Zero) { break }
        Start-Sleep -Milliseconds 100
    }
    if ($window -eq [IntPtr]::Zero) { throw "Preview $Name did not open a window." }
    if ($launching) { Set-PreviewSavedWindowSize $window (Join-Path $configDir 'state') }
    [WispTermPreviewWindows]::ApplyTaskbarLabel($window, $label)
    Write-Host "$label (PID $($preview.Id))"
    Write-Host $previewExe
} finally {
    if ($locked) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
