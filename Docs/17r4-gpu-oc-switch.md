# AW17R4 显卡切换（Fn+F7）与 OpenCore 勘察记录

> 结论先行：macOS 这套引导上，**复刻不了 Windows 下的 F7 显卡热切换**。App 侧只做「写 NVRAM 标记 → 重启提示」，
> OpenCore 侧本轮**不改 EFI config**，现有核显配置作为唯一可引导配置。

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
- **这条链只在 Windows 存在**：macOS 没有 EMSC.dll / EMSC.sys 驱动，也没有 mux 控制 API。

## 二、17R4 EFI / OpenCore 现状（2026-12-13 实测）

### 磁盘与引导链

| 盘 | EFI 分区 | 引导器 | 用途 |
|---|---|---|---|
| disk0（320 GB） | disk0s1 NO NAME | `EFI/debian/grubx64.efi` + `BOOTX64.EFI` | Linux grub |
| disk1（256 GB） | disk1s1 NO NAME | `EFI/OC/OpenCore.efi`（唯一 OC 实例） | macOS 引导 |
| disk1s2 | — | Windows11 自身 BOOTX64 | Windows |

### OC config.plist 关键项（disk1s1/EFI/OC/config.plist）

- **Picker**：`ShowPicker=true`，`PickerMode=External`（OpenCanopy），`Timeout=3`，`PollAppleHotKeys=true`。
- **核显注入**：`DeviceProperties/Add/PciRoot(0x0)/Pci(0x2,0x0)`
  - `AAPL,ig-platform-id = 0x67b06600`（`AAAbWQ==`），`device_type = VGA compatible controller`
  - `framebuffer-patch-enable=1`，`framebuffer-unifiedmem=0x8000`，`model = Intel HD Graphics 630`
- **独显（GTX1060）**：无 DeviceProperties 注入、无屏蔽 kext、无专用 SSDT。
- **PlatformInfo**：`SystemProductName = MacBookPro16,1`，`Automatic=true`。
- **ACPI/Add**：ALS0 / EC / MCHC / PLUG / PNLF / RTCAWAC / SBUS / USB-Reset / USBX，均为常规补丁，**不含独显屏蔽表**。

### boot-args 参数语义（已核实）

```
ngfxgl=1 ngfxcompat=1 -v alcid=11 revpatch=sbvmm ipc_control_port_options=0 brcmfx-country=#a
amfi=0x80 amfi_get_out_of_my_way=0x1
```

- `ngfxgl=1`：禁用 NVIDIA 上的 Metal 支持（对应 `disable-metal` 属性）。
- `ngfxcompat=1`：忽略 NVDAStartupWeb 兼容性检查（对应 `force-compat` 属性）。
- 二者是 **NVIDIA Web Driver 时代的兼容参数，不是独显屏蔽开关**；真正禁用独显用 `-wegnoegpu` 或在独显 PCI 路径加 `disable-gpu` 属性。当前 config 未使用这两种方式。

## 三、OpenCore 能力边界（决定本轮能做到哪一步）

1. **不支持启动期选择多份 config.plist**。OpenCore 官方明确：一个 EFI 目录固定读取同目录 `config.plist`，
   不能在 Picker 里切到另一份配置（多配置需复制整套 OC 目录 + patch bootstrap 路径 + 外部引导链，如 rEFInd/BIOS 启动项）。
2. **不能按自定义 NVRAM 键条件加载 SSDT / DeviceProperties**。OC 没有「读 `alienmac-gpu-mode` 再决定注入哪套表」的条件化能力。
3. **DeviceProperties 是全局静态**，不支持按启动项注入不同的独显节点属性。
4. **独显在当前系统点不亮**：GTX1060 的 NVIDIA Web Driver 只到 10.13.6，本机跑 macOS 26（Darwin 25.6.0），无可用驱动；
   无论 OC 怎么配，独显直连内屏都无法显示。

## 四、本轮决定（保守固化，低风险可逆）

- **不改 disk1s1/EFI/OC/config.plist**，现有核显配置作为唯一可引导配置。
- App 内 GPU 切换闭环：选档 → 提权 helper 写 NVRAM 标记 → 回显「待重启由 OC 加载」→ 清除标记；
  写入进行中禁用重复下发（防 toggle 连点）。App 不落地自动重启命令。
- NVRAM 标记键：`alienmac-gpu-mode`，取值 `integrated` / `discrete`；helper 子命令 `nvram set <mode>` / `nvram clear`。
- **标记与 OC 不自动联动**：OC 读不到这个键，重启后不会据此切换显卡；标记当前仅作记录与重启提示。
- 自检回滚：`detectActualIsDiscrete()` 在 macOS 26 读不出独显拓扑时返回 nil，不做方向误判、不回滚。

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
