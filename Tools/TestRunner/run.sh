#!/bin/sh
# Runs FanPilot's tests without Xcode. Usage: Tools/TestRunner/run.sh [name filter]
# The live tests read the real SMC read-only and assume an idle machine.
set -e
cd "$(dirname "$0")"
python3 gen.py >/dev/null
swift build
exec .build/debug/Runner "$@"
