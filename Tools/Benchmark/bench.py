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
FAILSAFE_ABORT_S = 120.0  # compare mode: failsafe active this long aborts the arm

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
                 "TCMb", "TVD0", "fan_rpm_mean", "fan_pct_mean", "fan_rpms", "fan_modes",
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


def read_temps(ctl):
    d = ctl.json("sensors", "--json")
    agg = d.get("aggregates", {})
    sensors = [s for s in d.get("sensors", []) if s.get("valid") and s.get("celsius") is not None]

    def amax(area):
        v = [s["celsius"] for s in sensors if s.get("area") == area]
        return max(v) if v else None
    bykey = {s.get("key"): s["celsius"] for s in sensors}
    return {"hotset": agg.get("failsafeHotSet"), "highest": agg.get("highest"), "highestCPU": agg.get("highestCPU"),
            "averageCPU": agg.get("averageCPU"), "gpu_max": amax("gpu"), "battery_max": amax("battery"),
            "TCMb": bykey.get("TCMb"), "TVD0": bykey.get("TVD0")}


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


def fmt(v, nd=1):
    return "-" if v is None else f"{v:.{nd}f}"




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
# (phase, minutes at --compare-minutes 32, kind); lengths scale with --compare-minutes
COMPARE_PHASES = [("cold", 2, "cold"), ("prefill", 2, "prefill"), ("chat", 10, "chat"),
                  ("sustained", 10, "duty"), ("idle", 5, "idle"), ("burst", 3, "burst")]
COMPARE_BASE_MIN = sum(p[1] for p in COMPARE_PHASES)
PAUSE_FLOOR = 1.0       # pause scale for short runs: 1 = pauses never shrink (requests do not either; a short run just has fewer of them)
SUSTAINED_DUTY = 0.42   # sustained phase: rest busy*(1-d)/d after each request
DUTY_WINDOW_S = 60.0    # --max-duty is checked over this rolling window
# estimates for the dry-run plan only (4B-class model): request seconds per kind, SoC W idle / busy
REQ_EST_S = {"short": 3.0, "medium": 9.0, "load": 15.0, "prefill": 12.0}
EST_IDLE_W, EST_BUSY_W = 3.0, 35.0


def req_kinds(args):
    """request kind -> (prompt chars, n_predict)"""
    return {"short": (400, 128), "medium": (3000, 384), "load": (6500, args.n_predict), "prefill": (args.prefill_chars, 32)}


COMPARE_SAMPLE_FIELDS = SAMPLE_FIELDS + ["arm", "phase", "failsafe"]
COMPARE_REQUEST_FIELDS = REQUEST_FIELDS + ["arm", "phase"]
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


def resolve_arms(args):
    """[(name, kind, policy or None)] in run order. FanPilot ('app') arms run first, interleaved ABAB for --repeat N,
    then the macos arms: a FanPilot arm never follows a macos arm (macOS idle-stops the fans while it cools the
    machine, and FanPilot never takes over an idle-stopped fan). Trade-off: arm is confounded with time of
    day/ambient drift (macos always runs last), so compare only runs made in stable room conditions."""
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
    if not arms or len({a[0] for a in arms}) != len(arms):
        raise SystemExit("--arms needs at least one arm, each name once (use --repeat for repeats)")
    n = max(1, args.repeat)
    return [a for a in arms if a[1] == "app"] * n + [a for a in arms if a[1] == "system"] * n


# --- workload

def phase_plan(minutes):
    k = minutes / COMPARE_BASE_MIN
    return [(n, m * 60.0 * k, kind) for n, m, kind in COMPARE_PHASES]


def pause_scale(minutes):
    return min(1.0, max(PAUSE_FLOOR, minutes / COMPARE_BASE_MIN))


def chat_script(seed, total_s, minutes):
    """Pre-drawn (kind, pause_after_s) list: identical for every arm. Pauses 5-60 s (scaled by pause_scale)."""
    rng = random.Random(seed)
    ps = pause_scale(minutes)
    lo, hi = 5 * ps, 60 * ps
    return [("short" if rng.random() < 0.6 else "medium", rng.uniform(lo, hi)) for _ in range(int(total_s / lo) + 2)]


def phase_script(name, secs, minutes, seed):
    """Seeded [(request kind, pause, duty)] for a phase, identical for every arm. duty None: rest `pause` s after the
    request; else rest busy*(1-duty)/duty*pause (pause = jitter factor). Surplus items are never reached."""
    rng = random.Random(f"{seed}:{name}")
    ps, out, t = pause_scale(minutes), [], 0.0
    if name == "chat":
        return [(k, p, None) for k, p in chat_script(seed, secs, minutes)]
    while t < secs * 1.5 + 60:
        if name == "cold":      # a few requests, 10-30 s apart
            items = [("medium", rng.uniform(10, 30) * ps, None)]
        elif name == "prefill":  # one long prompt at a time, 20-40 s apart
            items = [("prefill", rng.uniform(20, 40) * ps, None)]
        elif name == "sustained":  # duty-capped load
            items = [("load", rng.uniform(0.7, 1.3), SUSTAINED_DUTY)]
        elif name == "burst":   # 3-4 back-to-back requests, then 45-75 s of quiet
            n = rng.choice((3, 4))
            items = [("medium", 0.0, None)] * (n - 1) + [("medium", rng.uniform(45, 75) * ps, None)]
        else:
            return []
        out += items
        t += sum(REQ_EST_S[k] + (p if d is None else REQ_EST_S[k] * (1 - d) / d * p) for k, p, d in items)
    return out


def busy_fraction(reqs, now, window=DUTY_WINDOW_S):
    """Fraction of the last `window` s spent inside requests (records need start/end epoch seconds)."""
    lo = now - window
    return sum(max(0.0, min(r["end"], now) - max(r["start"], lo)) for r in reqs if r.get("end")) / window


def guard_wait(reqs, now, max_duty, window=DUTY_WINDOW_S):
    """Seconds to rest before the next request so the rolling busy fraction is <= max_duty (0 if it already is)."""
    w = 0.0
    while w < window and busy_fraction(reqs, now + w, window) > max_duty + 1e-9:
        w += 0.5
    return w


def simulate_plan(args):
    """Expected (phase, secs, busy fraction, avg SoC W) per phase, using REQ_EST_S durations and the duty guard.
    The final entry is the whole run."""
    now, reqs, out, tot_busy = 0.0, [], [], 0.0
    for name, secs, _ in phase_plan(args.compare_minutes):
        end, busy0 = now + secs, sum(r["end"] - r["start"] for r in reqs)
        for kind, pause, duty in phase_script(name, secs, args.compare_minutes, args.seed):
            now += guard_wait(reqs, now, args.max_duty)
            if now >= end:
                break
            b = REQ_EST_S[kind]
            reqs.append({"start": now, "end": now + b})
            now += b + (pause if duty is None else b * (1 - duty) / duty * pause)
        now = end
        busy = sum(max(0.0, min(r["end"], end) - r["start"]) for r in reqs) - busy0
        busy = min(busy, secs)
        tot_busy += busy
        out.append((name, secs, busy / secs, EST_IDLE_W + (EST_BUSY_W - EST_IDLE_W) * busy / secs))
    tot = sum(o[1] for o in out)
    return out + [("total", tot, tot_busy / tot, EST_IDLE_W + (EST_BUSY_W - EST_IDLE_W) * tot_busy / tot)]


def run_script(args, t0, deadline, stop, script, reqs, stats):
    """Run a phase script. Before every request the duty guard rests while the measured busy fraction over the
    last DUTY_WINDOW_S exceeds --max-duty (rest time added to stats['guard_s'])."""
    kinds, prompts, fails = req_kinds(args), {}, 0
    for kind, pause, duty in script:
        while True:
            w = guard_wait(reqs, time.time(), args.max_duty)
            if w <= 0 or time.time() >= deadline or (stop and stop()):
                break
            log(f"duty guard: busy fraction over {DUTY_WINDOW_S:.0f} s above {args.max_duty:g}; resting {w:.0f} s")
            t = time.time()
            rest_for(w, deadline, stop, lambda: 1.0, 1.0)
            stats["guard_s"] = stats.get("guard_s", 0.0) + time.time() - t
        if time.time() >= deadline or (stop and stop()):
            break
        chars, npred = kinds[kind]
        if chars not in prompts:
            prompts[chars] = build_prompt(chars)
        start = time.time()
        rec = {"start": round(start, 3), "start_elapsed": round(start - t0, 3), "ok": 0}
        try:
            tm = post_completion(args.url, args.model, prompts[chars], npred, args.seed, args.request_timeout)["timings"]
            rec.update(ok=1, prompt_n=tm.get("prompt_n"), prompt_tps=tm.get("prompt_per_second"),
                       predicted_n=tm.get("predicted_n"), predicted_tps=tm.get("predicted_per_second"))
            fails = 0
        except Exception as e:
            rec["error"] = str(e)[:200]
            fails += 1
            log(f"request failed ({fails}): {e}")
        rec["end"] = round(time.time(), 3)
        reqs.append(rec)
        if fails >= 5:
            raise RuntimeError("5 consecutive request failures; aborting")
        rest = 1 if fails else (pause if duty is None else (rec["end"] - start) * (1 - duty) / duty * pause)
        rest_for(rest, deadline, stop, lambda: 1.0, 1.0)


def run_schedule(args, sampler, arm, t0, reqs, bounds, stats):
    stop = lambda: sampler.problem
    for name, secs, _kind in phase_plan(args.compare_minutes):
        if stop():
            break
        sampler.tag = {"arm": arm, "phase": name}
        start = time.time()
        end = start + secs
        log(f"[{arm}] phase {name} for {secs:.0f}s")
        if name == "idle":
            rest_for(secs, end, stop, lambda: 1.0, 1.0)
        else:
            run_script(args, t0, end, stop, phase_script(name, secs, args.compare_minutes, args.seed), reqs, stats)
            rest_for(max(0.0, end - time.time()), end, stop, lambda: 1.0, 1.0)  # a phase always lasts its full length
        bounds.append({"arm": arm, "phase": name, "start_elapsed": round(start - t0, 1),
                       "end_elapsed": round(time.time() - t0, 1)})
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
        return [{k: (v if k in ("fan_rpms", "fan_modes", "arm", "phase", "error") else to_num(v))
                 for k, v in r.items()} for r in csv.DictReader(f)]


def pctl(v, p):
    v = sorted(_clean(v))
    return v[max(0, math.ceil(p / 100.0 * len(v)) - 1)] if v else None


def over_limit(vals, dts, limit):
    pairs = [(v, dt) for v, dt in zip(vals, dts) if v is not None and v > limit]
    return sum(dt for _, dt in pairs), sum((v - limit) * dt for v, dt in pairs)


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


def score_run(rows, reqs, fan_max=None, interval=None, chip_limit=CHIP_LIMIT_C, batt_limit=COMPARE_BATT_C):
    """All per-arm metrics from sample rows and request rows (numbers, not strings)."""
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
    bat = [r.get("battery_max") for r in rows]
    m["batt_peak"], m["batt_mean"] = mx(bat), mean(bat)
    m["batt_s_over"], m["batt_degs_over"] = over_limit(bat, dts, batt_limit)
    rp = [_split(r.get("fan_rpms"), float) for r in rows]
    md = [_split(r.get("fan_modes"), int) for r in rows]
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
    m["soc_w_mean"] = mean([r.get("soc") for r in rows])
    fs = [r.get("failsafe") for r in rows]
    if any(v is not None for v in fs):
        m["failsafe_trips"] = sum(1 for a, b in zip([0] + fs[:-1], fs) if not a and b)
        m["failsafe_s"] = sum(dt for v, dt in zip(fs, dts) if v)
    ok = [r for r in reqs if to_num(r.get("ok"))]
    mins = m["duration_s"] / 60.0
    m["req_ok"], m["req_failed"] = len(ok), len(reqs) - len(ok)
    m["tokens"] = sum(to_num(r.get("predicted_n")) or 0 for r in ok)
    m["tok_per_min"] = m["tokens"] / mins
    m["prompt_tok_per_min"] = sum(to_num(r.get("prompt_n")) or 0 for r in ok) / mins
    m["req_per_min"] = len(ok) / mins
    m["gen_tps_mean"] = mean([to_num(r.get("predicted_tps")) for r in ok])
    return m


METRIC_ROWS = [
    ("chip highest peak C", "chip_peak", 1), ("chip highest p95 C", "chip_p95", 1), ("chip highest mean C", "chip_mean", 1),
    ("chip s over 80 C", "chip_s_over", 0), ("chip degree-s over 80 C", "chip_degs_over", 0),
    ("hot set peak C", "hot_peak", 1), ("hot set p95 C", "hot_p95", 1), ("hot set mean C", "hot_mean", 1),
    ("hot set s over 80 C", "hot_s_over", 0), ("hot set degree-s over 80 C", "hot_degs_over", 0),
    ("battery peak C", "batt_peak", 1), ("battery mean C", "batt_mean", 1),
    ("battery s over 33 C", "batt_s_over", 0), ("battery degree-s over 33 C", "batt_degs_over", 0),
    ("FANS", None, 0),
    ("mode transitions (all fans)", "mode_transitions", 0), ("transitions into/out of manual", "manual_transitions", 0),
    ("s any fan held (manual)", "manual_s", 0),
    ("mean SoC W", "soc_w_mean", 1), ("tokens completed", "tokens", 0), ("tokens/min (incl. rests)", "tok_per_min", 1),
    ("prompt tokens/min", "prompt_tok_per_min", 0), ("requests/min", "req_per_min", 2),
    ("mean gen tok/s in requests", "gen_tps_mean", 1), ("requests failed", "req_failed", 0),
    ("failsafe trips", "failsafe_trips", 0), ("failsafe s active", "failsafe_s", 0),
    ("duty-guard rest s", "duty_guard_s", 0), ("start chip C", "start_chip_c", 1), ("start battery C", "start_batt_c", 1), ("cooldown s", "cooldown_s", 0),
    ("duration s", "duration_s", 0),
]
FAN_ROWS = [("s at >=90% max RPM", "s_ge90", 0), ("mean RPM", "rpm_mean", 0), ("revolutions", "revs", 0),
            ("starts (0 -> spinning)", "starts", 0), ("stops", "stops", 0)]
NO_MEAN = ("cooldown_timeout",)


def run_cols(results):
    out, seen = [], {}
    for r in results:
        seen[r["arm"]] = seen.get(r["arm"], 0) + 1
    for r in results:
        out.append((r["label"], r))
    for arm in seen:
        runs = [r for r in results if r["arm"] == arm and r["valid"]]
        if seen[arm] > 1 and runs:
            keys = {k for r in runs for k, v in r["metrics"].items() if _num(v)}
            out.append((f"{arm} mean of {len(runs)}", {"metrics": {k: mean([r["metrics"].get(k) for r in runs]) for k in keys}}))
    return out


def write_compare(outdir, results, args, arms_info=None):
    flat = []
    for r in results:
        row = {"arm": r["arm"], "rep": r["rep"], "valid": int(r["valid"]), "problem": r.get("problem") or ""}
        row.update(r["metrics"])
        flat.append(row)
    fields = list(dict.fromkeys(k for row in flat for k in row))
    write_csv(outdir / "compare.csv", fields, flat)
    cols = run_cols(results)
    nf = max([r["metrics"].get("fans", 0) for r in results] or [0])
    L = ["# FanPilot policy comparison", "",
         f"Model `{args.model}`; arms {', '.join(dict.fromkeys(r['arm'] for r in results))}; "
         f"{args.compare_minutes:g} min workload per run, repeat {args.repeat} (FanPilot arms first, macos arms last); "
         f"seed {args.seed}; n_predict {args.n_predict}.",
         "Workload per run (scaled; realistic use with pauses, never back to back for a whole phase): cold start (a few requests, "
         "10-30 s apart), long-prompt prefill (one prompt every 20-40 s), chat-like traffic (seeded pauses 5-60 s), sustained "
         f"~{SUSTAINED_DUTY * 100:.0f} % duty, idle, bursts of 3-4 back-to-back requests then 45-75 s quiet; rolling "
         f"{DUTY_WINDOW_S:.0f} s busy fraction capped at {args.max_duty:g} (--max-duty). Phase boundaries: `phases-compare.csv` and the `phase` column of the samples.",
         "", f"Room temperature: {args.room_c:g} C (entered with --room-c)." if args.room_c is not None else
         "**Room temperature not recorded** (pass `--room-c`). Ambient is not controlled by this tool and shifts every temperature "
         "by about +1 C per +1 C of room temperature, so compare only runs made in the same room conditions.", "",
         f"Goals: chip <= {CHIP_LIMIT_C:g} C, battery <= {COMPARE_BATT_C:g} C, long life of chip, battery and fans (noise ignored). "
         "Lower is better for temperature, time over limit, degree-seconds, fan seconds at high RPM, revolutions, starts/stops and "
         "transitions; higher is better for tokens/min.", ""]
    head = "| metric | " + " | ".join(c[0] for c in cols) + " |"
    L += [head, "|" + "---|" * (len(cols) + 1)]
    for label, key, nd in METRIC_ROWS:
        if key is None:
            for i in range(nf):
                for fl, fk, fnd in FAN_ROWS:
                    L.append(f"| fan {i}: {fl} | " + " | ".join(fmt(c[1]["metrics"].get(f"fan{i}_{fk}"), fnd) for c in cols) + " |")
            continue
        L.append(f"| {label} | " + " | ".join(fmt(c[1]["metrics"].get(key), nd) for c in cols) + " |")
    L.append("| chip goal met (peak <= 80) | " + " | ".join(
        "-" if c[1]["metrics"].get("chip_peak") is None else ("yes" if c[1]["metrics"]["chip_peak"] <= CHIP_LIMIT_C else "NO") for c in cols) + " |")
    L.append("| battery goal met (peak <= 33) | " + " | ".join(
        "-" if c[1]["metrics"].get("batt_peak") is None else ("yes" if c[1]["metrics"]["batt_peak"] <= COMPARE_BATT_C else "NO") for c in cols) + " |")
    L += ["", "## Start state", ""]
    L += [f"- {r['label']}: {r.get('start_state', 'not reached')}" for r in results]
    bad = [(r["label"], r["problem"]) for r in results if not r["valid"]]
    L += ["", "## Validity", ""]
    L += [f"- {a}: ABORTED/INVALID: {p}" for a, p in bad] or ["- all runs completed without abort."]
    touts = [r["label"] for r in results if r.get("cooldown_timeout")]
    if touts:
        L.append(f"- cooldown timed out before the start conditions were met (chip < {args.compare_start_temp:g} C, "
                 f"battery not above its reference + {args.compare_batt_tol:g} C): {', '.join(touts)}. Compare their start rows.")
    L += ["", "Notes: chip = `highest` sensor aggregate (hot set = the helper failsafe's hot set). Degree-seconds are time-weighted "
          "(sample gaps capped at 3 intervals). p95 is per sample. Fan starts/stops use <100 RPM = stopped, >=500 RPM = spinning. "
          "Mode transitions count changes of the per-fan mode column (0 auto, 1 manual/held, 3 idle stop). "
          "Throughput counts completed requests over the whole run including rests."]
    for name, d in (arms_info or {}).items():
        L.append(f"- arm `{name}`: {d}")
    (outdir / "compare.md").write_text("\n".join(L) + "\n")


def cool_match(ctl, args, batt_ref, release=True):
    """Cool (releasing the fans to macOS first when `release`, i.e. the macos arm; a FanPilot arm cools under its own
    control) until chip highest < --compare-start-temp and the battery is not above its
    reference + --compare-batt-tol, or --compare-cooldown-max. Returns (chip, battery, waited_s, timed_out)."""
    if release:
        ctl.auto()
    began = time.time()
    while True:
        try:
            t = read_temps(ctl)
        except Exception as e:
            log(f"sensor read failed during cooldown: {e}")
            t = {}
        chip = t.get("highest") if t.get("highest") is not None else t.get("highestCPU")
        batt = t.get("battery_max")
        ok_chip = chip is not None and chip <= args.compare_start_temp
        ok_batt = batt_ref is None or batt is None or batt <= batt_ref + args.compare_batt_tol
        waited = time.time() - began
        if ok_chip and ok_batt:
            return chip, batt, waited, False
        if waited >= args.compare_cooldown_max:
            log(f"cooldown timeout after {waited:.0f}s (chip {fmt(chip)}, battery {fmt(batt)}, reference {fmt(batt_ref)}); continuing")
            return chip, batt, waited, True
        time.sleep(min(5, max(0.2, args.compare_cooldown_max - waited)))


def wait_unheld(ctl, limit=60):
    """Until `fanpilotctl status` shows no held fan (Held column 'yes'); re-issues auto all once at half time."""
    end, retried = time.time() + limit, False
    while True:
        held = [ln for ln in ctl.run("status").stdout.splitlines() if re.match(r"^\s*\d+\s", ln) and re.search(r"\syes\b", ln)]
        if not held:
            return
        if time.time() > end:
            raise RuntimeError("fans still held after switching to System: " + held[0].strip())
        if not retried and time.time() > end - limit / 2:
            ctl.auto()
            retried = True
        time.sleep(2)


FAN_MODE_NAMES = {0: "auto", 1: "manual", 3: "idle stop"}
IDLE_STOP_MSG = "fans idle-stopped by macOS; FanPilot cannot take them over"


class NotOwned(Exception):
    pass


def fan_owned(ctl, nfans):
    """[bool per fan]: `fanpilotctl status` shows the fan Held 'yes' (manual) and not idle-stopped."""
    own = {}
    for ln in ctl.run("status").stdout.splitlines():
        m = re.match(r"^\s*(\d+)\s", ln)
        if m:
            own[int(m.group(1))] = bool(re.search(r"\syes\b", ln)) and "idle" not in ln.lower()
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


def start_state(ctl):
    """One-line start state: fan modes/RPM, chip and battery temperatures."""
    try:
        fans = read_fans(ctl)
        t = read_temps(ctl)
        fs = "; ".join(f"fan {f.get('index')} {FAN_MODE_NAMES.get(f.get('mode'), 'mode ' + str(f.get('mode')))} "
                       f"{fmt(f.get('actualRPM'), 0)} RPM" for f in fans)
        return (f"{fs}; chip {fmt(t.get('highest'))} C, hot set {fmt(t.get('hotset'))} C, battery {fmt(t.get('battery_max'))} C")
    except Exception as e:
        return f"unavailable ({e})"


def run_arm(ctl, app, arm, rep, label, variants, args, outdir, batt_ref, fan_max):
    name, kind, _ = arm
    res = {"arm": name, "rep": rep, "label": label, "valid": True, "problem": None, "metrics": {}}
    power = sampler = None
    rows, reqs, bounds, t0, stats = [], [], [], time.time(), {}
    try:
        if kind == "system":
            log(f"=== arm {label}: switching to System control and cooling down")
            if app.state != "system":
                app.apply(variants["system"], "system")
            ctl.auto()
            wait_unheld(ctl)
        else:
            log(f"=== arm {label}: applying the arm's settings (quit app, defaults import, relaunch), then cooling down under them")
            app.apply(variants[name], name)
            wait_owned(ctl, len(fan_max), args.own_wait)
        wait_failsafe_clear(ctl, 300)
        chip, batt, waited, tout = cool_match(ctl, args, batt_ref, release=kind == "system")
        res.update(start_chip_c=chip, start_batt_c=batt, cooldown_s=waited, cooldown_timeout=tout)
        res["metrics"].update(start_chip_c=chip, start_batt_c=batt, cooldown_s=waited)
        if kind != "system":  # the fans may have been given back while cooling: still ours?
            wait_owned(ctl, len(fan_max), args.own_wait)
        res["start_state"] = start_state(ctl)
        power = PowerReader(ctl, args.sample_interval)
        power.start()
        t0 = time.time()
        sampler = Sampler(ctl, args.sample_interval, t0, power)
        sampler.track_failsafe, sampler.forbid_manual = True, kind == "system"
        sampler.tag = {"arm": name, "phase": ""}
        sampler.start()
        log(f"=== arm {label}: workload {args.compare_minutes:g} min (start chip {fmt(chip)} C, battery {fmt(batt)} C)")
        run_schedule(args, sampler, name, t0, reqs, bounds, stats)
        if sampler.problem:
            res["problem"] = sampler.problem
    except KeyboardInterrupt:
        res["problem"] = "interrupted"
        raise
    except NotOwned as e:
        res["problem"] = str(e)
        res["start_state"] = start_state(ctl)
        log(f"arm {label} INVALID: {res['problem']}")
    except Exception as e:
        res["problem"] = f"{type(e).__name__}: {e}"
        log(f"arm {label} aborted: {res['problem']}")
    finally:
        if sampler:
            sampler.stop_ev.set()
            sampler.join(10)
            rows = sampler.rows
        if power:
            power.stop()
        for q in reqs:
            b = next((b for b in bounds if b["start_elapsed"] <= q["start_elapsed"] <= b["end_elapsed"] + 1), None)
            q["arm"], q["phase"] = name, (b["phase"] if b else "")
        tag = f"{name}-r{rep}"
        write_csv(outdir / f"samples-compare-{tag}.csv", COMPARE_SAMPLE_FIELDS, rows)
        write_csv(outdir / f"requests-compare-{tag}.csv", COMPARE_REQUEST_FIELDS, reqs)
        with open(outdir / "phases-compare.csv", "a", newline="") as f:
            w = csv.DictWriter(f, fieldnames=["arm", "rep", "phase", "start_elapsed", "end_elapsed"])
            if f.tell() == 0:
                w.writeheader()
            for b in bounds:
                w.writerow({**b, "rep": rep})
        res["metrics"].update(score_run(rows, reqs, fan_max, args.sample_interval))
        res["metrics"]["duty_guard_s"] = round(stats.get("guard_s", 0.0), 1)
        res["valid"] = res["problem"] is None
    return res


def warm_up(args):
    """One short and one prefill-sized request before any arm: loads the model and proves the long prompt fits."""
    log("warm-up: loading the model and checking the long prompt fits")
    post_completion(args.url, args.model, build_prompt(200), 8, args.seed, args.request_timeout)
    post_completion(args.url, args.model, build_prompt(args.prefill_chars), 8, args.seed, args.request_timeout)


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


def print_compare_plan(args, arms, orig=None, variants=None):
    runs = len(arms)
    per = args.compare_minutes * 60
    lo = runs * (per + 60)
    hi = runs * (per + args.compare_cooldown_max + 60)
    print(f"Compare plan: model={args.model} url={args.url} ctl={args.ctl} app={args.app_path}")
    print(f"  runs in order: {', '.join(f'{a[0]}' for a in arms)} ({runs} runs, repeat {args.repeat})")
    print(f"  duty guard: rest when the busy fraction over the last {DUTY_WINDOW_S:.0f} s exceeds --max-duty {args.max_duty:g}")
    print(f"  expected load per phase (estimates: request seconds {REQ_EST_S}, SoC {EST_IDLE_W:g} W idle / {EST_BUSY_W:g} W busy; "
          f"the real figures depend on the model):")
    for n, m, busy, w in simulate_plan(args):
        print(f"  phase {n:<10} {m:6.0f}s  busy ~{busy * 100:3.0f} %  avg SoC ~{w:4.1f} W")
    print(f"  order: FanPilot arms first (ABAB for --repeat), macos arms last; a FanPilot arm never follows a macos arm")
    print(f"  each FanPilot run: the arm's settings are applied (quit app, defaults import, relaunch), then cooldown under them "
          f"(chip < {args.compare_start_temp:g} C, battery <= reference + {args.compare_batt_tol:g} C, max {args.compare_cooldown_max:.0f}s); "
          f"both fans must be held by FanPilot (wait up to --own-wait {args.own_wait:g}s, else the run is INVALID: fans idle-stopped by macOS), "
          f"then {args.compare_minutes:g} min workload")
    print(f"  each macos run: app on System, fans released, cooldown, then {args.compare_minutes:g} min workload")
    print(f"  the bench never holds or sets fans in any arm; app settings are restored at the end (backup in the run folder)")
    print(f"Estimated wall time: {fmt_dur(lo)} (instant cooldowns) to {fmt_dur(hi)} (every cooldown times out)")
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

    fan_max = [f.get("maxRPM") for f in read_fans(ctl)]
    results, counts = [], {}
    try:
        warm_up(args)
        batt_ref = args.batt_ref
        if batt_ref is None:
            batt_ref = read_temps(ctl).get("battery_max")
        log(f"battery reference {fmt(batt_ref)} C; fan max RPM {fan_max}")
        for arm in arms:
            counts[arm[0]] = counts.get(arm[0], 0) + 1
            rep = counts[arm[0]]
            label = arm[0] if args.repeat == 1 else f"{arm[0]}#{rep}"
            results.append(run_arm(ctl, app, arm, rep, label, variants, args, outdir, batt_ref, fan_max))
            write_compare(outdir, results, args, info)
            log(f"arm {label} done: {'ok' if results[-1]['valid'] else 'INVALID: ' + str(results[-1]['problem'])}")
    except KeyboardInterrupt:
        log("interrupted")
    finally:
        try:
            restore_app(app, ctl, backup, was_running)
        finally:
            if results:
                write_compare(outdir, results, args, info)
    log(f"results in {outdir}")
    return results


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
        {{"key": "TB0T", "id": "c", "name": "Battery", "area": "battery", "celsius": 30.5, "valid": True}},
        {{"key": "Tp9", "id": "g", "name": "Palm", "area": "palmRest", "celsius": 28.0, "valid": True}},
        {{"key": "Tx", "id": "d", "name": "Dead", "area": "gpu", "celsius": None, "valid": False}}]}}))
elif a[:1] == ["list"]:
    rpm = 2300 if getmode() == "auto" else 4000
    print(json.dumps({{"fans": [{{"index": i, "actualRPM": rpm + 10*i, "minRPM": 2000, "maxRPM": 6000,
                                 "targetRPM": target(), "mode": 0 if getmode() == "auto" else 1}}
                                for i in range(2)], "monitorOnly": False}}))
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
            time.sleep(0.25)
            out = json.dumps({"content": "x", "timings": {"prompt_n": 1500, "prompt_per_second": 400.0,
                              "predicted_n": body["n_predict"], "predicted_per_second": 50.0}}).encode()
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
        pl = phase_plan(10)
        assert abs(sum(x[1] for x in pl) - 600) < 1e-6 and [x[0] for x in pl][:3] == ["cold", "prefill", "chat"]
        assert chat_script(42, 180, 10) == chat_script(42, 180, 10) and chat_script(42, 180, 10) != chat_script(43, 180, 10)
        assert all(1.5 <= p <= 60 for _, p in chat_script(1, 600, 32)) and all(5 <= p <= 60 for _, p in chat_script(1, 600, 32))
        try:
            resolve_arms(parse_args(["--arms", "smart,nope"]))
            raise AssertionError("unknown arm accepted")
        except SystemExit:
            pass
        pf = Path(td) / "prev.json"
        pf.write_text(json.dumps({"perFan": [{"mode": "curve"}], "curve": {"points": []}}))
        ar = resolve_arms(parse_args(["--arms", "smart,macos,prev", "--compare-settings", str(pf), "--repeat", "2"]))
        assert [a[0] for a in ar] == ["smart", "prev", "smart", "prev", "macos", "macos"] and ar[1][2]["perFan"], ar
        # duty guard and the expected-load plan
        rq = [{"start": 100.0, "end": 130.0}]
        assert abs(busy_fraction(rq, 160.0) - 0.5) < 1e-9 and guard_wait(rq, 160.0, 0.5) == 0
        assert 0 < guard_wait(rq, 160.0, 0.25) <= 60 and guard_wait(rq, 190.0, 0.5) == 0
        sim = simulate_plan(parse_args(["--compare-minutes", "32"]))
        assert [x[0] for x in sim] == ["cold", "prefill", "chat", "sustained", "idle", "burst", "total"], sim
        assert all(0 <= x[2] <= 0.5 + 0.05 for x in sim) and 0.1 < sim[-1][2] < 0.45, sim
        assert phase_script("cold", 120, 32, 42) == phase_script("cold", 120, 32, 42)
        assert phase_script("burst", 180, 32, 42)[0][1] == 0.0 and phase_script("idle", 60, 32, 42) == []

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
        fapp = FakeApp(plist)
        o6 = Path(td) / "o6"
        FAN_GRACE = 1.0
        cres = run_compare(parse_args(base + ["--compare", "--arms", "smart,macos", "--compare-minutes", "0.4",
                                              "--compare-cooldown-max", "2", "--compare-start-temp", "70",
                                              "--room-c", "22", "--out", str(o6), "--prefill-chars", "3000"]), fapp)
        assert [r["arm"] for r in cres] == ["smart", "macos"] and all(r["valid"] for r in cres), cres
        assert fapp.domain == plist and fapp.running, "original settings must be restored and the app relaunched"
        cmd_md = (o6 / "compare.md").read_text()
        assert "| metric | smart | macos |" in cmd_md and "22 C" in cmd_md and "chip highest peak" in cmd_md, cmd_md
        assert (o6 / "app-settings-original.plist").exists() and (o6 / "phases-compare.csv").exists()
        with open(o6 / "compare.csv") as f:
            crow = list(csv.DictReader(f))
        assert len(crow) == 2 and float(crow[0]["tokens"]) > 0 and crow[0]["fan1_starts"] != "", crow[0]
        with open(o6 / "samples-compare-macos-r1.csv") as f:
            srow = list(csv.DictReader(f))
        assert {r["phase"] for r in srow} >= {"cold", "chat"} and srow[0]["arm"] == "macos", srow[0]
        assert "## Start state" in cmd_md and "- smart: fan 0 " in cmd_md and "- macos: fan 0 " in cmd_md, cmd_md
        # a FanPilot arm whose fans never become FanPilot's is INVALID and the workload never starts
        fapp2 = FakeApp(plist)
        fapp2.holds = False
        (Path(td) / "held_by_app").unlink(missing_ok=True)
        o7 = Path(td) / "o7"
        r7 = run_compare(parse_args(base + ["--compare", "--arms", "smart", "--compare-minutes", "0.4", "--own-wait", "1",
                                            "--out", str(o7)]), fapp2)
        assert len(r7) == 1 and not r7[0]["valid"] and "idle-stopped" in r7[0]["problem"] and not r7[0]["metrics"].get("tokens"), r7
        assert "INVALID" in (o7 / "compare.md").read_text() or "idle-stopped" in (o7 / "compare.md").read_text()
        assert fapp2.domain == plist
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
    p.add_argument("--repeat", type=int, default=1, help="compare: run each arm this many times (FanPilot arms interleaved ABAB first, then macos)")
    p.add_argument("--compare-minutes", type=float, default=32, help="compare: workload minutes per run (phases scale)")
    p.add_argument("--compare-start-temp", type=float, default=55, help="compare: cool to chip highest below this C")
    p.add_argument("--compare-batt-tol", type=float, default=1.0, help="compare: battery must be <= its start reference + this C")
    p.add_argument("--compare-cooldown-max", type=float, default=900, help="compare: max cooldown seconds before each run")
    p.add_argument("--batt-ref", type=float, help="compare: battery reference C (default: read when the run starts)")
    p.add_argument("--max-duty", type=float, default=0.5,
                   help="compare: rest the load whenever the busy fraction over the last 60 s exceeds this")
    p.add_argument("--own-wait", type=float, default=120,
                   help="compare: FanPilot arms wait this long for both fans to be held by FanPilot, else the run is INVALID")
    p.add_argument("--failsafe-abort-s", type=float, default=FAILSAFE_ABORT_S,
                   help="compare: abort an arm once the failsafe has been active this long (0 = on the first trip)")
    p.add_argument("--room-c", type=float, help="compare: room temperature in C, recorded in the report")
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
    if args.self_test:
        return self_test()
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
