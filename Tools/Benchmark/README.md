# Fan-cooling vs LLM throughput benchmark

`bench.py` answers: does more cooling improve sustained local-LLM inference throughput on this Mac, and at what cost in fan speed and noise?

It runs the same llama.cpp `/completion` workload (fixed ~1500-token prompt, `n_predict` 512, temperature 0, fixed seed, `cache_prompt: false`, one request at a time) under several fan configurations and records temperatures, fan RPM, power and tokens/s, for the first 120 s ("cold") and the last 180 s ("equilibrium") of each load phase.

Configurations: `auto` (Apple control) and fixed percentages applied with `fanpilotctl set all N% --hold ...`. Before each one the Mac cools down on auto until the failsafe hot set is at most `--start-temp` (70 C) or `--cooldown-max` (300 s) has passed.

## Prerequisites

- FanPilot helper installed (needed for fixed configs) and `.build/release/fanpilotctl` built (or pass `--ctl`).
- `llama-server` running; pick a model (`python3 Tools/Benchmark/bench.py --list-models`).
- On AC power, lid and placement the same for every run, nothing else heavy running (no other inference, builds, video).
- `fanpilotctl power --json` is optional; without it the power and tokens/J columns are empty.

## Commands

```
# 1. Check the plan and time estimate; contacts nothing
python3 Tools/Benchmark/bench.py --dry-run --model <MODEL>

# 2. Real run (asks for confirmation; --yes skips it)
python3 Tools/Benchmark/bench.py --model <MODEL>

# Custom configs / shorter run
python3 Tools/Benchmark/bench.py --model <MODEL> --configs auto,60,100 --duration 600

# Verify the harness itself against a local mock (no real server, no fan changes)
python3 Tools/Benchmark/bench.py --self-test
```

Other options: `--url`, `--ctl`, `--start-temp`, `--cooldown-max`, `--sample-interval`, `--n-predict`, `--seed`, `--cold-window`, `--eq-window`, `--out`.

## Duration

About 4 configs x (cooldown up to 5 min + 8 min load) = 32 min if the Mac is already cool, up to about 53 min. The exact estimate is printed before starting.

## Output

Written to `bench-results/<timestamp>/` (gitignored): `samples-<config>.csv` (temperatures, RPM, mode, power every sample interval), `requests-<config>.csv` (per-request timings), `summary.md`, `summary.json`.

Reading `summary.md`, per config:

- `start C`: failsafe hot-set temperature when the load began.
- `cold` / `eq` gen and prompt t/s: median over requests that started in the first 120 s / last 180 s. Generation t/s is the headline metric; prompt t/s shows compute-bound throttling.
- `eq gen vs auto %`: equilibrium generation speed relative to `auto`. 100 means no gain; the gap to 100 is what extra cooling buys.
- `hotset`, `GPU`, `CPU`, `batt` mean/max: temperatures over the equilibrium window (hot set is what the helper's failsafe watches).
- `fan RPM`: mean actual RPM over the equilibrium window, the noise cost.
- `SoC W`, `system W`: mean power; `tok/J`: generated tokens per joule of SoC energy. Higher cooling that raises t/s but lowers tok/J is a trade-off.

Differences of a few percent are within run-to-run noise; repeat before concluding.

## Safety

- Fans are returned to auto (`fanpilotctl auto all`) before and after every phase, in a `finally` block, and on Ctrl-C or SIGTERM. Ctrl-C is safe; completed configs are still summarized.
- The fixed-speed hold is a background `set --hold` process terminated when the phase ends, and its hold is 60 s longer than the phase so it cannot lapse mid-load.
- The helper's thermal failsafe still applies at all times.
- Requests go only to `--url`; nothing is sent in `--dry-run`, and `--list-models` is the only call made when you ask for it.
