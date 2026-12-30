"""Repeat the original spot check on the active correction without changing it."""

import hashlib, json
from types import SimpleNamespace
import numpy as np
from .system import digest
from .radiometry import itp, xyy
from .fit import checks


def components(preset):
    return {
        name: digest(preset / name)
        for name in ("Preset.json", "Shaper.rgba16f", "LUT.rgba16f", "Dither.r8")
    }


def checksum(data):
    encoded = json.dumps(data, sort_keys=True, allow_nan=False).encode()
    return hashlib.sha256(encoded).hexdigest()


def write_reference(preset, device, spectral_hash, settings, start, aim, signal, target, readings):
    """Keep the original readings and exact comparison goals outside the LUT."""
    data = dict(
        format=1,
        device=device,
        spectralHash=spectral_hash,
        settings={key: settings[key] for key in ("white", "peak", "source_peak", "wide", "version")},
        start=start,
        peak=float(aim.peak),
        black=float(aim.floor),
        preset=preset.name,
        hashes=components(preset),
        signals=signal.tolist(),
        expectedXYZ=target.tolist(),
        readingsXYZ=readings.tolist(),
    )
    file = preset.with_suffix(".check.json")
    with file.open("x", encoding="utf-8") as f:
        json.dump(
            dict(data=data, checksum=checksum(data)), f, indent=2, ensure_ascii=False, allow_nan=False
        )
        f.write("\n")
    return file


def load_reference(preset):
    file = preset.with_suffix(".check.json")
    if not file.is_file():
        raise ValueError(
            "The active correction has no saved check readings. Select a measured preset with its .check.json file."
        )
    try:
        if file.stat().st_size > 131072:
            raise ValueError
        record = json.loads(file.read_text(encoding="utf-8"))
        data = record["data"]
        if data["format"] != 1 or record["checksum"] != checksum(data):
            raise ValueError
        if data["preset"] != preset.name or data["hashes"] != components(preset):
            raise ValueError
        cfg = data["settings"]
        if cfg["version"] not in (1, 2):
            raise ValueError
        signal = checks(float(cfg["source_peak"]), cfg["version"])
        if not np.allclose(data["signals"], signal, rtol=1.0e-9, atol=1.0e-10):
            raise ValueError
        for field in ("signals", "expectedXYZ", "readingsXYZ"):
            values = np.asarray(data[field], float)
            if values.shape != signal.shape or not np.isfinite(values).all():
                raise ValueError
        aim = SimpleNamespace(
            source_peak=float(cfg["source_peak"]),
            white=float(cfg["white"]),
            peak=float(data["peak"]),
            floor=float(data["black"]),
        )
        if not 0 <= aim.floor < aim.white < aim.peak:
            raise ValueError
    except (KeyError, ValueError, TypeError, OSError, OverflowError) as exc:
        raise ValueError(
            "The saved reference or the active preset is incomplete, incompatible or changed."
        ) from exc
    return data, aim


def drift(signal, reference, observed):
    e = itp(reference, observed)

    def points(z):
        white = xyy(z[np.all(signal == 1.0, axis=1)]).mean(0)
        black = z[np.all(signal == 0.0, axis=1), 1].mean()
        neutral = z[np.ptp(signal, axis=1) == 0.0, 1]
        return [*white.tolist(), float(black), float(neutral.max())]

    return dict(
        original=points(reference),
        current=points(observed),
        perPatch=e.tolist(),
        median=float(np.median(e)),
        largest=float(e.max()),
    )
