#!/usr/bin/env python3
"""生成 Resources/awcc-generation-models.json —— AWCC 历代支持的笔记本 / 台式机总表。

数据来源：
  * AWCC 4.8.23 AlienFX.ModelResources.*.dll 抽出的 Resources/awcc-catalog.json（31 个资源 id）
  * Dell 官方 AWCC 5.x 功能支持矩阵（Alienware support matrix）
  * Dell 官方 AWCC 6.x Supported Alienware computers / Dell G-series 列表
  * Resources/ModelCatalog.json（社区实测 6.x 整机码 + VID:PID）

原则：只录官方列表里出现过的机型或官方资源表里存在的资源 id；
      归属不确定的代号（Andromeda / Merciless / Tanaris / ASM100…）单独标注，不硬归。
"""

import json
import os

L45 = ["AWCC 4", "AWCC 5"]
L5 = ["AWCC 5"]
L56 = ["AWCC 5", "AWCC 6"]
L6 = ["AWCC 6"]
L612 = ["AWCC 6.12"]
KEYBOARD_ONLY = None

# (id, name, kind, family, line, year, generations, resource, aliases, note)
RAW = [
    # ===== M 系列（2009–2012 厚机）=====
    ("M11xR1", "Alienware M11x", "笔记本", "M11x", "M 系列", 2010, L45, "M11x", ["M11x", "M11x R1"], "11 寸轻薄，R1/R2 共用 M11x 资源"),
    ("M11xR2", "Alienware M11x R2", "笔记本", "M11x", "M 系列", 2010, L45, "M11x", ["M11xR2", "M11x R2"], "与 R1 同资源，掩码按同族推导"),
    ("M11xR3", "Alienware M11x R3", "笔记本", "M11x", "M 系列", 2011, L45, "M11xR3", ["M11xR3", "M11x R3"], "官方单独一份 M11xR3 资源"),
    ("M14xR1", "Alienware M14x", "笔记本", "M14x", "M 系列", 2011, L45, "M14x", ["M14x", "M14x R1"], "R1/R2 共用 M14x 资源"),
    ("M14xR2", "Alienware M14x R2", "笔记本", "M14x", "M 系列", 2012, L45, "M14x", ["M14xR2", "M14x R2"], "与 R1 同资源"),
    ("M15x", "Alienware M15x", "笔记本", "M15x", "M 系列", 2009, L45, "M15x", ["M15x"], "15 寸厚机，单份 M15x 资源"),
    ("M17xR1", "Alienware M17x", "笔记本", "M17x", "M 系列", 2009, L45, "M17x", ["M17x", "M17x R1"], "R1/R2 共用 M17x 资源"),
    ("M17xR2", "Alienware M17x R2", "笔记本", "M17x", "M 系列", 2010, L45, "M17x", ["M17xR2", "M17x R2"], "与 R1 同资源"),
    ("M17xR3", "Alienware M17x R3", "笔记本", "M17x", "M 系列", 2011, L45, "M17xR3", ["M17xR3", "M17x R3"], "官方单独一份 M17xR3 资源"),
    ("M17xR4", "Alienware M17x R4", "笔记本", "M17x", "M 系列", 2012, L45, "M17xR3", ["M17xR4", "M17x R4"], "官方资源表无 R4 独立条目，按 M17xR3 同族映射"),
    ("M18xR1", "Alienware M18x", "笔记本", "M18x", "M 系列", 2011, L45, "M18x", ["M18x", "M18x R1"], "R1/R2 共用 M18x 资源"),
    ("M18xR2", "Alienware M18x R2", "笔记本", "M18x", "M 系列", 2012, L45, "M18x", ["M18xR2", "M18x R2"], "与 R1 同资源"),

    # ===== Alienware 数字系列（2013–2018）=====
    ("AW13R1", "Alienware 13", "笔记本", "Alienware 13", "数字系列", 2014, L45, "Alienware13", ["Alienware 13", "13 R1"], "13 寸首代，独立 Alienware13 资源"),
    ("AW13R2", "Alienware 13 R2", "笔记本", "Alienware 13", "数字系列", 2015, L45, "Alienware13", ["Alienware 13 R2", "13 R2"], "资源表无 R2 独立条目，按 Alienware13 同族映射"),
    ("AW13R3", "Alienware 13 R3", "笔记本", "Alienware 13", "数字系列", 2016, L45, "Alienware13R3", ["Alienware 13 R3", "13 R3"], "官方单独一份 Alienware13R3 资源"),
    ("AW14", "Alienware 14", "笔记本", "Alienware 14", "数字系列", 2013, L45, "Alienware14", ["Alienware 14"], "14 寸，独立 Alienware14 资源"),
    ("AW15R1", "Alienware 15 R1", "笔记本", "Alienware 15", "数字系列", 2015, L45, KEYBOARD_ONLY, ["Alienware 15 R1", "15 R1"], "官方 4.8 资源表无 15 R1 独立资源，灯表待补"),
    ("AW15R2", "Alienware 15 R2", "笔记本", "Alienware 15", "数字系列", 2015, L45, KEYBOARD_ONLY, ["Alienware 15 R2", "15 R2"], "资源表无 R2 独立条目，灯表待补"),
    ("AW15R3", "Alienware 15 R3", "笔记本", "Alienware 15", "数字系列", 2016, L45, "Alienware15R3", ["Alienware 15 R3", "15 R3"], "官方单独一份 Alienware15R3 资源"),
    ("AW15R4", "Alienware 15 R4", "笔记本", "Alienware 15", "数字系列", 2018, L56, "Alienware15R3", ["Alienware 15 R4", "15 R4"], "AWCC 5.x 支持矩阵列出；资源按 15 R3 同族映射"),
    ("AW17R1", "Alienware 17 R1", "笔记本", "Alienware 17", "数字系列", 2013, L45, "Alienware17", ["Alienware 17", "17 R1"], "R1/R2/R3 共用 Alienware17 资源"),
    ("AW17R2", "Alienware 17 R2", "笔记本", "Alienware 17", "数字系列", 2015, L45, "Alienware17", ["Alienware 17 R2", "17 R2"], "与 R1 同资源"),
    ("AW17R3", "Alienware 17 R3", "笔记本", "Alienware 17", "数字系列", 2016, L45, "Alienware17", ["Alienware 17 R3", "17 R3", "Alienware 17R3"], "社区实测表有 27 灯区独立条目"),
    ("AW17R4", "Alienware 17 R4", "笔记本", "Alienware 17", "数字系列", 2017, L56, "Alienware17R4", ["Alienware 17 R4", "17 R4", "Alienware17R4"], "本机机型，灯表逐盏实抓核对（唯一 verified）"),
    ("AW17R5", "Alienware 17 R5", "笔记本", "Alienware 17", "数字系列", 2018, L56, "Alienware17R4", ["Alienware 17 R5", "17 R5"], "AWCC 5.x 支持；资源按 17 R4 同族映射"),
    ("AW18", "Alienware 18", "笔记本", "Alienware 18", "数字系列", 2013, L45, "Alienware18", ["Alienware 18", "18"], "18 寸，独立 Alienware18 资源"),

    # ===== m 系列（薄机 2018–2022）=====
    ("M15R1", "Alienware m15 R1", "笔记本", "m15", "m 系列", 2018, L5, KEYBOARD_ONLY, ["Alienware m15", "M15", "m15 R1", "Alienware m15R1"], "AWCC 5.x 支持；6.x 社区表有 535 灯条目"),
    ("M15R2", "Alienware m15 R2", "笔记本", "m15", "m 系列", 2019, L5, KEYBOARD_ONLY, ["Alienware M15 R2", "m15 R2"], "AWCC 5.x 支持；灯表待补"),
    ("M15R3", "Alienware m15 R3", "笔记本", "m15", "m 系列", 2020, L5, KEYBOARD_ONLY, ["Alienware M15 R3", "m15 R3", "Alienware m15R3/R4"], "社区表与 R4 合并为一条 87 灯区"),
    ("M15R4", "Alienware m15 R4", "笔记本", "m15", "m 系列", 2020, L56, KEYBOARD_ONLY, ["Alienware m15 R4", "m15 R4", "Alienware m15R4", "Alienware m15R3/R4"], "6.x 整机码 0x0304；灯表与 R3 合并"),
    ("M15R5", "Alienware m15 Ryzen Edition R5", "笔记本", "m15", "m 系列", 2021, L56, KEYBOARD_ONLY, ["Alienware m15 Ryzen Ed. R5", "m15 R5 Ryzen", "M15 R5 Ryzen Edition"], "6.x 整机码 0x0F02"),
    ("M15R6", "Alienware m15 R6", "笔记本", "m15", "m 系列", 2021, L56, KEYBOARD_ONLY, ["Alienware m15 R6", "m15 R6", "Alienware m15R6 4-zone"], "6.x 整机码 0x0F01；社区表另有 4 区条目"),
    ("M15R7", "Alienware m15 R7", "笔记本", "m15", "m 系列", 2022, L56, KEYBOARD_ONLY, ["Alienware m15 R7", "m15 R7"], "6.x 整机码 0x0F05"),
    ("M17R1", "Alienware m17 R1", "笔记本", "m17", "m 系列", 2018, L5, KEYBOARD_ONLY, ["Alienware M17", "M17", "m17 R1"], "AWCC 5.x 支持；灯表待补"),
    ("M17R2", "Alienware m17 R2", "笔记本", "m17", "m 系列", 2019, L5, KEYBOARD_ONLY, ["Alienware M17 R2", "m17 R2"], "AWCC 5.x 支持；灯表待补"),
    ("M17R3", "Alienware m17 R3", "笔记本", "m17", "m 系列", 2020, L5, KEYBOARD_ONLY, ["Alienware m17 R3", "m17 R3", "Alienware Area-51m R2/m17R3/R4"], "社区表与 Area-51m R2 合并为一条 110 灯区"),
    ("M17R4", "Alienware m17 R4", "笔记本", "m17", "m 系列", 2020, L56, KEYBOARD_ONLY, ["Alienware m17 R4", "m17 R4", "Alienware Area-51m R2/m17R3/R4"], "6.x 整机码 0x0404；灯表与 m17R3 合并"),
    ("M17R5", "Alienware m17 R5", "笔记本", "m17", "m 系列", 2021, L56, KEYBOARD_ONLY, ["Alienware m17R5", "m17 R5"], "6.x 整机码 0x0F04"),
    ("M17R5AMD", "Alienware m17 R5 AMD", "笔记本", "m17", "m 系列", 2022, L56, KEYBOARD_ONLY, ["Alienware m17 R5 AMD", "m17 R5 AMD", "Alienware m17 Ryzen Edition R5"], "AMD 版，官方支持矩阵单列"),
    ("A51MR1", "Alienware Area-51m R1", "笔记本", "Area-51m", "m 系列", 2019, L5, KEYBOARD_ONLY, ["Area 51m R1", "Alienware Area-51m"], "桌面替代本；社区表 114 灯区 / 107 逐键"),
    ("A51MR2", "Alienware Area-51m R2", "笔记本", "Area-51m", "m 系列", 2020, L5, KEYBOARD_ONLY, ["Area-51m R2", "Alienware Area-51m R2", "Alienware Area-51m R2/m17R3/R4"], "与 m17R3/R4 合并一条 110 灯区"),

    # ===== x 系列（2021–2024）=====
    ("X14R1", "Alienware x14", "笔记本", "x14", "x 系列", 2022, L56, KEYBOARD_ONLY, ["Alienware x14"], "6.x 整机码 0x1001"),
    ("X14R2", "Alienware x14 R2", "笔记本", "x14", "x 系列", 2023, L6, KEYBOARD_ONLY, ["Alienware x14 R2"], "6.x 整机码 0x1002"),
    ("X15R1", "Alienware x15 R1", "笔记本", "x15", "x 系列", 2021, L56, KEYBOARD_ONLY, ["Alienware x15 R1"], "6.x 整机码 0x0305"),
    ("X15R2", "Alienware x15 R2", "笔记本", "x15", "x 系列", 2022, L56, KEYBOARD_ONLY, ["Alienware x15 R2", "Alienware x15/17R2"], "6.x 整机码 0x0306"),
    ("X16R1", "Alienware x16", "笔记本", "x16", "x 系列", 2023, L6, KEYBOARD_ONLY, ["Alienware x16 R1", "Alienware x16"], "6.x 整机码 0x1301"),
    ("X16R2", "Alienware x16 R2", "笔记本", "x16", "x 系列", 2024, L6, KEYBOARD_ONLY, ["Alienware x16 R2"], "6.x 整机码 0x1302"),
    ("X17R1", "Alienware x17 R1", "笔记本", "x17", "x 系列", 2021, L56, KEYBOARD_ONLY, ["Alienware x17 R1", "Alienware x17 R1 · 0550"], "6.x 整机码 0x0405"),
    ("X17R2", "Alienware x17 R2", "笔记本", "x17", "x 系列", 2022, L56, KEYBOARD_ONLY, ["Alienware x17 R2", "Alienware x15/17R2"], "6.x 整机码 0x0406"),

    # ===== m16 / m18（2023–2024）=====
    ("M16R1", "Alienware m16 R1", "笔记本", "m16", "m16 / m18", 2023, L6, KEYBOARD_ONLY, ["Alienware m16R1", "Alienware M16 R1"], "6.x 整机码 0x1101；Advanced / Cherry / Standard 三种键盘"),
    ("M16R2", "Alienware m16 R2", "笔记本", "m16", "m16 / m18", 2024, L6, KEYBOARD_ONLY, ["Alienware m16R2 (US)", "Alienware M16 R2"], "6.x 整机码 0x1102"),
    ("M18R1", "Alienware m18 R1", "笔记本", "m18", "m16 / m18", 2023, L6, KEYBOARD_ONLY, ["Alienware m18R1", "Alienware M18 R1", "Alienware m18"], "6.x 整机码 0x1201"),
    ("M18R2", "Alienware m18 R2", "笔记本", "m18", "m16 / m18", 2024, L6, KEYBOARD_ONLY, ["Alienware m18R2", "Alienware M18 R2"], "6.x 整机码 0x1202"),

    # ===== 2025 新命名 =====
    ("AA16250", "Alienware 16 Area-51 AA16250", "笔记本", "16 Area-51", "2025 新命名", 2025, L612, KEYBOARD_ONLY, ["Alienware 16 Area-51 AA16250"], "6.x 整机码 0x1303；Advanced / Cherry 两种键盘"),
    ("AA18250", "Alienware 18 Area-51 AA18250", "笔记本", "18 Area-51", "2025 新命名", 2025, L612, KEYBOARD_ONLY, ["Alienware 18 Area-51 AA18250"], "6.x 整机码 0x1304"),
    ("AC16250", "Alienware 16 Aurora AC16250", "笔记本", "16 Aurora", "2025 新命名", 2025, L612, KEYBOARD_ONLY, ["Alienware 16 Aurora AC16250"], "6.x 列表在册；社区表只有键盘条目"),
    ("AC16251", "Alienware 16X Aurora AC16251", "笔记本", "16X Aurora", "2025 新命名", 2025, L612, KEYBOARD_ONLY, ["Alienware 16X Aurora AC16251"], "6.x 列表在册；社区表只有键盘条目"),
    ("DAS14260", "Alienware 14S DAS14260", "笔记本", "14S", "2025 新命名", 2025, L612, KEYBOARD_ONLY, ["Alienware 14S DAS14260"], "6.x 整机码 0x1403"),
    ("DA15260", "Alienware 15 DA15260", "笔记本", "15", "2025 新命名", 2025, L612, KEYBOARD_ONLY, ["Alienware 15 DA15265"], "6.x 支持的 15 寸新机；灯表待补"),
    ("DAS16260", "Alienware 16S Aurora DAS16260", "笔记本", "16S Aurora", "2025 新命名", 2025, L612, KEYBOARD_ONLY, ["Alienware 16S DAS16260"], "6.x 整机码 0x1402"),
    ("DAS16263", "Alienware 16S Aurora DAS16263", "笔记本", "16S Aurora", "2025 新命名", 2025, L612, KEYBOARD_ONLY, ["Alienware 16S Aurora DAS16263"], "6.x 整机码 0x1401"),

    # ===== 台式：Area-51 =====
    ("A51", "Alienware Area-51", "台式机", "Area-51", "Area-51", 2009, L45, "Area51", ["Area-51"], "第一代 Area-51 塔式，独立 Area51 资源"),
    ("A51ALX", "Alienware Area-51 ALX", "台式机", "Area-51", "Area-51", 2009, L45, "Area51ALX", ["Area-51 ALX"], "ALX 高配版，独立资源"),
    ("A51R2", "Alienware Area-51 R2", "台式机", "Area-51", "Area-51", 2014, L45, "Area51R2", ["Area-51 R2"], "三角形塔式；AWCC 4.8 支持"),
    ("A51R3", "Alienware Area-51 R3", "台式机", "Area-51", "Area-51", 2017, L5, "Area51R3", ["Area-51 R3"], "独立 Area51R3 资源"),
    ("A51R4", "Alienware Area-51 R4", "台式机", "Area-51", "Area-51", 2018, L5, "Area51R4", ["Area 51 R4", "Area-51 R4"], "独立 Area51R4 资源；社区表 10 灯区"),
    ("A51R5", "Alienware Area-51 R5", "台式机", "Area-51", "Area-51", 2019, L5, KEYBOARD_ONLY, ["Area-51 R5"], "AWCC 5.x 支持矩阵在册；独立资源未见，灯表待补"),
    ("A51TR3", "Alienware Area-51 Threadripper Edition R3", "台式机", "Area-51", "Area-51", 2017, L5, KEYBOARD_ONLY, ["Area-51 Threadripper Edition R3"], "线程撕裂者版；AWCC 5.x 支持"),
    ("A51TR6", "Alienware Area-51 Threadripper Edition R6", "台式机", "Area-51", "Area-51", 2019, L5, KEYBOARD_ONLY, ["Area-51 Threadripper Edition R6"], "线程撕裂者版；AWCC 5.x 支持"),
    ("A51TR7", "Alienware Area-51 Threadripper Edition R7", "台式机", "Area-51", "Area-51", 2020, L5, KEYBOARD_ONLY, ["Area-51 Threadripper Edition R7"], "线程撕裂者版；AWCC 5.x 支持"),
    ("AAT2250", "Alienware Area-51 AAT2250", "台式机", "Area-51", "Area-51", 2024, L6, KEYBOARD_ONLY, ["Alienware Area-51 AAT2250", "Alienware Area-51 AAT2250 · Area51Chassis Area-51 Chassis"], "6.x 整机码 0x0812；社区表 99 灯区"),
    ("AAT2265", "Alienware Area-51 AAT2265", "台式机", "Area-51", "Area-51", 2024, L6, KEYBOARD_ONLY, ["Alienware Area-51 AAT2265", "Alienware Area-51 AAT2265 · Area51Chassis Area-51 Chassis"], "AMD 版，6.x 整机码 0x0812AMD"),
    ("DAAT6270", "Alienware Area-51 DAAT6270", "台式机", "Area-51", "Area-51", 2025, L612, KEYBOARD_ONLY, ["Alienware Area-51 DAAT6270"], "6.x 整机码 0x0813；社区表 154 灯区"),

    # ===== 台式：Aurora =====
    ("AUR", "Alienware Aurora", "台式机", "Aurora", "Aurora", 2009, L45, "Aurora", ["Aurora"], "第一代 Aurora，独立 Aurora 资源"),
    ("AURALX", "Alienware Aurora ALX", "台式机", "Aurora", "Aurora", 2009, L45, "AuroraALX", ["Aurora ALX"], "ALX 高配版；AWCC 5.x 矩阵仍列"),
    ("AURR4", "Alienware Aurora R4", "台式机", "Aurora", "Aurora", 2013, L45, "Aurora", ["Aurora R4"], "资源表无 R4 独立条目，按 Aurora 同族映射"),
    ("AURR5", "Alienware Aurora R5", "台式机", "Aurora", "Aurora", 2016, L5, "AuroraR5", ["Aurora R5"], "独立 AuroraR5 资源"),
    ("AURR6", "Alienware Aurora R6", "台式机", "Aurora", "Aurora", 2017, L5, "AuroraR6", ["Aurora R6"], "独立 AuroraR6 资源"),
    ("AURR7", "Alienware Aurora R7", "台式机", "Aurora", "Aurora", 2018, L5, "AuroraR7", ["Aurora R7"], "独立 AuroraR7 资源"),
    ("AURR8", "Alienware Aurora R8", "台式机", "Aurora", "Aurora", 2019, L5, KEYBOARD_ONLY, ["Aurora R8"], "AWCC 5.x 支持；独立资源未见，灯表待补"),
    ("AURR9", "Alienware Aurora R9", "台式机", "Aurora", "Aurora", 2019, L5, KEYBOARD_ONLY, ["Aurora R9"], "AWCC 5.x 支持；灯表待补"),
    ("AURR10", "Alienware Aurora Ryzen Edition R10", "台式机", "Aurora", "Aurora", 2019, L5, KEYBOARD_ONLY, ["Aurora Ryzen Edition R10", "Alienware Aurora Ryzen Edition"], "AMD 版；AWCC 5.x 支持"),
    ("AURR11", "Alienware Aurora R11", "台式机", "Aurora", "Aurora", 2020, L5, KEYBOARD_ONLY, ["Aurora R11"], "AWCC 5.x 支持；灯表待补"),
    ("AURR12", "Alienware Aurora R12", "台式机", "Aurora", "Aurora", 2021, L56, KEYBOARD_ONLY, ["Alienware Aurora R12"], "6.x 整机码 0x080C；社区表仅 2 灯区"),
    ("AURR13", "Alienware Aurora R13", "台式机", "Aurora", "Aurora", 2022, L56, KEYBOARD_ONLY, ["Alienware Aurora R13 · 550", "Alienware Aurora R13 · 551", "Alienware Aurora R13"], "6.x 整机码 0x080E；550/551 两个 PID 变体"),
    ("AURR14", "Alienware Aurora Ryzen Edition R14", "台式机", "Aurora", "Aurora", 2023, L56, KEYBOARD_ONLY, ["Alienware Aurora Ryzen Edition R14"], "6.x 整机码 0x080F"),
    ("AURR15", "Alienware Aurora R15", "台式机", "Aurora", "Aurora", 2023, L56, KEYBOARD_ONLY, ["Alienware Aurora R15"], "6.x 整机码 0x0BBF"),
    ("AURR15A", "Alienware Aurora R15 AMD", "台式机", "Aurora", "Aurora", 2023, L6, KEYBOARD_ONLY, ["Alienware Aurora R15 AMD"], "6.x 整机码 0x0BD9"),
    ("AURR16", "Alienware Aurora R16", "台式机", "Aurora", "Aurora", 2024, L6, KEYBOARD_ONLY, ["Aurora R16", "Alienware Aurora R16"], "6.x 整机码 0x0810；社区表 83 / 63 灯区两条"),
    ("ACT1250", "Alienware Aurora ACT1250", "台式机", "Aurora", "Aurora", 2025, L612, KEYBOARD_ONLY, ["Alienware Aurora ACT1250"], "6.x 整机码 0x0811；可选 240 冷排"),
    ("DAT4275", "Alienware Aurora DAT4275", "台式机", "Aurora", "Aurora", 2025, L612, KEYBOARD_ONLY, ["Alienware Aurora DAT4275"], "6.x 整机码 0x0814AMD"),

    # ===== 台式：X51 / Alpha / 配件 =====
    ("X51", "Alienware X51", "台式机", "X51", "X51", 2012, L45, "X51R3", ["Alienware X51", "X51 R1"], "小体积塔式；R1/R2 无独立资源，按 X51R3 同族映射"),
    ("X51R2", "Alienware X51 R2", "台式机", "X51", "X51", 2014, L45, "X51R3", ["X51 R2"], "按 X51R3 同族映射"),
    ("X51R3", "Alienware X51 R3", "台式机", "X51", "X51", 2015, L45, "X51R3", ["X51 R3"], "独立 X51R3 资源"),
    ("ALPHA", "Alienware Alpha R1", "台式机", "Alpha", "Alpha", 2014, L45, "ASM100", ["Alienware Alpha", "Alpha R1"], "主机代号疑为 ASM100，待实物核对"),
    ("ALPHA2", "Alienware Alpha R2", "台式机", "Alpha", "Alpha", 2016, L45, "ASM200", ["Alienware Alpha R2", "Alpha R2"], "主机代号疑为 ASM200/ASM201，待实物核对"),
    ("AMP", "Alienware Graphics Amplifier", "配件", "Graphics Amplifier", "配件", 2014, L45, "GraphicsAmplifier", ["Graphics Amplifier"], "外置显卡坞，独立资源"),

    # ===== 代号资源（官方有资源、归属未证实）=====
    ("ANDROMEDA", "Andromeda（资源代号）", "台式机", "未归类代号", "资源代号", 0, L45, "Andromeda", ["Andromeda"], "官方资源代号，未证实对应哪款整机"),
    ("MERCILESS", "Merciless（资源代号）", "台式机", "未归类代号", "资源代号", 0, L45, "Merciless", ["Merciless"], "官方资源代号，未证实对应哪款整机"),
    ("TANARIS", "Tanaris（资源代号）", "台式机", "未归类代号", "资源代号", 0, L45, "Tanaris", ["Tanaris"], "官方资源代号，未证实对应哪款整机"),
    ("ASM201", "ASM201（资源代号）", "台式机", "未归类代号", "资源代号", 0, L45, "ASM201", ["ASM201"], "官方资源代号，疑似 Alpha 衍生配置"),

    # ===== Dell G 系列（AWCC 同样支持）=====
    ("G3-3500", "Dell G3 15 3500", "笔记本", "Dell G3", "Dell G 系列", 2019, L5, KEYBOARD_ONLY, ["Dell G3 15 3500"], "AWCC 5.x 支持；灯表待补"),
    ("G3-3590", "Dell G3 15 3590", "笔记本", "Dell G3", "Dell G 系列", 2019, L5, KEYBOARD_ONLY, ["Dell G3 15 3590"], "AWCC 5.x 支持；灯表待补"),
    ("G5-5500", "Dell G5 15 5500", "笔记本", "Dell G5", "Dell G 系列", 2019, L5, KEYBOARD_ONLY, ["Dell G5 5500"], "社区表 17 灯区 / 16 逐键"),
    ("G5-5505", "Dell G5 SE 5505", "笔记本", "Dell G5", "Dell G 系列", 2019, L5, KEYBOARD_ONLY, ["Dell G5 SE 5505"], "AMD 特别版；灯表待补"),
    ("G5-5590", "Dell G5 15 5590", "笔记本", "Dell G5", "Dell G 系列", 2018, L5, KEYBOARD_ONLY, ["Dell G5 15 5590"], "AWCC 5.x 支持；灯表待补"),
    ("G5-5510", "Dell G5 15 5510", "笔记本", "Dell G5", "Dell G 系列", 2021, L56, KEYBOARD_ONLY, ["Dell G15 5510 Standard KB"], "6.x 支持；社区表有键盘条目"),
    ("G5-5511", "Dell G5 15 5511", "笔记本", "Dell G5", "Dell G 系列", 2021, L56, KEYBOARD_ONLY, ["Dell G15 5511"], "6.x 整机码 0x0E03"),
    ("G5-5515", "Dell G5 15 5515 Ryzen Edition", "笔记本", "Dell G5", "Dell G 系列", 2021, L56, KEYBOARD_ONLY, ["Dell G5 5515", "Dell G15 AMD Edition 5515 Standard KB"], "6.x 支持；社区表 4 灯区"),
    ("G5-5520", "Dell G15 5520", "笔记本", "Dell G5", "Dell G 系列", 2022, L56, KEYBOARD_ONLY, ["Dell G15 5520"], "6.x 支持；社区表有键盘条目"),
    ("G5-5521", "Dell G15 Special Edition 5521", "笔记本", "Dell G5", "Dell G 系列", 2022, L56, KEYBOARD_ONLY, ["Dell G15 Special Edition 5521"], "6.x 整机码 0x0E08"),
    ("G5-5525", "Dell G15 5525", "笔记本", "Dell G5", "Dell G 系列", 2023, L6, KEYBOARD_ONLY, ["Dell G15 5525"], "6.x 支持；社区表有键盘条目"),
    ("G5-5530", "Dell G15 5530", "笔记本", "Dell G5", "Dell G 系列", 2023, L6, KEYBOARD_ONLY, ["Dell G15 5530"], "6.x 支持；灯表待补"),
    ("G7-7500", "Dell G7 15 7500", "笔记本", "Dell G7", "Dell G 系列", 2020, L5, KEYBOARD_ONLY, ["Dell G7 15 7500"], "AWCC 5.x 支持；灯表待补"),
    ("G7-7590", "Dell G7 15 7590", "笔记本", "Dell G7", "Dell G 系列", 2019, L5, KEYBOARD_ONLY, ["Dell G7 7590"], "社区表 5 灯区 / 160 逐键"),
    ("G7-7700", "Dell G7 17 7700", "笔记本", "Dell G7", "Dell G 系列", 2020, L5, KEYBOARD_ONLY, ["Dell G7 17 7700"], "AWCC 5.x 支持；灯表待补"),
    ("G7-7790", "Dell G7 17 7790", "笔记本", "Dell G7", "Dell G 系列", 2019, L5, KEYBOARD_ONLY, ["Dell G7 17 7790"], "AWCC 5.x 支持；灯表待补"),
    ("G16-7620", "Dell G16 7620", "笔记本", "Dell G16", "Dell G 系列", 2022, L56, KEYBOARD_ONLY, ["Dell G16 7620 Advanced KB", "Dell G16 Standard KB"], "6.x 支持；社区表有键盘条目"),
    ("G16-7630", "Dell G16 7630", "笔记本", "Dell G16", "Dell G 系列", 2023, L6, KEYBOARD_ONLY, ["DELL-G16 7630"], "6.x 支持；社区表 89 灯区"),
    ("G5D-5000", "Dell G5 Desktop 5000", "台式机", "Dell G5 台机", "Dell G 系列", 2020, L5, KEYBOARD_ONLY, ["Dell G5 5000"], "G5 台式；AWCC 5.x 支持，灯表待补"),
    ("G5D-5090", "Dell G5 Desktop 5090", "台式机", "Dell G5 台机", "Dell G 系列", 2019, L5, KEYBOARD_ONLY, ["Dell G5 5090"], "G5 台式；AWCC 5.x 支持，灯表待补"),
]


def main():
    models = []
    for (mid, name, kind, family, line, year, gens, resource, aliases, note) in RAW:
        models.append({
            "id": mid,
            "name": name,
            "kind": kind,
            "family": family,
            "line": line,
            "year": year,
            "generations": gens,
            "resource": resource,
            "aliases": aliases,
            "note": note,
        })
    doc = {
        "schema": 1,
        "source": "AWCC 4.8.23 AlienFX.ModelResources + Dell AWCC 5.x 支持矩阵 + Dell AWCC 6.x 支持机型列表 + 社区实测整机码表",
        "note": "只录官方列表或官方资源表出现过的机型；归属未证实的代号单列，不硬归类。",
        "models": models,
    }
    out = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                       "Resources", "awcc-generation-models.json")
    with open(out, "w", encoding="utf-8") as fh:
        json.dump(doc, fh, ensure_ascii=False, indent=1)
    kinds = {}
    for m in models:
        kinds[m["kind"]] = kinds.get(m["kind"], 0) + 1
    print("written", out, len(models), kinds)


if __name__ == "__main__":
    main()
