# AW17R4 EMSC / CPL0004 · ACPI 方法可达性勘察

> 配套文档：OC 配置切换方案见 [17r4-gpu-oc-switch.md](17r4-gpu-oc-switch.md)；Windows 逆向证据见 [reference/f7-windows/](reference/f7-windows/)；本机固件静态侦察原件见 [reference/acpi/CPL0004-ACPI-侦察报告.md](reference/acpi/CPL0004-ACPI-侦察报告.md)。

## 一、背景与结论

Fn+F7 显卡切换在 Windows 下走 `EC 事件 → EMSC.dll → DeviceIoControl(0x22200C) → EMSC.sys → ACPI 设备 CPL0004 → SMM → 重启 mux`。最新固件侦察指出：这条链的底层是一个可调用的 **AML 方法** `\_SB.EMSC.SWUV()`，Windows 那一层 DLL/IOCTL/sys 全是 Dell 自家封装。

2026-12-13 在 17R4（macOS 26.7.3）真机复核后的可达性结论：

- **设备已被 macOS 枚举**：`IOACPIPlane` 下 `EMSC`，类 `IOACPIPlatformDevice`，registered / matched / active，`_STA=15`（present + enabled）。
- **用户态没有公开 API 调 AML 方法**：`IOACPIPlatformDevice` 的 `evaluateObject` / `evaluateInteger` 是内核 KPI；`AppleACPIPlatformUserClient` 不对外开放。要在 App 内触发 `SWUV`，必须新写一个**薄 kext**：在内核内持有 EMSC 设备、调 `evaluateObject`，再经自定义 `IOUserClient` 把方法暴露给用户态 App。
- **现有 kext 链路无可复用通道**：已加载的第三方 kext（Lilu 生态 + 两个自定义 `AlienFanProbe.kext` / `AlienwareSMC.kext`）均未暴露 ACPI method UserClient。本仓库工程只有 App target + 测试 bundle，**没有 kext target**。

## 二、真机复核证据

| 项目 | 观测值 | 来源 |
|---|---|---|
| 系统版本 | macOS 26.7.3（Darwin 25.6.0） | `sw_vers` |
| ACPI 节点 | `EMSC`，`IOACPIPlatformDevice`，registered / matched / active，retain 7 | `ioreg -p IOACPIPlane` |
| 设备标识 | `name = "CPL0004"`，`_STA = 15` | `ioreg -l` |
| 节点属性 | 仅暴露 `name` / `_STA`；AML 方法不作为 registry property 出现，需内核内 `evaluateObject` | `ioreg -l` |
| 已加载第三方 kext | Lilu、WhateverGreen、VirtualSMC、SMCProcessor、SMCDellSensors、AppleALC、VoodooPS2Controller/Keyboard/Trackpad/Mouse、ECEnabler、CPUFriend、CPUCpuTscSync、RestrictEvents、NVMeFix、BrcmPatchRAM3 等 | `kextstat` |
| 自定义 kext | `AlienFanProbe.kext` 匹配 `IOResources` 独立 probe；`AlienwareSMC.kext` 是 SMCDellSensors 个性化实例（风扇名/偏移）；二者二进制均无 `evaluateObject` / `SWUV` / `GOPS` 自曝 UserClient 符号 | OC Kexts 目录 Info.plist + `strings` |

## 三、AML 方法与 SMI 信箱要点（摘自归档原件）

### 3.1 方法清单

| 方法 | 参数 | 作用 |
|---|---|---|
| `SWUV` | 0 | **切显卡**，toggle 语义；`SGMD == 0x02 ? OSMI(0x97) : OSMI(0x98)` |
| `SWOF` | 0 | 空占位，无实现 |
| `GOPS` | 1（忽略） | 读显示输出状态，返回 `CDSP` 位图 |
| `SOPS` | 1 | 设显示输出状态：有 `HDSE` 调它，否则 `SETD(Arg0)` |
| `GETD` / `SETD` / `SDBF` | — | `CDSP` 位图的读取 / 拼装 |
| `OSMI` | 1 | SMM 信箱投递：`CSMD=Arg0` → `CSMC=0xB3` 触发 SMI → `Stall(0xFF)×6` 等 SMM |
| `NTFY` | 0 | `Return(0)`，空 |

`SWUV` 方法体（DSDT 41141–41150）：

```asl
Method (SWUV, 0, NotSerialized)
{
    If ((SGMD == 0x02)) { OSMI (0x97) }
    Else               { OSMI (0x98) }
}
```

方向判断由固件自己做，参数都不用传——这正是 Windows 侧 `SWUV` 表现为 toggle 的原因。

### 3.2 SGMD（模式字节）

`SGMD` 不是 EC 字段，是 **Intel 核显 OpRegion** 里的一个字节：

| 项 | 值 |
|---|---|
| 所在区域 | `SANV`，物理基址 `0x6A889018`，长 `0x1F7` |
| SGMD 偏移 | `+0x88`（绝对 `0x6A8890A0`） |
| 相邻字段 | `+0x86 IMTP`、`+0x87 EDPV`、`+0x89 SGFL`、`+0x8A SGGP` |
| 谁来写 | ACPI 全表无写点（无 `SGMD =`），由 BIOS / 核显驱动 / EC 维护 |
| 语义 | `0x02` = 独显常开 / 性能侧；`SGMD & 0x0F != 0x02` 时 DSDT 关闭 RTD3（`_OSC` 分支） |

### 3.3 CDSP 位图（`GOPS(0)` 只读判模式，可替代 DISPLAYCONFIG）

| CDSP 位 | 值 | 含义 | 设备码 |
|---|---|---|---|
| bit1 | 0x02 | PEG / 独立显卡 | 0x0100 (`IDSB`) |
| bit2 | 0x04 | IGD 或 DP | 0x0300 (`IGDP`) / 0x0302 (`IDPD`) |
| bit0 | 0x01 | HDMI | 0x0301 (`IHDI`) |
| bit3 | 0x08 | 内屏 LCD | 0x0400 (`ILCD`) |

### 3.4 其它 SMI 子功能

| 子功能 | 触发点 | 推测用途 |
|---|---|---|
| `0x95` | `EC0._Q1E` | EC 查询事件 1E 转发 SMM |
| `0x96` | `EC0._Q1F` | EC 查询事件 1F 转发 SMM |
| `0x97` | `SWUV`（SGMD=0x02 时） | 切到性能 / 独显侧 |
| `0x98` | `SWUV`（其余情况） | 切到省电 / 核显侧 |
| `0x99` | `B0D4` 域控制（`DMR1=0x0E`） | 疑似充电 / 电源域策略 |

`0x97 / 0x98` 是双向两个入口，不靠参数区分。

## 四、三条路线评估

| 路线 | 做法 | 代码量 | 结论 |
|---|---|---|---|
| **A. 薄 kext 调 AML** | `IOACPIPlane` 找 `name=="CPL0004"` → 内核内 `evaluateObject("GOPS"/"SWUV")`，经自定义 UserClient 给 App | 约 200 行 C++ | **推荐**；等价 Windows IOCTL，无私有协议要逆向；需 kext 编译 / 签名 / 装入 OC Kexts 重启加载 |
| B. 移植 EMSC.sys | 重写 WDF 驱动 + DLL + IOCTL 层 | 数千行 | 没必要，中间层是 Dell 自家封装 |
| C. 用户态直接调 | 无公开 API（`AppleACPIPlatformUserClient` 不对外开放） | — | 不可行，必须过 kext |

路线 A 的关键形态（伪代码）：

```c
// 先只读，安全
IOACPIPlatformDevice *dev = 在 IOACPIPlane 中匹配 name=="CPL0004";
dev->evaluateObject("GOPS", {0}, &ret);   // 读 CDSP 位图
// 确认后才真正切换
dev->evaluateObject("SWUV", {}, &ret);    // 触发固件 mux toggle
```

`SWUV` 是 0 参数方法，调它时 AML 解释器自己完成 `out 0xB3 / out 0xB2` + `Stall`，SMM 被真实触发，与 Windows 走同一条路。

## 五、与现有 OC 方案 A 的关系

- **方案 A（已落地 v2.40.1）**：helper 提权改 OC `config.plist` 的 boot-args（核显态追加 `-wegnoegpu`，独显方向移除），重启生效，可一键回滚；它只影响下次启动加载的核显 / 独显引导，不在运行时切 mux。
- **ACPI 方法路线（若落地）**：在内核内直接触发固件 mux toggle（等价 Windows 点 Restart Now），仍需重启后由新配置引导；它**不解决独显在 macOS 26 点不亮**的驱动问题。
- 两条路线不冲突：状态只读（`GOPS`）可先走 kext 探针；切换控制当前仍以方案 A 为主线。

## 六、风险（未变）

1. 切到 GTX1060 内屏，macOS 26 无 Pascal 驱动 → 内屏卡代码 / 黑屏，只能回 Windows 切回。这是「用不上」，不是「做不到」。
2. 每次验证一轮 = 改 kext + 重启 + 可能进不去 macOS，迭代成本高。
3. 写坏需清 CMOS；首次动之前确认 BIOS 可进。

## 七、下一步建议（风险从低到高）

1. **先只读**：写最小 kext 调 `GOPS(0)` 拿 `CDSP`，观察 Hybrid / Discrete 两态数值如何变化；零风险。
2. 再单次试 `SWUV()`，配 Windows 侧 `gfx-mode-check.ps1` 交叉验证。
3. 若目标只是「App 里显示当前显卡模式」，只读能力已够；切换继续交 Windows。
4. kext 源码工程需另建（当前仓库无 kext target）；签名 / 加载链路参照现有 OC Kexts，迭代前先确认 amfi 状态允许加载未签名 kext。

## 八、证据索引

| 内容 | 位置 |
|---|---|
| 原始固件侦察 | `reference/acpi/CPL0004-ACPI-侦察报告.md` |
| Windows 逆向归档 | `reference/f7-windows/` |
| OC 方案 A 记录 | `17r4-gpu-oc-switch.md` |
| `Device (EMSC)` 全部定义 | DSDT 40967–41154 |
| `SWUV` 方法体 | DSDT 41141–41150 |
| `GOPS/SOPS/GETD/SETD/SDBF` | DSDT 41011–41139 |
| `SGMD` 字段与 OpRegion | `SSD2_SaSsdt` 36–37 区域定义，SGMD 在字段表内 |
| `_Q1E/_Q1F` → 0x95/0x96 | DSDT 40444–40458 |
| 0x99 调用点 | DSDT 39256 |
