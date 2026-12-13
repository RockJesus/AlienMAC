# 17R4 Fn 组合键码表（Windows 实测 · macOS 采集对照基准）

> 机型：Alienware 17 R4（i7-7700HQ，HD 630 / GTX 1060）。
> 采集：Windows 11 低层键盘钩子 + 原始 HID 报文直读，双通道同时抓；每个键单独一按，键间夹左 Shift 信标分段。
> 用途：macOS 侧 Fn 探针采集回填时的**语义对照基准**。下表 vk/scan 是 Windows 口径；macOS 上码值不保证同数字，回填以实际 HID usage / raw report 为准。

## 一、实测码表

| 组合 | vk | scan | 类型 | 原厂功能（机主确认） |
|---|---|---|---|---|
| Fn+F1 | `0xFF` | `0x04` | 私有码 + 厂商报文 `08 01`（INTC816 Col02） | 断开 Alienware 显卡放大器 |
| Fn+F2 | — | — | EC-only（零事件） | 无线开关 |
| Fn+F3 | `0xAD` | `0x20` | 标准 VK（MUTE） | 音频静音 |
| Fn+F4 | `0xAE` | `0x2E` | 标准 VK（VOL_DOWN） | 减小音量 |
| Fn+F5 | `0xAF` | `0x30` | 标准 VK（VOL_UP） | 增加音量 |
| Fn+F6 | `0xFF` | `0x43` | 私有码 | 切换集成 / 独立显卡 |
| Fn+F7 | `0xFF` | `0x39` | 私有码 | 显卡模式相关（与 F6 同属显卡切换） |
| Fn+F8 | `0x5B`+`0x50` | `0x5B`/`0x19` | 标准组合键（Win+P） | 切换外接显示屏 |
| Fn+F9 | `0xFF` | `0x05` | 私有码 | 降低亮度（实测变暗） |
| Fn+F10 | `0xFF` | `0x06` | 私有码 | 增加亮度（实测变亮） |
| Fn+F11 | `0xFF` | `0x01` | 私有码 | 触摸板开关 |
| Fn+F12 | `0x81` | `0x69` | OEM VK | AlienFX 开关 |

### 采集修正记录

- Fn+F2 是**零事件**（EC-only）。早期把它的静默误当成漏采，导致 F3/F4/F5 语义整体前移一位；
  唯一可靠做法是"零事件也要占位"，键与键之间必须夹信标，否则静默键会让后面所有映射集体前移。
- Fn+F1 的厂商报文 `08 01` 目前只采到一次样本，需连续采 20 次确认是否恒定（恒定即该键专属前导帧，可作识别特征）。

## 二、分类与接管边界

### 类型 A：标准 VK（F3 / F4 / F5 / F8 等）
- `RegisterHotKey` 会吃掉系统默认行为（音量键不再调音量）；只想旁听则用钩子但不返回 1，让事件继续下传。
- macOS 侧落点：`NSEvent` `.systemDefined`（NX_SUBTYPE_AUX_CONTROL_BUTTONS）与标准 `keyDown`。

### 类型 B：私有码 `vk=0xFF`（F1 / F6 / F7 / F9 / F10 / F11）
- 系统本来就没映射，标准热键接口接不到，只能靠低层钩子按 `scan` 判别。
- **"能抓到"不等于"能拦下"**：亮度键实测吞掉 `0x05/0x06` 后亮度仍被系统改变——亮度在更底层被 Dell 服务 / Intel 显卡驱动直接消费，钩子吞合成键码不影响它。
  显卡切换（`0x43` / `0x39`）、触摸板（`0x01`）、放大器（`0x04`）大概率同层级；要真正阻断需 HID 下层过滤驱动（需签名，成本高，不建议）。

### 类型 C：EC-only（F2 这类零事件）
- 抓不到按键，只能反查实际状态（键盘背光亮度、性能档、触摸板开关、显卡模式）是否变化；桥侧 1Hz 轮询做差分即可知道"用户按了某个 Fn"。

## 三、macOS 侧现状（#118 进行中）

- **sysdef 已覆盖**：音量升/降（NX key 0/1）、亮度升/降（2/3）、静音（7）。
- **私有键仍静默**：F6/F7 等私有键在黑苹果输入栈更底层（EC → VoodooPS2Keyboard），用户态全局 monitor / 钩子够不到；
  标准媒体键走 EC → 系统事件，私有键被底层消费。
- **探针流水**：`~/Library/Application Support/AlienMAC/diagnostics/fn-key-probe.log`，记录 sysdef / HID value / raw report 三通道。
- **回填方式**：真机逐键按下对照流水，采到真实 `hid:<page>:<usage>` 或 raw report 特征后，登记进 `FnKeyMonitor.hidAction`；
  Windows 扫描码（`0x39` / `0x43` / `0x05`…）在 macOS 上不预设为同一数字，避免错映射。

## 四、采集规范（保证数据可用）

1. 一次只测 4 个键，键与键之间夹一次**单按左 Shift** 当信标；
2. 采集前确认没有残留探针进程在跑（多探针同写日志会产生完全相同的重复行）；
3. 不要在窗口里打字，避免普通字符混进日志；
4. 同一物理键会在 10~13ms 内重复上报两次（Intel HID 过滤器 + PS/2 键盘各一条），日志须按 `vk+scan` 在 100ms 内去重。

## 五、相关文件

- Windows 原始证据归档：[`reference/f7-windows/`](reference/f7-windows/)
- macOS 显卡切换链路（改 OC 配置、重启生效、可回滚）：[`17r4-gpu-oc-switch.md`](17r4-gpu-oc-switch.md)
- 运行时监听实现：`Sources/Services/FnKeyMonitor.swift`
