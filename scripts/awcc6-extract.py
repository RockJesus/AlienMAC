#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
scripts/awcc6-extract.py — 从 Dell 服务端拉 AWCC 6.x 设备元数据，产出 Resources/awcc6-zones.json

背景：AWCC 6.x 的安装包里没有设备元数据，`AWCC.FX.Core.Metadata.Win32.dll` 里写死了下载地址：

    https://dellupdater.dell.com/non_du/alienware/AWCC6/FXMetadata

清单是 AuthorizedDeviceInfo.json（Signature + Base64 的 JsonData），
单台元数据是 {Model}_{Version}.json，同样是 Signature + Base64，解出来才是真 JSON。

用法：
    python3 scripts/awcc6-extract.py                # 增量下载（有缓存就跳过）
    python3 scripts/awcc6-extract.py --refresh      # 忽略缓存，全部重下
    python3 scripts/awcc6-extract.py --report       # 只打印统计，不写文件
"""

import argparse
import base64
import json
import os
import re
import sys
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

BASE = 'https://dellupdater.dell.com/non_du/alienware/AWCC6/FXMetadata'
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CACHE = os.path.join(ROOT, 'build', 'awcc6-cache')
OUT = os.path.join(ROOT, 'Resources', 'awcc6-zones.json')
SCHEMA = 'alienmac.awcc6zones/1'


def decode(obj):
    """解密外层 {Signature, JsonData}；Dell 数据里偶有尾逗号，顺手清掉。"""
    txt = base64.b64decode(obj['JsonData']).decode('utf-8-sig')
    txt = re.sub(r',\s*([}\]])', r'\1', txt)
    return json.loads(txt)


def fetch(name, refresh=False):
    os.makedirs(CACHE, exist_ok=True)
    dest = os.path.join(CACHE, name)
    if os.path.exists(dest) and os.path.getsize(dest) > 0 and not refresh:
        return open(dest, 'rb').read()
    url = '%s/%s' % (BASE, urllib.request.quote(name))
    for attempt in range(3):
        try:
            with urllib.request.urlopen(url, timeout=30) as r:
                data = r.read()
            open(dest, 'wb').write(data)
            return data
        except urllib.error.HTTPError as e:
            if e.code == 404:
                return None
        except Exception:
            pass
    return None


def ver_key(v):
    parts = re.findall(r'\d+', v or '')
    return tuple(int(x) for x in parts[:4]) + (0,) * (4 - min(len(parts), 4))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--refresh', action='store_true')
    ap.add_argument('--report', action='store_true')
    args = ap.parse_args()

    raw = fetch('AuthorizedDeviceInfo.json', args.refresh)
    if raw is None:
        sys.exit('拉不到授权设备清单')
    auth = decode(json.loads(raw.decode('utf-8-sig')))
    devices = auth['AuthorizedDevices']
    wanted = [d for d in devices if d.get('MetadataRequired')]
    print('授权清单 %d 条，需要元数据 %d 条' % (len(devices), len(wanted)))

    def grab(d):
        name = '%s_%s.json' % (d['Model'], d['Version'])
        body = fetch(name, args.refresh)
        if body is None:
            return name, None
        try:
            return name, decode(json.loads(body.decode('utf-8-sig')))
        except Exception as e:
            print('  解析失败 %s：%s' % (name, e))
            return name, None

    with ThreadPoolExecutor(max_workers=8) as pool:
        got = list(pool.map(grab, wanted))

    ok = [(n, b) for n, b in got if b]
    print('元数据 %d/%d 拿到' % (len(ok), len(wanted)))

    # 同一 model 多版本取最高版本
    best = {}
    for name, body in ok:
        m = re.match(r'(.+)_([0-9][0-9.]*)$', name[:-5])
        model = (body.get('DeviceInfo') or {}).get('Model') or (m.group(1) if m else name)
        ver = m.group(2) if m else ''
        if model not in best or ver_key(ver) > ver_key(best[model][0]):
            best[model] = (ver, body)

    out = []
    for model, (ver, body) in sorted(best.items()):
        di = body.get('DeviceInfo') or {}
        li = body.get('LigthingInfo') or body.get('LightingInfo') or {}
        mi = body.get('MacroInfo') or {}
        caps = li.get('LightingCapabilities') or {}

        leds = []
        for l in li.get('Leds') or []:
            item = {'index': l.get('ID'), 'name': l.get('Description') or ''}
            if l.get('Location') is not None:
                item['location'] = l.get('Location')
            if l.get('CanBeTurnedOff') is False:
                item['fixed'] = True          # 关不掉，例如电源键灯
            if l.get('IsPowerStatusLED'):
                item['power'] = True
            if l.get('IsMacroModeAttached'):
                item['macro'] = True
            leds.append(item)

        groups = []
        for g in li.get('Groups') or []:
            groups.append({'name': g.get('Description') or '', 'leds': g.get('LEDs') or []})

        anims = []
        for a in li.get('Animations') or []:
            c = a.get('Capabilities') or {}
            anims.append({
                'name': a.get('Description') or '',
                'id': a.get('ID'),
                'brightness': bool(c.get('SupportsBrightnessCtrl')),
                'tempo': bool(c.get('SupportsTempoCtrl')),
                'duration': bool(c.get('SupportsDurationCtrl')),
                'colors': c.get('NumberOfColorSupported') or 0,
                'directions': c.get('SupportedDirections') or 0,
                'angle': bool(c.get('SupportsAngleCtrl')),
                'durations': c.get('SupportedDurations') or [],
            })

        keys = []
        for k in mi.get('Keys') or []:
            keys.append({'name': k.get('Name') or '', 'scan': k.get('ScanCode')})

        light_caps = {}
        if caps:
            br = caps.get('Brightness') or {}
            if br:
                light_caps['brightness'] = '%s–%s / %s' % (br.get('Min'), br.get('Max'), br.get('Step'))
            if caps.get('CustomAnimationsSupport') is not None:
                light_caps['customAnimations'] = caps.get('CustomAnimationsSupport')
            if caps.get('Directions') is not None:
                light_caps['directions'] = caps.get('Directions')
            if caps.get('OnKeyPressSupported') is not None:
                light_caps['onKeyPress'] = bool(caps.get('OnKeyPressSupported'))

        out.append({
            'model': model,
            'name': di.get('Name') or '',
            'vid': di.get('VID'),
            'pid': di.get('PID'),
            'deviceType': di.get('DeviceType'),
            'version': ver,
            'leds': leds,
            'groups': groups,
            'animations': anims,
            'keys': keys,
            'caps': light_caps,
            'mainLedID': li.get('MainLedID'),
        })

    led_total = sum(len(d['leds']) for d in out)
    group_total = sum(len(d['groups']) for d in out)
    anim_total = sum(len(d['animations']) for d in out)
    key_total = sum(len(d['keys']) for d in out)
    print('唯一设备 %d 台：灯珠 %d / 灯组 %d / 动画 %d / 宏键 %d'
          % (len(out), led_total, group_total, anim_total, key_total))

    if args.report:
        types = {}
        for d in out:
            types[d['deviceType']] = types.get(d['deviceType'], 0) + 1
        print('按类型：', types)
        return

    doc = {
        'schema': SCHEMA,
        'generatedAt': __import__('datetime').date.today().isoformat(),
        'source': 'AWCC 6.x 服务端 FXMetadata（dellupdater.dell.com，Signature + Base64 已解密）',
        'deviceCount': len(out),
        'ledCount': led_total,
        'groupCount': group_total,
        'animationCount': anim_total,
        'macroKeyCount': key_total,
        'devices': out,
    }
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    with open(OUT, 'w', encoding='utf-8') as f:
        json.dump(doc, f, ensure_ascii=False, indent=1)
        f.write('\n')
    print('已写入 %s（%.1f KB）' % (os.path.relpath(OUT, ROOT), os.path.getsize(OUT) / 1024))


if __name__ == '__main__':
    main()
