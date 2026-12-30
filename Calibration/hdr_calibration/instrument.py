"""Meter and EDR patch transport. All measurements are absolute XYZ."""

from contextlib import ExitStack, closing
import csv
from datetime import datetime, timezone
import os
from pathlib import Path
import pty
import re
import select
import subprocess
import time
import numpy as np


READY_TO_MEASURE = r"Hit ESC or Q to exit, (?:instrument switch or )?any other key to take a reading:"
MEASUREMENT_END = READY_TO_MEASURE + r"|Hit Esc or Q to give up, any other key to retry:"
XYZ = re.compile(r"Result is XYZ:\s+([+0-9.eE-]+)\s+([+0-9.eE-]+)\s+([+0-9.eE-]+)")


class ReadStream:
    def __init__(self, fd):
        self.fd = fd
        self.pending = ""

    def until(self, pattern, timeout):
        matcher = re.compile(pattern)
        deadline = time.monotonic() + timeout
        while True:
            match = matcher.search(self.pending)
            if match:
                result, self.pending = self.pending[: match.end()], self.pending[match.end() :]
                return result
            remaining = max(0, deadline - time.monotonic())
            readable, _, _ = select.select([self.fd], [], [], remaining)
            if not readable:
                raise RuntimeError(f"Timed out waiting for {pattern}\n{self.pending[-1400:]}")
            data = os.read(self.fd, 4096)
            if not data:
                raise RuntimeError(
                    f"Process stopped while waiting for {pattern}\n{self.pending[-1400:]}"
                )
            self.pending += data.decode("utf-8", errors="replace")


def watch(panel, reader, name, action):
    panel.stdin.write(f"{action} {name}\n".encode("ascii"))
    panel.stdin.flush()
    reply = reader.until(rf"(?:CLEAR|BLOCKED) {name}\r?\n", 5)
    return reply.strip() == f"CLEAR {name}"


def start_meter(stack, command):
    master, slave = pty.openpty()
    stack.callback(os.close, master)
    try:
        instrument = subprocess.Popen(command, stdin=slave, stdout=slave, stderr=slave)
    finally:
        os.close(slave)

    def stop_meter():
        if instrument.poll() is None:
            try:
                os.write(master, b"Q")
                instrument.wait(timeout=1)
            except subprocess.TimeoutExpired:
                os.write(master, b"Q")
                try:
                    instrument.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    instrument.terminate()
                    instrument.wait(timeout=5)
            except OSError:
                instrument.wait(timeout=5)

    stack.callback(stop_meter)
    stream = ReadStream(master)
    stream.until(READY_TO_MEASURE, 25)
    return master, stream


def start_renderer(stack, command):
    renderer = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    def stop_renderer():
        if renderer.poll() is None:
            try:
                renderer.stdin.write(b"quit\n")
                renderer.stdin.flush()
                renderer.wait(timeout=4)
            except (BrokenPipeError, subprocess.TimeoutExpired):
                renderer.terminate()
                renderer.wait(timeout=4)

    stack.enter_context(closing(renderer.stdout))
    stack.enter_context(closing(renderer.stdin))
    stack.callback(stop_renderer)
    stream = ReadStream(renderer.stdout.fileno())
    stream.until(r"READY [^\r\n]+\r?\n", 12)
    return renderer, stream


def stamp():
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds")


def check_idle():
    # Opening a second instrument session can interrupt other calibration software.
    active = subprocess.check_output(["/bin/ps", "-Ax", "-o", "comm="], text=True)
    others = {
        "spotread",
        "dispread",
        "dispcal",
        "chartread",
        "ccxxmake",
        "ambient",
        "flashspot",
        "illumread",
    }
    running = [
        Path(line.strip()).name for line in active.splitlines() if Path(line.strip()).name in others
    ]
    if running:
        raise RuntimeError(
            f"Instrument already in use by {running[0]}. Let the other job finish first."
        )


def save_table(out, rgb, xyz, labels=None):
    if labels is None:
        labels = ["value"] * len(rgb)
    with Path(out).open("x", newline="") as f:
        writer = csv.writer(f)
        writer.writerow(["step", "red", "green", "blue", "X", "Y", "Z"])
        for label, c, z in zip(labels, rgb, xyz, strict=True):
            writer.writerow([label, *c, *z])


def read_table(path):
    m = np.loadtxt(path, delimiter=",", skiprows=1, usecols=range(1, 7), ndmin=2)
    if not len(m) or not np.isfinite(m).all():
        raise ValueError("Incomplete measurement log")
    return m[:, :3], m[:, 3:]


def sample(meter_fd, meter, name):
    os.write(meter_fd, b" ")
    reading = meter.until(MEASUREMENT_END, 45)
    match = XYZ.search(reading)
    if match is None:
        raise RuntimeError(f"No valid XYZ at {name}\n{reading[-900:]}")
    z = np.array([float(value) for value in match.groups()])
    if not np.isfinite(z).all() or z[1] < 0.0:
        raise ValueError(f"Invalid luminance at {name}")
    return z


def exposed_read(measure, visible, update, settle, timeout=45.0):
    """Accept only an uninterrupted exposure, regardless of its XYZ value."""
    started = None
    while True:
        if visible("begin"):
            if started is not None:
                # Let the panel settle again after a window moves away.
                time.sleep(max(0.42, settle))
            z = measure()
            if visible("end"):
                if started is not None:
                    update("Meter spot clear. Resuming.")
                return z
            update("Window covered the meter spot during a reading. Discarding that exposure.")
        if started is None:
            started = time.monotonic()
            update("Waiting for the center of the display and the correction layer to be ready.")
        if time.monotonic() - started >= timeout:
            raise RuntimeError(
                "The measurement patch stayed obstructed or its correction layer changed. "
                "Clear the center of the display and check the active correction."
            )
        time.sleep(0.25)


def signal_limits(block, drive, first, expected):
    """Detect large changes of signal level, never used for a verification chart.

    Before the first fit we only know that a strong channel should produce
    measurable light. The largest tristimulus value also covers pure blue,
    where Y alone can be small. The range is deliberately very loose.
    """
    if block == "Characterize":
        if first is None:
            return 5.0, np.inf
        ref = float(np.max(first))
        strength = min(float(np.max(drive)), 1.0)
        if strength == 0.0:
            return 0.0, 0.04 * ref
        if strength >= 0.25:
            return 0.04 * ref * strength**2, np.inf
    elif block in ("Refine", "Neutral", "Feedback") and expected is not None:
        strength = float(np.max(expected))
        return (strength / 5.0 if strength > 2.0 else 0.0), max(5.0, strength * 5.0)
    return None


def confirmed(measure, limits, log, wait):
    z = measure()
    if limits is None or limits[0] <= np.max(z) <= limits[1]:
        return z
    from .radiometry import itp

    # Keep the same patch on screen. Retain all three results in the
    # session log even if the attempt has to be stopped. Never choose a
    # result based on which one has the smallest distance to the target.
    log("Unexpected signal, confirming twice", z)
    pair = []
    for k in (1, 2):
        time.sleep(max(0.3, wait))
        pair.append(measure())
        log(f"Confirmation {k}", pair[-1])
    agree = float(itp(pair[0][None, :], pair[1][None, :])[0])
    if not agree <= 3.0 or any(not limits[0] <= np.max(v) <= limits[1] for v in pair):
        raise RuntimeError(
            "The patch could not be confirmed. Check for an obstruction, meter movement or a display mode change."
        )
    return pair[1]


class Instrument:
    def __init__(self, root, command, renderer, info, wait, update):
        self.root = Path(root)
        self.command = command
        self.renderer = str(renderer)
        self.info = info
        self.wait = wait
        self.update = update
        self.conversions = 0
        self.count = 0
        self.on_reading = None

    def read(self, block, rgb, labels, raw=True, expected=None):
        if expected is not None and np.shape(expected) != np.shape(rgb):
            raise ValueError("Different patch and reference counts")
        self.info()
        check_idle()
        mode = "--untagged" if raw else "--display"
        out = self.root / (block + ".csv")
        self.update(f"{block} • {len(rgb)} readings")
        captured = []
        with ExitStack() as stack:
            meter_fd, meter = start_meter(stack, self.command)
            panel, reader = start_renderer(stack, [self.renderer, mode])
            f = stack.enter_context(out.open("x", newline=""))
            writer = csv.writer(f)
            writer.writerow(
                [
                    "step",
                    "red",
                    "green",
                    "blue",
                    "X",
                    "Y",
                    "Z",
                    "captured_utc",
                    "tile_area",
                    "reported_headroom",
                    "seconds",
                    "render",
                ]
            )
            for i, (v, label) in enumerate(zip(rgb, labels, strict=True)):
                name = f"p{i:04d}"
                t = time.monotonic()
                row = " ".join(f"{value:.10g}" for value in v)
                panel.stdin.write(f"{name} {row} 0.10\n".encode("ascii"))
                panel.stdin.flush()
                ready = reader.until(rf"PATCH {name} [^\r\n]+\r?\n", 8)
                headroom = float(ready.strip().split()[-1])
                time.sleep(max(self.wait, 0.42) if not i else self.wait)
                limits = signal_limits(
                    block,
                    v,
                    captured[0] if captured else None,
                    None if expected is None else expected[i],
                )

                def record(action, xyz):
                    self.update(f"{block} {name} • {action} at {stamp()} • XYZ {xyz.tolist()}")

                def read_one():
                    z = sample(meter_fd, meter, name)
                    self.conversions += 1
                    return z

                def visible(action):
                    return watch(panel, reader, name, action)

                def protected():
                    return exposed_read(
                        read_one, visible, lambda msg: self.update(f"{block} {name} • {msg}"), self.wait
                    )

                z = confirmed(protected, limits, record, self.wait)
                captured.append(z)
                writer.writerow(
                    [label, *v, *z, stamp(), 0.10, headroom, round(time.monotonic() - t, 4), mode]
                )
                f.flush()
                self.count += 1
                if self.on_reading:
                    self.on_reading(block, self.count)
                if (i + 1) % 25 == 0 or i == len(rgb) - 1:
                    self.update(f"{block} • {i + 1}/{len(rgb)}")
        self.info()
        return np.array(captured)
