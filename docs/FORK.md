# Fork notes

This fork of [zyvren/FanPilot](https://github.com/zyvren/FanPilot) is tuned for a MacBook Pro M4 Pro (Mac16,8) running sustained local-LLM load. Upstream base: commit `4ce0fcc`. The list below comes from `git log --oneline 4ce0fcc..HEAD`.

## What differs from upstream

- **Sensors.** Parked CPU clusters (placeholder readings 2.2 / 40.0 C) show as N/A instead of 40 C or disappearing; a missing or too-cold (< 10 C) sensor keeps its last valid value for 10 s, out-of-range hot values are never held. Battery and sensor diagnostics fixed.
- **Failsafe.** Default trip point 100 C (`install_helper.sh --failsafe`, 85-100). On characterized Mac16,8 only, eligible raw 1/64 C grid hotspots may count 20 C lower as an explicit control policy, not a calibrated physical temperature (see [policy and snapshot v2](thermal-envelope.md#raw-hotspot-policy)). Other models use no shift.
- **Control.** Battery-aware cooling, power feedforward (SoC power drives the target), configurable target gains, curve sensor freshness, Smart Cooling settings and live readouts in the app, an automatic speed ceiling setting, ramped mode switches.
- **SoC power.** `SoCPowerReader` (IOReport Energy Model, no root) and `fanpilotctl power [--json]`; the app shows it and writes it to the CSV log.
- **Updater.** "Check for Updates..." only reports whether upstream has a newer release or commits since the merge base (command and link shown); it never downloads or installs anything.
- **`fanpilotctl selftest`** gained `--percent N` and a busy-machine mode.
- **Tooling.** `Tools/TestRunner` (tests without Xcode), `Tools/Benchmark` (fan level vs LLM throughput and fan calibration), `scripts/release_local.sh`.

## Mac16,8 measurements

- The two 5-core P-clusters park alternately (about every second); a parked core reads the placeholders 2.2 or 40.0 C.
- 43 SoC keys (TCMz, Tpx*, Tex*, uncatalogued Tp??/Te??) report raw values on a 1/64 C grid: 16-22 C above the filtered keys at light load, 6-14 C under heavy load.
- TCMb and TVD0 reach 100-108 C under combined CPU+GPU load even with the fans at maximum.
- macOS drops the fan target to the minimum for about 3 s after a release.
- Apple's own control holds the GPU at roughly 90-95 C with about 63 % fan under LLM load.
- SoC power is available through IOReport without root; system power comes from the SMC key PSTR.

## Testing without Xcode

```
Tools/TestRunner/run.sh [name filter]
```

Command Line Tools have no XCTest, so this package supplies a small stand-in and runs `Tests/` through generated symlinks. Known environmental failures: `CodeSignatureTests.testCdhashOfAFileMatchesTheCodesignTool` (needs a signed test bundle) and the `Live*` tests (need a real SMC and an idle machine).

## Benchmark and calibration

Details in `Tools/Benchmark/README.md`. FanPilot must be on System (or the app quit) first.

```
python3 Tools/Benchmark/bench.py --self-test                 # harness check, no fan changes
python3 Tools/Benchmark/bench.py --dry-run --model <MODEL>   # plan and time estimate
python3 Tools/Benchmark/bench.py --model <MODEL>             # auto,45,55,65,75,100
python3 Tools/Benchmark/bench.py --calibrate --model <MODEL> # temperature vs fan % at steady load
```

## Fan management in the app

Settings (Fans pane, Smart Cooling): "Cool by power" (start W, full-speed W, keep-for seconds) and "Keep fans running on power adapter" with a floor percent. The status line says "set by power (NN W)", "holding minimum (on adapter)" or "waiting for macOS to start the fans"; the CSV has a "Power Floor (%)" column and the drivers `power`, `hold`, `idle-stop`.

Banners, in order: notice, failsafe, fan problem (red: a helper fault, a pending release to system control, or the SMC FBAD bit; one notification per episode), guard hold (orange: the helper holds the fans at maximum because the controller vanished while warm; "Release" hands them back), helper state, saturation (orange: demand-mode fans at 99 % or more, or the failsafe or a guard hold, for 180 s while the hot set is above the goal), sensor problem.

When the helper refuses a takeover because macOS stopped the fan at idle (mode 3), the app shows nothing red: it backs off quietly and retries at once when the fan leaves mode 3. A reconnect that follows a request timeout keeps the command backoff.

## Releasing locally

```
scripts/release_local.sh [--no-tests] [--dry-run]
```

Runs the tests, builds the app, zips the installed app to `build/FanPilot.previous.zip` (roll back with `ditto -x -k build/FanPilot.previous.zip /Applications`), installs and relaunches the new one and tags `local-YYYYMMDD-HHMM`. If helper sources changed since the installed helper, it prints `sudo scripts/install_helper.sh` for you to run; it never uses sudo.

## Syncing with upstream

```
git config rerere.enabled true
git fetch upstream && git merge upstream/main
Tools/TestRunner/run.sh
```

With `rerere` on, git reuses earlier conflict resolutions. Run the tests after every merge, and reinstall the helper if the merge touched its sources.
