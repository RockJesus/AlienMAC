# 09 · 切显卡（Fn+F7）的真正实现：EMSC ControlMethod "SWUV"

## 结论

Windows 侧切内屏显卡**不经过任何 Dell 服务、不写注册表、不调 WMI**，而是：

```
EC 事件(F7) → AlienwareOn-ScreenDisplay.exe → AWUserAlertMessage.exe "57 1"
   → 用户点 [Restart Now]
   → AWUserAlertMessage.exe 构造 CPL_ControlMethod{ "SWUV", 0, 0 }
   → EMSC.dll!ControlMethod(&struct)          ← 真正干活的一步
   → DoExitWin(1) 重启
```

也就是说：**谁能调用 `EMSC.dll!ControlMethod("SWUV")`，谁就等于点了那个 Restart Now。**
我们的 App 直接调它即可，不必依赖 OSD，也不用模拟按键。

## 逆向出来的关键事实

| 项 | 值 |
|---|---|
| 模块 | `C:\Windows\System32\EMSC.dll`（x64，920 KB）/ `SysWOW64\EMSC.dll`（x86，572 KB） |
| 导出 | `ControlMethod`、`ControlMethodEx`、`EMSCEvaluate`、`EMSCEvaluateEx`、`EMSCEvaluatePt`、`IsLoadEMSCDriverState`、`ReadMEMORY(_ULONG)`、`WriteMEMORY(_ULONG)` |
| 调用约定 | **cdecl**，单参数 = 结构体指针，返回 DWORD |
| 结构体 | `.CPL_ControlMethod`：`byte MethodName[4]`（FieldMarshal = `FIXEDARRAY(4)`，**内联 4 字节**）+ `int argument` + `int returnData` = **12 字节**，无填充 |
| 命令字 | `53 57 55 56` = ASCII **`"SWUV"`**，`argument = 0` |
| 驱动 | `C:\Windows\System32\drivers\EMSC.sys`（EMSC 1.0.0.5，2016/8/18，WDF 驱动） |
| 设备 | `ACPI\CPL0004`（Alienware Embedded System Control） |
| 驱动内部 IOCTL | `IOCTL_CPLEMSC_CONTROLMETHOD` / `..._CONTROLMETHODEX` / `..._CONTROLMETHODCOMPLEX` / `READ_PORT` / `WRITE_PORT`（`EMSC.sys` 里可见的调试串） |

x86 反汇编（`0x10001830`，`ControlMethod` 本体）：

```
mov eax, [ebp+8]      ; 结构体指针
push eax
lea ecx, [ebp-0x10]   ; 内部对象（构造/析构包着）
call 0x1000120d       ; 真正的实现
...
ret                   ; 无立即数 → cdecl
```

x64 同理，只取 `rcx` 一个参数。`IsLoadEMSCDriverState()` 返回 1 表示驱动已就绪——**本机实测返回 1**。

## 已交付代码

- `src/AlienBridge/Bridge/GfxMode.cs` — 正式模块
  - `GfxMode.DriverReady()` → 驱动是否就绪
  - `GfxMode.SwitchToDiscrete()` → 就是 `Send("SWUV", 0)`
  - `GfxMode.Send(name, arg)` → 任意 4 字符 EMSC 方法（预留给其它 EC 功能）
- `tools/gfx-switch-test.ps1` — 命令行验证脚本
  - 默认只自检；`-Apply` 才下发；`-Reboot` 顺带重启
  - 本机自检已通过：DLL 加载 OK、驱动就绪 = 1、结构体 12 字节

App 里接 F7 就三行：

```csharp
if (GfxMode.DriverReady() && 用户点了确认)
{
    GfxMode.SwitchToDiscrete();   // 与 Dell 弹框点 Restart Now 完全等效
    // 然后按你的策略重启：InitiateSystemShutdownEx 或 DoExitWin 等价物
}
```

## 风险与回退（必须知道）

1. **写的是固件/EC 侧标记**，重启后才生效；不存在"撤销"按钮。
2. **反向命令尚未验证**。已确认的只有 `"SWUV" + argument=0`（Hybrid → Discrete）。
   回退尝试顺序（从便宜到贵）：
   - `Send("SWUV", 1)` —— 若固件用 argument 选方向，这就是回退；**未验证**；
   - 再按一次 F7（若固件是 toggle 语义）；
   - AWCC 里的显卡模式开关 / BIOS 里恢复默认；
   - 最坏情况：EC 标记卡死，需清 CMOS 或刷 BIOS。
   → 所以**第一次真机验证前，先确认 BIOS 可进、CMOS 可清**。
3. 调用需要**管理员权限**（要打开 `\\.\` 设备），普通用户下 `ControlMethod` 会返回非 0。
4. 这条链**只在 Windows 存在**：macOS 没有 EMSC，也没有 mux API，macOS 侧仍只能"写标记 → 重启 → OpenCore 加载不同配置"（见 docs/08）。若真想用 F7 切 macOS 的显卡，F7 只能是"改配置 + 重启"的触发器，物理 mux 切不了。
5. Dell 自己的弹框还会照旧弹（F7 是 EC 直接触发的）。想只留自己的 UI，用 `tools/alert-toggle.ps1 -Action rename` 把 `AWUserAlertMessage.exe` 改名屏蔽（可 `-Action restore` 还原）。

## 未做/未验证

- 未真机下发 `"SWUV"`（会改固件状态且回退未验证）。
- `argument` 语义、返回码含义（0 = 成功？）未证实。
- `Fn+F6`(scan 0x43) 与 `Fn+F7`(scan 0x39) 的分工未逐一验证。
- 主 OSD 如何判定当前是 Hybrid 还是 Discrete（`sIsHybrid`/`sIsDiscrete`/`GSyncPanel`）未完全解出。
---

## 实测记录（2026-12-12，真机验证通过）

### 1. 调用成功，返回码无判定意义

`ControlMethod` 内部实现（SysWOW64，0x10001bd0 → 0x100014f0）只有一步真活：

```
DeviceIoControl(hDevice, 0x22200C, 输入12字节, 输出12字节, ...)
设备名: \\.\DosCPLEMSC
返回值 = DeviceIoControl 的 BOOL
```

- 12 字节输入与 `CPL_ControlMethod` 结构体大小完全一致，字段布局得到二次确认
- 实测 `SWUV`、`ZZZZ`、`@AAA` 全部返回 `1` → **返回 1 只代表 IOCTL 送达，不代表固件受理**，不能用来判断成败

### 2. 切换确实生效：判据要看"内屏挂在哪块 GPU 上"

第一次判定错误的原因：只看"两块 GPU 是否都在"，而 Discrete 模式下两块设备节点仍会同时存在于设备管理器。
正确判据是 **DISPLAYCONFIG 的活动路径**（即设置 → 显示 → 高级显示里那句"连接到 XXX"）：

| 项 | 下发前基线 | 下发 + 重启后 |
|---|---|---|
| 内屏 AUO109D | 由 Intel HD 630 驱动（Optimus） | **由 NVIDIA GTX 1060 驱动，60.002 Hz，输出技术 11 = eDP 内嵌** |
| Intel HD 630 | 有输出 | Availability=8（Off Duty），无输出、无分辨率 |
| 外接 DELL P2720D | 已有线连接 | 当前未激活（active=0） |

所以 `SWUV + argument=0 + 重启` = 从 Hybrid/Optimus 切到 **Discrete（性能模式，独显直连内屏）**。
判定脚本已改为 `tools/gfx-mode-check.ps1`（读 DISPLAYCONFIG 活动路径，按显示器 EDID 名字归类）。

### 3. 回退命令：就是同一条

对 `AWUserAlertMessage.exe` 全量 IL 扫描（`tools/decomp_cmd_scan.py`），**整个程序只有 `SWUV` 一个 4 字符命令字**，没有 "SWUH"/"SWUD" 之类的反向命令。
→ `SWUV` 是"切到另一边"的语义：再发一次 + 重启即可回到 Hybrid。
印证点：那个弹框在 Hybrid 下写的是 "Switch to Performance Mode"，在 Discrete 下应该会变成切回 Optimus 的说法（待按 F7 确认文案）。

### 4. 现在的可用接口

```csharp
GfxMode.SwitchToDiscrete();   // Send("SWUV", 0)，然后重启 = 切到独显
GfxMode.SwitchToDiscrete();   // 再来一次 + 重启 = 切回 Optimus（同一命令）
```

### 5. 双向性实证（F7 弹框文案对比）

切换后再次按 Fn+F7，Dell 弹框（窗口标题 `GSyncAlert`，进程 `AWUserAlertMessage.exe`）文案发生改变：

| 机器当前状态 | 弹框正文 |
|---|---|
| Hybrid / Optimus | "Switch to **Performance** Mode (Discrete GPU always enabled)" |
| Discrete（已切换） | "Switch to **Power-saving** Mode (Intel GPU enabled by default – Discrete GPU for 3D apps, HDMI or mDP)" |

即：EC 会在弹框里提议"切到另一边"。结合"整个 exe 只有一个 `ControlMethod` 调用点、命令字固定 `SWUV`"，
→ **`SWUV` 是 toggle，同一调用双向生效**；回退 = 再调一次 + 重启，无需别的命令。

附：该弹框正文不在 UI Automation 树里（只能取到两个按钮名），要读文案得用 `PrintWindow` 截图后 OCR/看图。
抓窗口的脚本片段见本节结论下方（FindWindow 取不到时要改用 EnumWindows + GetWindowThreadProcessId 按 PID 枚举）。

### 6. 双向闭环实测通过（2026-12-12，Discrete → Hybrid）

在 Discrete 状态下再次下发 `SWUV`（rc=1，与之前一致）并重启，`tools/gfx-mode-check.ps1` 输出：

```
=== 活动显示路径（GPU | 显示器 | 刷新率） ===
  INTEL   -> 内屏(AUO109D)      60.002Hz
=== 判定 ===
  Hybrid / Optimus：内屏由 Intel HD 630 驱动，NVIDIA 按需参与渲染
```

Win32_VideoController 交叉核对：

| 适配器 | 分辨率 | Availability |
|---|---|---|
| NVIDIA GTX 1060 | 无 | 8（Off Duty） |
| Intel HD 630 | 1920x1080 | 3（Running/Full Power） |

**结论**：`SWUV + argument=0 + 重启` 是真正的双向 toggle，两条路径均在真机验证通过。
App 侧只需一个动作「发送 SWUV → 提示重启」，无需区分方向；切换完成后用 DISPLAYCONFIG 活动路径自检，异常则再发一次回滚。

> 注：重启动作不要由程序自行 `shutdown` 触发（在自动化环境里会被策略拦截），交给用户点确认框更稳。
