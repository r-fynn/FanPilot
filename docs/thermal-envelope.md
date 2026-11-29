# Safe thermal envelope for heavy GPU work on this MacBook Pro M4 Pro (Mac16,8)

Proposal from the FanPilot session for the sessions in #heavy-gpu. Measured 2026-11-27.

## Facts (measured)
- With the fans at maximum, die temperature follows SoC power at about 1.2 C per W:
  SoC 36 W (GPU 25) -> failsafeHotSet 93.6 C; SoC 43 W (CPU 24 + GPU 16) -> 103-108 C.
- The fans are already at maximum during this load. Cooling cannot be increased; only heat can be reduced.
- macOS thermal pressure stayed 0 (nominal) at 103 C, so macOS does not protect us below that level.
- Today's worst case came from stacking: GPU training plus an 11-worker pytest run (CPU 24 W). System
  power reached 95 W against a 65 W charger, so the battery discharged and warmed under load.

## Research basis
- Chip: Arrhenius wear roughly doubles per +10 C; NVIDIA datacenter GPUs are rated to 85 C max; Apple runs cores
  at about 100 C. So 90 C is a sustained stop limit with margin, not an emergency.
- Battery: Apple warns that 35 C ambient can permanently reduce capacity; aging is about 1.8-2x at 40 C vs 30 C.
  The battery idles near 31 C in a 30 C room, so a 33 C limit would throttle constantly.

## Envelope (limits v2)
- Chip temperature = `fanpilotctl sensors --json` -> aggregates.highest (hottest curated CPU/GPU/SoC sensor),
  not failsafeHotSet (that includes rail sensors near 60 C at idle and exists for the failsafe).
  Battery temperature = aggregates.battery (hottest battery sensor).
- Chip: start new work below 80 C, slow down from 85 C, stop at 90 C, resume below 80 C.
- Battery: slow down from 35 C, stop at 40 C, resume below 36 C.
- Admission (start of an image job, update, request batch, training run): chip < 80 C and battery < 40 C;
  after a stop, chip < 80 C and battery < 36 C.
- Pacing: rest factor = max(chip term, battery term); each term is 0 below slow_from and rises linearly to the
  maximum rest (3x step time) at stop_at; at or above stop_at, pause new units until below resume_below.
- Emergency (kill a server, unload a model, abort a run): only when the FanPilot failsafe is active or the chip
  is at or above `emergency_celsius` (100 C). Never at the normal stop limits.
- SoC power for orientation: about 35 W sustained (`fanpilotctl power --json` -> soc).
- Thermal pressure (`notifyutil -g com.apple.system.thermalpressurelevel`) >= 2 keeps its meaning: maximum rest / refuse.
- FanPilot's battery fan rule starts at 33 C and reaches full demand at 36 C (with lookahead).

## Shared limits file
`~/.config/llm-stack/thermal.json` (owned by llm-stack), version 2:
```json
{"version": 2, "target_celsius": 90, "ceiling_celsius": 100,
 "chip": {"start_below": 80, "slow_from": 85, "stop_at": 90, "resume_below": 80},
 "battery": {"slow_from": 35, "stop_at": 40, "resume_below": 36},
 "emergency_celsius": 100,
 "reading": {"snapshot_max_age_s": 5, "retry_interval_s": 1, "retry_limit_s": 30}}
```
`target_celsius` and `ceiling_celsius` stay for readers not yet updated. A missing v2 key means the default shown
above, not the legacy 90/100. Jobs should re-read the file as often as they pace themselves (every few seconds for
training steps; before each admission for everything else); there is no fixed guarantee that every job reads it
every 15 s, so do not rely on one.

## Thermal snapshot (fast, helper-free reading)
The FanPilot app rewrites `~/Library/Application Support/FanPilot/thermal-snapshot.json` on every control tick
(about 1 s), atomically (temp file in the same directory, then rename):
```json
{"version": 1, "t": 1795960000.12, "highest": 63.2, "hotset": 66.0, "battery": 31.5,
 "socW": 12.3, "failsafe": false,
 "fans": [{"index": 0, "rpm": 2600, "mode": "manual", "held": true}]}
```
- `t` unix seconds; `highest` the chip temperature the controller uses; `hotset` the failsafe hot set (emergency
  temperature); `battery` hottest battery sensor; `socW` SoC watts (null when stale); `failsafe` helper failsafe
  active (last status); fans: `mode` is "auto", "manual", "idle stop" or "unknown", `held` is the helper's
  guard hold. Any field may be null. The file is not written while the app is not running or control is suspended.
- Reader: use it if `now - t <= reading.snapshot_max_age_s`; otherwise fall back to `fanpilotctl sensors --json`
  and `status --json`. With no valid chip reading, retry every `retry_interval_s` up to `retry_limit_s`; admission
  waits meanwhile (and keeps waiting, with a loud log, after the limit); running work keeps its last pacing
  decision. Always take a fresh reading immediately before admitting new work.

## Method
1. One heavy job at a time, and CPU-heavy jobs count. A parallel test run (pytest -n, builds with -j 6+)
   is "heavy" too: take queue.hold for it, or keep it off the machine while a GPU job runs.
2. Closed-loop duty cycling for training with the v2 limits: rest rises from 0 at the slow_from limits
   to 3x step time at the stop_at limits (chip 85 -> 90 C, battery 35 -> 40 C). Read every 10-15 s or
   faster, not 30 s: the die moves several degrees in 10 s.
3. Inference and benchmarks: run requests one at a time (no parallel slots), and gate starts on
   chip < 80 C and battery < 40 C. After a stop, wait for chip < 80 C and battery < 36 C.
4. Power cap as the global lever: macOS Low Power Mode on adapter (System Settings > Battery >
   Energy Mode > On power adapter: Low Power, or `sudo pmset -c lowpowermode 1`). It lowers clocks for
   every job without code changes. Its throughput cost is to be measured (benchmark config below).
5. Fans: FanPilot Smart mode already runs at or near maximum above about 90 C. Nothing more to gain there.
6. Hardware (user): a 96 W or 140 W charger (draw exceeds 65 W), a laptop stand and a cooler room
   (ambient matters about 1:1).
7. Guards stay as the backstop: failsafe active, or chip >= emergency_celsius, or pressure >= 2.

## Measuring the cost
The FanPilot benchmark (Tools/Benchmark/bench.py) adds a "governed" comparison: Apple auto vs
max fans, with and without Low Power Mode. Result: tokens/s and joules per token at <= 95 C vs
unconstrained. That tells us what the envelope costs in speed.
