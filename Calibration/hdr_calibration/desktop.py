"""Line-oriented events for the windowed app. The numerical pipeline remains in __main__."""

from contextlib import ExitStack
import argparse
import json
import os
from pathlib import Path
from queue import Empty, Queue
import re
import signal
import subprocess
import sys
from threading import Thread
import time

import numpy as np

from . import __main__ as cli
from .instrument import check_idle, exposed_read, sample, start_meter, start_renderer, watch
from .radiometry import D65
from .system import Monitor, build_renderer, digest


def emit(event, **payload):
    print(json.dumps(dict(event=event, **payload), allow_nan=False, ensure_ascii=False), flush=True)


def balance(black, primaries, white):
    """Relative light per measured primary, compared with D65 at the same Y."""
    white, black = np.asarray(white, float), np.asarray(black, float)
    if (white.shape != (3,) or black.shape != (3,) or np.shape(primaries) != (3, 3)
            or not np.isfinite([white, black]).all() or not 0 <= black[1] < white[1]):
        raise ValueError("The black and white readings are inconsistent. Check the meter and repeat the scan.")
    matrix = (np.asarray(primaries, float) - black).T
    if not np.isfinite(matrix).all() or np.linalg.cond(matrix) > 35 or np.min(matrix[1]) <= 0:
        raise ValueError("The primary readings are inconsistent. Check the meter and repeat the scan.")
    inv = np.linalg.inv(matrix)
    reference = inv @ D65
    floor = inv @ black
    match = reference * white[1] - floor
    if white[1] < 50 or np.min(match) <= 0 or np.min(reference) <= 0:
        raise ValueError("The meter cannot see a bright white patch. Check its position and HDR mode.")
    rgb = (inv @ (white - black) / match - 1) * 100
    ceiling = min(float(white[1]), float(np.min((0.987 + floor) / reference)))
    return dict(rgb=rgb.tolist(), xy=(white / white.sum())[:2].tolist(),
                nits=float(white[1]), ceiling=ceiling)


def prescan(monitor, command, emit_event, commands):
    """Read a small chart, then continuously sample white without opening the meter again."""
    check_idle()
    with ExitStack() as stack:
        fd, meter = start_meter(stack, command)
        panel, reader = start_renderer(stack, [monitor.binary, "--untagged"])
        index = 0

        def capture(signal):
            nonlocal index
            index += 1
            name = f"scan{index}"
            values = " ".join(str(v) for v in signal)
            panel.stdin.write(f"{name} {values} 0.10\n".encode("ascii"))
            panel.stdin.flush()
            reader.until(rf"PATCH {name} [^\r\n]+\r?\n", 8)
            time.sleep(0.42 if index == 1 else 0.2)
            return exposed_read(lambda: sample(fd, meter, name),
                                lambda action: watch(panel, reader, name, action),
                                lambda message: emit_event("notice", message=message), 0.2)

        ref = None
        action = "scan"
        last_check = time.monotonic()
        while True:
            if action == "finish":
                monitor.check()
                break
            if action == "scan":
                monitor.check()
                patches = [np.ones(3), np.zeros(3), *list(2.96 * np.eye(3))]
                patches += [np.full(3, level) for level in (1.82, 2.325, 2.64, 2.97)]
                values = []
                for i, patch in enumerate(patches):
                    emit_event("scanning", count=i + 1, total=len(patches))
                    values.append(capture(patch))
                base, black, *rest = values
                primaries = rest[:3]
                ramp = np.array([v[1] for v in rest[3:]])
                if black[1] > .03 * base[1] or ramp.max() < 70 or ramp.max() < base[1] * 1.04:
                    raise ValueError("No usable HDR range was detected. Check HDR mode, the diffuser and meter position.")
                peak = rest[-1]
                ref = float(ramp.max())
                clipped = bool((ramp[-1] - ramp[-3]) < .006 * ref or np.min(np.diff(ramp)) < -.02 * ref)
                last_check = time.monotonic()
            else:
                peak = capture(np.full(3, 2.97))
            if time.monotonic() - last_check > 6:
                monitor.check()
                last_check = time.monotonic()
            emit_event("balance", reference=ref, clipped=clipped, **balance(black, primaries, peak))
            try:
                action = commands.get(timeout=0.06)
            except Empty:
                action = "white"
            if action not in ("scan", "white", "finish"):
                raise RuntimeError("Stopped during monitor setup.")


class Companion:
    def __init__(self, args, commands):
        self.args = args
        self.commands = commands

    def meter_command(self, config):
        return [str(config.spotread), "-c", str(self.args.port), "-e", "-yn",
                "-Q", "1931_2", "-X", str(config.ccss)]

    def metadata(self):
        return dict(instrument=self.args.instrument, meterCorrection=self.args.correction,
                    meterLibraryVersion=1, automaticPeak=self.args.peak is None,
                    meterPort=self.args.port)

    @staticmethod
    def describe(path, info, verified=False):
        p = path / "Preset.json"
        data = json.loads(p.read_text())
        settings = info["settings"]
        data.update(formatVersion=2, displayUUID=info["device"]["uuid"],
                    displayName=info["device"]["display"], verified=verified,
                    targets=dict(paperWhite=settings["white"],
                                 peakLimit=None if info["automaticPeak"] else settings["peak"],
                                 peak=info["peak"], whitePoint="D65"),
                    hashes={name: digest(path / name) for name in
                            ("LUT.rgba16f", "Shaper.rgba16f", "Dither.r8")})
        if verified:
            check = info["verification"]
            if check.get("consistent") is not True or check.get("number") != 24:
                raise ValueError("The completed display check is required before saving an HDR preset.")
            data["measured"] = check
        temp = p.with_suffix(".new")
        temp.write_text(json.dumps(data, indent=2, allow_nan=False) + "\n")
        os.replace(temp, p)

    def activate(self, path):
        emit("apply", path=str(path))
        try:
            ack = self.commands.get(timeout=25)
        except Empty:
            raise RuntimeError("The menu app did not respond. Reopen both apps and try again.") from None
        if ack != "applied":
            raise RuntimeError("The menu app could not display the temporary correction.")

    def progress(self, msg):
        emit("progress", message=msg)

    def on_reading(self, block, total):
        emit("reading", stage=block, count=total)

    def complete(self, path, result):
        emit("complete", path=str(path), nits=result["white"][2], xy=result["white"][:2],
             peak=result["peak"], black=result["black"], median=result["medianITP"],
             maximum=result["maxITP"], total=result["number"])


def meter_correction(root, key, installed):
    """Resolve the selected catalog key again just before taking readings."""
    entries = json.loads((root / "Library.json").read_text())
    entry = next((s for s in entries if s["key"] == key), None)
    if not entry or not re.fullmatch(r"[a-z0-9]+", key):
        raise ValueError("Choose an available meter correction.")
    name = entry.get("installedFile", key + ".ccss")
    if Path(name).name != name or not name.endswith(".ccss"):
        raise ValueError("The meter correction catalog is invalid.")
    for folder in installed if "installedFile" in entry else (root,):
        path = folder / name
        try:
            if path.is_file() and 0 < path.stat().st_size <= 1_048_576 and digest(path) == entry["sha256"]:
                return path
        except OSError:
            continue
    raise ValueError("The selected meter correction is missing or has changed. Reopen HDR Calibration.")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("action", choices=("adjust", "calibrate"))
    p.add_argument("--port", type=int, required=True)
    p.add_argument("--instrument", required=True)
    p.add_argument("--correction", required=True)
    p.add_argument("--display", required=True)
    p.add_argument("--spotread", type=Path, required=True)
    p.add_argument("--app", type=Path, required=True)
    p.add_argument("--output", type=Path)
    p.add_argument("--white", type=float, default=105.0)
    p.add_argument("--peak", type=float)
    a = p.parse_args()
    resources = Path(sys.executable).resolve().parents[2] / "Resources"
    root = resources / "MeterCorrections.bundle"
    a.ccss = meter_correction(root, a.correction,
                              (Path.home() / "Library/ArgyllCMS", Path("/Library/ArgyllCMS")))
    commands = Queue()

    def listen():
        # Avoid a buffered-stdin lock during interpreter shutdown.
        pending = b""
        while True:
            data = os.read(0, 512)
            if not data:
                break
            pending += data
            while b"\n" in pending:
                row, pending = pending.split(b"\n", 1)
                value = row.strip().decode("ascii")
                if value == "cancel":
                    os.kill(os.getpid(), signal.SIGINT)
                    return
                commands.put(value)
        # The UI may have quit or crashed. ExitStack releases the meter and patch.
        os.kill(os.getpid(), signal.SIGINT)

    Thread(target=listen, daemon=True).start()
    companion = Companion(a, commands)
    if a.action == "adjust":
        monitor = Monitor(build_renderer(), a.display, a.app, companion=companion)
        prescan(monitor, companion.meter_command(a), emit, commands)
        emit("adjusted")
    else:
        if a.output is None:
            raise ValueError("A new measurement folder is required.")
        options = cli.options(["measure", "--display", a.display, "--ccss", str(a.ccss),
                               "--app", str(a.app), "--spotread", str(a.spotread),
                               "--output", str(a.output), "--white", str(a.white),
                               "--peak", str(2000 if a.peak is None else a.peak)])
        cli.execute(options, companion)


def run():
    try:
        main()
    except KeyboardInterrupt:
        emit("cancelled")
        return 2
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError, np.linalg.LinAlgError) as exc:
        message = str(exc)
        if any(s in message.lower() for s in ("ambient filter", "diffuser", "ambient mode")):
            message = "Move the diffuser away and place the exposed lens flat against the center of the display."
        emit("error", message=message[-900:])
        return 1
    return 0
