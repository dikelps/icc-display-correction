# 3D LUT Display Correction

A macOS menu-bar app that applies **full-desktop 3D LUT correction** using a measured display ICC profile. The included **HDR Calibration** app creates custom HDR profiles for your display.

- **Measure your display.** Use a colorimeter and a tool like [DisplayCAL](https://displaycal.net/) to profile the display in the picture mode and brightness you use. If you already have a profile measured for that setup, you can apply it without a meter.
- **Import an RGB display ICC.** Choose an `.icc` or `.icm` file. For 3D correction, use a LUT-based display profile such as DisplayCAL’s **XYZ LUT**.
- **Use the GPU gamma table for calibration.** If the ICC contains `vcgt` curves, the app can load them through a Display P3 system profile. The app’s 3D LUT handles the remaining correction in the compositor.

## Download and install

1. Download the Apple Silicon `.dmg` from [GitHub Releases](https://github.com/dikelps/icc-display-correction/releases/latest).
2. Open the disk image, drag both apps into **Applications**, then open **3D LUT Display Correction**.
3. If macOS blocks the first launch, follow [Apple’s instructions](https://support.apple.com/en-us/102445) for **System Settings → Privacy & Security → Open Anyway**.

Neither app is notarized by Apple. Approve them at your own discretion.

## Use

For SDR, select your display from the circle icon in the menu bar, then choose **Choose ICC Profile…**. The app asks before creating or replacing a system calibration profile and reuses matching curves on later enables. **Turn Correction Off** removes the compositor filter while macOS continues using its selected profile and gamma curves.

Tested on Apple Silicon running macOS 27. The compositor filter uses private macOS APIs, so compatibility can vary by macOS version.

## Build from source

Install the macOS Command Line Tools and run `./build.sh`. Open `build/latest/3D LUT Display Correction.app`. See [Building both apps](Calibration/README.md) for the combined build.

## License

[GNU General Public License v3.0 or later](LICENSE). Each release includes the corresponding source archive.
