# Snipping Tool holds the Win32 clipboard open for 135–356 s while waiting for a PNG `DataProviderDeferral`

*Independent user report, 2026-12-12. Not a Microsoft statement. No machine- or user-identifying information is included; memory dumps are intentionally not published.*

**Filed to Microsoft Feedback Hub:** https://aka.ms/AA14n9qn (feedback id `c3ad54f8-c2c9-4a4a-aaeb-9f29d247d54e`) — Windows Insider Beta, build 26320.10137.

## Environment

| item | value |
|---|---|
| App | `Microsoft.ScreenSketch` **11.2610.23.0**, Store-signed, binary dated 2026-12-04 |
| OS | Windows 11 **26H2 Insider Beta**, `OS 26320.10137` (KB5135634, 2026-12-04) |
| Display | single 1920×1080, 100% scaling |
| Clipboard history | enabled (`cbdhsvc` active) |
| Capture settings | "automatically copy to clipboard" on; "automatically save" off |

## Observed behaviour

After a successful capture, `SnippingTool.exe` keeps the Win32 clipboard **open** in the confirmation-overlay flush path (`Clipboard.Flush`). While it waits, every other process' `OpenClipboard()` fails, so copy/paste is dead system-wide. The process stops responding to further `Win+Shift+S` presses (no visible window remains), reports `Responding = True`, and leaves **no WER / AppHang / AppCrash entry**. It recovers by itself after 135–356 s and then exits normally.

## Three occurrences (same machine)

| event | process created | write #1 | owner self-read (seq) | gap | recovery write | external read (seq) | process exit |
|---|---|---|---|---|---|---|---|
| A 12-11 | 20:37:17.115 (PID 39904) | 20:37:19.983 | 20:37:20.108 (310) | **135.589 s** | 20:39:35.572 | 20:39:35.636 (312) | shortly after |
| B 12-12 | 13:52:18.330 (PID 13284) | 13:52:21.994 | 13:52:22.047 (169) | **181.925 s** | 13:55:23.919 | 13:55:23.926 (171) | 13:55:26.591 |
| C 12-12 | 17:07:08.762 (PID 23408) | 17:07:13.760 | 17:07:13.806 (974) | **356.080 s** | 17:13:09.840 | 17:13:09.846 (976) | 17:13:12.450 |

All three show the identical shape: **write → owner self-read (seq N) → long gap → second write by the same thread → owner self-read still N → external read N+2**. On event B the owner self-read and external read deltas are `+2`, exactly as in 164 normal single-capture instances.

## Live probe during event B (sampled from a separate process)

| reading | value |
|---|---|
| `OpenClipboard(NULL)` | **12/12 failed** over 3143 ms |
| `GetOpenClipboardWindow()` | `0x40FBE`, class **`CLIPBRDWNDCLASS`**, owner **PID 13284 / TID 36732** (the app itself, same thread as the writes) |
| `GetClipboardSequenceNumber()` | 169 across three samples |
| process state | `Responding = True`; 36 threads all `Wait/UserRequest`; cumulative CPU 1.2 s; `WM_NULL` answered in 6 ms |
| visible windows | one 1×1 invisible `Windows.UI.Core.CoreWindow`; `MainWindowHandle = 0` |
| WER / AppHang / AppCrash | none |

## Event C: four minidumps, one identical stack

Dumps were taken at 17:08:24.852 / 17:08:32.857 / 17:09:07.843 / 17:11:56 (40/40/40/36 threads). The holding thread (PID 23408 / TID 33276) shows the **same 33-frame unwind in all four samples** over ~212 s. Selected frames (module-relative RVA; `DT` = `Windows.ApplicationModel.DataTransfer.dll`):

```
win32u+0xaf64                      NtUserMsgWaitForMultipleObjectsEx      <- actual wait
DT+0x4c307                         SHProcessMessagesUntilEventsEx
DT+0x5ff95 / +0x3a97f / +0x2fa21 / +0x2e744 / +0x2ea18
                                   CDataFormat::s_InvokeDelegate ... CDataPackageView::GetData
ole32+0x85669 / +0x38a65 / +0x3a774 / +0x27b71
                                   GetDataFromStream -> RenderCurrentFormat -> RenderFormat -> ClipboardWndProc
user32+0x6d7f1 / win32u+0x2f84     GetClipboardData -> NtUserGetClipboardData
ole32+0x3d5a8 / +0x26ba6 / +0x26a0f
                                   FlushViaUser32Render -> OleFlushClipboardInternal -> OleFlushClipboard
DT+0x6c880                         CClipboardStatics::Flush
SnippingTool.exe+0x31568 / +0xb3d16 / +0x2e664 / +0xb43ba / +0x29dde
                                   confirmation-overlay flush path
```

**Format evidence**: `RenderFormat`'s saved EDX and the `FORMATETC` seen by `RenderCurrentFormat` / `GetDataFromStream` are `cfFormat = 0xC0F7`, `tymed = 4` (`IStream`). `0xC0F7` is the registered clipboard format **`PNG`** — verified independently, not assumed: `RegisterClipboardFormatW("PNG")` returns `0xC0F7` in the same session, and `GetClipboardFormatNameW(0xC0F7)` reads back `PNG`.

**Wait evidence**: `DT+0x5fefd` invokes the provider delegate; `DT+0x5ff53` reads a handle from the request object (`+0x68`) and only enters the wait at `0x5ff90` when it is non-null. All four samples show `EDI=1` (one handle), `R14=RSP+0xd8`, `[R14]=0x10b8`, `EBX=0x57e40` (**360000 ms**). The wait is `NtUserMsgWaitForMultipleObjectsEx`, i.e. it also pumps messages — this is not a pure kernel deadlock.

**Deferral objects**: `CDataProviderDeferral` is initialised at `DT+0x4bce9` with a manual-reset, initially non-signalled event stored at `+0x40` (`+0x4bd17`); `CDataProviderRequest::GetDeferral` (`+0x2fc22/0x2fc26`) copies it into the request at `+0x68`; `CDataProviderDeferral::Complete` (`+0x21dd1`) calls `SetEvent`.

**No fixed timeout is claimed**: the wait budget really is 360 s, but recovery happened ~4 s *before* that budget expired, and no return value was captured — so it cannot be determined whether the event was set, a message path ended the wait, or something else.

## What is proven vs. not

| statement | status |
|---|---|
| The holder is the app itself (`CLIPBRDWNDCLASS`, owner thread = writer/reader) | proven |
| The stall is in the **confirmation-overlay** flush path, not the shutdown path | proven (stack + two distinct error strings in the EXE) |
| The requested format is **PNG** (`0xC0F7`, `IStream`) | proven |
| The wait is on the PNG request's deferred-completion event, budget 360 s | proven (stack + registers) |
| The app's data-provider callback **had already returned** → not a renderer/encoder stall | proven |
| Not blocked on the renderer SRW lock | ruled out (no such frame) |
| Who obtained the deferral, why it was not completed promptly, what finally signalled it | **undetermined** |
| Events A and B share this mechanism | inferred (identical log shape; no stack) |

## Frequency and why automated capture did not reproduce it

3 of **167** Snipping Tool process instances in five days (~1.8 %; not independent trials, magnitude only). 30 controlled captures that used the mode-menu "full screen" path exited within 0.3 s of the write and **never entered the confirmation-overlay flush** — hence zero hits. Reproducing requires the overlay path (`Win+Shift+S` → drag → overlay), not the full-screen shortcut.

## Event-log caveat

`Kernel-Clipboard/Operational` **705 is rate-limited per process (compare constant `0x7530` = 30 000 ms)** and is not a per-write ledger; 706 carries the sequence number. A normal single capture performs several `SetClipboardData` calls (the render path writes back), which is why "owner self-read → external read" is `+2`. Do **not** infer a duplicate copy from a second 705 — in the incidents the second 705 is simply the next refresh round becoming visible after the stall exceeded the rate-limit window.

## Expected behaviour

1. Never wait on a potentially-uncompleted deferral while holding the Win32 clipboard.
2. Bound any wait in the flush/render path to a short, documented interval, and release the clipboard on expiry.
3. Never block system-wide copy/paste silently with no UI.
4. Leave a diagnostic trace when the flush fails (currently it is completely silent).

## How to reproduce the evidence

See [method.md](method.md): observe `GetOpenClipboardWindow()` every 200 ms **without** calling `OpenClipboard`, take minidumps at ~2 / 10 / 45 s once a lock is sustained, then analyse with WinDbg (`.symfix`, `.reload`, `~* kb`). Do not force-kill the process or clear the clipboard while collecting.

## Boundary with similar known issues

- **WindowsAppSDK #6860** — PID reuse + leaked `AppInstance` mutex; permanent hang, one extra stuck process per key press. Here: single process, self-heals, overlay appears normally.
- **WSLg (`msrdc.exe`) contention** — a third party holds the clipboard and the app aborts with `ucrtbase 0xc0000409`. Here: no third party, no crash.
- **Global atom-table exhaustion on 26H2** — needs days of uptime, and clipboard calls fail with **no** holder.
- Build 26320.10137's official release notes do not list clipboard or Snipping Tool as a known issue.

## Licence

Text: CC BY 4.0. Scripts: MIT.
