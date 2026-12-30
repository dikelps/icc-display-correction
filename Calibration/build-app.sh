#!/bin/bash
# Called from the project root after the menu app has been built.
set -euo pipefail
out="$1/HDR Calibration.app/Contents"
src=Sources/ICCDisplayCorrection
py="${CALIBRATION_PYTHON:-Calibration/.venv/bin/python3}"
if [[ ! -x "$py" ]]; then
    echo "Set CALIBRATION_PYTHON to a Python environment with Calibration/requirements-build.txt installed." >&2
    exit 1
fi
mkdir -p "$out/MacOS" "$out/Resources" "$out/Helpers"
install -m 644 Resources/HDRCalibration/Info.plist "$out/Info.plist"
install -m 644 LICENSE "$out/Resources/LICENSE"
iconutil -c icns "$2/Calibration.iconset" -o "$out/Resources/Calibration.icns"
"$py" Calibration/package.py "$out"
flags=(-O -parse-as-library -target arm64-apple-macosx14.0 -swift-version 5 -enable-bare-slash-regex)
common=("$src"/{ICCTransform,SystemCalibrationProfile,DisplayState}.swift)
xcrun swiftc "${flags[@]}" "${common[@]}" "$src"/{HDRCorrection,HDRDither}.swift \
    Calibration/hdr_calibration/{Measure,PatchProtection}.swift -o "$out/Helpers/HDRPatch"
xcrun swiftc "${flags[@]}" "${common[@]}" "$src"/CalibrationLink.swift \
    Sources/HDRCalibration/*.swift -o "$out/MacOS/HDRCalibration"
codesign --force --sign - "$out/Helpers/HDRPatch"
codesign --force --sign - "$1/HDR Calibration.app"
codesign --verify --deep --strict "$1/HDR Calibration.app"
printf '%s\n' "$1/HDR Calibration.app"
