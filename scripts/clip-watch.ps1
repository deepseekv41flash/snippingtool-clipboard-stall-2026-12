#requires -Version 5.1
<#
  clip-watch.ps1 - read-only clipboard contention recorder for Windows.

  Purpose: catch "Snipping Tool freezes / other apps cannot copy-paste" episodes
  and record WHO holds the Win32 clipboard open, for HOW LONG, and what the
  Snipping Tool process looked like at that moment.

  It NEVER writes to the clipboard. Every probe is OpenClipboard + CloseClipboard
  (or a failed OpenClipboard when somebody else holds it).

  Usage:
      powershell -NoProfile -ExecutionPolicy Bypass -File clip-watch.ps1 -Minutes 30
      powershell -NoProfile -ExecutionPolicy Bypass -File clip-watch.ps1 -Minutes 2 -PollMs 200

  Output:
      %LOCALAPPDATA%\Temp\clipwatch\clipwatch-<timestamp>.log
  Events in the log:
      SEQ          clipboard sequence number changed (a successful write happened)
      LOCK-START   clipboard has been unavailable for >= HoldWarnMs (holder named)
      LOCK-HELD    still locked (every 5 s, with holder + Snipping Tool state)
      LOCK-END     lock released, total hold duration
      SNAP-START   a SnippingTool process appeared
      SNAP-EXIT    the SnippingTool process disappeared
      HEARTBEAT    every 60 s
      SUMMARY      written at exit
#>
[CmdletBinding()]
param(
    [double]$Minutes      = 30,
    [int]$PollMs          = 400,
    [int]$HoldWarnMs      = 1500,
    [int]$HeartbeatSec    = 60,
    [string]$OutDir       = (Join-Path $env:LOCALAPPDATA 'Temp\clipwatch')
)

$ErrorActionPreference = 'Continue'

if (-not (Test-Path -LiteralPath $OutDir)) {
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
}
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$log   = Join-Path $OutDir ("clipwatch-$stamp.log")

Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public class CW {
    public delegate bool EnumWindowsProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll", SetLastError=true)] public static extern bool OpenClipboard(IntPtr h);
    [DllImport("user32.dll", SetLastError=true)] public static extern bool CloseClipboard();
    [DllImport("user32.dll")] public static extern IntPtr GetOpenClipboardWindow();
    [DllImport("user32.dll")] public static extern IntPtr GetClipboardOwner();
    [DllImport("user32.dll")] public static extern uint GetClipboardSequenceNumber();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern bool IsHungAppWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc cb, IntPtr l);
    [DllImport("user32.dll", SetLastError=true)] public static extern IntPtr SendMessageTimeout(IntPtr h, uint m, IntPtr w, IntPtr l, uint f, uint t, out IntPtr r);
    public static string ClassOf(IntPtr h) { var sb = new StringBuilder(160); GetClassName(h, sb, 160); return sb.ToString(); }
    public static string TitleOf(IntPtr h) { var sb = new StringBuilder(256); GetWindowText(h, sb, 256); return sb.ToString(); }
}
'@

function Log {
    param([string]$Evt, [string]$Detail)
    $line = '{0} | {1,-10} | {2}' -f (Get-Date -Format 'HH:mm:ss.fff'), $Evt, $Detail
    Add-Content -LiteralPath $log -Value $line -Encoding UTF8
    Write-Host $line
}

function Get-SnipState {
    $procs = @(Get-Process -Name 'SnippingTool' -ErrorAction SilentlyContinue)
    if ($procs.Count -eq 0) {
        return [pscustomobject]@{ Ids = ''; Info = 'none'; Procs = @() }
    }
    $infoParts = foreach ($p in $procs) {
        'pid={0} resp={1} thr={2} ws={3}MB cpu={4}s' -f `
            $p.Id, $p.Responding, $p.Threads.Count, [int]($p.WorkingSet64 / 1MB), [math]::Round($p.TotalProcessorTime.TotalSeconds, 1)
    }
    return [pscustomobject]@{
        Ids   = (($procs | ForEach-Object { $_.Id }) -join ',')
        Info  = ($infoParts -join ' ; ')
        Procs = $procs
    }
}

function Get-WindowSummary {
    param([int]$TargetPid)
    $rows = New-Object System.Collections.ArrayList
    $cb = [CW+EnumWindowsProc]{
        param($h, $l)
        $winPid = 0
        [void][CW]::GetWindowThreadProcessId($h, [ref]$winPid)
        if ($winPid -eq $TargetPid) {
            [void]$rows.Add(('{0}{1}{2}' -f [CW]::ClassOf($h),
                $(if ([CW]::IsWindowVisible($h)) { '[vis]' } else { '[hid]' }),
                $(if ([CW]::IsHungAppWindow($h)) { '[HUNG]' } else { '' })))
        }
        return $true
    }
    [void][CW]::EnumWindows($cb, [IntPtr]::Zero)
    if ($rows.Count -eq 0) { return 'no-top-level-windows' }
    return ($rows -join ',')
}

function Describe-Holder {
    param([IntPtr]$Win)
    if ($Win -eq [IntPtr]::Zero) {
        return 'holder=<none-window:render-pending>'
    }
    $ownerPid = 0
    $tid = [CW]::GetWindowThreadProcessId($Win, [ref]$ownerPid)
    $pname = (Get-Process -Id $ownerPid -ErrorAction SilentlyContinue).ProcessName
    if (-not $pname) { $pname = '?' }
    return ('holderPid={0}({1}) holderTid={2} hwnd=0x{3:X} class={4}' -f $ownerPid, $pname, $tid, [int64]$Win, [CW]::ClassOf($Win))
}

$deadline = (Get-Date).AddMinutes($Minutes)
Log 'START' ("pid={0} log={1} poll={2}ms minutes={3} os={4}" -f $PID, $log, $PollMs, $Minutes, [Environment]::OSVersion.VersionString)

$lastSeq       = [CW]::GetClipboardSequenceNumber()
Log 'SEQ' ("initial seq={0}" -f $lastSeq)

$lastSnipIds   = ''
$failSince     = $null
$lockWarned    = $false
$lockHolderTxt = ''
$lastHoldLog   = [DateTime]::MinValue
$lockCount     = 0
$maxHoldSec    = 0.0
$holderHisto   = @{}
$lastBeat      = Get-Date
$probeFails    = 0

while ((Get-Date) -lt $deadline) {

    # ---- clipboard state (read-only probe) ----
    $openOk = [CW]::OpenClipboard([IntPtr]::Zero)
    if ($openOk) { [void][CW]::CloseClipboard() } else { $probeFails++ }

    $seq = [CW]::GetClipboardSequenceNumber()
    if ($seq -ne $lastSeq) {
        Log 'SEQ' ("seq {0} -> {1} (clipboard written)" -f $lastSeq, $seq)
        $lastSeq = $seq
    }

    # ---- Snipping Tool lifecycle ----
    $snip = Get-SnipState
    if ($snip.Ids -ne $lastSnipIds) {
        if ($lastSnipIds -eq '' -and $snip.Ids -ne '') {
            Log 'SNAP-START' ($snip.Info + ' windows=' + (Get-WindowSummary -TargetPid ([int]($snip.Procs[0].Id))))
        } elseif ($snip.Ids -eq '' -and $lastSnipIds -ne '') {
            Log 'SNAP-EXIT' ("previous pid={0}" -f $lastSnipIds)
        } else {
            Log 'SNAP-CHANGE' ($lastSnipIds + ' -> ' + $snip.Ids + ' ; ' + $snip.Info)
        }
        $lastSnipIds = $snip.Ids
    }

    # ---- lock accounting ----
    if (-not $openOk) {
        if ($null -eq $failSince) {
            $failSince     = Get-Date
            $lockHolderTxt = Describe-Holder ([CW]::GetOpenClipboardWindow())
            $lockWarned    = $false
            $lastHoldLog   = [DateTime]::MinValue
        }
        $held = (Get-Date) - $failSince
        if (-not $lockWarned -and $held.TotalMilliseconds -ge $HoldWarnMs) {
            $lockWarned = $true
            Log 'LOCK-START' ("{0} | snip={1}" -f $lockHolderTxt, $snip.Info)
        } elseif ($lockWarned -and ((Get-Date) - $lastHoldLog).TotalSeconds -ge 5) {
            $lastHoldLog = Get-Date
            $extra = ''
            if ($snip.Ids -ne '') {
                $extra = ' | snipWindows=' + (Get-WindowSummary -TargetPid ([int]($snip.Procs[0].Id)))
            }
            Log 'LOCK-HELD' ("held={0:N1}s {1}{2}" -f $held.TotalSeconds, $lockHolderTxt, $extra)
        }
    }
    else {
        if ($null -ne $failSince) {
            $held = (Get-Date) - $failSince
            if ($held.TotalMilliseconds -ge $HoldWarnMs) {
                $lockCount++
                if ($held.TotalSeconds -gt $maxHoldSec) { $maxHoldSec = $held.TotalSeconds }
                $key = ($lockHolderTxt -split ' ')[0]
                if ($holderHisto.ContainsKey($key)) { $holderHisto[$key]++ } else { $holderHisto[$key] = 1 }
                Log 'LOCK-END' ("held={0:N2}s {1} seq={2}" -f $held.TotalSeconds, $lockHolderTxt, $seq)
            }
            $failSince     = $null
            $lockWarned    = $false
            $lockHolderTxt = ''
        }
    }

    if (((Get-Date) - $lastBeat).TotalSeconds -ge $HeartbeatSec) {
        $lastBeat = Get-Date
        Log 'HEARTBEAT' ("seq={0} probeFails={1} locks={2} maxHold={3:N1}s snip={4}" -f $seq, $probeFails, $lockCount, $maxHoldSec, $snip.Info)
    }

    Start-Sleep -Milliseconds $PollMs
}

$histoText = if ($holderHisto.Count -gt 0) {
    ($holderHisto.GetEnumerator() | Sort-Object Value -Descending | ForEach-Object { '{0}x{1}' -f $_.Key, $_.Value }) -join ', '
} else { 'none' }

Log 'SUMMARY' ("locks={0} maxHold={1:N1}s holders={2} probeFails={3} finalSeq={4} log={5}" -f `
    $lockCount, $maxHoldSec, $histoText, $probeFails, [CW]::GetClipboardSequenceNumber(), $log)
