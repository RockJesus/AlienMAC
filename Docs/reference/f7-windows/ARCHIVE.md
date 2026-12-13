# F7 显卡切换 · Windows 逆向证据归档（只读参照）

> 来源：Alienware 17 R4（i7-7700HQ / HD 630 / GTX 1060 / Win11）真机逆向 + 双向实证，2026-12-12。
> 本目录是 **Windows 侧原始证据归档**，不是 macOS App 的可编译代码。

## 归档内容

| 路径 | 内容 |
|---|---|
| `src/GfxMode.cs` | P/Invoke `EMSC.dll!ControlMethod`，12 字节结构体（Pack=1），`DriverReady()` / `Send(name,arg)` |
| `src/DisplayTopology.cs` | 判据层：读 DISPLAYCONFIG 活动路径，内屏挂 NVIDIA=Discrete，挂 Intel=Hybrid |
| `src/GfxSwitchService.cs` | 流程层：落盘 pending、下发、开机自检、重试、日志（`%ProgramData%\AlienBridge\`） |
| `src/GfxHotkey.cs` | 低层钩子抓 F6（scan 0x43）/ F7（scan 0x39），只置位不吞键 |
| `tools/f7-flow.ps1` | 命令行全流程：status / switch / watch，不装 .NET SDK 即可复现 |
| `tools/gfx-mode-check.ps1` | 只读：打印活动/非活动显示路径与模式判定 |
| `tools/gfx-switch-test.ps1` | 原始验证脚本：默认自检，`-Apply` 才下发，`-Reboot` 顺带重启 |
| `docs/07-fn-keys.md` | Fn 全键码表（F1~F12，vk / scan / 类型 / 原厂功能） |
| `docs/09-gpu-switch-emsc.md` | EMSC 逆向全过程 + 双向实证记录（含弹框文案对比） |
| `docs/10-app-integration.md` | App 集成：接口、内嵌确认条、三种 F7 接管策略 |
| `F7显卡切换-技术对照表.md` | 一页速查：结构体、IOCTL、命令字、判据、回退与坑位 |
| `README.md` | 原始包说明（三步复现与五个坑） |

## 硬边界（务必遵守）

1. **整套链路只在 Windows 存在**：依赖 `EMSC.dll` / `EMSC.sys`（设备节点 `ACPI\CPL0004`，用户态 `\\.\DosCPLEMSC`）、
   IOCTL `0x22200C`、DISPLAYCONFIG 枚举、`WH_KEYBOARD_LL` 低层钩子。
2. **macOS 没有对应物**：无 EMSC 驱动、无 mux 控制 API、无该低层钩子；这些 `.cs` / `.ps1`
   **不参与 macOS App 编译，也不能在 macOS 进程内调用**，仅作为逆向证据与成败判据的参照。
3. **成败判据只看 DISPLAYCONFIG 活动路径**：内屏 `outputTechnology=11`（eDP 内嵌）优先，EDID 名 `AUO109D` 兜底；
   不能用"设备管理器里两块卡在不在"判据。返回码 `rc=1` 只代表 IOCTL 送达，**不判成败**（`ZZZZ` / `@AAA` 实测也返回 1）。
4. **切换是 toggle 语义**：同一命令双向使用，再发一次 + 重启即回退；不要连点。模式 Unknown（合盖/内屏熄灭，活动路径无内屏）时不下发。
5. **风险**：写的是固件/EC 标记，无撤销按钮；最坏情况 EC 标记卡死需清 CMOS / 刷 BIOS。首次操作前确认可进 BIOS、可清 CMOS。

## macOS 侧实际链路

macOS 上复刻不了 Windows 热切换。本仓库 App 落地的是「改 OpenCore 配置 + 重启生效 + 可一键回滚」方案，
详见 [`../17r4-gpu-oc-switch.md`](../17r4-gpu-oc-switch.md)；Fn 码表对照基准见 [`../17r4-fn-keys.md`](../17r4-fn-keys.md)。

## Windows 侧复现前提

- 机器存在 `C:\Windows\System32\EMSC.dll` 与 `C:\Windows\System32\drivers\EMSC.sys`（Dell 随机驱动）；
- 以**管理员**运行（打开 `\\.\DosCPLEMSC` 需要提权）；
- 切换前退出 AWCC 主界面，避免重载显示驱动；重启交给用户/系统，不要 App 内直接 `shutdown /r`。
