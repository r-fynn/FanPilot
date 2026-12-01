#!/bin/bash
# Personal "build and install" for this fork.
#
#   scripts/release_local.sh [--no-tests] [--dry-run]
#
# 1. Tools/TestRunner/run.sh (only the known environmental failures are tolerated)
# 2. scripts/build_app.sh
# 3. zip /Applications/FanPilot.app to build/FanPilot.previous.zip (older backup replaced). A zip is not
#    an app bundle, so it stays out of Launchpad, Spotlight and the Storage app list. Roll back with:
#      ditto -x -k build/FanPilot.previous.zip /Applications
# 4. quit the running app, install the new one with ditto, relaunch it
# 5. tell you whether the root helper must be reinstalled (never runs sudo itself)
# 6. tag the commit local-YYYYMMDD-HHMM
#
#   --no-tests  skip step 1
#   --dry-run   print the plan and change nothing

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_ID="com.fanpilot.app"
INSTALLED="/Applications/FanPilot.app"
BACKUP="$ROOT/build/FanPilot.previous.zip"
BUILT="$ROOT/build/FanPilot.app"
HELPER="/Library/PrivilegedHelperTools/com.fanpilot.helper"
# Everything compiled into fanpilotd (same list as HELPER_PATHS in build_app.sh). BuildStamp.swift is
# rewritten at build time, so its committed default does not count as a helper change.
HELPER_SOURCES=(Package.swift Package.resolved Sources/CSMC Sources/FanPilotKit Sources/FanPilotSensors
                Sources/FanPilotHelperCore Sources/fanpilotd ":(exclude)Sources/FanPilotKit/BuildStamp.swift")
TAG="local-$(date +%Y%m%d-%H%M)"
RUN_TESTS=1
DRY=0

die() { echo "release_local: error: $*" >&2; exit 1; }
step() { echo "==> $*"; }
# Runs a command, or only prints it in --dry-run.
run() { if [ "$DRY" = 1 ]; then echo "    [dry-run] $*"; else "$@"; fi; }

while [ $# -gt 0 ]; do
    case "$1" in
        --no-tests) RUN_TESTS=0; shift ;;
        --dry-run)  DRY=1; shift ;;
        -h|--help)  sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)          die "unknown option '$1' (try --help)" ;;
    esac
done

cd "$ROOT"

# Known environmental failures: the codesign test needs a signed test bundle, Live* tests need a real SMC.
tolerated() {
    case "$1" in
        CodeSignatureTests.testCdhashOfAFileMatchesTheCodesignTool) return 0 ;;
        Live*) return 0 ;;
        *) return 1 ;;
    esac
}

run_tests() {
    local log failed id
    local unexpected=()
    log="$(mktemp)"
    # The runner exits non-zero when anything failed; judge by its FAIL lines instead.
    Tools/TestRunner/run.sh >"$log" 2>&1 || true
    tail -n 3 "$log"
    grep -q ' passed, ' "$log" || { cat "$log"; rm -f "$log"; die "test runner produced no result (build failure?)"; }
    failed="$(sed -n 's/^FAIL //p' "$log")"
    rm -f "$log"
    while IFS= read -r id; do
        [ -z "$id" ] && continue
        if tolerated "$id"; then echo "    tolerated environmental failure: $id"; else unexpected+=("$id"); fi
    done <<<"$failed"
    [ ${#unexpected[@]} -eq 0 ] || die "unexpected test failures: ${unexpected[*]}"
}

step "Release $TAG from $(git rev-parse --short HEAD)"
if [ "$DRY" = 1 ]; then
    echo "    dry run: nothing below is executed. Plan:"
    if [ "$RUN_TESTS" = 1 ]; then
        echo "    1. run Tools/TestRunner/run.sh (tolerating CodeSignatureTests.testCdhashOfAFileMatchesTheCodesignTool and Live*)"
    else
        echo "    1. tests skipped (--no-tests)"
    fi
    echo "    2. scripts/build_app.sh -> $BUILT"
    echo "    3. back up $INSTALLED as $BACKUP (replacing an older backup)"
    echo "    4. quit $APP_ID, ditto the new app to $INSTALLED, open it"
    echo "    5. compare the last commit time of the helper sources with $HELPER"
    echo "    6. git tag $TAG"
fi

if [ "$RUN_TESTS" = 1 ]; then
    step "Running tests"
    if [ "$DRY" = 1 ]; then echo "    [dry-run] Tools/TestRunner/run.sh"; else run_tests; fi
fi

step "Building the app"
run scripts/build_app.sh
if [ "$DRY" = 0 ]; then [ -d "$BUILT" ] || die "$BUILT was not produced"; fi

step "Backing up the installed app"
if [ -d "$INSTALLED" ]; then
    run mkdir -p "$(dirname "$BACKUP")"
    run rm -f "$BACKUP"
    run ditto -c -k --keepParent "$INSTALLED" "$BACKUP"
    # Older releases kept the backup as an app bundle in /Applications.
    run rm -rf /Applications/FanPilot.previous.app
else
    echo "    nothing installed at $INSTALLED"
fi

step "Quitting the running app"
if [ "$DRY" = 1 ] || pgrep -f "$INSTALLED/Contents/MacOS" >/dev/null 2>&1; then
    run osascript -e "tell application id \"$APP_ID\" to quit"
    if [ "$DRY" = 0 ]; then
        for _ in $(seq 1 20); do
            pgrep -f "$INSTALLED/Contents/MacOS" >/dev/null 2>&1 || break
            sleep 0.5
        done
    fi
else
    echo "    not running"
fi

step "Installing the new app"
run rm -rf "$INSTALLED"
run ditto "$BUILT" "$INSTALLED"
run open "$INSTALLED"

# Compares the build stamp inside the installed helper (a plain string in the binary) with the git
# history: stale iff a helper source changed after the commit it was built from.
check_helper() {
    local reinstall="        sudo scripts/install_helper.sh"
    if [ ! -e "$HELPER" ]; then
        echo "    helper is not installed. Install it with:  sudo scripts/install_helper.sh"
        return
    fi
    local stamp stale
    stamp="$(strings "$HELPER" | grep -E '^[0-9a-f]{7,40}(-dirty)?$' | head -1 || true)"
    case "$stamp" in
        "")      echo "    the installed helper's revision is unknown (no build stamp). Reinstall it with:"; echo "$reinstall"; return ;;
        *-dirty) echo "    the installed helper was built from a dirty tree ($stamp). Reinstall it with:"; echo "$reinstall"; return ;;
    esac
    if ! git -C "$ROOT" cat-file -e "$stamp^{commit}" 2>/dev/null; then
        echo "    the installed helper's revision ($stamp) is not a known commit. Reinstall it with:"; echo "$reinstall"; return
    fi
    stale="$(git -C "$ROOT" log --oneline "$stamp..HEAD" -- "${HELPER_SOURCES[@]}")"
    if [ -n "$stale" ]; then
        echo "    Helper sources changed since the installed helper ($stamp):"
        echo "$stale" | sed 's/^/        /'
        echo "    Reinstall it with:"; echo "$reinstall"
    else
        echo "    installed helper ($stamp) matches the current helper sources"
    fi
}

step "Checking whether the helper needs reinstalling"
check_helper

step "Tagging $TAG"
run git tag "$TAG"
echo "Done."
