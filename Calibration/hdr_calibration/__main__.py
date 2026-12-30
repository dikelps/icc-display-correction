"""Run with python -m hdr_calibration from Calibration."""

from pathlib import Path
import argparse
from dataclasses import asdict
from datetime import datetime
import json, os, sys, subprocess, time
from .system import APP, APP_SUPPORT, PFS, Monitor, build_renderer, digest, spotread, status
from .gamut import mapped
from .instrument import Instrument, check_idle, stamp, read_table
from .fit import (
    Settings,
    initial,
    resolve_goal,
    refine,
    solve,
    checks,
    feedback_chart,
    close_loop,
    validate,
)
import numpy as np
import scipy


def clock(s):
    n = int(round(s))
    return f"{n // 60}:{n % 60:02d}"


def options(argv):
    p = argparse.ArgumentParser(
        prog="python -m hdr_calibration",
        description="Measure and apply a shaper + 3D LUT for the HDR desktop.",
    )
    p.add_argument("action", choices=["list", "check", "measure", "retarget", "rebuild", "verify"])
    p.add_argument(
        "--display", help="Choose by the exact screen name or UUID listed by the list command"
    )
    p.add_argument("--output", type=Path, help="New folder for the session results")
    p.add_argument(
        "--from-run",
        type=Path,
        help="Previous run directory for rebuild or retarget. For verify, optionally require this directory to be active.",
    )
    p.add_argument("--white", type=float, help="Desired diffuse white in cd/m² (default 105)")
    p.add_argument(
        "--peak", type=float, help="Upper bound in cd/m² (default 365, limited by actual measurements)"
    )
    p.add_argument(
        "--source-peak",
        type=float,
        help="Fix the source peak in PQ nits (default 1600, adjusted for available highlight headroom)",
    )
    p.add_argument("--app", type=Path, default=APP)
    p.add_argument("--spotread", type=Path, default=spotread())
    p.add_argument("--ccss", type=Path, help="Choose the meter correction for this panel")
    p.add_argument("--pfs", action="store_true", help="Use the local X-Rite PFS Phosphor Family file")
    p.add_argument("--settle", type=float, default=0.20, help="Seconds after a patch change")
    p.add_argument(
        "--prepare",
        action="store_true",
        help="Offer to install the app’s HDR Display P3 profile if missing",
    )
    p.add_argument(
        "--compact", action="store_true", help="Use the smaller 65³ tables compatible with build 9"
    )
    a = p.parse_args(argv)
    if a.action in ("rebuild", "retarget") and not a.from_run:
        p.error("Select a previous measurement folder with --from-run")
    if a.action not in ("rebuild", "retarget", "verify") and a.from_run:
        p.error("Start a new measure run without --from-run")
    if a.action in ("rebuild", "verify") and a.compact:
        p.error("Use the original lookup geometry.")
    if a.action == "verify" and a.prepare:
        p.error("The recheck leaves the system profile unchanged. Omit --prepare.")
    if a.action in ("rebuild", "verify") and any(
        v is not None for v in (a.white, a.peak, a.source_peak)
    ):
        p.error("This operation uses the original targets. Use retarget to change them.")
    if a.action in ("measure", "retarget", "verify", "check") and not a.display:
        p.error("Choose a display with --display")
    if a.pfs and a.ccss:
        p.error("Choose either --pfs or a --ccss file")
    if a.action in ("measure", "retarget", "verify") and not (a.pfs or a.ccss):
        p.error("Choose a suitable --ccss or use --pfs on a PFS panel")
    if a.pfs:
        a.ccss = PFS
    if not 0.1 <= a.settle <= 8.0:
        p.error("Choose 0.1 to 8 seconds of settling time")
    if a.from_run:
        a.from_run = a.from_run.expanduser().resolve()
    if a.output:
        a.output = a.output.expanduser().resolve()
    if a.spotread:
        a.spotread = a.spotread.expanduser().resolve()
    if a.app:
        a.app = a.app.expanduser().resolve()
    return a


def inspect(a):
    binary = build_renderer()
    if a.action == "list":
        subprocess.run([binary, "--list"], check=True)
        return
    os.environ["CALIBRATE_DISPLAY"] = a.display
    result = status(binary)
    if a.prepare:
        result = Monitor(binary, a.display, a.app, prepare=True).state
    print(json.dumps(result, indent=2))
    print("ArgyllCMS", a.spotread)
    print("Colorimeter correction", a.ccss or "Choose --ccss or --pfs for measurement")
    if result["profile"]:
        print("HDR Display P3 and a linear GPU ramp are active.")


def prefix():
    return datetime.now().strftime("%Y%m%d-%H%M%S")


def previous(run):
    meta = json.loads((run / "Session.json").read_text())
    if "device" not in meta or "settings" not in meta:
        raise ValueError("Incomplete run")
    for name in ["Characterize.csv", "Refine.csv"]:
        if digest(run / name) != meta.get("hashes", {}).get(name):
            raise ValueError(f"The original measurement file {name} changed.")
    return meta


def execute(a, companion=None):
    start = time.monotonic()
    live = a.action != "rebuild"
    recheck = a.action == "verify"
    if recheck:
        from .system import active_preset
        from .recheck import load_reference

        check_idle()
        os.environ["CALIBRATE_DISPLAY"] = a.display
        binary = build_renderer()
        preset = active_preset(binary, a.app, status(binary))
        if preset is None:
            raise RuntimeError(
                "Enable the measured HDR preset in the app on the selected display first."
            )
        if a.from_run and preset.parent != a.from_run:
            raise ValueError("The active correction belongs to a different session.")
        replay, reference_aim = load_reference(preset)
    else:
        replay = previous(a.from_run) if a.from_run else None
    values = replay["settings"].copy() if replay else {}
    if replay:
        values.setdefault("version", 1)
        values.setdefault("extra", 0)
        values.setdefault("chart", "interior")
    if a.compact:
        values["wide"] = False
    for key in ("white", "peak", "source_peak"):
        if getattr(a, key) is not None:
            values[key] = getattr(a, key)
    cfg = Settings(**values)
    cfg.aim()
    if live:
        check_idle()
        if not a.spotread.is_file():
            raise ValueError("ArgyllCMS spotread not found. Specify --spotread.")
        ccss = a.ccss.expanduser().resolve()
        if not ccss.read_bytes().lstrip().startswith(b"CCSS"):
            raise ValueError("Expected an ArgyllCMS CCSS correction")
        command = [str(a.spotread), "-e", "-yn", "-Q", "1931_2", "-X", str(ccss)]
        binary = build_renderer()
        if companion:
            command = companion.meter_command(a)
        monitor = Monitor(binary, a.display, a.app, prepare=a.prepare, companion=companion)
        device = monitor.state
        if replay:
            if (
                any(device[k] != replay["device"][k] for k in ("uuid", "pixels", "mirrored"))
                or abs(device["headroom"] - replay["device"]["headroom"]) > 0.04
            ):
                raise RuntimeError("The previous readings belong to a different display or mode.")
            if digest(ccss) != replay["spectralHash"]:
                raise RuntimeError("Use the same meter correction as the original profile.")
    else:
        device = replay["device"]
    if recheck:
        monitor.require(preset)
    name = prefix()
    base = APP_SUPPORT / "HDR Calibrations" / device["uuid"]
    folder = a.output or base / ("Session " + name)
    folder.mkdir(parents=True)
    print("Session", folder, flush=True)
    count = (len(checks(cfg.source_peak, cfg.version)),) if recheck else cfg.counts()
    if live:
        n = count[-1] if recheck else sum(count[2:]) if replay else sum(count)
        print(
            f"Keep the meter centered and still for {n} readings. Keep HDR, the display settings and the selected screen unchanged.",
            flush=True,
        )
    info = dict(
        start=stamp(),
        action=a.action,
        device=device,
        settings=asdict(cfg),
        events=[],
        hashes={},
        software=dict(python=sys.version.split()[0], numpy=np.__version__, scipy=scipy.__version__),
        spectralHash=digest(ccss) if live else replay["spectralHash"],
    )
    if live:
        info.update(
            spotread=a.spotread.name,
            spectrum=ccss.name,
            settle=a.settle,
            observer="1931_2",
            displayType="n",
            appBuild=monitor.build,
        )
        if companion:
            info.update(companion.metadata())

    def write():
        tmp = folder / "Session.new"
        tmp.write_text(json.dumps(info, indent=2, ensure_ascii=False) + "\n")
        os.replace(tmp, folder / "Session.json")

    def log(msg):
        elapsed = time.monotonic() - start
        print(clock(elapsed), msg, flush=True)
        info["events"].append([round(elapsed, 3), msg])
        if companion:
            companion.progress(msg)
        write()

    def keep(name):
        info["hashes"][name] = digest(folder / name)
        write()

    def load_preset(t, phase):
        title = f"HDR {cfg.white:g} nits – {phase} {name}.hdrlut"
        # Keep a traceable preview for diagnostics without presenting a second
        # selectable preset alongside the verified file in Finder.
        if companion and phase == "Preview":
            title = "." + title
        path = t.write(folder / title)
        if companion:
            companion.describe(path, info)
        for p in path.iterdir():
            keep(str(p.relative_to(folder)))
        if live:
            monitor.load(path)
        return title

    automatic = a.source_peak is None and (
        a.action == "measure"
        or (a.action == "retarget" and replay.get("automaticSource", cfg.source_peak == 1600.0))
    )

    def resolve(x, y):
        chosen, aim = resolve_goal(cfg, x, y, automatic)
        info.update(settings=asdict(chosen), automaticSource=automatic)
        log(
            f"Source endpoint {chosen.source_peak:g} cd/m² • paper white {aim.white:g} cd/m² • neutral peak {aim.peak:.1f} cd/m²"
        )
        if automatic and chosen.source_peak != 1600.0:
            log("Adjusted the default source endpoint for the available highlight range.")
        return chosen, aim

    def optical_check(aim):
        test = checks(cfg.source_peak, cfg.version)
        observed = instrument.read("Check", test, ["check"] * len(test), raw=False)
        keep("Check.csv")
        expected = np.asarray(replay["expectedXYZ"], float) if recheck else mapped(aim, test)
        info["verification"] = validate(aim, test, observed, expected)
        info["readings"] = instrument.count
        if not recheck and instrument.conversions > instrument.count:
            info["confirmationReadings"] = instrument.conversions - instrument.count
        monitor.check()
        q = info["verification"]
        from .spot_report import report

        if recheck:
            from .recheck import drift

            previous_readings = np.asarray(replay["readingsXYZ"], float)
            info["baselinePassed"] = validate(aim, test, previous_readings, expected)["consistent"]
            if info["baselinePassed"]:
                info["drift"] = drift(test, previous_readings, observed)
                log(f"Median change since calibration {info['drift']['median']:.2f} ΔEITP")
            else:
                log(
                    "The original check failed. Evaluating this complete chart against the targets only."
                )
        page = report(
            aim,
            test,
            observed,
            q,
            device["display"],
            cfg.version,
            drift=info.get("drift"),
            expected=expected,
            baseline_passed=info.get("baselinePassed"),
        )
        (folder / "Verification.html").write_text(page, encoding="utf-8")
        keep("Verification.html")
        print("Optical checks", folder / "Verification.html", flush=True)
        log(
            f"White {q['white'][2]:.1f} • black {q['black']:.3f} • peak {q['peak']:.1f} cd/m² • median ΔEITP {q['medianITP']:.2f}"
        )
        if not recheck:
            from .recheck import write_reference

            if companion and q["consistent"]:
                companion.describe(folder / info["preset"], info, verified=True)
                keep(info["preset"] + "/Preset.json")
            saved = write_reference(
                folder / info["preset"],
                device,
                info["spectralHash"],
                info["settings"],
                info["start"],
                aim,
                test,
                expected,
                observed,
            )
            keep(saved.name)
        if not q["consistent"]:
            if companion:
                raise RuntimeError(
                    "The correction did not pass verification. The previous selection is unchanged. "
                    "Check the meter position and monitor settings. See Verification.html for the readings."
                )
            raise RuntimeError(
                "The quick check is outside the expected range. Inspect the active profile, instrument and mode. Use verify to repeat the entire check before relying on this result."
            )

    if live:
        instrument = Instrument(folder, command, binary, monitor.check, a.settle, log)
        if companion:
            instrument.on_reading = companion.on_reading
    try:
        if recheck:
            info.update(
                fromSession=replay["start"], sourcePreset=preset.name, sourceHashes=replay["hashes"]
            )
            log("Measuring the active preset without changing it")
            optical_check(reference_aim)
            if load_reference(preset)[0] != replay:
                raise ValueError("Original check file changed during measurement.")
            info.update(elapsedSeconds=round(time.monotonic() - start, 3), end=stamp())
            log("Recheck complete")
            return
        if replay:
            import shutil

            info["fromSession"] = replay["start"]
            for file in ["Characterize.csv", "Refine.csv"]:
                shutil.copyfile(a.from_run / file, folder / file)
                keep(file)
            x, y = read_table(folder / "Characterize.csv")
            v, z = read_table(folder / "Refine.csv")
            if len(x) != count[0] or len(v) != count[1]:
                raise ValueError("Incompatible chart size")
            cfg, aim = resolve(x, y)
        else:
            x, labels = initial(cfg)
            y = instrument.read("Characterize", x, labels)
            keep("Characterize.csv")
            cfg, aim = resolve(x, y)
            log("Choosing the second pass from the measured display")
            v, labels, intended = refine(cfg, x, y, aim)
            np.savetxt(folder / "Intended.csv", intended, delimiter=",", header="linear_P3_R,G,B")
            target = np.empty_like(v)
            anchors = np.asarray(labels) == "anchor"
            target[anchors] = y[np.all(x == 1.0, axis=1)].mean(0)
            target[~anchors] = mapped(aim, intended)
            z = instrument.read("Refine", v, labels, expected=target)
            keep("Refine.csv")
        info.update(
            peak=float(aim.peak),
            black=float(aim.floor),
            kneePQnits=float((aim.knee_light() + aim.floor) * 203.0 / aim.white),
        )
        log(f"Measured floor {aim.floor:.3f} cd/m² • target peak {aim.peak:.1f} cd/m²")
        # Bound concurrent work on small Macs. All meter sessions are closed
        # when training the three independent estimators.
        workers = min(3, os.cpu_count() or 1) if cfg.version >= 2 else 1
        t, model = solve(cfg, aim, [(x, y), (v, z)], log, workers=workers)
        if model.shadow_check:
            info["shadowCheck"] = model.shadow_check
            log(
                "Shadow response selected from held-out colors"
                if model.shadow_check["useLocal"]
                else "Full-range response retained in shadows"
            )
        block, chart, labels, fold = feedback_chart(cfg, aim)
        feedback_file = block + ".csv"
        if live:
            info["preview"] = load_preset(t, "Preview")
            observations = instrument.read(block, chart, labels, raw=False, expected=mapped(aim, chart))
        else:
            import shutil

            if digest(a.from_run / feedback_file) != replay["hashes"][feedback_file]:
                raise ValueError("The feedback log changed.")
            shutil.copyfile(a.from_run / feedback_file, folder / feedback_file)
            signal, observations = read_table(folder / feedback_file)
            if signal.shape != chart.shape or not np.allclose(signal, chart, rtol=1.0e-7, atol=1.0e-10):
                raise ValueError("The feedback signals do not match the original settings.")
        keep(feedback_file)
        info.update(close_loop(cfg, t, model, chart, observations, fold))
        log("Applying corrections from the preview measurements")
        info["preset"] = load_preset(t, "Calibrated")
        info["loadedSeconds"] = round(time.monotonic() - start, 3)
        if live:
            log(f"Active after {instrument.count} readings. Running a short independent check.")
            optical_check(aim)
        info["elapsedSeconds"] = round(time.monotonic() - start, 3)
        info["end"] = stamp()
        log("Complete")
        if companion:
            companion.complete(folder / info["preset"], info["verification"])
        print(folder / info["preset"])
    except BaseException as e:
        info["interrupted"] = str(e) or type(e).__name__
        info["elapsedSeconds"] = round(time.monotonic() - start, 3)
        write()
        if live and monitor.loaded and not recheck:
            print("Last preset selected by this run", monitor.loaded, file=sys.stderr)
        raise


def main(argv=None):
    a = options(argv)
    if a.action in ("list", "check"):
        return inspect(a)
    execute(a)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit("Stopped. Partial measurements are in the session folder.")
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as e:
        sys.exit(str(e))
