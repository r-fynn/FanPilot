# Fan-cooling vs LLM throughput benchmark

`bench.py` answers: does more cooling improve sustained local-LLM inference throughput on this Mac, and at what cost in fan speed and noise?

It runs the same llama.cpp `/completion` workload (fixed ~1500-token prompt, `n_predict` 512, temperature 0, fixed seed, `cache_prompt: false`, one request at a time) under several fan configurations and records temperatures, fan RPM, power and tokens/s, for the first 120 s ("cold") and the last 180 s ("equilibrium") of each load phase.

Configurations: `auto` (Apple control) and fixed percentages (30-100) applied with `fanpilotctl set all N% --hold ...`. Before each one the Mac cools down on auto until the failsafe hot set is at most `--start-temp` (70 C) or `--cooldown-max` (300 s) has passed. Fixed levels below 30 % are refused (minutes of full load with the fans near minimum).
## Prerequisites
- **FanPilot must be on System (or the app quit).** If the app holds the fans (Curve, Manual, Smart Cooling...) it undoes `auto` and takes back fixed holds within seconds, so results would be mislabelled. The script runs `fanpilotctl status` first and refuses to start if any fan shows `Held yes`.
- FanPilot helper installed (needed for fixed configs) and `.build/release/fanpilotctl` built (or pass `--ctl`).
- `llama-server` running; pick a model (`python3 Tools/Benchmark/bench.py --list-models`).
- On AC power, lid and placement the same for every run, nothing else heavy running (no other inference, builds, video).
- `fanpilotctl power --json` is optional; without it the power and tokens/J columns are empty.
## Commands
```
# 1. Check the plan and time estimate; contacts nothing
python3 Tools/Benchmark/bench.py --dry-run --model <MODEL>
# 2. Real run (asks for confirmation; --yes skips it). Default configs: auto,45,55,65,75,100
python3 Tools/Benchmark/bench.py --model <MODEL>
# Custom configs / shorter run
python3 Tools/Benchmark/bench.py --model <MODEL> --configs auto,60,100 --duration 600
# Calibration: steady load, step fixed fan levels (default 40,55,70,85,100)
python3 Tools/Benchmark/bench.py --calibrate --model <MODEL>
# Verify the harness itself against a mock server and a fake fanpilotctl (no fan changes)
python3 Tools/Benchmark/bench.py --self-test
```
Other options: `--url`, `--ctl`, `--start-temp`, `--cooldown-max`, `--sample-interval`, `--n-predict`, `--seed`, `--cold-window`, `--eq-window`, `--out`; calibration: `--cal-levels`, `--cal-window` (60), `--cal-tol` (0.5), `--cal-max` (360).
## Duration
Benchmark: 6 configs x (cooldown up to 5 min + 8 min load) = about 49 min if the Mac is already cool, up to about 1 h 20 min. Calibration: 5 levels x 1 to 6 min = roughly 5 to 30 min. Exact estimates are printed before starting.
## Checks during a run
The sampler compares the fans with the config every sample: `auto` needs all fans in auto mode; `N%` needs manual mode with the target within 3 % of N % of the range, and the `set --hold` process must still be alive. On a mismatch (3 samples in a row) or a dead holder, that config is aborted, marked `INVALID` in the summary and left out of the verdict, fans go back to auto, and the next config continues. This also catches the app or the failsafe taking the fans.
## Output

Written to `bench-results/<timestamp>/` (gitignored): `samples-<config>.csv` (temperatures, RPM, mode, power every sample interval), `requests-<config>.csv` (per-request timings), `summary.md`, `summary.json`; in calibration mode `calibration.csv`, `calibration.md`, `samples-calibrate.csv`.

Reading `summary.md`, per config:

- `start C`: failsafe hot-set temperature when the load began.
- `cold` / `eq` gen and prompt t/s: median over requests that started in the first 120 s / last 180 s. Generation t/s is the headline metric; prompt t/s shows compute-bound throttling.
- `eq gen vs auto %`: equilibrium generation speed relative to `auto`. 100 means no gain; the gap to 100 is what extra cooling buys.
- `hotset`, `GPU`, `CPU`, `batt` mean/max: temperatures over the equilibrium window (hot set is what the helper's failsafe watches).
- `hotset>=100 samples`: equilibrium samples where the hot set reached 100 C or more (the default failsafe trip point). `TCMb` / `TVD0` mean/max: the two sensors that run hottest under combined CPU+GPU load.
- `fan %` / `fan RPM`: mean actual fan position in its min..max range / RPM over the equilibrium window, the noise cost.
- `SoC W`, `system W`: mean power; `tok/J`: generated tokens per joule of SoC energy. Higher cooling that raises t/s but lowers tok/J is a trade-off.

### Verdict
Below the table: the best equilibrium gen t/s config, then the **lowest fixed fan level within 2 % (and 5 %) of the best**. Fans above that level buy no measurable speed, only noise. It also prints `auto`'s mean fan % for comparison: if the verdict level is well below it, a fixed or Smart Cooling target around that level should be as fast and quieter. If only `auto` qualifies, no fixed level matched Apple's control. Invalid configs are excluded.
### Calibration table
`calibration.md`: per fixed fan level, the steady SoC power, filtered temperature max (highest CPU and GPU), hot set and RPM at the same load, plus whether the level settled (`settled`, or `max time reached`). Read it as a thermal curve: temperature vs fan % at that power shows how much each extra fan step actually cools, and where it flattens. Use it to choose curve points or a Smart Cooling target temperature.
Differences of a few percent are within run-to-run noise; repeat before concluding.

## Safety

- Fans are returned to auto (`fanpilotctl auto all`) before and after every phase, in a `finally` block, and on Ctrl-C or SIGTERM. Both modes refuse to start while any fan is held. Ctrl-C is safe; completed configs are still summarized.
- The fixed-speed hold is a background `set --hold` process terminated when the phase ends, and its hold is 60 s longer than the phase so it cannot lapse mid-load.
- The helper's thermal failsafe still applies at all times.
- Requests go only to `--url`; nothing is sent in `--dry-run`, and `--list-models` is the only call made when you ask for it.

## Shared heat limits
The benchmark follows the machine-wide limits in `~/.config/llm-stack/thermal.json`
(`{"target_celsius": 90, "ceiling_celsius": 100}` by default; see `docs/thermal-envelope.md`):
a config starts only once the hot set is at or below `min(--start-temp, target)`, and a config is
aborted and marked INVALID ("thermal ceiling") when the hot set stays at or above `ceiling` for 120 s.
The file is re-read on every sample, so edits apply to a running benchmark.

## What the verdict optimises for
The main goal is keeping the laptop cool under sustained LLM work, not speed. Both `summary.md` and
`calibration.md` lead with **the lowest fan level that holds the hot set at or below the shared target
(thermal.json, 90 C) and the battery at or below 35 C at this load**. If no level manages it, fans
alone cannot hold the load and the jobs' back-off (thermal.json) has to. Tokens/s is secondary
information. For building the fan curve, `--calibrate` is the primary run (steady temperatures per fan
level); the throughput run is optional.

## Policy comparison (`--compare`)
A randomized-crossover comparison of fan-control policies (arms) on one scripted local-LLM workload, scored against chip <= 80 C, battery <= 33 C and component longevity (noise is ignored). Arms: `smart` (the FanPilot app with its saved settings), `macos` (the app on System, so macOS controls the fans), any `--compare-settings PATH` (saved-policy JSON, settings JSON or plist export; arm name = file stem). Names may repeat: `--arms macos,macos` is Apple against Apple (repeatability; the second is `macos#2`). The first arm is A (the reference), the second B; differences are B - A. The bench never holds or sets fans. The app is switched by quitting it, `defaults import` of a modified copy of the settings, and relaunching; the original export is saved as `app-settings-original.plist` and restored at the end (also on Ctrl-C/SIGTERM/error).

**Blocks and order.** A block runs every arm once on the same seeded trace (seed + block - 1, so traces differ between blocks). `--blocks N`, `--block-order AB|BA|random` (random = seeded balanced draw, equal AB and BA for two arms; `--block-seed` is recorded, drawn if omitted). *Limitation:* after a macOS arm macOS idle-stops the fans and FanPilot by design cannot take over idle-stopped fans, so a FanPilot arm that follows a macOS arm (BA, or the first arm of the next block) can fail its ownership preflight. The bench waits up to `--own-wait` (120 s) and then marks the arm INVALID and the block **ORDER-LIMITED** and reports it; it never heats the machine to force macOS to spin the fans. AB blocks only suffer this at the start of the next block. Prefer AB, or accept that BA works only when macOS leaves the fans spinning.

**Equal arms.** Every arm has the same scored duration (`--compare-minutes` of load plus `--tail-min` of idle recovery). A failsafe trip is recorded (count, seconds active, longest run, peak hot set) but does not end the arm; only a failsafe active continuously for more than `--failsafe-abort-s` (30 s) aborts it. Reports carry equal-time metrics and equal-work metrics (per completed request, J per token, time to the N-th request, and an equal-span re-score of every arm over the span all arms completed when one aborts).

**Start state, before every arm.** The arm's settings are applied, then the bench waits for `--idle-stable-s` (300 s) of stable idle: chip and hot-set slopes within `--slope-tol` (0.3 C/min), mean SoC <= `--idle-soc-w` (10 W), chip within `--compare-chip-tol` (2 C), battery within `--compare-batt-tol` (1 C) and the room proxy within `--room-tol` (1 C) of the block reference (the first arm of the block sets the reference and must idle below `--compare-start-temp`). FanPilot arms must own both fans. The macos arm also waits for macOS's own idle state: fans idle-stopped (mode 3) or, if macOS never stops them, a stable auto RPM held for `--macos-idle-wait`. If this is not reached within `--compare-cooldown-max` (1800 s) the arm is DEFERRED and not started; it never starts warm. The start state (fans, chip, hot set, battery, room, SoC, charge, thermal pressure, swap) is recorded per arm in compare.md.

**Room.** The room proxy is the "Trackpad Actuator" sensor (lowest and uncorrelated with load; slightly cooled by the fans), recorded continuously and taken from the matched idle before each arm; temperature-above-room is reported. `--room-c` overrides it.

**Workload** (`--compare-minutes`, default 40; seeded; requests arrive at **fixed clock times**, so a faster policy does not get the next request earlier; a request still running when the next is due queues and `queue_s` is recorded): cold 2, prefill 2, chat 10, idle 5, burst 3, sustained (~42 % busy) 10, **band** 8 (about 50 % busy with natural bursts, 15-20 W SoC, aimed at holding the chip in 72-82 C so FanPilot's temperature trim and "danger" rule are exercised; 6 min at `--compare-minutes 30`; tune with `--band-duty`). The schedule is planned once from service times measured in the warm-up and capped at `--max-duty` in the plan only. Requests stream (`"stream": true`): TTFT from scheduled arrival and from send, inter-token latency, end-to-end p50/p95 from arrival and from send, prompt/generated tokens, failures, queue delay.

**Per-sample columns** (`samples-compare-bN-<arm>.csv`, every `--sample-interval` s, no root): `t, elapsed, scored_s, arm, phase` (`match`, the load phases, `recovery`; only the load phases and `recovery` are scored); `hotset, highest, highestCPU, averageCPU, gpu_max, battery_max, TCMb, TVD0, room_c, sens_age_s, snap`; one `T_<key>` column per valid temperature sensor (about 300 here: cores, GPU clusters, SoC dies, TB0T/TB1T/TB2T and the gas gauge separately, SSD and NAND, airflow, charger and power-supply proximity, Thunderbolt, trackpad, actuator, wireless, ...; `T_` + key with punctuation as `_`); per fan `;`-lists `fan_rpms, fan_targets, fan_modes, fan_owned, fan_guard, fan_pending, fan_fault` plus `fan_rpm_mean, fan_pct_mean`; `failsafe`; `soc, cpu, gpu, ane, dram, system`; `batt_pct, batt_charging, batt_ext, batt_ma` (signed, + = charging), `batt_mv, batt_temp_c, therm_pressure, disk_read_b, disk_write_b` (internal disk = the block driver with the most traffic), `swap_used_mb`; and the FanPilot app's own controller log joined by timestamp (`fp_driver, fp_commanded_pct, fp_power_demand_pct, fp_batt_demand_pct, fp_power_floor_pct, fp_mode, fp_failsafe_sensor`; the log in `~/Library/Logs/FanPilot` is also copied to `fanpilot-log-*.csv`). Column names are sensor keys; names and areas are in `fanpilotctl sensors --all`. The hot-set winning sensor is only exposed by FanPilot's log while the failsafe is active (`fp_failsafe_sensor`); not otherwise.
Cost control: the app snapshot file (~1 s, free) supplies hot set/chip/battery; one `fanpilotctl status --json` per sample supplies the fans; `sensors --all --json` (each call takes about 2 s) runs on a background thread every `--sensor-interval` (4 s; each row records `sens_age_s`); battery/disk/swap/thermal pressure every `--slow-every` samples. `--observer-overhead SECONDS` measures the idle cost (SoC W off/on and CPU per second).

**Controller-behaviour metrics:** fan target direction changes (> 5 % of range) total and per minute, time hunting (>= 3 reversals within 60 s), chip seconds in 75-80 C and 72-82 C, overshoot above 80 C, settling time after each phase step, the band phase alone, and the controller log's driver seconds, mean commanded / power demand / battery demand.

**Decisions.** `--margins JSON` (defaults `{"failsafe_trips_max": 0, "throughput_loss_pct_max": 3.0, "chip_degmin_over_80_diff_max": 0.0, "batt_peak_diff_max_c": 0.5}`): per block and pair pass / fail / inconclusive (inconclusive when an arm aborted, was deferred, order-limited, or a quantity is missing), and a paired-difference table (B - A) with every block listed. `--summarize DIR...` pools the paired differences of several run folders (`compare-blocks.json`): mean and 95 % t interval; with 3 or more usable blocks the decision table gives pass (interval within the margin), fail (entirely beyond) or inconclusive.

```
# plan only (reads the app defaults, changes nothing)
uv run Tools/Benchmark/bench.py --compare --dry-run --model <MODEL> --blocks 2 --block-order random
# (a) 30-minute-workload trial, one block, AB: about 2 x (5-30 min match + 30 + 5) = 80-160 min
uv run Tools/Benchmark/bench.py --compare --model <MODEL> --arms smart,macos --compare-minutes 30 --blocks 1 --block-order AB
# (b) one Astra block, full length: 2 x (5-30 + 40 + 5) = about 100-170 min; run 4+ blocks over several days, then pool
uv run Tools/Benchmark/bench.py --compare --model <MODEL> --arms smart,macos --blocks 1 --block-order random --out bench-results/astra-01
uv run Tools/Benchmark/bench.py --summarize bench-results/astra-*
# Apple against Apple repeatability
uv run Tools/Benchmark/bench.py --compare --model <MODEL> --arms macos,macos --compare-minutes 30
# read-only checks
uv run Tools/Benchmark/bench.py --probe-sources
uv run Tools/Benchmark/bench.py --observer-overhead 60
```
Output: `compare.md` (decisions, paired differences, all metrics, equal-work view, start states, validity), `compare.csv` (one row per arm run), `compare-blocks.json` (for `--summarize`), `samples-compare-*`, `requests-compare-*`, `schedule-compare-bN.csv`, `phases-compare.csv`, `fanpilot-log-*.csv`, `app-settings-original.plist`. An arm is aborted (not the whole comparison) when the failsafe stays active continuously over `--failsafe-abort-s`, the thermal.json emergency clock trips, the load fails five times in a row, or (macOS arm) a fan is held in manual mode.
Not implemented (needs root or hardware): powermetrics capture, wall-meter/USB-C PD energy, an intake-air thermometer (the room value is a proxy), noise (dBA), external surface probes, cell-level battery data beyond the pack channels, and per-fan bearing/hour accounting beyond RPM, revolutions and starts.
