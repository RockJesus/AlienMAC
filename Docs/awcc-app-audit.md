# AWCC 逆向结论对照 App 复核备忘（2026-12-09 · Alienware 17 R4）

> 对照本次从本机 AWCC 官方资源（DLL / .apt / 服务端缓存）与既有 USBPcap 实抓得出的结论，
> 复核 AlienMAC 源码与缓存数据。分「已核对通过」「需修改/清理」「待真机复核」三档。

## 一、已核对通过（无需改）

1. **11 盏硬件灯寻址表正确**：`AlienFXTypes.wireAddress` 的 group/mask 与实抓帧逐条一致
   （ZoneID 2–12，LedID 0/1/2/3/5/6/7/10/11/12/13），mask = 1<<LedID 全部复算无误。
2. **下发路径对无地址灯区已兜底**：`HIDManager.setZones` 用 `orderedHardware.filter` 只取 11 盏；
   `setZoneColors` 对 `hardwareAddress == nil` 的灯区 `continue`，宏键/电源不会被构造颜色帧。
3. **宏键边界标注正确**：`macroKeys.isBrightnessOnly == true`，不在 `hardwareZones`；
   本地 API 实体 kind 标为 `brightness`（`LocalAPIPayload.zoneLights`）。
4. **能力表缓存与 DLL 一致**：tempo 100–1000 / 默认 200，亮度 20–100，GoDark `[Fn+F12]`，支持小键盘。
5. **主题与调色板条目数对齐**：catalog 13 套主题动作数与本次解析一致（67/37/33/49/42/52/21×7），
   17R4 palette 20 条、22 种动画清单齐全。

## 二、需修改 / 清理（2026-12-09 整改）

### B1（优先 · UI 误导）电源键面板仍暴露颜色选择器与亮度滑杆，但真机不下发 ✅ 已处理
- 位置：`ContentView.swift` 开机键设置段（原 2672–2681）。
- 处理：保留「跟随灯区颜色」开关（对应 HA switch 语义 + 3D 预览）；颜色选择器标签改为「预览颜色」，
  并在段首与段尾各加一句说明：本机电源键无独立 RGB、由固件按电源状态自动指示，颜色/亮度仅作用于 3D 预览，
  不下发到设备。删除原「外圈光与外星人头图标以该亮度点亮，0% 即熄灭」的真机误导文案。

### B2（死代码）电源键状态块下发链路已无调用点 ✅ 已删除
- 已移除 `AlienFXController.setPowerButton` 与 `AlienFXHIDManager.setPowerButtonColor`
  整条状态块写入链路（`0x08` 状态块遍历 + 掩码 0 颜色帧）。
- 复核确认全仓无业务调用；UI/3D/配置/HA 侧的 `powerButton` 引用均与下发链路无关，保留。

### B3（UI 边界）宏键被混入键盘选区 / 跑马灯 / 键盘灯集合 ✅ 已处理
- 已从 `marqueeZoneOrder`、`keyboardZones`、`selectKeyboard()` 剔除 `.macroKeys`；
  选区 chip 网格与「全选」改用 `orderedHardware`（11 盏可上色硬件灯），宏键/电源不再进入颜色选区网格。
- 宏键仍保留在 3D 模型、键盘目录、HA 亮度实体（kind=brightness）与亮度说明中。

### B4（数据补强 · 次要）调色板只存显示色，缺 RealColor 实际下发色 ⏸ 预留字段，数据待回灌
- 本地缓存（`awcc-catalog.json` / `awcc6-presets.json`）只存了 DLL `ColorToShow`（argb），
  不含 `RealColor`；本机无原始数据可回灌。
- 已在 `AWCCPaletteEntry` 增加可选字段 `realArgb: String?`（缺失时退回 `argb`），为将来回灌留位。
- 后续需回 Windows AWCC DLL 重新解析 RealColor 列再回灌；当前 palette 仅展示、不参与帧下发，不影响真机灯色。

### B5（注释陈旧 · 清理项）LightZone 旧 Position 注释与 wireAddress 不符 ✅ 已订正
- `AlienFXTypes.swift` 11 盏灯注释由旧「group · 掩码」口径改为 `ZoneID · LedID · mask`，
  与 `wireAddress` 逐条对齐；电源占位注释同步改为「无可寻址 RGB、仅 UI/3D 占位」。

## 三、两项挂起项的复核结论（2026-12-09）

### 3.1 电源键：确认无独立可寻址 RGB，维持保守实现

证据链（静态资源 + SDK 边界 + 两轮实抓）：

- **静态表**（`r4-tables.json`）：Power LED（LedID 8，GroupID 8）没有对应的可寻址 Zone 成员；
  ZoneID 1 / 19 Power 为 `Fixed=true`、Flags `8004/8000`；ZoneID 13–18 六个电源状态区 Flags `0000`、`Fixed=true`；
  而 11 盏可寻址区（ZoneID 2–12）Flags `007F`、`Loop=true`。
- **SDK 边界**：`LightFX.dll` 只暴露 Initialize / Reset / Update / Release / GetNumDevices /
  GetNumLights / SetLightColor，**没有电源状态色接口**。
- **动态抓包**：`cap-lfx.pcap` + `cap-test2.pcap` 两轮共 400 帧，颜色帧 zone 只出现 0x01 与 0x02–0x0C；
  没有任何指向 Group8 的独立 RGB 颜色帧。唯一 zone 0x0D 帧 `02 03 0D 0F 02 10` 是文档已标注的「清剩余区」占位帧，不是上色帧。
- **既有结论**：AWCC GUI 的「应用」当场不向 `VID_187C` 写实时帧，下发只走 SDK/服务侧会话。

**结论**：17 R4 主机软件侧没有可寻址的电源 RGB 写入位；电源 LED 由 EC/固件按电源状态
（AC/DC/充电/低电/睡眠）自动点亮。App 继续按 B1/B2 的保守方案处理即可。
**唯一残留风险**：缺一条「主动修改电源指示色」的正面对照抓包；但两条下发路径（GUI、LightFX）
都不提供电源色入口，该风险不改变当前实现。

### 3.2 tempo / 0x0E 前置帧：字节口径部分厘清，App 编码位置存疑（暂不改帧）

实抓样本（`cap-lfx.pcap`，7 条 0x0E）：

```
02 0E 00 64 0B B8      ; 第3字节 0x64=100
02 0E 00 C8 0B B8      ; 第3字节 0xC8=200
```

- **第 3 字节 = tempo 刻度**：官方能力表亮度范围 20–100，200 不可能是亮度；tempo 区间 100–1000、
  默认 200，样本 100 / 200 正好落在该区间。
- **第 4–5 字节 `0x0BB8`=3000 在所有样本恒定**，是固定基准/超时常量，不是 tempo。
- **App 现状**（`AlienFXHIDManager.swift` 681 / 720）：帧 `[0x0E, 0x00, 0x64, tempoLo, tempoHi]`——
  第 3 字节写死 100，把 App 内部 tempo(ms) 放进第 4–5 字节。与抓包字节布局
  （第 3 字节=tempo 刻度，第 4–5 字节=恒定 3000）**位置对不上**。
- **单位口径错位**：App 内部 tempo 是 ms 周期（默认 2000，clamp 100–20000）；官方帧 tempo 刻度
  100–1000、默认 200，是两套单位；当前下发等于把 ms 值直接当刻度写。

**判定**：上色主流程（复位→颜色→提交）真机已验证正常，0x0E 前置帧位置偏差不影响点灯；
节奏参数是否被固件正确采纳，肉眼不可见差异。**暂不改下发帧**。
待补一轮「拖速度档位、逐档抓 0x0E 帧」的多档样本，才能定死：tempo 刻度与 ms 的换算系数、
第 4–5 字节常量的确切含义。现有真机链路造不出速度变化（GUI 不下发、LightFX 无速度 API）。

> 旁证：既有节奏分析里把 0x0E 第 3 字节误记为「亮度」，按官方亮度上限 100 可排除；
> 真机抓包中也从未出现 0x1C 帧，AWCC 亮度是在软件侧压进 RGB 的（与该分析第 102 行结论一致）。

## 四、关键源码定位

- 灯区/地址/枚举：`Sources/Models/AlienFXTypes.swift`
- 帧构造与电源状态块：`Sources/Services/AlienFXHIDManager.swift`
- 控制器下发：`Sources/Services/AlienFXController.swift`
- 选区/动作/下发编排：`Sources/ViewModels/LightingViewModel.swift`
- HA/本地 API 实体类型：`Sources/Services/LocalAPIPayload.swift`
- 协议帧与会话：`Docs/awcc-wire-protocol.md`
