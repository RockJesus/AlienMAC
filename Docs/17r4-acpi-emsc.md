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

## 六·补：2026-12-14 探针真机加载卡点与已排除项

探针 `AlienACPIProbe.kext` 经 OC 注入后，`kextstat` 能列出（com.rockjesus.alienacpi-probe），但诊断表 `AlienACPIProbe=0`、IOService 平面无节点、未回写 `CDSP/ProbeStatus`。

**已排除方向（真机/本地对照 ECEnabler、VirtualSMC、AppleHPET 后确认）**

- 非旧副本残留：EFI bundle Mach-O sha256 与本地一致，kextstat UUID 与 bundle `LC_UUID` 一致。
- 非 adhoc 签名拦截：真机 CSR 下 Kext Signing / Filesystem Protections 均 disabled；工作范例 ECEnabler 二进制无 `LC_CODE_SIGNATURE` 仍可加载。
- 非 KPI 版本不满足：真机 `kpi.libkern/iokit/bsd/mach/dsep/unsupported` 均为 25.6.0，探针声明 25.6 满足。
- 非 Mach-O 头类型：两边 filetype=11（kext）、flags 0x85、cputype x86_64 一致。
- 非未解析符号：U 符号均为标准 KPI（IOLog/OSMetaClass/IORegistryEntry 等），属正常未解析、内核运行时绑定。
- 非匹配键写法：`AppleHPET` 用 `IOProviderClass=IOACPIPlatformDevice` + `IONameMatch=PNP0103`（匹配 name 属性值），ECEnabler 绑 `IOResources`，VirtualSMC 绑 `AppleACPIPlatformExpert`，三种写法均有实例=1 范例。

**关键限制**

- 本机日志通道对第三方 kext 内核 IOLog 不可见：`log show` / `dmesg` 里连 Lilu、ECEnabler、VirtualSMC 这些正常工作的 kext 都抓不到任何内核记录。因此探针「零日志」不能作为构造链是否执行的证据；内核侧拒绝/构造原因无法从用户态直接观测。
- 真机 `_STA` 实测为 `0xFFFFFFFFFFFFFFFF`（全 1），与本基线记录的 `_STA=15` 不符；该异常是否影响 provider 可见性尚未排除。

**剩余两个待区分假设**

1. 老模板 C++ meta class 静态构造链未被现代内核执行：老模板 `cplus_start.c/cplus_stop.c` 函数体被 `#if __i386__ || __ppc__` 包裹，x86_64 下整体排除，C++ 运行时初始化走老式 `OSRuntimeInitializeCPP`；现代 kext 靠 `__mod_init_func` 段遍历。产物虽收录了 mod_init 指针，但是否被内核遍历执行未能在本机观测确认。
2. 构造已跑、meta class 已注册，但匹配/实例化阶段被回收（诊断表类名出现但值 0）。

**2026-12-14 二轮复核新增结论**

- 诊断表 `Classes` 出现键 `"AlienACPIProbe"` 而值为 0：该表按已分配对象统计，类名入表通常意味着 meta class 已被内核识别注册；据此倾向假设 2（匹配/实例化阶段未产出对象），假设 1（构造链完全未跑）权重下调，但无内核日志仍不能最终排除。
- `IOResources` + `IOResourceMatch=IOKit` 绑定是 Lilu 插件/老式 kext 的宿主匹配模式，独立 `IOService` 子类挂该 provider 不会被标准总线 nub 主动发起匹配；此前 IOResources 版 0 实例属预期。已把 personality 回退为 `IOProviderClass=IOACPIPlatformDevice` + `IONameMatch=CPL0004`（对齐 VoodooPS2 ACPI nub / AppleHPET 写法）。
- 本地二进制对照 ECEnabler：`_kmod_info` 模块名/版本串/start-stop 指针齐全；`__mod_init_func` 含两个构造指针；U 符号 297（EC 300），未解析项均为标准 KPI；两边都引用 `___stack_chk_fail/guard`，栈保护非异常；load commands 基本一致（probe 仅多一个无害 `LC_SOURCE_VERSION`）；无多余 `LC_LOAD_DYLIB`。
- 真机排除 provider 被抢占：EMSC（id 0x1000001f7）下未挂任何子服务节点，`retain 7` 为平台专家持有，无其他驱动占用。

**老模板工程现状**：三库 target（libkmod / libkmodc++ / kext），`kmod/i386_builtins.c` 内建补丁在 x86_64 下为空；`entry.c` 提供老式 `_start/_stop` 与具名 `AlienACPIProbe_start/_stop` 空入口；`MODULE_NAME=com.rockjesus.alienacpi-probe`。

**下次真机重启后的判据**：① `kextstat -l | grep alienacpi` 仍在列；② `ioreg -p IOACPIPlane -l -w0 | grep -E 'AlienACPIProbe|CDSP|ProbeStatus'` 是否在 EMSC 下出现探针节点；③ 诊断表实例数是否由 0 变 1。若仍 0 且无节点，优先回到假设 1：用命令行现代模板（clang `-target x86_64-apple-macos10.13 -mkernel -fno-rtti -fno-exceptions -nostdlib -kext`）从零重建最小 kext，绕开老模板三库与老式 kmod 入口链。

**2026-12-14 三轮复核新增结论（部署 ACPI 版前）**

- 二进制层排除假设 1 的一部分：`__mod_init_func` 第二个指针反汇编为现代 `__GLOBAL__sub_I_AlienACPIProbe.cpp`，其内联调用 OSMetaClass 构造（传类名/父类 IOService meta/大小 0x90）并把结果写入 metaClass 指针槽；产物走标准现代 C++ 静态初始化（mod_init 段遍历），并非老式 `OSRuntimeInitializeCPP`。`__start/__stop` 与具名 `AlienACPIProbe_start/_stop` 均为空成功返回。
- 匹配口径实证：本机系统 `AppleHPET.kext` 官方 plist 即 `IOProviderClass=IOACPIPlatformDevice` + `IONameMatch=PNP0103`（_HID，非设备名）；EMSC 节点树名为 `EMSC`、`name` property 为 `CPL0004`。`IONameMatch=CPL0004` 对 _HID 的绑定与官方范式一致，口径无误。`AppleFIVRDriver` 另叠加 `IOPropertyMatch`，可供需要双保险时参照。
- OC 条目对齐工作 kext：`Arch` 由 `x86_64` 改为 `Any`（ECEnabler / VoodooPS2Controller 均为 `Any`）；bundle 内 `OSBundleLibraries` 与 `OSBundleLibraries_x86_64` 均含 `IOACPIFamily 1.4` + kpi.bsd/dsep/iokit/libkern/mach/unsupported 25.6。
- 本轮部署的新 Mach-O adhoc 签名 sha256 `3e4611478b118184f0e6b2f9588b7f0f29a7e0d761fb0150510b6edabe2a43ad`；真机 config 备份后缀 `.bak-acpi-probe`。注意：本次记录时真机运行的仍是上一轮 IOResources 旧版（UUID `0F2A637B-A42E-3498-8FEA-BF900E1AC063`），新 bundle 需下次重启才进入内核，旧版 0 实例不能作为 ACPI 版判据。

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
