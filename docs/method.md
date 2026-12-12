# 采集与判读方法

本文件说明这份证据是怎么取得的、别人怎么复现、以及有哪些容易踩的坑。所有操作**只读**，不需要管理员权限，不需要驱动，不改系统设置。

## 0. 三条硬约束

1. **不要用 `OpenClipboard` 做探测**。探测本身会占用剪贴板，与被测进程争锁，我最初那版脚本因此把一次正常写入从 1.3 s 拖到 16.8 s，属于自干扰。
2. **不要在取证期间强杀进程或清空剪贴板**。进程一退，剪贴板立即释放，现场消失。
3. **转储不要外发**。它是"刚截过屏"进程的内存快照，可能含屏幕像素、剪贴板内容与凭据痕迹；只在本地保留。

## 1. 两阶段采集

### 阶段一：低干扰发现（`scripts/clip-watch.ps1`）

每 400 ms 读一次 `GetOpenClipboardWindow()`、`GetClipboardSequenceNumber()`、`SnippingTool` 进程列表；当持锁窗口持续 ≥1.5 s 时记一条 `LOCK-START`，之后每 5 s 记 `LOCK-HELD`，释放时记 `LOCK-END` 与总时长。

期望的正常基线（同一台机器、同一版本）：

| 指标 | 正常值 |
|---|---|
| overlay 出现 | 386–568 ms |
| overlay → 写剪贴板 | 1297–1353 ms（±3%） |
| 写剪贴板 → 进程退出 | 269–537 ms |
| 可测持锁 | 低于 ~100 ms 采样分辨率 |

一次事故的取值与上表相差 3 个数量级（135–356 s），所以判据很干净。

### 阶段二：现场取证（`scripts/watch_snip.py --dump`）

判定持锁后，在同一持锁窗口内约第 2 / 10 / 45 秒各抓一份**小型转储**（线程栈 + 模块 + 线程信息流），并在每次前后做 Wait Chain Traversal。选择小型而非全量，是为了减小体积与自身扰动。

## 2. 符号与判读

```
.symfix                       # 指向 https://msdl.microsoft.com/download/symbols
.reload
~* kb                         # 全线程栈
```

`SnippingTool.exe` **没有**公开 PDB（实测 msdl 返回 404），因此应用帧只有 `模块+RVA`；`Windows.ApplicationModel.DataTransfer.dll` / `ole32.dll` / `combase.dll` **有**公开符号（HTTP 200），能出函数名。`win32u` / `user32` / `ntdll` 亦可用公开符号。

判读表（本机实测结论）：

| 栈的形状 | 结论 |
|---|---|
| `NtUserMsgWaitForMultipleObjectsEx` ← `SHProcessMessagesUntilEventsEx` ← `s_InvokeDelegate` | 在等 DataProvider 请求的**延迟完成事件**（本次命中） |
| `RenderFormat → RenderCurrentFormat → GetDataFromStream` 下方有渲染/SRW 锁帧 | 渲染器或锁争用 |
| `RemoveClipboardDataObject` / `CloseClipboard` | 清理与通知阶段 |
| 完全没有 `Flush` 帧 | 不是 flush 路径，需重新确认入口 |

**判据三态**：能指出具体等待函数且四份样本一致 → 已证实；帧对不上 → 排除；只采到一份或参数不全 → 未判定。

## 3. 已验证的辅助判据

```powershell
# 栈里的 cfFormat 0xC0F7 就是 PNG（不是猜的）
Add-Type -MemberDefinition '[DllImport("user32.dll",CharSet=CharSet.Unicode)]public static extern uint RegisterClipboardFormat(string n);' -Name F
[F]::RegisterClipboardFormat("PNG")      # 期望 0xC0F7 = 49399

# 模块版本必须与报告一致，否则 RVA 会偏移
(Get-Item "$env:WINDIR\System32\Windows.ApplicationModel.DataTransfer.dll").VersionInfo.FileVersion   # 10.0.26100.9949
```

## 4. 坑

| 坑 | 说明 |
|---|---|
| 705 是**限频**日志 | 按进程分槽计时、比较常数 `0x7530`（30 s）。不能用"出现第二条 705"推断"复制了两次" |
| "+2" 是正常现象 | 单次复制本身会经 `RenderFormat` 回写一次，表现为"自身读 → 外部读 +2" |
| 采样分辨率 | 用 100 ms 轮询得到的"持锁 0–4 ms"只是**低于分辨率**，不是上界 |
| RVA 随版本漂移 | 换构建后必须重新核对；本仓库的偏移仅对应 `11.2610.23.0` + `26320.10137` |
| 自动化路径不对 | 用"模式菜单 → 全屏"直达截图不会经过确认浮层 flush，30 次也不会中；必须走 `Win+Shift+S → 拖拽 → 浮层` |
| 转储隐私 | 见 §0 第 3 条 |

## 5. 事件来源对照

| 数据 | 系统日志 | 事件 ID |
|---|---|---|
| 剪贴板写入 / 读取 | `Microsoft-Windows-Kernel-Clipboard/Operational` | 705 写、706 读（带序列号） |
| 进程创建 / 容器销毁 | `Microsoft-Windows-AppModel-Runtime/Admin` | 201 创建、217 销毁 |
| 包版本变化 | `Microsoft-Windows-AppXDeploymentServer/Operational` | 617 / 638 / 400 |

按 `PID + 进程创建时间` 可以把同一进程的所有事件归组——`scripts/kclip_instances.py` 就是这么算的（167 实例 / 3 异常）。
