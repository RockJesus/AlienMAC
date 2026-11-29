#!/usr/bin/env python3
"""v2.10.5：把 AWCC 6.14 FXMetadata 的官方整机码回挂到机型库。

输入：
  /tmp/aw558pk/models/models-decoded/*.json  —— 149 份官方元数据（DeviceInfo.Model 即整机码）
  Resources/ModelCatalog.json               —— 126 款机型
输出：
  每款机型补 chassisCode（基础码，去掉 _Upsell 变体）、chassisVariants（含变体）、
  chassisLEDCount（官方灯珠数）、chassisDeviceType（Laptop/Desktop/Keyboard/Component）
"""
import json, glob, re, os, collections

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CAT = os.path.join(ROOT, "Resources/ModelCatalog.json")
DEC = "/tmp/aw558pk/models/models-decoded"
TYPE = {1: "Laptop", 6: "Keyboard", 8: "Desktop", 9: "Component"}


def norm(s):
    s = s.lower().split(" · ")[0]
    s = re.sub(r"\(.*?\)", "", s)
    s = re.sub(r"[^a-z0-9]", "", s)
    return s.replace("alienware", "").replace("dell", "")


def base_code(code):
    return re.sub(r"_Upsell\d*$", "", code)


def main():
    models = json.load(open(CAT, encoding="utf-8"))
    rows = []
    for f in sorted(glob.glob(os.path.join(DEC, "*.json"))):
        d = json.load(open(f, encoding="utf-8"))
        di = d.get("DeviceInfo", {})
        rows.append({
            "type": TYPE.get(di.get("DeviceType"), str(di.get("DeviceType"))),
            "code": di.get("Model", ""),
            "name": di.get("Name", ""),
            "vid": di.get("VID"),
            "pid": di.get("PID"),
            "leds": len(d.get("LigthingInfo", {}).get("Leds", [])),
        })

    hit, miss = 0, []
    for m in models["models"]:
        cand = [r for r in rows if norm(r["name"]) == norm(m["name"])]
        if not cand:
            m.pop("chassisCode", None)
            m.pop("chassisVariants", None)
            m.pop("chassisLEDCount", None)
            m.pop("chassisDeviceType", None)
            miss.append(m["name"])
            continue
        # 基础码优先（无 _Upsell），其次按码字典序
        base = sorted(cand, key=lambda r: ("_Upsell" in r["code"], r["code"]))[0]
        variants = sorted({r["code"] for r in cand})
        m["chassisCode"] = base_code(base["code"])
        m["chassisVariants"] = variants
        m["chassisLEDCount"] = base["leds"]
        m["chassisDeviceType"] = base["type"]
        hit += 1

    json.dump(models, open(CAT, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
    kinds = collections.Counter(m.get("kind") for m in models["models"] if m.get("chassisCode"))
    types = collections.Counter(m.get("chassisDeviceType") for m in models["models"] if m.get("chassisCode"))
    print(f"机型 {len(models['models'])} · 命中官方整机码 {hit} · 未命中 {len(miss)}")
    print("按 kind:", dict(kinds))
    print("按 DeviceType:", dict(types))
    if miss:
        print("未命中:", ", ".join(miss))


if __name__ == "__main__":
    main()
