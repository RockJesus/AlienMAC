# CPL0004 底下到底挂了什么 · 侦察报告

侦察对象：本机 Alienware 17 R4 的 ACPI 表（17R4 本机硬件协议提取目录下 `acpi/`，21 张表，2026-11-28 转储）+ 当前系统 IORegistry。
方法：`iasl-stable` 反编译 DSDT/SSDT，静态读 ASL，未修改任何文件、未调用任何方法。

---

## 1. 结论先说

**不需要移植驱动。** 切显卡的真实现是一个 **ACPI 方法**，不是驱动内部的私有协议：

```
\_SB.EMSC.SWUV()      ← 只要能在 macOS 里调这个方法，效果 = Windows 点 Restart Now
```

而 macOS 已经把设备枚举出来了（本机实测）：

```
+-o EMSC  <class IOACPIPlatformDevice ...>
      "name" = <"CPL0004">
```

Windows 那一层（`EMSC.dll` → `DeviceIoControl(0x22200C)` → `EMSC.sys`）全部是 Dell 的封装，底下只是调这个同名的 AML 方法。移植驱动等于把封装重写一遍，做无用功。

## 2. 设备定义（DSDT 第 40967 行起）

```asl
Device (EMSC)
{
    Name (_HID, "CPL0004")
    OperationRegion (ASMI, SystemIO, 0xB2, 0x02)
    Field (ASMI, ByteAcc, NoLock, Preserve)
    {
        CSMC, 8,     // port 0xB2
        CSMD, 8      // port 0xB3
    }

    Method (OSMI, 1, NotSerialized)   // ← SMM 信箱
    {
        CSMD = Arg0        // out 0xB3, data
        CSMC = 0xB3        // out 0xB2, 0xB3 → 触发 SMI，命令码 0xB3
        Stall (0xFF) ×6    // 等 SMM 处理完
    }
    ...
}
```

要点：`0xB2/0xB3` 是 x86 传统的 **SMI 信箱**（`APM_CNT`/`APM_DATA`）。写 0xB2 = 0xB3 就进 SMM，真正改 mux 的代码在 BIOS 的 SMI handler 里，ACPI 只负责投递。

## 3. 方法清单

| 方法 | 参数 | 干什么 |
|---|---|---|
| `SWUV` | 0 | **切显卡**。`SGMD == 0x02 ? OSMI(0x97) : OSMI(0x98)` |
| `SWOF` | 0 | 空方法（占位，无实现） |
| `GOPS` | 1（忽略） | 读显示输出状态，返回 `CDSP` 位图 |
| `SOPS` | 1 | 设显示输出状态：有 `HDSE` 就调它，否则 `SETD(Arg0)` |
| `GETD` / `SETD` / `SDBF` | — | `CDSP` 位图的读取/拼装 |
| `OSMI` | 1 | SMM 投递（上面那段） |
| `NTFY` | 0 | `Return(0)`，空 |

`SWUV` 原文（DSDT 41141）：

```asl
Method (SWUV, 0, NotSerialized)
{
    If ((SGMD == 0x02))
    {
        OSMI (0x97)
    }
    Else
    {
        OSMI (0x98)
    }
}
```

**方向判断由固件自己做**，参数都不用传——这解释了为什么 Windows 侧 `SWUV` 是 toggle：方法体里根据当前模式字节选 0x97 或 0x98。

## 4. SGMD 是什么、在哪

`SGMD` 不是 EC 字段，是 **Intel 核显 OpRegion** 里的一个字节：

```asl
OperationRegion (SANV, SystemMemory, 0x6A889018, 0x01F7)
Field (SANV, AnyAcc, Lock, Preserve) { ASLB, 32, IMON, 8, ... SGMD, 8, ... }
```

| 项 | 值 |
|---|---|
| 所在区域 | `SANV`，物理基址 `0x6A889018`，长 `0x1F7` |
| SGMD 偏移 | **+0x88**（绝对 `0x6A8890A0`） |
| 相邻字段 | `+0x86 IMTP`、`+0x87 EDPV`、`+0x89 SGFL`、`+0x8A SGGP` |
| 谁来写 | ACPI 里**没有任何写点**（全表 grep 无 `SGMD =`）→ 由 BIOS / 核显驱动 / EC 维护 |
| 语义 | `0x02` = 一种模式；`SGMD & 0x0F != 0x02` 时 DSDT 会关闭 RTD3（`_OSC` 分支）→ 说明 `0x02` 是"独显常开/性能模式"那一侧 |

偏移是脚本按字段位长累加算的，累加总和 503 字节 = 区域长度 `0x1F7`，对得上。

## 5. 附带的收获：CDSP 位图（不用 DISPLAYCONFIG 也能判模式）

`GETD` 从 `PCI0.GFX0` 的 `CPDL/CPL2/CPL3/CPL4/CPL5` 读当前输出设备码，按下面规则拼 `CDSP`：

| CDSP 位 | 值 | 含义 | 设备码 |
|---|---|---|---|
| bit1 | 0x02 | PEG / 独立显卡 | 0x0100 (`IDSB`) |
| bit2 | 0x04 | IGD 或 DP | 0x0300 (`IGDP`) / 0x0302 (`IDPD`) |
| bit0 | 0x01 | HDMI | 0x0301 (`IHDI`) |
| bit3 | 0x08 | 内屏 LCD | 0x0400 (`ILCD`) |

`GOPS(0)` 直接返回这个字节。也就是说 **macOS 里在切之前就能读到"内屏现在归谁"**，不用 Windows 那套 DISPLAYCONFIG。

## 6. 顺带扫到的其它 SMI 子功能

| 子功能 | 触发点 | 推测用途 |
|---|---|---|
| `0x95` | `EC0._Q1E` | EC 查询事件 1E 转发给 SMM |
| `0x96` | `EC0._Q1F` | EC 查询事件 1F 转发给 SMM |
| `0x97` | `SWUV`（SGMD=0x02 时） | 切到另一侧（性能/独显） |
| `0x98` | `SWUV`（其余情况） | 切到另一侧（省电/核显） |
| `0x99` | `B0D4` 域控制（`DMR1=0x0E`） | 疑似充电/电源域策略 |

`0x97/0x98` 是双向的两个入口，不是靠参数区分——比 Windows 侧看到的"一个 toggle"信息更完整。

## 7. 移植评估（结论已变）

| 方案 | 做法 | 代码量 | 评价 |
|---|---|---|---|
| **A. 薄 kext 调 AML** | `IOACPIPlatformDevice` 找 `EMSC` → `evaluateObject("SWUV")` | ~200 行 | **推荐**，等价于 Windows 的 IOCTL，没有私有协议要逆向 |
| B. 移植 EMSC.sys | 重写 WDF 驱动 + DLL + IOCTL 层 | 数千行 | 没必要，中间层是 Dell 自家封装 |
| C. 用户态直接调 | 无公开 API（`AppleACPIPlatformUserClient` 不对外开放） | — | 不可行，必须过 kext |

A 的关键代码形态：

```c
// 伪代码
IOACPIPlatformDevice *dev = 从 IOACPIPlane 找 name=="CPL0004"
examine: evaluateObject("GOPS", {0}, &ret)   // 先只读取状态，安全
action : evaluateObject("SWUV", {}, &ret)    // 真正切换
```

`SWUV` 是 0 参数方法，调它时 AML 解释器自己完成 `out 0xB3 / out 0xB2` + `Stall`，SMM 被真实触发——和 Windows 走的是同一条路。

## 8. 风险（没变）

1. 切过去 macOS 依然没有 Pascal 驱动 → 内屏卡代码/黑屏，只能回 Windows 切回来。**这是"用不上"，不是"做不到"。**
2. 每次验证一轮 = 改 kext + 重启 + 可能进不去 macOS，迭代成本高。
3. 写坏的话要清 CMOS；第一次动之前确认 BIOS 可进。

## 9. 建议的下一步（按风险从低到高）

1. **先只读**：写个最小 kext 调 `GOPS(0)`，确认能拿到 `CDSP`，以及在 Hybrid/Discrete 两种状态下数值如何变化。这一步零风险。
2. 再试 `SWUV()`，一次，配 Windows 侧 `gfx-mode-check.ps1` 交叉验证。
3. 如果目标只是"App 里按 F7 切显卡"，第 1 步的只读能力已经够用来做状态显示，切换仍交给 Windows 侧。

---

## 附：证据索引

| 内容 | 位置 |
|---|---|
| `Device (EMSC)` 全部定义 | `dsdt.dsl` 第 40967–41154 行 |
| `SWUV` 方法体 | `dsdt.dsl` 第 41141–41150 行 |
| `GOPS/SOPS/GETD/SETD/SDBF` | `dsdt.dsl` 第 41011–41139 行 |
| `SGMD` 字段与 OpRegion | `SSD2_SaSsdt` 第 36–37 行区域定义，SGMD 在字段表内 |
| `_Q1E/_Q1F` → 0x95/0x96 | `dsdt.dsl` 第 40444–40458 行 |
| 0x99 调用点 | `dsdt.dsl` 第 39256 行 |
| 工作副本 | 系统临时目录 `acpi_recon/`（dsdt.dsl、all/*.dsl） |