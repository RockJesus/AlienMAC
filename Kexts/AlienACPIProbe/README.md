# AlienACPIProbe — 17R4 EMSC / CPL0004 ACPI 只读探针

> 这是 F7 显卡切换链路的**第 1 步（只读探针）**。整体可达性评估、方法清单与三条路线见
> [Docs/17r4-acpi-emsc.md](../../Docs/17r4-acpi-emsc.md)，原始固件侦察见
> [Docs/reference/acpi/CPL0004-ACPI-侦察报告.md](../../Docs/reference/acpi/CPL0004-ACPI-侦察报告.md)。

## 一、当前范围（刻意收窄）

- 匹配 `IOACPIPlane` 下节点 `EMSC`（`_HID`/`name = CPL0004`）；仅用 `IONameMatch = CPL0004` 命中（对齐苹果 `AppleHPET` 范例，不对保留键 `name` 再做 `IOPropertyMatch` 等值比较）。
- `start()` 内只调用固件**只读**方法 `GOPS(0)`，读取 CDSP 输出位图，作为 registry property 回写。
- **不暴露 `IOUserClient`、不接 App、不调用 `SWUV()`**。后续若要做切换，先把本探针的只读链路在真机验证通过，再单独加 UserClient 与 `SWUV` 调用。

## 二、目录结构

```
Kexts/AlienACPIProbe/
  AlienACPIProbe.xcodeproj/  # 标准 kernel-extension 工程（xcodebuild 驱动）
  Sources/
    AlienACPIProbe.cpp       # IOService 子类 + GOPS 只读求值
    AlienACPIProbe.h
  kmod/                      # 内核模块入口桩（c_start/c_stop/cplus_*）
  Info.plist                 # kext bundle 元信息 + 匹配键 + KPI 依赖
  build.sh                   # 调 xcodebuild 产出 build/kexts/AlienACPIProbe.kext
  README.md
```

编译产物在 `build/kexts/`（已被 `.gitignore` 排除，不入库）。

## 三、编译

```bash
Kexts/AlienACPIProbe/build.sh
```

- 目标架构：`x86_64`（17R4 为 Intel）；部署目标 macOS 10.13。
- 内核头取 macOS SDK 的 `Kernel.framework/Headers`；链接 SDK 自带 `libkmod`/`libkmodc++` 与内核 C++ 运行时。
- 产物：`build/kexts/AlienACPIProbe.kext`，ad-hoc 签名。
- 校验项：`plutil -lint`、`file` 确认 `Mach-O 64-bit kext bundle`、`kextlibs` 核对 KPI 依赖。

## 四、真机加载与回读验证（17R4）

### 4.1 装入 OC Kexts（推荐，常驻）

1. 挂载 17R4 的 EFI 分区；卷号随启动漂移，以目录内同时存在 `EFI/OC/OpenCore.efi` 与 `config.plist` 的卷为准（另一卷为 grub）。
2. 把 `build/kexts/AlienACPIProbe.kext` 复制到 `EFI/OC/Kexts/`。
3. 在 `EFI/OC/config.plist` 的 `Kernel/Add` 列表补一项（与现有第三方 kext 同格式），启用本 kext。
4. 重启进入 macOS。

### 4.2 临时加载（可选，重启失效）

```bash
sudo kextutil build/kexts/AlienACPIProbe.kext
```

> 实测：17R4 上临时 `kextutil` 会被 kernelmanagerd 的用户批准关卡拦截（退出码 27，提示在系统设置批准），非交互环境无法绕过；未签名 kext 放行前提是 boot-args 已含 `amfi=0x80 amfi_get_out_of_my_way=0x1`（当前 OC 配置已具备）。**常驻验证以 4.1 的 OC 注入为准**，临时加载仅在已完成一次用户批准后可用。

### 4.3 回读结果

```bash
# 看本探针节点回写的 CDSP / ProbeStatus / RawType / RawValue
ioreg -r -c AlienACPIProbe -l -w0
```

> 本机对第三方 kext 的内核日志通道不可见（正常工作的 Lilu/ECEnabler 等同样无记录），判定以 ioreg registry 属性为准，不要以日志为空下结论。

回写属性：

| 属性 | 含义 |
|---|---|
| `ProbeStatus` | `ok` = 只读求值成功；`GOPS 方法不可见` / `GOPS 求值失败` = 对应阶段未成功 |
| `CDSP` | GOPS 返回的位图字节（见下），仅在 `ProbeStatus=ok` 时有效 |
| `RawType` | `evaluateObject` 取回对象的类名（`OSNumber` 表示返回整数，非 Buffer/Package） |
| `RawValue` | 原始整数值，与 `CDSP` 对照，排除取值截断 |

## 五、CDSP 位图解读

`GOPS(0)` 返回 CDSP 位图，可替代 Windows 的 DISPLAYCONFIG 判模式：

| 位 | 值 | 含义 | 设备码 |
|---|---|---|---|
| bit1 | 0x02 | PEG / 独立显卡 | 0x0100 (`IDSB`) |
| bit2 | 0x04 | IGD 或 DP | 0x0300 (`IGDP`) / 0x0302 (`IDPD`) |
| bit0 | 0x01 | HDMI | 0x0301 (`IHDI`) |
| bit3 | 0x08 | 内屏 LCD | 0x0400 (`ILCD`) |

> 真机实测：GETD 拼装 CDSP 所用的 GFX0 设备码由 Windows 驱动 / EC 维护，黑苹果下不填充，故 macOS 里 `CDSP` 恒为 0、不能反映内屏归属（核显输出时位图位也不置位）。本探针仅验证 kext→ACPI→固件方法链路，CDSP 读数不进入 App 模式判定。

## 六、边界与风险

- **本探针不切显卡**：没有 `SWUV` 调用，也没有 UserClient 通道。
- **独显在 macOS 26 点不亮**：GTX1060 无 Pascal 驱动，即便切到独显侧，内屏仍由核显输出。这是「用不上」，不是「做不到」。
- **迭代成本**：改 kext → 装入 OC → 重启加载；若切到独显后黑屏/卡代码，需回 Windows 切回。首次动切换前确认 BIOS 可进。
- **未签名**：ad-hoc 签名仅用于本机调试；分发给其它机器需对应开发者签名或保持 amfi 放行。
