# Fn+F7 切内屏显卡 · 已验证方法

真机双向验证通过（2026-12-12，Alienware 17 R4 / i7-7700HQ / GTX 1060 / Windows 11）。

## 一句话原理

不需要 AWCC、不需要 WMI、不写注册表、不模拟按键。真正干活的就是一次 IOCTL：

```
结构体 CPL_ControlMethod { char name[4]="SWUV"; int argument=0; int returnData; }  // 12 字节，Pack=1
DeviceIoControl(hDev, 0x22200C, in12, out12)   // 设备 \\.\DosCPLEMSC
```

`SWUV` 是 **toggle**：同一调用在两个方向上都在用。发完 + 重启才生效。

## 三步复现（PowerShell，管理员）

```powershell
cd 到本包所在目录
.\tools\f7-flow.ps1 -Action status     # 看当前模式 + EMSC 驱动是否就绪 + 上次切换是否闭环
.\tools\f7-flow.ps1 -Action switch     # 下发 SWUV，落盘待验收记录
# —— 手动重启 ——
.\tools\f7-flow.ps1 -Action status     # 应显示"已生效"
```

想连按 F7 观察，不改脚本：`.\tools\f7-flow.ps1 -Action watch -Auto`

只看模式、什么都不改：`.\tools\gfx-mode-check.ps1`

## 判据（唯一可信的）

看 **DISPLAYCONFIG 的活动显示路径**，也就是"设置 → 显示 → 高级显示"里那句"连接到 XXX"。

| 模式 | 内屏挂在哪 | 特征 |
|---|---|---|
| Hybrid / Optimus | Intel HD 630 | NVIDIA 的 Availability = 8（Off Duty） |
| Discrete | NVIDIA GTX 1060 | 刷新率 60.002Hz，outputTechnology = 11（eDP 内嵌） |

**不要用返回值判成败**：`SWUV`、`ZZZZ`、`@AAA` 实测全部返回 1，返回 1 只说明 IOCTL 送达。也不要看"设备管理器里两块显卡在不在"——Discrete 模式下两个节点同时存在。

## 五个坑

1. **别连点**：toggle 语义，原厂弹框点一次 + App 再发一次 = 切了两次 = 没切。用 pending 记录互斥。
2. **模式 Unknown 时不下发**：合盖/内屏熄灭时活动路径里没有内屏，方向会判错。
3. **外接屏不跟随**：切换只改内屏走哪块 GPU，HDMI/mDP 路径不变，别当成没生效。
4. **切换前退出 AWCC**：AWCC 正在跑风扇/超频配置时个别机器会重载显示驱动。
5. **重启交给用户**：不要自己 `shutdown /r`，用 `InitiateSystemShutdownExW(..., forceAppsClosed: false, ...)` 或界面上引导。

## 文件说明

| 文件 | 作用 |
|---|---|
| `src/GfxMode.cs` | P/Invoke `EMSC.dll!ControlMethod`，12 字节结构体，`DriverReady()` / `SwitchToDiscrete()` / `Send(name,arg)` |
| `src/DisplayTopology.cs` | 判据层：读 DISPLAYCONFIG 活动路径，内屏挂 NVIDIA = Discrete，挂 Intel = Hybrid |
| `src/GfxSwitchService.cs` | 流程层：落盘 pending、下发、开机自检、重试、日志（`%ProgramData%\AlienBridge\`） |
| `src/GfxHotkey.cs` | 低层钩子抓 F7（vk=0xFF scan=0x39），只置位不吞键 |
| `tools/f7-flow.ps1` | 命令行版全流程，不装 .NET SDK 也能验 |
| `tools/gfx-mode-check.ps1` | 只读：打印活动/非活动显示路径 + 模式判定 |
| `tools/gfx-switch-test.ps1` | 原始验证脚本：默认自检，`-Apply` 才下发，`-Reboot` 顺带重启 |
| `docs/09-gpu-switch-emsc.md` | 逆向全过程 + 双向实证记录（含弹框文案对比） |
| `docs/10-app-integration.md` | App 集成：HTTP 接口、内嵌确认条、三种 F7 接管策略 |
| `docs/07-fn-keys.md` | Fn 全键码表（F1~F12） |

## 硬件/系统前提

- 机器要有 `C:\Windows\System32\EMSC.dll` 与 `C:\Windows\System32\drivers\EMSC.sys`（Dell 随机驱动），设备节点 `ACPI\CPL0004`
- 需要管理员权限（要打开 `\\.\DosCPLEMSC`）
- 只在 Windows 存在这条链；macOS 没有 EMSC，也没有 mux API

## 风险

写的是固件/EC 侧标记，重启后生效，没有撤销按钮。回退就是再发一次 `SWUV` + 重启（已验证）。最坏情况 EC 标记卡死需要清 CMOS，所以第一次动之前确认能进 BIOS。