#requires -Version 5.1
<#
  repro-30.ps1 (v2) - reproducible sweep for the Snipping Tool clipboard-hold defect.

  Flow discovered via computer-use observation (2026-12-12):
    * Win+Shift+S  -> overlay appears; top-level class is "SnipOverlayRootWindow" (full-screen,
                     1920x1080) plus a hidden-ish "XamlWindow"; the app shows NO editor.
    * The capture-mode dropdown (chevron next to the mode icon, at screen-centre) lists:
                     矩形 / 窗口 / 全屏 / 任意多边形
    * Choosing 全屏 captures IMMEDIATELY (no drag): clipboard written within ~1 s and the
      process exits right after. Drag is only a fallback.
    * Esc cancels; process exits immediately, clipboard untouched.

  Therefore each iteration is:
    1. Win+Shift+S (retry once, then fall back to the ms-screenclip: protocol)
    2. wait for the SnipOverlayRootWindow class to exist (exact class match)
    3. click mode chevron -> click 全屏
    4. NON-INVASIVE polling (GetClipboardSequenceNumber + GetOpenClipboardWindow only):
         clipboard sequence change  = the write
         SnippingTool process gone  = the exit
         GetOpenClipboardWindow != 0 = somebody holds the clipboard open
       if the clipboard stays open >= -DumpOnLockSec, a full dump is taken once
    5. fallback: if no write within -WriteTimeoutMs, drag a full-screen rectangle
    6. after the snip: act as a clipboard consumer (enumerate every format, GetClipboardData
       each) to force deferred rendering, and time it
    7. append one JSONL record and print a line

  The probe must never call OpenClipboard during the capture: an earlier version did, which
  blocked the app's write and inflated write latency to ~16 s.

  Usage:
    powershell -STA -NoProfile -ExecutionPolicy Bypass -File repro-30.ps1 -Iterations 30
    powershell -STA -NoProfile -ExecutionPolicy Bypass -File repro-30.ps1 -Iterations 3 -Mode Drag
#>
[CmdletBinding()]
param(
    [int]$Iterations        = 30,
    [ValidateSet('FullScreen','Drag')] [string]$Mode = 'FullScreen',
    [int]$OverlayTimeoutMs  = 8000,
    [int]$WriteTimeoutMs    = 6000,
    [int]$ExitTimeoutMs     = 20000,
    [int]$LockMaxWaitMs     = 300000,
    [int]$DumpOnLockSec     = 5,
    [int]$HistoryFill       = 24,
    [int]$GapMs             = 500,
    [string]$OutDir         = '',
    [string]$Procdump       = ''
)

$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName System.Windows.Forms

# portable defaults (no machine-specific paths in this file)
if ([string]::IsNullOrWhiteSpace($OutDir))   { $OutDir   = Join-Path $env:TEMP 'snip-repro\runs' }
if ([string]::IsNullOrWhiteSpace($Procdump)) { $Procdump = 'procdump64.exe' }   # expects procdump on PATH; pass -Procdump <path> if it lives elsewhere

$stamp  = Get-Date -Format 'yyyyMMdd-HHmmss'
$runDir = Join-Path $OutDir $stamp
New-Item -ItemType Directory -Path $runDir -Force | Out-Null
$jsonl = Join-Path $runDir 'runs.jsonl'
$logf  = Join-Path $runDir 'run.log'

Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public class SnipRepro2 {
    public delegate bool EnumWindowsProc(IntPtr h, IntPtr l);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
    [DllImport("user32.dll", SetLastError=true)] public static extern bool OpenClipboard(IntPtr h);
    [DllImport("user32.dll", SetLastError=true)] public static extern bool CloseClipboard();
    [DllImport("user32.dll")] public static extern IntPtr GetOpenClipboardWindow();
    [DllImport("user32.dll")] public static extern uint GetClipboardSequenceNumber();
    [DllImport("user32.dll")] public static extern uint EnumClipboardFormats(uint f);
    [DllImport("user32.dll")] public static extern IntPtr GetClipboardData(uint f);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClipboardFormatName(uint f, StringBuilder s, int n);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint p);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc cb, IntPtr l);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint f, int dx, int dy, uint d, IntPtr e);
    [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint f, IntPtr e);
    [DllImport("user32.dll")] public static extern int GetSystemMetrics(int i);
    public static string ClassOf(IntPtr h) { var s = new StringBuilder(160); GetClassName(h, s, 160); return s.ToString(); }
}
'@

function Log([string]$msg) {
    $line = '{0} {1}' -f (Get-Date -Format 'HH:mm:ss.fff'), $msg
    Add-Content -LiteralPath $logf -Value $line -Encoding UTF8
    Write-Host $line
}

function Get-SnipProcs { @(Get-Process -Name SnippingTool -ErrorAction SilentlyContinue) }

# Overlay is identified by its window class, which is stable: SnipOverlayRootWindow
function Test-OverlayPresent {
    $procs = Get-SnipProcs
    if ($procs.Count -eq 0) { return $false }
    $ids = @{}
    foreach ($p in $procs) { $ids[[uint32]$p.Id] = $true }
    $script:__found = $false
    $cb = [SnipRepro2+EnumWindowsProc]{
        param($h, $l)
        $procId = 0
        [void][SnipRepro2]::GetWindowThreadProcessId($h, [ref]$procId)
        if ($ids.ContainsKey([uint32]$procId) -and [SnipRepro2]::IsWindowVisible($h)) {
            if ([SnipRepro2]::ClassOf($h) -eq 'SnipOverlayRootWindow') { $script:__found = $true }
        }
        return $true
    }
    [void][SnipRepro2]::EnumWindows($cb, [IntPtr]::Zero)
    return $script:__found
}

function Send-WinShiftS {
    [SnipRepro2]::keybd_event(0x5B, 0, 0, [IntPtr]::Zero)
    [SnipRepro2]::keybd_event(0x10, 0, 0, [IntPtr]::Zero)
    Start-Sleep -Milliseconds 40
    [SnipRepro2]::keybd_event(0x53, 0, 0, [IntPtr]::Zero)
    Start-Sleep -Milliseconds 40
    [SnipRepro2]::keybd_event(0x53, 0, 2, [IntPtr]::Zero)
    [SnipRepro2]::keybd_event(0x10, 0, 2, [IntPtr]::Zero)
    [SnipRepro2]::keybd_event(0x5B, 0, 2, [IntPtr]::Zero)
}

function Send-Esc {
    [SnipRepro2]::keybd_event(0x1B, 0, 0, [IntPtr]::Zero)
    Start-Sleep -Milliseconds 30
    [SnipRepro2]::keybd_event(0x1B, 0, 2, [IntPtr]::Zero)
}

function Invoke-Click([int]$x, [int]$y, [int]$settle = 60) {
    [void][SnipRepro2]::SetCursorPos($x, $y)
    Start-Sleep -Milliseconds $settle
    [SnipRepro2]::mouse_event(0x0002, 0, 0, 0, [IntPtr]::Zero)
    Start-Sleep -Milliseconds 50
    [SnipRepro2]::mouse_event(0x0004, 0, 0, 0, [IntPtr]::Zero)
}

function Invoke-FullScreenDrag([int]$w, [int]$h) {
    $x0 = 3; $y0 = 3; $x1 = $w - 4; $y1 = $h - 4
    [void][SnipRepro2]::SetCursorPos($x0, $y0)
    Start-Sleep -Milliseconds 80
    [SnipRepro2]::mouse_event(0x0002, 0, 0, 0, [IntPtr]::Zero)
    Start-Sleep -Milliseconds 100
    for ($i = 1; $i -le 10; $i++) {
        [void][SnipRepro2]::SetCursorPos([int]($x0 + ($x1 - $x0) * $i / 10), [int]($y0 + ($y1 - $y0) * $i / 10))
        Start-Sleep -Milliseconds 25
    }
    Start-Sleep -Milliseconds 100
    [SnipRepro2]::mouse_event(0x0004, 0, 0, 0, [IntPtr]::Zero)
}

# NON-INVASIVE holder probe: never opens the clipboard
function Get-Holder {
    $h = [SnipRepro2]::GetOpenClipboardWindow()
    if ($h -eq [IntPtr]::Zero) { return $null }
    $procId = 0
    [void][SnipRepro2]::GetWindowThreadProcessId($h, [ref]$procId)
    $name = if ($procId) { (Get-Process -Id $procId -ErrorAction SilentlyContinue).ProcessName } else { '' }
    return [pscustomobject]@{
        HolderPid   = $procId
        HolderName  = $name
        HolderClass = [SnipRepro2]::ClassOf($h)
        HolderHwnd  = ('0x{0:X}' -f [int64]$h)
    }
}

function Get-ConsumerPull {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $res = [ordered]@{ ok = $false; ms = 0; formats = 0; failed = @() }
    if (-not [SnipRepro2]::OpenClipboard([IntPtr]::Zero)) { $res.ms = $sw.ElapsedMilliseconds; return $res }
    try {
        $f = 0
        do {
            $f = [SnipRepro2]::EnumClipboardFormats($f)
            if ($f -ne 0) {
                $nm = New-Object System.Text.StringBuilder 160
                $null = [SnipRepro2]::GetClipboardFormatName($f, $nm, 160)
                $label = $nm.ToString(); if ([string]::IsNullOrEmpty($label)) { $label = "std#$f" }
                $res.formats++
                $swf = [Diagnostics.Stopwatch]::StartNew()
                $d = [SnipRepro2]::GetClipboardData($f)
                $swf.Stop()
                if ($d -eq [IntPtr]::Zero) { $res.failed += ("{0}:{1}ms" -f $label, $swf.ElapsedMilliseconds) }
            }
        } while ($f -ne 0)
        $res.ok = $true
    } finally { [void][SnipRepro2]::CloseClipboard() }
    $sw.Stop(); $res.ms = $sw.ElapsedMilliseconds
    return $res
}

function Invoke-Dump([int]$TargetPid, [string]$Tag) {
    if (-not (Test-Path $Procdump)) { Log '  dump skipped: procdump missing'; return $null }
    $dd = Join-Path $runDir 'dumps'
    New-Item -ItemType Directory -Path $dd -Force | Out-Null
    try {
        & $Procdump -accepteula -ma -o $TargetPid (Join-Path $dd $Tag) *> (Join-Path $runDir ("procdump-$Tag.log"))
        $f = Get-ChildItem $dd -Filter "$Tag*" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($f) { Log ("  dump -> {0} ({1} MB)" -f $f.FullName, [int]($f.Length / 1MB)); return $f.FullName }
    } catch { Log ("  dump FAILED: " + $_.Exception.Message) }
    return $null
}

function Save-Shot([string]$name) {
    Add-Type -AssemblyName System.Drawing
    $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $bmp = New-Object System.Drawing.Bitmap $b.Width, $b.Height
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size)
    $p = Join-Path $runDir $name
    $bmp.Save($p, [System.Drawing.Imaging.ImageFormat]::Png)
    $g.Dispose(); $bmp.Dispose()
    return $p
}

# ---------------- preflight ----------------
$bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
$W = $bounds.Width; $H = $bounds.Height
$monitors = [System.Windows.Forms.Screen]::AllScreens.Count
$ver = (Get-AppxPackage Microsoft.ScreenSketch -ErrorAction SilentlyContinue).Version
$histOn = (Get-ItemProperty 'HKCU:\SOFTWARE\Microsoft\Clipboard' -ErrorAction SilentlyContinue).EnableClipboardHistory

$chevronX = [int]($W / 2) - 38
$chevronY = 35
$menuFullX = [int]($W / 2)
$menuFullY = 112

Log ("=== sweep v2: n={0} mode={1} screen={2}x{3} monitors={4} app={5} history={6}" -f $Iterations, $Mode, $W, $H, $monitors, $ver, $histOn)
Log ("    chevron=({0},{1}) fullScreenItem=({2},{3}) outdir={4}" -f $chevronX, $chevronY, $menuFullX, $menuFullY, $runDir)

if ($HistoryFill -gt 0) {
    for ($i = 1; $i -le $HistoryFill; $i++) {
        Set-Clipboard -Value ("repro-fill-{0}-{1}" -f $stamp, $i) -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 35
    }
    Log ("    clipboard history filled with {0} text items (cap 25)" -f $HistoryFill)
}

$records = New-Object System.Collections.ArrayList

for ($n = 1; $n -le $Iterations; $n++) {
    $t0 = [DateTime]::UtcNow
    $rec = [ordered]@{
        i = $n; t0 = (Get-Date).ToString('HH:mm:ss.fff'); pid = 0
        seqBefore = [SnipRepro2]::GetClipboardSequenceNumber(); seqWrite = 0; seqAfter = 0
        msLaunchToOverlay = -1; msOverlayToWrite = -1; msWriteToExit = -1
        usedMode = $Mode; fellBackToDrag = $false
        maxLockMs = 0; lockHolder = ''; lockHolderPid = 0; lockHolderClass = ''
        cpuMaxS = 0; dump = ''
        consumerMs = -1; consumerFormats = 0; consumerFailed = 0
        status = 'ok'; note = ''
    }

    # --- trigger overlay (hotkey, retry, then protocol) ---
    Send-WinShiftS
    $ovlSw = [Diagnostics.Stopwatch]::StartNew()
    $overlayOk = $false
    while ($ovlSw.ElapsedMilliseconds -lt $OverlayTimeoutMs) {
        if (Test-OverlayPresent) { $overlayOk = $true; break }
        Start-Sleep -Milliseconds 100
    }
    if (-not $overlayOk) {
        Log ("[{0}] hotkey produced no overlay, retrying once" -f $n)
        Send-Esc
        Start-Sleep -Milliseconds 250
        Send-WinShiftS
        while ($ovlSw.ElapsedMilliseconds -lt ($OverlayTimeoutMs * 2)) {
            if (Test-OverlayPresent) { $overlayOk = $true; break }
            Start-Sleep -Milliseconds 100
        }
    }
    if (-not $overlayOk) {
        Start-Process 'ms-screenclip:' | Out-Null
        while ($ovlSw.ElapsedMilliseconds -lt ($OverlayTimeoutMs * 3)) {
            if (Test-OverlayPresent) { $overlayOk = $true; break }
            Start-Sleep -Milliseconds 100
        }
    }
    $ovlSw.Stop()
    $rec.msLaunchToOverlay = [int]$ovlSw.ElapsedMilliseconds

    if (-not $overlayOk) {
        Send-Esc
        $rec.status = 'abort-no-overlay'
        $rec.note = 'overlay never confirmed'
        if ($n -eq 1) { $rec.note += ' shot=' + (Save-Shot 'abort-no-overlay.png') }
        Log ("[{0}/{1}] ABORT no-overlay ({2} ms)" -f $n, $Iterations, $ovlSw.ElapsedMilliseconds)
        Add-Content -LiteralPath $jsonl -Value ($rec | ConvertTo-Json -Compress) -Encoding UTF8
        [void]$records.Add([pscustomobject]$rec)
        Start-Sleep -Milliseconds $GapMs
        continue
    }

    $overlayAt = [DateTime]::UtcNow
    $p = Get-SnipProcs | Sort-Object StartTime -Descending | Select-Object -First 1
    if ($p) { $rec.pid = $p.Id }
    Start-Sleep -Milliseconds 250

    # --- select the capture mode ---
    $writeAt = $null
    if ($Mode -eq 'FullScreen') {
        Invoke-Click $chevronX $chevronY
        Start-Sleep -Milliseconds 320
        Invoke-Click $menuFullX $menuFullY
        # wait for the write
        $wait = [DateTime]::UtcNow.AddMilliseconds($WriteTimeoutMs)
        while ([DateTime]::UtcNow -lt $wait) {
            if ([SnipRepro2]::GetClipboardSequenceNumber() -ne $rec.seqBefore) { $writeAt = [DateTime]::UtcNow; break }
            Start-Sleep -Milliseconds 80
        }
        if (-not $writeAt) {
            $rec.fellBackToDrag = $true
            $rec.usedMode = 'Drag(fallback)'
            Log ("[{0}] full-screen click produced no write in {1} ms -> drag fallback" -f $n, $WriteTimeoutMs)
            if ($n -le 2) { [void](Save-Shot ("fallback-{0}.png" -f $n)) }
        }
    }

    if ($Mode -eq 'Drag' -or (-not $writeAt)) {
        Invoke-FullScreenDrag -w $W -h $H
    }

    # --- watch write + exit + lock (non-invasive) ---
    $exitAt = $null; $lockStart = $null; $dumped = $false; $maxLock = 0; $maxCpu = 0.0
    $deadline = [DateTime]::UtcNow.AddMilliseconds($LockMaxWaitMs)
    $hardDeadline = [DateTime]::UtcNow.AddMilliseconds($ExitTimeoutMs)
    while ([DateTime]::UtcNow -lt $hardDeadline) {
        $seq = [SnipRepro2]::GetClipboardSequenceNumber()
        $holder = Get-Holder
        if ($holder) {
            if (-not $lockStart) {
                $lockStart = [DateTime]::UtcNow
                $rec.lockHolder = $holder.HolderName
                $rec.lockHolderPid = $holder.HolderPid
                $rec.lockHolderClass = $holder.HolderClass
            }
            $held = ([DateTime]::UtcNow - $lockStart).TotalMilliseconds
            if ($held -gt $maxLock) { $maxLock = $held }
            if (-not $dumped -and $DumpOnLockSec -gt 0 -and $held -ge ($DumpOnLockSec * 1000) -and $holder.HolderPid -gt 0) {
                Log ("[{0}] LOCK {1:N0} ms holder={2}({3}) class={4} -> dumping" -f $n, $held, $holder.HolderName, $holder.HolderPid, $holder.HolderClass)
                $rec.dump = (Invoke-Dump -TargetPid $holder.HolderPid -Tag ("iter{0}-pid{1}" -f $n, $holder.HolderPid)) -as [string]
                $dumped = $true
                $hardDeadline = $deadline
            }
        } elseif ($lockStart) { $lockStart = $null }

        if (-not $writeAt -and $seq -ne $rec.seqBefore) { $writeAt = [DateTime]::UtcNow; $rec.seqWrite = $seq }

        $procs = Get-SnipProcs
        if ($procs.Count -gt 0) {
            try { $c = [double]$procs[0].TotalProcessorTime.TotalSeconds; if ($c -gt $maxCpu) { $maxCpu = $c } } catch { }
        } else { $exitAt = [DateTime]::UtcNow; break }
        Start-Sleep -Milliseconds 100
    }

    if (-not $exitAt) {
        $procs = Get-SnipProcs
        if ($procs.Count -eq 0) { $exitAt = [DateTime]::UtcNow }
        else {
            $rec.status = 'still-running'
            $rec.note = ($rec.note + ' process-alive-at-timeout').Trim()
            Send-Esc
        }
    }
    if ($writeAt) {
        $rec.msOverlayToWrite = [int](($writeAt - $overlayAt).TotalMilliseconds)
    }
    if ($writeAt -and $exitAt) { $rec.msWriteToExit = [int](($exitAt - $writeAt).TotalMilliseconds) }
    $rec.cpuMaxS = [math]::Round($maxCpu, 2)
    $rec.maxLockMs = [int]$maxLock
    $rec.seqAfter = [SnipRepro2]::GetClipboardSequenceNumber()
    if (-not $writeAt -and $rec.status -eq 'ok') { $rec.status = 'no-write'; $rec.note = ($rec.note + ' no-sequence-change').Trim() }

    Start-Sleep -Milliseconds 120
    $pull = Get-ConsumerPull
    $rec.consumerMs = $pull.ms; $rec.consumerFormats = $pull.formats; $rec.consumerFailed = $pull.failed.Count
    if ($pull.failed.Count -gt 0) { $rec.note = ($rec.note + ' pullFailed=' + ($pull.failed -join ',')).Trim() }

    $wall = [int](([DateTime]::UtcNow - $t0).TotalSeconds)
    Log ("[{0}/{1}] pid={2} overlay={3}ms mode={4} ovl2write={5}ms exitAfterWrite={6}ms lock={7}ms cpu={8}s seq={9}->{10} pull={11}ms/{12}fmt ({13}s) {14}" -f `
        $n, $Iterations, $rec.pid, $rec.msLaunchToOverlay, $rec.usedMode, $rec.msOverlayToWrite, $rec.msWriteToExit, $rec.maxLockMs, `
        $rec.cpuMaxS, $rec.seqBefore, $rec.seqAfter, $rec.consumerMs, $rec.consumerFormats, $wall, $rec.status)

    Add-Content -LiteralPath $jsonl -Value ($rec | ConvertTo-Json -Compress) -Encoding UTF8
    [void]$records.Add([pscustomobject]$rec)
    Start-Sleep -Milliseconds $GapMs
}

# ---------------- summary ----------------
function Stats($vals) {
    $a = @($vals | Where-Object { $_ -ge 0 | Out-Null; $null -ne $_ })
    if ($a.Count -eq 0) { return 'n/a' }
    $s = @($a | Sort-Object)
    $med = if ($s.Count % 2) { $s[[int](($s.Count - 1) / 2)] } else { [int](($s[[int]($s.Count / 2 - 1)] + $s[[int]($s.Count / 2)]) / 2) }
    $p90idx = [int][Math]::Max(0, [Math]::Min($s.Count - 1, [Math]::Ceiling($s.Count * 0.9) - 1))
    '{0} / {1} / {2} / {3} ms (min/median/p90/max)' -f $s[0], $med, $s[$p90idx], $s[-1]
}

$ok = @($records | Where-Object { $_.status -eq 'ok' -and $_.msWriteToExit -ge 0 })
$locks = @($records | Where-Object { $_.maxLockMs -ge 500 })
$aborts = @($records | Where-Object { $_.status -ne 'ok' })
$dragFb = @($records | Where-Object { $_.fellBackToDrag })

$lines = @()
$lines += "# Snipping Tool clipboard-hold sweep - $stamp"
$lines += ""
$lines += "- screen ${W}x${H} / monitors=$monitors / app=$ver / historyEnabled=$histOn / mode=$Mode"
$lines += "- iterations=$Iterations ok=$($ok.Count) aborted=$($aborts.Count) dragFallback=$($dragFb.Count) lockEvents>=500ms=$($locks.Count)"
$lines += ""
$lines += "## write -> process exit  (normal tail)"
$lines += "- " + (Stats ($ok | ForEach-Object { $_.msWriteToExit }))
$lines += ""
$lines += "## overlay appearance latency"
$lines += "- " + (Stats ($records | Where-Object { $_.msLaunchToOverlay -ge 0 } | ForEach-Object { $_.msLaunchToOverlay }))
$lines += ""
$lines += "## overlay -> write latency"
$lines += "- " + (Stats ($ok | ForEach-Object { $_.msOverlayToWrite }))
$lines += ""
$lines += "## consumer pull (format enumeration + deferred render)"
$lines += "- " + (Stats ($ok | ForEach-Object { $_.consumerMs }))
$lines += ""
$lines += "## lock events"
if ($locks.Count -eq 0) { $lines += "- none (no holder lasted >= 500 ms)" }
else { foreach ($l in $locks) { $lines += ("- iter {0}: {1} ms holder={2}({3}) class={4} dump={5}" -f $l.i, $l.maxLockMs, $l.lockHolder, $l.lockHolderPid, $l.lockHolderClass, $(if ($l.dump) { 'yes' } else { 'no' })) } }
$lines += ""
$lines += "## per-iteration"
$lines += "| i | pid | overlay ms | ovl->write ms | write->exit ms | lock ms | cpu s | seq | pull ms | status |"
$lines += "|---|-----|-----------|---------------|----------------|---------|-------|-----|---------|--------|"
foreach ($r in $records) {
    $lines += ("| {0} | {1} | {2} | {3} | {4} | {5} | {6} | {7} | {8} | {9} |" -f $r.i, $r.pid, $r.msLaunchToOverlay, $r.msOverlayToWrite, $r.msWriteToExit, $r.maxLockMs, $r.cpuMaxS, $r.seqAfter, $r.consumerMs, $r.status)
}
$md = Join-Path $runDir 'summary.md'
($lines -join "`n") | Set-Content -LiteralPath $md -Encoding UTF8
Log ("=== done: ok={0} aborts={1} locks={2} md={3}" -f $ok.Count, $aborts.Count, $locks.Count, $md)
