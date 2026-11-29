#!/usr/bin/env python3
"""把 AWCC 5 世代机型补上「官方归属」信息。

AWCC 6.14 元数据里只有 112 款机型的官方整机码（DeviceInfo.Model，如 0x0304）。
剩下的 14 款是 AWCC 5 世代机型，6.x 已不再提供整机码。本脚本：

1. 给这 14 款打上 chassisGeneration = "AWCC 5"（保证 126/126 每款都有官方归属字段）；
2. 若能在 Resources/awcc-catalog.json（AWCC 5 元数据）里按机型名匹配到条目，
   写入 chassisLegacyID（官方 AWCC 5 模型 id，如 Area51R4）与 chassisLegacyLEDCount；
3. 匹配不到的保持 chassisLegacyID 为空，界面显示「AWCC 5 旧表无此机型」。

可重复执行：已带 chassisCode 的条目不动。
"""
import json
import os
import re

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CATALOG = os.path.join(ROOT, "Resources", "ModelCatalog.json")
AWCC5 = os.path.join(ROOT, "Resources", "awcc-catalog.json")

STOP = ("alienware", "dell", "gaming", "笔记本", "台式机")


def norm(s: str) -> str:
    s = s.lower()
    s = s.replace("area-51", "area51").replace("area 51", "area51")
    for w in STOP:
        s = s.replace(w, "")
    return re.sub(r"[^a-z0-9]", "", s)


def main() -> None:
    catalog = json.load(open(CATALOG, encoding="utf-8"))
    awcc5 = json.load(open(AWCC5, encoding="utf-8"))
    legacy = {norm(m["name"]): m for m in awcc5.get("models", [])}

    touched = 0
    matched = 0
    for m in catalog["models"]:
        if m.get("chassisCode"):
            continue
        m["chassisGeneration"] = "AWCC 5"
        entry = legacy.get(norm(m["name"]))
        if entry:
            m["chassisLegacyID"] = entry["id"]
            m["chassisLegacyLEDCount"] = len(entry.get("leds", []))
            matched += 1
        else:
            m.pop("chassisLegacyID", None)
            m.pop("chassisLegacyLEDCount", None)
        touched += 1

    json.dump(catalog, open(CATALOG, "w", encoding="utf-8"), ensure_ascii=False, indent=1)

    total = len(catalog["models"])
    coded = sum(1 for m in catalog["models"] if m.get("chassisCode"))
    gen = sum(1 for m in catalog["models"] if m.get("chassisGeneration"))
    print(f"AWCC 5 世代条目 {touched} 条，其中命中 AWCC 5 旧表 {matched} 条")
    print(f"归属覆盖 {coded + gen}/{total}（6.x 整机码 {coded} · AWCC 5 世代 {gen}）")


if __name__ == "__main__":
    main()
