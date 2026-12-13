# 07 · Fn 组合键提取（Windows 11 实测）

> 机型：Alienware 17 R4（i7-7700HQ，SMBIOS 侧跑 macOS 时为 MacBookPro16,1）
> 目的：让自建 App（网页 UI + 本机桥）识别/接管 Fn+F1…F12
> 方法：低层键盘钩子 + 原始 HID 报文直读，双通道同时抓

---

## 1. 结论先行

1. **绝大部分 Fn 组合经过 Windows 输入栈，能被普通用户态程序抓到**，共两类事件：
   - 标准虚拟键码（`vk`）——`RegisterHotKey` 或钩子直接接；
   - `vk=0xFF` + 扩展扫描码（`scan`）——Windows 没给映射，**必须靠扫描码判别**，这批是 Dell/ Alienware 私有编码。
2. **只有极少数组合完全不冒泡**（实测 Fn+F4 零事件），这类只能反查状态变化，不能监听按键。
3. Fn 组合**不会**产生"HID 键盘用法"，不要指望从键盘设备的 raw input 里读 Fn；它走的是 ACPI→EC→HID 消费者集合/私有扫描码这条路。
4. 亮度、触摸板、AlienFX、显卡切换这几个键在你机器上是 `vk=0xFF`，说明**系统本身没有映射**——原厂功能是否生效取决于 Dell 服务（DellTechHub / AlienFusionService / AWCC）是否在替它干活，而不是 Windows 内置行为。

---

## 2. 抓取方法（可复用）

### 2.1 三个通道

| 通道 | 抓什么 | 设备/接口 | 适用 |
|---|---|---|---|
| ① 低层键盘钩子 `WH_KEYBOARD_LL` | 有 VK 的键（音量、静音、媒体、Win+P） | 全局 | 标准键 |
| ② 原始 HID 直读 | 厂商自定义事件 | `HID\VID_187C&PID_0530`（UsagePage `0xFF00`，输入 12 字节） | Alienware 私有键 |
| ③ 原始 HID 直读 | Intel HID 事件过滤器转出的消费者用法 | `HID\INTC816&Col02…Col09`（InputLen 2） | 电源/无线/自定义消费者键 |

### 2.2 两个必踩的坑

- **低层钩子必须跑在带消息循环的线程里。** 用 `while(...) Thread.Sleep()` 收不到任何回调——钩子回调是靠消息队列投递的，线程不 `GetMessage` 就永远不触发。第一版探针因此 12 个键一条键码都没抓到。
- **`vk=0xFF` 只表示"没有映射"，不是没抓到。** 真正的信息在 `KBDLLHOOKSTRUCT.scanCode` 和 `flags & LLKHF_EXTENDED` 里。
- 同一物理按键会在 10~13ms 内被上报两次（Intel HID 过滤器 + PS/2 键盘各一条），日志里必须按 `vk+scan` 在 100ms 内去重，否则会把一次按键误判为两次。
- 多个探针进程同时写同一日志文件会产生完全相同的重复行——排查前先 `Get-CimInstance Win32_Process` 清干净。

### 2.3 枚举 HID 集合

`CM_Get_Device_Interface_ListW` 在本机只返回 1 条，**用 SetupAPI（`SetupDiGetClassDevs` + `DIGCF_PRESENT|DIGCF_DEVICEINTERFACE`）才能拿到全部 10 个 HID 接口**。接口路径形如：

```
\\?\hid#vid_187c&pid_0530#6&24ce1512&0&0000#{4d1e55b2-f16f-11cf-88cb-001111000030}
```

打开用 `CreateFileW(path, GENERIC_READ, share=3, OPEN_EXISTING)`；`HID\INTC816&Col01`（键盘集合）会被其他程序独占，`err=5`，属正常，键盘事件由通道①覆盖。

工具：`tools/fn-probe.ps1`（v3，钩子线程 + 消息循环 + 逐集合读 + 实时落盘）。

---

## 3. 实测码表

采集方式：每个键单独一按、之间夹"左 Shift"信标（`vk=0xA0`）分隔，日志按信标切段，避免多码按键错位。

| 组合 | 实测事件 | 扫描码 | 类型 | 原厂功能（已由机主确认） |
|---|---|---|---|---|
| Fn+F1 | `vk=0xFF` scan=`0x04` ext + 厂商 HID `08 01`@Col02 | 0x04 | 私有码 + 厂商报文 | 断开 Alienware 显卡放大器 |
| Fn+F2 | **零事件** | — | EC-only | 无线开关 |
| Fn+F3 | `vk=0xAD` MUTE | 0x20 | 标准 VK | 音频静音 |
| Fn+F4 | `vk=0xAE` VOL_DOWN | 0x2E | 标准 VK | 减小音量 |
| Fn+F5 | `vk=0xAF` VOL_UP | 0x30 | 标准 VK | 增加音量 |
| Fn+F6 | `vk=0xFF` scan=`0x43` ext | 0x43 | 私有码 | 切换集成/独立显卡 |
| Fn+F7 | `vk=0xFF` scan=`0x39` ext | 0x39 | 私有码 | 显卡模式相关 |
| Fn+F8 | `vk=0x5B` LWIN + `vk=0x50` P（隔 11ms） | 0x5B/0x19 | 标准组合键 | 切换外接显示屏（即 Win+P） |
| Fn+F9 | `vk=0xFF` scan=`0x05` ext | 0x05 | 私有码 | 降低亮度（实测确认变暗） |
| Fn+F10 | `vk=0xFF` scan=`0x06` ext | 0x06 | 私有码 | 增加亮度（实测确认变亮） |
| Fn+F11 | `vk=0xFF` scan=`0x01` ext | 0x01 | 私有码 | 触摸板开关 |
| Fn+F12 | `vk=0x81` scan=`0x69` | 0x69 | OEM VK | AlienFX 开关 |

> 采集修正记录：第一轮把 Fn+F2 的"零事件"误当成漏采，导致 F3/F4/F5 的语义整体错位一位。**唯一可靠的判定方式是"零事件也要占位"**——按键之间必须夹信标，否则一个静默键会让后面所有映射集体前移。

补充：Fn+F1 除了键盘事件，还在 `INTC816&Col02`（UsagePage `0x0001` / Usage `0x000C`，InputLen 2）上吐一条固定报文 `08 01`。

官方手册的快捷键清单（Alienware 17 R4 / m17 R4 一致部分）：
Fn+F1 断开显卡放大器、Fn+F2 无线开关、Fn+F3 静音、Fn+F4 音量减、Fn+F5 音量加、Fn+F6/F7 切换集成与独立显卡、Fn+F8 切换外接屏、Fn+F9 亮度减、Fn+F10 亮度加、Fn+F11 触摸板、Fn+F12 AlienFX。

---

## 4. App 侧接管策略（按类型分）

### 类型 A：标准 VK（F3/F4/F5/F8 等）

最省事的做法是 `RegisterHotKey`，但这会**吃掉**系统默认行为（比如音量键不再调音量）。若只想"旁听"，用钩子但不返回 1，让事件继续下传：

```csharp
// 旁听模式：不改系统行为
if (code >= 0 && (wp == WM_KEYDOWN || wp == WM_SYSKEYDOWN)) {
    var k = (KBDLLHOOKSTRUCT)Marshal.PtrToStructure(lp, typeof(KBDLLHOOKSTRUCT));
    if (k.vkCode == 0xAF) Bridge.Push("fn.f5.volume_up");
    // 不要 return (IntPtr)1
}
return CallNextHookEx(IntPtr.Zero, code, wp, lp);
```

### 类型 B：私有码 `vk=0xFF`（F1/F6/F7/F9/F10/F11）

这些键系统本来就没映射，`RegisterHotKey` 完全接不到，只能钩子 + 按 `scan` 判别。

**但"能抓到"不等于"能拦下"。** 亮度键实测（`-Swallow 05,06`，钩子稳定返回 1 吞掉事件，日志逐条 `[SWALLOW]` 确认）：

| 实验 | 结果 |
|---|---|
| 基线亮度 80%，吞掉 `0x05/0x06`，按键 5 次 | 亮度仍被系统改变 |

结论：**亮度是在输入栈更底层被处理的**——Dell 服务或 Intel 显卡驱动直接消费 HID 消费者用法/EC 事件，钩子吞掉合成出来的键码并不影响它。所以亮度这条只能"旁听 + 自绘 OSD"，不能靠吞键码接管。

同理，`0x43 / 0x39 / 0x01 / 0x04` 这几个（显卡切换、触摸板、放大器）大概率也是同一层级在处理，别指望吞掉就万事大吉——真要阻断，得加 HID 下层过滤驱动（需签名，成本高，不建议为这类需求上）。

```csharp
static readonly Dictionary<int,string> FnMap = new() {
    { 0x04, "fn.f1.graphics_amp" },
    { 0x43, "fn.f6.gpu_switch"   },
    { 0x39, "fn.f7.gpu_switch_2" },
    { 0x05, "fn.f9.brightness_down" },
    { 0x06, "fn.f10.brightness_up"  },
    { 0x01, "fn.f11.touchpad"       },
    { 0x69, "fn.f12.alienfx"        },
};
// 仅当 vk==0xFF 时按 scan 查表；F12 是 vk==0x81 而不是 0xFF，单独判断
```

亮度可用 WMI 直接读写，App 侧做被动跟随/自绘 OSD 时用它取当前值：

```powershell
# 读
(Get-CimInstance -Namespace root/wmi -ClassName WmiMonitorBrightness).CurrentBrightness
# 写（0-100）
$m = Get-CimInstance -Namespace root/wmi -ClassName WmiMonitorBrightnessMethods
Invoke-CimMethod -InputObject $m -MethodName WmiSetBrightness -Arguments @{ Timeout = 0; Brightness = 50 }
```

### 类型 C：EC-only（Fn+F4 这类零事件的）

抓不到按键，只能反查状态：键盘背光亮度、性能档、触摸板开关、显卡模式这些**实际值**有没有变。桥侧提供一个 `state` 轮询（1Hz），App 侧做差分即可知道"用户按了某个 Fn"。

---

## 5. 给前端的事件契约

```json
{ "t": "fn", "key": "fn.f5.volume_up", "src": "vk", "code": "0xAF", "ts": 1765... }
{ "t": "fn", "key": "fn.f9.brightness_down", "src": "scan", "code": "0x05", "ts": 1765... }
{ "t": "fn", "key": "fn.f4.unknown", "src": "state", "code": "-", "ts": 1765... }
```

`src` 区分来源：`vk` / `scan` / `state`。前端不要假设每个 Fn 键都有 `src=vk`。

---

## 6. 待确认 / 未完成

- ~~F2/F3 语义与手册差一位~~ **已解决**：Fn+F2 是零事件（无线开关），此前把它的静默当漏采，导致后面整体错位。码表已按机主确认修正。
- ~~亮度键能否被接管~~ **已解决**：不能。吞键码无效，亮度在更低层处理；走旁听 + 自绘 OSD。
- Fn+F1 的厂商报文 `08 01` 目前只出现一次样本，需要在 App 里连续采 20 次确认是否恒定（若恒定就是"该键专属前导帧"，可直接当识别特征）。
- `0x43 / 0x39`（显卡切换）按下后系统行为未逐一验证——切集成/独立显卡在 Windows 侧通常也没真实效果，可能只是 AWCC 记账。
- `HID\INTC816&Col01` 被独占（err=5），若要连键盘集合的原始报文，需要在驱动加载前抢占或用 `RIDEV_INPUTSINK` 走 Raw Input。

---

## 7. 复现步骤

```powershell
# 单次抓取（管理员不必须，但建议）
pwsh -File tools\fn-probe.ps1 -Seconds 120
# 按完看 tools\fn-probe.log
```

采集规范（重要，否则数据不可用）：
1. 一次只测 4 个键，键与键之间夹一次**单按左 Shift** 当信标；
2. 不要在窗口里打字（会把普通字符混进日志）；
3. 采集前先确认没有残留探针进程在跑。