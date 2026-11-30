# Safe thermal envelope for heavy GPU work on this MacBook Pro M4 Pro (Mac16,8)

Proposal from the FanPilot session for the sessions in #heavy-gpu. Measured 2026-11-27.

## Facts (measured)
- With the fans at maximum, the effective hot-set value follows SoC power at about 1.2 C per W:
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
- Chip pacing measurement = snapshot `pacingC` (also available in CLI sensor aggregates).
  Legacy `highest` includes all curated non-Other areas and can include held readings; it is not strictly a fresh chip maximum.
  `hotsetEffective` is the emergency/control policy value, not a physical die measurement.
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
{"version": 2, "t": 1795960000.12, "highest": 63.2, "hotset": 66.0,
 "hotsetEffective": 66.0, "hotsetSensor": "smc:TVD0", "hotsetRawC": 66.0,
 "hotsetSampledAt": 1795960000.10, "hotsetFallback": false,
 "pacingC": 66.0, "pacingSensor": "smc:TVD0",
 "dieMax": 63.2, "tvd0": 66.0, "tcmb": 65.2, "rawHotspotMax": 82.5,
 "tvmr": 88.3, "tvmrLower": 64.5, "battery": 31.5, "socW": 12.3,
 "failsafe": false, "fans": [{"index": 0, "rpm": 2600, "mode": "manual", "held": true}]}
```
All v1 fields remain; readers must ignore unknown keys. Unknown/non-finite numbers encode as null.
- `t`: publication time in unix seconds. `highest`: legacy maximum across valid non-Other sensors,
  including held values and areas such as battery/storage. `battery`: hottest battery sensor.
- `pacingC` / `pacingSensor`: fresh unadjusted maximum and winning sensor ID over classified
  ordinary CPU/GPU/SoC channels, plus SMC TVD0, TCMb and off-grid/mixed TCMz. No raw hotspots,
  TVMR/TVMr, parked/held/carried samples or non-die Other rails. Mac16,8 raw candidates use
  the characterized Tp/Te/TCMz grid classification and filtered-key history; explicit TVD0/TCMb
  grid collisions remain ordinary. Other models keep conservative unadjusted classifications.
  These additive fields appear in version **2** of the app snapshot and in `sensors --json`
  under `aggregates`. Unknowns are null. They do not change `highest`, `hotset`, `dieMax`,
  `rawHotspotMax`, `failsafeHotSet`, job thresholds or external job readers.
- `dieMax`: unadjusted fresh maximum over CPU/GPU/SoC areas. `tvd0` / `tcmb`: fresh readings of
  TVD0 / TCMb. `rawHotspotMax`: unadjusted fresh maximum of selected SMC hot keys on the 1/64 C grid
  (excluding the parked 40 C placeholder). This observation includes families ineligible for the
  offset. Grid alignment is only a raw-sensor candidate heuristic: filtered values can collide
  with the grid, so this field alone does not establish the winning channel's semantics.
- `tvmr`: fresh TVMR; `tvmrLower`: fresh case-distinct TVMr. These remain outside the selected hot set.
- `hotsetEffective`: alias of legacy `hotset`, the app's effective policy-adjusted emergency value.
  `hotsetSensor`: winning sensor ID; `hotsetRawC`: its unadjusted reading;
  `hotsetSampledAt`: when that sensor was actually read (unix seconds, not file publication).
  `hotsetFallback`: true when the hot set was unavailable and `highest` was used. This is app
  telemetry, not the daemon's independently sampled/confirmed failsafe temperature.
- `socW`: SoC watts, null when stale. `failsafe`: helper's last reported active flag.
  Fans: `mode` is "auto", "manual", "idle stop" or "unknown"; `held` is the helper's guard hold.
- Fresh measurements must have been read in the current sensor refresh and must not be held or
  carried. SMC Other channels can otherwise be carried for ten seconds; HID can be carried too.
  `hotsetSampledAt` preserves the winner's observation time, including fallback/held readings.
  On Mac16,8, TVD0, TCMb, TVMR and TVMr are pinned every refresh: at most four additional
  single-key reads, fewer when already curated or watched. No new enumeration/connection is needed.
  This bounds read count; live I/O latency has not been measured in this sandbox.
  The file stops updating when the app stops or control is suspended.
- Reader: use it if `now - t <= reading.snapshot_max_age_s`; otherwise fall back to `fanpilotctl sensors --json`
  and `status --json`. With no valid chip reading, retry every `retry_interval_s` up to `retry_limit_s`; admission
  waits meanwhile (and keeps waiting, with a loud log, after the limit); running work keeps its last pacing
  decision. Always take a fresh reading immediately before admitting new work.

## TVMR evidence and limits

iSMC labels TVMR "Virtual Memory" (with case-distinct TVMr). Its physical input, encoding,
filtering/dynamics and component limit remain unresolved. It may be memory-related; it is neither
established as false/stale nor verified as DRAM junction temperature. TMVR is a different key.
TVMR is outside FanPilot's selected emergency/hot set, which does not establish whether Apple
firmware uses it. Keep it visible for independent observation rather than applying a die limit.

The sequential 2026-11-29 19:18:33 UTC capture recorded TVMR 107.0911 C, TVMr 68.84 C,
TCMz 101.765625 C, TVD0 89.9241104 C and TCMb 88.55 C. The replay test embeds those readings;
the older 81.765625 effective result belongs to a synthetic membership fixture. Neither establishes
an independent physical thermometer reading or the winning key of the earlier 101.4/104.2 incidents.

## Raw-hotspot policy

`HotSetRules.Policy` enables `Mac16,8-raw-minus20` only on Mac16,8, the only model characterized
in `docs/FORK.md` and the code comments. Other models now use `unadjusted` (zero offset);
there is no documented characterization supporting the former broad Apple Silicon shift.
On Mac16,8, eligible SMC `flt` readings from TCMz and Tp/Te families on the exact 1/64 C grid
can contribute **raw C + policy offset −20 C**. This is an operational nuisance-trip tradeoff,
not a calibration, physical temperature, or component safety limit. At an effective trigger of
100 C the shifted raw branch reaches its threshold at 120 C. Startup logs expose the policy,
offset and configured effective/raw thresholds; winning shifted log entries show raw plus offset.

TVD*, TCMb, ft* and all other non-characterized families retain full severity even if exactly on
the grid. A key observed off-grid during this provider/engine session remains unshifted on later
grid collisions except mixed TCMz, which is classified anew on every reading. Only fresh usable
filtered SMC hot-set observations renew the reference. The shift decision lasts ten monotonic
seconds after the last such reference, then expires; no fresh reference at startup means an
isolated raw hotspot counts at full value. This avoids an immediate 20 C jump during brief
reference loss without retaining the shift indefinitely. All providers keep independent state.

Held values, parked Tp/Te `flt` readings of exactly 40 C, and garbage at/above 400 C do not
contribute. Over-display-range readings below 400 C still drive cooling. The helper continues
reading hardware independently of the app and takes the hotter of its catalog and prefix readers;
filtered keys cannot be delayed by the offset. Reinstall fanpilotd to activate helper changes.

## Mac16,8 helper shadow evaluation

The legacy failsafe above remains the sole fan-control authority. A separate helper evaluator
observes the same acquisitions, combines the two providers into one observation, deduplicates
SMC key aliases and never writes fans. It is enabled only on Mac16,8. App samples do not feed it.
Ordinary channels retain TVD0, TCMb, ftG2, HID die and catalogued core coverage. Only fresh `flt`
TCMz/Tp/Te candidates on the 1/64 C grid count as raw; parked 40 C Tp/Te readings are missing.
Explicit filtered identities stay ordinary on grid collisions; non-mixed keys observed off-grid
stay ordinary for the session, while mixed TCMz is classified per reading.

For configured trigger T (100 C in this operating example; the package fallback remains 95 C),
the proposed branches are:

- Ordinary >= T: existing two-observation confirmation and minimum 0.5 s spacing.
- Raw >= T+12 (112 C): continuous fresh coverage for >=3.0 monotonic seconds; enter on the
  first observed sample at or after 3.0 s. Maximum gap is 1.5 s. Missing, stale, duplicate,
  parked or backward-time observations cannot manufacture dwell.
- Raw >= T+18 (118 C): immediate entry on the first fresh valid observation.
- Clear only after ordinary < T-7 and raw < T+5 continuously for 10 s. Both branches must
  be freshly observed; a missing branch or gap resets clearance rather than proving cooling.
- No credible filtered SMC reference at startup, or >10 s since the last fresh off-grid `flt`
  SMC hot-set reference:
  available raw readings also receive conservative unadjusted T/two-observation confirmation
  (logged as the ordinary confirmation branch). Each provider also marks its independently
  unadjusted raw readings, so a combined reference cannot hide a legacy raw-fallback trip.
  Total loss while hot/controlling preserves the 10 s blind handoff semantics in shadow state;
  the actual macOS handoff continues to be performed solely by legacy control.

Sampling cadence is deliberately unchanged during shadow deployment. Active helper protection
already samples at 1 Hz. Idle observations can be 5 s apart and cannot establish raw dwell;
these gaps must be retained in validation, never interpolated. Starting extra 1 Hz raw-confirmation
polling is a switch-over concern because it could change legacy confirmation observations.

Transitions are emitted at INFO in the existing helper log, with stable prefix `SHADOW` followed
by compact sorted JSON, for example:

```text
SHADOW {"active":true,"branch":"raw-dwell","dwell":3,"event":"entry","key":"TCMz","legacyActive":false,"ordinaryMax":90.1,"rawMax":112,"referenceAge":0,"rule":"shadow","sampledAt":1234,"value":112}
```

`rule` is `legacy` or `shadow`; `event` is entry/exit (with `exit-blind`/`exit-reset` where
applicable). `branch` is ordinary/raw-dwell/raw-immediate. `key` and `value` identify the
winner and its unadjusted Celsius value. `ordinaryKey` / `rawKey` and `ordinarySampledAt` / `rawSampledAt` carry current branch provenance.
Times are helper monotonic uptime seconds; unavailable
values are null. Fan telemetry is not re-read merely to log a transition. No additional log file
is opened. Grep the existing helper log for `SHADOW `.

Helper `status --json` adds optional `shadow` on Mac16,8:
`{active, branch, since, rawMax, ordinaryMax, legacyActive}`. `since` is entry uptime seconds,
not Unix time; it is null while inactive. `legacyActive` is the current failsafe flag, including
blind state. Older replies omit `shadow`; older clients ignore it. The shadow alarm is diagnostic
and must not become a job-abort signal until separately approved.

## Seven-day validation and switch-over criteria

Collect at least seven days, extending until ten naturally occurring CPU-heavy, GPU-heavy and
mixed high-load sessions are covered. Use the helper's own observation sequence as the comparison
oracle; the passive probe and asynchronous app snapshots cannot establish exact trip parity.
Keep Apple-auto and FanPilot-controlled intervals identifiable. Correlate per-key acquisition
uptimes, both maxima and timers, fan ownership/target/actual RPM, CPU/GPU/SoC watts, battery
heat, thermal pressure and job admission/rest/stop decisions. The transition log alone does not
supply all of that context; retain the observation traces and app/workload telemetry too.

Before separately approving any switch-over:

1. Protection: every legacy trip is covered by shadow on the same helper observation or earlier,
   including lower configured triggers and reference loss. Replay sustained and immediate raw
   traces to prove first-eligible-observation entry. Classify and investigate any uncovered trip.
2. Recovery: no stale/duplicate provider reading, parked core, sleep or gap advances dwell or
   clears a latch. Replay raw-only loss, ordinary-only loss, total blindness and wake recovery.
3. Cost: inspect every extra raw-only episode and whether fans were already at maximum or a job
   would abort. Require zero added entries from sub-3 s spikes below T+18. Report added max-fan
   minutes and job interruptions per workload-hour. Sparse near-112 C coverage keeps thresholds
   provisional rather than justifying activation.
4. Owner outcome: assess pacing separately by time above 80 C, overshoot after pause, hottest
   battery, fan starts/max-RPM minutes and completed work/hour. Fewer alarms alone prove no
   longevity benefit. No job policy or trigger change is included in this deployment.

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
