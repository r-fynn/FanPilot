# /// script
# requires-python = ">=3.10"
# ///
"""Passive, read-only thermal correlation logger."""
import argparse
import csv
import signal
from collections import deque
import ctypes
import json
import math
import os
from pathlib import Path
import re
import resource
import statistics
import subprocess
import time
from datetime import datetime, timezone

SNAPSHOT = Path.home() / 'Library/Application Support/FanPilot/thermal-snapshot.json'
KEYS = ['TVMR', 'TVMr', 'TMVR', 'TVh0', 'TVh1', 'TVh2', 'TVh3', 'TVm0', 'TVm1', 'TVm2', 'TVm3', 'TVms', 'TCMz', 'TVD0', 'TCMb', 'Tp05', 'Tp09', 'Tp25', 'Tp29', 'Te05', 'Tg0S', 'Tg0D', 'ftP7', 'Ts0I', 'Tsx1', 'Ts0P', 'Ts1P', 'TH0a']
META = ['scan_start', 'scan_end', 'source', 'error', 'snapshot_t', 'cpu_w', 'gpu_w', 'dram_w', 'soc_w', 'fan_rpms', 'thermal_pressure']

def pressure_reader():
    try:
        lib = ctypes.CDLL('/usr/lib/libSystem.B.dylib')
        token = ctypes.c_int()
        if lib.notify_register_check(b'com.apple.system.thermalpressurelevel', ctypes.byref(token)):
            return lambda: None
        def read():
            state = ctypes.c_uint64()
            return state.value if lib.notify_get_state(token, ctypes.byref(state)) == 0 else None
        return read
    except (OSError, AttributeError):
        return lambda: None

def stamp():
    return datetime.now(timezone.utc).isoformat(timespec='microseconds')

def snapshot():
    try:
        s = json.loads(SNAPSHOT.read_text())
        if abs(time.time() - s['t']) > 5:
            return {}
        return s
    except (OSError, ValueError, KeyError, TypeError):
        return {}

def scan(source):
    args = ['fanpilotctl', 'smc-read', *KEYS] if source == 'smc' else ['fanpilotctl', 'sensors', '--all', '--json']
    try:
        p = subprocess.run(args, capture_output=True, text=True, timeout=15)
        result = {}
        if source == 'smc':
            for line in p.stdout.splitlines():
                m = re.match(r'^(\S{4})\s+type .*\s=\s(-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)$', line)
                if m:
                    result[m[1]] = float(m[2])
        else:
            if not p.stdout.strip():
                return {}, p.stderr.strip()[:300] or f'sensors exited {p.returncode}'
            obj = json.loads(p.stdout)
            for item in obj.get('sensors', []):
                key = item.get('key') or item.get('id')
                if isinstance(key, str) and item.get('valid') and isinstance(item.get('celsius'), (int, float)) and (key in KEYS or key.startswith(('TVh', 'TVm')) or item.get('area') == 'storage'):
                    result[key] = item['celsius']
        return result, (p.stderr.strip()[:300] if not result else '')
    except (OSError, subprocess.TimeoutExpired, ValueError, TypeError) as e:
        return {}, str(e)

def save(path, rows):
    """Write every scan so far (atomically), so an interruption loses at most one save interval."""
    fields = META + list(dict.fromkeys(KEYS + sorted(k for row in rows for k in row if k not in META and k not in KEYS)))
    tmp = path + '.tmp'
    with open(tmp, 'w', newline='') as f:
        w = csv.DictWriter(f, fieldnames=fields)
        w.writeheader()
        w.writerows(rows)
    os.replace(tmp, path)


def collect(args):
    signal.signal(signal.SIGTERM, lambda *_: (_ for _ in ()).throw(KeyboardInterrupt()))
    rows = []
    last_save = time.monotonic()
    source = 'sensors'  # discover available TVh/TVm and storage keys before the short scans
    discovering = True
    get_pressure = pressure_reader()
    start = time.monotonic()
    cpu0 = resource.getrusage(resource.RUSAGE_SELF)
    child0 = resource.getrusage(resource.RUSAGE_CHILDREN)
    try:
        while time.monotonic() - start < args.duration:
            tick = time.monotonic()
            row = {'scan_start': stamp(), 'source': source}
            values, error = scan(source)
            row['scan_end'] = stamp()
            row.update(values)
            row['error'] = error
            if discovering:
                KEYS.extend(k for k in values if len(k) == 4 and k not in KEYS)
                source = 'smc'
                discovering = False
            elif not values and source == 'smc':
                source = 'sensors'  # next scan, keeping at most one child per tick
            s = snapshot()
            row.update(snapshot_t=s.get('t'), **{k + '_w': s.get(k + 'W') for k in ('cpu', 'gpu', 'dram', 'soc')})
            row['fan_rpms'] = ';'.join(str(f.get('rpm', '')) for f in s.get('fans', []))
            row['thermal_pressure'] = get_pressure()
            rows.append(row)
            if time.monotonic() - last_save >= 300:
                save(args.output, rows)
                last_save = time.monotonic()
            time.sleep(max(0, 1 - (time.monotonic() - tick)))
    except KeyboardInterrupt:
        print('Interrupted; saving collected scans.')
    finally:
        save(args.output, rows)
        elapsed = time.monotonic() - start
        own = resource.getrusage(resource.RUSAGE_SELF)
        child = resource.getrusage(resource.RUSAGE_CHILDREN)
        cpu = sum((own.ru_utime - cpu0.ru_utime, own.ru_stime - cpu0.ru_stime, child.ru_utime - child0.ru_utime, child.ru_stime - child0.ru_stime))
        print(f'{len(rows)} scans in {elapsed:.1f}s; CPU {cpu:.3f}s ({100*cpu/max(elapsed, 0.001):.2f}% of one core, probe + children); saved {args.output}')
        errors = sorted(set(r['error'] for r in rows if r.get('error')))
        for error in errors:
            print('Scan error:', error)

def num(x):
    try:
        v = float(x)
        return v if math.isfinite(v) else None
    except (ValueError, TypeError):
        return None

def corr(pairs):
    if len(pairs) < 3:
        return None
    a, b = zip(*pairs)
    ma, mb = statistics.mean(a), statistics.mean(b)
    aa, bb = sum((x-ma)**2 for x in a), sum((x-mb)**2 for x in b)
    return sum((x-ma)*(y-mb) for x, y in pairs) / math.sqrt(aa*bb) if aa and bb else None

def analyze(path):
    with open(path, newline='') as f:
        rows = list(csv.DictReader(f))
    if not rows:
        print('No samples.'); return
    ts = [datetime.fromisoformat(r['scan_start']).timestamp() for r in rows]
    candidates = [k for k in rows[0] if k not in META and k != 'TVMR'] + ['dram_w']
    vals = {k: [num(r.get(k)) for r in rows] for k in ['TVMR', *candidates]}
    print(f'Analysis: {len(rows)} scans; TVMR available in {sum(x is not None for x in vals["TVMR"])} scans')
    print('Correlations: best absolute Pearson r over integer lags -120..120 s (positive = input leads TVMR); at least 3 pairs.')
    target = vals['TVMR']
    for k in candidates:
        if not any(v is not None for v in vals[k]): continue
        best = None
        for lag in range(-min(120, len(rows)-1), min(120, len(rows)-1)+1):
            pairs = [(target[i], vals[k][j]) for i in range(len(rows)) for j in [i-lag] if 0 <= j < len(rows) and target[i] is not None and vals[k][j] is not None and abs((ts[i]-ts[j])-lag) < 1.5]
            r = corr(pairs)
            if r is not None and (best is None or abs(r) > abs(best[0])): best = (r, lag, len(pairs))
        equal = [(a,b) for a,b in zip(target, vals[k]) if a is not None and b is not None]
        print(f'  {k}: ' + (f'r={best[0]:.3f}, lag={best[1]}s, n={best[2]}' if best else 'correlation unavailable') + (f'; exact equality {sum(a == b for a,b in equal)}/{len(equal)}' if equal else ''))
        if k != 'dram_w':
            for window in (5, 10, 20, 30, 60, 120):
                hits = total = 0
                recent = deque()
                for i, t in enumerate(ts):
                    while recent and ts[recent[0]] < t-window: recent.popleft()
                    value = vals[k][i]
                    if value is not None:
                        while recent and vals[k][recent[-1]] <= value: recent.pop()
                        recent.append(i)
                    if t-ts[0] >= window and target[i] is not None and recent:
                        total += 1; hits += target[i] == vals[k][recent[0]]
                if total: print(f'    running max {window}s: {hits}/{total} exact matches')
    if not any(v is not None for v in target):
        print('TVMR unavailable; correlations, running maxima, plateaus and decay cannot be evaluated.')
    print('Plateaus and decay:')
    runs = []
    i = 0
    while i < len(rows):
        j = i
        while j+1 < len(rows) and target[i] is not None and target[j+1] == target[i]: j += 1
        if j > i: runs.append((ts[j]-ts[i], target[i]))
        i = j+1
    print('  plateaus (consecutive exact values): ' + (', '.join(f'{v:g} C for {d:.1f}s' for d,v in sorted(runs, reverse=True)[:5]) or ('none observed' if any(v is not None for v in target) else 'unavailable')))
    drops = [(target[i]-target[i-1])/(ts[i]-ts[i-1]) for i in range(1,len(rows)) if target[i] is not None and target[i-1] is not None and target[i] < target[i-1] and ts[i] > ts[i-1]]
    print('  falling-step rates: ' + (f'median {statistics.median(drops):.3f} C/s, {len(drops)} steps (not necessarily after a load drop)' if drops else ('none observed' if any(v is not None for v in target) else 'unavailable')))
    power = [num(r.get('soc_w')) for r in rows]
    transitions = []
    for i in range(1, len(rows)-1):
        if power[i-1] is None or power[i] is None or power[i-1] - power[i] < 5 or target[i] is None:
            continue
        end = next((j for j in range(i+1, len(rows)) if ts[j]-ts[i] >= 5 and target[j] is not None), None)
        if end is not None:
            transitions.append((power[i-1]-power[i], (target[end]-target[i])/(ts[end]-ts[i])))
    print('  after SoC power drops >=5 W: ' + (', '.join(f'{d:.1f} W drop, {r:+.3f} C/s over next >=5s' for d,r in transitions[:10]) if transitions else 'no measurable transitions'))
    print('Equality between keys (simultaneous exact readings):')
    keys = [k for k in vals if k != 'dram_w' and any(v is not None for v in vals[k])]
    matches = []
    for i, k in enumerate(keys):
        for other in keys[i+1:]:
            pairs = [(a,b) for a,b in zip(vals[k],vals[other]) if a is not None and b is not None]
            count = sum(a == b for a,b in pairs)
            if count: matches.append(f'{k}={other}: {count}/{len(pairs)}')
    print('  ' + ('; '.join(matches) if matches else ('none observed' if len(keys) >= 2 else 'unavailable: fewer than two keys measured')))

def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--duration', type=float, default=7200, help='seconds (default 7200)')
    p.add_argument('--output', default='sensor-probe.csv')
    p.add_argument('--analyze', metavar='CSV')
    args = p.parse_args()
    if args.analyze: analyze(args.analyze)
    elif args.duration <= 0: p.error('--duration must be positive')
    else: collect(args)

if __name__ == '__main__': main()
