# ICC Display Correction

A free macOS menu-bar app that applies a measured display ICC across the SDR desktop, including fullscreen browser video.

- **Measure your display.** Use a colorimeter and a tool like [DisplayCAL](https://displaycal.net/) to profile the display in the picture mode and brightness you use. If you already have a profile measured for that setup, you can apply it without a meter.
- **Import an RGB display ICC.** Choose an `.icc` or `.icm` file. For full 3D correction, use a LUT-based display profile such as DisplayCAL’s **XYZ LUT + Matrix**.
- **Use the GPU gamma table for calibration.** If the ICC contains `vcgt` curves, the app can load them through an sRGB system profile. The app’s 3D LUT handles the remaining correction in the compositor.

## Download and install

1. Download the Apple Silicon `.zip` from [GitHub Releases](https://github.com/dikelps/icc-display-correction/releases/latest).
2. Unzip it, move **ICC Display Correction.app** to Applications, and open it.
3. If macOS blocks the first launch, follow [Apple’s instructions](https://support.apple.com/en-us/102445) for **System Settings → Privacy & Security → Open Anyway**.

I don’t have a paid Apple Developer Program membership, so the build is ad-hoc signed. Approve it at your own discretion.

## Use

Select your display from the circle icon in the menu bar, then choose **Choose ICC Profile…**. The app asks before creating or replacing a system calibration profile and reuses matching curves on later enables. **Turn Correction Off** removes the compositor filter while macOS continues using its selected profile and gamma curves.

The app was tested on Apple Silicon running macOS 27, including fullscreen 4K/60 SDR video in Chrome and Firefox. The compositor filter uses private macOS APIs, so compatibility can vary by macOS version.

## Build from source

Install the macOS Command Line Tools and run `./build.sh`. Open `build/latest/ICC Display Correction.app`.

## License

[GNU General Public License v3.0 or later](LICENSE). Each release includes the corresponding source archive.
