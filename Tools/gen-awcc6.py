#!/usr/bin/env python3
"""把 AWCC 6.14 官方 FX 元数据并进 AlienMAC 的机型库与外设库。

数据源：AWCC 6.14.105.0 服务端下发元数据（catalog-models.json 149 款 /
catalog-devices.json 218 条授权 / models-decoded 149 份解密元数据）。
口径：官方数据视为权威，社区表（ModelCatalog.json 原有 29 款）保留不动；
同 (VID,PID,机型名) 已存在的官方条目跳过，避免重复行。
"""
import json, os, sys, collections

ROOT = os.path.join(os.path.dirname(__file__), '..')
RES = os.path.join(ROOT, 'Resources')
SRC = os.environ.get('AWCC6_DIR', '/tmp/awcc6')


def load(name):
    with open(os.path.join(SRC, name)) as f:
        return json.load(f)


def hexnorm(v):
    return v.upper().replace('0X', '').lstrip('0') or '0'


models = load('catalog-models.json')
devices = load('catalog-devices.json')
presets = load('catalog-presets.json')

# ---------- 1. 机型库 ----------
cat_path = os.path.join(RES, 'ModelCatalog.json')
cat = json.load(open(cat_path))

existing = {(m.get('name', ''), tuple(hexnorm(c['vid']) + ':' + hexnorm(c['pid']) for c in m.get('controllers', [])))
            for m in cat['models']}

added = 0
skipped = 0
for m in models:
    vid, pid = hexnorm(m['VID']), hexnorm(m['PID'])
    key = (m['Name'], (vid + ':' + pid,))
    if key in existing:
        skipped += 1
        continue
    leds = m.get('Leds') or []
    zones = []
    for led in leds:
        zones.append({
            'index': int(led.get('ID', 0)),
            'name': led.get('Description') or ('LED %d' % led.get('ID', 0)),
            'leds': 1,
            'controller': 'AWCC6 · ' + (m.get('DeviceTypeName') or 'Device'),
        })
    cat['models'].append({
        'name': m['Name'],
        'typeCode': int(m.get('DeviceType') or 0),
        'controllers': [{'vid': vid, 'pid': pid, 'name': 'AWCC6 主灯控'}],
        'zones': zones,
        'keys': [],
        'zoneCount': len(zones),
        'zoneLedTotal': len(zones),
        'perKeyCount': 0,
        'keyLedTotal': 0,
        'summaryZones': len(zones),
        'summaryLedTotal': len(zones),
    })
    existing.add(key)
    added += 1

cat['source'] = cat['source'] + ' + AWCC 6.14 FXMetadata（官方 149 款）'
cat['provenance'] = cat['provenance'] + '；官方条目来自 AWCC 6.14.105.0 服务端元数据，灯区按 LED 表直录'
cat['generatedAt'] = '2026-11-29'
json.dump(cat, open(cat_path, 'w'), ensure_ascii=False, indent=1)
print('机型库：+%d 款，跳过重复 %d 款，现共 %d 款' % (added, skipped, len(cat['models'])))

# ---------- 2. 外设库 ----------
per_path = os.path.join(RES, 'PeripheralCatalog.json')
per = json.load(open(per_path))
have = {d['id'] for d in per['devices']} if per['devices'] and 'id' in per['devices'][0] else set()
have = {('%04X:%04X' % (d['vid'], d['pid'])) for d in per['devices']}

model_by_pid = collections.defaultdict(list)
for m in models:
    model_by_pid[(m['VID'].upper(), m['PID'].upper(), m['Model'])].append(m)

dev_added = 0
for d in devices:
    key = (d['VID'].upper().replace('0X', '').zfill(4), d['PID'].upper().replace('0X', '').zfill(4))
    key = ('%04X' % int(key[0], 16), '%04X' % int(key[1], 16))
    if key in have:
        continue
    hits = model_by_pid.get((d['VID'].upper(), d['PID'].upper(), d['Model']), [])
    cat_name = hits[0]['DeviceTypeName'] if hits else '待定'
    per['devices'].append({
        'vid': int(key[0], 16), 'pid': int(key[1], 16),
        'model': d['Model'], 'codeName': 'AWCC6 · ' + cat_name,
        'opStore': '', 'metadataRequired': bool(d.get('MetadataRequired')),
        'version': d.get('Version', '1.0.0.0'), 'vendor': 'Dell',
        'category': cat_name, 'family': 'none', 'reportID': 0,
        'payload': 0, 'brightnessScale': 0,
    })
    have.add(key)
    dev_added += 1

# 带解密元数据的外设 → models
dec_dir = os.path.join(SRC, 'models-decoded')
prof_added = 0
for fn in sorted(os.listdir(dec_dir)):
    if not fn.endswith('.json'):
        continue
    meta = json.load(open(os.path.join(dec_dir, fn)))
    info = meta.get('DeviceInfo', {})
    light = meta.get('LigthingInfo', {})
    vid, pid = int(info['VID'], 16), int(info['PID'], 16)
    name_key = info['Model']
    if name_key in per['models']:
        continue
    leds = [{'id': int(l.get('ID', 0)), 'name': l.get('Description') or 'LED',
             'switchable': bool(l.get('CanBeTurnedOff', True)),
             'pseudo': int(l.get('PseudoDeviceIndex', 0) or 0)} for l in light.get('Leds', [])]
    keys = []
    macro = meta.get('MacroInfo') or {}
    for k in (macro.get('Keys') or []):
        keys.append(k.get('Name') or str(k.get('Id', '')))
    per['models'][name_key] = {
        'vid': vid, 'pid': pid, 'category': 'AWCC6',
        'keys': keys, 'profileSlots': int(macro.get('NumberOfModes') or 0),
        'leds': leds, 'metaFile': fn,
    }
    prof_added += 1

per['source'] = per['source'] + ' + AWCC 6.14 FXMetadata（218 条授权 / 149 款元数据）'
per['generated'] = '2026-11-29'
json.dump(per, open(per_path, 'w'), ensure_ascii=False, indent=1)
print('外设库：+%d 条授权设备，+%d 款元数据；现共 %d 条设备 / %d 款元数据 / %d 条灯区'
      % (dev_added, prof_added, len(per['devices']), len(per['models']),
         sum(len(v['leds']) for v in per['models'].values())))

# ---------- 3. 官方预设留档 ----------
out = {'schema': 'alienmac.awcc6/1', 'generated': '2026-11-29',
       'source': 'AWCC 6.14.105.0 FXMetadata（服务端下发，已签名 Base64 解密）',
       'animations': presets.get('Animations'),
       'palette': presets.get('ColorPalette12'),
       'models': [{'model': m['Model'], 'name': m['Name'], 'vid': m['VID'], 'pid': m['PID'],
                   'type': m.get('DeviceTypeName'), 'leds': len(m.get('Leds') or [])} for m in models],
       'devices': devices}
json.dump(out, open(os.path.join(RES, 'awcc6-presets.json'), 'w'), ensure_ascii=False, indent=1)
print('预设留档：awcc6-presets.json')
