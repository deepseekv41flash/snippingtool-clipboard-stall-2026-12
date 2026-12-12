# Snipping Tool 确认浮层刷新剪贴板时等待 PNG 延迟供数，持有剪贴板 135–356 秒

> 报告版本：v3（2026-12-12）　含 1 次带线程栈的现场定位 + 2 次日志同形态事件
> 应用：`Microsoft.ScreenSketch 11.2610.23.0`（2026-12-04 构建）
> 系统：`Windows 11 26H2 Insider Beta, OS 26320.10137`
> 文中不含用户可识别信息；转储文件不随报告分发。
> **已提交 Microsoft Feedback Hub（2026-12-12）**：https://aka.ms/AA14n9qn ｜ feedback id `c3ad54f8-c2c9-4a4a-aaeb-9f29d247d54e`

---

## 0. 可直接粘贴到 Feedback Hub 的短版

**标题**
Snipping Tool 11.2610.23.0: confirmation-overlay clipboard flush waits for a PNG DataProviderDeferral while holding the Win32 clipboard, blocking copy/paste for 135–356 s

**详细描述**
截图完成后，Snipping Tool 在**确认浮层的剪贴板刷新**路径中调用 `Clipboard.Flush`；`OleFlushClipboard` 打开剪贴板后经 `FlushViaUser32Render` 索取 **PNG（cfFormat `0xC0F7`）** 格式。应用的数据提供回调已经返回，但 `Windows.ApplicationModel.DataTransfer` 仍在等待该请求的**延迟完成事件（DataProviderDeferral）**，等待发生在 `SHProcessMessagesUntilEventsEx → NtUserMsgWaitForMultipleObjectsEx`（超时实参 `0x57E40` = 360000 ms）。在此期间 OLE 一直持有 Win32 剪贴板，其他进程的 `OpenClipboard` 全部失败。

本机三天内观测到 **3 次**同形态事件：

| 日期时间 | 空档（写→恢复写） | 是否有线程栈 |
|---|---|---|
| 12-11 20:37:19 | 135.589 s | 仅日志 |
| 12-12 13:52:21 | 181.925 s | 仅日志 + 现场持锁探针 |
| **12-12 17:07:13** | **356.080 s** | **有：4 份小型转储、33 帧一致** |

17:07 事件的持锁线程栈（四次采样逐帧相同，节选）：

```
SnippingTool.exe+0x29DDE → +0xB43BA        （"Flushing the clipboard for the confirmation overlay failed."）
  EXE+0x2E664 → +0xB3D16 → … → +0x31568     （WinRT Flush 分派）
    DT+0x6C880 → ole32+0x26A0F → +0x26BA6 → +0x3D5A8
                                            （CClipboardStatics::Flush → OleFlushClipboard → OleFlushClipboardInternal → FlushViaUser32Render）
      USER32!GetClipboardData → win32u!NtUserGetClipboardData → 内核回调
        → ole32+0x27B71 → +0x3A774 → +0x38A65 → +0x85669
                                            （ClipboardWndProc → RenderFormat → RenderCurrentFormat → GetDataFromStream）
          DT+0x2EA18 → … → +0x3A97F → +0x5FF95
                                            （CDataPackageView::GetData → … → s_InvokeDelegate）
            DT+0x4C307 → win32u+0xAF64
                                            （SHProcessMessagesUntilEventsEx → NtUserMsgWaitForMultipleObjectsEx）← 实际等待点
```

`FORMATETC.cfFormat = 0xC0F7`（= 已注册格式 `PNG`，本机可用 `RegisterClipboardFormatW("PNG")` 复现），`tymed = 4`（`IStream`）。

用户侧表现：截图后所有程序复制/粘贴失灵、再按 `Win+Shift+S` 无反应、无任何提示；数分钟后自行恢复。

**复现步骤**
1. `Win+Shift+S` 拖拽截图（走浮层确认路径，**不是**模式菜单直达路径）；
2. 图像已复制到剪贴板，但随后任何程序 `Ctrl+V` 得到**上一次**内容；
3. 任何程序复制/粘贴失败，截图工具无窗口、无反应；
4. 135–356 秒后自行恢复。

**发生率**：5 天日志内 167 个截图工具进程实例，**3 个**出现该形态（约 1.8%）。受控的"模式菜单直达全屏、立即退出"路径 30 次未复现——**该路径不走浮层刷新分支**。

**完整证据**（时间线、33 帧栈、采集与判读方法、可复跑脚本；不含内存转储）：
https://github.com/deepseekv41flash/snippingtool-clipboard-stall-2026-12

---

## 1. 摘要

三次事件形态完全一致：**写入成功 → 自身读取（序列号 N）→ 长空档 → 同一线程再次写入 → 自身读取仍是 N → 外部读取 N+2 → 进程退出**。

第三次事件抓到了现场栈，直接定位为：**确认浮层的 `Clipboard.Flush` 在持有 Win32 剪贴板的状态下，等待一个 PNG 格式请求的 `DataProviderDeferral` 完成事件**；等待点不在应用代码里，而在 `Windows.ApplicationModel.DataTransfer!SHProcessMessagesUntilEventsEx`，超时预算 360 秒。数据提供回调本身**已经返回**，所以不是渲染器卡死，而是"有人取了 Deferral 却没有及时 Complete"。

---

## 2. 三次事件的时间线

| 项目 | 事件 A（12-11） | 事件 B（12-12 13:52） | 事件 C（12-12 17:07） |
|---|---|---|---|
| 进程创建 | PID 39904，20:37:17.115 | PID 13284，13:52:18.330 | PID 23408，17:07:08.743 |
| 第 1 次写（705） | 20:37:19.983 | 13:52:21.994 | 17:07:13.760 |
| 自身读（706，seq） | 20:37:20.108 / **310** | 13:52:22.047 / **169** | 17:07:13.806 / **974** |
| 空档 | **135.589 s** | **181.925 s** | **356.080 s** |
| 第 2 次写（705） | 20:39:35.572 | 13:55:23.919 | 17:13:09.840 |
| 紧随自身读（seq） | 20:39:35.575 / 310 | 13:55:23.919 / 169 | 17:13:09.8408 / 974 |
| 外部读（seq） | 20:39:35.636 / **312** | 13:55:23.926 / **171** | 17:13:09.846 / **976** |
| 进程退出 | 20:39:3x 后 | 13:55:26.591（首写后 184.6 s） | 17:13:12.450（首写后 358.7 s） |
| 现场取样 | 无 | 持锁探针（§3） | **4 份小型转储（§4）** |

三次均为"自身读 → 外部读 = **+2**"，与正常单次复制一致（正常路径的第二次内部写入被日志限频吞掉，详见 §6）。

---

## 3. 事件 B 的现场持锁探针（阻塞期间，独立进程采样）

| 读数 | 值 |
|---|---|
| `OpenClipboard(NULL)` | **12/12 失败**，跨 3143 ms |
| `GetOpenClipboardWindow()` | `0x40FBE`，`CLIPBRDWNDCLASS`，属主 **PID 13284 / TID 36732**（应用自身） |
| 序列号 | 3 次采样均 **169** |
| 进程状态 | `Responding=True`；36 线程全 `Wait/UserRequest`；CPU 累计 1.2 s；`WM_NULL` 6 ms 应答 |
| 可见窗口 | 仅 1 个 1×1 不可见 `Windows.UI.Core.CoreWindow` |
| WER / AppHang / AppCrash | **无** |

> 注：低 CPU 只排除 CPU-bound 计算，不排除 GPU / I/O / 同步等待——事件 C 的栈证明它是**同步等待**（消息泵内等事件）。

---

## 4. 事件 C 的现场栈（决定性证据）

四份小型转储，覆盖约 212 秒（17:08:24 / 17:08:32 / 17:09:07 / 17:11:56），每份 40/40/40/36 线程；持锁线程（PID 23408 / TID 33276）的 **33 帧栈、等待句柄与格式字段四次完全一致**。

| 层 | 帧（模块 RVA） | 含义 |
|---|---|---|
| 应用入口 | `SnippingTool.exe+0x29DDE → +0xB43BA`；`0x29DCA` 引用 **"Flushing the clipboard for the confirmation overlay failed."**，`0x29DD9` 调 `0xB4370` | **确认浮层**的刷新路径（非退出路径；后者入口在 `0x6C94`） |
| WinRT 分派 | `EXE+0x2E664 → +0xB3D16 → … → +0x31568` | `Clipboard.Flush` 分派 |
| OLE 刷新 | `DT+0x6C880 → ole32+0x26A0F → +0x26BA6 → +0x3D5A8`；Lock `0x26B34`，Release `0x26B7E/0x26B90` | `CClipboardStatics::Flush` → `OleFlushClipboard` → `OleFlushClipboardInternal` → `FlushViaUser32Render` |
| 取数 | `USER32!GetClipboardData → win32u!NtUserGetClipboardData → 内核回调 → ole32+0x27B71 → +0x3A774 → +0x38A65 → +0x85669` | `ClipboardWndProc` → `RenderFormat` → `RenderCurrentFormat` → `GetDataFromStream` |
| 进应用 | `DT+0x2EA18 → … → +0x2E744 → +0x2FA21 → +0x3A97F → +0x5FF95` | `CDataPackageView::GetData → … → CDataFormat::s_InvokeDelegate` |
| **等待点** | `DT+0x4C307 → win32u+0xAF64` | **`SHProcessMessagesUntilEventsEx` → `NtUserMsgWaitForMultipleObjectsEx`** |

**格式证据**：栈中 `RenderFormat` 保存的 EDX、`RenderCurrentFormat`/`GetDataFromStream` 的 `FORMATETC` 均为 `cfFormat=0xC0F7`、`tymed=4`（`IStream`）。
`0xC0F7` 即已注册格式 **`PNG`** ——已独立复核：本会话调用 `RegisterClipboardFormatW("PNG")` 返回 **0xC0F7**（同一 atom），`GetClipboardFormatNameW(0xC0F7)` 回读为 `PNG`。

**等待证据**：`DT+0x5FEFD` 调用供数委托；`0x5FF53` 读取请求对象 `+0x68` 的句柄，非空才进入 `0x5FF90` 的等待；`0x4C2F8–0x4C300` 分别传入超时、句柄数组、数量。四次现场均为 `EDI=1`、`R14=栈顶+0xD8`、数组首项 `0x10B8`、**`EBX=0x57E40`（360000 ms）**。

**延迟完成对象**：`CDataProviderDeferral` 初始化在 `0x4BCE9` 创建初始无信号、手动复位事件，`0x4BD17` 存入 `+0x40`；`CDataProviderRequest::GetDeferral`（`0x2FC22/0x2FC26`）将其复制到请求 `+0x68`；`CDataProviderDeferral::Complete`（`0x21DD1`）调用 `SetEvent`。

**不能据此认定"固定 360 秒超时"**：实参预算确实是 360 秒，但本次恢复比预算到期早约 4 秒（356.08 s vs 360 s）；未采到函数返回值，无法区分"事件被置位"、"消息处理"或其它提前结束路径。

---

## 5. 机制结论（证据分级）

| 结论 | 等级 | 依据 |
|---|---|---|
| 持锁者是应用自身，持锁窗口为 `CLIPBRDWNDCLASS`，属主线程即前后两次写读的线程 | **已证实** | 事件 B 探针 + 事件 C 转储/日志（TID 33276 一致） |
| 阻塞发生在**确认浮层的 `Clipboard.Flush`** 路径，而非退出清理路径 | **已证实** | 事件 C 四份栈 + EXE 内两条独立错误串（`0x168F30` 浮层 / `0x161BA0` 退出） |
| OLE 在持有剪贴板期间索取的格式是 **PNG（0xC0F7，IStream）** | **已证实** | 栈中 FORMATETC + `RegisterClipboardFormatW("PNG")=0xC0F7` 独立复核 |
| 实际等待点是 **等待 PNG 请求的 `DataProviderDeferral` 完成事件**（消息泵内 `NtUserMsgWaitForMultipleObjectsEx`，预算 360 s） | **已证实**（栈 + 参数） | 事件 C 栈帧与寄存器参数 |
| 应用的数据提供回调**已经返回**，所以不是渲染/编码卡住 | **已证实** | 栈已越过 `s_InvokeDelegate` 回到等待层 |
| **不是**卡在渲染器的 SRW 锁上 | 已排除（原静态推测不成立） | 四份栈均无 SRW 等待帧 |
| 谁申请了 Deferral、为何迟迟不 Complete、最终由什么唤醒 | **未判定** | 无返回值、无独立内核对象所有者信息 |
| 事件 A / B 与本机制相同 | **推断**（强） | 三次日志形态完全一致；但 A/B 无栈 |

---

## 6. 日志口径说明（避免误导工程师）

`Kernel-Clipboard/Operational` 的 705 **不是逐次写流水账**：本机实现按进程分槽计时、比较常数 `0x7530`（30 s），同进程 30 s 内的重复写不会各自成条；706 才带序列号。

因此：
- **不要**用"出现第二条 705"推断"复制了两次"；
- 正常单次复制本身就包含多次 `SetClipboardData`（`RenderFormat` 会回写），其表现为"自身读 → 外部读 +2"；三次事故与 164 个正常实例的 +2 完全相同；
- 事故中"第二次 705"是**停顿足够长（>30 s）后才再次可见**的结果。

---

## 7. 发生率与"为什么自动化没复现"

- 5 天日志内 **167** 个截图进程实例，**3 个**出现该形态（12-11、12-12 两次），约 1.8%（非独立试验，仅界定量级）。
- 受控 30 次"模式菜单 → 全屏 → 立即写盘退出"**0 命中**：该路径在写入后 0.3 秒内退出，**不经过确认浮层的 Flush 分支**。
- 因此后续复现应走**浮层确认路径**（`Win+Shift+S` → 拖拽 → 浮层），而不是全屏直达。

---

## 8. 期望行为

1. 在持有 Win32 剪贴板期间，不得等待可能长期不完成的延迟完成事件；等待应有**短的、可预期的上限**（例如 1–2 秒），超时后必须释放剪贴板并退出；
2. `Clipboard.Flush` 的 Deferral 生命周期应有配对保证：若提供方（应用自身）不再需要该 Deferral，应立即 `Complete`；
3. 任何情况下不得在**无 UI、无提示**状态下阻塞全系统复制/粘贴；
4. 该路径失败时应留下可诊断记录（当前完全静默，连错误串都未落到任何日志）。

---

## 9. 给工程师的复现与取证方法（已在本次验证有效）

1. 每 200 ms 读 `GetOpenClipboardWindow()`（**不要**调用 `OpenClipboard`，避免自身干扰），窗口/PID/TID 连续相同且通过包路径校验即判定为事件；
2. 事件内约第 2 / 10 / 45 秒各抓一份小型转储（线程栈 + 模块 + 线程信息流），并在采样前后做 Wait Chain Traversal；
3. WinDbg：`.symfix` / `.reload` / `~* kb`，按日志 TID（十进制转十六进制）定位线程；
4. 期望栈与本次一致：`FlushViaUser32Render → GetClipboardData → RenderFormat → s_InvokeDelegate → SHProcessMessagesUntilEventsEx`；
5. 取证期间**不要强杀进程、不要清空剪贴板**（进程一退，锁即释放，现场消失）。

> 本次三份转储与等待链日志的路径已由本机核对存在（各 221,716 字节，17:08:24/17:08:32/17:09:07），因可能含隐私数据不随报告分发。

---

## 10. 与近似已登记问题的边界

1. **WindowsAppSDK #6860**：需 PID 复用 + 互斥体泄漏，症状是永久不出浮层、每次按键多留一个 hung 进程；本问题浮层正常、单进程、数百秒后自愈。
2. **本机 11-09 事件**（旧版 `11.2608.41.0`）：那是 WSLg `msrdc.exe` 占锁导致应用复制时以 `ucrtbase 0xc0000409` 崩溃；本次无第三方占锁、无崩溃。
3. **26H2 全局 atom 表耗尽**（Q&A 6096471）：需数天 uptime、表现为调用失败但无人持锁。
4. **Build 26320.10137 官方 release notes** 未把剪贴板或截图工具列为已知问题。
5. 三次事件均可在 `Kernel-Clipboard/Operational` 与 `AppModel-Runtime/Admin` 按 PID + 进程创建时间复核；第三次另有转储。

---

## 11. English Summary

**Title:** Snipping Tool 11.2610.23.0: the confirmation-overlay clipboard flush waits for a PNG `DataProviderDeferral` while holding the Win32 clipboard, blocking copy/paste for 135–356 s.

Three occurrences were observed on one machine (Windows 11 26H2 Insider Beta, OS 26320.10137, Snipping Tool 11.2610.23.0):

| event | first write | self-read seq | gap | recovery write | external read | stack |
|---|---|---|---|---|---|---|
| A 12-11 | 20:37:19.983 | 310 | **135.589 s** | 20:39:35.572 | 312 | no |
| B 12-12 | 13:52:21.994 | 169 | **181.925 s** | 13:55:23.919 | 171 | probe only |
| C 12-12 | 17:07:13.760 | 974 | **356.080 s** | 17:13:09.840 | 976 | **4 minidumps** |

For event C, four minidumps over ~212 s show an identical 33-frame stack on the holding thread (PID 23408 / TID 33276):

```
SnippingTool.exe+0x29DDE (confirmation-overlay flush)
 → EXE+0x2E664 (Clipboard.Flush dispatch)
 → DT+0x6C880 / ole32+0x26A0F..0x26BA6 / ole32+0x3D5A8
   (CClipboardStatics::Flush → OleFlushClipboard → OleFlushClipboardInternal → FlushViaUser32Render)
 → USER32!GetClipboardData → win32u!NtUserGetClipboardData → kernel callback
 → ole32+0x27B71 → +0x3A774 → +0x38A65 → +0x85669
   (ClipboardWndProc → RenderFormat → RenderCurrentFormat → GetDataFromStream)
 → DT+0x2EA18 → … → +0x3A97F → +0x5FF95   (… → CDataFormat::s_InvokeDelegate)
 → DT+0x4C307 → win32u+0xAF64             (SHProcessMessagesUntilEventsEx → NtUserMsgWaitForMultipleObjectsEx)
```

The requested format is `cfFormat = 0xC0F7`, `tymed = 4` (IStream); `0xC0F7` is the registered clipboard format **`PNG`** (verified independently: `RegisterClipboardFormatW("PNG")` returns `0xC0F7` in the same session). The wait is `WaitForMultipleObjectsEx` on one handle with a timeout argument of `0x57E40` = **360000 ms**; the actual recovery happened ~4 s before that budget expired, so no fixed timeout is claimed.

The app's data-provider callback has already returned — the stall is the deferred-completion event, i.e. somebody obtained a `DataProviderDeferral` for the PNG request and did not complete it promptly. Who obtained it and why it completed late is **not** determined.

Frequency: 3 out of 167 Snipping Tool process instances in five days (~1.8%). Automated captures that use the mode-menu full-screen path exit within 0.3 s and do **not** pass through the confirmation-overlay flush, hence 30 controlled runs did not reproduce it.

**Expected:** never wait on a potentially-uncompleted deferral while holding the clipboard; bound any such wait to a short, documented interval and release the clipboard on expiry; never block system-wide copy/paste silently with no UI.

---

*所有时间线可在 `Microsoft-Windows-Kernel-Clipboard/Operational`（705/706）与 `Microsoft-Windows-AppModel-Runtime/Admin`（201/217）中按 PID + 进程创建时间复核；事件 C 另有本地小型转储可核对栈帧。*
