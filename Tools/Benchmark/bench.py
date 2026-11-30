#!/usr/bin/env python3
"""FanPilot benchmark: does more cooling improve sustained local-LLM throughput?

Runs the same llama.cpp /completion workload under several fan configurations and
records temperatures, fan RPM, power and tokens/s. Python 3 stdlib only.
See README.md.
"""
import argparse
import copy
import csv
import json
import math
import os
import plistlib
import random
import re
import signal
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from datetime import datetime
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_CTL = str(REPO_ROOT / ".build" / "release" / "fanpilotctl")
HOLD_MARGIN = 60  # seconds added to --hold so the hold outlives the phase
MIN_FIXED_PCT = 30  # lower fixed levels would run minutes of full load with the fans near minimum
FAN_GRACE = 6.0  # seconds after a hold starts before the fan state is checked against the config
FAN_TOL_PCT = 3.0  # allowed difference between the target and the requested percentage
MISMATCH_SAMPLES = 3  # consecutive bad samples before a config is aborted
# Shared heat limits for heavy jobs on this Mac (owned by llm-stack, see docs/thermal-envelope.md).
# thermal.json version 2; missing keys fall back to THERMAL_DEFAULTS. Re-read on every use so edits apply live.
THERMAL_FILE = Path.home() / ".config/llm-stack/thermal.json"
THERMAL_DEFAULTS = {
    "target_celsius": 90.0, "ceiling_celsius": 100.0, "emergency_celsius": 100.0,
    "chip": {"start_below": 80.0, "slow_from": 85.0, "stop_at": 90.0, "resume_below": 80.0},
    "battery": {"slow_from": 35.0, "stop_at": 40.0, "resume_below": 36.0},
}
CEILING_ABORT_S = 120.0  # at or above emergency_celsius (or with the failsafe active) this long aborts the config
FAILSAFE_ABORT_S = 30.0  # compare mode: a failsafe active continuously this long aborts the arm (shorter trips are only recorded)

def thermal_config(path=None):
    """The v2 limits from the shared file, key by key falling back to THERMAL_DEFAULTS."""
    cfg = {k: (dict(v) if isinstance(v, dict) else v) for k, v in THERMAL_DEFAULTS.items()}
    try:
        d = json.loads(Path(path or THERMAL_FILE).read_text())
        if not isinstance(d, dict):
            return cfg
    except Exception:
        return cfg
    for k, default in THERMAL_DEFAULTS.items():
        if isinstance(default, dict):
            sub = d.get(k)
            for kk in default:
                if isinstance(sub, dict) and _num(sub.get(kk)) and 0 < sub[kk] <= 150:
                    cfg[k][kk] = float(sub[kk])
        elif _num(d.get(k)) and 0 < d[k] <= 150:
            cfg[k] = float(d[k])
    return cfg

def thermal_limits(path=None):
    """Legacy (target, ceiling) in C; the defaults when the pair is inconsistent."""
    c = thermal_config(path)
    t, k = c["target_celsius"], c["ceiling_celsius"]
    return (t, k) if 40 <= t < k <= 120 else (THERMAL_DEFAULTS["target_celsius"], THERMAL_DEFAULTS["ceiling_celsius"])
HELD_MSG = "Set FanPilot to System (or quit the app) before benchmarking"

SAMPLE_FIELDS = ["t", "elapsed", "hotset", "highest", "highestCPU", "averageCPU", "gpu_max", "battery_max",
                 "TCMb", "TVD0", "TCMz", "TVMR", "TVMr", "raw_hotspot_max", *["snapshot_" + k for k in ("hotsetSensor", "hotsetRawC", "dieMax", "tvd0", "tcmb", "tvmr", "rawHotspotMax", "hotsetSampledAt")], "fan_rpm_mean", "fan_pct_mean", "fan_rpms", "fan_modes",
                 "soc", "cpu", "gpu", "ane", "dram", "system"]
REQUEST_FIELDS = ["start", "end", "start_elapsed", "ok", "prompt_n", "prompt_tps", "predicted_n",
                  "predicted_tps", "error"]


def log(msg):
    print(f"[{datetime.now():%H:%M:%S}] {msg}", flush=True)


# ---------------------------------------------------------------- fanpilotctl

class Ctl:
    def __init__(self, path):
        self.path = path

    def run(self, *args, timeout=20):
        return subprocess.run([self.path, *args], capture_output=True, text=True, timeout=timeout)

    def json(self, *args):
        r = self.run(*args)
        if r.returncode != 0:
            raise RuntimeError(f"{' '.join(args)} failed: {r.stderr.strip() or r.stdout.strip()}")
        return json.loads(r.stdout)

    def auto(self):
        try:
            r = self.run("auto", "all")
            if r.returncode != 0:
                log(f"WARNING: 'auto all' failed: {r.stderr.strip() or r.stdout.strip()}")
        except Exception as e:  # never raise from the restore path
            log(f"WARNING: 'auto all' error: {e}")


SNAPSHOT_FIELDS = ("hotsetSensor", "hotsetRawC", "dieMax", "tvd0", "tcmb", "tvmr", "rawHotspotMax", "hotsetSampledAt")

def raw_hotspot(values):
    v = [v for k, v in values.items() if isinstance(k, str) and k.startswith(("Tp", "Te", "Tm", "Tg", "TC", "TG", "TVD", "TPD", "TRD", "TUD")) and _num(v) and math.isfinite(v) and (float(v) * 64).is_integer()]
    return max(v, default=None)

def snapshot_columns(snap):
    return {"snapshot_" + k: (snap or {}).get(k) for k in SNAPSHOT_FIELDS}


def read_temps(ctl):
    d = ctl.json("sensors", "--all", "--json")
    agg = d.get("aggregates", {})
    sensors = [s for s in d.get("sensors", []) if s.get("valid") and s.get("celsius") is not None]

    def amax(area):
        v = [s["celsius"] for s in sensors if s.get("area") == area]
        return max(v) if v else None
    bykey = {s.get("key"): s["celsius"] for s in sensors}
    return {"hotset": agg.get("failsafeHotSet"), "highest": agg.get("highest"), "highestCPU": agg.get("highestCPU"),
            "averageCPU": agg.get("averageCPU"), "gpu_max": amax("gpu"), "battery_max": amax("battery"),
            **{k: bykey.get(k) for k in ("TCMb", "TVD0", "TCMz", "TVMR", "TVMr")},
            "raw_hotspot_max": raw_hotspot(bykey)}


def read_fans(ctl):
    return ctl.json("list", "--json").get("fans", [])


def _num(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def fan_pct(f, field="actualRPM"):
    """Position of a fan reading inside its min..max range, in percent (None if unknown)."""
    lo, hi, v = f.get("minRPM"), f.get("maxRPM"), f.get(field)
    if not (_num(lo) and _num(hi) and _num(v)) or hi <= lo:
        return None
    return 100.0 * (v - lo) / (hi - lo)


def fan_mismatch(cfg, fans):
    """Why the fans do not match `cfg` ('auto' or a percentage string), or None if they do."""
    if not fans:
        return "no fan readings"
    for f in fans:
        mode = f.get("mode")
        if cfg == "auto":
            if mode != 0:
                return f"fan {f.get('index')} is in mode {mode} (not auto) while config is auto: someone else holds the fans"
            continue
        if mode != 1:
            return f"fan {f.get('index')} is in mode {mode} (not manual) while config is {cfg}%"
        pct = fan_pct(f, "targetRPM")
        if pct is not None and abs(pct - float(cfg)) > FAN_TOL_PCT:
            return f"fan {f.get('index')} target is {pct:.0f}% of range, config asks {cfg}%: control was taken back"
    return None


def check_not_held(ctl):
    """Refuse to run while any fan is held (by the FanPilot app or anything else)."""
    try:
        r = ctl.run("status")
    except Exception as e:
        raise SystemExit(f"could not run '{ctl.path} status': {e}")
    if r.returncode != 0:
        raise SystemExit(f"'fanpilotctl status' failed ({r.stderr.strip() or r.stdout.strip()}); is the helper installed?")
    # table columns: #  Name  Min  Max  Now  Target  Mode  Held  Lease ("yes  30 s" when held)
    held = [ln.strip() for ln in r.stdout.splitlines()
            if re.match(r"^\s*\d+\s", ln) and re.search(r"\syes\s+\d+\s*s\s*$", ln)]
    if held:
        raise SystemExit(f"{HELD_MSG}: fans are currently held:\n  " + "\n  ".join(held))


CAL_ATTEMPTS = 3


def failsafe_active(ctl):
    try:
        return bool((ctl.json("status", "--json").get("failsafe") or {}).get("active"))
    except Exception:  # an old helper or the self-test's fake ctl: no failsafe report
        return False


def wait_failsafe_clear(ctl, limit=600):
    """Block while the helper's thermal failsafe holds the fans at maximum."""
    deadline = time.time() + limit
    logged = False
    while failsafe_active(ctl):
        if not logged:
            log("failsafe active (fans at maximum); waiting for it to clear")
            logged = True
        if time.time() >= deadline:
            raise RuntimeError(f"failsafe stayed active for {limit} s")
        time.sleep(2)


def start_holder(ctl, pct, seconds):
    h = subprocess.Popen([ctl.path, "set", "all", f"{pct}%", "--hold", str(int(seconds))],
                         stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    time.sleep(1.5)
    if h.poll() not in (None, 0):
        raise RuntimeError(f"'set all {pct}%' exited early: {h.stderr.read().strip()}")
    return h


def stop_holder(h):
    if h and h.poll() is None:
        h.terminate()
        try:
            h.wait(5)
        except subprocess.TimeoutExpired:
            h.kill()


class PowerReader(threading.Thread):
    """Keeps the latest line of one long-lived `fanpilotctl power --json` process."""

    def __init__(self, ctl, interval):
        super().__init__(daemon=True)
        self.ctl, self.interval = ctl, interval
        self.latest, self.stamp, self.proc = None, 0.0, None

    def run(self):
        try:
            self.proc = subprocess.Popen([self.ctl.path, "power", "--json", "--interval", str(self.interval)],
                                         stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
            for line in self.proc.stdout:
                try:
                    obj = json.loads(line)
                except ValueError:
                    continue
                if isinstance(obj, dict):
                    self.latest, self.stamp = obj, time.time()
        except Exception as e:
            log(f"power unavailable: {e}")

    def get(self):
        if self.latest is not None and time.time() - self.stamp < max(5 * self.interval, 5):
            return self.latest
        return None

    def stop(self):
        p = self.proc
        if p and p.poll() is None:
            p.terminate()
            try:
                p.wait(3)
            except subprocess.TimeoutExpired:
                p.kill()


class Sampler(threading.Thread):
    def __init__(self, ctl, interval, t0, power):
        super().__init__(daemon=True)
        self.ctl, self.interval, self.t0, self.power = ctl, interval, t0, power
        self.rows, self.stop_ev = [], threading.Event()
        self.expect = None  # {"cfg", "holder", "since"}: what the fans must be doing
        self.problem, self.bad = None, 0
        self.hot_since = None  # when the hot set first reached the shared ceiling
        # compare mode: extra row columns, failsafe tracking, and "nobody may hold the fans" (macOS arm)
        self.tag, self.track_failsafe, self.forbid_manual = {}, False, False
        self.fs_since, self.manual_bad, self.began = None, 0, time.time()

    def set_expect(self, cfg, holder):
        self.bad, self.problem = 0, None
        self.expect = {"cfg": cfg, "holder": holder, "since": time.time()}

    def verify(self, fans):
        e = self.expect
        if not e or self.problem:
            return
        h = e["holder"]
        if h is not None and h.poll() is not None:
            self.problem = f"holder process exited (code {h.returncode}): lost control of the fans"
            return
        if time.time() < e["since"] + FAN_GRACE:
            return
        bad = fan_mismatch(e["cfg"], fans)
        self.bad = self.bad + 1 if bad else 0
        if bad and self.bad >= MISMATCH_SAMPLES:
            self.problem = bad

    def check_heat(self, hotset, now=None, failsafe=False):
        """Abort the config once the hot set stays at or above emergency_celsius, or the failsafe stays
        active, for CEILING_ABORT_S. The normal stop limits never abort."""
        if self.problem:
            return
        now = time.time() if now is None else now
        emergency = thermal_config()["emergency_celsius"]
        hot = _num(hotset) and hotset >= emergency
        if not (hot or failsafe):
            self.hot_since = None
            return
        self.hot_since = self.hot_since or now
        if now - self.hot_since >= CEILING_ABORT_S:
            self.problem = (f"thermal ceiling: hot set >= {emergency:.0f} C" if hot else "thermal ceiling: failsafe active") \
                + f" for {CEILING_ABORT_S:.0f} s"

    def note_failsafe(self, active, now):
        """Abort the arm when the helper's failsafe stays active longer than FAILSAFE_ABORT_S."""
        if not active:
            self.fs_since = None
            return
        self.fs_since = self.fs_since or now
        if not self.problem and now - self.fs_since >= FAILSAFE_ABORT_S:
            self.problem = (f"failsafe active for {FAILSAFE_ABORT_S:.0f} s" if FAILSAFE_ABORT_S > 0
                            else "failsafe tripped")

    def check_unheld(self, fans, failsafe, now):
        """macOS arm: a fan in manual mode (not the failsafe's) for 3 samples in a row means someone holds it."""
        held = any(f.get("mode") == 1 for f in fans)
        self.manual_bad = self.manual_bad + 1 if held and not failsafe and now - self.began > FAN_GRACE else 0
        if self.manual_bad >= MISMATCH_SAMPLES and not self.problem:
            self.problem = "a fan is held in manual mode during the macOS arm (the app or another tool took control)"

    def run(self):
        while not self.stop_ev.is_set():
            began = time.time()
            row = {"t": round(began, 3), "elapsed": round(began - self.t0, 3)}
            try:
                row.update(read_temps(self.ctl))
            except Exception as e:
                log(f"sensor read failed: {e}")
            row.update(snapshot_columns(read_snapshot()))
            try:
                fans = read_fans(self.ctl)
                rpms = [f["actualRPM"] for f in fans if _num(f.get("actualRPM"))]
                row["fan_rpms"] = ";".join(f"{r:.0f}" for r in rpms)
                row["fan_rpm_mean"] = statistics.fmean(rpms) if rpms else None
                row["fan_pct_mean"] = mean([fan_pct(f) for f in fans])
                row["fan_modes"] = ";".join(str(f.get("mode")) for f in fans)
                self.verify(fans)
                fs = failsafe_active(self.ctl)
                self.check_heat(row.get("hotset"), failsafe=fs)
                if self.track_failsafe:
                    row["failsafe"] = int(fs)
                    self.note_failsafe(fs, began)
                    if self.forbid_manual:
                        self.check_unheld(fans, fs, began)
            except Exception as e:
                log(f"fan read failed: {e}")
            p = self.power.get() if self.power else None
            if p:
                for k in ("soc", "cpu", "gpu", "ane", "dram", "system"):
                    row[k] = p.get(k)
            row.update(self.tag)
            self.rows.append(row)
            self.stop_ev.wait(max(0.0, self.interval - (time.time() - began)))


# ---------------------------------------------------------------- workload

_SENTENCES = [
    "The harbour town woke slowly as fog lifted off the water and the first ferries pulled away from the pier.",
    "A careful engineer documents every assumption before changing a system that other people depend on.",
    "Rainfall in the northern valleys averaged forty millimetres last month, well below the seasonal norm.",
    "The orchestra rehearsed the third movement twice, adjusting tempo where the strings drifted behind the brass.",
    "Packets traverse several routers before reaching their destination, each hop adding a little latency.",
    "She folded the map along its worn creases and tucked it into the side pocket of her backpack.",
    "Baking bread depends on hydration, temperature and patience more than on any single secret ingredient.",
    "The committee reviewed the budget line by line and deferred the decision on equipment until spring.",
]


def build_prompt(target_chars=6500):
    parts, i, size = [], 0, 0
    while size < target_chars:
        s = f"({i + 1}) {_SENTENCES[i % len(_SENTENCES)]}"
        parts.append(s)
        size += len(s) + 1
        i += 1
    return " ".join(parts) + "\n\nWrite a long, detailed continuation of the text above, elaborating on every point.\n"


def post_completion(url, model, prompt, n_predict, seed, timeout):
    body = json.dumps({"model": model, "prompt": prompt, "n_predict": n_predict, "temperature": 0,
                       "seed": seed, "cache_prompt": False, "stream": False}).encode()
    req = urllib.request.Request(url.rstrip("/") + "/completion", data=body,
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read())


# ---------------------------------------------------------------- observer (read-only measurements, no root)

SNAPSHOT_FILE = Path.home() / "Library/Application Support/FanPilot/thermal-snapshot.json"
FANPILOT_LOG_DIR = Path.home() / "Library/Logs/FanPilot"
ROOM_KEY, ROOM_NAME = "Ts1P", "Trackpad Actuator"  # room proxy: lowest sensor, uncorrelated with load, slightly cooled by the fans
SH_TIMEOUT = 5


def col_name(key):
    """CSV column of one temperature sensor: T_<key> (spaces and punctuation become _)."""
    return "T_" + re.sub(r"[^A-Za-z0-9]+", "_", str(key)).strip("_")


def parse_sensors_all(d):
    """`fanpilotctl sensors --all --json` -> aggregates, every valid sensor by column name, the catalog and the room proxy."""
    agg = d.get("aggregates", {}) or {}
    temps, cat, room, area_max, raw = {}, [], None, {}, {}
    for s in d.get("sensors", []):
        if not (s.get("valid") and _num(s.get("celsius"))):
            continue
        key = s.get("key") or s.get("id")
        col = col_name(key)
        raw[key] = s["celsius"]
        temps[col] = s["celsius"]
        cat.append((col, key, s.get("id"), s.get("name"), s.get("area")))
        area_max[s.get("area")] = max(area_max.get(s.get("area"), -1e9), s["celsius"])
        if key == ROOM_KEY or s.get("name") == ROOM_NAME:
            room = s["celsius"]
    return {"agg": agg, "temps": temps, "catalog": cat, "room": room,
            "gpu_max": area_max.get("gpu"), "battery_max": area_max.get("battery"), "raw_hotspot_max": raw_hotspot(raw)}


def read_snapshot(path=None, max_age=5.0, now=None):
    """The FanPilot app's thermal-snapshot.json (rewritten about every second) or None when missing or stale."""
    try:
        d = json.loads(Path(path or SNAPSHOT_FILE).read_text())
    except Exception:
        return None
    now = time.time() if now is None else now
    if not isinstance(d, dict) or not _num(d.get("t")) or now - d["t"] > max_age:
        return None
    return d


def parse_status(d):
    """`fanpilotctl status --json` -> (fan dicts as the helper reports them, failsafe active)."""
    return list(d.get("fans") or []), bool((d.get("failsafe") or {}).get("active"))


def _ioreg_int(text, key):
    m = re.search(rf'^\s*"{key}" = (-?\d+)\s*$', text, re.M)
    return int(m.group(1)) if m else None


def _ioreg_yes(text, key):
    m = re.search(rf'^\s*"{key}" = (Yes|No)\s*$', text, re.M)
    return None if not m else int(m.group(1) == "Yes")


def parse_battery(text):
    """`ioreg -rn AppleSmartBattery`: charge %, flags, signed current (mA, + = charging), voltage, temperature, health."""
    cur = _ioreg_int(text, "InstantAmperage")
    if cur is None:
        cur = _ioreg_int(text, "Amperage")
    if cur is not None and cur >= 2 ** 63:
        cur -= 2 ** 64
    t = _ioreg_int(text, "Temperature")  # deci-Kelvin
    return {"batt_pct": _ioreg_int(text, "CurrentCapacity"), "batt_charging": _ioreg_yes(text, "IsCharging"),
            "batt_ext": _ioreg_yes(text, "ExternalConnected"), "batt_ma": cur, "batt_mv": _ioreg_int(text, "Voltage"),
            "batt_temp_c": None if t is None else round(t / 10.0 - 273.15, 2), "batt_cycles": _ioreg_int(text, "CycleCount"),
            "batt_max_mah": _ioreg_int(text, "AppleRawMaxCapacity"), "batt_design_mah": _ioreg_int(text, "DesignCapacity"),
            "batt_nominal_mah": _ioreg_int(text, "NominalChargeCapacity")}


def parse_disk(text):
    """`ioreg -rc IOBlockStorageDriver -k Statistics`: cumulative bytes of the internal disk = the driver with the most traffic
    (this Mac has one real driver and one idle one)."""
    best = None
    for m in re.finditer(r'"Statistics" = \{([^}]*)\}', text):
        r, w = (re.search(rf'"Bytes \({k}\)"=(\d+)', m.group(1)) for k in ("Read", "Write"))
        if r and w and (best is None or int(r.group(1)) + int(w.group(1)) > best[0]):
            best = (int(r.group(1)) + int(w.group(1)), int(r.group(1)), int(w.group(1)))
    return {"disk_read_b": best[1], "disk_write_b": best[2]} if best else {}


def parse_swap(text):
    m = re.search(r"used = ([\d.]+)M", text)
    return {"swap_used_mb": float(m.group(1))} if m else {}


def parse_pressure(text):
    m = re.search(r"thermalpressurelevel\s+(\d+)", text)
    return {"therm_pressure": int(m.group(1))} if m else {}


SLOW_SOURCES = [(("ioreg", "-rn", "AppleSmartBattery", "-w0"), parse_battery),
                (("ioreg", "-rc", "IOBlockStorageDriver", "-k", "Statistics", "-w0", "-d1"), parse_disk),
                (("sysctl", "vm.swapusage"), parse_swap),
                (("notifyutil", "-g", "com.apple.system.thermalpressurelevel"), parse_pressure)]


def read_slow():
    """The cheap read-only sources that change slowly (a few ms each); a source that fails is skipped."""
    out = {}
    for cmd, parse in SLOW_SOURCES:
        try:
            r = subprocess.run(list(cmd), capture_output=True, text=True, timeout=SH_TIMEOUT)
            if r.returncode == 0:
                out.update(parse(r.stdout))
        except Exception:
            pass
    return out


class SensorReader(threading.Thread):
    """Calls `fanpilotctl sensors --all --json` (about 2 s per call: it waits for the HID sensors) every `period` s
    in the background so a sample never waits for it."""

    def __init__(self, ctl, period):
        super().__init__(daemon=True)
        self.ctl, self.period = ctl, period
        self.latest, self.stamp, self.stop_ev, self.catalog = None, 0.0, threading.Event(), {}

    def run(self):
        while not self.stop_ev.is_set():
            began = time.time()
            try:
                self.latest = parse_sensors_all(self.ctl.json("sensors", "--all", "--json"))
                self.stamp = time.time()
                for c in self.latest["catalog"]:
                    self.catalog[c[0]] = c
            except Exception as e:
                log(f"sensor read failed: {e}")
            self.stop_ev.wait(max(0.1, self.period - (time.time() - began)))

    def stop(self):
        self.stop_ev.set()


class ObsSampler(Sampler):
    """Compare-mode sampler. Per tick: the app's snapshot file (hot set, chip, battery, SoC W: free), one
    `fanpilotctl status --json` (fan actual/target/mode/owner/fault + failsafe), the latest per-ID temperatures from the
    SensorReader thread, the power stream, and every `slow_every` ticks battery/disk/swap/thermal pressure."""

    def __init__(self, ctl, interval, t0, power, sensors, snapshot=None, slow_every=5):
        super().__init__(ctl, interval, t0, power)
        self.sensors, self.snapshot, self.slow_every = sensors, snapshot, slow_every
        self.slow, self.ticks, self.score_t0 = {}, 0, None

    def tick(self):
        began = time.time()
        row = {"t": round(began, 3), "elapsed": round(began - self.t0, 3)}
        if self.score_t0:
            row["scored_s"] = round(began - self.score_t0, 3)
        snap = read_snapshot(self.snapshot, now=began)
        sens = self.sensors.latest if self.sensors else None
        agg = {}
        if sens:
            agg = sens["agg"]
            row.update(sens["temps"])
            row.update({k: sens["temps"].get(col_name(k)) for k in ("TCMz", "TVMR", "TVMr")})
            row["raw_hotspot_max"] = sens["raw_hotspot_max"]
            row.update(room_c=sens["room"], sens_age_s=round(began - self.sensors.stamp, 1), gpu_max=sens["gpu_max"],
                       highestCPU=agg.get("highestCPU"), averageCPU=agg.get("averageCPU"),
                       TCMb=sens["temps"].get(col_name("TCMb")), TVD0=sens["temps"].get(col_name("TVD0")))
        row.update(snapshot_columns(snap))
        row["snap"] = int(bool(snap))
        row["hotset"] = (snap or {}).get("hotset") if snap and _num(snap.get("hotset")) else agg.get("failsafeHotSet")
        row["highest"] = (snap or {}).get("highest") if snap and _num(snap.get("highest")) else agg.get("highest")
        row["battery_max"] = (snap or {}).get("battery") if snap and _num(snap.get("battery")) else (sens or {}).get("battery_max")
        fans, fs = [], False
        try:
            fans, fs = parse_status(self.ctl.json("status", "--json"))
        except Exception as e:
            log(f"status read failed: {e}")
        if fans:
            held = {f.get("index"): f.get("held") for f in (snap or {}).get("fans") or []}
            rpms = [f["actualRPM"] for f in fans if _num(f.get("actualRPM"))]
            row.update(fan_rpms=";".join(f"{r:.0f}" for r in rpms), fan_rpm_mean=statistics.fmean(rpms) if rpms else None,
                       fan_pct_mean=mean([fan_pct(f) for f in fans]),
                       fan_targets=";".join(f"{f['targetRPM']:.0f}" if _num(f.get("targetRPM")) else "" for f in fans),
                       fan_modes=";".join(str(f.get("mode")) for f in fans),
                       fan_owned=";".join(str(int(bool(f.get("owned")))) for f in fans),
                       fan_guard=";".join(str(int(bool(held.get(f.get("index")) or f.get("guard") or f.get("parked")))) for f in fans),
                       fan_pending=";".join(str(int(bool(f.get("releasePending")))) for f in fans),
                       fan_fault=";".join(str(int(bool(f.get("fbad")))) for f in fans))
            self.verify(fans)
        row["failsafe"] = int(fs if fans else bool((snap or {}).get("failsafe")))
        self.check_heat(row.get("hotset"), failsafe=False)
        if self.track_failsafe:
            self.note_failsafe(bool(row["failsafe"]), began)
            if self.forbid_manual and fans:
                self.check_unheld(fans, bool(row["failsafe"]), began)
        p = self.power.get() if self.power else None
        if p:
            for k in ("soc", "cpu", "gpu", "ane", "dram", "system"):
                row[k] = p.get(k)
        elif snap and _num(snap.get("socW")):
            row["soc"] = snap["socW"]
        if self.ticks % self.slow_every == 0:
            self.slow = read_slow()
        self.ticks += 1
        row.update(self.slow)
        row.update(self.tag)
        return row

    def run(self):
        while not self.stop_ev.is_set():
            began = time.time()
            try:
                self.rows.append(self.tick())
            except Exception as e:
                log(f"sample failed: {e}")
            self.stop_ev.wait(max(0.0, self.interval - (time.time() - began)))


def stream_completion(url, model, prompt, n_predict, seed, timeout):
    """POST /completion with "stream": true (SSE). Returns send/first/last token times, the gaps between consecutive
    token chunks and llama-server's final timings (prompt_n, predicted_n, ...). Understands the OpenAI chunk shape too."""
    body = json.dumps({"model": model, "prompt": prompt, "n_predict": n_predict, "temperature": 0,
                       "seed": seed, "cache_prompt": False, "stream": True}).encode()
    req = urllib.request.Request(url.rstrip("/") + "/completion", data=body, headers={"Content-Type": "application/json"})
    sent = time.time()
    first = last = None
    gaps, tokens, timings = [], 0, None
    with urllib.request.urlopen(req, timeout=timeout) as r:
        for raw in r:
            line = raw.decode("utf-8", "replace").strip()
            if not line.startswith("data:"):
                continue
            payload = line[5:].strip()
            if payload == "[DONE]":
                break
            try:
                obj = json.loads(payload)
            except ValueError:
                continue
            if not isinstance(obj, dict):
                continue
            txt = obj.get("content")
            if txt is None and obj.get("choices"):
                txt = ((obj["choices"][0] or {}).get("delta") or {}).get("content")
            now = time.time()
            if txt:
                tokens += 1
                if first is None:
                    first = now
                else:
                    gaps.append(now - last)
                last = now
            if isinstance(obj.get("timings"), dict):
                timings = obj["timings"]
    return {"sent": sent, "first": first, "last": last, "end": time.time(), "gaps": gaps, "chunks": tokens, "timings": timings or {}}


def rest_for(seconds, deadline, stop, duty, d0):
    """Sleep in <=0.5 s slices; wake early on stop, the deadline or a duty change."""
    until = min(time.time() + seconds, deadline)
    while time.time() < until and not (stop and stop()) and duty() == d0:
        time.sleep(min(0.5, until - time.time()))


def run_load(args, t0, deadline, stop=None, duty=None, reqs=None, prompt=None):
    """Request loop (appends to `reqs` if given). `duty` (optional callable -> fraction in (0,1]) duty-cycles the load: after a request
    that took `busy` s the loop rests busy*(1-d)/d s. None or 1 means back-to-back requests."""
    prompt = prompt or build_prompt()
    reqs, fails = ([] if reqs is None else reqs), 0
    while time.time() < deadline and not (stop and stop()):
        start = time.time()
        rec = {"start": round(start, 3), "start_elapsed": round(start - t0, 3), "ok": 0}
        try:
            tm = post_completion(args.url, args.model, prompt, args.n_predict, args.seed,
                                 args.request_timeout)["timings"]
            rec.update(ok=1, prompt_n=tm.get("prompt_n"), prompt_tps=tm.get("prompt_per_second"),
                       predicted_n=tm.get("predicted_n"), predicted_tps=tm.get("predicted_per_second"))
            fails = 0
        except Exception as e:
            rec["error"] = str(e)[:200]
            fails += 1
            log(f"request failed ({fails}): {e}")
            if fails >= 5:
                rec["end"] = round(time.time(), 3)
                reqs.append(rec)
                raise RuntimeError("5 consecutive request failures; aborting")
            time.sleep(1)
        rec["end"] = round(time.time(), 3)
        reqs.append(rec)
        d = duty() if duty else 1.0
        if d < 1.0:
            rest_for((rec["end"] - start) * (1 - d) / d, deadline, stop, duty, d)
    return reqs


# ---------------------------------------------------------------- phases

def cooldown(ctl, args):
    """Wait (fans on auto) until chip highest < chip.start_below (and --start-temp) and the battery is
    below battery.resume_below. Returns the chip temperature."""
    ctl.auto()
    start = time.time()
    while True:
        try:
            t = read_temps(ctl)
            temp, batt = t.get("highest"), t.get("battery_max")
        except Exception as e:
            log(f"sensor read failed during cooldown: {e}")
            temp = batt = None
        waited = time.time() - start
        cfg = thermal_config()
        if (temp is not None and temp < min(args.start_temp, cfg["chip"]["start_below"])
                and (batt is None or batt < cfg["battery"]["resume_below"])):
            return temp
        if waited >= args.cooldown_max:
            log(f"cooldown timeout after {waited:.0f}s (chip {temp}, battery {batt}); continuing")
            return temp
        time.sleep(min(5, max(0.2, args.cooldown_max - waited)))


def prewarm(ctl, args):
    """Run the load until macOS spins the fans. On Apple Silicon an idle-stopped fan reads mode 3 and
    the FanPilot helper refuses to take it over in that state (it raced the firmware once), so a fixed
    level can only be applied once macOS has the fans spinning. Returns True when ready."""
    deadline = time.time() + args.prewarm_max
    while True:
        try:
            if all(f.get("mode") != 3 for f in read_fans(ctl)):
                return True
        except Exception as e:
            log(f"fan read failed during prewarm: {e}")
        if time.time() >= deadline:
            return False
        log("fans stopped by macOS (mode 3): warming up with load")
        run_load(args, time.time(), time.time() + 10)


def run_config(ctl, args, cfg):
    """Returns (start_temp, sampler, requests, t0, problem); problem is None for a valid run."""
    holder = power = sampler = None
    try:
        log(f"=== config {cfg}: cooldown")
        start_temp = cooldown(ctl, args)
        log(f"start chip: {start_temp}")
        if cfg != "auto":
            if not prewarm(ctl, args):
                raise RuntimeError(f"fans stayed stopped by macOS for {args.prewarm_max:.0f} s; cannot apply {cfg}%")
            holder = start_holder(ctl, cfg, args.duration + HOLD_MARGIN)
        power = PowerReader(ctl, args.sample_interval)
        power.start()
        t0 = time.time()
        sampler = Sampler(ctl, args.sample_interval, t0, power)
        sampler.set_expect(cfg, holder)
        sampler.start()
        log(f"=== config {cfg}: load for {args.duration:.0f}s")
        reqs = run_load(args, t0, t0 + args.duration, stop=lambda: sampler.problem)
        if sampler.problem:
            log(f"config {cfg} INVALID: {sampler.problem}")
        return start_temp, sampler, reqs, t0, sampler.problem
    finally:
        if sampler:
            sampler.stop_ev.set()
            sampler.join(10)
        if power:
            power.stop()
        stop_holder(holder)
        ctl.auto()


def write_csv(path, fields, rows):
    with open(path, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=fields, extrasaction="ignore")
        w.writeheader()
        for r in rows:
            w.writerow({k: ("" if r.get(k) is None else r.get(k)) for k in fields})


# ---------------------------------------------------------------- summary

def _clean(v):
    return [x for x in v if x is not None]


def med(v):
    v = _clean(v)
    return statistics.median(v) if v else None


def mean(v):
    v = _clean(v)
    return statistics.fmean(v) if v else None


def mx(v):
    v = _clean(v)
    return max(v) if v else None


def summarize_config(start_temp, rows, reqs, t0, args):
    end = t0 + args.duration
    eq_lo = end - args.eq_window
    ok = [r for r in reqs if r.get("ok")]
    cold = [r for r in ok if r["start"] - t0 < args.cold_window]
    eq = [r for r in ok if r["start"] >= eq_lo]  # requests that began inside the equilibrium window
    eqrows = [r for r in rows if r["t"] >= eq_lo]
    s = {"start_temp": start_temp, "requests": len(reqs), "requests_ok": len(ok),
         "cold_gen_tps": med([r["predicted_tps"] for r in cold]),
         "cold_prompt_tps": med([r["prompt_tps"] for r in cold]),
         "eq_gen_tps": med([r["predicted_tps"] for r in eq]),
         "eq_prompt_tps": med([r["prompt_tps"] for r in eq]),
         "eq_requests": len(eq)}
    for key, col in (("hotset", "hotset"), ("gpu", "gpu_max"), ("cpu", "highestCPU"), ("battery", "battery_max")):
        vals = [r.get(col) for r in eqrows]
        s[f"{key}_mean"], s[f"{key}_max"] = mean(vals), mx(vals)
    for key in ("TCMb", "TVD0"):
        vals = [r.get(key) for r in eqrows]
        s[f"{key}_mean"], s[f"{key}_max"] = mean(vals), mx(vals)
    s["hotset_ge100"] = sum(1 for r in eqrows if (r.get("hotset") or 0) >= 100)
    s["eq_samples"] = len(eqrows)
    s["fan_rpm_mean"] = mean([r.get("fan_rpm_mean") for r in eqrows])
    s["fan_pct_mean"] = mean([r.get("fan_pct_mean") for r in eqrows])
    s["soc_w_mean"] = mean([r.get("soc") for r in eqrows])
    s["system_w_mean"] = mean([r.get("system") for r in eqrows])
    # tokens per joule: gen tokens of requests inside the window / (mean SoC W * window length)
    toks = sum(r["predicted_n"] or 0 for r in eq)
    joules = s["soc_w_mean"] * args.eq_window if s["soc_w_mean"] is not None else 0
    s["tokens_per_joule"] = toks / joules if joules > 0 and toks else None
    return s




def thermal_verdict(rows, temp_key, batt_key, level_key):
    """Main goal: the lowest fixed fan level that keeps the chip (hot set) at or below the shared target
    and the battery at or below battery.slow_from. rows: dicts with a numeric level. None if none does."""
    target = thermal_limits()[0]
    BATTERY_LIMIT_C = thermal_config()["battery"]["slow_from"]
    ok = sorted(int(r[level_key]) for r in rows
                if _num(r.get(temp_key)) and r[temp_key] <= target
                and (not _num(r.get(batt_key)) or r[batt_key] <= BATTERY_LIMIT_C))
    return {"target_c": target, "battery_limit_c": BATTERY_LIMIT_C, "lowest_safe_level": ok[0] if ok else None}


def compute_verdict(results):
    """Lowest fixed fan level whose equilibrium gen t/s is within 2 % / 5 % of the best valid config."""
    valid = {c: s for c, s in results.items() if s.get("valid", True) and s.get("eq_gen_tps")}
    v = {"best_config": None, "best_gen_tps": None, "within_2pct": None, "within_5pct": None,
         "auto_fan_pct_mean": None, "auto_valid": "auto" in valid}
    if "auto" in valid:
        v["auto_fan_pct_mean"] = valid["auto"].get("fan_pct_mean")
    if not valid:
        return v
    best = max(valid, key=lambda c: valid[c]["eq_gen_tps"])
    v["best_config"], v["best_gen_tps"] = best, valid[best]["eq_gen_tps"]
    for tol in (2, 5):
        ok = [c for c in valid if valid[c]["eq_gen_tps"] >= v["best_gen_tps"] * (1 - tol / 100.0)]
        fixed = sorted(int(c) for c in ok if c != "auto")
        v[f"within_{tol}pct"] = str(fixed[0]) if fixed else ("auto" if ok else None)
    return v


def write_summary(outdir, results, args):
    base = results.get("auto", {}).get("eq_gen_tps") if results.get("auto", {}).get("valid", True) else None
    for s in results.values():
        s["eq_gen_vs_auto_pct"] = (100.0 * s["eq_gen_tps"] / base) if base and s.get("eq_gen_tps") else None
    verdict = compute_verdict(results)
    verdict["thermal"] = thermal_verdict(
        [dict(s, level=c) for c, s in results.items() if c != "auto" and s.get("valid", True)],
        "hotset_mean", "battery_max", "level")
    meta = {"model": args.model, "url": args.url, "duration": args.duration, "n_predict": args.n_predict,
            "cold_window": args.cold_window, "eq_window": args.eq_window}
    (outdir / "summary.json").write_text(json.dumps({"meta": meta, "configs": results, "verdict": verdict}, indent=2))
    cols = [("start C", "start_temp", 1), ("cold gen t/s", "cold_gen_tps", 2),
            ("cold prompt t/s", "cold_prompt_tps", 1),
            ("eq gen t/s", "eq_gen_tps", 2), ("eq prompt t/s", "eq_prompt_tps", 1),
            ("eq gen vs auto %", "eq_gen_vs_auto_pct", 1),
            ("hotset mean", "hotset_mean", 1), ("hotset max", "hotset_max", 1), ("hotset>=100 samples", "hotset_ge100", 0),
            ("TCMb mean", "TCMb_mean", 1), ("TCMb max", "TCMb_max", 1),
            ("TVD0 mean", "TVD0_mean", 1), ("TVD0 max", "TVD0_max", 1),
            ("GPU mean", "gpu_mean", 1), ("GPU max", "gpu_max", 1),
            ("CPU mean", "cpu_mean", 1), ("CPU max", "cpu_max", 1),
            ("batt mean", "battery_mean", 1), ("batt max", "battery_max", 1),
            ("fan %", "fan_pct_mean", 0), ("fan RPM", "fan_rpm_mean", 0),
            ("SoC W", "soc_w_mean", 1), ("system W", "system_w_mean", 1),
            ("tok/J", "tokens_per_joule", 3)]
    lines = ["# FanPilot benchmark summary", "",
             f"Model `{args.model}`, load {args.duration:.0f}s per config, n_predict {args.n_predict}. "
             f"Cold = first {args.cold_window:.0f}s; equilibrium = last {args.eq_window:.0f}s "
             f"(temperatures, RPM and power are means/max over the equilibrium window; "
             f"`fan %` is the mean position in the min..max RPM range).", "",
             "| config | " + " | ".join(c[0] for c in cols) + " |",
             "|---|" + "---|" * len(cols)]
    for cfg, s in results.items():
        label = cfg if s.get("valid", True) else f"{cfg} INVALID"
        lines.append(f"| {label} | " + " | ".join(fmt(s.get(k), nd) for _, k, nd in cols) + " |")
    bad = [(c, s.get("invalid_reason")) for c, s in results.items() if not s.get("valid", True)]
    if bad:
        lines += ["", "Invalid configs (excluded from the verdict):"] + [f"- {c}: {r}" for c, r in bad]
    th = verdict["thermal"]
    lines += ["", "## Verdict", "",
              f"- Main goal (keep it cool): lowest fan level holding the hot set <= {th['target_c']:.0f} C and the "
              f"battery <= {th['battery_limit_c']:.0f} C at this load: "
              + (f"**{th['lowest_safe_level']} %**." if th["lowest_safe_level"] is not None
                 else "**none**: even the highest level tested runs hotter; jobs must back off (thermal.json).")]
    if verdict["best_config"] is None:
        lines.append("No valid config with throughput data.")
    else:
        lines += [f"- Best equilibrium generation speed: `{verdict['best_config']}` at {verdict['best_gen_tps']:.2f} t/s.",
                  f"- Lowest fan level within 2 % of the best: {_lvl(verdict['within_2pct'])}",
                  f"- Lowest fan level within 5 % of the best: {_lvl(verdict['within_5pct'])}"]
    if verdict["auto_fan_pct_mean"] is not None:
        lines.append(f"- `auto` mean fan level for comparison: {verdict['auto_fan_pct_mean']:.0f} %.")
    (outdir / "summary.md").write_text("\n".join(lines) + "\n")


def _lvl(x):
    return "n/a" if x is None else ("`auto` only (no fixed level qualifies)" if x == "auto" else f"{x} %")


# ---------------------------------------------------------------- main flow

def parse_configs(text):
    out = []
    for c in text.split(","):
        c = c.strip().lower().rstrip("%")
        if c == "auto":
            out.append("auto")
        elif c.isdigit() and MIN_FIXED_PCT <= int(c) <= 100:
            out.append(str(int(c)))
        else:
            raise SystemExit(f"bad config '{c}' (use auto or {MIN_FIXED_PCT}-100; lower fixed levels are refused "
                             f"because minutes of full load at minimum fan speed are not safe)")
    return out


def fmt_dur(s):
    return f"{int(s // 3600)}h{int(s % 3600 // 60):02d}m" if s >= 3600 else f"{int(s // 60)}m{int(s % 60):02d}s"


def print_plan(args, configs):
    n = len(configs)
    lo = n * (args.duration + 10)
    hi = n * (args.cooldown_max + args.duration + 10)
    print(f"Plan: model={args.model} url={args.url} ctl={args.ctl}")
    for i, c in enumerate(configs, 1):
        how = "fans on auto" if c == "auto" else f"fanpilotctl set all {c}% --hold {int(args.duration + HOLD_MARGIN)}"
        print(f"  {i}. {c:>4}: cooldown to chip < {min(args.start_temp, thermal_config()["chip"]["start_below"]):g} C, battery < {thermal_config()["battery"]["resume_below"]:g} C (max {args.cooldown_max:.0f}s), "
              f"then {args.duration:.0f}s load ({how})")
    print(f"Requests: POST /completion n_predict={args.n_predict} temperature=0 seed={args.seed} cache_prompt=false")
    print(f"Sampling every {args.sample_interval:g}s; cold window {args.cold_window:.0f}s, "
          f"equilibrium window {args.eq_window:.0f}s")
    print(f"Estimated wall time: {fmt_dur(lo)} (all cooldowns instant) to {fmt_dur(hi)} (every cooldown times out)")
    print(f"Output: {args.out}")


def run_all(args):
    configs = parse_configs(args.configs)
    ctl = Ctl(args.ctl)
    check_not_held(ctl)
    outdir = Path(args.out)
    outdir.mkdir(parents=True, exist_ok=True)

    def on_signal(signum, _frame):
        raise KeyboardInterrupt(f"signal {signum}")
    signal.signal(signal.SIGTERM, on_signal)

    results = {}
    try:
        for cfg in configs:
            start_temp, sampler, reqs, t0, problem = run_config(ctl, args, cfg)
            write_csv(outdir / f"samples-{cfg}.csv", SAMPLE_FIELDS, sampler.rows)
            write_csv(outdir / f"requests-{cfg}.csv", REQUEST_FIELDS, reqs)
            results[cfg] = summarize_config(start_temp, sampler.rows, reqs, t0, args)
            results[cfg]["valid"] = problem is None
            results[cfg]["invalid_reason"] = problem
            write_summary(outdir, results, args)
            log(f"config {cfg} done: eq gen {fmt(results[cfg]['eq_gen_tps'], 2)} t/s"
                + ("" if problem is None else " (INVALID)"))
    except KeyboardInterrupt:
        log("interrupted; fans restored to auto")
    finally:
        ctl.auto()
        if results:
            write_summary(outdir, results, args)
    log(f"results in {outdir}")
    return results


# ---------------------------------------------------------------- calibration

CAL_FIELDS = ["level", "valid", "note", "settle_s", "soc_w", "temp_max_c", "cpu_c", "gpu_c", "hotset_c",
              "battery_c", "fan_rpm", "fan_pct"]


def filtered_max(row):
    v = [row.get("highestCPU"), row.get("gpu_max")]
    v = [x for x in v if x is not None]
    return max(v) if v else None


def is_steady(rows, now, window, tol):
    """True when the filtered max temperature changed by less than `tol` C over the last `window` seconds."""
    w = [(r["t"], filtered_max(r)) for r in rows if r["t"] >= now - window and filtered_max(r) is not None]
    if len(w) < 3 or w[-1][0] - w[0][0] < window * 0.6:
        return False
    k = max(1, len(w) // 6)
    return abs(statistics.fmean(x for _, x in w[-k:]) - statistics.fmean(x for _, x in w[:k])) < tol


def calibrate_row(level, rows, now, window, settle, valid, note):
    w = [r for r in rows if r["t"] >= now - window]
    return {"level": int(level), "valid": int(valid), "note": note, "settle_s": round(settle),
            "soc_w": mean([r.get("soc") for r in w]), "temp_max_c": mean([filtered_max(r) for r in w]),
            "cpu_c": mean([r.get("highestCPU") for r in w]), "gpu_c": mean([r.get("gpu_max") for r in w]),
            "hotset_c": mean([r.get("hotset") for r in w]), "fan_rpm": mean([r.get("fan_rpm_mean") for r in w]),
            "battery_c": mean([r.get("battery_max") for r in w]),
            "fan_pct": mean([r.get("fan_pct_mean") for r in w])}


def write_calibration(outdir, table, args):
    write_csv(outdir / "calibration.csv", CAL_FIELDS, table)
    cols = [("fan %", "level", 0), ("steady SoC W", "soc_w", 1), ("temp max C", "temp_max_c", 1), ("CPU C", "cpu_c", 1),
            ("GPU C", "gpu_c", 1), ("hot set C", "hotset_c", 1), ("battery C", "battery_c", 1),
            ("fan RPM", "fan_rpm", 0), ("settle s", "settle_s", 0)]
    lines = ["# FanPilot fan calibration", "",
             f"Steady load ({args.model}), each level held until the filtered temperature max (highest CPU, GPU max) "
             f"changed by < {args.cal_tol:g} C over {args.cal_window:.0f}s, at most {args.cal_max:.0f}s. "
             "Values are means over the last window; `note` says whether the level settled.", "",
             "| " + " | ".join(c[0] for c in cols) + " | note |", "|" + "---|" * (len(cols) + 1)]
    for r in table:
        lines.append("| " + " | ".join(fmt(r.get(k), nd) for _, k, nd in cols) + f" | {r['note']} |")
    th = thermal_verdict([r for r in table if r.get("valid")], "hotset_c", "battery_c", "level")
    lines += ["", f"Lowest fan level holding the hot set <= {th['target_c']:.0f} C and the battery <= "
              f"{th['battery_limit_c']:.0f} C at this load: "
              + (f"**{th['lowest_safe_level']} %**" if th["lowest_safe_level"] is not None else "**none** (jobs must back off)")]
    (outdir / "calibration.md").write_text("\n".join(lines) + "\n")


def parse_levels(text):
    out = []
    for c in text.split(","):
        c = c.strip().rstrip("%")
        if not (c.isdigit() and MIN_FIXED_PCT <= int(c) <= 100):
            raise SystemExit(f"bad calibration level '{c}' (use {MIN_FIXED_PCT}-100)")
        out.append(str(int(c)))
    return out


def run_calibrate(args):
    levels = parse_levels(args.cal_levels)
    ctl = Ctl(args.ctl)
    check_not_held(ctl)
    outdir = Path(args.out)
    outdir.mkdir(parents=True, exist_ok=True)

    def on_signal(signum, _frame):
        raise KeyboardInterrupt(f"signal {signum}")
    signal.signal(signal.SIGTERM, on_signal)

    table, holder, power, sampler, load = [], None, None, None, None
    stop_ev, reqs, load_err = threading.Event(), [], []
    t0 = time.time()

    def load_main():
        try:
            reqs.extend(run_load(args, t0, t0 + 24 * 3600, stop=stop_ev.is_set))
        except Exception as e:
            load_err.append(str(e))
    try:
        ctl.auto()
        power = PowerReader(ctl, args.sample_interval)
        power.start()
        sampler = Sampler(ctl, args.sample_interval, t0, power)
        sampler.start()
        load = threading.Thread(target=load_main, daemon=True)
        load.start()
        # The load is already running; wait for macOS to spin idle-stopped fans (mode 3) first.
        deadline = time.time() + args.prewarm_max
        while not all(f.get("mode") != 3 for f in read_fans(ctl)):
            if time.time() >= deadline:
                raise RuntimeError(f"fans stayed stopped by macOS for {args.prewarm_max:.0f} s")
            time.sleep(2)
        for lvl in levels:
          for attempt in range(1, CAL_ATTEMPTS + 1):
            # A failsafe trip (fans forced to max) invalidates the level; wait it out and redo the level.
            wait_failsafe_clear(ctl)
            stop_holder(holder)
            holder = start_holder(ctl, lvl, args.cal_max + HOLD_MARGIN)
            sampler.set_expect(lvl, holder)
            began = time.time()
            log(f"=== calibrate {lvl}%: waiting for steady temperature (max {args.cal_max:.0f}s)")
            valid, note = True, "settled"
            while True:
                time.sleep(min(1.0, args.sample_interval))
                now = time.time()
                if sampler.problem:
                    valid, note = False, f"INVALID: {sampler.problem}"
                    break
                if load_err:
                    raise RuntimeError(load_err[0])
                if now - began >= args.cal_max:
                    note = "max time reached, not settled"
                    break
                if now - began >= args.cal_window and is_steady(sampler.rows, now, args.cal_window, args.cal_tol):
                    break
            if valid or attempt == CAL_ATTEMPTS:
                break
            log(f"{lvl}%: {note}; retrying ({attempt}/{CAL_ATTEMPTS})")
          row = calibrate_row(lvl, sampler.rows, time.time(), args.cal_window, time.time() - began, valid, note)
          table.append(row)
          log(f"{lvl}%: {fmt(row['soc_w'])} W, {fmt(row['temp_max_c'])} C, {fmt(row['fan_rpm'], 0)} RPM ({note})")
          write_calibration(outdir, table, args)
    except KeyboardInterrupt:
        log("interrupted; fans restored to auto")
    finally:
        stop_ev.set()
        if sampler:
            sampler.stop_ev.set()
            sampler.join(10)
        if power:
            power.stop()
        stop_holder(holder)
        ctl.auto()
        if load:
            load.join(30)
        if sampler:
            write_csv(outdir / "samples-calibrate.csv", SAMPLE_FIELDS, sampler.rows)
        write_csv(outdir / "requests-calibrate.csv", REQUEST_FIELDS, reqs)
        if table:
            write_calibration(outdir, table, args)
    log(f"results in {outdir}")
    return table


# ---------------------------------------------------------------- thermal map

MAP_FIELDS = ["fan_pct", "duty_pct", "status", "settle_s", "soc_w", "hotset_c", "highest_c", "gpu_c", "cpu_c",
              "battery_c", "fan_rpm", "tok_s"]
MAP_SMOOTH_S = 10.0  # the early-stop check uses the hot-set mean over this many seconds


def parse_pcts(text, what, lo, descending):
    out = []
    for c in text.split(","):
        c = c.strip().rstrip("%")
        if not (c.isdigit() and lo <= int(c) <= 100):
            raise SystemExit(f"bad {what} '{c}' (use {lo}-100)")
        out.append(int(c))
    return sorted(set(out), reverse=descending)


def read_ambient(ctl):
    """Room-temperature proxy: mean of the palm-rest sensors (fans auto, machine idle)."""
    try:
        v = [s["celsius"] for s in ctl.json("sensors", "--json").get("sensors", [])
             if s.get("area") == "palmRest" and s.get("valid") and _num(s.get("celsius"))]
        return mean(v)
    except Exception as e:
        log(f"ambient read failed: {e}")
        return None


def map_row(fan, duty, status, rows, reqs, began, now, window):
    w = [r for r in rows if r["t"] >= max(began, now - window)]
    tps = [r["predicted_tps"] for r in list(reqs) if r.get("ok") and r["end"] >= now - window]
    return {"fan_pct": fan, "duty_pct": duty, "status": status, "settle_s": round(now - began),
            "soc_w": mean([r.get("soc") for r in w]), "hotset_c": mean([r.get("hotset") for r in w]),
            "highest_c": mean([filtered_max(r) for r in w]), "gpu_c": mean([r.get("gpu_max") for r in w]),
            "cpu_c": mean([r.get("highestCPU") for r in w]), "battery_c": mean([r.get("battery_max") for r in w]),
            "fan_rpm": mean([r.get("fan_rpm_mean") for r in w]), "tok_s": mean(tps)}


MAP_START_C = 75.0     # each fan level starts from below this hot set
MAP_PAUSE_DUTY = 0.02  # "paused" load while cooling down (wakes on the next duty change)
MAP_COOL_MAX_S = 300
MAP_GRACE_S = 20.0     # a failsafe trip this early in a cell is carried-in heat: retry the cell


def mean_steady(rows, now, window, tol):
    """Duty-cycled load: steady when the hot-set mean of the last window is within tol of the one before."""
    def wmean(lo, hi):
        v = [r["hotset"] for r in rows if lo <= r.get("t", 0) < hi and _num(r.get("hotset"))]
        return statistics.fmean(v) if len(v) >= 3 else None
    a, b = wmean(now - 2 * window, now - window), wmean(now - window, now + 1)
    return a is not None and b is not None and abs(b - a) < tol


def fit_fans(table):
    """Per fan level (>=2 settled/over rows with distinct watts): hotset_c = a + R * soc_w."""
    fits = {}
    for fan in sorted({r["fan_pct"] for r in table}):
        pts = [(r["soc_w"], r["hotset_c"], r["tok_s"]) for r in table if r["fan_pct"] == fan
               and r["status"] in ("settled", "not settled", "over") and r["soc_w"] is not None and r["hotset_c"] is not None]
        xs, ys = [p[0] for p in pts], [p[1] for p in pts]
        if len(pts) < 2 or max(xs) - min(xs) < 1e-6:
            continue
        mx_, my_ = statistics.fmean(xs), statistics.fmean(ys)
        R = sum((x - mx_) * (y - my_) for x, y in zip(xs, ys)) / sum((x - mx_) ** 2 for x in xs)
        fits[fan] = {"a": my_ - R * mx_, "R": R, "n": len(pts),
                     "tok": sorted((p[0], p[2]) for p in pts if p[2] is not None)}
    return fits


def interp(pts, x):
    for (x0, y0), (x1, y1) in zip(pts, pts[1:]):
        if x0 <= x <= x1 and x1 > x0:
            return y0 + (y1 - y0) * (x - x0) / (x1 - x0)
    return None


def map_curve(table, fits, target, margin):
    """Fan curve points [(tempC, percent)]: per duty (mean watts over fan levels) the lowest fan level
    predicted to stay <= target - margin, else 100 %; sorted by temperature, percent non-decreasing."""
    usable = {f: fit for f, fit in fits.items() if fit["R"] > 0}
    if not usable:
        return []
    pts = []
    for duty in sorted({r["duty_pct"] for r in table}):
        w = mean([r["soc_w"] for r in table if r["duty_pct"] == duty])
        if w is None:
            continue
        pred = {f: fit["a"] + fit["R"] * w for f, fit in usable.items()}
        ok = [f for f in sorted(pred) if pred[f] <= target - margin]
        fan = ok[0] if ok else max(pred)
        pts.append([pred[fan], 100 if not ok else fan])
    pts.sort()
    pct = 0
    for p in pts:
        pct = p[1] = max(pct, p[1])
    pts = [p for p in pts if p[0] < target]
    return [(round(t, 1), int(p)) for t, p in pts] + [(round(target, 1), 100)]


def write_map(outdir, table, ambient, args):
    write_csv(outdir / "map.csv", MAP_FIELDS, table)
    T, margin = args.map_target, args.map_margin
    fits = fit_fans(table)
    curve = map_curve(table, fits, T, margin)
    cols = [("fan %", "fan_pct", 0), ("duty %", "duty_pct", 0), ("status", "status", None), ("settle s", "settle_s", 0),
            ("SoC W", "soc_w", 1), ("hot set C", "hotset_c", 1), ("highest C", "highest_c", 1), ("GPU C", "gpu_c", 1),
            ("CPU C", "cpu_c", 1), ("battery C", "battery_c", 1), ("fan RPM", "fan_rpm", 0), ("tok/s", "tok_s", 2)]
    lines = ["# FanPilot thermal map", "",
             f"Model `{args.model}`. Ambient proxy (palm-rest sensors at idle, fans auto): {fmt(ambient)} C. "
             "Results shift about +1 C per +1 C of room temperature.", "",
             f"Load is duty-cycled (rest = busy*(1-d)/d); each cell runs until the filtered temperature max changed "
             f"< {args.cal_tol:g} C over {args.cal_window:.0f}s (max {args.cal_max:.0f}s) or the hot set "
             f"(mean of last {MAP_SMOOTH_S:.0f}s) reached {args.map_abort:g} C (`over`: valid, remaining higher "
             "duties at that fan level skipped). Values are means over the last window.", "",
             "| " + " | ".join(c[0] for c in cols) + " |", "|" + "---|" * len(cols)]
    for r in table:
        lines.append("| " + " | ".join(str(r[k]) if nd is None else fmt(r.get(k), nd) for _, k, nd in cols) + " |")
    budget = None
    if fits:
        lines += ["", f"## Model: hot set = a + R * SoC W (target {T:g} C)", "",
                  "| fan % | rows | R C/W | a C | max W at target | tok/s there |", "|---|---|---|---|---|---|"]
        for fan in sorted(fits, reverse=True):
            f = fits[fan]
            wmax = (T - f["a"]) / f["R"] if f["R"] > 0 else None
            tok = interp(f["tok"], wmax) if wmax is not None else None
            lines.append(f"| {fan} | {f['n']} | {fmt(f['R'], 2)} | {fmt(f['a'])} | {fmt(wmax)} | {fmt(tok, 2)} |")
            if fan == max(fits) and wmax is not None:
                budget = (fan, wmax)
    if curve:
        lines += ["", f"## Recommended curve (margin {margin:g} C below {T:g} C)", "",
                  "FanPilot curve points:", "", "| tempC | percent |", "|---|---|"]
        lines += [f"| {t:g} | {p} |" for t, p in curve]
        (outdir / "map-curve.json").write_text(json.dumps(
            {"points": [{"tempC": t, "percent": p} for t, p in curve], "source": "highest", "target_c": T,
             "ambient_c": ambient}, indent=2))
    if budget:
        lines += ["", f"Watts budget to hold {T:g} C at {budget[0]} % fan: **{budget[1]:.1f} W** SoC."]
    (outdir / "map.md").write_text("\n".join(lines) + "\n")
    return fits, curve, budget


def run_map(args):
    fans = parse_pcts(args.map_fans, "map fan level", MIN_FIXED_PCT, True)
    duties = parse_pcts(args.map_duties, "map duty", 1, False)
    ctl = Ctl(args.ctl)
    check_not_held(ctl)
    outdir = Path(args.out)
    outdir.mkdir(parents=True, exist_ok=True)

    def on_signal(signum, _frame):
        raise KeyboardInterrupt(f"signal {signum}")
    signal.signal(signal.SIGTERM, on_signal)

    table, holder, power, sampler, load, cur_fan = [], None, None, None, None, None
    stop_ev, reqs, load_err, duty = threading.Event(), [], [], [1.0]
    ambient = None
    t0 = time.time()

    def load_main():
        try:
            run_load(args, t0, t0 + 24 * 3600, stop=stop_ev.is_set, duty=lambda: duty[0], reqs=reqs)
        except Exception as e:
            load_err.append(str(e))

    def hot_now(began):
        v = [(r["t"], r.get("hotset")) for r in sampler.rows
             if r["t"] >= max(began, time.time() - MAP_SMOOTH_S) and r.get("hotset") is not None]
        # needs 3 samples spanning at least half the smoothing window (shorter only for tiny test windows)
        ok = len(v) >= 3 and v[-1][0] - v[0][0] >= min(MAP_SMOOTH_S, args.cal_window) / 2
        return statistics.fmean(x for _, x in v) if ok else None
    try:
        ctl.auto()
        ambient = read_ambient(ctl)
        log(f"ambient proxy (palm rest): {fmt(ambient)} C")
        power = PowerReader(ctl, args.sample_interval)
        power.start()
        sampler = Sampler(ctl, args.sample_interval, t0, power)
        sampler.start()
        load = threading.Thread(target=load_main, daemon=True)
        load.start()
        # The load is already running; wait for macOS to spin idle-stopped fans (mode 3) first.
        deadline = time.time() + args.prewarm_max
        while not all(f.get("mode") != 3 for f in read_fans(ctl)):
            if time.time() >= deadline:
                raise RuntimeError(f"fans stayed stopped by macOS for {args.prewarm_max:.0f} s")
            time.sleep(2)
        # Warm up with the fans at the highest level: the warm-up runs at full load.
        wait_failsafe_clear(ctl)
        holder = start_holder(ctl, max(fans), 900 + HOLD_MARGIN)
        # The first request also loads the model (minutes for a large one): no cell may include that.
        warm_deadline = time.time() + 900
        while not any(r.get("ok") for r in reqs):
            if load_err:
                raise RuntimeError(load_err[0])
            if time.time() >= warm_deadline:
                raise RuntimeError("no request completed within 900 s (model load?)")
            time.sleep(2)
        log("model warm; starting the grid")

        def cool_down(fan_pct):
            """Pause the load with the fans at this level until the hot set is below MAP_START_C."""
            nonlocal holder, cur_fan
            duty[0] = MAP_PAUSE_DUTY
            wait_failsafe_clear(ctl)
            stop_holder(holder)
            holder = start_holder(ctl, max(fans), MAP_COOL_MAX_S + HOLD_MARGIN)
            cur_fan = None
            deadline = time.time() + MAP_COOL_MAX_S
            while (read_temps(ctl).get("hotset") or 0) > MAP_START_C and time.time() < deadline:
                time.sleep(2)
            stop_holder(holder)
            holder = start_holder(ctl, fan_pct, len(duties) * args.cal_max + HOLD_MARGIN)
            cur_fan = fan_pct

        for fan in fans:
            cool_down(fan)
            for d in duties:
                for attempt in range(1, CAL_ATTEMPTS + 1):
                    wait_failsafe_clear(ctl)
                    if cur_fan != fan or attempt > 1 or holder is None or holder.poll() is not None:
                        if attempt > 1:
                            cool_down(fan)
                        else:
                            stop_holder(holder)
                            holder = start_holder(ctl, fan, len(duties) * args.cal_max + HOLD_MARGIN)
                            cur_fan = fan
                    sampler.set_expect(str(fan), holder)
                    duty[0] = d / 100.0
                    began, last_fs = time.time(), time.time()
                    log(f"=== map fan {fan}% duty {d}%: waiting for steady temperature (max {args.cal_max:.0f}s)")
                    status = "settled"
                    while True:
                        time.sleep(min(1.0, args.sample_interval))
                        now = time.time()
                        if load_err:
                            raise RuntimeError(load_err[0])
                        early = now - began < MAP_GRACE_S   # heat carried in from before this cell
                        if sampler.problem:
                            status = "over" if failsafe_active(ctl) and not early else "invalid"
                            break
                        if now - last_fs >= 5:
                            last_fs = now
                            if failsafe_active(ctl):
                                status = "invalid" if early else "over"
                                break
                        hot = hot_now(began)
                        if hot is not None and hot >= args.map_abort:
                            status = "over"
                            break
                        if now - began >= args.cal_max:
                            status = "not settled"
                            break
                        if now - began >= 2 * args.cal_window and mean_steady(sampler.rows, now, args.cal_window, args.cal_tol):
                            break
                    if status != "invalid" or attempt == CAL_ATTEMPTS:
                        break
                    log(f"fan {fan}% duty {d}%: INVALID: {sampler.problem}; retrying ({attempt}/{CAL_ATTEMPTS})")
                row = map_row(fan, d, status, sampler.rows, reqs, began, time.time(), args.cal_window)
                table.append(row)
                log(f"fan {fan}% duty {d}%: {status}, {fmt(row['soc_w'])} W, hot set {fmt(row['hotset_c'])} C, "
                    f"{fmt(row['tok_s'], 2)} tok/s")
                write_map(outdir, table, ambient, args)
                if status == "over":
                    log(f"fan {fan}%: limit reached at duty {d}%; skipping higher duties")
                    break
    except KeyboardInterrupt:
        log("interrupted; fans restored to auto")
    finally:
        stop_ev.set()
        if sampler:
            sampler.stop_ev.set()
            sampler.join(10)
        if power:
            power.stop()
        stop_holder(holder)
        ctl.auto()
        if load:
            load.join(30)
        if sampler:
            write_csv(outdir / "samples-map.csv", SAMPLE_FIELDS, sampler.rows)
        write_csv(outdir / "requests-map.csv", REQUEST_FIELDS, reqs)
        if table:
            fits, curve, budget = write_map(outdir, table, ambient, args)
            if curve:
                print("Recommended curve (tempC -> percent): " + ", ".join(f"{t:g}C:{p}%" for t, p in curve))
            if budget:
                print(f"Watts budget to hold {args.map_target:g} C at {budget[0]} % fan: {budget[1]:.1f} W SoC")
    log(f"results in {outdir}")
    return table


# ---------------------------------------------------------------- policy comparison (--compare)

APP_DOMAIN = "com.fanpilot.app"
SETTINGS_KEY = "fanpilot.settings.v1"  # Constants.settingsDefaultsKey: JSON bytes of AppSettings
CHIP_LIMIT_C = 80.0
COMPARE_BATT_C = 33.0  # battery longevity goal for --compare (BATT_LIMIT_C above is the older 35 C verdict limit)
# (phase, minutes at --compare-minutes 40, kind); lengths scale with --compare-minutes. The band phase is last so the
# machine arrives warm and has the longest uninterrupted stretch (8 min at full length, 6 min at --compare-minutes 30).
COMPARE_PHASES = [("cold", 2, "cold"), ("prefill", 2, "prefill"), ("chat", 10, "chat"), ("idle", 5, "idle"),
                  ("burst", 3, "burst"), ("sustained", 10, "duty"), ("band", 8, "band")]
COMPARE_BASE_MIN = sum(p[1] for p in COMPARE_PHASES)
PAUSE_FLOOR = 1.0       # pause scale for short runs: 1 = pauses never shrink (requests do not either; a short run just has fewer of them)
SUSTAINED_DUTY = 0.42   # sustained phase: planned busy fraction
BAND_DUTY = 0.5         # band phase: planned busy fraction (poodle draws ~35 W busy, ~3 W idle: about 19 W SoC on average)
DUTY_WINDOW_S = 60.0    # --max-duty is checked over this rolling window (when the schedule is planned)
BAND_LO_C, BAND_HI_C = 72.0, 82.0   # the band the band phase should hold the chip in
HOLD_LO_C, HOLD_HI_C = 75.0, 80.0   # FanPilot's aim: ~75 C, "danger" full speed from 78 C and rising
# estimates for the dry-run plan only (4B-class model); a real run measures them in the warm-up
REQ_EST_S = {"short": 3.0, "medium": 9.0, "load": 15.0, "prefill": 12.0}
EST_IDLE_W, EST_BUSY_W = 3.0, 35.0
PHASE_NAMES = [p[0] for p in COMPARE_PHASES]
NON_SCORED = ("match", "")
DEFAULT_MARGINS = {"failsafe_trips_max": 0, "throughput_loss_pct_max": 3.0,
                   "chip_degmin_over_80_diff_max": 0.0, "batt_peak_diff_max_c": 0.5}


def req_kinds(args):
    """request kind -> (prompt chars, n_predict)"""
    return {"short": (400, 128), "medium": (3000, 384), "load": (6500, args.n_predict), "prefill": (args.prefill_chars, 32)}


STR_COLS = {"fan_rpms", "fan_targets", "fan_modes", "fan_owned", "fan_guard", "fan_pending", "fan_fault", "arm", "phase",
            "error", "status", "kind", "fp_driver", "fp_mode", "fp_failsafe_sensor"}
BASE_SAMPLE_FIELDS = [
    "t", "elapsed", "scored_s", "arm", "phase", "hotset", "highest", "highestCPU", "averageCPU", "gpu_max", "battery_max",
    "TCMb", "TVD0", "TCMz", "TVMR", "TVMr", "raw_hotspot_max", *["snapshot_" + k for k in SNAPSHOT_FIELDS], "room_c", "sens_age_s", "snap", "fan_rpm_mean", "fan_pct_mean", "fan_rpms", "fan_targets", "fan_modes",
    "fan_owned", "fan_guard", "fan_pending", "fan_fault", "failsafe", "soc", "cpu", "gpu", "ane", "dram", "system",
    "batt_pct", "batt_charging", "batt_ext", "batt_ma", "batt_mv", "batt_temp_c", "therm_pressure", "disk_read_b",
    "disk_write_b", "swap_used_mb", "fp_driver", "fp_commanded_pct", "fp_power_demand_pct", "fp_batt_demand_pct",
    "fp_power_floor_pct", "fp_mode", "fp_failsafe_sensor"]
COMPARE_REQUEST_FIELDS = ["arm", "phase", "kind", "status", "ok", "arrival", "arrival_elapsed", "start", "start_elapsed", "end",
                          "queue_s", "ttft_sched_s", "ttft_send_s", "itl_p50_ms", "itl_p95_ms", "e2e_sched_s", "e2e_send_s",
                          "prompt_n", "prompt_tps", "predicted_n", "predicted_tps", "error"]
SCHEDULE_FIELDS = ["at_s", "kind", "phase"]
BUILTIN_ARMS = ("smart", "macos")


class AppControl:
    """Quit / import settings / relaunch the FanPilot app. `sh` is the only place that runs commands."""

    def __init__(self, app_path, name="FanPilot", wait=30.0):
        self.app_path, self.name, self.wait = app_path, name, wait
        self.state = None  # which variant is applied: "system", an arm name or None

    def sh(self, *cmd, timeout=30):
        return subprocess.run(list(cmd), capture_output=True, text=True, timeout=timeout)

    def is_running(self):
        return self.sh("pgrep", "-x", self.name).returncode == 0

    def export(self, path):
        r = self.sh("defaults", "export", APP_DOMAIN, str(path))
        if r.returncode != 0:
            raise RuntimeError(f"defaults export failed: {r.stderr.strip()}")
        with open(path, "rb") as f:
            return plistlib.load(f)

    def quit(self):
        """Quit through AppleScript (the app's own terminate path: it releases or parks the fans)."""
        if not self.is_running():
            return
        self.sh("osascript", "-e", f'quit app "{self.name}"')
        end = time.time() + self.wait
        while self.is_running():
            if time.time() > end:
                raise RuntimeError(f"{self.name} did not quit within {self.wait:.0f} s")
            time.sleep(0.5)
        time.sleep(1.0)  # let the defaults write of the quitting app land before we import

    def launch(self):
        r = self.sh("open", "-a", self.app_path)
        if r.returncode != 0:
            raise RuntimeError(f"open -a {self.app_path} failed: {r.stderr.strip()}")
        end = time.time() + self.wait
        while not self.is_running():
            if time.time() > end:
                raise RuntimeError(f"{self.name} did not start within {self.wait:.0f} s")
            time.sleep(0.5)

    def apply(self, plist, state, relaunch=True):
        """Quit the app, replace its defaults with `plist` (a full export), verify, relaunch."""
        self.quit()
        with tempfile.TemporaryDirectory() as td:
            f = Path(td) / "import.plist"
            f.write_bytes(plistlib.dumps(plist))
            r = self.sh("defaults", "import", APP_DOMAIN, str(f))
            if r.returncode != 0:
                raise RuntimeError(f"defaults import failed: {r.stderr.strip()}")
            back = self.export(Path(td) / "verify.plist")
        if settings_of(back) != settings_of(plist):
            raise RuntimeError("settings read back after import differ from what was imported")
        self.state = state
        if relaunch:
            self.launch()
            time.sleep(3.0)  # first control tick


def settings_of(plist):
    return json.loads(bytes(plist[SETTINGS_KEY]))


def with_settings(plist, settings):
    out = dict(plist)
    out[SETTINGS_KEY] = json.dumps(settings, sort_keys=True).encode()
    return out


def variant_settings(orig, kind, policy=None):
    """Settings for an arm. kind 'system': every fan on System (the app releases the fans to macOS).
    kind 'app': the (given or saved) policy with every fan on its temperature-driven mode, and
    resumeOnLaunch on so the relaunched app applies it at once instead of starting on System."""
    s = copy.deepcopy(orig)
    if policy is not None:
        s["policy"] = policy
    fans = s["policy"].get("perFan") or []
    if not fans:
        raise ValueError("settings have no policy.perFan entries")
    if kind == "system":
        mode = "auto"
    else:
        modes = [f.get("mode") for f in fans if f.get("mode") not in (None, "auto")]
        mode = modes[0] if modes else (s.get("lastMode") if s.get("lastMode") not in (None, "auto") else "curve")
        s["resumeOnLaunch"] = True
    for f in fans:
        f["mode"] = mode
    return s


def describe_settings(s):
    p = s["policy"]
    return (f"fan modes={[f.get('mode') for f in p.get('perFan', [])]} resumeOnLaunch={s.get('resumeOnLaunch')} "
            f"linkFans={p.get('linkFans')} curve={[(c['tempC'], c['percent']) for c in p.get('curve', {}).get('points', [])]}")


def read_policy_file(path):
    """A saved-policy JSON: a full settings object (has 'policy'), a bare policy (has 'perFan'),
    or a plist export of the app domain. Returns the policy dict."""
    raw = Path(path).read_bytes()
    try:
        d = plistlib.loads(raw)
        d = settings_of(d) if isinstance(d, dict) and SETTINGS_KEY in d else d
    except Exception:
        d = json.loads(raw)
    if isinstance(d, dict) and "policy" in d:
        d = d["policy"]
    if not (isinstance(d, dict) and d.get("perFan")):
        raise SystemExit(f"{path}: not a settings or policy JSON (no policy.perFan)")
    return d


def uniq_names(names):
    """['macos', 'macos'] -> ['macos', 'macos#2'] (arms may repeat, e.g. Apple vs Apple)."""
    seen, out = {}, []
    for n in names:
        seen[n] = seen.get(n, 0) + 1
        out.append(n if seen[n] == 1 else f"{n}#{seen[n]}")
    return out


def resolve_arms(args):
    """[(name, kind, policy or None)] in the order listed in --arms (A = the first, B = the second ...). A name may
    repeat (`--arms macos,macos` = Apple against Apple); repeats get a #2 suffix."""
    extra = {}
    for spec in args.compare_settings or []:
        for p in spec.split(","):
            if p.strip():
                extra[Path(p.strip()).stem] = read_policy_file(p.strip())
    names = [a.strip() for a in args.arms.split(",") if a.strip()]
    arms = []
    for n in names:
        if n == "smart":
            arms.append((n, "app", None))
        elif n == "macos":
            arms.append((n, "system", None))
        elif n in extra:
            arms.append((n, "app", extra[n]))
        else:
            raise SystemExit(f"unknown arm '{n}' (use smart, macos, or a --compare-settings file stem: {sorted(extra)})")
    if len(arms) < 2:
        raise SystemExit("--arms needs at least two arms (A first, then B; use e.g. smart,macos or macos,macos)")
    return [(u, k, p) for u, (_, k, p) in zip(uniq_names([a[0] for a in arms]), arms)]


def plan_blocks(args, arms):
    """[(block number, [arm index in run order])]. AB = listed order, BA = reversed, random = a seeded balanced draw
    (equal numbers of AB and BA for two arms)."""
    n, k = max(1, args.blocks), len(arms)
    idx = list(range(k))
    if args.block_order == "AB":
        orders = [idx] * n
    elif args.block_order == "BA":
        orders = [idx[::-1]] * n
    else:
        rng = random.Random(f"blocks:{args.block_seed}")
        if k == 2:
            orders = [idx] * ((n + 1) // 2) + [idx[::-1]] * (n // 2)
            rng.shuffle(orders)
        else:
            orders = []
            for _ in range(n):
                o = idx[:]
                rng.shuffle(o)
                orders.append(o)
    return [(b + 1, list(o)) for b, o in enumerate(orders)]


# --- workload: a fixed-clock schedule, identical for every arm of a block

def phase_plan(minutes):
    k = minutes / COMPARE_BASE_MIN
    return [(n, m * 60.0 * k, kind) for n, m, kind in COMPARE_PHASES]


def pause_scale(minutes):
    return min(1.0, max(PAUSE_FLOOR, minutes / COMPARE_BASE_MIN))


def phase_script(name, secs, minutes, seed, est=None, band_duty=BAND_DUTY):
    """Seeded [(request kind, seconds until the next planned arrival)] for a phase. The gap is planned from the
    estimated service time `est[kind]`, never from the real reply: a faster or slower policy does not move the next arrival.
    Surplus items are never reached."""
    est = est or REQ_EST_S
    rng = random.Random(f"{seed}:{name}")
    ps, out, t = pause_scale(minutes), [], 0.0
    while name != "idle" and t < secs * 1.5 + 60:
        if name == "cold":      # a few medium requests, 10-30 s apart
            items = [("medium", est["medium"] + rng.uniform(10, 30) * ps)]
        elif name == "prefill":  # one long prompt at a time, 20-40 s apart
            items = [("prefill", est["prefill"] + rng.uniform(20, 40) * ps)]
        elif name == "chat":    # short (60 %) / medium requests with 5-60 s pauses
            k = "short" if rng.random() < 0.6 else "medium"
            items = [(k, est[k] + rng.uniform(5, 60) * ps)]
        elif name == "sustained":  # planned duty with +-30 % jitter
            items = [("load", est["load"] / SUSTAINED_DUTY * rng.uniform(0.7, 1.3))]
        elif name == "band":    # ~half busy with natural bursts: gaps from 0.5x to 1.5x the mean, shorter than a request = queue
            items = [("load", est["load"] / band_duty * rng.uniform(0.5, 1.5))]
        elif name == "burst":   # 3-4 back-to-back requests, then 45-75 s of quiet
            n = rng.choice((3, 4))
            items = [("medium", est["medium"])] * (n - 1) + [("medium", est["medium"] + rng.uniform(45, 75) * ps)]
        else:
            return []
        out += items
        t += sum(g for _, g in items)
    return out


def busy_fraction(reqs, now, window=DUTY_WINDOW_S):
    """Fraction of the last `window` s spent inside requests (records need start/end epoch seconds)."""
    lo = now - window
    return sum(max(0.0, min(r["end"], now) - max(r["start"], lo)) for r in reqs if r.get("end")) / window


def guard_wait(reqs, now, max_duty, window=DUTY_WINDOW_S):
    """Seconds to wait before the next arrival so the rolling busy fraction is <= max_duty (0 if it already is)."""
    w = 0.0
    while w < window and busy_fraction(reqs, now + w, window) > max_duty + 1e-9:
        w += 0.5
    return w


def build_schedule(args, seed, est=None):
    """The whole scored workload as arrival offsets from the load start: {"items": [{at, kind, phase}], "phases":
    [(name, start_s, end_s)], "load_s", "est"}. Arrivals are pre-drawn from the seed and `est`; the planned rolling busy
    fraction (estimates) is capped at --max-duty by delaying arrivals in the plan, never at run time."""
    est = est or REQ_EST_S
    items, phases, planned, start = [], [], [], 0.0
    for name, secs, _ in phase_plan(args.compare_minutes):
        end, t = start + secs, start
        for kind, gap in phase_script(name, secs, args.compare_minutes, seed, est, args.band_duty):
            t += guard_wait(planned, t, args.max_duty)
            if t >= end:
                break
            items.append({"at": round(t, 2), "kind": kind, "phase": name})
            planned.append({"start": t, "end": t + est[kind]})
            t += gap
        phases.append((name, start, end))
        start = end
    return {"items": items, "phases": phases, "load_s": start, "est": dict(est)}


def simulate_plan(args, est=None):
    """Expected (phase, secs, planned busy fraction, avg SoC W) per phase from the schedule and the service estimates.
    The final entry is the whole load."""
    est = est or REQ_EST_S
    sch = build_schedule(args, args.seed, est)
    out, tot = [], 0.0
    for name, s, e in sch["phases"]:
        busy = min(e - s, sum(min(it["at"] + est[it["kind"]], e) - it["at"] for it in sch["items"] if it["phase"] == name))
        tot += busy
        out.append((name, e - s, busy / (e - s), EST_IDLE_W + (EST_BUSY_W - EST_IDLE_W) * busy / (e - s)))
    return out + [("total", sch["load_s"], tot / sch["load_s"], EST_IDLE_W + (EST_BUSY_W - EST_IDLE_W) * tot / sch["load_s"])]


def phase_at(phases, s):
    for name, a, b in phases:
        if a <= s < b:
            return name
    return phases[-1][0] if phases and s >= phases[-1][2] else ""


def timing_record(item, load_t0, t0, res, prompt_n=None):
    """Request row from a stream_completion result (times in epoch seconds)."""
    arrival = load_t0 + item["at"]
    first, gaps, tm = res["first"], sorted(res["gaps"]), res["timings"]
    rec = {"kind": item["kind"], "phase": item["phase"], "arrival": round(arrival, 3),
           "arrival_elapsed": round(arrival - t0, 3), "start": round(res["sent"], 3), "start_elapsed": round(res["sent"] - t0, 3),
           "end": round(res["end"], 3), "queue_s": round(res["sent"] - arrival, 3),
           "e2e_sched_s": round(res["end"] - arrival, 3), "e2e_send_s": round(res["end"] - res["sent"], 3),
           "prompt_n": tm.get("prompt_n"), "prompt_tps": tm.get("prompt_per_second"),
           "predicted_n": tm.get("predicted_n") if tm.get("predicted_n") is not None else res["chunks"],
           "predicted_tps": tm.get("predicted_per_second")}
    if first is not None:
        rec["ttft_sched_s"], rec["ttft_send_s"] = round(first - arrival, 3), round(first - res["sent"], 3)
    if gaps:
        rec["itl_p50_ms"], rec["itl_p95_ms"] = round(1000 * gaps[len(gaps) // 2], 2), round(1000 * gaps[max(0, math.ceil(0.95 * len(gaps)) - 1)], 2)
    if rec["predicted_tps"] is None and first is not None and res["last"] and res["last"] > first and res["chunks"] > 1:
        rec["predicted_tps"] = (res["chunks"] - 1) / (res["last"] - first)
    return rec


def request_worker(args, sch, load_t0, t0, end_t, reqs, gaps_out, stop, stats):
    """Serial worker: sends each scheduled request at max(arrival, previous reply). A request still running when the
    next is due makes it wait (queue_s). Requests that arrived but never started before the load ended are recorded as
    status 'unstarted'. Five failures in a row set stats['fatal']."""
    kinds, prompts, fails = req_kinds(args), {}, 0
    items = [it for it in sch["items"] if load_t0 + it["at"] < end_t]
    for i, it in enumerate(items):
        arrival = load_t0 + it["at"]
        while time.time() < arrival and not stop():
            time.sleep(min(0.2, max(0.0, arrival - time.time())))
        if stop():
            return
        if time.time() >= end_t:
            for rest in items[i:]:
                a = load_t0 + rest["at"]
                reqs.append({"kind": rest["kind"], "phase": rest["phase"], "status": "unstarted", "ok": 0, "arrival": round(a, 3),
                             "arrival_elapsed": round(a - t0, 3), "error": "queued behind earlier requests when the load ended"})
            return
        chars, npred = kinds[it["kind"]]
        if chars not in prompts:
            prompts[chars] = build_prompt(chars)
        sent = time.time()
        try:
            res = stream_completion(args.url, args.model, prompts[chars], npred, args.seed, args.request_timeout)
            if res["first"] is None:
                raise RuntimeError("no tokens streamed")
            rec = timing_record(it, load_t0, t0, res)
            rec.update(status="ok", ok=1)
            gaps_out.extend(res["gaps"])
            fails = 0
        except Exception as e:
            fails += 1
            log(f"request failed ({fails}): {e}")
            rec = {"kind": it["kind"], "phase": it["phase"], "status": "failed", "ok": 0, "arrival": round(arrival, 3),
                   "arrival_elapsed": round(arrival - t0, 3), "start": round(sent, 3), "start_elapsed": round(sent - t0, 3),
                   "end": round(time.time(), 3), "queue_s": round(sent - arrival, 3), "error": str(e)[:200]}
        reqs.append(rec)
        if fails >= 5:
            stats["fatal"] = "5 consecutive request failures; aborting"
            return
        if fails:
            time.sleep(1)


def run_schedule(args, sampler, arm, t0, reqs, bounds, stats, sch):
    """Scored part of an arm: the fixed-clock request schedule on a worker thread while this thread tags the samples with
    the phase of the schedule clock, then the idle recovery tail (--tail-min)."""
    stop = lambda: sampler.problem or stats.get("fatal")
    load_t0 = time.time()
    end_t = load_t0 + sch["load_s"]
    sampler.score_t0 = load_t0
    gaps = stats.setdefault("itl_gaps", [])
    w = threading.Thread(target=request_worker, args=(args, sch, load_t0, t0, end_t, reqs, gaps, stop, stats), daemon=True)
    w.start()
    cur = None
    while time.time() < end_t and not stop():
        name = phase_at(sch["phases"], time.time() - load_t0)
        if name != cur:
            if cur:
                bounds[-1]["end"] = time.time()
            cur = name
            sampler.tag = {"arm": arm, "phase": name}
            log(f"[{arm}] phase {name}")
            bounds.append({"arm": arm, "phase": name, "start": time.time(), "end": None})
        time.sleep(0.25)
    if bounds and bounds[-1]["end"] is None:
        bounds[-1]["end"] = time.time()
    stats["load_t0"], stats["load_end"] = load_t0, min(end_t, time.time())
    w.join(5 if stop() else 120)
    if stats.get("fatal") and not sampler.problem:
        sampler.problem = stats["fatal"]
    tail_end = time.time() + args.tail_min * 60.0
    if not stop() and args.tail_min > 0:
        sampler.tag = {"arm": arm, "phase": "recovery"}
        log(f"[{arm}] recovery tail {args.tail_min:g} min (idle)")
        bounds.append({"arm": arm, "phase": "recovery", "start": time.time(), "end": tail_end})
        rest_for(args.tail_min * 60.0, tail_end, stop, lambda: 1.0, 1.0)
        bounds[-1]["end"] = time.time()
    sampler.tag = {"arm": arm, "phase": ""}


# --- scoring

def to_num(v):
    try:
        f = float(v)
        return None if math.isnan(f) else f
    except (TypeError, ValueError):
        return None


def load_csv_rows(path):
    with open(path, newline="") as f:
        return [{k: (v if k in STR_COLS else to_num(v)) for k, v in r.items()} for r in csv.DictReader(f)]


def pctl(v, p):
    v = sorted(_clean(v))
    return v[max(0, math.ceil(p / 100.0 * len(v)) - 1)] if v else None


def over_limit(vals, dts, limit):
    pairs = [(v, dt) for v, dt in zip(vals, dts) if v is not None and v > limit]
    return sum(dt for _, dt in pairs), sum((v - limit) * dt for v, dt in pairs)


def in_band(vals, dts, lo, hi):
    return sum(dt for v, dt in zip(vals, dts) if v is not None and lo <= v <= hi)


def _split(s, conv):
    return [conv(x) for x in str(s or "").split(";") if x != ""]


def count_transitions(seq):
    return sum(1 for a, b in zip(seq, seq[1:]) if a != b)


def fan_starts_stops(rpms, stop_below=100.0, spin_above=500.0):
    """Starts (0 -> spinning) and stops with hysteresis, from a per-sample RPM list."""
    state, starts, stops = None, 0, 0
    for r in rpms:
        new = "stopped" if r < stop_below else ("spinning" if r >= spin_above else state)
        if state and new and new != state:
            starts, stops = starts + (new == "spinning"), stops + (new == "stopped")
        state = new or state
    return starts, stops


def zigzag(vals, thr):
    """Indices where a series reverses direction: after a move of at least `thr` one way, a move of at least `thr` back."""
    ext, d, out = None, 0, []
    for i, v in enumerate(vals):
        if v is None:
            continue
        if ext is None:
            ext = v
        elif d == 0:
            if v - ext >= thr:
                d, ext = 1, v
            elif ext - v >= thr:
                d, ext = -1, v
        elif d == 1:
            if v > ext:
                ext = v
            elif ext - v >= thr:
                out.append(i)
                d, ext = -1, v
        else:
            if v < ext:
                ext = v
            elif v - ext >= thr:
                out.append(i)
                d, ext = 1, v
    return out


def hunting_s(ts, dts, rev_idx, n=3, window=60.0):
    """Seconds during which the trailing `window` s hold at least `n` reversals."""
    rt = [ts[i] for i in rev_idx]
    return sum(dt for t, dt in zip(ts, dts) if sum(1 for x in rt if t - window < x <= t) >= n)


def target_pct_series(rows, fan_rng):
    """Mean over fans of the target as % of the fan's min..max range (None when no target is known)."""
    out = []
    for r in rows:
        tg = _split(r.get("fan_targets"), float)
        ps = []
        for i, v in enumerate(tg):
            lo, hi = (fan_rng[i] if fan_rng and i < len(fan_rng) and fan_rng[i][1] else (0.0, max(tg) or 1.0))
            ps.append(100.0 * (v - lo) / (hi - lo) if hi > lo else 0.0)
        out.append(mean(ps))
    return out


def slope_per_min(ts, vs):
    pts = [(t, v) for t, v in zip(ts, vs) if v is not None]
    if len(pts) < 3:
        return None
    tm, vm = statistics.fmean(p[0] for p in pts), statistics.fmean(p[1] for p in pts)
    den = sum((p[0] - tm) ** 2 for p in pts)
    return None if den == 0 else 60.0 * sum((p[0] - tm) * (p[1] - vm) for p in pts) / den


def settle_times(rows, bounds, key="highest", tol=2.0, min_len=120.0):
    """Per phase: seconds from the phase start until the chip (5-sample median) stays within `tol` C of its value at the
    phase end (median of the last 25 % of the phase) for the rest of the phase. None = never settled inside the phase."""
    out = {}
    for b in bounds:
        if not b.get("end") or b["end"] - b["start"] < min_len:
            continue
        pr = [r for r in rows if b["start"] <= r["t"] < b["end"] and r.get(key) is not None]
        if len(pr) < 8:
            continue
        sm = [statistics.median(r[key] for r in pr[max(0, i - 2):i + 3]) for i in range(len(pr))]
        final = statistics.median(sm[-max(3, len(sm) // 4):])
        last_bad = max([i for i, v in enumerate(sm) if abs(v - final) > tol] or [-1])
        out[b["phase"]] = None if last_bad == len(sm) - 1 else (0.0 if last_bad < 0 else pr[last_bad + 1]["t"] - b["start"])
    return out


def phase_window_metrics(rows, dts, prefix, fan_rng):
    """Controller and thermal behaviour over one set of rows (the whole scored run or the band phase)."""
    m = {}
    if len(rows) < 3:
        return m
    ts = [r["t"] for r in rows]
    series = target_pct_series(rows, fan_rng)
    have = any(v is not None for v in series)
    rev = zigzag(series, 5.0)
    mins = sum(dts) / 60.0
    m[f"{prefix}tgt_reversals"] = len(rev) if have else None
    m[f"{prefix}tgt_rev_per_min"] = len(rev) / mins if mins and have else None
    m[f"{prefix}hunting_s"] = hunting_s(ts, dts, rev) if have else None
    chip = [r.get("highest") if r.get("highest") is not None else r.get("highestCPU") for r in rows]
    m[f"{prefix}chip_mean"], m[f"{prefix}chip_peak"] = mean(chip), mx(chip)
    m[f"{prefix}chip_s_75_80"] = in_band(chip, dts, HOLD_LO_C, HOLD_HI_C)
    m[f"{prefix}chip_s_72_82"] = in_band(chip, dts, BAND_LO_C, BAND_HI_C)
    m[f"{prefix}soc_w_mean"] = mean([r.get("soc") for r in rows])
    return m


def score_run(rows, reqs, fan_max=None, interval=None, chip_limit=CHIP_LIMIT_C, batt_limit=COMPARE_BATT_C,
              load_s=None, load_end=None, start=None, fan_rng=None, room_c=None, bounds=None, itl_gaps=None):
    """All per-arm metrics from sample rows and request rows (numbers, not strings). `load_s`: seconds of the load window
    that throughput is divided by (default the whole run); `load_end`: epoch end of the load window (requests that finished
    later are `req_late`, not counted); `start`: start-state dict for the recovery time; `bounds`: phase windows (epoch)."""
    m = {"samples": len(rows)}
    if not rows:
        return m
    ts = [r["t"] for r in rows]
    gaps = [b - a for a, b in zip(ts, ts[1:])]
    iv = interval or (statistics.median(gaps) if gaps else 2.0)
    dts = [min(g, 3 * iv) for g in gaps] + [iv]
    m["duration_s"] = ts[-1] - ts[0] + iv
    chip = [r.get("highest") if r.get("highest") is not None else r.get("highestCPU") for r in rows]
    for key, vals, lim in (("chip", chip, chip_limit), ("hot", [r.get("hotset") for r in rows], chip_limit)):
        m[f"{key}_peak"], m[f"{key}_p95"], m[f"{key}_mean"] = mx(vals), pctl(vals, 95), mean(vals)
        m[f"{key}_s_over"], m[f"{key}_degs_over"] = over_limit(vals, dts, lim)
    m["chip_degmin_over"] = m["chip_degs_over"] / 60.0
    m["overshoot_c"] = max(0.0, (m["chip_peak"] or 0) - chip_limit)
    bat = [r.get("battery_max") for r in rows]
    m["batt_peak"], m["batt_mean"] = mx(bat), mean(bat)
    m["batt_s_over"], m["batt_degs_over"] = over_limit(bat, dts, batt_limit)
    rm = room_c if room_c is not None else med([r.get("room_c") for r in rows])
    if rm is not None:
        m["room_c"] = rm
        m["chip_above_room_mean"], m["chip_above_room_peak"] = (m["chip_mean"] or 0) - rm, (m["chip_peak"] or 0) - rm
        m["batt_above_room_mean"], m["batt_above_room_peak"] = (m["batt_mean"] or 0) - rm, (m["batt_peak"] or 0) - rm
    rp = [_split(r.get("fan_rpms"), float) for r in rows]
    md = [_split(r.get("fan_modes"), int) for r in rows]
    ow = [_split(r.get("fan_owned"), int) for r in rows]
    nf = max([len(x) for x in rp] or [0])
    m["fans"] = nf
    for i in range(nf):
        col = [x[i] if i < len(x) else None for x in rp]
        top = (fan_max[i] if fan_max and i < len(fan_max) else None) or mx(col) or 0
        m[f"fan{i}_max_rpm"] = top
        m[f"fan{i}_s_ge90"] = sum(dt for v, dt in zip(col, dts) if v is not None and top and v >= 0.9 * top)
        m[f"fan{i}_rpm_mean"] = mean(col)
        m[f"fan{i}_revs"] = sum(v * dt / 60.0 for v, dt in zip(col, dts) if v is not None)
        m[f"fan{i}_starts"], m[f"fan{i}_stops"] = fan_starts_stops([v for v in col if v is not None])
    m["mode_transitions"] = m["manual_transitions"] = 0
    for i in range(nf):
        seq = [x[i] for x in md if i < len(x)]
        m["mode_transitions"] += count_transitions(seq)
        m["manual_transitions"] += sum(1 for a, b in zip(seq, seq[1:]) if a != b and 1 in (a, b))
    m["manual_s"] = sum(dt for x, dt in zip(md, dts) if 1 in x)
    if any(ow):
        m["s_any_not_owned"] = sum(dt for x, dt in zip(ow, dts) if x and 0 in x)
    m.update(phase_window_metrics(rows, dts, "ctl_", fan_rng))
    if bounds:
        brow = [(r, dt) for r, dt in zip(rows, dts) if r.get("phase") == "band"]
        if len(brow) >= 3:
            m.update(phase_window_metrics([r for r, _ in brow], [d for _, d in brow], "band_", fan_rng))
        st = settle_times(rows, bounds)
        vals = [v for v in st.values() if v is not None]
        m["settle_s_mean"], m["settle_s_max"] = mean(vals), mx(vals)
        m["settle_unsettled"] = sum(1 for v in st.values() if v is None)
        m["settle_by_phase"] = ";".join(f"{k}:{'-' if v is None else f'{v:.0f}'}" for k, v in st.items())
    soc = [r.get("soc") for r in rows]
    m["soc_w_mean"], m["system_w_mean"] = mean(soc), mean([r.get("system") for r in rows])
    m["soc_j"] = sum(v * dt for v, dt in zip(soc, dts) if v is not None)
    fs = [r.get("failsafe") for r in rows]
    if any(v is not None for v in fs):
        fsv = [1 if v else 0 for v in fs]
        m["failsafe_trips"] = sum(1 for a, b in zip([0] + fsv[:-1], fsv) if not a and b)
        m["failsafe_s"] = sum(dt for v, dt in zip(fsv, dts) if v)
        m["failsafe_peak_c"] = mx([r.get("hotset") for r, v in zip(rows, fsv) if v])
        run = best = 0.0
        for v, dt in zip(fsv, dts):
            run = run + dt if v else 0.0
            best = max(best, run)
        m["failsafe_max_run_s"] = best
    ma = [r.get("batt_ma") for r in rows]
    mv = [r.get("batt_mv") for r in rows]
    if any(v is not None for v in ma):
        m["batt_ma_mean"], m["batt_ma_min"] = mean(ma), min(_clean(ma))
        m["batt_discharge_s"] = sum(dt for v, dt in zip(ma, dts) if v is not None and v < -100)
        m["batt_wh_out"] = sum(-a * v / 1e6 * dt / 3600.0 for a, v, dt in zip(ma, mv, dts) if a is not None and v is not None and a < 0)
        m["batt_wh_in"] = sum(a * v / 1e6 * dt / 3600.0 for a, v, dt in zip(ma, mv, dts) if a is not None and v is not None and a > 0)
        pc = _clean([r.get("batt_pct") for r in rows])
        m["batt_pct_start"], m["batt_pct_end"] = (pc[0], pc[-1]) if pc else (None, None)
    dw = _clean([r.get("disk_write_b") for r in rows])
    if len(dw) > 1:
        m["disk_write_mb"] = (dw[-1] - dw[0]) / 1e6
    sw = _clean([r.get("swap_used_mb") for r in rows])
    if sw:
        m["swap_mb_delta"], m["swap_mb_max"] = sw[-1] - sw[0], max(sw)
    tp = _clean([r.get("therm_pressure") for r in rows])
    if tp:
        m["therm_pressure_max"] = max(tp)
    drv = [r.get("fp_driver") for r in rows]
    if any(drv):  # the app's own controller log, joined by timestamp
        secs = {}
        for d, dt in zip(drv, dts):
            if d:
                secs[d] = secs.get(d, 0.0) + dt
        m["fp_driver_s"] = ";".join(f"{k}:{v:.0f}" for k, v in sorted(secs.items(), key=lambda kv: -kv[1]))
        m["fp_danger_s"] = secs.get("danger", 0.0) + secs.get("emergency", 0.0)
        m["fp_cmd_mean"] = mean([r.get("fp_commanded_pct") for r in rows])
        m["fp_power_demand_mean"] = mean([r.get("fp_power_demand_pct") for r in rows])
        m["fp_batt_demand_mean"] = mean([r.get("fp_batt_demand_pct") for r in rows])
        m["fp_failsafe_sensors"] = ";".join(sorted({r["fp_failsafe_sensor"] for r in rows if r.get("fp_failsafe_sensor")}))
    done = [r for r in reqs if to_num(r.get("ok"))]
    late = [r for r in done if load_end and (to_num(r.get("end")) or 0) > load_end]
    ok = [r for r in done if r not in late]
    mins = (load_s if load_s else m["duration_s"]) / 60.0
    m["req_ok"], m["req_late"] = len(ok), len(late)
    m["req_failed"] = sum(1 for r in reqs if r.get("status", "failed" if not to_num(r.get("ok")) else "ok") == "failed")
    m["req_unstarted"] = sum(1 for r in reqs if r.get("status") == "unstarted")
    m["tokens"] = sum(to_num(r.get("predicted_n")) or 0 for r in ok)
    m["tok_per_min"] = m["tokens"] / mins
    m["prompt_tok_per_min"] = sum(to_num(r.get("prompt_n")) or 0 for r in ok) / mins
    m["req_per_min"] = len(ok) / mins
    m["gen_tps_mean"] = mean([to_num(r.get("predicted_tps")) for r in ok])
    for key in ("ttft_sched_s", "ttft_send_s", "e2e_sched_s", "e2e_send_s", "queue_s"):
        v = [to_num(r.get(key)) for r in ok]
        m[f"{key[:-2]}_p50"], m[f"{key[:-2]}_p95"] = pctl(v, 50), pctl(v, 95)
    if itl_gaps:
        g = sorted(itl_gaps)
        m["itl_p50_ms"], m["itl_p95_ms"] = 1000 * g[len(g) // 2], 1000 * g[max(0, math.ceil(0.95 * len(g)) - 1)]
    else:
        m["itl_p50_ms"], m["itl_p95_ms"] = med([to_num(r.get("itl_p50_ms")) for r in ok]), mean([to_num(r.get("itl_p95_ms")) for r in ok])
    if ok:  # equal-work views
        m["soc_j_per_req"] = m["soc_j"] / len(ok)
        m["chip_degmin_per_req"] = m["chip_degmin_over"] / len(ok)
        m["batt_degs_per_req"] = m["batt_degs_over"] / len(ok)
        m["j_per_gen_token"] = m["soc_j"] / m["tokens"] if m["tokens"] else None
    if start and load_end and start.get("chip") is not None:  # recovery: chip, battery and SoC back at the start state for 30 s
        okt, m["recovery_s"] = None, None
        for r, dt in zip(rows, dts):
            if r["t"] < load_end:
                continue
            c = r.get("highest") if r.get("highest") is not None else r.get("highestCPU")
            good = (c is not None and c <= start["chip"] + start.get("chip_tol", 2.0)
                    and (start.get("batt") is None or r.get("battery_max") is None or r["battery_max"] <= start["batt"] + start.get("batt_tol", 1.0))
                    and (r.get("soc") is None or r["soc"] <= start.get("idle_soc_w", 10.0)))
            okt = (okt if okt is not None else r["t"]) if good else None
            if okt is not None and r["t"] + dt - okt >= 30.0:
                m["recovery_s"] = okt - load_end
                break
    return m


def common_view(results):
    """Equal-work comparison inside a block: every arm re-scored over the span all arms completed (an aborted arm shortens it),
    plus the time at which each arm completed its N-th request (N = fewest completed by any arm)."""
    live = [r for r in results if r.get("rows") and r.get("scored_t0")]
    if len(live) < 2:
        return
    span = min(r["rows"][-1]["t"] - r["scored_t0"] for r in live)
    n = min(r["metrics"].get("req_ok") or 0 for r in live)
    for r in live:
        t0 = r["scored_t0"]
        rows = [x for x in r["rows"] if x["t"] - t0 <= span]
        reqs = [q for q in r["reqs"] if (to_num(q.get("end")) or 0) - t0 <= span or not to_num(q.get("ok"))]
        load_end = min(r["load_end"], t0 + span) if r.get("load_end") else None
        c = score_run(rows, reqs, r["fan_max"], r["interval"], load_s=(load_end - t0) if load_end else None, load_end=load_end,
                      start=r.get("start"), fan_rng=r.get("fan_rng"), room_c=r["metrics"].get("room_c"), bounds=r.get("bounds"))
        ends = sorted((to_num(q.get("end")) or 0) - t0 for q in reqs if to_num(q.get("ok")))
        c["t_to_n_req_s"] = ends[n - 1] if n and len(ends) >= n else None
        c["n_req"], c["span_s"] = n, span
        r["common"] = c


# --- reporting and decisions

METRIC_ROWS = [
    ("## Start and room", None, 0),
    ("room proxy C (Trackpad Actuator, matched idle)", "room_c", 1), ("start chip C", "start_chip_c", 1), ("start hot set C", "start_hot_c", 1),
    ("start battery C", "start_batt_c", 1), ("start SoC W (idle)", "start_soc_w", 1), ("start wait s", "cooldown_s", 0),
    ("## Thermal exposure (load + recovery tail)", None, 0),
    ("chip highest peak C", "chip_peak", 1), ("chip highest p95 C", "chip_p95", 1), ("chip highest mean C", "chip_mean", 1),
    ("chip mean above room C", "chip_above_room_mean", 1), ("chip peak above room C", "chip_above_room_peak", 1),
    ("chip s over 80 C", "chip_s_over", 0), ("chip degree-min over 80 C", "chip_degmin_over", 2),
    ("overshoot above 80 C (peak - 80)", "overshoot_c", 1),
    ("hot set peak C", "hot_peak", 1), ("hot set p95 C", "hot_p95", 1), ("hot set mean C", "hot_mean", 1),
    ("hot set s over 80 C", "hot_s_over", 0),
    ("battery peak C", "batt_peak", 1), ("battery mean C", "batt_mean", 1), ("battery peak above room C", "batt_above_room_peak", 1),
    ("battery s over 33 C", "batt_s_over", 0), ("battery degree-s over 33 C", "batt_degs_over", 0),
    ("## Fans", None, 0), ("FANS", None, 0),
    ("mode transitions (all fans)", "mode_transitions", 0), ("transitions into/out of manual", "manual_transitions", 0),
    ("s any fan held (manual)", "manual_s", 0), ("s any fan not owned by FanPilot", "s_any_not_owned", 0),
    ("## Controller behaviour (whole scored run)", None, 0),
    ("fan target reversals (>5 % of range)", "ctl_tgt_reversals", 0), ("fan target reversals per min", "ctl_tgt_rev_per_min", 2),
    ("s hunting (>=3 reversals within 60 s)", "ctl_hunting_s", 0), ("chip s in 75-80 C", "ctl_chip_s_75_80", 0),
    ("settling time after load steps, mean s", "settle_s_mean", 0), ("settling time, max s", "settle_s_max", 0),
    ("phases never settled", "settle_unsettled", 0), ("settling by phase (s)", "settle_by_phase", 0),
    ("controller driver seconds", "fp_driver_s", 0), ("s driver danger/emergency", "fp_danger_s", 0),
    ("mean commanded %", "fp_cmd_mean", 1), ("mean power demand %", "fp_power_demand_mean", 1),
    ("mean battery demand %", "fp_batt_demand_mean", 1), ("hot-set winner (failsafe sensor)", "fp_failsafe_sensors", 0),
    ("## Band phase (target: chip in 72-82 C)", None, 0),
    ("band: mean SoC W", "band_soc_w_mean", 1), ("band: chip mean C", "band_chip_mean", 1), ("band: chip peak C", "band_chip_peak", 1),
    ("band: s in 72-82 C", "band_chip_s_72_82", 0), ("band: s in 75-80 C", "band_chip_s_75_80", 0),
    ("band: target reversals per min", "band_tgt_rev_per_min", 2), ("band: s hunting", "band_hunting_s", 0),
    ("## Power, battery, storage", None, 0),
    ("mean SoC W", "soc_w_mean", 1), ("mean system W", "system_w_mean", 1), ("SoC energy J", "soc_j", 0),
    ("battery mean mA (+ charging)", "batt_ma_mean", 0), ("battery min mA (peak discharge)", "batt_ma_min", 0),
    ("s discharging > 100 mA", "batt_discharge_s", 0), ("battery Wh out / in", "batt_wh_out", 2), ("battery charge % start", "batt_pct_start", 0),
    ("battery charge % end", "batt_pct_end", 0), ("disk written MB", "disk_write_mb", 0), ("swap delta MB", "swap_mb_delta", 0),
    ("max thermal pressure level", "therm_pressure_max", 0),
    ("## Work and latency (load window)", None, 0),
    ("requests completed", "req_ok", 0), ("requests finished after load end", "req_late", 0), ("requests unstarted at end", "req_unstarted", 0),
    ("requests failed", "req_failed", 0), ("tokens completed", "tokens", 0), ("tokens/min (incl. rests)", "tok_per_min", 1),
    ("prompt tokens/min", "prompt_tok_per_min", 0), ("requests/min", "req_per_min", 2), ("mean gen tok/s in requests", "gen_tps_mean", 1),
    ("TTFT from scheduled arrival p50 s", "ttft_sched_p50", 2), ("TTFT from scheduled arrival p95 s", "ttft_sched_p95", 2),
    ("TTFT from send p50 s", "ttft_send_p50", 2), ("TTFT from send p95 s", "ttft_send_p95", 2),
    ("inter-token latency p50 ms", "itl_p50_ms", 1), ("inter-token latency p95 ms", "itl_p95_ms", 1),
    ("end-to-end from arrival p50 s", "e2e_sched_p50", 2), ("end-to-end from arrival p95 s", "e2e_sched_p95", 2),
    ("end-to-end from send p50 s", "e2e_send_p50", 2), ("end-to-end from send p95 s", "e2e_send_p95", 2),
    ("queue delay p50 s", "queue_p50", 2), ("queue delay p95 s", "queue_p95", 2),
    ("## Equal-work views", None, 0),
    ("SoC J per completed request", "soc_j_per_req", 0), ("J per generated token", "j_per_gen_token", 2),
    ("chip degree-min over 80 C per request", "chip_degmin_per_req", 3), ("battery degree-s over 33 C per request", "batt_degs_per_req", 1),
    ("## Protection and recovery", None, 0),
    ("failsafe trips", "failsafe_trips", 0), ("failsafe s active", "failsafe_s", 0), ("failsafe longest run s", "failsafe_max_run_s", 0),
    ("failsafe peak hot set C", "failsafe_peak_c", 1), ("recovery: s to return to start state", "recovery_s", 0),
    ("scored duration s", "duration_s", 0),
]
FAN_ROWS = [("s at >=90% max RPM", "s_ge90", 0), ("mean RPM", "rpm_mean", 0), ("revolutions", "revs", 0),
            ("starts (0 -> spinning)", "starts", 0), ("stops", "stops", 0)]
# the paired-difference table: (label, metric, decimals, lower is better)
PAIR_METRICS = [("chip degree-min over 80 C", "chip_degmin_over", 2, True), ("chip peak C", "chip_peak", 1, True),
                ("chip mean above room C", "chip_above_room_mean", 1, True), ("battery peak C", "batt_peak", 1, True),
                ("hot set peak C", "hot_peak", 1, True), ("overshoot above 80 C", "overshoot_c", 1, True),
                ("failsafe trips", "failsafe_trips", 0, True), ("tokens/min", "tok_per_min", 1, False),
                ("TTFT from arrival p95 s", "ttft_sched_p95", 2, True), ("end-to-end p95 s", "e2e_sched_p95", 2, True),
                ("inter-token p95 ms", "itl_p95_ms", 1, True), ("SoC J per request", "soc_j_per_req", 0, True),
                ("fan revolutions (both fans)", "revs_total", 0, True), ("fan starts (both fans)", "starts_total", 0, True),
                ("fan target reversals per min", "ctl_tgt_rev_per_min", 2, True), ("s hunting", "ctl_hunting_s", 0, True),
                ("band: chip s in 75-80 C", "band_chip_s_75_80", 0, None), ("recovery s", "recovery_s", 0, True)]


def add_totals(m):
    """revs_total / starts_total over the fans, so a pair can be compared in one row."""
    for key, tail in (("revs_total", "revs"), ("starts_total", "starts")):
        v = [m.get(f"fan{i}_{tail}") for i in range(m.get("fans") or 0)]
        m[key] = sum(_clean(v)) if _clean(v) else None
    return m


def fmt(v, nd=1):
    return "-" if v is None else (v if isinstance(v, str) else f"{v:.{nd}f}")


def load_margins(path):
    m = dict(DEFAULT_MARGINS)
    if path:
        try:
            d = json.loads(Path(path).read_text())
        except Exception as e:
            raise SystemExit(f"--margins {path}: {e}")
        unknown = set(d) - set(m)
        if unknown:
            raise SystemExit(f"--margins: unknown keys {sorted(unknown)} (known: {sorted(m)})")
        m.update(d)
    return m


def criteria_values(ma, mb):
    """The pre-declared quantities of one pair (A reference, B candidate): value or None."""
    ta, tb = ma.get("tok_per_min"), mb.get("tok_per_min")
    return {"failsafe_trips": mb.get("failsafe_trips"),
            "throughput_loss_pct": (100.0 * (ta - tb) / ta) if ta and tb is not None else None,
            "chip_degmin_over_80_diff": (mb["chip_degmin_over"] - ma["chip_degmin_over"]) if mb.get("chip_degmin_over") is not None and ma.get("chip_degmin_over") is not None else None,
            "batt_peak_diff_c": (mb["batt_peak"] - ma["batt_peak"]) if mb.get("batt_peak") is not None and ma.get("batt_peak") is not None else None}


CRITERIA = [("failsafe_trips", "no failsafe trips in B", "failsafe_trips_max", "trips"),
            ("throughput_loss_pct", "throughput loss of B", "throughput_loss_pct_max", "%"),
            ("chip_degmin_over_80_diff", "chip degree-min over 80 C, B - A", "chip_degmin_over_80_diff_max", "deg-min"),
            ("batt_peak_diff_c", "battery peak, B - A", "batt_peak_diff_max_c", "C")]


def decide_pair(a, b, margins):
    """Pass / fail / inconclusive for B against A with the pre-declared margins. Inconclusive when an arm is invalid
    (aborted, deferred, order-limited, start not matched) or a quantity is missing."""
    why = [f"{r['label']}: {r['problem'] or 'not run'}" for r in (a, b) if not r["valid"]]
    vals = criteria_values(a["metrics"], b["metrics"]) if not why else {}
    crit = []
    for key, name, mkey, unit in CRITERIA:
        v, lim = vals.get(key), margins[mkey]
        verdict = "inconclusive" if v is None else ("pass" if v <= lim + 1e-9 else "fail")
        crit.append({"key": key, "name": name, "value": v, "limit": lim, "unit": unit, "verdict": verdict})
    if why:
        overall = "inconclusive"
    elif any(c["verdict"] == "fail" for c in crit):
        overall = "fail"
    elif any(c["verdict"] == "inconclusive" for c in crit):
        overall = "inconclusive"
    else:
        overall = "pass"
    return {"a": a["label"], "b": b["label"], "overall": overall, "reason": "; ".join(why), "criteria": crit}


T975 = {1: 12.706, 2: 4.303, 3: 3.182, 4: 2.776, 5: 2.571, 6: 2.447, 7: 2.365, 8: 2.306, 9: 2.262, 10: 2.228, 11: 2.201,
        12: 2.179, 13: 2.160, 14: 2.145, 15: 2.131, 16: 2.120, 17: 2.110, 18: 2.101, 19: 2.093, 20: 2.086, 25: 2.060, 30: 2.042}


def t_crit(df):
    """Two-sided 95 % Student t critical value (table; the next lower tabulated df between entries, 1.96 beyond 30)."""
    if df < 1:
        return None
    return T975[max(k for k in T975 if k <= df)] if df <= 30 else 1.96


def mean_ci(xs):
    """(n, mean, sd, lo, hi) with a 95 % t interval; lo/hi None for n < 2."""
    xs = _clean(xs)
    n = len(xs)
    if n == 0:
        return 0, None, None, None, None
    mu = statistics.fmean(xs)
    if n < 2:
        return n, mu, None, None, None
    sd = statistics.stdev(xs)
    h = t_crit(n - 1) * sd / math.sqrt(n)
    return n, mu, sd, mu - h, mu + h


def pool_pairs(pairs, margins, min_blocks=3):
    """Pool paired quantities over blocks. pairs: list of (a_metrics, b_metrics). Per criterion: n, mean, 95 % interval, and a
    verdict: pass when the whole interval is within the margin, fail when it is entirely above, else inconclusive
    (always inconclusive below `min_blocks` blocks). The failsafe criterion is exact: pass only if no block had a trip."""
    vals = [criteria_values(a, b) for a, b in pairs]
    out = []
    for key, name, mkey, unit in CRITERIA:
        xs = [v[key] for v in vals if v.get(key) is not None]
        n, mu, sd, lo, hi = mean_ci(xs)
        lim = margins[mkey]
        if key == "failsafe_trips":
            verdict = "inconclusive" if not xs else ("fail" if max(xs) > lim else ("pass" if n >= min_blocks else "inconclusive"))
        elif n < min_blocks or lo is None:
            verdict = "inconclusive"
        else:
            verdict = "pass" if hi <= lim + 1e-9 else ("fail" if lo > lim else "inconclusive")
        out.append({"key": key, "name": name, "n": n, "mean": mu, "sd": sd, "lo": lo, "hi": hi, "limit": lim, "unit": unit,
                    "verdict": verdict, "values": xs})
    return out


def pooled_diffs(pairs):
    """[(label, n, mean, lo, hi)] of B - A for PAIR_METRICS over the pairs."""
    out = []
    for label, key, nd, _ in PAIR_METRICS:
        n, mu, sd, lo, hi = mean_ci([(b.get(key) - a.get(key)) if a.get(key) is not None and b.get(key) is not None else None for a, b in pairs])
        out.append((label, n, mu, lo, hi, nd))
    return out


def decision_table(rows):
    L = ["| criterion | margin | value | verdict |", "|---|---|---|---|"]
    for c in rows:
        v = c.get("value", c.get("mean"))
        iv = "" if c.get("lo") is None else f" (95 % CI {c['lo']:.2f} .. {c['hi']:.2f}, n={c['n']})"
        L.append(f"| {c['name']} | <= {c['limit']:g} {c['unit']} | {fmt(v, 2)}{iv} | **{c['verdict']}** |")
    return L


def result_cols(blocks):
    return [(f"b{b['block']} {r['role']} {r['arm']}", r) for b in blocks for r in b["results"]]


def write_compare(outdir, blocks, args, meta=None, arms_info=None):
    flat = []
    for b in blocks:
        for r in b["results"]:
            row = {"block": b["block"], "role": r["role"], "arm": r["arm"], "pos": r["pos"], "valid": int(r["valid"]),
                   "problem": r.get("problem") or "", "flags": ",".join(r.get("flags", []))}
            row.update(r["metrics"])
            row.update({f"common_{k}": v for k, v in (r.get("common") or {}).items()})
            flat.append(row)
    fields = list(dict.fromkeys(k for row in flat for k in row))
    write_csv(outdir / "compare.csv", fields, flat)
    light = [{"block": b["block"], "order": b["order"], "seed": b["seed"], "ref": b.get("ref"), "decisions": b.get("decisions"),
              "order_limited": b.get("order_limited", False),
              "results": [{k: r.get(k) for k in ("arm", "kind", "role", "pos", "label", "valid", "problem", "flags", "metrics", "common",
                                                 "start", "start_state")} for r in b["results"]]} for b in blocks]
    (outdir / "compare-blocks.json").write_text(json.dumps({"meta": meta or {}, "margins": getattr(args, "margins_loaded", DEFAULT_MARGINS),
                                                            "blocks": light}, indent=1, default=str))
    cols = result_cols(blocks)
    nf = max([r["metrics"].get("fans", 0) for _, r in cols] or [0])
    ex = [x for x in (meta or {}).get("experiment", [])]
    L = ["# FanPilot policy comparison", "",
         f"Model `{args.model}`; arms {', '.join(a for a in (meta or {}).get('arm_names', []))}; {args.compare_minutes:g} min scored workload "
         f"+ {args.tail_min:g} min recovery tail per arm; {len(blocks)} block(s), block order `{args.block_order}` "
         f"(block seed {args.block_seed}); workload seed {args.seed} (+ block number - 1: the same trace inside a block, a new one per block); "
         f"n_predict {args.n_predict}.", ""]
    L += ["Workload per arm (identical within a block; **requests arrive at fixed clock times** from the seeded schedule, a slower "
          "policy queues them, `queue_s` is recorded): cold start, long-prompt prefill, chat-like traffic, idle, bursts of 3-4 "
          f"back-to-back requests, sustained ~{SUSTAINED_DUTY * 100:.0f} % duty, then the **band phase** (~{args.band_duty * 100:.0f} % busy "
          f"with natural bursts, about 15-20 W SoC, aiming to hold the chip in {BAND_LO_C:g}-{BAND_HI_C:g} C). Phase boundaries: "
          "`phases-compare.csv` and the `phase` column of the samples. Each arm is scored over the same duration; "
          "a failsafe trip is recorded but only one active for more than "
          f"{args.failsafe_abort_s:g} s without a break ends an arm.", ""]
    if ex:
        L += ex + [""]
    rooms = [r["metrics"].get("room_c") for _, r in cols if r["metrics"].get("room_c") is not None]
    L += [f"Room temperature: {args.room_c:g} C (entered with --room-c; the proxy below is still recorded)." if args.room_c is not None else
          (f"Room temperature proxy (Trackpad Actuator during the matched idle before each arm): {', '.join(f'{x:.1f}' for x in rooms)} C. "
           "It is slightly cooled by the fans, so it is a proxy, not an intake-air reading." if rooms else
           "**No room temperature recorded** (the Trackpad Actuator sensor was not read; pass `--room-c`)."), ""]
    L += [f"Goals: chip <= {CHIP_LIMIT_C:g} C, battery <= {COMPARE_BATT_C:g} C, long life of chip, battery and fans (noise ignored).", ""]
    margins = getattr(args, "margins_loaded", DEFAULT_MARGINS)
    L += ["## Decisions (pre-declared margins)", "",
          f"Margins: {json.dumps(margins)}. Pass = every criterion within its margin; fail = any outside; inconclusive = an arm "
          "aborted, was deferred or order-limited, or a quantity is missing. A single block is not evidence about the policy: "
          "pool 3 or more with `--summarize`.", ""]
    for b in blocks:
        for role, d in (b.get("decisions") or {}).items():
            L += [f"### Block {b['block']} (order {' then '.join(b['order'])}): {d['b']} vs {d['a']}: **{d['overall'].upper()}**", ""]
            if d["reason"]:
                L += [f"Reason: {d['reason']}", ""]
            L += decision_table(d["criteria"]) + [""]
    L += ["## Paired differences (B - A, every block listed)", ""]
    pr = [(b, b["results"]) for b in blocks if len(b["results"]) >= 2]
    if pr:
        L += ["| metric | " + " | ".join(f"b{b['block']} A | b{b['block']} B | B-A" for b, _ in pr) + " |", "|---|" + "---|---|---|" * len(pr)]
        for label, key, nd, _ in PAIR_METRICS:
            cells = []
            for b, rs in pr:
                a, bb = next((r for r in rs if r["role"] == "A"), None), next((r for r in rs if r["role"] == "B"), None)
                av, bv = (a or {}).get("metrics", {}).get(key), (bb or {}).get("metrics", {}).get(key)
                cells += [fmt(av, nd), fmt(bv, nd), fmt(bv - av, nd) if av is not None and bv is not None else "-"]
            L.append(f"| {label} | " + " | ".join(cells) + " |")
        L.append("")
    L += ["## All metrics per run", ""]
    L += ["| metric | " + " | ".join(c[0] for c in cols) + " |", "|" + "---|" * (len(cols) + 1)]
    for label, key, nd in METRIC_ROWS:
        if label.startswith("## "):
            L.append(f"| **{label[3:]}** |" + " |" * len(cols))
        elif key is None:
            for i in range(nf):
                for fl, fk, fnd in FAN_ROWS:
                    L.append(f"| fan {i}: {fl} | " + " | ".join(fmt(c[1]["metrics"].get(f"fan{i}_{fk}"), fnd) for c in cols) + " |")
        elif key == "batt_wh_out":
            L.append(f"| {label} | " + " | ".join(
                "-" if c[1]["metrics"].get(key) is None else f"{c[1]['metrics'][key]:.2f} / {fmt(c[1]['metrics'].get('batt_wh_in'), 2)}" for c in cols) + " |")
        elif key == "cooldown_s":
            L.append(f"| {label} | " + " | ".join(fmt(c[1]["metrics"].get(key), nd) for c in cols) + " |")
        else:
            L.append(f"| {label} | " + " | ".join(fmt(c[1]["metrics"].get(key), nd) for c in cols) + " |")
    L.append("| chip goal met (peak <= 80) | " + " | ".join(
        "-" if c[1]["metrics"].get("chip_peak") is None else ("yes" if c[1]["metrics"]["chip_peak"] <= CHIP_LIMIT_C else "NO") for c in cols) + " |")
    L.append("| battery goal met (peak <= 33) | " + " | ".join(
        "-" if c[1]["metrics"].get("batt_peak") is None else ("yes" if c[1]["metrics"]["batt_peak"] <= COMPARE_BATT_C else "NO") for c in cols) + " |")
    comm = [(n, r) for n, r in cols if r.get("common")]
    if comm and any(abs((r["common"].get("span_s") or 0) - (r["metrics"].get("duration_s") or 0)) > 1 for _, r in comm):
        L += ["", "## Equal-work view (an arm ended early: every arm re-scored over the common span)", "",
              "| metric | " + " | ".join(c[0] for c in comm) + " |", "|" + "---|" * (len(comm) + 1)]
        for label, key, nd in (("common span s", "span_s", 0), ("requests completed", "req_ok", 0), ("tokens", "tokens", 0), ("tokens/min", "tok_per_min", 1),
                               ("s to the N-th request (N = fewest completed)", "t_to_n_req_s", 0), ("chip degree-min over 80 C", "chip_degmin_over", 2),
                               ("chip peak C", "chip_peak", 1), ("battery peak C", "batt_peak", 1), ("SoC J per request", "soc_j_per_req", 0)):
            L.append(f"| {label} | " + " | ".join(fmt(c[1]["common"].get(key), nd) for c in comm) + " |")
    L += ["", "## Start state (before every arm: 5 min stable idle, matched to the block reference)", ""]
    L += [f"- {n}: {r.get('start_state', 'not reached')}" for n, r in cols]
    bad = [(r["label"], r["problem"]) for _, r in cols if not r["valid"]]
    L += ["", "## Validity", ""]
    L += [f"- {a}: ABORTED/INVALID: {p}" for a, p in bad] or ["- all runs completed without abort."]
    for b in blocks:
        if b.get("order_limited"):
            L.append(f"- block {b['block']} is **ORDER-LIMITED**: a FanPilot arm ran after a macOS arm and FanPilot could not take over the "
                     f"fans macOS had idle-stopped within --own-wait ({args.own_wait:g} s). The bench never warms the machine to force it. "
                     "Use AB for every block, or accept that BA is limited to the fans macOS leaves spinning.")
    L += ["", "Notes: chip = `highest` sensor aggregate (hot set = the helper failsafe's hot set); both come from the app's snapshot file "
          "(about 1 s) and fall back to `fanpilotctl sensors`. Degree-seconds are time-weighted (sample gaps capped at 3 intervals). "
          "p95 is per sample or per request. Fan starts/stops use <100 RPM = stopped, >=500 RPM = spinning. Mode transitions count changes "
          "of the per-fan mode column (0 auto, 1 manual/held, 3 idle stop). Throughput counts requests completed before the load window "
          "ended, divided by the load minutes. Target reversals: a move of more than 5 % of the fan range one way and then 5 % back, on the "
          "mean fan target; hunting = time when the trailing 60 s hold 3 or more reversals. Settling: seconds from a phase start until the "
          "chip (5-sample median) stays within 2 C of its value at the phase end; phases shorter than 2 min are skipped. Recovery: seconds "
          "after the load ends until chip <= start + 2 C, battery <= start + 1 C and SoC at idle power for 30 s."]
    for name, d in (arms_info or {}).items():
        L.append(f"- arm `{name}`: {d}")
    (outdir / "compare.md").write_text("\n".join(L) + "\n")


def summarize_dirs(dirs, margins_path=None):
    """Pool the paired differences of several run folders (compare-blocks.json) and print the decision table."""
    pairs, rows, groups = [], [], {}
    margins = load_margins(margins_path)
    for d in dirs:
        p = Path(d) / "compare-blocks.json"
        if not p.exists():
            raise SystemExit(f"{p}: not found (run folders from --compare hold compare-blocks.json)")
        data = json.loads(p.read_text())
        for b in data["blocks"]:
            rs = {r["role"]: r for r in b["results"]}
            if "A" not in rs or "B" not in rs:
                continue
            a, bb = rs["A"], rs["B"]
            usable = a["valid"] and bb["valid"] and not b.get("order_limited")
            dec = (b.get("decisions") or {}).get("B") or {}
            rows.append((Path(d).name, b["block"], " then ".join(b["order"]), a["arm"], bb["arm"], usable, dec.get("overall", "-"),
                         criteria_values(a["metrics"], bb["metrics"]) if usable else {}))
            if usable:
                groups.setdefault((a["arm"], bb["arm"]), []).append((add_totals(dict(a["metrics"])), add_totals(dict(bb["metrics"]))))
    L = ["# Pooled paired comparison", "", f"Margins: {json.dumps(margins)}", "",
         "| run | block | order | A | B | usable | block verdict | trips B | loss % | chip deg-min diff | batt peak diff |", "|---|---|---|---|---|---|---|---|---|---|---|"]
    for run, blk, order, an, bn, usable, ov, v in rows:
        L.append(f"| {run} | {blk} | {order} | {an} | {bn} | {'yes' if usable else 'NO'} | {ov} | {fmt(v.get('failsafe_trips'), 0)} | "
                 f"{fmt(v.get('throughput_loss_pct'), 2)} | {fmt(v.get('chip_degmin_over_80_diff'), 2)} | {fmt(v.get('batt_peak_diff_c'), 2)} |")
    for (an, bn), prs in groups.items():
        L += ["", f"## {bn} (B) vs {an} (A): {len(prs)} usable block(s)", ""]
        if len(prs) < 3:
            L += [f"Fewer than 3 usable blocks: no pooled verdict, the per-block rows above are all there is."]
        L += decision_table(pool_pairs(prs, margins)) + ["", "| metric (B - A) | n | mean | 95 % CI |", "|---|---|---|---|"]
        for label, n, mu, lo, hi, nd in pooled_diffs(prs):
            L.append(f"| {label} | {n} | {fmt(mu, nd)} | {'-' if lo is None else f'{lo:.{nd}f} .. {hi:.{nd}f}'} |")
    out = "\n".join(L)
    print(out)
    return out


# --- the FanPilot controller log (per-second Driver / Commanded / demands), joined by timestamp

FP_MAP = {"Driver": "fp_driver", "Commanded (%)": "fp_commanded_pct", "Power Demand (%)": "fp_power_demand_pct",
          "Battery Demand (%)": "fp_batt_demand_pct", "Power Floor (%)": "fp_power_floor_pct", "Mode": "fp_mode",
          "Failsafe Sensor": "fp_failsafe_sensor"}


def read_fanpilot_log(logdir, t_lo, t_hi):
    """Rows (with epoch `t`, local-time Date/Time columns converted) of the FanPilot CSV logs that overlap [t_lo, t_hi]."""
    out, d = [], Path(logdir)
    if not d.is_dir():
        return out
    for f in sorted(d.glob("*.csv")):
        try:
            if f.stat().st_mtime < t_lo - 60:
                continue
            with open(f, newline="", encoding="utf-8") as fh:
                for r in csv.DictReader(fh):
                    try:
                        t = datetime.strptime(f"{r['Date']} {r['Time']}", "%Y-%m-%d %H:%M:%S").timestamp()
                    except (KeyError, ValueError, TypeError):
                        continue
                    if t_lo - 15 <= t <= t_hi + 15:
                        out.append({"t": t, **r})
        except (OSError, UnicodeDecodeError):
            continue
    out.sort(key=lambda r: r["t"])
    return out


def join_fanpilot_log(rows, logrows, max_age=15.0):
    """Attach to every sample row the latest log row at or before it (at most `max_age` s old). Returns rows joined."""
    import bisect
    ts, n = [r["t"] for r in logrows], 0
    for row in rows:
        i = bisect.bisect_right(ts, row["t"]) - 1
        if i >= 0 and row["t"] - ts[i] <= max_age:
            n += 1
            for k, c in FP_MAP.items():
                v = logrows[i].get(k)
                if v not in (None, ""):
                    row[c] = v if c in STR_COLS else to_num(v)
    return n


# --- start-state matching

class Deferred(Exception):
    """The start state could not be matched in time: the arm is not started (never started warm)."""


class NotOwned(Exception):
    pass


FAN_MODE_NAMES = {0: "auto", 1: "manual", 3: "idle stop"}
IDLE_STOP_MSG = "fans idle-stopped by macOS; FanPilot cannot take them over"


def fan_owned(ctl, nfans):
    """[bool per fan]: the helper reports the fan owned (manual and held), from `fanpilotctl status --json`."""
    try:
        fans = parse_status(ctl.json("status", "--json"))[0]
    except Exception:
        return [False] * nfans
    own = {f.get("index"): bool(f.get("owned")) and f.get("mode") != 3 for f in fans}
    return [own.get(i, False) for i in range(max(nfans, len(own)))]


def wait_owned(ctl, nfans, limit):
    """Block until every fan is owned by FanPilot; NotOwned after `limit` s (never warms the machine up)."""
    end = time.time() + limit
    while True:
        own = fan_owned(ctl, nfans)
        if own and all(own):
            return
        if time.time() >= end:
            raise NotOwned(IDLE_STOP_MSG + " (not held: fan " + ", ".join(str(i) for i, o in enumerate(own) if not o) + ")")
        log("waiting for FanPilot to own both fans (" + ", ".join("yes" if o else "no" for o in own) + ")")
        time.sleep(min(2.0, max(0.2, end - time.time())))


def wait_unheld(ctl, limit=60):
    """Until no fan is owned by the helper; re-issues auto all once at half time."""
    end, retried = time.time() + limit, False
    while True:
        held = [i for i, o in enumerate(fan_owned(ctl, 0)) if o]
        if not held:
            return
        if time.time() > end:
            raise RuntimeError(f"fans still held after switching to System: fan {held[0]}")
        if not retried and time.time() > end - limit / 2:
            ctl.auto()
            retried = True
        time.sleep(2)


def recent(rows, now, secs):
    return [r for r in rows if r["t"] >= now - secs]


def macos_idle_state(rows, now, window):
    """macOS's own idle state: every fan idle-stopped (mode 3) for the last window/3 s, or every fan on auto with an RPM
    spread of 150 or less over the last window/2 s. None otherwise (still settling, or a fan is held by someone else)."""
    w = [r for r in recent(rows, now, window / 3) if r.get("fan_modes")]
    modes = [_split(r["fan_modes"], int) for r in w]
    if len(w) >= 3 and all(m and all(x == 3 for x in m) for m in modes):
        return "idle-stop"
    w = [r for r in recent(rows, now, window / 2) if r.get("fan_modes")]
    modes = [_split(r["fan_modes"], int) for r in w]
    if len(w) >= 3 and all(m and all(x == 0 for x in m) for m in modes):
        rp = [_split(r.get("fan_rpms"), float) for r in w]
        if all(max(x[i] for x in rp if i < len(x)) - min(x[i] for x in rp if i < len(x)) <= 150 for i in range(min(len(x) for x in rp))):
            return "auto-stable"
    return None


def match_check(rows, now, args, kind, ref):
    """(ok, reasons, current state). ok needs a full --idle-stable-s window of: chip and hot-set slopes within --slope-tol
    C/min, SoC at idle power, fans owned (FanPilot arms) and, once a block reference exists, chip within --compare-chip-tol,
    battery within --compare-batt-tol and the room proxy within --room-tol of it."""
    W = args.idle_stable_s
    win = [r for r in rows if r["t"] >= now - W and r.get("phase") == "match"]
    cur = {}
    if not win or win[0]["t"] > now - W + 2 * args.sample_interval + 1:
        have = (now - win[0]["t"]) if win else 0
        return False, [f"observing idle {have:.0f}/{W:.0f} s"], cur
    ts = [r["t"] for r in win]
    why = []
    sc = slope_per_min(ts, [r.get("highest") for r in win])
    sh = slope_per_min(ts, [r.get("hotset") for r in win])
    for nm, s in (("chip", sc), ("hot set", sh)):
        if s is None or abs(s) > args.slope_tol:
            why.append(f"{nm} slope {'?' if s is None else f'{s:+.2f}'} C/min (limit {args.slope_tol:g})")
    soc = mean([r.get("soc") for r in win])
    if soc is None or soc > args.idle_soc_w:
        why.append(f"SoC {fmt(soc)} W not idle (limit {args.idle_soc_w:g})")
    last = recent(win, now, max(10.0, min(60.0, W / 3)))
    cur = {"chip": med([r.get("highest") for r in last]), "hot": med([r.get("hotset") for r in last]),
           "batt": med([r.get("battery_max") for r in last]), "room": med([r.get("room_c") for r in last]), "soc": soc,
           "slope_chip": sc, "slope_hot": sh}
    if cur["chip"] is None:
        why.append("no chip reading")
    if ref:
        for key, tol, nm in (("chip", args.compare_chip_tol, "chip"), ("batt", args.compare_batt_tol, "battery"), ("room", args.room_tol, "room proxy")):
            if ref.get(key) is not None and cur.get(key) is not None and abs(cur[key] - ref[key]) > tol:
                why.append(f"{nm} {cur[key]:.1f} C vs block reference {ref[key]:.1f} C (tolerance {tol:g})")
    elif cur["chip"] is not None and cur["chip"] > args.compare_start_temp:
        why.append(f"chip {cur['chip']:.1f} C above {args.compare_start_temp:g} C (first arm of the block sets the reference)")
    if kind == "app":
        own = _split(win[-1].get("fan_owned"), int)
        if not own or 0 in own:
            why.append("FanPilot does not own every fan")
    return not why, why, cur


def wait_matched(sampler, args, kind, ref):
    """Wait (sampler running, phase `match`) until the start state is matched. For the macos arm additionally until macOS has its
    own idle state. Raises Deferred after --compare-cooldown-max. Returns (current state, fan idle state, waited s)."""
    began = time.time()
    base_since, last_log = None, 0.0
    poll = min(5.0, max(0.2, args.idle_stable_s / 6.0))
    while True:
        now = time.time()
        if sampler.problem:
            raise RuntimeError(sampler.problem)
        rows = sampler.rows[-int(args.idle_stable_s / max(0.1, args.sample_interval)) - 60:]
        ok, why, cur = match_check(rows, now, args, kind, ref)
        state = None
        if ok:
            base_since = base_since or now
            if kind == "system":
                state = macos_idle_state(rows, now, args.idle_stable_s)
                if state is None:
                    ok, why = False, ["waiting for macOS's own idle state (fans idle-stopped, or stable auto RPM)"]
                elif state == "auto-stable" and now - base_since < args.macos_idle_wait:
                    ok, why = False, [f"auto RPM stable; giving macOS {args.macos_idle_wait - (now - base_since):.0f} s more to idle-stop the fans"]
            else:
                state = "owned"
        else:
            base_since = None
        if ok:
            return cur, state, now - began
        waited = now - began
        if waited >= args.compare_cooldown_max:
            raise Deferred(f"start state not matched within {args.compare_cooldown_max:.0f} s ({'; '.join(why)})")
        if now - last_log >= 60:
            log(f"matching start state ({waited:.0f} s): {'; '.join(why)}")
            last_log = now
        time.sleep(poll)


def fan_state_text(row):
    if not row:
        return "fans unknown"
    rp, md = _split(row.get("fan_rpms"), float), _split(row.get("fan_modes"), int)
    return "; ".join(f"fan {i} {FAN_MODE_NAMES.get(md[i] if i < len(md) else None, 'mode ?')} {r:.0f} RPM" for i, r in enumerate(rp))


def start_text(cur, state, row, waited, ref_used):
    pr = {0: "nominal", 1: "moderate", 2: "heavy", 3: "trapping", 4: "sleeping"}
    bits = [fan_state_text(row), f"chip {fmt(cur.get('chip'))} C, hot set {fmt(cur.get('hot'))} C, battery {fmt(cur.get('batt'))} C, "
            f"room proxy {fmt(cur.get('room'))} C, SoC {fmt(cur.get('soc'))} W idle",
            f"fan state: {state}"]
    if row:
        bits.append(f"charge {fmt(row.get('batt_pct'), 0)} %, external {row.get('batt_ext')}, charging {row.get('batt_charging')}, "
                    f"{fmt(row.get('batt_ma'), 0)} mA, swap {fmt(row.get('swap_used_mb'), 0)} MB, thermal pressure "
                    f"{pr.get(row.get('therm_pressure'), row.get('therm_pressure'))}")
    bits.append(f"matched after {waited:.0f} s" + (f" to block reference chip {fmt(ref_used.get('chip'))} / battery {fmt(ref_used.get('batt'))} / room {fmt(ref_used.get('room'))} C"
                                                     if ref_used else " (first arm: sets the block reference)"))
    return "; ".join(bits)


# --- one arm

def run_arm(ctl, app, arm, blk, role, pos, prev_kinds, variants, args, outdir, ref, fan_max, fan_rng, sch):
    name, kind, _ = arm
    tag = f"b{blk}-{name.replace('#', '_')}"
    res = {"arm": name, "kind": kind, "block": blk, "role": role, "pos": pos, "label": f"b{blk}:{name}", "valid": True,
           "problem": None, "flags": [], "metrics": {}, "common": None, "rows": [], "reqs": [], "fan_max": fan_max, "fan_rng": fan_rng,
           "interval": args.sample_interval}
    power = sensors = sampler = None
    rows, reqs, bounds, stats, t_begin = [], [], [], {}, time.time()
    start = None
    try:
        if kind == "system":
            log(f"=== arm {res['label']}: switching to System control (macOS)")
            if app.state != "system":
                app.apply(variants["system"], "system")
            ctl.auto()
            wait_unheld(ctl)
        else:
            log(f"=== arm {res['label']}: applying the arm's settings (quit app, defaults import, relaunch)")
            app.apply(variants[name], name)
            wait_owned(ctl, len(fan_max), args.own_wait)
        wait_failsafe_clear(ctl, 300)
        power = PowerReader(ctl, args.sample_interval)
        power.start()
        sensors = SensorReader(ctl, args.sensor_interval)
        sensors.start()
        t0 = time.time()
        sampler = ObsSampler(ctl, args.sample_interval, t0, power, sensors, args.snapshot, args.slow_every)
        sampler.track_failsafe, sampler.forbid_manual = True, kind == "system"
        sampler.tag = {"arm": name, "phase": "match"}
        sampler.start()
        log(f"=== arm {res['label']}: waiting for {args.idle_stable_s:.0f} s of stable idle matched to the block reference")
        cur, fstate, waited = wait_matched(sampler, args, kind, ref)
        if kind != "system":  # the fans may have been given back while idling: still ours?
            wait_owned(ctl, len(fan_max), args.own_wait)
        ref_used = dict(ref) if ref else None
        if not ref:
            ref.update(chip=cur["chip"], batt=cur["batt"], room=cur["room"], hot=cur["hot"])
        start = {"chip": cur["chip"], "hot": cur["hot"], "batt": cur["batt"], "room": cur["room"], "soc": cur["soc"],
                 "fan_state": fstate, "waited_s": waited, "chip_tol": args.compare_chip_tol, "batt_tol": args.compare_batt_tol,
                 "idle_soc_w": args.idle_soc_w, "ref": ref_used}
        res["start"] = start
        res["start_state"] = start_text(cur, fstate, sampler.rows[-1] if sampler.rows else None, waited, ref_used)
        res["metrics"].update(start_chip_c=cur["chip"], start_hot_c=cur["hot"], start_batt_c=cur["batt"], start_soc_w=cur["soc"], cooldown_s=waited)
        log(f"=== arm {res['label']}: workload {args.compare_minutes:g} min + {args.tail_min:g} min tail (start chip {fmt(cur['chip'])} C, "
            f"battery {fmt(cur['batt'])} C, room proxy {fmt(cur['room'])} C)")
        run_schedule(args, sampler, name, t0, reqs, bounds, stats, sch)
        if sampler.problem:
            res["problem"] = sampler.problem
    except KeyboardInterrupt:
        res["problem"] = "interrupted"
        raise
    except NotOwned as e:
        res["problem"] = str(e)
        if "system" in prev_kinds:
            res["flags"].append("order-limited")
            res["problem"] += " (ORDER-LIMITED: this FanPilot arm ran after a macOS arm)"
        log(f"arm {res['label']} INVALID: {res['problem']}")
    except Deferred as e:
        res["problem"] = f"DEFERRED, not started: {e}"
        res["flags"].append("deferred")
        log(f"arm {res['label']} {res['problem']}")
    except Exception as e:
        res["problem"] = f"{type(e).__name__}: {e}"
        log(f"arm {res['label']} aborted: {res['problem']}")
    finally:
        if sampler:
            sampler.stop_ev.set()
            sampler.join(10)
            rows = sampler.rows
        if sensors:
            sensors.stop()
        if power:
            power.stop()
        if not res.get("start_state"):
            res["start_state"] = start_text({}, "-", rows[-1] if rows else None, 0, None) if rows else "not reached"
        for q in reqs:
            q["arm"] = name
        if rows:
            lo, hi = rows[0]["t"], rows[-1]["t"]
            lg = read_fanpilot_log(args.fanpilot_log_dir, lo, hi)
            if lg:
                n = join_fanpilot_log(rows, lg)
                lf = list(lg[0].keys())
                write_csv(outdir / f"fanpilot-log-{tag}.csv", lf, lg)
                log(f"joined {n}/{len(rows)} samples with {len(lg)} FanPilot log rows")
            else:
                res["flags"].append("no FanPilot log rows for this arm")
        fields = BASE_SAMPLE_FIELDS + sorted({k for r in rows for k in r if k.startswith("T_")})
        write_csv(outdir / f"samples-compare-{tag}.csv", fields, rows)
        write_csv(outdir / f"requests-compare-{tag}.csv", COMPARE_REQUEST_FIELDS, reqs)
        write_csv(outdir / f"schedule-compare-b{blk}.csv", SCHEDULE_FIELDS, [{"at_s": i["at"], "kind": i["kind"], "phase": i["phase"]} for i in sch["items"]])
        with open(outdir / "phases-compare.csv", "a", newline="") as f:
            w = csv.DictWriter(f, fieldnames=["block", "arm", "phase", "start_elapsed", "end_elapsed"])
            if f.tell() == 0:
                w.writeheader()
            for b in bounds:
                w.writerow({"block": blk, "arm": name, "phase": b["phase"], "start_elapsed": round(b["start"] - (rows[0]["t"] if rows else 0), 1),
                            "end_elapsed": round((b["end"] or b["start"]) - (rows[0]["t"] if rows else 0), 1)})
        scored = [r for r in rows if r.get("phase") not in NON_SCORED]
        if scored and stats.get("load_t0"):
            load_end = stats["load_end"]
            res.update(rows=scored, reqs=reqs, scored_t0=stats["load_t0"], load_end=load_end, bounds=bounds)
            res["metrics"].update(score_run(scored, reqs, fan_max, args.sample_interval, load_s=load_end - stats["load_t0"], load_end=load_end,
                                            start=start, fan_rng=fan_rng, room_c=args.room_c if args.room_c is not None else (start or {}).get("room"),
                                            bounds=bounds, itl_gaps=stats.get("itl_gaps")))
            add_totals(res["metrics"])
        res["valid"] = res["problem"] is None
    return res


def warm_up(args):
    """Loads the model, proves the long prompt fits, and measures the service time of each request kind (seconds): the fixed-clock
    schedule is planned from these, once, for every arm."""
    log("warm-up: loading the model, checking the long prompt fits, timing each request kind")
    stream_completion(args.url, args.model, build_prompt(200), 8, args.seed, args.request_timeout)
    est = {}
    for kind, (chars, npred) in req_kinds(args).items():
        t = time.time()
        stream_completion(args.url, args.model, build_prompt(chars), npred, args.seed, args.request_timeout)
        est[kind] = round(time.time() - t, 2)
    log(f"service time estimates: {est}")
    return est


def restore_app(app, ctl, backup, was_running):
    """Always: quit the app, put back the original defaults, relaunch if it was running. Ignores Ctrl-C meanwhile."""
    old = signal.signal(signal.SIGINT, signal.SIG_IGN)
    try:
        log("restoring the original FanPilot settings")
        app.quit()
        ctl.auto()
        app.apply(backup, "original", relaunch=was_running)
        log("original settings restored" + (" and the app relaunched" if was_running else " (the app was not running)"))
    except Exception as e:
        log(f"RESTORE FAILED: {e}. Restore by hand: quit FanPilot, then run: defaults import {APP_DOMAIN} <run folder>/app-settings-original.plist")
        raise
    finally:
        signal.signal(signal.SIGINT, old)


def gather_meta(ctl, args):
    """Versions and settings that define the experiment (read-only commands)."""
    def sh(*cmd):
        try:
            return subprocess.run(list(cmd), capture_output=True, text=True, timeout=10).stdout.strip()
        except Exception:
            return ""
    meta = {"macos": sh("sw_vers", "-productVersion"), "model": sh("sysctl", "-n", "hw.model"), "started": datetime.now().isoformat(timespec="seconds")}
    try:
        meta["app_version"] = plistlib.loads((Path(args.app_path) / "Contents/Info.plist").read_bytes()).get("CFBundleShortVersionString")
    except Exception:
        meta["app_version"] = None
    try:
        meta["helper"] = ctl.run("status").stdout.splitlines()[0]
    except Exception:
        meta["helper"] = None
    pm = sh("pmset", "-g")
    meta["power_mode"] = ";".join(l.strip() for l in pm.splitlines() if re.search(r"lowpowermode|powermode|sleep|displaysleep", l))
    meta["pmset_batt"] = sh("pmset", "-g", "batt")
    return meta


def print_compare_plan(args, arms, orig=None, variants=None):
    blocks = plan_blocks(args, arms)
    per_load = args.compare_minutes * 60
    tail = args.tail_min * 60
    n_arms = len(blocks) * len(arms)
    lo = 90 + n_arms * (args.idle_stable_s + per_load + tail + 20)
    hi = 90 + n_arms * (args.compare_cooldown_max + args.macos_idle_wait + per_load + tail + 20)
    print(f"Compare plan: model={args.model} url={args.url} ctl={args.ctl} app={args.app_path}")
    print(f"  arms (A first): {', '.join(f'{chr(65 + i)}={a[0]} ({a[1]})' for i, a in enumerate(arms))}")
    print(f"  blocks: {len(blocks)}, order {args.block_order}" + (f" (block seed {args.block_seed})" if args.block_order == "random" else "") +
          "; per block: " + "; ".join(f"b{b} = " + " then ".join(arms[i][0] for i in o) for b, o in blocks))
    print(f"  workload per arm: {args.compare_minutes:g} min scored + {args.tail_min:g} min idle recovery tail; seed {args.seed} (+ block - 1), "
          f"the same trace for both arms of a block, requests at FIXED clock times (queue delay recorded)")
    est = {"est": REQ_EST_S}
    print(f"  expected load per phase (estimates: service seconds {REQ_EST_S}, SoC {EST_IDLE_W:g} W idle / {EST_BUSY_W:g} W busy; a real run "
          f"measures the service times in the warm-up; planned rolling busy fraction capped at --max-duty {args.max_duty:g}):")
    t = 0.0
    for n, m, busy, w in simulate_plan(args):
        extra = ""
        if n == "band":
            extra = f"   <- band phase: aim 15-20 W average, chip in {BAND_LO_C:g}-{BAND_HI_C:g} C ({m / 60:.1f} min)"
        print(f"  phase {n:<10} {m:6.0f}s  from {t / 60:5.1f} min  busy ~{busy * 100:3.0f} %  avg SoC ~{w:4.1f} W{extra}")
        t += m if n != "total" else 0
    print(f"  before EVERY arm: {args.idle_stable_s:.0f} s of stable idle (chip and hot-set slopes within {args.slope_tol:g} C/min, SoC <= {args.idle_soc_w:g} W), "
          f"chip within {args.compare_chip_tol:g} C, battery within {args.compare_batt_tol:g} C and room proxy within {args.room_tol:g} C of the block reference "
          f"(the first arm sets it; chip < {args.compare_start_temp:g} C); the macos arm also waits for macOS's own idle state (fans idle-stopped, or stable auto RPM "
          f"after {args.macos_idle_wait:g} s); no match within {args.compare_cooldown_max:.0f} s = the arm is DEFERRED, never started warm")
    print(f"  FanPilot arms: settings applied (quit app, defaults import, relaunch); both fans must be owned by FanPilot (wait up to --own-wait "
          f"{args.own_wait:g} s). A FanPilot arm after a macOS arm may fail this (macOS idle-stops the fans and FanPilot cannot take over idle-stopped fans): "
          f"the block is then marked ORDER-LIMITED and reported, the machine is never heated to force it")
    print(f"  failsafe: a trip is recorded (count, seconds, peak) but only a failsafe active continuously > {args.failsafe_abort_s:g} s aborts an arm")
    print(f"  sampling every {args.sample_interval:g} s: app snapshot file + 1 `fanpilotctl status --json` per sample, `sensors --all --json` every "
          f"{args.sensor_interval:g} s on a background thread (each call takes ~2 s), the power stream, battery/disk/swap/thermal pressure every {args.slow_every} samples; "
          f"FanPilot controller log joined from {args.fanpilot_log_dir}")
    print(f"  margins: {json.dumps(load_margins(args.margins))}")
    print(f"  the bench never holds or sets fans in any arm; app settings are restored at the end (backup in the run folder)")
    print(f"Estimated wall time: {fmt_dur(lo)} (matches at once) to {fmt_dur(hi)} (every start match takes the full timeout)")
    for k, s in (variants or {}).items():
        print(f"  settings '{k}': {describe_settings(s)}")
    print(f"Output: {args.out}")


def run_compare(args, app=None):
    arms = resolve_arms(args)
    ctl = Ctl(args.ctl)
    app = app or AppControl(args.app_path)
    outdir = Path(args.out)
    outdir.mkdir(parents=True, exist_ok=True)
    r = ctl.run("status")
    if r.returncode != 0:
        raise SystemExit(f"'fanpilotctl status' failed ({r.stderr.strip() or r.stdout.strip()}); is the helper installed?")
    args.margins_loaded = load_margins(args.margins)
    backup_path = outdir / "app-settings-original.plist"
    backup = app.export(backup_path)
    if SETTINGS_KEY not in backup:
        raise SystemExit(f"no {SETTINGS_KEY} in the app defaults; start FanPilot once first")
    orig = settings_of(backup)
    was_running = app.is_running()
    variants = {"system": with_settings(backup, variant_settings(orig, "system"))}
    for n, kind, pol in arms:
        if kind == "app":
            variants[n] = with_settings(backup, variant_settings(orig, "app", pol))
    info = {k: describe_settings(settings_of(v)) for k, v in variants.items()}
    log(f"original settings backed up to {backup_path}")

    def on_signal(signum, _frame):
        raise KeyboardInterrupt(f"signal {signum}")
    for sg in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sg, on_signal)

    fans0 = read_fans(ctl)
    fan_max = [f.get("maxRPM") for f in fans0]
    fan_rng = [(f.get("minRPM") or 0.0, f.get("maxRPM") or 0.0) for f in fans0]
    meta = gather_meta(ctl, args)
    meta.update(arm_names=[a[0] for a in arms], seed=args.seed, block_seed=args.block_seed, block_order=args.block_order,
                blocks=args.blocks, compare_minutes=args.compare_minutes, tail_min=args.tail_min, model=args.model, fan_max=fan_max,
                experiment=[f"Versions: macOS {meta.get('macos')}, {meta.get('model')}, FanPilot app {meta.get('app_version')}, helper {meta.get('helper')}. "
                            f"Power: {meta.get('pmset_batt', '').splitlines()[-1] if meta.get('pmset_batt') else '?'}; {meta.get('power_mode')}."])
    plan = plan_blocks(args, arms)
    blocks = []
    try:
        est = warm_up(args)
        meta["service_estimates_s"] = est
        for blk, order in plan:
            seed = args.seed + blk - 1
            sch = build_schedule(args, seed, est)
            block = {"block": blk, "order": [arms[i][0] for i in order], "seed": seed, "results": [], "ref": {}, "decisions": {}}
            blocks.append(block)
            prev = []
            for pos, ai in enumerate(order):
                role = chr(65 + ai)
                res = run_arm(ctl, app, arms[ai], blk, role, pos, prev, variants, args, outdir, block["ref"], fan_max, fan_rng, sch)
                prev.append(arms[ai][1])
                block["results"].append(res)
                if "order-limited" in res["flags"]:
                    block["order_limited"] = True
                common_view(block["results"])
                write_compare(outdir, blocks, args, meta, info)
                log(f"arm {res['label']} done: {'ok' if res['valid'] else 'INVALID: ' + str(res['problem'])}")
            block["results"].sort(key=lambda x: x["role"])
            a = block["results"][0]
            for b in block["results"][1:]:
                block["decisions"][b["role"]] = decide_pair(a, b, args.margins_loaded)
            for x in block["results"]:
                x.pop("rows", None), x.pop("reqs", None)
            write_compare(outdir, blocks, args, meta, info)
    except KeyboardInterrupt:
        log("interrupted")
    finally:
        try:
            restore_app(app, ctl, backup, was_running)
        finally:
            if blocks:
                write_compare(outdir, blocks, args, meta, info)
    log(f"results in {outdir}")
    return blocks


# --- read-only probes and the observer's own overhead

def probe_sources(args):
    """Run each measurement source once and print what was parsed (read-only)."""
    ctl = Ctl(args.ctl)
    d = ctl.json("sensors", "--all", "--json")
    s = parse_sensors_all(d)
    print(f"sensors --all: {len(s['temps'])} valid sensors, aggregates {json.dumps({k: round(v, 1) for k, v in s['agg'].items() if _num(v)})}")
    print(f"  room proxy ({ROOM_NAME}): {s['room']}; gpu_max {fmt(s['gpu_max'])}, battery_max {fmt(s['battery_max'])}")
    print("  sample columns: " + ", ".join(f"{k}={v}" for k, v in list(s['temps'].items())[:12]) + f", ... ({len(s['temps'])} total)")
    print("snapshot:", json.dumps(read_snapshot(args.snapshot)))
    fans, fs = parse_status(ctl.json("status", "--json"))
    print(f"status --json: failsafe {fs}; " + "; ".join(f"fan {f.get('index')} mode {f.get('mode')} owned {f.get('owned')} pending {f.get('releasePending')} fault {f.get('fbad')} "
                                                        f"actual {fmt(f.get('actualRPM'), 0)} target {fmt(f.get('targetRPM'), 0)}" for f in fans))
    print("list --json:", json.dumps([{k: f.get(k) for k in ("index", "mode", "actualRPM", "targetRPM", "minRPM", "maxRPM")} for f in read_fans(ctl)]))
    print("power --count 1 --json:", ctl.run("power", "--count", "1", "--json").stdout.strip())
    for cmd, parse in SLOW_SOURCES:
        r = subprocess.run(list(cmd), capture_output=True, text=True, timeout=SH_TIMEOUT)
        print(f"{' '.join(cmd[:3])}: {json.dumps(parse(r.stdout))}")
    print("pmset -g batt:", subprocess.run(["pmset", "-g", "batt"], capture_output=True, text=True).stdout.strip().replace("\n", " | "))
    now = time.time()
    lg = read_fanpilot_log(args.fanpilot_log_dir, now - 120, now)
    print(f"FanPilot log ({args.fanpilot_log_dir}): {len(lg)} rows in the last 2 min" +
          (f"; latest: {json.dumps({FP_MAP[k]: lg[-1].get(k) for k in FP_MAP})}" if lg else ""))


def observer_overhead(args):
    """Idle cost of the observer: SoC and system W (power stream) with nothing running versus the full sampler, twice each,
    plus the CPU seconds per second the sampler and its child processes use. Run it on an idle machine."""
    import resource
    ctl = Ctl(args.ctl)
    secs = args.observer_overhead
    power = PowerReader(ctl, 1.0)
    power.start()
    time.sleep(3)
    res = {"off": [], "on": []}
    cpu = {}
    for label in ("off", "on", "off", "on"):
        log(f"observer {label}: {secs:.0f} s")
        sensors = sampler = None
        c0 = time.process_time() + sum(resource.getrusage(resource.RUSAGE_CHILDREN)[:2])
        began = time.time()
        if label == "on":
            sensors = SensorReader(ctl, args.sensor_interval)
            sensors.start()
            sampler = ObsSampler(ctl, args.sample_interval, began, power, sensors, args.snapshot, args.slow_every)
            sampler.start()
        got = []
        while time.time() < began + secs:
            time.sleep(1.0)
            p = power.get()
            if p and p.get("soc") is not None:
                got.append((p["soc"], p.get("system")))
        if sampler:
            sampler.stop_ev.set()
            sampler.join(10)
            sensors.stop()
            time.sleep(2.5)  # let an in-flight sensors call finish before the next window
        used = time.process_time() + sum(resource.getrusage(resource.RUSAGE_CHILDREN)[:2]) - c0
        res[label].append((mean([g[0] for g in got]), mean([g[1] for g in got]), len(got)))
        if label == "on":
            cpu.setdefault("on", []).append(used / secs)
    power.stop()
    off_soc, on_soc = mean([x[0] for x in res["off"]]), mean([x[0] for x in res["on"]])
    off_sys, on_sys = mean([x[1] for x in res["off"]]), mean([x[1] for x in res["on"]])
    print(f"observer overhead ({secs:.0f} s windows, off/on/off/on; interval {args.sample_interval:g} s, sensors every {args.sensor_interval:g} s, slow every {args.slow_every}):")
    print(f"  SoC W  off {fmt(off_soc, 2)}  on {fmt(on_soc, 2)}  delta {fmt(None if off_soc is None or on_soc is None else on_soc - off_soc, 2)}")
    print(f"  system W off {fmt(off_sys, 2)}  on {fmt(on_sys, 2)}  delta {fmt(None if off_sys is None or on_sys is None else on_sys - off_sys, 2)}")
    print(f"  observer CPU: {1000 * mean(cpu['on']):.0f} ms of CPU per second (this process plus its fanpilotctl/ioreg children)")
    print("  windows (SoC W): " + ", ".join(f"{k} {fmt(v[0], 2)}" for k in res for v in res[k]))
    print("  The window-to-window noise of an idle SoC (a few tenths of a W) limits what a delta can show; trust the CPU figure.")
    if (off_soc or 0) > args.idle_soc_w:
        print(f"  WARNING: the machine was not idle (SoC {off_soc:.1f} W): this delta is not an idle overhead.")


# ---------------------------------------------------------------- self-test

FAKE_CTL = r'''#!{py}
import json, os, sys, time, random, signal
d = os.path.dirname(os.path.abspath(__file__))
state = os.path.join(d, "mode")
def flag(n): return os.path.exists(os.path.join(d, n))
def setmode(m): open(state, "w").write(m)
def getmode():
    try: return open(state).read()
    except OSError: return "auto"
def target():
    try: return float(open(os.path.join(d, "target")).read())
    except OSError: return 2000.0
a = sys.argv[1:]
if a[:1] == ["sensors"]:
    try: load = float(open(os.path.join(d, "load")).read())
    except (OSError, ValueError): load = 1.0
    if flag("load_model"):
        fan = 30 if getmode() == "auto" else (target() - 2000) / 40
        hot = 45 + load * (65 - 0.35 * fan)
    else:
        hot = 60 if getmode() == "auto" else 55
    print(json.dumps({{"aggregates": {{"averageCPU": hot-5, "computerAverage": hot-8, "failsafeHotSet": hot,
        "highest": hot, "highestCPU": hot-2}}, "sensors": [
        {{"key": "Tp01", "id": "a", "name": "CPU 1", "area": "cpu", "celsius": hot-2, "valid": True}},
        {{"key": "Tg01", "id": "b", "name": "GPU 1", "area": "gpu", "celsius": hot-4, "valid": True}},
        {{"key": "TCMb", "id": "e", "name": "x", "area": "other", "celsius": hot+30, "valid": True}},
        {{"key": "TVD0", "id": "f", "name": "y", "area": "other", "celsius": hot+20, "valid": True}},
        {{"key": "TCMz", "id": "z", "area": "other", "celsius": 81.5, "valid": True}},
        {{"key": "TVMR", "id": "v", "area": "other", "celsius": 80.25, "valid": True}},
        {{"key": "TVMr", "id": "w", "area": "other", "celsius": 70.25, "valid": True}},
        {{"key": "TB0T", "id": "c", "name": "Battery", "area": "battery", "celsius": 30.5, "valid": True}},
        {{"key": "Tp9", "id": "g", "name": "Palm", "area": "palmRest", "celsius": 28.0, "valid": True}},
        {{"key": "Ts1P", "id": "h", "name": "Trackpad Actuator", "area": "other", "celsius": 24.0, "valid": True}},
        {{"key": "Tx", "id": "d", "name": "Dead", "area": "gpu", "celsius": None, "valid": False}}]}}))
elif a[:1] == ["list"]:
    rpm = 2300 if getmode() == "auto" else 4000
    print(json.dumps({{"fans": [{{"index": i, "actualRPM": rpm + 10*i, "minRPM": 2000, "maxRPM": 6000,
                                 "targetRPM": target(), "mode": 0 if getmode() == "auto" else 1}}
                                for i in range(2)], "monitorOnly": False}}))
elif a[:1] == ["status"] and "--json" in a:
    held = flag("held_by_app")
    rpm = 4000 if held else 2300
    print(json.dumps({{"failsafe": {{"active": flag("failsafe")}}, "ok": True, "dict": 0, "fans": [
        {{"index": i, "actualRPM": rpm + 10 * i, "minRPM": 2000, "maxRPM": 6000, "targetRPM": 4000 if held else 2000,
         "mode": 1 if held else 0, "owned": held, "releasePending": False, "fbad": False}} for i in range(2)]}}))
elif a[:1] == ["status"]:
    held = flag("held_by_app")
    print("FanPilot helper 1.0 (protocol 1)")
    print("#    Name         Min   Max   Now    Target Mode    Held   Lease ")
    for i, n in enumerate(("Left Fan", "Right Fan")):
        print("%-4d %-12s 2000  6000  2300   2000   %-7s %-6s %s" % (i, n, "manual" if held else "auto",
              "yes" if held else "no", "25 s" if held else "-"))
    print("\nFailsafe: inactive (trips at 100 C)")
elif a[:1] == ["power"]:
    iv = float(a[a.index("--interval")+1]) if "--interval" in a else 1.0
    while True:
        try: ld = float(open(os.path.join(d, "load")).read())
        except (OSError, ValueError): ld = 1.0
        soc = 8 + 20 * ld + random.random() * 0.3 if flag("load_model") else 20 + random.random()
        print(json.dumps({{"t": time.time(), "soc": soc, "cpu": 12.0, "gpu": 6.0, "ane": 0.0,
                          "dram": 2.0, "system": None if random.random() < .2 else 35.0}}), flush=True)
        time.sleep(iv)
elif a[:2] == ["set", "all"]:
    setmode("fixed")
    open(os.path.join(d, "target"), "w").write(str(2000 + 4000 * float(a[2].rstrip("%")) / 100))
    signal.signal(signal.SIGTERM, lambda *x: (setmode("auto"), sys.exit(0)))
    if flag("lose_control"):
        time.sleep(2); setmode("auto"); sys.exit(1)
    time.sleep(float(a[a.index("--hold")+1])); setmode("auto")
elif a[:2] == ["auto", "all"]:
    setmode("auto")
    open(os.path.join(d, "target"), "w").write("2000")
else:
    sys.exit(2)
'''


def self_test():
    import http.server
    import socketserver
    seen, busy, loadfile = [], [], []

    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            seen.append(body)
            t = time.time()
            busy.append((t, t + 0.25))
            frac = sum(min(e, t + 0.25) - max(s_, t - 0.75) for s_, e in busy if e > t - 0.75)
            if loadfile:
                loadfile[0].write_text(str(min(1.0, frac)))
            tm = {"prompt_n": 1500, "prompt_per_second": 400.0, "predicted_n": body["n_predict"], "predicted_per_second": 50.0}
            if body.get("stream"):  # SSE like llama-server: one chunk per token, the last one carries the timings
                time.sleep(0.1)
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                for i in range(5):
                    self.wfile.write(b"data: " + json.dumps({"content": "x", "stop": False}).encode() + b"\n\n")
                    self.wfile.flush()
                    time.sleep(0.03)
                self.wfile.write(b"data: " + json.dumps({"content": "", "stop": True, "timings": tm}).encode() + b"\n\n")
                return
            time.sleep(0.25)
            out = json.dumps({"content": "x", "timings": tm}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)

    global FAN_GRACE
    FAN_GRACE = 1.0
    srv = socketserver.ThreadingTCPServer(("127.0.0.1", 0), H)
    srv.daemon_threads = True
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    with tempfile.TemporaryDirectory() as td:
        ctl = Path(td) / "fakectl"
        ctl.write_text(FAKE_CTL.format(py=sys.executable))
        ctl.chmod(0o755)
        out = Path(td) / "out"
        loadfile.append(Path(td) / "load")
        args = parse_args(["--model", "mock", "--url", f"http://127.0.0.1:{srv.server_address[1]}",
                           "--ctl", str(ctl), "--configs", "auto,50", "--duration", "6", "--cooldown-max", "3",
                           "--sample-interval", "0.5", "--cold-window", "2", "--eq-window", "3",
                           "--n-predict", "16", "--out", str(out), "--yes"])
        results = run_all(args)
        assert set(results) == {"auto", "50"}, results.keys()
        for cfg in ("auto", "50"):
            with open(out / f"samples-{cfg}.csv") as f:
                rows = list(csv.DictReader(f))
            assert len(rows) >= 5, f"too few samples: {len(rows)}"
            last = rows[-1]
            assert last["hotset"] and last["gpu_max"] and last["battery_max"] and last["soc"], last
            with open(out / f"requests-{cfg}.csv") as f:
                rq = list(csv.DictReader(f))
            assert len(rq) >= 5 and all(r["ok"] == "1" for r in rq)
        assert float(rows[-1]["fan_rpm_mean"]) > 3000, "fixed config should show higher fake RPM"
        sj = json.loads((out / "summary.json").read_text())["configs"]
        for s in sj.values():
            assert abs(s["eq_gen_tps"] - 50.0) < 1e-6 and abs(s["cold_prompt_tps"] - 400.0) < 1e-6, s
            assert s["tokens_per_joule"] and s["tokens_per_joule"] > 0 and s["soc_w_mean"] > 19, s
        assert abs(sj["50"]["eq_gen_vs_auto_pct"] - 100.0) < 1e-6
        md = (out / "summary.md").read_text()
        assert "| auto |" in md and "| 50 |" in md
        assert all(b["model"] == "mock" and b["cache_prompt"] is False and b["temperature"] == 0 for b in seen)
        assert (Path(td) / "mode").read_text() == "auto", "auto must be restored"
        assert all(s["valid"] for s in sj.values()) and "## Verdict" in md and "TCMb max" in md
        assert abs(sj["50"]["TCMb_max"] - 85) < 1e-6 and sj["50"]["hotset_ge100"] == 0, sj["50"]
        assert sj["auto"]["fan_pct_mean"] is not None
        base = ["--model", "mock", "--url", f"http://127.0.0.1:{srv.server_address[1]}", "--ctl", str(ctl),
                "--duration", "6", "--cooldown-max", "3", "--sample-interval", "0.5", "--cold-window", "2",
                "--eq-window", "3", "--n-predict", "16", "--yes"]

        # refusal while the app holds the fans
        (Path(td) / "held_by_app").write_text("1")
        try:
            run_all(parse_args(base + ["--configs", "auto", "--out", str(Path(td) / "o2")]))
            raise AssertionError("expected refusal while fans are held")
        except SystemExit as e:
            assert HELD_MSG in str(e), e
        try:
            run_calibrate(parse_args(base + ["--calibrate", "--out", str(Path(td) / "o2")]))
            raise AssertionError("expected calibrate refusal while fans are held")
        except SystemExit as e:
            assert HELD_MSG in str(e), e
        (Path(td) / "held_by_app").unlink()

        # minimum fixed percentage
        for bad in ("0", "29", "auto,10"):
            try:
                parse_configs(bad)
                raise AssertionError(f"{bad} should be rejected")
            except SystemExit:
                pass
        assert parse_configs("auto,30,100") == ["auto", "30", "100"]

        # lost control: the holder exits mid-config; that config is invalid, the next one still runs
        (Path(td) / "lose_control").write_text("1")
        o3 = Path(td) / "o3"
        res = run_all(parse_args(base + ["--configs", "60,auto", "--out", str(o3)]))
        (Path(td) / "lose_control").unlink()
        assert res["60"]["valid"] is False and "lost control" in res["60"]["invalid_reason"], res["60"]
        assert res["auto"]["valid"] is True
        assert (Path(td) / "mode").read_text() == "auto"
        md3 = (o3 / "summary.md").read_text()
        assert "60 INVALID" in md3 and "Invalid configs" in md3
        assert json.loads((o3 / "summary.json").read_text())["verdict"]["best_config"] == "auto"

        # fan state that does not match the config (target far from the request) is also caught
        assert fan_mismatch("50", [{"index": 0, "mode": 1, "minRPM": 2000, "maxRPM": 6000, "targetRPM": 4000}]) is None
        assert fan_mismatch("50", [{"index": 0, "mode": 1, "minRPM": 2000, "maxRPM": 6000, "targetRPM": 2000}])
        assert fan_mismatch("auto", [{"index": 0, "mode": 1}]) and fan_mismatch("50", [{"index": 0, "mode": 0}])
        # Shared thermal limits: file parsing, fallbacks, and the ceiling abort clock.
        tdir = Path(tempfile.mkdtemp())
        (tdir / "t.json").write_text('{"target_celsius": 88, "ceiling_celsius": 99}')
        assert thermal_limits(tdir / "t.json") == (88.0, 99.0)
        (tdir / "bad.json").write_text('{"target_celsius": 100, "ceiling_celsius": 90}')
        assert thermal_limits(tdir / "bad.json") == (90.0, 100.0)
        assert thermal_limits(tdir / "missing.json") == (90.0, 100.0)
        # v2 keys, with key-by-key fallback to the documented defaults
        (tdir / "v2.json").write_text('{"version": 2, "chip": {"start_below": 75}, "battery": {"resume_below": 34.5}, '
                                      '"emergency_celsius": 98}')
        c2 = thermal_config(tdir / "v2.json")
        assert c2["chip"] == {"start_below": 75.0, "slow_from": 85.0, "stop_at": 90.0, "resume_below": 80.0}, c2
        assert c2["battery"] == {"slow_from": 35.0, "stop_at": 40.0, "resume_below": 34.5} and c2["emergency_celsius"] == 98.0
        assert thermal_config(tdir / "missing.json") == THERMAL_DEFAULTS
        hs = Sampler(None, 1, 0, None)
        ceiling = thermal_config()["emergency_celsius"]
        fs_s = Sampler(None, 1, 0, None)   # an active failsafe alone starts the abort clock
        fs_s.check_heat(60, now=500, failsafe=True); fs_s.check_heat(60, now=500 + CEILING_ABORT_S + 1, failsafe=True)
        assert fs_s.problem and "failsafe" in fs_s.problem, fs_s.problem
        hs.check_heat(ceiling + 1, now=1000); hs.check_heat(ceiling - 1, now=1050)
        hs.check_heat(ceiling + 1, now=1060); hs.check_heat(ceiling + 2, now=1170)
        assert hs.problem is None, hs.problem   # dipped below at 1050: the clock restarted at 1060
        hs.check_heat(ceiling + 2, now=1180)
        tv = thermal_verdict([{"level": 45, "hot": 97, "bat": 33}, {"level": 65, "hot": 89, "bat": 36},
                              {"level": 85, "hot": 86, "bat": 34}], "hot", "bat", "level")
        assert tv["lowest_safe_level"] == 85, tv      # 65 is cool enough but the battery is over 35 C
        assert thermal_verdict([{"level": 100, "hot": 99, "bat": 30}], "hot", "bat", "level")["lowest_safe_level"] is None
        assert hs.problem and "thermal ceiling" in hs.problem, hs.problem

        # verdict computation
        def r(tps, pct=None, valid=True):
            return {"eq_gen_tps": tps, "fan_pct_mean": pct, "valid": valid}
        v = compute_verdict({"auto": r(40.0, 63), "45": r(38.9, 45), "55": r(39.4, 55), "65": r(40.5, 65),
                             "75": r(40.6, 75), "100": r(40.8, 100), "30": r(45.0, 30, valid=False)})
        assert v["best_config"] == "100" and v["within_2pct"] == "65" and v["within_5pct"] == "45", v
        assert v["auto_fan_pct_mean"] == 63
        v = compute_verdict({"auto": r(50.0, 60), "50": r(40.0, 50)})
        assert v["within_2pct"] == "auto" and v["within_5pct"] == "auto"
        assert compute_verdict({})["best_config"] is None

        # calibrate against the fake
        o4 = Path(td) / "o4"
        table = run_calibrate(parse_args(base + ["--calibrate", "--cal-levels", "40,70", "--cal-window", "3",
                                                 "--cal-max", "10", "--out", str(o4)]))
        assert [t["level"] for t in table] == [40, 70] and all(t["valid"] for t in table), table
        assert all(t["soc_w"] > 19 and t["temp_max_c"] and t["fan_rpm"] for t in table), table
        assert all(t["note"] == "settled" for t in table), table
        assert (o4 / "calibration.csv").exists() and "| 70 |" in (o4 / "calibration.md").read_text()
        assert (Path(td) / "mode").read_text() == "auto"

        # map: temperature depends on fan level and load duty; fan 40 % goes over at duty 75, skipping 100
        (Path(td) / "load_model").write_text("1")
        o5 = Path(td) / "o5"
        table = run_map(parse_args(base + ["--map", "--map-fans", "40,100", "--map-duties", "50,75,100",
                                           "--map-abort", "78", "--map-target", "80", "--cal-window", "6",
                                           "--cal-tol", "8", "--cal-max", "16", "--out", str(o5)]))
        got = [(t["fan_pct"], t["duty_pct"], t["status"]) for t in table]
        assert [g[:2] for g in got] == [(100, 50), (100, 75), (100, 100), (40, 50), (40, 75)], got
        assert got[-1][2] == "over" and (40, 100) not in [g[:2] for g in got], got
        assert all(g[2] in ("settled", "not settled") for g in got[:4]), got
        with open(o5 / "map.csv") as f:
            mrows = list(csv.DictReader(f))
        assert len(mrows) == 5 and float(mrows[0]["soc_w"]) > 5 and float(mrows[0]["tok_s"]) == 50.0, mrows[0]
        mmd = (o5 / "map.md").read_text()
        assert "Ambient proxy" in mmd and "28.0 C" in mmd and "FanPilot curve points" in mmd, mmd
        cj = json.loads((o5 / "map-curve.json").read_text())
        pts = cj["points"]
        assert cj["source"] == "highest" and cj["target_c"] == 80 and cj["ambient_c"] == 28.0, cj
        assert pts and pts[-1] == {"tempC": 80.0, "percent": 100}, pts
        assert all(a["percent"] <= b["percent"] and a["tempC"] <= b["tempC"] for a, b in zip(pts, pts[1:])), pts
        assert (Path(td) / "mode").read_text() == "auto"
        # duty cycling: d=0.5 rests as long as each request takes (0.25 s of 0.25 s busy)
        n_a = len(run_load(parse_args(base), time.time(), time.time() + 2, duty=lambda: 0.5))
        assert n_a <= 5, n_a
        # fit / curve maths on synthetic cells
        syn = [{"fan_pct": f, "duty_pct": d, "status": "settled", "soc_w": w, "hotset_c": 40 + (0.6 if f == 100 else 1.2) * w,
                "tok_s": 10.0 * w} for f in (100, 50) for d, w in ((50, 10), (100, 20))]
        fits = fit_fans(syn)
        assert abs(fits[100]["R"] - 0.6) < 1e-9 and abs(fits[50]["a"] - 40) < 1e-9, fits
        cv = map_curve(syn, fits, 80, 5)
        assert cv == [(52.0, 50), (64.0, 50), (80.0, 100)], cv

        # ---- compare mode: settings variants, scoring, schedule, and a full run with a fake app
        (Path(td) / "load_model").unlink(missing_ok=True)   # the fake machine idles at a constant 60 C
        orig_set = {"resumeOnLaunch": False, "lastMode": "curve", "policy": {"linkFans": True, "perFan": [
            {"mode": "auto", "manualRPM": 0}, {"mode": "auto", "manualRPM": 0}], "curve": {"points": []}}}
        v = variant_settings(orig_set, "app")
        assert [f["mode"] for f in v["policy"]["perFan"]] == ["curve", "curve"] and v["resumeOnLaunch"] is True
        assert orig_set["resumeOnLaunch"] is False and orig_set["policy"]["perFan"][0]["mode"] == "auto"  # copy only
        v = variant_settings(dict(orig_set, lastMode="auto"), "app", {"perFan": [{"mode": "boost"}]})
        assert v["policy"]["perFan"][0]["mode"] == "boost"
        sysv = variant_settings(v, "system")
        assert sysv["policy"]["perFan"][0]["mode"] == "auto"
        plist = {SETTINGS_KEY: json.dumps(orig_set).encode(), "other": 1}
        assert settings_of(with_settings(plist, v)) == v and with_settings(plist, v)["other"] == 1
        # scoring on synthetic rows: 1 s apart, chip 78,82,84,70 (over 80: 2 s, 2+4=6 degree-s), fan0 0,3000,7000,7000
        rws = [{"t": 100 + i, "highest": c, "hotset": c + 1, "battery_max": b, "fan_rpms": f"{r};{r}",
                "fan_modes": m, "soc": 10.0 + i, "failsafe": fsv}
               for i, (c, b, r, m, fsv) in enumerate([(78, 32, 0, "3;3", 0), (82, 33.5, 3000, "0;0", 0),
                                                       (84, 34, 7000, "1;1", 1), (70, 30, 7000, "1;0", 0)])]
        sc = score_run(rws, [{"ok": 1, "predicted_n": 100, "prompt_n": 50}, {"ok": 0}], [7000, 7000], 1.0)
        assert sc["chip_peak"] == 84 and sc["chip_s_over"] == 2 and sc["chip_degs_over"] == 6, sc
        assert sc["hot_s_over"] == 2 and sc["batt_s_over"] == 2 and abs(sc["batt_degs_over"] - 1.5) < 1e-9, sc
        assert sc["fan0_s_ge90"] == 2 and sc["fan0_starts"] == 1 and sc["fan0_stops"] == 0, sc
        assert sc["mode_transitions"] == 4 + 1 + 0 or sc["mode_transitions"] == 5, sc   # fan0: 3,0,1,1 ; fan1: 3,0,1,0
        assert sc["manual_transitions"] == 3 and sc["failsafe_trips"] == 1 and sc["failsafe_s"] == 1, sc
        assert sc["req_ok"] == 1 and sc["req_failed"] == 1 and sc["tokens"] == 100 and sc["duration_s"] == 4, sc
        assert fan_starts_stops([0, 2000, 3000, 50, 0, 2300]) == (2, 1)
        pl = phase_plan(40)
        assert abs(sum(x[1] for x in pl) - 2400) < 1e-6 and [x[0] for x in pl] == PHASE_NAMES and pl[-1][0] == "band" and pl[-1][1] == 480
        assert abs(dict((x[0], x[1]) for x in phase_plan(30))["band"] - 360) < 1e-6   # a 30 min trial keeps a 6 min band
        try:
            resolve_arms(parse_args(["--arms", "smart,nope"]))
            raise AssertionError("unknown arm accepted")
        except SystemExit:
            pass
        pf = Path(td) / "prev.json"
        pf.write_text(json.dumps({"perFan": [{"mode": "curve"}], "curve": {"points": []}}))
        ar = resolve_arms(parse_args(["--arms", "smart,macos,prev", "--compare-settings", str(pf)]))
        assert [a_[0] for a_ in ar] == ["smart", "macos", "prev"] and ar[2][2]["perFan"], ar
        mm = resolve_arms(parse_args(["--arms", "macos,macos"]))
        assert [a_[0] for a_ in mm] == ["macos", "macos#2"] and all(a_[1] == "system" for a_ in mm), mm
        # block order: AB, BA, and a seeded balanced draw (equal numbers of AB and BA)
        pa = parse_args(["--arms", "smart,macos", "--blocks", "4", "--block-order", "random", "--block-seed", "7"])
        po = [o for _, o in plan_blocks(pa, ar[:2])]
        assert sorted(map(tuple, po)) == [(0, 1), (0, 1), (1, 0), (1, 0)] and po == [o for _, o in plan_blocks(pa, ar[:2])], po
        assert [o for _, o in plan_blocks(parse_args(["--blocks", "2", "--block-order", "BA"]), ar[:2])] == [[1, 0], [1, 0]]
        # fixed-clock schedule: seeded, independent of any reply, planned from the service estimates, duty-capped in the plan
        sa = parse_args(["--compare-minutes", "40"])
        s1, s2 = build_schedule(sa, 42), build_schedule(sa, 42)
        assert s1 == s2 and s1 != build_schedule(sa, 43) and abs(s1["load_s"] - 2400) < 1e-6, "schedule must be deterministic"
        assert [p[0] for p in s1["phases"]] == PHASE_NAMES and all(a_["at"] <= b_["at"] for a_, b_ in zip(s1["items"], s1["items"][1:]))
        assert not [i for i in s1["items"] if i["phase"] == "idle"] and {i["phase"] for i in s1["items"]} == set(PHASE_NAMES) - {"idle"}
        assert all(any(p[1] <= i["at"] < p[2] for p in s1["phases"] if p[0] == i["phase"]) for i in s1["items"])
        slow = build_schedule(sa, 42, {"short": 6.0, "medium": 18.0, "load": 30.0, "prefill": 24.0})
        assert [i["at"] for i in slow["items"]] != [i["at"] for i in s1["items"]]
        assert phase_script("burst", 180, 32, 42)[0][1] == REQ_EST_S["medium"] and phase_script("idle", 60, 32, 42) == []
        # duty guard (plan time) and the expected-load plan
        rq = [{"start": 100.0, "end": 130.0}]
        assert abs(busy_fraction(rq, 160.0) - 0.5) < 1e-9 and guard_wait(rq, 160.0, 0.5) == 0
        assert 0 < guard_wait(rq, 160.0, 0.25) <= 60 and guard_wait(rq, 190.0, 0.5) == 0
        sim = simulate_plan(parse_args(["--compare-minutes", "40"]))
        assert [x[0] for x in sim] == PHASE_NAMES + ["total"], sim
        simd = {x[0]: x for x in sim}
        assert all(0 <= x[2] <= 0.65 for x in sim) and 0.1 < sim[-1][2] < 0.45 and 0.35 < simd["band"][2] < 0.65 and 14 < simd["band"][3] < 26, sim
        # observer parsers on captured text
        bt = ('      "CurrentCapacity" = 80\n      "Amperage" = 18446744073709550616\n      "InstantAmperage" = 18446744073709550616\n'
              '      "ExternalConnected" = Yes\n      "IsCharging" = No\n      "Temperature" = 3008\n      "Voltage" = 12429\n'
              '      "CycleCount" = 144\n      "AppleRawMaxCapacity" = 5936\n      "DesignCapacity" = 6249\n'
              '      "BatteryData" = {"Voltage"=1,"Temperature"=9}\n')
        pb = parse_battery(bt)
        assert pb["batt_pct"] == 80 and pb["batt_ma"] == -1000 and pb["batt_ext"] == 1 and pb["batt_charging"] == 0 and pb["batt_mv"] == 12429, pb
        assert abs(pb["batt_temp_c"] - 27.65) < 0.01 and pb["batt_cycles"] == 144 and pb["batt_max_mah"] == 5936, pb
        pdk = parse_disk('"Statistics" = {"Bytes (Read)"=0,"Bytes (Write)"=0}\n"Statistics" = {"Operations (Write)"=5,"Bytes (Read)"=100,"Bytes (Write)"=42}\n')
        assert pdk == {"disk_read_b": 100, "disk_write_b": 42}, pdk
        assert parse_swap("vm.swapusage: total = 7168.00M  used = 5822.31M  free = 1345.69M  (encrypted)") == {"swap_used_mb": 5822.31}
        assert parse_pressure("com.apple.system.thermalpressurelevel 2") == {"therm_pressure": 2}
        ps_ = parse_sensors_all({"aggregates": {"highest": 50}, "sensors": [
            {"key": "Ts1P", "id": "smc:Ts1P", "name": "Trackpad Actuator", "area": "palmRest", "celsius": 24.1, "valid": True},
            {"key": "gas gauge battery 0", "id": "hid:x", "name": "Gas Gauge", "area": "battery", "celsius": 27.7, "valid": True},
            {"key": "Tdead", "id": "d", "name": "Dead", "area": "gpu", "celsius": None, "valid": False}]})
        assert ps_["room"] == 24.1 and list(ps_["temps"]) == ["T_Ts1P", "T_gas_gauge_battery_0"] and ps_["battery_max"] == 27.7, ps_
        assert raw_hotspot({"TCMz": 81.5, "TVD0": 88.01, "TVMR": 110, "Tp01": 80}) == 81.5
        assert snapshot_columns({"hotsetSensor": "smc:TCMb"})["snapshot_hotsetSensor"] == "smc:TCMb"
        assert snapshot_columns({})["snapshot_tvmr"] is None
        assert read_snapshot(Path(td) / "none.json") is None
        (Path(td) / "snap.json").write_text(json.dumps({"version": 1, "t": time.time(), "highest": 60.0, "hotset": 61.0}))
        assert read_snapshot(Path(td) / "snap.json")["hotset"] == 61.0
        (Path(td) / "snap.json").write_text(json.dumps({"version": 1, "t": time.time() - 60, "highest": 60.0}))
        assert read_snapshot(Path(td) / "snap.json") is None, "a stale snapshot must not be used"
        # controller behaviour maths
        saw = [0, 0, 10, 20, 30, 20, 10, 20, 30, 40, 30, 30, 30, 32]
        assert zigzag(saw, 5) == [5, 7, 10], zigzag(saw, 5)
        assert zigzag([0, 1, 2, 1, 2, 3], 5) == [] and zigzag([10, 20, 10, None, 20], 5) == [2, 4]
        assert hunting_s([0, 10, 20, 30, 40, 50, 100], [10] * 7, [1, 2, 3]) == 30   # reversals at 10,20,30 s: the trailing 60 s hold 3 at t=30,40,50
        assert abs(slope_per_min([0, 60, 120], [50, 51, 52]) - 1.0) < 1e-9 and slope_per_min([0, 1], [1, 2]) is None
        flat = [{"t": 1000 + 2 * i, "highest": 60 + (10 * (1 - math.exp(-i / 15.0)) if i < 100 else 10.0), "phase": "x"} for i in range(200)]
        st_ = settle_times(flat, [{"phase": "x", "start": 1000.0, "end": 1400.0}])
        assert 20 < st_["x"] < 200, st_
        rt = [{"t": 100 + i, "fan_targets": f"{v};{v}", "highest": 70, "soc": 20.0, "phase": "band"} for i, v in enumerate([2317, 2317, 3500, 4500, 3500, 2600, 3500, 4500, 2600])]
        mt = score_run(rt, [], None, 1.0, fan_rng=[(2317, 7826), (2317, 7826)], bounds=[{"phase": "band", "start": 100, "end": 109}])
        assert mt["ctl_tgt_reversals"] == 3 and mt["ctl_hunting_s"] > 0 and mt["band_tgt_reversals"] == 3 and mt["ctl_chip_s_75_80"] == 0, mt
        # a brief failsafe trip is recorded but does not end the arm; one active for longer than the limit does
        FAILSAFE_ABORT_S_old = FAILSAFE_ABORT_S
        fsm = Sampler(None, 1, 0, None)
        for t_ in range(0, 20, 2):
            fsm.note_failsafe(True, 1000 + t_)
        fsm.note_failsafe(False, 1020)
        assert fsm.problem is None, fsm.problem
        for t_ in range(0, 40, 2):
            fsm.note_failsafe(True, 2000 + t_)
        assert fsm.problem and "failsafe" in fsm.problem, fsm.problem
        assert FAILSAFE_ABORT_S_old == 30.0
        # decisions and pooling
        def mk(tok, deg, bp, trips=0, label="x"):
            return {"label": label, "valid": True, "problem": None, "metrics": {"tok_per_min": tok, "chip_degmin_over": deg, "batt_peak": bp, "failsafe_trips": trips}}
        mg = dict(DEFAULT_MARGINS)
        d_ = decide_pair(mk(100, 5.0, 31.0), mk(99, 1.0, 31.3), mg)
        assert d_["overall"] == "pass" and [c["verdict"] for c in d_["criteria"]] == ["pass"] * 4, d_
        assert decide_pair(mk(100, 5.0, 31.0), mk(95, 1.0, 31.0), mg)["overall"] == "fail"
        assert decide_pair(mk(100, 5.0, 31.0), mk(100, 5.0, 31.7), mg)["overall"] == "fail"
        assert decide_pair(mk(100, 1.0, 31.0), mk(100, 2.0, 31.0), mg)["overall"] == "fail"
        assert decide_pair(mk(100, 1.0, 31.0), mk(100, 0.0, 31.0, trips=1), mg)["overall"] == "fail"
        bad = mk(100, 1.0, 31.0)
        bad["valid"], bad["problem"] = False, "deferred"
        assert decide_pair(bad, mk(100, 1.0, 31.0), mg)["overall"] == "inconclusive"
        assert abs(t_crit(2) - 4.303) < 1e-9 and t_crit(100) == 1.96
        n_, mu_, sd_, lo_, hi_ = mean_ci([1.0, 2.0, 3.0])
        assert n_ == 3 and mu_ == 2.0 and abs(sd_ - 1.0) < 1e-9 and abs(hi_ - (2 + 4.303 / math.sqrt(3))) < 1e-9, (mu_, sd_, lo_, hi_)
        good = [(add_totals(mk(100, 5.0, 31.0)["metrics"]), add_totals(mk(100 - i * 0.2, 1.0 + 0.1 * i, 31.1)["metrics"])) for i in range(4)]
        pv = {c["key"]: c for c in pool_pairs(good, mg)}
        assert pv["throughput_loss_pct"]["verdict"] == "pass" and pv["chip_degmin_over_80_diff"]["verdict"] == "pass" and pv["failsafe_trips"]["verdict"] == "pass", pv
        assert all(c["verdict"] == "inconclusive" for c in pool_pairs(good[:2], mg)), "fewer than 3 blocks never gives a verdict"
        noisy = [(add_totals(mk(100, 5.0, 31.0)["metrics"]), add_totals(mk(100, 5.0 + d, 31.0)["metrics"])) for d in (-3.0, 4.0, -1.0)]
        assert {c["key"]: c for c in pool_pairs(noisy, mg)}["chip_degmin_over_80_diff"]["verdict"] == "inconclusive"

        # streaming client against the mock SSE server
        sres = stream_completion(f"http://127.0.0.1:{srv.server_address[1]}", "mock", "hi", 16, 1, 10)
        assert sres["chunks"] == 5 and len(sres["gaps"]) == 4 and sres["first"] > sres["sent"] and sres["timings"]["predicted_n"] == 16, sres
        rec_ = timing_record({"at": 0.0, "kind": "short", "phase": "chat"}, sres["sent"] - 2.0, sres["sent"] - 3.0, sres)
        assert abs(rec_["queue_s"] - 2.0) < 0.01 and rec_["ttft_sched_s"] > rec_["ttft_send_s"] and rec_["itl_p95_ms"] > 0 and rec_["e2e_sched_s"] > rec_["e2e_send_s"], rec_

        class FakeApp(AppControl):
            def __init__(self, plist_):
                super().__init__("/Applications/Fake.app", "Fake", wait=2)
                self.domain, self.running, self.cmds, self.holds = plist_, True, [], True
            def sh(self, *cmd, timeout=30):
                self.cmds.append(cmd[0])
                ok = subprocess.CompletedProcess(cmd, 0, "", "")
                if cmd[0] == "pgrep":
                    return subprocess.CompletedProcess(cmd, 0 if self.running else 1, "", "")
                if cmd[0] == "osascript":
                    self.running = False
                    (Path(td) / "held_by_app").unlink(missing_ok=True)
                elif cmd[0] == "open":
                    self.running = True
                    st = json.loads(self.domain[SETTINGS_KEY])
                    if self.holds and any(f["mode"] != "auto" for f in st["policy"]["perFan"]):
                        (Path(td) / "held_by_app").write_text("1")
                elif cmd[:2] == ("defaults", "export"):
                    Path(cmd[3]).write_bytes(plistlib.dumps(self.domain))
                elif cmd[:2] == ("defaults", "import"):
                    assert not self.running, "import while the app runs would be overwritten at its quit"
                    self.domain = plistlib.loads(Path(cmd[3]).read_bytes())
                return ok
        # a FanPilot controller log for the whole test, in the app's CSV format (local time, per second)
        fplog = Path(td) / "fplog"
        fplog.mkdir()
        with open(fplog / "FanPilot Log test.csv", "w", newline="") as f:
            w_ = csv.writer(f)
            w_.writerow(["Date", "Time", "Power Demand (%)", "Battery Demand (%)", "Power Floor (%)", "Mode", "Commanded (%)", "Driver", "Failsafe Active", "Failsafe Sensor"])
            for k in range(-30, 400):
                tt = time.localtime(time.time() + k)
                w_.writerow([time.strftime("%Y-%m-%d", tt), time.strftime("%H:%M:%S", tt), 12, "", 20, "curve", 35, "power" if k % 2 else "curve", 0, ""])
        os.utime(fplog / "FanPilot Log test.csv", (time.time() + 3600, time.time() + 3600))
        fast = ["--compare", "--compare-minutes", "0.4", "--tail-min", "0.05", "--idle-stable-s", "6", "--idle-soc-w", "30", "--macos-idle-wait", "2",
                "--sensor-interval", "0.5", "--slow-every", "2", "--compare-cooldown-max", "25", "--compare-start-temp", "70", "--own-wait", "1", "--room-c", "22",
                "--snapshot", str(Path(td) / "nosnap.json"), "--fanpilot-log-dir", str(fplog), "--prefill-chars", "3000"]
        fapp = FakeApp(plist)
        o6 = Path(td) / "o6"
        FAN_GRACE = 1.0
        cres = run_compare(parse_args(base + fast + ["--arms", "smart,macos", "--blocks", "2", "--block-order", "random", "--block-seed", "3",
                                                     "--out", str(o6)]), fapp)
        assert len(cres) == 2 and all(len(b["results"]) == 2 and all(r["valid"] for r in b["results"]) for b in cres), [(r["label"], r["problem"]) for b in cres for r in b["results"]]
        assert {tuple(b["order"]) for b in cres} == {("smart", "macos"), ("macos", "smart")}, "random blocks must be balanced"
        assert fapp.domain == plist and fapp.running, "original settings must be restored and the app relaunched"
        cmd_md = (o6 / "compare.md").read_text()
        assert "b1 A smart" in cmd_md and "22 C" in cmd_md and "chip highest peak" in cmd_md and "## Decisions" in cmd_md and "Paired differences" in cmd_md, cmd_md
        assert "Block 2" in cmd_md and "band phase" in cmd_md.lower() and "Start state" in cmd_md, cmd_md
        assert (o6 / "app-settings-original.plist").exists() and (o6 / "phases-compare.csv").exists() and (o6 / "schedule-compare-b1.csv").exists()
        with open(o6 / "compare.csv") as f:
            crow = list(csv.DictReader(f))
        assert len(crow) == 4 and float(crow[0]["tokens"]) > 0 and crow[0]["fan1_starts"] != "" and crow[0]["ttft_sched_p50"] != "", crow[0]
        assert all(float(r["req_ok"]) >= 1 and r["tok_per_min"] and "recovery_s" in r for r in crow), crow[0]
        smp = sorted(o6.glob("samples-compare-b1-smart.csv"))[0]
        with open(smp) as f:
            srow = list(csv.DictReader(f))
        phs = {r["phase"] for r in srow}
        assert {"match", "cold", "recovery"} <= phs and srow[0]["arm"] == "smart", phs
        s1_ = next(r for r in srow if r["T_Ts1P"])   # the first tick can precede the first sensors reading
        assert s1_["room_c"] == "24.0" and s1_["fan_targets"] and s1_["fan_owned"] == "1;1" and s1_["sens_age_s"] != "", s1_
        assert any(r["fp_driver"] for r in srow) and any(r["fp_commanded_pct"] and float(r["fp_commanded_pct"]) == 35 for r in srow), "FanPilot log must be joined"
        assert (o6 / "fanpilot-log-b1-smart.csv").exists()
        with open(o6 / "requests-compare-b1-smart.csv") as f:
            rrow = list(csv.DictReader(f))
        assert rrow and rrow[0]["ttft_sched_s"] and rrow[0]["queue_s"] != "" and rrow[0]["status"] == "ok" and rrow[0]["kind"], rrow[0]
        assert float(rrow[0]["arrival_elapsed"]) <= float(rrow[0]["start_elapsed"]), "a request never starts before its scheduled arrival"
        bj = json.loads((o6 / "compare-blocks.json").read_text())
        assert len(bj["blocks"]) == 2 and bj["blocks"][0]["decisions"]["B"]["overall"] in ("pass", "fail", "inconclusive"), bj["blocks"][0]["decisions"]
        # equal scored duration in every arm, and the start state is recorded for each arm
        durs = [r["metrics"]["duration_s"] for b in cres for r in b["results"]]
        assert max(durs) - min(durs) < 4, durs
        assert all(r["start"]["chip"] and r["start"]["fan_state"] for b in cres for r in b["results"]), cres[0]["results"][0].get("start")
        assert any(r["start"]["fan_state"] == "auto-stable" for b in cres for r in b["results"] if r["arm"] == "macos")
        sm = summarize_dirs([o6])
        assert "Pooled paired comparison" in sm and "Fewer than 3 usable blocks" in sm and "smart" in sm, sm
        # Apple against Apple
        fapp3 = FakeApp(plist)
        o8 = Path(td) / "o8"
        r8 = run_compare(parse_args(base + fast + ["--arms", "macos,macos", "--out", str(o8)]), fapp3)
        assert [r["arm"] for r in r8[0]["results"]] == ["macos", "macos#2"] and all(r["valid"] for r in r8[0]["results"]), r8
        assert (o8 / "samples-compare-b1-macos_2.csv").exists() and "macos#2" in (o8 / "compare.md").read_text()
        # BA with a FanPilot arm that cannot take over after macOS: the block is ORDER-LIMITED and reported, not forced
        fapp2 = FakeApp(plist)
        fapp2.holds = False
        (Path(td) / "held_by_app").unlink(missing_ok=True)
        o7 = Path(td) / "o7"
        r7 = run_compare(parse_args(base + fast + ["--arms", "smart,macos", "--block-order", "BA", "--out", str(o7)]), fapp2)
        rs7 = {r["arm"]: r for r in r7[0]["results"]}
        assert rs7["macos"]["valid"] and not rs7["smart"]["valid"] and "idle-stopped" in rs7["smart"]["problem"], rs7["smart"]["problem"]
        assert r7[0]["order_limited"] and "order-limited" in rs7["smart"]["flags"] and not rs7["smart"]["metrics"].get("tokens"), rs7["smart"]
        assert r7[0]["decisions"]["B"]["overall"] == "inconclusive" and "ORDER-LIMITED" in (o7 / "compare.md").read_text()
        assert fapp2.domain == plist
        # an arm whose start state never matches is deferred (never started warm)
        fapp4 = FakeApp(plist)
        o9 = Path(td) / "o9"
        r9 = run_compare(parse_args(base + fast + ["--arms", "smart,macos", "--idle-soc-w", "1", "--compare-cooldown-max", "4", "--out", str(o9)]), fapp4)
        assert all(not r["valid"] and "DEFERRED" in r["problem"] and not r["metrics"].get("tokens") for r in r9[0]["results"]), [r["problem"] for r in r9[0]["results"]]
        assert (Path(td) / "mode").read_text() == "auto"
    srv.shutdown()
    print("SELF-TEST PASSED")


# ---------------------------------------------------------------- CLI

def parse_args(argv=None):
    p = argparse.ArgumentParser(description="FanPilot fan-config vs LLM throughput benchmark")
    p.add_argument("--url", default="http://127.0.0.1:11435")
    p.add_argument("--model", help="model name as known to llama-server (required for runs)")
    p.add_argument("--list-models", action="store_true", help="GET /v1/models and exit")
    p.add_argument("--ctl", default=DEFAULT_CTL, help="path to fanpilotctl")
    p.add_argument("--configs", default="auto,45,55,65,75,100",
                   help=f"auto or fixed percentages {MIN_FIXED_PCT}-100, comma separated")
    p.add_argument("--duration", type=float, default=480, help="load seconds per config")
    p.add_argument("--start-temp", type=float, default=70, help="cool down to below this chip (highest) C, also below thermal.json chip.start_below and battery below battery.resume_below")
    p.add_argument("--cooldown-max", type=float, default=300)
    p.add_argument("--prewarm-max", type=float, default=180,
                   help="max seconds of load to wait for macOS to spin the fans before a fixed level")
    p.add_argument("--sample-interval", type=float, default=2)
    p.add_argument("--n-predict", type=int, default=512)
    p.add_argument("--seed", type=int, default=42)
    p.add_argument("--request-timeout", type=float, default=600)
    p.add_argument("--cold-window", type=float, default=120)
    p.add_argument("--eq-window", type=float, default=180)
    p.add_argument("--out", default=str(REPO_ROOT / "bench-results" / datetime.now().strftime("%Y%m%d-%H%M%S")))
    p.add_argument("--calibrate", action="store_true",
                   help="calibration mode: steady load, step fixed fan levels, record steady temperature per level")
    p.add_argument("--cal-levels", default="100,85,70,55")
    p.add_argument("--cal-window", type=float, default=60, help="seconds the temperature must stay within --cal-tol")
    p.add_argument("--cal-tol", type=float, default=0.5, help="C of allowed temperature change over the window")
    p.add_argument("--cal-max", type=float, default=360, help="max seconds per calibration level")
    p.add_argument("--map", action="store_true",
                   help="thermal map mode: duty-cycled load x fixed fan levels; fits hot set vs SoC W per fan "
                        "level and recommends a fan curve (map.csv, map.md, map-curve.json)")
    p.add_argument("--map-fans", default="100,80,60,40", help="map fan levels in percent (run descending)")
    p.add_argument("--map-duties", default="25,50,75,100", help="map load duty cycles in percent (run ascending)")
    p.add_argument("--map-abort", type=float, default=95,
                   help="end a map cell and skip higher duties when the hot set (10 s mean) reaches this C")
    p.add_argument("--map-target", type=float, default=80, help="thermal target C for the fit and curve")
    p.add_argument("--map-margin", type=float, default=5, help="curve keeps predicted hot set <= target - margin")
    p.add_argument("--compare", action="store_true",
                   help="policy comparison: same scripted LLM workload under each --arms policy (the FanPilot app is "
                        "switched by quit / defaults import / relaunch); writes compare.md and compare.csv")
    p.add_argument("--arms", default="smart,macos",
                   help="compare arms in order: smart (app, saved settings), macos (app on System), or --compare-settings file stems")
    p.add_argument("--compare-settings", action="append", metavar="PATH",
                   help="saved-policy JSON (settings, bare policy or plist export) as an extra app arm named after the file stem; repeatable")
    p.add_argument("--blocks", "--repeat", type=int, default=1, dest="blocks",
                   help="compare: number of blocks; a block runs every arm once on the same seeded trace (--repeat is the old name)")
    p.add_argument("--block-order", choices=["AB", "BA", "random"], default="AB",
                   help="compare: arm order inside a block (A = first in --arms). random = a seeded draw with equal numbers of AB and BA. "
                        "A FanPilot arm after a macOS arm may fail its ownership preflight (macOS idle-stops the fans): the block is then reported ORDER-LIMITED")
    p.add_argument("--block-seed", type=int, default=None, help="compare: seed of the random block order (default: drawn and recorded)")
    p.add_argument("--margins", metavar="JSON", help=f"compare: pre-declared decision margins (defaults {json.dumps(DEFAULT_MARGINS)})")
    p.add_argument("--summarize", nargs="+", metavar="DIR", help="pool the paired differences of compare run folders (3+ blocks for intervals), print the decision table and exit")
    p.add_argument("--compare-minutes", type=float, default=COMPARE_BASE_MIN, help="compare: scored workload minutes per arm (phases scale; 40 = full length, the band phase is then 8 min)")
    p.add_argument("--tail-min", type=float, default=5, help="compare: scored idle recovery tail after the load, minutes")
    p.add_argument("--band-duty", type=float, default=BAND_DUTY, help="compare: planned busy fraction of the band phase (~0.5 = about 19 W SoC for a 35 W model)")
    p.add_argument("--compare-start-temp", type=float, default=55, help="compare: the first arm of a block must idle below this chip C (it sets the block reference)")
    p.add_argument("--compare-chip-tol", type=float, default=2.0, help="compare: chip within this C of the block reference before an arm")
    p.add_argument("--compare-batt-tol", type=float, default=1.0, help="compare: battery within this C of the block reference before an arm")
    p.add_argument("--room-tol", type=float, default=1.0, help="compare: room proxy (Trackpad Actuator) within this C of the block reference")
    p.add_argument("--idle-stable-s", type=float, default=300, help="compare: seconds of stable idle required before every arm")
    p.add_argument("--slope-tol", type=float, default=0.3, help="compare: chip and hot-set slopes over the idle window must be within this C/min")
    p.add_argument("--idle-soc-w", type=float, default=10.0, help="compare: mean SoC W over the idle window must not exceed this")
    p.add_argument("--macos-idle-wait", type=float, default=180,
                   help="compare: macos arm: if fans never idle-stop, accept a stable auto RPM after this many seconds of otherwise matched idle")
    p.add_argument("--compare-cooldown-max", type=float, default=1800, help="compare: max seconds to match the start state; then the arm is DEFERRED (never started warm)")
    p.add_argument("--batt-ref", type=float, help="compare: ignored (the block reference comes from the first arm's matched idle)")
    p.add_argument("--max-duty", type=float, default=0.6,
                   help="compare: planned busy fraction over any 60 s of the schedule is capped at this (planning only; arrivals are never delayed at run time)")
    p.add_argument("--own-wait", type=float, default=120,
                   help="compare: FanPilot arms wait this long for FanPilot to own both fans, else the arm is INVALID (ORDER-LIMITED after a macOS arm)")
    p.add_argument("--failsafe-abort-s", type=float, default=FAILSAFE_ABORT_S,
                   help="compare: abort an arm only when the failsafe has been active this long without a break (shorter trips are recorded); 0 = on the first trip")
    p.add_argument("--room-c", type=float, help="compare: optional room temperature override in C (default: the Trackpad Actuator proxy during the matched idle)")
    p.add_argument("--sensor-interval", type=float, default=4.0, help="compare: seconds between `sensors --all --json` calls (each takes ~2 s) on a background thread")
    p.add_argument("--slow-every", type=int, default=5, help="compare: read battery/disk/swap/thermal pressure every N samples")
    p.add_argument("--snapshot", default=str(SNAPSHOT_FILE), help="compare: the FanPilot app's thermal-snapshot.json")
    p.add_argument("--fanpilot-log-dir", default=str(FANPILOT_LOG_DIR), help="compare: folder of the FanPilot app's CSV logs, joined into each arm")
    p.add_argument("--probe-sources", action="store_true", help="run every read-only measurement source once, print what was parsed, and exit")
    p.add_argument("--observer-overhead", type=float, default=0, metavar="SECONDS",
                   help="measure the sampler's idle cost (SoC W and CPU; 4 windows of SECONDS, off/on/off/on) and exit; read-only, run it on an idle machine")
    p.add_argument("--prefill-chars", type=int, default=24000, help="compare: long-prompt size in characters (~4 chars/token)")
    p.add_argument("--app-path", default="/Applications/FanPilot.app")
    p.add_argument("--score-csv", metavar="CSV", help="print the compare metrics of an existing samples CSV and exit")
    p.add_argument("--fan-max", default="", help="with --score-csv: max RPM per fan, comma separated")
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--self-test", action="store_true")
    p.add_argument("--yes", action="store_true", help="skip confirmation")
    return p.parse_args(argv)


def confirm(args):
    if not args.yes:
        if not sys.stdin.isatty() or input("Proceed? [y/N] ").strip().lower() not in ("y", "yes"):
            raise SystemExit("aborted (pass --yes to skip the prompt)")
    if not os.access(args.ctl, os.X_OK):
        raise SystemExit(f"fanpilotctl not found/executable at {args.ctl}")


def main():
    args = parse_args()
    global FAILSAFE_ABORT_S
    FAILSAFE_ABORT_S = args.failsafe_abort_s
    if args.block_seed is None:
        args.block_seed = random.randrange(1, 10 ** 6)
    if args.self_test:
        return self_test()
    if args.summarize:
        summarize_dirs(args.summarize, args.margins)
        return
    if args.probe_sources:
        return probe_sources(args)
    if args.observer_overhead:
        return observer_overhead(args)
    if args.list_models:
        with urllib.request.urlopen(args.url.rstrip("/") + "/v1/models", timeout=15) as r:
            for m in json.loads(r.read()).get("data", []):
                print(m.get("id"))
        return
    if args.score_csv:
        fm = [float(x) for x in args.fan_max.split(",") if x]
        print(json.dumps(score_run(load_csv_rows(args.score_csv), [], fm or None), indent=1))
        return
    if not args.model and not (args.compare and args.dry_run):
        raise SystemExit("--model is required (use --list-models to see names)")
    if args.compare:
        args.model = args.model or "<MODEL>"
        arms = resolve_arms(args)
        variants = None
        if args.dry_run:  # read-only: exports the app defaults to a temp file to show what each arm would apply
            with tempfile.TemporaryDirectory() as td:
                pl = AppControl(args.app_path).export(Path(td) / "e.plist")
            orig = settings_of(pl)
            variants = {"system": variant_settings(orig, "system")}
            variants.update({n: variant_settings(orig, "app", pol) for n, k, pol in arms if k == "app"})
        print_compare_plan(args, arms, variants=variants)
        if args.dry_run:
            return
        confirm(args)
        run_compare(args)
        return
    if args.map:
        fans = parse_pcts(args.map_fans, "map fan level", MIN_FIXED_PCT, True)
        duties = parse_pcts(args.map_duties, "map duty", 1, False)
        n = len(fans) * len(duties)
        print(f"Map plan: model={args.model} url={args.url} ctl={args.ctl}")
        print(f"  {len(fans)} fan levels ({','.join(map(str, fans))}%) x {len(duties)} load duties "
              f"({','.join(map(str, duties))}%) = {n} cells; one load thread, duty-cycled by resting busy*(1-d)/d")
        print(f"  each cell until the filtered temperature max changes < {args.cal_tol:g} C over "
              f"{args.cal_window:.0f}s (max {args.cal_max:.0f}s); a cell whose hot set (10 s mean) reaches "
              f"{args.map_abort:g} C ends as `over` and skips the higher duties at that fan level")
        print(f"  fit target {args.map_target:g} C, curve margin {args.map_margin:g} C")
        print(f"Estimated wall time: {fmt_dur(len(fans) * (args.cal_window + 5))} (every fan level stops at its first "
              f"cell) to {fmt_dur(n * args.cal_max)} (no cell ever stops early), plus idle/prewarm and failsafe waits")
        print(f"Output: {args.out}")
        if args.dry_run:
            return
        confirm(args)
        run_map(args)
        return
    if args.calibrate:
        levels = parse_levels(args.cal_levels)
        n = len(levels)
        print(f"Calibration plan: model={args.model} url={args.url} ctl={args.ctl}")
        print(f"  steady load, fixed levels {','.join(levels)}%, each until the filtered temperature max changes "
              f"< {args.cal_tol:g} C over {args.cal_window:.0f}s (max {args.cal_max:.0f}s)")
        print(f"Estimated wall time: {fmt_dur(n * (args.cal_window + 5))} (settles at once) to "
              f"{fmt_dur(n * args.cal_max)} (never settles)")
        print(f"Output: {args.out}")
        if args.dry_run:
            return
        confirm(args)
        run_calibrate(args)
        return
    configs = parse_configs(args.configs)
    if args.eq_window > args.duration or args.cold_window > args.duration:
        raise SystemExit("--duration must be at least as long as the cold and equilibrium windows")
    print_plan(args, configs)
    if args.dry_run:
        return
    confirm(args)
    run_all(args)


if __name__ == "__main__":
    main()
