#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把外设库拆成「外设」与「整机」两个域。

外设域（devices / models）：鼠标、键盘、显示器、耳机、接收器 —— 外设页只列这些。
整机域（chassisDevices / chassisModels）：笔记本/台式整机、内置键盘、组件 —— 只供协议查找和机型页统计。

输入：当前 Resources/PeripheralCatalog.json（AWCC5 + AWCC6 合并态）
输出：同名文件重写；可重跑（按条目自身字段分类，不依赖外部备份）。
"""
import json, os, re, collections

SRC = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PATH = os.path.join(SRC, 'Resources', 'PeripheralCatalog.json')

INTERNAL_KB = re.compile(r'(AdvKB|StdKB|AdvCherryMechanicalKB|CherryMechanicalKB|G7StdKB|G5StdKB)$', re.I)
MONITOR_NAME = re.compile(r'^AW\d{4}[A-Z]{2,5}$')
HEADSET_KEYS = ('Headset', '_AW920H', '_AW720H', '_AW520H', 'AW988', 'AW725H', 'AWProHeadset')
MOUSE_KEYS = ('Mouse', '_AW720M', '_AW620M', '_AW320M', 'ProMouseDongle', 'Guldan', 'Blackhand', 'Gregor', 'Snow', 'Tyrion')
KB_KEYS = ('Keyboard', '_AW420K', '_AW510K', '_AW310K', 'KBDongle', 'KDongle', 'Martell', 'Tully', 'AW568', 'AW76')


def classify(vid, pid, model, code, category, family):
    nm, cn = model or '', code or ''
    hay = nm + ' ' + cn
    if vid == 0x187C and 0x1000 <= pid <= 0x10FF:
        return 'peripheral', '显示器'
    if category in ('Desktop', 'Laptop', 'Component'):
        return 'chassis', {'Desktop': '台式机', 'Laptop': '笔记本', 'Component': '组件'}[category]
    if category == 'Keyboard' or INTERNAL_KB.search(nm) or family == 'keyboardV5':
        return 'chassis', '内置键盘'
    if vid == 0x187C and re.match(r'0x[0-9A-Fa-f]{3,4}', cn):
        return 'chassis', '笔记本整机'
    if family == 'displayV6' or category in ('显示器', '显示器灯控', '显示器/USB 桥') or MONITOR_NAME.match(nm):
        return 'peripheral', '显示器'
    if any(k in hay for k in HEADSET_KEYS):
        return 'peripheral', '耳机'
    if any(k in hay for k in MOUSE_KEYS) or family == 'mouse5A':
        return 'peripheral', '鼠标'
    if any(k in hay for k in KB_KEYS) or family == 'keyboardV8':
        return 'peripheral', '键盘'
    if category == '整机 FX 控制器':
        return 'chassis', '笔记本整机'
    return 'chassis', '其他整机'


def score(d):
    """同 VID:PID 多行时挑了信息更全的一行"""
    m = d['model'] or ''
    named = 0 if re.match(r'^0x[0-9A-Fa-f]+', m) else 1
    not_awcc6 = 0 if (d.get('codeName') or '').startswith('AWCC6') else 1
    has_store = 1 if (d.get('opStore') or '') else 0
    return (not_awcc6, named, has_store, len(m))


def main():
    data = json.load(open(PATH))
    raw = data['devices']

    keep = {}
    dup = 0
    for d in raw:
        key = (d['vid'], d['pid'], d['model'])
        if key in keep:
            dup += 1
            if score(d) > score(keep[key]):
                keep[key] = d
        else:
            keep[key] = d
    print(f'去重：{len(raw)} 条 → {len(keep)} 条（合并 {dup} 条同 VID/PID/型号 重复登记）')

    per, chassis = [], []
    for d in keep.values():
        bucket, cat = classify(d['vid'], d['pid'], d['model'], d.get('codeName', ''),
                               d.get('category', ''), d.get('family', 'none'))
        row = dict(d)
        row['category'] = cat
        (per if bucket == 'peripheral' else chassis).append(row)

    def srt(rows):
        return sorted(rows, key=lambda r: (r['category'], r['model']))

    per, chassis = srt(per), srt(chassis)
    print('外设', len(per), collections.Counter(x['category'] for x in per))
    print('整机', len(chassis), collections.Counter(x['category'] for x in chassis))

    per_models, chassis_models = {}, {}
    for name, prof in data['models'].items():
        cat = prof.get('category', '')
        if cat in ('鼠标', '键盘', '显示器', '耳机') and len(prof.get('leds', [])) <= 12:
            per_models[name] = prof
        else:
            chassis_models[name] = prof
    print('外设元数据', len(per_models), '整机元数据', len(chassis_models))

    data['schema'] = 'alienmac.peripherals/2'
    data['devices'] = per
    data['models'] = per_models
    data['chassisDevices'] = chassis
    data['chassisModels'] = chassis_models
    data['note'] = ('devices/models 只含外设（鼠标、键盘、显示器、耳机、接收器）；'
                    'chassisDevices/chassisModels 是整机与内置键盘，仅供协议查找与机型页统计。')
    json.dump(data, open(PATH, 'w'), ensure_ascii=False, indent=1)
    print('written', PATH)


if __name__ == '__main__':
    main()
