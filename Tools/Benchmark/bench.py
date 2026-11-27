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

SAMPLE_FIELDS = ["t", "elapsed", "hotset", "highestCPU", "averageCPU", "gpu_max", "battery_max",
                 "fan_rpm_mean", "fan_rpms", "fan_modes",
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
    return {"hotset": agg.get("failsafeHotSet"), "highestCPU": agg.get("highestCPU"),
            "averageCPU": agg.get("averageCPU"), "gpu_max": amax("gpu"), "battery_max": amax("battery")}


def read_fans(ctl):
    fans = ctl.json("list", "--json").get("fans", [])
    rpms = [f["actualRPM"] for f in fans if isinstance(f.get("actualRPM"), (int, float))]
    modes = [str(f.get("mode")) for f in fans]
    return rpms, modes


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

    def run(self):
        while not self.stop_ev.is_set():
            began = time.time()
            row = {"t": round(began, 3), "elapsed": round(began - self.t0, 3)}
            try:
                row.update(read_temps(self.ctl))
            except Exception as e:
                log(f"sensor read failed: {e}")
            try:
                rpms, modes = read_fans(self.ctl)
                row["fan_rpms"] = ";".join(f"{r:.0f}" for r in rpms)
                row["fan_rpm_mean"] = statistics.fmean(rpms) if rpms else None
                row["fan_modes"] = ";".join(modes)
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


def run_load(args, t0, deadline):
    prompt = build_prompt()
    reqs, fails = [], 0
    while time.time() < deadline:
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
        if temp is not None and temp <= args.start_temp:
            return temp
        if waited >= args.cooldown_max:
            log(f"cooldown timeout after {waited:.0f}s (hot set {temp}); continuing")
            return temp
        time.sleep(min(5, max(0.2, args.cooldown_max - waited)))


def run_config(ctl, args, cfg):
    holder = power = sampler = None
    try:
        log(f"=== config {cfg}: cooldown")
        start_temp = cooldown(ctl, args)
        log(f"start hot set: {start_temp}")
        if cfg != "auto":
            hold = int(args.duration + HOLD_MARGIN)
            holder = subprocess.Popen([ctl.path, "set", "all", f"{cfg}%", "--hold", str(hold)],
                                      stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
            time.sleep(1.5)
            if holder.poll() not in (None, 0):
                raise RuntimeError(f"'set all {cfg}%' exited early: {holder.stderr.read().strip()}")
        power = PowerReader(ctl, args.sample_interval)
        power.start()
        t0 = time.time()
        sampler = Sampler(ctl, args.sample_interval, t0, power)
        sampler.start()
        log(f"=== config {cfg}: load for {args.duration:.0f}s")
        reqs = run_load(args, t0, t0 + args.duration)
        return start_temp, sampler, reqs, t0
    finally:
        if sampler:
            sampler.stop_ev.set()
            sampler.join(10)
        if power:
            power.stop()
        if holder and holder.poll() is None:
            holder.terminate()
            try:
                holder.wait(5)
            except subprocess.TimeoutExpired:
                holder.kill()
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
    s["fan_rpm_mean"] = mean([r.get("fan_rpm_mean") for r in eqrows])
    s["soc_w_mean"] = mean([r.get("soc") for r in eqrows])
    s["system_w_mean"] = mean([r.get("system") for r in eqrows])
    # tokens per joule: gen tokens of requests inside the window / (mean SoC W * window length)
    toks = sum(r["predicted_n"] or 0 for r in eq)
    joules = s["soc_w_mean"] * args.eq_window if s["soc_w_mean"] is not None else 0
    s["tokens_per_joule"] = toks / joules if joules > 0 and toks else None
    return s


def fmt(v, nd=1):
    return "-" if v is None else f"{v:.{nd}f}"


def write_summary(outdir, results, args):
    base = results.get("auto", {}).get("eq_gen_tps")
    for s in results.values():
        s["eq_gen_vs_auto_pct"] = (100.0 * s["eq_gen_tps"] / base) if base and s.get("eq_gen_tps") else None
    meta = {"model": args.model, "url": args.url, "duration": args.duration, "n_predict": args.n_predict,
            "cold_window": args.cold_window, "eq_window": args.eq_window}
    (outdir / "summary.json").write_text(json.dumps({"meta": meta, "configs": results}, indent=2))
    cols = [("start C", "start_temp", 1), ("cold gen t/s", "cold_gen_tps", 2),
            ("cold prompt t/s", "cold_prompt_tps", 1),
            ("eq gen t/s", "eq_gen_tps", 2), ("eq prompt t/s", "eq_prompt_tps", 1),
            ("eq gen vs auto %", "eq_gen_vs_auto_pct", 1),
            ("hotset mean", "hotset_mean", 1), ("hotset max", "hotset_max", 1),
            ("GPU mean", "gpu_mean", 1), ("GPU max", "gpu_max", 1),
            ("CPU mean", "cpu_mean", 1), ("CPU max", "cpu_max", 1),
            ("batt mean", "battery_mean", 1), ("batt max", "battery_max", 1),
            ("fan RPM", "fan_rpm_mean", 0), ("SoC W", "soc_w_mean", 1), ("system W", "system_w_mean", 1),
            ("tok/J", "tokens_per_joule", 3)]
    lines = ["# FanPilot benchmark summary", "",
             f"Model `{args.model}`, load {args.duration:.0f}s per config, n_predict {args.n_predict}. "
             f"Cold = first {args.cold_window:.0f}s; equilibrium = last {args.eq_window:.0f}s "
             f"(temperatures, RPM and power are means/max over the equilibrium window).", "",
             "| config | " + " | ".join(c[0] for c in cols) + " |",
             "|---|" + "---|" * len(cols)]
    for cfg, s in results.items():
        lines.append(f"| {cfg} | " + " | ".join(fmt(s.get(k), nd) for _, k, nd in cols) + " |")
    (outdir / "summary.md").write_text("\n".join(lines) + "\n")


# ---------------------------------------------------------------- main flow

def parse_configs(text):
    out = []
    for c in text.split(","):
        c = c.strip().lower().rstrip("%")
        if c == "auto":
            out.append("auto")
        elif c.isdigit() and 0 <= int(c) <= 100:
            out.append(str(int(c)))
        else:
            raise SystemExit(f"bad config '{c}' (use auto or 0-100)")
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
    outdir = Path(args.out)
    outdir.mkdir(parents=True, exist_ok=True)

    def on_signal(signum, _frame):
        raise KeyboardInterrupt(f"signal {signum}")
    signal.signal(signal.SIGTERM, on_signal)

    results = {}
    try:
        for cfg in configs:
            start_temp, sampler, reqs, t0 = run_config(ctl, args, cfg)
            write_csv(outdir / f"samples-{cfg}.csv", SAMPLE_FIELDS, sampler.rows)
            write_csv(outdir / f"requests-{cfg}.csv", REQUEST_FIELDS, reqs)
            results[cfg] = summarize_config(start_temp, sampler.rows, reqs, t0, args)
            write_summary(outdir, results, args)
            log(f"config {cfg} done: eq gen {fmt(results[cfg]['eq_gen_tps'], 2)} t/s")
    except KeyboardInterrupt:
        log("interrupted; fans restored to auto")
    finally:
        ctl.auto()
        if results:
            write_summary(outdir, results, args)
    log(f"results in {outdir}")
    return results


# ---------------------------------------------------------------- self-test

FAKE_CTL = r'''#!{py}
import json, os, sys, time, random, signal
state = os.path.join(os.path.dirname(os.path.abspath(__file__)), "mode")
def setmode(m): open(state, "w").write(m)
def getmode():
    try: return open(state).read()
    except OSError: return "auto"
a = sys.argv[1:]
if a[:1] == ["sensors"]:
    hot = 60 if getmode() == "auto" else 55
    print(json.dumps({{"aggregates": {{"averageCPU": hot-5, "computerAverage": hot-8, "failsafeHotSet": hot,
        "highest": hot, "highestCPU": hot-2}}, "sensors": [
        {{"key": "Tp01", "id": "a", "name": "CPU 1", "area": "cpu", "celsius": hot-2, "valid": True}},
        {{"key": "Tg01", "id": "b", "name": "GPU 1", "area": "gpu", "celsius": hot-4, "valid": True}},
        {{"key": "TB0T", "id": "c", "name": "Battery", "area": "battery", "celsius": 30.5, "valid": True}},
        {{"key": "Tx", "id": "d", "name": "Dead", "area": "gpu", "celsius": None, "valid": False}}]}}))
elif a[:1] == ["list"]:
    rpm = 2300 if getmode() == "auto" else 4000
    print(json.dumps({{"fans": [{{"index": i, "actualRPM": rpm + 10*i, "mode": 0 if getmode() == "auto" else 1}}
                                for i in range(2)], "monitorOnly": False}}))
elif a[:1] == ["power"]:
    iv = float(a[a.index("--interval")+1]) if "--interval" in a else 1.0
    while True:
        print(json.dumps({{"t": time.time(), "soc": 20+random.random(), "cpu": 12.0, "gpu": 6.0, "ane": 0.0,
                          "dram": 2.0, "system": None if random.random() < .2 else 35.0}}), flush=True)
        time.sleep(iv)
elif a[:2] == ["set", "all"]:
    setmode("fixed")
    signal.signal(signal.SIGTERM, lambda *x: (setmode("auto"), sys.exit(0)))
    time.sleep(float(a[a.index("--hold")+1])); setmode("auto")
elif a[:2] == ["auto", "all"]:
    setmode("auto")
else:
    sys.exit(2)
'''


def self_test():
    import http.server
    import socketserver
    seen = []

    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            seen.append(body)
            time.sleep(0.25)
            out = json.dumps({"content": "x", "timings": {"prompt_n": 1500, "prompt_per_second": 400.0,
                              "predicted_n": body["n_predict"], "predicted_per_second": 50.0}}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)

    srv = socketserver.ThreadingTCPServer(("127.0.0.1", 0), H)
    srv.daemon_threads = True
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    with tempfile.TemporaryDirectory() as td:
        ctl = Path(td) / "fakectl"
        ctl.write_text(FAKE_CTL.format(py=sys.executable))
        ctl.chmod(0o755)
        out = Path(td) / "out"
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
    srv.shutdown()
    print("SELF-TEST PASSED")


# ---------------------------------------------------------------- CLI

def parse_args(argv=None):
    p = argparse.ArgumentParser(description="FanPilot fan-config vs LLM throughput benchmark")
    p.add_argument("--url", default="http://127.0.0.1:11435")
    p.add_argument("--model", help="model name as known to llama-server (required for runs)")
    p.add_argument("--list-models", action="store_true", help="GET /v1/models and exit")
    p.add_argument("--ctl", default=DEFAULT_CTL, help="path to fanpilotctl")
    p.add_argument("--configs", default="auto,50,75,100")
    p.add_argument("--duration", type=float, default=480, help="load seconds per config")
    p.add_argument("--start-temp", type=float, default=70, help="cool down to this failsafe hot-set C")
    p.add_argument("--cooldown-max", type=float, default=300)
    p.add_argument("--sample-interval", type=float, default=2)
    p.add_argument("--n-predict", type=int, default=512)
    p.add_argument("--seed", type=int, default=42)
    p.add_argument("--request-timeout", type=float, default=600)
    p.add_argument("--cold-window", type=float, default=120)
    p.add_argument("--eq-window", type=float, default=180)
    p.add_argument("--out", default=str(REPO_ROOT / "bench-results" / datetime.now().strftime("%Y%m%d-%H%M%S")))
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--self-test", action="store_true")
    p.add_argument("--yes", action="store_true", help="skip confirmation")
    return p.parse_args(argv)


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
    configs = parse_configs(args.configs)
    if args.eq_window > args.duration or args.cold_window > args.duration:
        raise SystemExit("--duration must be at least as long as the cold and equilibrium windows")
    print_plan(args, configs)
    if args.dry_run:
        return
    if not args.yes:
        if not sys.stdin.isatty() or input("Proceed? [y/N] ").strip().lower() not in ("y", "yes"):
            raise SystemExit("aborted (pass --yes to skip the prompt)")
    if not os.access(args.ctl, os.X_OK):
        raise SystemExit(f"fanpilotctl not found/executable at {args.ctl}")
    run_all(args)


if __name__ == "__main__":
    main()
