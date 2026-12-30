"""Check a windowed session after saving it or moving the whole folder.

Run with the calibration build environment. This does not access the meter or
change the active profile. Pass the session directory, not the .hdrlut path.
"""

from pathlib import Path
import csv
import json
import sys

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Calibration"))
from hdr_calibration.fit import validate
from hdr_calibration.instrument import read_table
from hdr_calibration.recheck import load_reference
from hdr_calibration.system import digest


def audit(root):
    record = json.loads((root / "Session.json").read_text())
    assert record["action"] == "measure" and record["readings"] == 456
    assert record["observer"] == "1931_2" and record["meterPort"] > 0
    assert record["device"]["range"] == "HDR" and not record["device"]["mirrored"]
    assert record["device"]["profile"] and not record.get("interrupted")
    assert "Verification.html" in record["hashes"]
    for name, expected in record["hashes"].items():
        file = (root / name).resolve()
        assert file.is_relative_to(root) and digest(file) == expected, name
    for stage, count, render in [
        ("Characterize", 156, "--untagged"),
        ("Refine", 188, "--untagged"),
        ("Feedback", 88, "--display"),
        ("Check", 24, "--display"),
    ]:
        with (root / (stage + ".csv")).open() as f:
            rows = list(csv.DictReader(f))
        assert len(rows) == count, stage
        assert all(r["render"] == render and float(r["tile_area"]) == 0.10 for r in rows)
    for section in ("preview", "preset"):
        package = (root / record[section]).resolve()
        assert package.parent == root and package.suffix == ".hdrlut"
        meta = json.loads((package / "Preset.json").read_text())
        assert meta["workingColorSpace"] == "displayP3" and meta["formatVersion"] == 2
        assert meta["displayUUID"] == record["device"]["uuid"]
        assert meta["verified"] == (section == "preset")
        assert meta["targets"]["whitePoint"] == "D65"
        assert meta["targets"]["paperWhite"] == record["settings"]["white"]
        assert (meta["targets"]["peakLimit"] is None) == record["automaticPeak"]
        for component in ("LUT.rgba16f", "Shaper.rgba16f", "Dither.r8"):
            assert digest(package / component) == meta["hashes"][component]
    reference, aim = load_reference(package)
    assert reference["spectralHash"] == record["spectralHash"]
    signals, observed = read_table(root / "Check.csv")
    np.testing.assert_allclose(signals, reference["signals"])
    np.testing.assert_allclose(observed, reference["readingsXYZ"])
    result = validate(aim, signals, observed, np.array(reference["expectedXYZ"]))
    assert result["consistent"]
    for metrics in (meta["measured"], record["verification"]):
        for key, value in result.items():
            np.testing.assert_allclose(value, metrics[key])
    print(f'{record["readings"]} readings in {record["elapsedSeconds"]:.1f} seconds')
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Pass the saved HDR calibration session directory.")
    audit(Path(sys.argv[1]).expanduser().resolve())
