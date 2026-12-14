# AW17R4 真机 SMC 采集记录

设备：Alienware 17 R4（黑苹果，机型伪装 MacBookPro16,1）
系统：macOS 26.7.3 (Build 25G342)；i7-2.8GHz，16GB
SMC 栈：VirtualSMC（含 SMCProcessor / SMCSuperIO / SMCDellSensors / SMCBatteryManager）+ Lilu + WhateverGreen
采集时间：2026-12-12
工具：工程 `SMCReader.swift` 副本编译的只读探针（`/tmp/probe`，不入库），共枚举 **143 个 SMC 键**

> 口径：以下数值为空闲态实测；键型 / 尺寸 / 语义是回改 FanController 的依据，转速类 fpe2 编码 = 定点 `RPM*4`，大端两字节。

## 一、风扇族（F*）

| 键 | 类型 | 尺寸(B) | 空闲实测 | 语义 |
| --- | --- | --- | --- | --- |
| `FNum` | ui8 | 1 | 2 | 风扇个数 |
| `F0Ac` | fpe2 | 2 | 4300 RPM | 风扇 0 当前转速 |
| `F1Ac` | fpe2 | 2 | 4200 RPM | 风扇 1 当前转速 |
| `F0Mx` | fpe2 | 2 | 4000 | 风扇 0 上限转速 |
| `F1Mx` | fpe2 | 2 | 4200 | 风扇 1 上限转速 |
| `F0Mn` | fpe2 | 2 | 1700 | 风扇 0 下限转速 |
| `F1Mn` | fpe2 | 2 | 1900 | 风扇 1 下限转速 |
| `F0Tg` | fpe2 | 2 | 4400 | 风扇 0 目标转速 |
| `F1Tg` | fpe2 | 2 | 0 | 风扇 1 目标转速 |
| `F0Md` | ui8 | 1 | 1 | 风扇 0 手动模式标志（1=手动 / 0=自动） |
| `F1Md` | ui8 | 1 | 0 | 风扇 1 手动模式标志 |
| `FS!` | ui16 | 2 | 1 | 手动接管使能键 |
| `FAC0` | ui8 | 1 | 0 | 风扇控制相关标志 |
| `F0ID` / `F1ID` | `{fds` | 16 | 描述符 | 风扇身份描述块 |

### 对照初版 FanController 假设的纠正（重要）

1. **`FS!` 是 ui16 两字节**，不是 ui8 单字节；写使能必须写满 2 字节大端。
2. **`F0Md` / `F1Md` 是 ui8 单字节模式标志**，**不是** fpe2 两字节占空比百分比。初版代码把它当成 `percent*4` 两字节写入，与真机编码不符，需订正。
3. **目标转速走 `F0Tg` / `F1Tg`（fpe2）**，当前转速走 `F0Ac` / `F1Ac`；初版写通路完全没写 `F0Tg`。
4. 真机风扇呈三态（停 / 低 ≈1700 / 高 ≈4300~4400 RPM），未见连续占空比档位，UI 不做滑杆。

### 真机写回读结果（2026-12-13，提权 root helper 通路）

- 普通用户态写 `FS!`(ui16)、`F0Md`(ui8)、`F0Tg`(fpe2) 仍返回 `kIOReturnNotPrivileged (0xE00002C1)`；用户态直写不可用。
- 受控写档改由随包提权 helper（`AlienMACFanHelper`，root）执行：主 App 经 osascript `with administrator privileges` 拉起，helper 写 `FS!`/`F0Md`/`F0Tg`，等待 2.5s 稳态后回读转速落档校验，结果 JSON 回传。
- 真机两档回读验证通过：
  - `low`：helper 回读 1700~1900 RPM，探针直读 `F0Ac/F0Tg=1700`（区间 301…3000）；
  - `high`：helper 回读 4400 RPM，探针直读 `F0Ac=4400`、`F0Tg=4300`（区间 3001…99999）。
- **`off` 停转档在本机不可达（2026-12-14 复测）**：写 `F0Tg=0` 成功、`F0Md=1`/`FS!=1` 保持手动接管，但 EC 以 `F0Mn=1700`（CPU 风扇）/`F1Mn=1900`（GPU 风扇）下限保底，`F0Ac` 稳态落在 1700 RPM，不会停转。故 App UI 不暴露停转档，只保留 low/high 两档受控。
- GPU 风扇 `F1` 由 EC 自管（`F1Md=0`、`F1Tg=0`），软件不可控；可接管的只有 CPU 风扇 `F0`。
- 写口径：method 2；写字节 data8=6；读键元信息 data8=9、读字节 data8=5；`fpe2` 解码 = 大端两字节 raw / 4。method 0 在 VirtualSMC 返回 rc=0 但字节全 0，不可用于读取/键存在判定。
- 短键 `FS!` 的 fourCC 第四字节是空格；写参数结构必须保留 Vers/PLimit/KeyInfo/padding，不能用精简占位字段。
- helper 保留 off/low/high 三档底层命令；「交回 BIOS 自动」写标志位在本机实测不回落，唯一真正恢复自动的方式是重启。off 档受散热与下限保护，UI 不主动使用。

## 二、温度键（sp78，°C）

| 测点族 | 键 | 空闲实测 | 归属 |
| --- | --- | --- | --- |
| CPU 封装/邻近 | `TC0D` `TC0E` `TC0F` `TC0H` `TC0P` `TC0p` | 68°C | CPU 本体 |
| CPU 核心 | `TC1C` `TC1c` | 53°C | 核心 1 |
| CPU 核心 | `TC2C` `TC2c` | 53°C | 核心 2 |
| CPU 核心 | `TC3C` `TC3c` | 53°C | 核心 3 |
| CPU 核心 | `TC4C` `TC4c` | 60°C | 核心 4 |
| GPU 邻近 | `TG0P` | 46°C | 独显/核显邻近 |
| 内存邻近 | `Tm0P` | 46°C | 内存 |
| Wi-Fi | `TW0P` | 77°C | 无线模块 |
| 解码空 | `TC0G` `TC0J` `TC0p` 之外的 `TC0*` | — | 读不到有效值，面板不收 |

## 三、功耗键（PC* / PG*）

| 键 | 类型 | 空闲实测 | 归属 |
| --- | --- | --- | --- |
| `PC0C` / `PC0R` / `PCPC` | sp96 | 2.70 W | CPU 功耗 |
| `PC0G` / `PCPG` | sp96 | 0.05 W | 核显读数 |
| `PC3C` / `PCEC` | flt | 0.87 | 供电轨 / 输入 |
| `PCGC` / `PCGM` | flt | 0.05 | 核显输入 |
| `PCAM` | flt | 2.71 | 内存功耗 |
| `PCPR` / `PCPT` / `PCTR` | sp96 | 8.11 | 整机功耗 |

### 真机未暴露的功耗族

- **没有 `PG*` 独显功耗键**（`PG0C/PG0R/PG1C/PG1R` 整族读不到）。工程 #114 纳入的 PG* 读取在本机读不到即跳过，「独显功耗」标签在 17R4 不会出现。
- GTX1060 在 macOS 26 无 Web Driver（驱动只到 10.13.6），IOKit 节点存在但独显不点亮；独显功耗 / 温度在本系统下不可用。

## 四、内置 HID 设备静态枚举（IOKit 注册表，未 Open 设备）

枚举到的输入设备（`IOServiceMatching("IOHIDDevice")`）：

| 设备 | VID | PID | 驱动/集合 | 说明 |
| --- | --- | --- | --- | --- |
| Keyboard | 0x5ac | 0xffff | AppleUserHIDEventService（VoodooPS2Keyboard） | 内置 PS2 键盘 |
| Mouse | 0x5ac | 0xffff | IOHIDEventDriver | 内置 PS2 触控板 / 小红帽 |
| Magic Trackpad 2 | 0x5ac | 0x281 | AppleMultitouchTrackpadHIDEventDriver | 外接触控板 |
| **AW1517** | **0x187c** | **0x530** | AppleUserHIDDevice（AppleUserHIDDrivers） | Alienware 主机集成 HID 控制器 |

### AW1517（0x187c:0x530）报表结构（2026-12-13 按 ReportDescriptor 原文订正）

真机 ioreg 取到的 `ReportDescriptor` 原始字节：

```
06 00 ff 09 01 a1 01
 05 0c 09 06 a1 02 19 00 29 66 15 00 25 01 85 01 75 08 95 0b 81 02 c0
 05 14 09 2b a1 02 19 01 29 66 15 00 25 01 85 02 75 08 95 0b 09 2c 91 02 c0
 c0 c0
```

解析：

- 顶层 `UsagePage 0xFF00 / Usage 1 / Collection(Application)` —— 这只是设备的 Application 集合标识，**不是第三个独立的私有按键集合**。
- 内层子集合仅两组：
  1. **0x0C 消费者页（Consumer）**：Usage 6，`UsageMin 0 … Max 0x66`，Logical 0/1，**ReportID 1**，ReportSize 8，ReportCount 11（11 字节位图），Input(Data,Variable,Absolute) —— 音量 / 亮度 / 静音 / 播放等标准消费者键落点；
  2. **0x14 页**：Usage 0x2B，`UsageMin 1 … Max 0x66`，**ReportID 2**，ReportCount 11，含 Usage 0x2C 的 **Output**(Data,Variable,Absolute) —— LED / 控制器类输出项，不是输入按键。
- 描述符内**不存在**独立的 `0xFF00` 私有按键子集合；初版推断的「第三组厂商私有集合」不成立。

### 真机 Open / 采集实况（App 进程）

- 探针流水 `~/Library/Application Support/AlienMAC/diagnostics/fn-key-probe.log`：AW1517 `openRC=0x0`（授权已给到 App），`elements=215`；设备级兜底 `device-match AW1517 openRC=0x0` 成功。
- `IOHIDManagerOpen` 整体返回 `0xE00002E2`（NotPermitted）是被受保护的内置 PS2 键盘拖累，不影响 AW1517 单设备可达性。
- 观测时段内标准媒体键只走 `sysdef` 通道（keyCode 0 音量加 / 1 音量减 / 7 静音）；AW1517 的 HID value 回调**未捕获到私有 Fn 键事件**。私有 F1/F6/F7/F8/F9/F10/F11/F12 被 EC 直接转成系统事件，或落在更底层的 VoodooPS2Keyboard 输入栈，用户态 HID / NSEvent 钩子够不到。

### 元素表离线转储（2026-12-13，无需按键）

App 启动即遍历 AW1517 的 215 个元素并落探针流水，实测分组：

| 页 | type 编码 | 方向 | usage 范围 | 说明 |
| --- | --- | --- | --- | --- |
| `0x0C` | 1（Input） | 输入 | 0x00 … 0x66 | Consumer 按键位图，标准媒体键 / 待识别私有键落点 |
| `0x14` | 129（Output，0x81） | 输出 | 0x01 … 0x66，外加 0x2C | LED / 控制器输出项，非按键 |
| `0x00` | 5（Collection） | 集合占位 | usage `FFFFFFFF` / `0000` | 集合节点，无按键含义 |

- 元素 `type` 编码：1 = Input、129 = Output、5 = Collection。
- 下次真机逐键按下时，对照 0x0C Consumer 的 usage 回填映射表；0x14 输出项不参与按键识别。

### 授权区分（避免误判）

- **App 进程**：已获「输入监控」授权，AW1517 可 Open、元素树可遍历。
- **独立命令行探针**（`/private/tmp/hid_enum`，auth=0）：未授权，`IOHIDManagerOpen` 返回权限错误；这是探针自身授权状态，不代表 AW1517 设备不可达。
- 回填映射仍需在真机逐键按下时捕获 `usagePage:usage`；当前描述符可落点只有 0x0C Consumer 子用法，0x14 为输出项。

## 五、复现

```bash
# 工程 SMCReader 副本（init 放开、外部 PowerSensor/SystemSensor/DiskTemp 依赖注释），
# 探针入口枚举 #KEY 并逐键读类型 / 尺寸 / 解码值；临时产物在 /tmp，不入库。
swiftc -O -target x86_64-apple-macos12.0 \
  -framework IOKit -framework CoreFoundation \
  /tmp/smc_lib.swift /tmp/main.swift -o /tmp/probe
/tmp/probe > /tmp/smc_17r4_dump.txt
```
