# Windows 11 Snipping Tool holds the clipboard open for 135–356 s

**English summary** → [docs/report-en.md](docs/report-en.md) · 中文报告 → [docs/report-zh.md](docs/report-zh.md)

一个可复现取证的 Windows Insider 缺陷记录：**截图工具在确认浮层的剪贴板刷新（`Clipboard.Flush`）期间，等待一个 PNG 延迟完成事件（`DataProviderDeferral`），同时持有 Win32 剪贴板打开状态**，导致全系统复制/粘贴不可用 135–356 秒。

| 项 | 值 |
|---|---|
| 应用 | `Microsoft.ScreenSketch` **11.2610.23.0**（2026-12-04 构建，Store 签名） |
| 系统 | Windows 11 **26H2 Insider Beta**，`OS 26320.10137`（KB5135634） |
| 观测 | 同一台机器 5 天内 **3 次**：135.589 s / 181.925 s / **356.080 s** |
| 现场证据 | 第三次事件取得 **4 份小型转储**，持锁线程 33 帧栈四次完全一致 |
| 发生率 | 167 个截图进程实例中 3 个（≈1.8%，非独立试验，仅界定量级） |

## 一句话机制

```
SnippingTool.exe（确认浮层 flush）
  → CClipboardStatics::Flush → OleFlushClipboard → OleFlushClipboardInternal → FlushViaUser32Render
    → GetClipboardData(PNG, cfFormat 0xC0F7, tymed=IStream)
      → WM_RENDERFORMAT → RenderFormat → 应用提供回调（已返回）
        → SHProcessMessagesUntilEventsEx → NtUserMsgWaitForMultipleObjectsEx   ← 等待 PNG 请求的 Deferral 完成事件
```

期间 OLE 持有剪贴板，其他进程 `OpenClipboard` 全部失败；进程 `Responding=True`、线程空闲、无 WER/AppHang，因此用户无感直到粘贴失败。

## 证据强度

| 结论 | 等级 |
|---|---|
| 持锁者是应用自身（`CLIPBRDWNDCLASS`，属主线程 = 前后写读同一线程） | 已证实（探针 + 转储/日志） |
| 阻塞在**确认浮层** flush 路径（非退出清理） | 已证实（四份栈 + EXE 内两条独立错误串） |
| 索取格式为 **PNG**（`0xC0F7`，`IStream`） | 已证实（栈中 FORMATETC + `RegisterClipboardFormatW("PNG")=0xC0F7`） |
| 等待点为 `NtUserMsgWaitForMultipleObjectsEx`，超时实参 `0x57E40`（360000 ms） | 已证实（栈 + 寄存器） |
| 不是卡在渲染器 SRW 锁上 | 已排除（四份栈均无该等待帧） |
| 谁取得 Deferral、为何未及时 `Complete`、最终由什么唤醒 | **未判定** |
| 前两次事件与本机制相同 | 推断（日志形态完全一致，但无栈） |

## 本仓库包含 / 不包含

**包含**：调查报告（中/英）、事件时间线、33 帧栈（模块 RVA + 模块版本 + 转储 SHA256）、采集方法、只读监测与复现脚本。

**不包含（有意排除）**：

- ❌ **任何内存转储 / ETL**：转储是「刚截过屏」的进程快照，可能含屏幕内容、剪贴板内容与凭据痕迹。仅在本地保存，不随仓库分发。
- ❌ 原始事件日志导出（部分 AppX 事件含用户 SID）。
- ❌ 机器名、用户名、安装路径等可识别信息；本文与脚本内的路径均为占位或 `%TEMP%`。

## 自行核对（3 条命令）

```powershell
# 1) 本机是否也有这种形态：统计截图进程实例里出现 2 条 705 的
Get-WinEvent -FilterHashtable @{LogName='Microsoft-Windows-Kernel-Clipboard/Operational'; StartTime=(Get-Date).AddDays(-5)} |
  Out-File $env:TEMP\kclip.txt; python scripts\kclip_instances.py $env:TEMP\kclip.txt   # 需 csv 列 TimeCreated/Id/Message

# 2) 现场确认"PNG 就是这个格式号"
Add-Type -MemberDefinition '[DllImport("user32.dll",CharSet=CharSet.Unicode)]public static extern uint RegisterClipboardFormat(string n);' -Name F
[F]::RegisterClipboardFormat("PNG")   # 期望 0xC0F7 (49399)

# 3) 持续观测（只读，不调用 OpenClipboard）
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\clip-watch.ps1 -Minutes 60
```

## 目录

```
docs/report-zh.md     中文完整报告（含 Feedback Hub 粘贴版与英文摘要）
docs/report-en.md     英文完整报告
docs/method.md        采集与判读方法（含 WinDbg 步骤、判据、踩坑）
data/events.csv       3 次事件的时间线（时间/PID/TID/序列号/来源）
data/stack-1707.txt   33 帧栈 + 模块版本 + 4 份转储的 SHA256
scripts/clip-watch.ps1      只读持锁监测（记录持锁者、时长、进程/窗口状态）
scripts/repro-30.ps1        标准化复现扫描（全屏截图 ×N，记录每轮耗时与持锁）
scripts/kclip_instances.py  事件日志解析（166→167 实例口径的来源）
scripts/watch_snip.py       持锁触发时自动取小型转储 + 等待链（采集用）
```

## 上游提交通道

- **Feedback Hub（已提交，2026-12-12）**：https://aka.ms/AA14n9qn
  · feedback id `c3ad54f8-c2c9-4a4a-aaeb-9f29d247d54e`（contextid 973, form 1）· 通道：Windows Insider Beta / `OS 26320.10137` / `SnippingTool 11.2610.23.0`
- 公开讨论帖：`<pending>`（计划发 Microsoft Q&A，并在正文引用本仓库与上述 Feedback Hub 链接）

## 免责与许可

这是一份**独立用户观察记录**，不是微软的官方结论；不含对根因责任方的断言（不指向显卡驱动、第三方剪贴板管理器或某一处漏调的 `Complete`）。仅在下列环境复现：`SnippingTool.exe 11.2610.23.0` + `OS 26320.10137`；其他版本请自行核对模块版本与 RVA，更新后偏移会变。

- 文档：CC BY 4.0　·　脚本：MIT（见 [LICENSE](LICENSE)）
