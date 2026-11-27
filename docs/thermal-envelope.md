# Safe thermal envelope for heavy GPU work on this MacBook Pro M4 Pro (Mac16,8)

Proposal from the FanPilot session for the sessions in #heavy-gpu. Measured 2026-11-27.

## Facts (measured)
- With the fans at maximum, die temperature follows SoC power at about 1.2 C per W:
  SoC 36 W (GPU 25) -> failsafeHotSet 93.6 C; SoC 43 W (CPU 24 + GPU 16) -> 103-108 C.
- The fans are already at maximum during this load. Cooling cannot be increased; only heat can be reduced.
- macOS thermal pressure stayed 0 (nominal) at 103 C, so macOS does not protect us below that level.
- Today's worst case came from stacking: GPU training plus an 11-worker pytest run (CPU 24 W). System
  power reached 95 W against a 65 W charger, so the battery discharged and warmed under load.

## Envelope (targets)
- Die (`fanpilotctl sensors --json` -> aggregates.failsafeHotSet): sustained <= 95 C (setpoint), brief
  peaks to 100 C acceptable, never sustained above 100 C.
- SoC power budget for that: about 35 W sustained (`fanpilotctl power --json` -> soc).
- Battery (hottest area=battery sensor): <= 35 C target, 40 C hard limit.
- Thermal pressure (`notifyutil -g com.apple.system.thermalpressurelevel`): stays 0.

## Shared limits file
`~/.config/llm-stack/thermal.json` = `{"target_celsius": 90, "ceiling_celsius": 100}` (owned by llm-stack).
Every heavy job reads it every 15 s or more often. `target` is where back-off starts; `ceiling` is full back-off
and starts the abort clock. Training at 90/100 settles near 95 C. 110 C is only the guards' backstop.

## Method
1. One heavy job at a time, and CPU-heavy jobs count. A parallel test run (pytest -n, builds with -j 6+)
   is "heavy" too: take queue.hold for it, or keep it off the machine while a GPU job runs.
2. Closed-loop duty cycling for training, set lower than today's limits. thermal_throttle.py starts
   resting at 90 C and reaches the maximum rest (3x step time) at 100 C, instead of 100 -> 110. This
   settles near 95 C. Read every 10-15 s, not 30 s: the die moves several degrees in 10 s.
3. Inference and benchmarks: run requests one at a time (no parallel slots), and gate starts on
   hotset < 90 C. If sustained > 95 C, pause between requests until < 90 C.
4. Power cap as the global lever: macOS Low Power Mode on adapter (System Settings > Battery >
   Energy Mode > On power adapter: Low Power, or `sudo pmset -c lowpowermode 1`). It lowers clocks for
   every job without code changes. Its throughput cost is to be measured (benchmark config below).
5. Fans: FanPilot Smart mode already runs at or near maximum above about 90 C. Nothing more to gain there.
6. Hardware (user): a 96 W or 140 W charger (draw exceeds 65 W), a laptop stand and a cooler room
   (ambient matters about 1:1).
7. Guards stay as the backstop: stop at >= 110 C for 2 min with fans at max, or pressure >= 2.

## Measuring the cost
The FanPilot benchmark (Tools/Benchmark/bench.py) adds a "governed" comparison: Apple auto vs
max fans, with and without Low Power Mode. Result: tokens/s and joules per token at <= 95 C vs
unconstrained. That tells us what the envelope costs in speed.
