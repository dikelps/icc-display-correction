#!/bin/sh
set -eu

cd "$(dirname "$0")"
swift build --configuration release
product_dir=$(swift build --configuration release --show-bin-path)
build_dir="$PWD/build"
mkdir -p "$build_dir"
release_dir=$(mktemp -d "$build_dir/bundle.XXXXXX")
icons=$(mktemp -d "$build_dir/icons.XXXXXX")
trap 'rm -rf "$icons"' EXIT
xcrun swift Resources/Icons.swift "$icons"
bundle_name='3D LUT Display Correction.app'
bundle="$release_dir/$bundle_name"

mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
install -m 755 "$product_dir/ICCDisplayCorrection" "$bundle/Contents/MacOS/ICCDisplayCorrection"
xcrun strip -S -x "$bundle/Contents/MacOS/ICCDisplayCorrection"
install -m 644 Resources/Info.plist "$bundle/Contents/Info.plist"
install -m 644 LICENSE "$bundle/Contents/Resources/LICENSE"
iconutil -c icns "$icons/Correction.iconset" -o "$bundle/Contents/Resources/Correction.icns"
codesign --force --sign - "$bundle"
codesign --verify --deep --strict "$bundle"
if [ "${1:-}" = "--with-calibration" ]; then
    /bin/bash Calibration/build-app.sh "$release_dir" "$icons"
fi
ln -sfn "${release_dir##*/}" "$build_dir/latest"
printf '%s\n' "$build_dir/latest/$bundle_name"
