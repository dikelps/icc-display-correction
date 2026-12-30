#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
src=Sources/ICCDisplayCorrection
gui=Sources/HDRCalibration
xcrun swiftc -parse-as-library -enable-bare-slash-regex \
  "$src"/{DisplayState,DisplayCorrection,ICCTransform,HDRCorrection,HDRDither,SystemCalibrationProfile,CalibrationLink}.swift \
  "$gui"/{CalibrationModel,Engine,Equipment,MenuConnection}.swift Tests/DesktopCheck.swift -o "$work/check"
"$work/check" "$@"
