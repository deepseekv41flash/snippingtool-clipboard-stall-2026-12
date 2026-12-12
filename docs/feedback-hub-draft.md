# Feedback Hub 提交草稿（正文 + 字段）

> **状态：已提交 2026-12-12** → https://aka.ms/AA14n9qn ｜ feedback id `c3ad54f8-c2c9-4a4a-aaeb-9f29d247d54e`（contextid 973, form 1）
> 本文件保留原始草稿，便于日后在**同一 feedback id** 下追加评论（如補上新的现场栈或观察）。

> 用途：直接复制到 `Win+F` → 反馈中心。
> 版本：对应 `Microsoft.ScreenSketch 11.2610.23.0` / `OS 26320.10137`（Insider Beta 26H2）。
> 仓库（正文已内嵌）：https://github.com/deepseekv41flash/snippingtool-clipboard-stall-2026-12

## 建议的类别与选项

| 字段 | 填法 |
|---|---|
| 类别 | `应用和性能` → `截图工具`（若无子类，选 `应用`，并在正文首行保留包名） |
| 语言 | 中文（标题建议保留英文，便于内部检索） |
| "重新创建我的问题" | **不勾选**：本缺陷低频（3/167），勾选会进入一次受控复现并大概率失败；改为手动附上截图/文本 |
| 附件 | 可附截图与本文；**不要附任何 `.dmp`/`.etl`**（含屏幕与剪贴板内容） |

---

## 字段 1：标题（复制此行）

```
Snipping Tool 11.2610.23.0: confirmation-overlay clipboard flush waits for a PNG DataProviderDeferral while holding the clipboard, blocking copy/paste 135-356 s
```

> 长度 176 字符。若被截断，可用短版：
> `Snipping Tool 11.2610.23.0 holds the clipboard 135-356 s while waiting for a PNG DataProviderDeferral`

---

## 字段 2：详细描述（复制整块）

```
截图完成后，Snipping Tool 在「确认浮层」的剪贴板刷新路径中调用 Clipboard.Flush；OleFlushClipboard 打开剪贴板后经 FlushViaUser32Render 索取 PNG 格式（cfFormat 0xC0F7，tymed=IStream）。应用的数据提供回调已经返回，但 Windows.ApplicationModel.DataTransfer 仍在等待该请求的延迟完成事件（DataProviderDeferral）。等待位置是 SHProcessMessagesUntilEventsEx → NtUserMsgWaitForMultipleObjectsEx，超时实参 0x57E40（360000 ms）。在此期间 OLE 一直持有 Win32 剪贴板，其他进程的 OpenClipboard 全部失败。

本机 5 天内观测到 3 次同形态事件（同一台机器，App 11.2610.23.0，OS 26320.10137）：
- 12-11 20:37:19 → 20:39:35，空档 135.589 s
- 12-12 13:52:21 → 13:55:23，空档 181.925 s
- 12-12 17:07:13 → 17:13:09，空档 356.080 s（本次抓到现场栈）

第三次事件用 4 份小型转储覆盖约 212 秒，持锁线程（PID 23408 / TID 33276）的 33 帧栈四次完全一致，节选：
win32u!NtUserMsgWaitForMultipleObjectsEx
← DataTransfer!SHProcessMessagesUntilEventsEx
← DataTransfer!CDataFormat::s_InvokeDelegate
← ole32!GetDataFromStream / RenderCurrentFormat / RenderFormat / ClipboardWndProc
← user32!GetClipboardData
← ole32!FlushViaUser32Render ← OleFlushClipboardInternal ← OleFlushClipboard
← DataTransfer!CClipboardStatics::Flush
← SnippingTool.exe 确认浮层 flush 路径（EXE 内对应字符串 "Flushing the clipboard for the confirmation overlay failed."）

期间进程状态：Responding=True，36 个线程均空闲等待，累计 CPU 1.2 s，无 WER / AppHang / AppCrash 记录；可见窗口只剩一个 1×1 不可见 CoreWindow，因此再按 Win+Shift+S 没有任何反应。恢复后同一线程补写一次剪贴板并正常退出。

用户侧表现：截图后所有程序复制/粘贴失灵、无任何提示，1–6 分钟后自行恢复。

完整证据（时间线、33 帧栈、采集与判读方法、可复跑脚本；不含内存转储）：
https://github.com/deepseekv41flash/snippingtool-clipboard-stall-2026-12

请勿将本问题归为「显卡驱动」「第三方剪贴板管理器」或「某处漏调 Complete」——四份栈里没有响应对应的证据。已排除的近似问题：WindowsAppSDK#6860（永久挂死且进程增殖）、WSLg msrdc 占锁（应用会以 ucrtbase 0xc0000409 崩溃）、26H2 全局 atom 表耗尽（需数天 uptime 且无人持锁）。
```

> 约 1 050 字符（含 URL），在 Feedback Hub 描述框容量内。

---

## 字段 3：复现步骤（复制整块）

```
1. 按 Win+Shift+S，拖拽选区截图（必须走浮层确认路径，不要用「模式菜单 → 全屏」直达）
2. 图像会正常进入剪贴板；随后在任意程序 Ctrl+V，得到的是上一次的剪贴板内容
3. 此时任意程序复制/粘贴均失败；再按 Win+Shift+S 没有任何反应
4. 约 135–356 秒后自行恢复，截图工具进程随后消失

出现频率：5 天内 167 个截图工具进程实例中 3 次（约 1.8%），故不保证一次复现。
若需要现场取证：每 200 ms 读 GetOpenClipboardWindow（不要调用 OpenClipboard），
持锁持续 >1.5 s 时在第 2/10/45 秒各取一次小型转储，WinDbg 执行 .symfix / .reload / ~* kb。
```

---

## 英文正文（备用，投英文渠道时替换字段 2）

```
After a capture, Snipping Tool's confirmation-overlay clipboard flush calls Clipboard.Flush; OleFlushClipboard opens the clipboard and FlushViaUser32Render requests the PNG format (cfFormat 0xC0F7, tymed=IStream). The app's data-provider callback has already returned, yet Windows.ApplicationModel.DataTransfer keeps waiting for that request's deferred completion event (DataProviderDeferral) inside SHProcessMessagesUntilEventsEx -> NtUserMsgWaitForMultipleObjectsEx, with a 360000 ms budget (0x57E40). While it waits, OLE holds the Win32 clipboard open and every other process' OpenClipboard fails.

Three identical-shaped incidents in five days on one machine (app 11.2610.23.0, OS 26320.10137): gaps of 135.589 s, 181.925 s and 356.080 s. The third one was captured with four minidumps over ~212 s; the holding thread's 33-frame stack is byte-identical in all four and shows the wait above. The process stays Responding=True with all threads idle, cumulative CPU 1.2 s, no WER/AppHang entry, and only a 1x1 hidden CoreWindow remains, so further Win+Shift+S presses do nothing. It recovers by itself, writes the clipboard once more and exits.

Full evidence (timelines, stack, method, re-runnable scripts; no memory dumps):
https://github.com/deepseekv41flash/snippingtool-clipboard-stall-2026-12
```

---

## 提交后要回填的位置（已完成 2026-12-12）

1. ~~本文件顶部与 `README.md` 的 `<pending>`~~ → 已换成 https://aka.ms/AA14n9qn
2. ~~`docs/report-zh.md` 头部 / `docs/report-en.md` 头部~~ → 已同步该链接
3. `README.md` 的「公开讨论帖」仍为 `<pending>`：下一步发 Microsoft Q&A，并在正文引用仓库与本条 Feedback Hub 链接。
