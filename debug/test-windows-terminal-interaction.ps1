param(
    [Parameter(Mandatory = $true)]
    [string]$ExePath,
    [string]$OutDir = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$ExePath = (Get-Item -LiteralPath $ExePath).FullName
if (!$OutDir) {
    $OutDir = Join-Path $PSScriptRoot ("..\zig-out\terminal-interaction-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
}
$OutDir = [IO.Path]::GetFullPath($OutDir)
if (Test-Path -LiteralPath $OutDir) { throw "Choose a new output directory." }

Add-Type -Path (Join-Path $PSScriptRoot "..\packaging\windows\preview-native.cs")
Add-Type -AssemblyName System.Drawing
Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class TerminalInteractionNative {
    [StructLayout(LayoutKind.Sequential)]
    public struct Point { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)]
    public struct Rect { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr window, int mode);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr window);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
    [DllImport("user32.dll")] public static extern bool PostThreadMessage(uint thread, uint message, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr window, out Rect rect);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr window, out Rect rect);
    [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr window, ref Point point);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr window, IntPtr after, int x, int y, int width, int height, uint flags);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr window, uint message, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr window, IntPtr hdc, uint flags);
    public static IntPtr PointParam(int x, int y) { return (IntPtr)((x & 0xffff) | ((y & 0xffff) << 16)); }
}
"@

$profileDir = Join-Path $OutDir "profile"
$configDir = Join-Path $profileDir "wispterm"
$config = Join-Path $configDir "config"
$discovery = Join-Path $configDir "agent-control.json"
New-Item -ItemType Directory -Path $configDir | Out-Null
@"
shell = cmd
working-directory = $OutDir
restore-tabs-on-startup = true
agent-control-enabled = true
auto-update = off
confirm-close-running-program = false
wispterm-debug-render = true
"@ | Set-Content -LiteralPath $config -Encoding UTF8
"last-seen-version = 1.47.2`nai-setup-prompted = 1" |
    Set-Content -LiteralPath (Join-Path $configDir "state") -Encoding ASCII

function Wait-For([string]$Description, [scriptblock]$Read) {
    $until = [DateTime]::UtcNow.AddSeconds(15)
    do {
        $value = & $Read
        if ($null -ne $value -and $value -ne $false) { return $value }
        Start-Sleep -Milliseconds 120
    } while ([DateTime]::UtcNow -lt $until)
    throw "Timed out waiting for $Description."
}

function Read-Control([hashtable]$Command) {
    $info = Get-Content -LiteralPath $discovery -Raw | ConvertFrom-Json
    $Command.token = $info.token
    $connection = [Net.Sockets.TcpClient]::new()
    try {
        $connection.Connect("127.0.0.1", [int]$info.port)
        $connection.ReceiveTimeout = 2500
        $stream = $connection.GetStream()
        $bytes = [Text.Encoding]::UTF8.GetBytes(($Command | ConvertTo-Json -Compress) + "`n")
        $stream.Write($bytes, 0, $bytes.Length)
        $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8)
        $reply = $reader.ReadLine() | ConvertFrom-Json
        if (!$reply.ok) { throw "Control command $($Command.cmd) failed: $($reply.error)." }
        $result = $reply.PSObject.Properties["result"]
        if ($result) { return $result.Value }
    } finally {
        $connection.Dispose()
    }
}

function Start-SmokeWindow() {
    $oldAppData = $env:APPDATA
    try {
        $env:APPDATA = $profileDir
        $processId = [WispTermPreviewWindows]::StartMinimized($ExePath, $config, $OutDir)
    } finally {
        $env:APPDATA = $oldAppData
    }
    $script:smokeProcess = Get-Process -Id $processId
    $script:window = Wait-For "the test window" {
        $handle = [WispTermPreviewWindows]::FindPreviewWindow($processId)
        if ($handle -ne [IntPtr]::Zero) { $handle }
    }
    Wait-For "the minimized test window and its first pane" {
        [TerminalInteractionNative]::IsIconic($window) -and @(Active-Panes).Count -gt 0
    } | Out-Null
    # Keep the initial size restoration in the minimized state.
    [TerminalInteractionNative]::ShowWindowAsync($window, 4) | Out-Null
    Wait-For "the visible test window" { ![TerminalInteractionNative]::IsIconic($window) } | Out-Null
}

function Send-WindowMessage([uint32]$Message, [int]$WParam, [IntPtr]$LParam = [IntPtr]::Zero) {
    if (![TerminalInteractionNative]::PostMessage($window, $Message, [IntPtr]$WParam, $LParam)) {
        throw "Could not post message $Message to the test window."
    }
}

function Close-SmokeWindow {
    Send-WindowMessage 0x0010 0
    Start-Sleep -Milliseconds 300
    if (!$smokeProcess.HasExited) { Send-WindowMessage 0x0100 13 }
    if (!$smokeProcess.WaitForExit(10000)) { throw "The test window did not close normally." }
}

function Active-Panes {
    try { $snapshot = Read-Control @{ cmd = "panes" } } catch { return }
    if ($snapshot.tabs.Count -gt $snapshot.activeTab) {
        $snapshot.tabs[$snapshot.activeTab].surfaces | Sort-Object x
    }
}

function Capture-Frame([string]$Name) {
    $rect = New-Object TerminalInteractionNative+Rect
    [TerminalInteractionNative]::GetWindowRect($window, [ref]$rect) | Out-Null
    $bitmap = [Drawing.Bitmap]::new($rect.Right - $rect.Left, $rect.Bottom - $rect.Top)
    $graphics = [Drawing.Graphics]::FromImage($bitmap)
    try {
        $dc = $graphics.GetHdc()
        try {
            if (![TerminalInteractionNative]::PrintWindow($window, $dc, 2)) { throw "Could not capture $Name." }
        } finally {
            $graphics.ReleaseHdc($dc)
        }
        $bitmap.Save((Join-Path $OutDir "$Name.png"))
        $samples = [Collections.Generic.HashSet[int]]::new()
        for ($y = 70; $y -lt $bitmap.Height - 45; $y += 5) {
            for ($x = 55; $x -lt $bitmap.Width - 45; $x += 5) {
                [void]$samples.Add($bitmap.GetPixel($x, $y).ToArgb())
            }
        }
        if ($samples.Count -lt 3) { throw "Frame $Name has no visible terminal content." }
    } finally {
        $graphics.Dispose()
        $bitmap.Dispose()
    }
}

$smokeProcess = $null
$window = [IntPtr]::Zero
$dpi = [TerminalInteractionNative]::SetThreadDpiAwarenessContext([IntPtr](-4))
try {
    Start-SmokeWindow
    if (![TerminalInteractionNative]::SetWindowPos($window, [IntPtr]::Zero, 50, 60, 1060, 680, 0x14)) {
        throw "Could not size the test window."
    }
    $first = Wait-For "the first pane" { @(Active-Panes) | Select-Object -First 1 }
    $spawn = Read-Control @{ cmd = "spawn"; split = "right"; data = "cmd.exe" }
    Wait-For "the split creation request" {
        try { Read-Control @{ cmd = "spawn-result"; ticket = $spawn.ticket } } catch { Write-Verbose $_ }
    } | Out-Null
    $panes = @(Wait-For "a horizontal split" {
        $list = @(Active-Panes)
        if ($list.Count -eq 2) { $list }
    })
    Read-Control @{
        cmd = "send-text"; id = $first.id
        data = "for /L %i in (1,1,600) do @echo WINDOW-SCROLLBACK-%i`r"
    } | Out-Null
    Wait-For "600 lines of real terminal output" {
        (Read-Control @{ cmd = "get-text"; id = $first.id; recent = 100 }) -match "WINDOW-SCROLLBACK-600"
    } | Out-Null
    Capture-Frame "scroll-bottom"
    $point = New-Object TerminalInteractionNative+Point
    $point.X = 330
    $point.Y = 260
    [TerminalInteractionNative]::ClientToScreen($window, [ref]$point) | Out-Null
    1..18 | ForEach-Object {
        Send-WindowMessage 0x020A (120 -shl 16) ([TerminalInteractionNative]::PointParam($point.X, $point.Y))
    }
    Start-Sleep -Milliseconds 550
    Capture-Frame "scroll-up"
    $bottomFrame = [Drawing.Bitmap]::new((Join-Path $OutDir "scroll-bottom.png"))
    $scrollFrame = [Drawing.Bitmap]::new((Join-Path $OutDir "scroll-up.png"))
    try {
        $changed = 0
        # Compare the text area of the left pane, excluding the titlebar,
        # caret, wheel scrollbar and crop edges.
        for ($y = [int]($bottomFrame.Height * 0.20); $y -lt ($bottomFrame.Height * 0.70); $y += 3) {
            for ($x = [int]($bottomFrame.Width * 0.24); $x -lt ($bottomFrame.Width * 0.56); $x += 3) {
                if ($bottomFrame.GetPixel($x, $y).ToArgb() -ne $scrollFrame.GetPixel($x, $y).ToArgb()) { $changed++ }
            }
        }
        if ($changed -lt 30) { throw "Scrollback text did not move in the captured terminal." }
    } finally {
        $bottomFrame.Dispose()
        $scrollFrame.Dispose()
    }

    if (![TerminalInteractionNative]::SetWindowPos($window, [IntPtr]::Zero, 50, 60, 1280, 760, 0x14)) {
        throw "Could not resize the test window."
    }
    Wait-For "both terminal grids to resize" {
        $current = @(Active-Panes)
        $current.Count -eq 2 -and $current[0].cols -gt $panes[0].cols -and $current[1].cols -gt $panes[1].cols
    } | Out-Null
    Capture-Frame "resized"

    $client = New-Object TerminalInteractionNative+Rect
    [TerminalInteractionNative]::GetClientRect($window, [ref]$client) | Out-Null
    $diagnostics = Join-Path $configDir "render-diagnostic.log"
    $geometry = Get-Content -LiteralPath $diagnostics |
        Where-Object { $_ -match "frame-geometry.+panels_l=([\d.]+) panels_r=([\d.]+)" } | Select-Object -Last 1
    if ($geometry -notmatch "panels_l=([\d.]+) panels_r=([\d.]+)") { throw "Missing terminal geometry." }
    $left = [double]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture)
    $right = [double]::Parse($Matches[2], [Globalization.CultureInfo]::InvariantCulture)
    $divider = [int]($left + ($client.Right - $left - $right) * $panes[0].w)
    $dividerMoved = $false
    foreach ($x in @($divider, ($divider - 3), ($divider + 3), ($divider - 6), ($divider + 6))) {
        Send-WindowMessage 0x0201 1 ([TerminalInteractionNative]::PointParam($x, 230))
        Start-Sleep -Milliseconds 30
        Send-WindowMessage 0x0200 1 ([TerminalInteractionNative]::PointParam($x + 100, 230))
        Start-Sleep -Milliseconds 40
        Send-WindowMessage 0x0202 0 ([TerminalInteractionNative]::PointParam($x + 100, 230))
        $current = @(Active-Panes)
        if ($current.Count -eq 2 -and [Math]::Abs($current[0].w - $panes[0].w) -gt 0.03) {
            $dividerMoved = $true
            break
        }
    }
    if (!$dividerMoved) { throw "Dragging the divider did not change the split ratio." }
    Send-WindowMessage 0x0201 1 ([TerminalInteractionNative]::PointParam($client.Right - 120, 240))
    Send-WindowMessage 0x0202 0 ([TerminalInteractionNative]::PointParam($client.Right - 120, 240))
    $before = @(Wait-For "focus in the right pane" {
        $list = @(Active-Panes)
        if ($list.Count -eq 2 -and $list[1].focused -and [Math]::Abs($list[0].w - $panes[0].w) -gt 0.03) { $list }
    })
    Capture-Frame "divider-dragged"

    $normalClient = New-Object TerminalInteractionNative+Rect
    [TerminalInteractionNative]::GetClientRect($window, [ref]$normalClient) | Out-Null
    [TerminalInteractionNative]::ShowWindowAsync($window, 7) | Out-Null
    Wait-For "the minimized test window" { [TerminalInteractionNative]::IsIconic($window) } | Out-Null
    # A minimized window discards input, including the in-app confirmation key.
    # Stop this isolated UI thread via its normal message-loop exit.
    [uint32]$owner = 0
    $thread = [TerminalInteractionNative]::GetWindowThreadProcessId($window, [ref]$owner)
    if (!$thread -or $owner -ne $smokeProcess.Id -or
        ![TerminalInteractionNative]::PostThreadMessage($thread, 0x0012, [IntPtr]::Zero, [IntPtr]::Zero) -or
        !$smokeProcess.WaitForExit(10000)) {
        throw "Could not exit the minimized test window through its message loop."
    }
    $state = Get-Content -LiteralPath (Join-Path $configDir "state") -Raw
    if ($state -notmatch "(?m)^window-width = $($normalClient.Right)\r?$" -or
        $state -notmatch "(?m)^window-height = $($normalClient.Bottom)\r?$" -or
        $state -match "(?m)^window-[xy] = -32000\r?$") {
        throw "Closing while minimized did not keep the last normal window geometry."
    }
    Start-SmokeWindow
    $after = @(Wait-For "the saved split and its focused pane" {
        $list = @(Active-Panes)
        if ($list.Count -eq 2 -and $list[1].focused) { $list }
    })
    $saved = Get-Content -LiteralPath (Join-Path $configDir "session.json") -Raw | ConvertFrom-Json
    $ratio = $saved.tabs[$saved.active_tab].tree.split.ratio
    if ([Math]::Abs($after[0].w - $ratio) -gt 0.005 -or [Math]::Abs($after[0].w - $before[0].w) -gt 0.005) {
        throw "Split ratio before close $($before[0].w), saved $ratio, after reopening $($after[0].w)."
    }
    $restoredClient = New-Object TerminalInteractionNative+Rect
    [TerminalInteractionNative]::GetClientRect($window, [ref]$restoredClient) | Out-Null
    if ($restoredClient.Right -ne $normalClient.Right -or $restoredClient.Bottom -ne $normalClient.Bottom) {
        throw "Expected $($normalClient.Right)x$($normalClient.Bottom), reopened at $($restoredClient.Right)x$($restoredClient.Bottom)."
    }
    Read-Control @{ cmd = "send-text"; id = $after[0].id; data = "echo REOPENED-LEFT`r" } | Out-Null
    Read-Control @{ cmd = "send-text"; id = $after[1].id; data = "echo REOPENED-RIGHT`r" } | Out-Null
    Wait-For "terminal input after reopening" {
        $leftText = Read-Control @{ cmd = "get-text"; id = $after[0].id; recent = 12 }
        $rightText = Read-Control @{ cmd = "get-text"; id = $after[1].id; recent = 12 }
        $leftText -match "(?m)^REOPENED-LEFT\r?$" -and $rightText -match "(?m)^REOPENED-RIGHT\r?$"
    } | Out-Null
    Capture-Frame "restored"
    [ordered]@{
        minimized_close_restored_size = "$($restoredClient.Right)x$($restoredClient.Bottom)"
        input_after_reopen = "both panes"
        scrollback_lines = 600
        wheel_detents = 18
        scrollback_changed_pixel_samples = $changed
        resize = "both grids grew"
        split_ratio_before_close = $before[0].w
        split_ratio_after_reopen = $after[0].w
        focused_pane = "right"
    } | ConvertTo-Json | Tee-Object -FilePath (Join-Path $OutDir "result.json")
} finally {
    if ($smokeProcess -and !$smokeProcess.HasExited) {
        try {
            if ($window -ne [IntPtr]::Zero) { Close-SmokeWindow }
        } finally {
            if (!$smokeProcess.HasExited) { $smokeProcess.Kill() }
        }
    }
    if ($dpi -ne [IntPtr]::Zero) { [TerminalInteractionNative]::SetThreadDpiAwarenessContext($dpi) | Out-Null }
}
