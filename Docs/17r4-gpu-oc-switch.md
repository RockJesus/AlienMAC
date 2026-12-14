# AW17R4 显卡切换（Fn+F7）与 OpenCore 勘察记录

> 结论先行：macOS 用户态没有 mux 控制 API，**运行中不能热切内屏显卡**；本链路改下次启动加载的 OpenCore 配置，重启生效。
> 底层 AML 方法经薄 kext 理论可达（内核内调用），可达性与 kext 架构见 [17r4-acpi-emsc.md](17r4-acpi-emsc.md)。

## 一、Windows 侧已实测的机制（参照系）

按 Fn+F7 的完整链条（真机双向验证通过，见参考包 `docs/09-gpu-switch-emsc.md`）：

```
Fn+F7 → EC 事件（合成键盘 vk=0xFF / scan=0x39，仅是影子）
      → AWUserAlertMessage.exe "57 1" → 弹框 [Restart Now]
      → CPL_ControlMethod{ "SWUV", 0 } 经 EMSC.dll → EMSC.sys IOCTL（\\.\DosCPLEMSC）
      → DoExitWin(1) 重启
```

- `SWUV` 是 **toggle 语义**：Hybrid→Discrete 再发一次回 Hybrid；返回 rc=1 只代表 IOCTL 送达，不判成败。
- 判据看 DISPLAYCONFIG 活动路径：内屏 AUO109D 挂 Intel = Hybrid；挂 NVIDIA GTX1060 = Discrete。
- **Windows 封装层只在 Windows 存在**：macOS 没有 EMSC.dll / EMSC.sys 驱动；底层 AML 方法 `SWUV` 对应设备已被 macOS 枚举（`CPL0004`），但用户态无公开 API 调用，须经薄 kext 在内核内 `evaluateObject`（详见 [17r4-acpi-emsc.md](17r4-acpi-emsc.md)）。

## 二、17R4 EFI / OpenCore 现状（2026-12-13 实测）

### 磁盘与引导链

| 盘 | EFI 分区 | 引导器 | 用途 |
|---|---|---|---|
| disk0（256 GB） | disk0s1 NO NAME | `EFI/OC/OpenCore.efi`（唯一 OC 实例） | macOS 引导 |
| disk0s2 | — | Windows11 自身 BOOTX64 | Windows |
| disk1（320 GB） | disk1s1 NO NAME | `EFI/debian/grubx64.efi` + `BOOTX64.EFI` | Linux grub |

> 分区编号按当前 macOS 实测视角；不同系统视角下磁盘编号可能对调，定位 OC 以 `EFI/OC/OpenCore.efi` 为准。

### OC config.plist 关键项（disk0s1/EFI/OC/config.plist）

- **Picker**：`ShowPicker=true`，`PickerMode=External`（OpenCanopy），`Timeout=3`，`PollAppleHotKeys=true`。
- **核显注入**：`DeviceProperties/Add/PciRoot(0x0)/Pci(0x2,0x0)`
  - `AAPL,ig-platform-id = 0x67b06600`（`AAAbWQ==`），`device_type = VGA compatible controller`
  - `framebuffer-patch-enable=1`，`framebuffer-unifiedmem=0x8000`，`model = Intel HD Graphics 630`
- **独显（GTX1060）**：无 DeviceProperties 注入、无屏蔽 kext、无专用 SSDT。
- **PlatformInfo**：`SystemProductName = MacBookPro16,1`，`Automatic=true`。
- **ACPI/Add**：ALS0 / EC / MCHC / PLUG / PNLF / RTCAWAC / SBUS / USB-Reset / USBX，均为常规补丁，**不含独显屏蔽表**。

### boot-args 参数语义（已核实）

真机基线（discrete 态，2026-12-14 回读）：

```
alcid=11 revpatch=sbvmm ipc_control_port_options=0 brcmfx-country=#a
amfi=0x80 amfi_get_out_of_my_way=0x1 igfxpavp=1
```

- 历史上曾出现的 `ngfxgl=1`（禁用 NVIDIA Metal）、`ngfxcompat=1`（忽略 NVDAStartupWeb 兼容检查）是 **NVIDIA Web Driver 时代的兼容参数，不是独显屏蔽开关**；当前基线已不含二者。
- 真正禁用独显用 `-wegnoegpu` 或在独显 PCI 路径加 `disable-gpu` 属性；本链路用前者。

## 三、OpenCore 能力边界（决定本轮能做到哪一步）

1. **不支持启动期选择多份 config.plist**。OpenCore 官方明确：一个 EFI 目录固定读取同目录 `config.plist`，
   不能在 Picker 里切到另一份配置（多配置需复制整套 OC 目录 + patch bootstrap 路径 + 外部引导链，如 rEFInd/BIOS 启动项）。
2. **不能按自定义 NVRAM 键条件加载 SSDT / DeviceProperties**。OC 没有「读 `alienmac-gpu-mode` 再决定注入哪套表」的条件化能力。
3. **DeviceProperties 是全局静态**，不支持按启动项注入不同的独显节点属性。
4. **独显在当前系统点不亮**：GTX1060 的 NVIDIA Web Driver 只到 10.13.6，本机跑 macOS 26（Darwin 25.6.0），无可用驱动；
   无论 OC 怎么配，独显直连内屏都无法显示。

## 四、落地链路（改 OC config.plist，重启生效，可一键回滚）

> 对应方案 A：在 iMac 开发、17R4 仅测试。macOS 用户态无 mux 控制 API，运行中不能热切内屏显卡；
> 本链路只改下次启动加载的 OpenCore 配置，重启后生效。经薄 kext 在内核内触发固件 mux toggle 是另一条路线，仍需重启生效，见 [17r4-acpi-emsc.md](17r4-acpi-emsc.md)。

### 4.1 提权 helper 子命令（root 身份，一次性进程）

| 子命令 | 作用 |
|---|---|
| `oc set integrated` | 核显态：boot-args 追加 `-wegnoegpu`（WG 屏蔽除 iGPU 外所有 GPU） |
| `oc set discrete` | 独显方向：移除 `-wegnoegpu`（当前 macOS 26 独显点不亮，仅占位） |
| `oc restore` | 恢复改动前基线备份（`config.plist.bak-alienmac`） |
| `oc status` | 只读回读：当前是否屏蔽独显、是否存在基线备份 |

### 4.2 安全与回滚

- **定位**：遍历 `/Volumes/*/EFI/OC`，必须同时存在 `config.plist` 与 `OpenCore.efi` 才命中；
  未挂载时解析 `diskutil list` 挂载候选 EFI 分区。不硬编码磁盘号。
- **备份**：首次改写前把当前 `config.plist` 复制为 `config.plist.bak-alienmac`；已有基线不覆盖，
  保留改动前原始配置。`oc restore` 把基线拷回并 `plutil -lint` 校验。
- **最小改动**：只增删 boot-args 里的 `-wegnoegpu`；不碰核显注入、PlatformInfo、其他 kext / SSDT。
- **写后回读校验**：写回并 lint 通过后重新解析 config.plist，确认磁盘上的标记与目标一致；
  不一致或 lint 失败则如实报错，不覆盖原配置。
- **不落地自动重启命令**：App 只改配置，重启由用户自行执行。

### 4.3 仍存在的硬边界（UI 已如实标注）

- **独显在 macOS 26 点不亮**：GTX1060 Web Driver 只到 10.13.6，本机 macOS 26 无可用驱动；
  即便切到「性能 · 独显」，内屏仍由核显输出，独显不会被驱动。独显方向是占位，等未来支持独显的系统版本。
- **`-wegnoegpu` 不依赖独显 PCI 路径**：第一版不做 DeviceProperties `disable-gpu` 保险项
  （独显精确 PCI 路径尚未在真机用 gfxutil/device-path 取到，路径写错会误屏蔽）。
- NVRAM 标记键 `alienmac-gpu-mode`（`nvram set/clear`）保留作为 App 内期望记录；真正生效的是 OC 配置。

### 4.4 真机端到端验证记录（2026-12-14，17R4 / macOS 26.7.3）

经 bundle 内 root helper 直跑子命令，双向各重启一次，OC 配置与 NVRAM 标记均落盘并回读校验通过：

**integrated（核显态，屏蔽独显）**

- `oc set integrated`：boot-args 追加 `-wegnoegpu`，生成基线备份 `config.plist.bak-alienmac`，回读 `shielded=true`；`nvram set integrated` 写入 `alienmac-gpu-mode=integrated`。
- 重启后实测：`nvram boot-args` 带 `-wegnoegpu`；PCI 枚举中无 `pci10de,10f1`、无 vendor `10de`（小端 `de100000`）；`system_profiler SPDisplaysDataType` 仅 Intel HD Graphics 630，内屏 1920×1080 Main Display，Metal 3。独显已从 macOS 枚举剥离。

**discrete（恢复基线）**

- `oc set discrete`：移除 `-wegnoegpu`，回读 `shielded=false`；`nvram clear` 清除 `alienmac-gpu-mode`。
- 重启后实测：boot-args 回到基线（无 `-wegnoegpu`）；`pci10de,10f1` 重新枚举、vendor `10de` 出现；内屏仍由核显输出（独显在 macOS 26 无 Pascal 驱动，无加速节点，符合 4.3 硬边界）。
- 两次改写后 config.plist 顶层均为 dict、`Kernel.Add` 59 条完整，未出现历史裸 array 缺陷；基线备份保留可 `oc restore` 回滚。

> 判定口径：`-wegnoegpu` 屏蔽的是独显在 macOS 侧的枚举/驱动匹配；`detectActualIsDiscrete()` 走 IOAccelerator 节点类名探测，黑苹果读不出独显归属时返回 nil，不做方向误判与自检回滚。

## 五、未来方向（换支持独显的系统版本后再做）

- 前提：存在可驱动 GTX1060 的系统版本与对应 Web Driver（当前 macOS 26 不满足）。
- 双配置需复制整套 OC 目录（如 `EFI/OC-IGPU`、`EFI/OC-DGPU`），patch `OpenCore.efi` / `bootstrap.efi` 的目录路径，
  再用 rEFInd 或 BIOS 启动项链加载；两套 config 的 DeviceProperties / boot-args 分别配核显与独显注入。
- 仍需在启动菜单手动选择；OC 本身不会按 NVRAM 标记自动选配置。

## 六、遗留与阻塞

- **F7 私有键标识待真机采集回填**（#118）：当前标准媒体键走 sysdef 通道（音量 0/1、静音 7、亮度 2/3），
  AW1517 的 HID value 回调未捕获到私有 Fn 键；F7 触发挂载点已在 `GpuModeController.armPendingToggle()`，
  待采集到真实 usage 后接入映射表。
- 17R4 上一份 panic（`panic-2026-12-13-053410.txt`）为 WindowServer watchdog 超时（用户态卡死），与显卡引导无关。
