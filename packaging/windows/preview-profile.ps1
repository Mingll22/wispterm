function ConvertTo-PreviewLayout($Node) {
    $split = $Node.PSObject.Properties['split']
    if ($split) {
        return @{ split = @{
            layout = $split.Value.layout
            ratio = $split.Value.ratio
            left = ConvertTo-PreviewLayout $split.Value.left
            right = ConvertTo-PreviewLayout $split.Value.right
        } }
    }

    $leaf = $Node.leaf
    $preview = $leaf.PSObject.Properties['preview']
    if ($preview -and $preview.Value) {
        $source = $preview.Value.PSObject.Properties['source']
        if (!$source -or ($source.Value -is [string] -and $source.Value -in @('local', 'wsl'))) {
            return @{ leaf = @{ kind = 'preview'; preview = $preview.Value } }
        }
    }

    # Reopen the pane as a fresh shell in its saved directory. Commands, AI
    # resume paths and remote connections belong to the original workspace.
    $surface = $leaf.PSObject.Properties['surface']
    $local = if ($surface -and $surface.Value) { $surface.Value.PSObject.Properties['local_shell'] }
    $cwd = if ($local -and $local.Value) { $local.Value.PSObject.Properties['cwd'] }
    $shell = @{}
    if ($cwd -and $cwd.Value) { $shell.cwd = $cwd.Value }
    return @{ leaf = @{ kind = 'terminal'; surface = @{ local_shell = $shell } } }
}

function Initialize-PreviewProfile([string]$SourceDir, [string]$SourceConfig, [string]$Destination) {
    $utf8 = New-Object Text.UTF8Encoding $false
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null

    $themeSource = Join-Path $SourceDir 'themes'
    if (Test-Path -LiteralPath $themeSource -PathType Container) {
        $themeDestination = Join-Path $Destination 'themes'
        New-Item -ItemType Directory -Path $themeDestination -Force | Out-Null
        Get-ChildItem -LiteralPath $themeSource -Force |
            Copy-Item -Destination $themeDestination -Recurse -Force
    }
    $stateSource = Join-Path $SourceDir 'state'
    if (Test-Path -LiteralPath $stateSource -PathType Leaf) {
        Copy-Item -LiteralPath $stateSource -Destination (Join-Path $Destination 'state') -Force
    }

    $layoutSaved = $false
    $sessionSource = Join-Path $SourceDir 'session.json'
    if (Test-Path -LiteralPath $sessionSource -PathType Leaf) {
        try {
            $saved = Get-Content -LiteralPath $sessionSource -Raw -Encoding UTF8 | ConvertFrom-Json
            $session = @{ tabs = @() }
            foreach ($name in @('version', 'active_tab')) {
                $property = $saved.PSObject.Properties[$name]
                if ($property) { $session[$name] = $property.Value }
            }
            $session.tabs = @(foreach ($oldTab in $saved.tabs) {
                $tab = @{ tree = ConvertTo-PreviewLayout $oldTab.tree }
                foreach ($name in @('title_override', 'focused_leaf', 'zoomed_leaf')) {
                    $property = $oldTab.PSObject.Properties[$name]
                    if ($property) { $tab[$name] = $property.Value }
                }
                $tab
            })
            if ($session.tabs.Count -gt 0) {
                [IO.File]::WriteAllText((Join-Path $Destination 'session.json'),
                    ($session | ConvertTo-Json -Depth 100 -Compress), $utf8)
                $layoutSaved = $true
            }
        } catch {
            Write-Warning 'The saved workspace could not be read. The preview will start from its configured shell.'
        }
    }

    # Let WispTerm resolve includes relative to the original file. The preview's
    # main config stays under its own AppData and receives all Settings edits.
    $config = @()
    if (Test-Path -LiteralPath $SourceConfig -PathType Leaf) {
        $config += 'config-file = "' + $SourceConfig + '"'
    }
    if ($layoutSaved) {
        # Builds that treat the configured working directory as a startup
        # override otherwise skip the layout. Each restored pane has its cwd.
        $config += 'working-directory = ""'
        $config += 'restore-tabs-on-startup = true'
    }
    $config += @(
        'auto-update = off'
        'remote-enabled = false'
        'lan-stream-enabled = false'
        'feishu-enabled = false'
        'weixin-direct-enabled = false'
        'agent-control-enabled = false'
        'memory-digest-enabled = false'
    )
    [IO.File]::WriteAllLines((Join-Path $Destination 'config'), [string[]]$config, $utf8)
}

function Set-PreviewSavedWindowSize($Process, [string]$StatePath) {
    if (!(Test-Path -LiteralPath $StatePath -PathType Leaf)) { return }
    $width = 0
    $height = 0
    foreach ($line in Get-Content -LiteralPath $StatePath) {
        if ($line -cmatch '^window-width\s*=\s*(\d{1,5})\s*$') { $width = [int]$Matches[1] }
        if ($line -cmatch '^window-height\s*=\s*(\d{1,5})\s*$') { $height = [int]$Matches[1] }
    }
    if (!$width -or !$height) { return }
    $window = [IntPtr]::Zero
    for ($i = 0; $i -lt 40 -and !$Process.HasExited; $i++) {
        $window = [WispTermPreviewWindows]::FindPreviewWindow($Process.Id)
        if ($window -ne [IntPtr]::Zero) { break }
        Start-Sleep -Milliseconds 100
    }
    if ($window -eq [IntPtr]::Zero) {
        Write-Warning 'The preview window did not become available to apply its saved size.'
        return
    }
    [WispTermPreviewWindows]::ApplySavedSize($window, $width, $height)
}
