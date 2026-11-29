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
Compares fan-control policies (arms) on the same scripted local-LLM workload and scores them against the goals chip <= 80 C, battery <= 33 C and component longevity (noise is ignored).
Arms: `smart` (the FanPilot app in control with its saved Smart/curve settings), `macos` (the app on System, so macOS controls the fans), and any `--compare-settings PATH` (a saved-policy JSON, a settings JSON or a plist export; arm name = file stem). The bench never holds or sets fans in any arm.
The app is switched by quitting it (`osascript`), `defaults import com.fanpilot.app` of a modified copy of the exported settings (`fanpilot.settings.v1`: `policy.perFan[].mode` = `auto` for System, the saved temperature mode otherwise, with `resumeOnLaunch` on), and relaunching it. The original export is saved as `app-settings-original.plist` in the run folder and restored at the end, also on Ctrl-C, SIGTERM or an error.
Run order: all FanPilot arms first (interleaved ABAB with `--repeat N`), then the `macos` arms, so a FanPilot arm never follows a macos arm (macOS idle-stops the fans, mode 3 / 0 RPM, while it cools the machine, and FanPilot by design never takes over an idle-stopped fan). Trade-off: the arm is confounded with time order, since macos always runs last; keep room conditions stable.

FanPilot arm start: the arm's settings are applied (quit, `defaults import`, relaunch) and the Mac cools down under them until chip highest < `--compare-start-temp` (55 C) and the battery is not above its starting reference + `--compare-batt-tol` (1 C), or `--compare-cooldown-max` (900 s) passes. Preflight: both fans must be held by FanPilot (`fanpilotctl status` Held yes, not idle stop), checked after applying and again after the cooldown; if a fan is not owned after `--own-wait` (120 s) the arm is INVALID ("fans idle-stopped by macOS; FanPilot cannot take them over") and the next arm starts; the bench never warms the machine up to make macOS spin fans. `macos` arm start: app on System, fans released, then cooldown. compare.md has a per-arm start state line (fan modes/RPM, chip, hot set and battery temperatures).

Workload (scaled by `--compare-minutes`, default 32; seeded, identical for every arm; pauses are not shrunk for short runs): cold start 2 min (medium requests 10-30 s apart), long-prompt prefill 2 (one prompt of `--prefill-chars`, default 24000 = about 6k tokens, every 20-40 s), chat-like requests with seeded 5-60 s pauses 10, sustained ~42 % duty 10, idle 5, bursts 3 (3-4 back-to-back requests, then 45-75 s quiet). Target average SoC power over any minute is about 12-20 W. `--max-duty` (default 0.5) is a guard: if the measured busy fraction over the last 60 s exceeds it the load rests (reported as "duty-guard rest s"). `--dry-run` prints the expected busy fraction and average power per phase. A warm-up pair of requests before the first arm loads the model and checks that the long prompt fits the server context.
```
# plan only (reads the app defaults, changes nothing)
uv run Tools/Benchmark/bench.py --compare --dry-run --model <MODEL> --compare-minutes 10
# 10-minute smoke run
uv run Tools/Benchmark/bench.py --compare --model <MODEL> --arms smart,macos --compare-minutes 10 --room-c 22
# full run: smart,previous,smart,previous, then macos,macos
uv run Tools/Benchmark/bench.py --compare --model <MODEL> --arms smart,macos,previous --compare-settings prev.json --repeat 2 --room-c 22
# score an existing samples CSV
uv run Tools/Benchmark/bench.py --score-csv bench-results/<run>/samples-map.csv --fan-max 7826,7826
```
Output: `compare.md` (side-by-side table), `compare.csv` (one row per run), `samples-compare-<arm>-r<N>.csv` (with `arm`, `phase`, `failsafe` columns), `requests-compare-*.csv`, `phases-compare.csv`, `app-settings-original.plist`. A run is aborted (not the whole comparison) when the failsafe stays active over 120 s, the thermal.json ceiling clock trips, the load fails five times in a row, or (macOS arm) a fan is held in manual mode. Ambient room temperature is not controlled: enter it with `--room-c` and compare only runs made under the same room conditions.
