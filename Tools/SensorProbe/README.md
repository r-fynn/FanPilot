# Passive sensor probe

Record normal use, including workload changes and cooldown, for two hours by default:

```sh
uv run Tools/SensorProbe/probe.py --output sensor-probe.csv
uv run Tools/SensorProbe/probe.py --duration 60 --output sensor-probe-60s.csv
uv run Tools/SensorProbe/probe.py --analyze sensor-probe.csv
```

Ctrl-C saves the scans collected so far. Timestamps are UTC scan boundaries; keys are read sequentially, so their values are not simultaneous. The first scan uses `sensors --all --json` to discover available virtual-memory and storage channels. Subsequent scans use a single read-only `smc-read` call for the short list; if that fails, subsequent scans fall back to `sensors --all --json`. Starts are spaced at least one second apart, and slow scans reduce the rate. Each row records its source and any failure. SMC access may be denied by a sandbox.

The app's fresh snapshot supplies fan RPM and available CPU, GPU, DRAM and SoC power without another process; absent or stale fields are blank. Thermal pressure is read through the macOS notify API, the same state queried by `notifyutil -g`. CPU usage printed at exit includes the probe and its child processes, as a percentage of one core. It excludes work performed by the separately running app.

Analysis reports exact equality and running-maximum matches, Pearson correlations with approximate integer-second lags (positive means the candidate leads TVMR), and exact plateaus and falling steps. Correlations need variation and at least three pairs; short or irregular runs can produce misleading maxima. Decay steps alone do not establish that a load dropped. Missing measurements are not zeros. These observations cannot identify a sensor's physical location or temperature limit.
