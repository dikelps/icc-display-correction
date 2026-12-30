# Building both apps

Use an Apple Silicon Mac with the macOS Command Line Tools and arm64 Python 3.13. Run these commands from the repository root.

```sh
python3.13 -m venv Calibration/.venv
Calibration/.venv/bin/python3 -m pip install -r Calibration/requirements-build.txt
./build.sh --with-calibration
```

Both ad-hoc signed apps appear in `build/latest`. Set `CALIBRATION_PYTHON` to the Python executable in an existing build environment to reuse it. The calibration app includes its own fitting engine.

## Measurement and verification

HDR Calibration measures an external HDR display with a colorimeter using the CIE 1931 2° observer and a D65 target. The Metal renderer presents uncorrected patches above the desktop filter. For feedback and verification it presents extended linear Display P3 patches below the filter. The final 24 readings are separate from the fit.

The saved `.hdrlut` package contains the shaper, 3D LUT, dither tile and preset metadata. A static correction can only approximate displays whose response changes with picture content or local dimming.

## Meter samples

[The catalog](../Resources/HDRCalibration/MeterCorrections.json) records the checksum and source of each bundled sample from the [DisplayCAL database](https://colorimetercorrections.displaycal.net/) or [ArgyllCMS contributions](https://www.argyllcms.com/doc/ccsss.html). Model-specific samples describe the measured panel.

Entries with `installedFile` are optional. HDR Calibration lists them when it finds a matching file and checksum in `~/Library/ArgyllCMS` or `/Library/ArgyllCMS`. The build never copies these files into the app.

## Offline checks

```sh
Tests/check-desktop.sh
Tests/check-hdr.sh
(cd Calibration && .venv/bin/python3 -m unittest test_calibration)
```

To check a saved measurement session, run `Calibration/.venv/bin/python3 Tests/check-session.py "/path/to/session"`.
