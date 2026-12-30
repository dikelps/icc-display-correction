"""macOS preparation, selection checks and activation of the measured preset."""

import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time

BASE = Path(__file__).resolve().parent
APP = Path("/Applications/3D LUT Display Correction.app")
APP_ID = "local.icc-display-correction"
APP_SUPPORT = Path.home() / "Library/Application Support/3D LUT Display Correction"
PFS = Path("/Library/ArgyllCMS/PFS_Phosphor_Family_31Jan17.ccss")
RUNTIME = Path.home() / "Library/Caches/3D LUT Display Correction/Calibration"
DEFAULT_SPOT = Path.home() / "Library/Application Support/DisplayCAL/dl/Argyll_V3.5.0/bin/spotread"


def spotread():
    if DEFAULT_SPOT.is_file():
        return DEFAULT_SPOT
    return Path(shutil.which("spotread") or "spotread")


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def build_renderer():
    if getattr(sys, "frozen", False):
        helper = Path(sys.executable).resolve().parents[2] / "Helpers" / "HDRPatch"
        if not helper.is_file():
            raise RuntimeError("The app is missing its Metal renderer. Reinstall HDR Calibration.")
        return helper
    sources = ["ICCTransform", "SystemCalibrationProfile", "HDRCorrection", "HDRDither", "DisplayState"]
    dirs = [
        BASE.parent.parent / "Sources/ICCDisplayCorrection",
        BASE.parent / "Sources/ICCDisplayCorrection",
    ]
    src = next((x for x in dirs if (x / "HDRCorrection.swift").is_file()), None)
    if src is None:
        raise RuntimeError("Keep the calibration folder together with the app source.")
    files = [BASE / "Measure.swift", BASE / "PatchProtection.swift"] + [src / (s + ".swift") for s in sources]
    machine = os.uname()
    code = machine.machine + machine.release + "".join(digest(p) for p in files)
    cache = RUNTIME / ("read-" + hashlib.sha256(code.encode()).hexdigest()[:24])
    if cache.is_file():
        return cache
    RUNTIME.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=RUNTIME) as d:
        dest = Path(d) / "meter"
        subprocess.run(
            ["/usr/bin/xcrun", "swiftc", "-parse-as-library", "-O", *files, "-o", dest], check=True
        )
        subprocess.run([dest, "--self-test"], check=True)
        os.replace(dest, cache)
    return cache


def status(binary, prepare=False):
    result = subprocess.check_output([binary, "--prepare" if prepare else "--check"], text=True)
    return json.loads(result)


def current():
    proc = subprocess.run(["/usr/bin/defaults", "export", APP_ID, "-"], capture_output=True)
    if proc.returncode:
        return {}, {}
    d = plistlib.loads(proc.stdout)
    return d, plistlib.loads(d["DisplayCorrections"]) if "DisplayCorrections" in d else {}


def selected(d):
    prefs, settings = current()
    active = prefs.get("SelectedDisplay")
    if active != d["uuid"] and (active or not d["default"]):
        raise RuntimeError("Choose this screen in the app’s Display menu first.")
    return settings.get(d["uuid"], {})


def active_preset(binary, app, d):
    value = selected(d)
    mode = value.get("mode")
    if not value.get("enabled") or mode != "hdrShapedLUT":
        return None
    ref = value.get("files", {}).get(mode, {})
    if not ref.get("bookmark"):
        return None
    result = subprocess.run(
        [binary, "--active-preset", app], input=ref["bookmark"], stdout=subprocess.PIPE, timeout=6
    )
    if result.returncode or not result.stdout:
        return None
    path = Path(os.fsdecode(result.stdout))
    if path.name != ref.get("name") or path.suffix != ".hdrlut" or not path.is_dir():
        return None
    return path.resolve()


def matches(binary, app, d, path):
    return active_preset(binary, app, d) == path.resolve()


def validate_app(app):
    path = app / "Contents/Info.plist"
    with path.open("rb") as f:
        meta = plistlib.load(f)
    # Earlier menu apps draw below the current verification patch, even when
    # they can read the same on-disk LUT. Check before taking any readings.
    if meta["CFBundleIdentifier"] != APP_ID or int(meta["CFBundleVersion"]) < 12:
        raise RuntimeError("Install the matching 3D LUT Display Correction app (build 12 or later).")
    return str(meta["CFBundleVersion"])


class Monitor:
    def __init__(self, binary, display, application, *, prepare=False, companion=None):
        self.companion = companion
        os.environ["CALIBRATE_DISPLAY"] = display
        self.binary = binary
        self.app = application.resolve()
        self.build = validate_app(self.app)
        d = status(binary)
        if d["mirrored"] or d["headroom"] < 1.04 or d.get("range") != "HDR":
            raise RuntimeError(
                "Enable HDR in System Settings, disable mirroring and check the display mode."
            )
        if not companion:
            selected(d)
        os.environ["CALIBRATE_DISPLAY"] = d["uuid"]
        self.state = d
        self.loaded = None
        if not d["profile"] and prepare:
            self.state = status(binary, True)
        self.check()

    def check(self):
        other = status(self.binary)
        if not other["profile"]:
            if self.companion:
                raise RuntimeError(
                    "The display profile or its calibration ramp changed. Restart setup to check the HDR Display P3 profile."
                )
            raise RuntimeError(
                "The HDR Display P3 profile or its linear ramp is missing. Run with --prepare to set up this display."
            )
        for key in ["uuid", "pixels", "mirrored", "range"]:
            if other[key] != self.state[key]:
                raise RuntimeError("The monitor configuration changed during measurement.")
        if abs(other["headroom"] - self.state["headroom"]) > 0.04:
            raise RuntimeError("HDR headroom changed. Restore the display settings and retry.")
        if self.loaded and not self.companion and not matches(self.binary, self.app, self.state, self.loaded):
            raise RuntimeError("The active correction changed during measurement.")
        return other

    def require(self, path):
        self.check()
        if not matches(self.binary, self.app, self.state, path):
            raise RuntimeError(f"Open {path} in the app on this display, then run the recheck again.")
        self.loaded = path.resolve()

    def load(self, path):
        self.check()
        if self.companion:
            self.companion.activate(path)
            self.loaded = path.resolve()
            time.sleep(0.65)
            self.check()
            return
        selected(self.state)
        subprocess.run(["/usr/bin/open", "-a", self.app, path.resolve()], check=True)
        for _ in range(90):
            if matches(self.binary, self.app, self.state, path):
                self.loaded = path.resolve()
                time.sleep(0.65)
                self.check()
                return
            time.sleep(0.22)
        raise RuntimeError(f"Did not see {path.name} enabled on the selected monitor.")
