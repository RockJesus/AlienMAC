#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
reclass-models.py — v2.10.2 语义分层修正

1) 机型域（ModelCatalog）只留整机：笔记本 / 台式机 / 内置键盘 / 组件。
   凡 protocol.category 属于 Mouse / Keyboard / Monitor / Headset 的条目
   （AW610M 鼠标、AW410K/AW510K 键盘、AW3420/23DW 显示器）从机型库迁出，
   其灯区/逐键表按 (vid,pid) 挂到外设库对应设备上，数据不丢。
2) 按 protocol.category 校正 kind：Desktop→台式机、Notebook/Laptop→笔记本、
   Component→组件；名字里带 Area-51m 的归笔记本。
3) 同名条目：PID 不同则给名字加 " · PID" 后缀；内容完全相同的重复项去重。
"""
import json, os, hashlib, datetime

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MODEL = os.path.join(ROOT, "Resources/ModelCatalog.json")
PERI = os.path.join(ROOT, "Resources/PeripheralCatalog.json")

KIND_BY_CATEGORY = {
    "Desktop": "台式机",
    "Notebook": "笔记本",
    "Laptop": "笔记本",
    "Component": "组件",
}
PERIPHERAL_CATEGORIES = {"Mouse", "Keyboard", "Monitor", "Headset"}
KEEP_ENTITY = {"Laptop", "Notebook", "Desktop", "Component"}

def hexint(v):
    if isinstance(v, int):
        return v
    s = str(v).strip()
    return int(s, 0) if s.lower().startswith("0x") else int(s, 16)

def main():
    models_doc = json.load(open(MODEL, encoding="utf-8"))
    peri_doc = json.load(open(PERI, encoding="utf-8"))
    models = models_doc["models"]

    peri_keys = set()
    for d in peri_doc.get("devices") or []:
        if isinstance(d, dict):
            peri_keys.add((hexint(d.get("vid", 0)), hexint(d.get("pid", 0))))

    # ---------- 1. 迁出外设 ----------
    moved, kept = [], []
    for m in models:
        cat = (m.get("protocol") or {}).get("category")
        pids = [hexint(c["pid"]) for c in m.get("controllers", [])]
        vids = [hexint(c["vid"]) for c in m.get("controllers", [])]
        is_peri = cat in PERIPHERAL_CATEGORIES
        # 没有 category 的旧条目：控制器命中外设库已知 (vid,pid) 且不是内置键盘，也算外设
        if not is_peri and cat not in KEEP_ENTITY and len(m.get("controllers", [])) == 1:
            ctrl = m["controllers"][0]
            if (hexint(ctrl.get("vid", 0)), hexint(ctrl.get("pid", 0))) in peri_keys and not m["name"].upper().endswith(" KB"):
                is_peri = True
        if is_peri:
            moved.append(m)
        else:
            kept.append(m)

    # ---------- 2. 把灯区表挂回外设 ----------
    by_key = {}
    for d in peri_doc.get("devices") or []:
        if isinstance(d, dict):
            by_key[(hexint(d.get("vid", 0)), hexint(d.get("pid", 0)))] = d
    extra_models = peri_doc.get("models") or {}
    if not isinstance(extra_models, dict):
        extra_models = {}
    migrated = []
    for m in moved:
        ctrl = (m.get("controllers") or [{}])[0]
        key = (hexint(ctrl.get("vid", 0)), hexint(ctrl.get("pid", 0)))
        detail = {
            "zoneCount": m.get("summaryZones") or len(m.get("zones") or []),
            "ledTotal": m.get("summaryLedTotal") or 0,
            "zones": m.get("zones") or [],
            "keys": m.get("keys") or [],
            "fromModelCatalog": m["name"],
            "protocol": m.get("protocol") or {},
        }
        d = by_key.get(key)
        if d is not None:
            d["zoneDetail"] = detail
        else:
            # 外设库没有登记到设备行：单独留档，不动 models（models 是 名字→profile 的字典）
            migrated.append({
                "model": m["name"], "vid": ctrl.get("vid"), "pid": ctrl.get("pid"),
                "category": (m.get("protocol") or {}).get("category") or "外设",
                "zoneDetail": detail,
            })
    peri_doc["models"] = extra_models
    if migrated:
        peri_doc["migratedModels"] = migrated

    # ---------- 3. 校正 kind ----------
    for m in kept:
        cat = (m.get("protocol") or {}).get("category")
        if "Area-51m" in m["name"] or "m17R3" in m["name"]:
            m["kind"] = "笔记本"
        elif cat in KIND_BY_CATEGORY:
            m["kind"] = KIND_BY_CATEGORY[cat]

    # ---------- 4. 去重与同名消歧 ----------
    seen_hash, uniq = set(), []
    for m in kept:
        sig = hashlib.sha1(json.dumps([m["name"], m.get("controllers"), m.get("zones")], sort_keys=True, ensure_ascii=False).encode()).hexdigest()
        if sig in seen_hash:
            continue
        seen_hash.add(sig)
        uniq.append(m)

    # 名字里的 %FX%xxx%yyy 变体后缀改成可读形式
    import re as _re
    for m in uniq:
        if "%FX%" in m["name"]:
            segs = m["name"].split("%FX%")
            m["name"] = segs[0] + " · " + segs[-1].replace("%", " ")

    from collections import Counter
    counts = Counter(m["name"] for m in uniq)
    for m in uniq:
        if counts[m["name"]] > 1:
            pid = (m.get("controllers") or [{}])[0].get("pid", "")
            m["name"] = f"{m['name']} · {str(pid).upper()}"
        m.setdefault("kind", "未分类")

    models_doc["models"] = uniq
    models_doc["generatedAt"] = datetime.date.today().isoformat()
    models_doc["provenance"] = (models_doc.get("provenance") or "") + " | v2.10.2 机型域只留整机，外设迁回外设库"

    json.dump(models_doc, open(MODEL, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
    json.dump(peri_doc, open(PERI, "w", encoding="utf-8"), ensure_ascii=False, indent=2)

    print(f"机型 {len(uniq)}（迁出 {len(moved)} 条外设；外设 models {len(peri_doc['models'])}）")
    for m in moved:
        print("  迁出:", m["name"], (m.get("protocol") or {}).get("category"))
    for m in uniq:
        if "·" in m["name"]:
            print("  同名消歧:", m["name"])
    print("kind:", Counter(m["kind"] for m in uniq))

if __name__ == "__main__":
    main()
