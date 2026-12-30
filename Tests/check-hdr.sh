#!/bin/sh
set -eu
launch_directory=$(pwd)
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
src=Sources/ICCDisplayCorrection
swiftc -parse-as-library "$src/DisplayState.swift" Calibration/hdr_calibration/PatchProtection.swift \
    Tests/PatchProtectionCheck.swift -o "$work/patch-protection"
"$work/patch-protection"
swiftc -parse-as-library "$src/ICCTransform.swift" "$src/SystemCalibrationProfile.swift" \
    "$src/HDRCorrection.swift" "$src/HDRDither.swift" Tests/HDRDitherCheck.swift -o "$work/check"
cd "$launch_directory"
"$work/check" "$@"
