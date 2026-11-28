#!/usr/bin/env python3
"""FanPilot benchmark: does more cooling improve sustained local-LLM throughput?

Runs the same llama.cpp /completion workload under several fan configurations and
records temperatures, fan RPM, power and tokens/s. Python 3 stdlib only.
See README.md.
"""
import argparse
import csv
import json
import os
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
# Shared heat limits for heavy jobs on this Mac (owned by llm-stack, see docs/thermal-envelope.md):
# target = where jobs back off, ceiling = abort clock. Re-read on every sample so edits apply live.
THERMAL_FILE = Path.home() / ".config/llm-stack/thermal.json"
THERMAL_DEFAULTS = (90.0, 100.0)
CEILING_ABORT_S = 120.0  # at or above the ceiling this long aborts the config


def thermal_limits(path=None):
    """(target, ceiling) in C from the shared file, falling back to the defaults on any problem."""
    try:
        d = json.loads(Path(path or THERMAL_FILE).read_text())
        t, c = float(d["target_celsius"]), float(d["ceiling_celsius"])
        return (t, c) if 40 <= t < c <= 120 else THERMAL_DEFAULTS
    except Exception:
        return THERMAL_DEFAULTS
HELD_MSG = "Set FanPilot to System (or quit the app) before benchmarking"

SAMPLE_FIELDS = ["t", "elapsed", "hotset", "highestCPU", "averageCPU", "gpu_max", "battery_max",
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
    return {"hotset": agg.get("failsafeHotSet"), "highestCPU": agg.get("highestCPU"),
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

    def check_heat(self, hotset, now=None):
        """Abort the config once the hot set stays at or above the shared ceiling for CEILING_ABORT_S."""
        if self.problem or not _num(hotset):
            return
        now = time.time() if now is None else now
        _, ceiling = thermal_limits()
        if hotset < ceiling:
            self.hot_since = None
            return
        self.hot_since = self.hot_since or now
        if now - self.hot_since >= CEILING_ABORT_S:
            self.problem = f"thermal ceiling: hot set >= {ceiling:.0f} C for {CEILING_ABORT_S:.0f} s"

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
                self.check_heat(row.get("hotset"))
            except Exception as e:
                log(f"fan read failed: {e}")
            p = self.power.get() if self.power else None
            if p:
                for k in ("soc", "cpu", "gpu", "ane", "dram", "system"):
                    row[k] = p.get(k)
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


def run_load(args, t0, deadline, stop=None, duty=None, reqs=None):
    """Request loop (appends to `reqs` if given). `duty` (optional callable -> fraction in (0,1]) duty-cycles the load: after a request
    that took `busy` s the loop rests busy*(1-d)/d s. None or 1 means back-to-back requests."""
    prompt = build_prompt()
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
    ctl.auto()
    start = time.time()
    while True:
        try:
            temp = read_temps(ctl)["hotset"]
        except Exception as e:
            log(f"sensor read failed during cooldown: {e}")
            temp = None
        waited = time.time() - start
        if temp is not None and temp <= min(args.start_temp, thermal_limits()[0]):
            return temp
        if waited >= args.cooldown_max:
            log(f"cooldown timeout after {waited:.0f}s (hot set {temp}); continuing")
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
        log(f"start hot set: {start_temp}")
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


BATTERY_LIMIT_C = 35.0  # battery longevity target (docs/thermal-envelope.md)


def thermal_verdict(rows, temp_key, batt_key, level_key):
    """Main goal: the lowest fixed fan level that keeps the chip (hot set) at or below the shared target
    and the battery at or below BATTERY_LIMIT_C. rows: dicts with a numeric level. None if none does."""
    target = thermal_limits()[0]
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
        print(f"  {i}. {c:>4}: cooldown to <= {args.start_temp:g} C (max {args.cooldown_max:.0f}s), "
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
        assert thermal_limits(tdir / "bad.json") == THERMAL_DEFAULTS
        assert thermal_limits(tdir / "missing.json") == THERMAL_DEFAULTS
        hs = Sampler(None, 1, 0, None)
        ceiling = thermal_limits()[1]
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
    p.add_argument("--start-temp", type=float, default=70, help="cool down to this failsafe hot-set C")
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
    if args.self_test:
        return self_test()
    if args.list_models:
        with urllib.request.urlopen(args.url.rstrip("/") + "/v1/models", timeout=15) as r:
            for m in json.loads(r.read()).get("data", []):
                print(m.get("id"))
        return
    if not args.model:
        raise SystemExit("--model is required (use --list-models to see names)")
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
