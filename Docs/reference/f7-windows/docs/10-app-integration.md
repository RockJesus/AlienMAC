# 10 · App 集成：Fn+F7 切内屏显卡（完整流程）

本文是把 `docs/09` 的逆向结论落成 App 代码的最后一环。目标行为：

> 按下 Fn+F7（或点 App 里的按钮）→ App 内嵌确认条 → 下发命令 → 提示重启 → 重启后 App 自检 → 生效就报成功，没生效给"再试一次"。

命令本身只有一条：`EMSC ControlMethod("SWUV", 0)`，**toggle 语义，双向都在用**（已真机双向验证，见 `docs/09` 第 5、6 节）。

---

## 1. 数据流

```
Fn+F7 ──EC──► vk=0xFF scan=0x39 ──► GfxHotkey（低层钩子，只知情不拦）
                                      │  F7Pressed
                                      ▼
                          GfxSwitchService.UiRequestPending = true
                                      │  页面每 2s 轮询 GET /gfx/status
                                      ▼
                     主界面内嵌确认条（不是弹窗）："切到性能模式？ [切换并重启] [忽略]"
                                      │  POST /gfx/switch
                                      ▼
             写 %ProgramData%\AlienBridge\gfx-pending.json → EMSC "SWUV"
                                      │
                                    重启
                                      ▼
             App 启动 → GfxSwitchService.ResolvePending()
                   读 pending + DISPLAYCONFIG 实际模式 → 判定 Applied / NotApplied
                                      │
                     NotApplied → 界面提示"再试一次"（POST /gfx/retry）
```

## 2. 代码文件

| 文件 | 职责 |
|---|---|
| `src/AlienBridge/Bridge/GfxMode.cs` | P/Invoke 层：`EMSC.dll!ControlMethod`，12 字节结构体（4+4+4，Pack=1） |
| `src/AlienBridge/Bridge/DisplayTopology.cs` | **判据层**：DISPLAYCONFIG 活动路径 → 内屏挂 NVIDIA = `Discrete`，挂 INTEL = `Hybrid` |
| `src/AlienBridge/Bridge/GfxSwitchService.cs` | 流程层：落盘待验证记录、下发、开机自检、重试、日志 |
| `src/AlienBridge/Bridge/GfxHotkey.cs` | F7/F6 钩子，只置位不吞键 |
| `src/AlienBridge/Program.cs` | 新增 `GET /gfx/status`、`POST /gfx/switch`、`POST /gfx/retry`、`POST /gfx/dismiss` |
| `tools/f7-flow.ps1` | 同一套逻辑的命令行版，**不装 SDK 也能验**（`-Action status|switch|watch`） |

`DisplayTopology` 里内屏的识别顺序：`outputTechnology == 11`（eDP 内嵌）优先，EDID 名 `AUO109D` 兜底。换机器只改兜底名。

## 3. 三种触发策略（先选一个，不要混用）

| 方案 | 做法 | 代价 |
|---|---|---|
| **A. 不接管 F7**（最稳） | 让 Dell 原厂弹框继续工作，App 只做"开机后自检 + 状态显示"，切换入口放 App 里一个按钮 | 两套 UI 并存，用户可能点错 |
| **B. App 独占 F7** | `tools/alert-toggle.ps1 -Action rename` 把 `AWUserAlertMessage.exe` 改名 → Dell 不再弹；F7 由 `GfxHotkey` 接管 | 改动了原厂组件，Dell OSD 更新会还原；重装/升级需重新改名 |
| **C. 自定义热键** | F7 保持原厂，App 用 `Ctrl+Alt+G`（自己注册）触发 | 用户习惯改不了 F7，但零冲突 |

代码里 `GfxHotkey` 默认启用但只置位（等价 A 的补充）：即使走 A，也能在页面上显示"你刚按了 F7，原厂弹框会处理"的提示。走 B 时记得先跑改名脚本，否则会出现两个确认框。

## 4. 重启这件事

不要由桥进程自己调 `shutdown /r`：

- 在本机的自动化环境里会被高危策略拦（实测多次）；
- 更重要的是会丢用户没保存的工作。

做法是 App 内嵌确认条上的按钮引导用户重启，或者用原生 API 带保存提示：

```csharp
// 需要 SeShutdownPrivilege（进程已提权则无需额外申请）
[DllImport("advapi32.dll", SetLastError = true)]
static extern bool InitiateSystemShutdownExW(string machine, string message,
    uint timeout, bool forceAppsClosed, bool rebootAfterShutdown, uint reason);

InitiateSystemShutdownExW(null, "正在切换到性能模式，10 秒后重启", 10, false, true, 0x80000000);
```

`forceAppsClosed: false` 让系统给用户保存机会，比 `shutdown /r /f` 安全。

## 5. 网页侧（内嵌确认条，不用系统对话框）

```js
const B = 'http://127.0.0.1:8731';
let lastShown = 0;

async function pollGfx() {
  const s = await (await fetch(B + '/gfx/status')).json();

  // 主界面角标：当前显卡模式
  badge.textContent = s.mode === 'Discrete' ? '性能模式（独显直连）' : '省电模式（核显）';

  // 开机自检结果，只提示一次
  if (s.lastResult === 'Applied') toast('显卡模式已切换成功');
  if (s.lastResult === 'NotApplied') showRetry(s.lastMessage);

  // F7 命中：显示内嵌确认条，2 秒内不重复弹
  if (s.uiRequestPending && Date.now() - lastShown > 2000) {
    lastShown = Date.now();
    banner.hidden = false;
    banner.querySelector('.target').textContent = s.mode === 'Discrete' ? '省电模式' : '性能模式';
  }
}

document.querySelector('#gfxGo').onclick = async () => {
  const r = await fetch(B + '/gfx/switch', { method: 'POST' });
  const j = await r.json();
  banner.hidden = true;
  if (!r.ok) return toast('下发失败：' + j.reason);
  confirmReboot();          // 内嵌二次确认：“已下发，需重启生效” [立即重启] [稍后]
};

setInterval(pollGfx, 2000);
```

`POST /gfx/switch` 返回的 `reason` 取值：`emsc-not-ready`（EMSC 驱动没起来）、`mode-unknown`（内屏不在活动路径，比如合盖）、`ioctl-failed`（IOCTL 没送达）。

## 6. `/gfx/status` 字段

| 字段 | 含义 |
|---|---|
| `mode` | `Hybrid` / `Discrete` / `Unknown` |
| `label` | 中文说明，直接显示 |
| `driverReady` | EMSC 驱动是否就绪（`IsLoadEMSCDriverState()==1`） |
| `pendingVerify` | 是否有未闭环的切换请求（有 = 上次发了但还没重启验收） |
| `lastResult` | `Applied` / `NotApplied` / `GaveUp` / `None` |
| `lastMessage` | 给人看的一句话 |
| `uiRequestPending` | F7 刚被按下，等页面显示确认条 |
| `paths` | 活动/非活动显示路径明细（GPU、显示器、刷新率、outputTechnology） |

## 7. 边界与坑

1. **返回码没有判定意义。** `rc=1` 只代表 IOCTL 送达；`ZZZZ`、`@AAA` 同样是 1。别用它判成败，只用重启后的 DISPLAYCONFIG。
2. **不要连点。** `SWUV` 是 toggle：原厂弹框点一次 + App 再发一次 = 切了两次，等于没切。App 里对同一 pending 请求做互斥（`pendingVerify == true` 时禁用按钮）。
3. **`Unknown` 时不下发。** 合盖/内屏熄灭时活动路径里可能没有内屏，方向判断会错。
4. **外接屏不跟随。** 切换只影响内屏走哪块 GPU；HDMI/mDP 外接在 Hybrid 下由独显直出，切到 Discrete 后路径不变，别当成"外接没生效"。
5. **AWCC 可能抢控制权。** 切模式时如果 AWCC 正在跑风扇/超频配置，个别机器会重载显示驱动；稳妥做法是切换前保存并退出 AWCC 主界面。
6. **改名过的原厂组件、以及 `pendingVerify` 卡住的记录**，都在 `%ProgramData%\AlienBridge\` 下，删掉 `gfx-pending.json` 即可复位，日志在同目录 `gfx-switch.log`。

## 8. 验证清单（本机已跑通）

```powershell
# 1) 看当前模式 + 上次切换是否闭环
.\tools\f7-flow.ps1 -Action status
#   → 当前模式 : Hybrid —— Hybrid / 省电模式（内屏由核显驱动，独显按需）
#   → EMSC 驱动就绪: 1

# 2) 下发（会落盘 pending，然后请手动重启）
.\tools\f7-flow.ps1 -Action switch

# 3) 重启后再跑 status，应显示 “✅ 已生效”

# 4) 想连续试 F7 而不手动敲命令：常驻监听
.\tools\f7-flow.ps1 -Action watch -Auto
```

脚本必须管理员运行；`-Action watch` 命中 F7 后会打印 `[F7] Hybrid -> Discrete` 再下发。

---

相关：`docs/07-fn-keys.md`（Fn 全码表）、`docs/09-gpu-switch-emsc.md`（逆向与双向实证）。