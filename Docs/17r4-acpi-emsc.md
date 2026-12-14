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

**2026-12-14 四轮复核（新 ACPI 版已重启进内核后的真机结果）**

- 新 bundle 确已被内核加载：`kextstat` 列出探针，依赖链由旧版 `<17 6 3>` 更新为 `<17 9 7 6 3 2 1>`（= IOACPIFamily 17 + unsupported 9 + mach 7 + libkern 6 + iokit 3 + dsep 2 + bsd 1），与 ECEnabler/VirtualSMC 同口径；所列 KPI 版本均 25.6.0 / IOACPIFamily 1.4，依赖全部满足。Mach-O 内嵌 LC_UUID 未随重编变化（链接器固定），不能以 UUID 判断新旧；以 Mach-O sha256 `3e4611…` 为准。
- 结果：诊断表 `"AlienACPIProbe"=0`，IORegistry 无探针节点、无 CDSP/ProbeStatus 回写。即 **kext 已加载、meta class 入诊断表、依赖满足，但未产生实例**。
- 本轮进一步排除的项：
  - 签名/SIP：`Kext Signing disabled`，boot-args `amfi=0x80 amfi_get_out_of_my_way=0x1`；同机未签第三方 kext（VirtualSMC refcount 5、PS2Controller 3）正常实例化，签名层不拦截。
  - plist 顶层与 personality：与系统 `AppleHPET.kext`（`IOProviderClass=IOACPIPlatformDevice` + `IONameMatch=<HID>`）逐键对齐；无缺失必需键。
  - 二进制 meta 设施：本地符号齐全（MetaClassC1/C2、`MetaClass::alloc`、`getMetaClass`、`gMetaClass`、`metaClass`、vtbl、operator new/delete、`_kmod_info`、`__realmain/__antimain`、`__start/__stop`），与 ECEnabler/VirtualSMC 对等；外部未解析符号均为标准 KPI（IOLog、strcmp、IOACPIPlatformDevice::metaClass、IORegistryEntry 系列）。
  - 基类 `probe`：IOService 默认实现返回 success，子类可不覆写（ECEnabler 虽覆写但非必需）。
  - provider 占用：EMSC 下无任何子服务节点，未被其他驱动挂接。
- `_STA` 对照（真机 ioreg 实测）：`EMSC`(CPL0004) 与 `AMW0`(PNP0C14) 均为 `0xFFFFFFFFFFFFFFFF` 全 1；而 `HIDD`(INT33D5)、`IETM`(INT3400)、`PTID`(INT340E)、`ALS0`(ACPI0008)、`PWRB`(PNP0C0C) 均为正常 `15`。`_STA` 全 1 是否导致该 nub 不向新驱动开放匹配，尚未排除，是当前两条未决假设之一。
- 未决假设（重启后仍 0 时）：① 老模板三库/老式 kmod 入口链运行时实例化缺陷（静态符号看似齐全，但内核内部 alloc/start 未走到）；② EMSC `_STA` 全 1 被 ACPI expert 排除出新驱动匹配。
- 内核侧不可观测：`log show --last boot` 按 sender=kernel / kernelmanagerd、关键词 alien/CPL0004/reject/deny/unsat/invalid/refus 均无记录；本机正常工作的第三方 kext 同样无内核日志，无法从用户态区分「未构造」「未匹配」「probe/start 被回收」。
- 下一步二分（成本最低）：先把探针临时绑到一个 `_STA=15` 的空闲标准 ACPI nub（如 PTID/INT340E），cpp 放宽 HID 校验，重启看是否实例化。若实例=1 → 链路 OK，问题在 EMSC `_STA`；若仍 0 → 链路问题，按命令行现代模板（`clang -target x86_64-apple-macos10.13 -mkernel -fno-rtti -fno-exceptions -nostdlib -kext`）从零重建最小 kext，绕开老模板三库。

**2026-12-14 五轮二分结果：链路打通，只读链路真机验证通过**

- 二分做法：临时加第二个 personality 绑空闲对照设备 PTID/INT340E（`_STA=15`、`compatible=PNP0C02`、无子节点、retain 7），cpp 放宽 HID 校验并回写 `ProviderName`。重启后诊断表 `"AlienACPIProbe"=2`：
  - 实例 A `IONameMatched=CPL0004`（EMSC）：`ProbeStatus=ok`、`CDSP=0`；
  - 实例 B `IONameMatched=INT340E`（PTID）：无 GOPS，`ProbeStatus` 空（符合预期）。
- **结论 1：kext 链路完整可用**。类能被 IOCatalogue 实例化、能匹配 ACPI provider、`start()` 被调用、能调固件方法并回写 registry。老模板三库/老式入口链不是运行时实例化障碍，假设①排除；现代命令行重建（任务 #145）不再需要。
- **结论 2：EMSC `_STA` 全 1 不阻断新驱动匹配**。EMSC 与 PTID 都成功挂上，假设②排除。
- 回退对照后复测：plist 只保留 EMSC 一个 personality，重启仍 1 实例、`IONameMatched=CPL0004`、`ProbeStatus=ok`。排除「两个 personality 互相帮助才匹配」。
- 原始返回核验：`evaluateObject` 取回 `RawType=OSNumber`、`RawValue=0`，与 `evaluateInteger` 的 `CDSP=0` 一致。**GOPS 返回的就是整数 0，不是被 evaluateInteger 截断的 Buffer/Package**。当前 `CDSP=0` 是固件在 macOS 当前态返回的真实空字节（GETD 从 PCI0.GFX0 的 CPDL/CPL2..5 设备码拼装，黑苹果下核显 OpRegion/设备码未就绪）；两态（Hybrid/Discrete）数值对比需在 GPU 模式切换后再读。
- 前几轮「CPL0004 单独绑定 0 实例」的根因：旧 bundle/personality 未真正进内核 catalogue（重编、改 personality 名、重签后即生效），不是匹配口径、依赖、签名、`_STA` 或 meta 设施问题。
- 次要观察：`ProviderName` 属性未回写成功，`start()` 早期 `getProperty("name")` 尚未合并完成；不影响链路，留待后续。
- 当前边界（刻意未做）：探针仍只读 GOPS；未暴露 IOUserClient、未调 SWUV、未接 App。SWUV 切换/UserClient/App 接入待只读读数在两态下复核后再议。

**2026-12-14 六轮结论：CDSP 在 macOS 下无判别力，探针仅作链路留存**

- 真机 GPU 拓扑（ioreg 实测）：核显 `pci8086,5910`（Intel UHD 630）由 `IntelAccelerator`/`AppleIntelFramebuffer` 驱动并输出内屏；独显 `pci10de,10f1`（NVIDIA Pascal）在 PCI 总线枚举到，但 macOS 26 无驱动、无加速节点。
- 此时内屏实为核显驱动，但 `CDSP=0`（位图 bit2 IGD/DP=0x04、bit3 内屏 LCD=0x08 均未置位），与实际归属不符。原因：`GETD` 从 `PCI0.GFX0` 的 `CPDL/CPL2..5` 设备码拼装 CDSP，这些设备码由 Windows 显卡驱动 / EC 维护，黑苹果下不填充，故 `GOPS` 恒返回空字节。
- **判定：macOS 下 GOPS/CDSP 这条 EC 固件通道不能用来判内屏归属**，两态（Hybrid/Discrete）对比大概率恒为 0，不再为此反复重启切换。探针的价值是验证「kext 加载→匹配 ACPI→调固件方法→回写 registry」链路本身已打通；模式判据继续走 OC `boot-args` 标记 + 现有拓扑探测，不依赖 CDSP。
- 后续若要在 App 内反映内屏归属，只能沿用用户态 `IOAccelerator` 拓扑探测（黑苹果读不出独显归属时返回 nil，不做方向误判）；CDSP 读数不进入 App 判定逻辑。

## 七、下一步建议（风险从低到高）

1. **先只读**：写最小 kext 调 `GOPS(0)` 拿 `CDSP`，观察 Hybrid / Discrete 两态数值如何变化；零风险。
2. 再单次试 `SWUV()`，配 Windows 侧 `gfx-mode-check.ps1` 交叉验证。
3. 若目标只是「App 里显示当前显卡模式」，只读能力已够；切换继续交 Windows。
4. kext 源码工程需另建（当前仓库无 kext target）；签名 / 加载链路参照现有 OC Kexts，迭代前先确认 amfi 状态允许加载未签名 kext。

## 八·补：路线 A 代码落地状态（2026-12-14）

- 只读链路已真机打通（见六轮二分结论）。本轮在仓库落路线 A 的 toggle 通道代码，**尚未在 mac 编译、未装机、未真机触发 SWUV**。
- 内核侧 `Kexts/AlienACPIProbe/Sources/AlienACPIProbe.cpp`：主服务匹配 CPL0004，新增 `IOUserClient` 子类；selector 0 = GOPS 只读，selector 1 = `evaluateObject("SWUV")` toggle；SWUV 带 5s 防连发闸，次数/最近返回码回写 registry（`SwuvCount`/`SwuvLastRc`）。
- 用户态 `Sources/Helpers/FanHelper/AcpiCtl.swift`：helper 新增 `acpi gops` / `acpi swuv` 子命令，经 `IOServiceOpen` + `IOConnectCallScalarMethod` 连 kext；kext 未加载时返回中性提示，不影响 fan/oc 通路。
- 待 mac 上线后顺序：① `Kexts/AlienACPIProbe/build.sh` 编译并 `kextlibs` 核对；② 装 OC Kexts 重启，ioreg 复核 GOPS 仍 ok；③ 单次 `acpi swuv`，读 `SwuvLastRc`，重启后回 Windows 交叉确认 mux 是否翻转。
- 未验证前提：macOS ACPI 解释器执行 `OSMI` 端口写能否真正进 SMM；若 `SwuvLastRc=0` 但 mux 未翻转，说明 SMI 投递在 macOS 侧不成立，路线 A 到此为止，运行时 toggle 不可行。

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
