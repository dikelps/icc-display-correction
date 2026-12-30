"""Build the offline fitting engine and validate the fixed resource catalog."""

import hashlib
from importlib import metadata
import json
from pathlib import Path
import shutil
import subprocess
import sys
import sysconfig


root = Path(__file__).resolve().parent.parent
work = root / "build" / "calibration"
work.mkdir(exist_ok=True, parents=True)
destination = Path(sys.argv[1]).resolve()
resources = destination / "Resources"
resources.mkdir(exist_ok=True, parents=True)


def library():
    index = root / "Resources" / "HDRCalibration" / "MeterCorrections.json"
    out = resources / "MeterCorrections.bundle"
    out.mkdir(exist_ok=True, parents=True)
    catalog = json.loads(index.read_text())
    if len({s["key"] for s in catalog}) != len(catalog):
        sys.exit("Duplicate meter correction key.")
    for item in catalog:
        # Optional samples belong to the local ArgyllCMS installation. Never
        # pull them from the build machine into a distributable app.
        if "installedFile" in item:
            continue
        file = index.parent / "Samples" / (item["key"] + ".ccss")
        if not item.get("source") or hashlib.sha256(file.read_bytes()).hexdigest() != item["sha256"]:
            sys.exit(f"Invalid meter sample: {file.name}")
        shutil.copyfile(file, out / file.name)
    shutil.copyfile(index, out / "Library.json")


def runtime_licenses(licenses):
    """Include notices for shared libraries supplied by a Conda Python build."""
    libraries = {path.name for path in (resources / "Engine/_internal").glob("*.dylib")}
    for record in (Path(sys.base_prefix) / "conda-meta").glob("*.json"):
        package = json.loads(record.read_text())
        if not any(Path(f).name in libraries for f in package.get("files", [])):
            continue
        cache = package.get("link", {}).get("source")
        if cache:
            notices = Path(cache) / "info/licenses"
            if notices.is_dir():
                shutil.copytree(notices, licenses / package["name"])


def engine():
    folder = root / "Calibration"
    module = folder / "hdr_calibration"
    modules = ["numpy", "scipy", "pyinstaller", "pyinstaller-hooks-contrib"]
    key = hashlib.sha256(sys.version.encode())
    for dep in modules:
        key.update(metadata.version(dep).encode())
    for f in sorted(module.glob("*.py")) + [module / "Dither.r8", folder / "engine.py", Path(__file__)]:
        key.update(f.read_bytes())
    dest = work / key.hexdigest()[:16]
    if not (dest / ".ready").is_file():
        subprocess.run(
            [sys.executable, "-m", "PyInstaller", "-y", "--clean", "--name", "ColorEngine",
             "--onedir", "--distpath", dest, "--workpath", work / "freeze", "--specpath", work,
             "--add-data", str(module / "Dither.r8") + ":hdr_calibration",
             "--exclude-module", "tkinter", "--exclude-module", "matplotlib",
             "--exclude-module", "readline", "--exclude-module", "curses",
             "--exclude-module", "IPython", "--exclude-module", "pytest",
             "--exclude-module", "PyQt5", "--exclude-module", "PySide6", folder / "engine.py"],
            cwd=root, check=True,
        )
        (dest / ".ready").touch()
    shutil.copytree(dest / "ColorEngine", resources / "Engine", symlinks=True)
    licenses = resources / "Licenses"
    licenses.mkdir(exist_ok=True)
    for name in modules:
        dist = metadata.distribution(name)
        for f in dist.files:
            if ("dist-info" in str(f) and f.name.upper().startswith(("LICENSE", "COPYING", "NOTICE"))
                    and dist.locate_file(f).is_file()):
                shutil.copyfile(dist.locate_file(f), licenses / (name + "-" + f.name))
    license_file = Path(sysconfig.get_path("stdlib")) / "LICENSE.txt"
    if license_file.is_file():
        shutil.copyfile(license_file, licenses / "Python.txt")
    runtime_licenses(licenses)


if __name__ == "__main__":
    library()
    engine()
