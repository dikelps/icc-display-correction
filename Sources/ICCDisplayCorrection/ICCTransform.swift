import ColorSync
import CoreGraphics
import Foundation

enum CorrectionError: LocalizedError {
    case unreadableProfile
    case unsupportedProfile
    case unavailableDisplayProfile
    case invalidCalibration
    case unavailableSystemProfile
    case systemProfileNotSelected
    case systemCalibrationNotLoaded
    case unavailableTransform
    case unavailableImage
    case unavailableCompositor
    case unsupportedCorrectionFile
    case unreadableHDRCorrection
    case invalidHDRCurves
    case invalidHDRLUT
    case invalidHDRLUTPair
    case invalidHDRShaper
    case invalidHDRPresetSettings
    case invalidHDRDither
    case wrongHDRDisplay
    case unverifiedHDRPreset
    case damagedHDRPreset
    case hdrSystemProfileMismatch

    var errorDescription: String? {
        switch self {
        case .unreadableProfile:
            return "The ICC profile could not be opened."
        case .unsupportedProfile:
            return "Choose an RGB display ICC profile, such as one created by DisplayCAL."
        case .unavailableDisplayProfile:
            return "The selected display’s current RGB color space is unavailable."
        case .invalidCalibration:
            return "The profile’s display calibration curves could not be read."
        case .unavailableSystemProfile:
            return "The system calibration profile could not be created."
        case .systemProfileNotSelected:
            return "macOS could not select the system calibration profile for this display."
        case .systemCalibrationNotLoaded:
            return "macOS did not load the requested display calibration curves."
        case .unavailableTransform:
            return "ColorSync could not build a transform between the display profiles."
        case .unavailableImage:
            return "The 3D lookup table could not be prepared for the compositor."
        case .unavailableCompositor:
            return "The compositor filter is unavailable on this version of macOS."
        case .unsupportedCorrectionFile:
            return "Choose an RGB display ICC profile in SDR or an HDR correction (.hdrlut) in HDR."
        case .unreadableHDRCorrection:
            return "The HDR correction file could not be opened."
        case .invalidHDRCurves:
            return "The HDR gray-balance file must contain RGB gains at increasing points from 0 to 3."
        case .invalidHDRLUT:
            return "The HDR LUT must contain a valid RGBA16F cube of the expected size. The default grid is 65 × 65 × 65."
        case .invalidHDRLUTPair:
            return "An HDR shaper and LUT preset must contain Shaper.rgba16f and LUT.rgba16f."
        case .invalidHDRShaper:
            return "The HDR shaper needs three independent, nondecreasing curves. The scaled values must be between 0 and 1."
        case .wrongHDRDisplay:
            return "This HDR correction was measured on a different display. Select that display or measure a new correction."
        case .unverifiedHDRPreset:
            return "This is a preview or an incomplete measurement. Choose a correction saved after verification in HDR Calibration."
        case .damagedHDRPreset:
            return "The HDR correction no longer matches its measured tables. Choose the original .hdrlut package or repeat calibration."
        case .invalidHDRDither:
            return "This HDR preset needs valid dither settings and a balanced 64 × 64 Dither.r8 tile."
        case .invalidHDRPresetSettings:
            return "Check Preset.json for a displayP3 workingColorSpace and valid layout and dither settings."
        case .hdrSystemProfileMismatch:
            return "This HDR preset requires its HDR Display P3 profile and a linear GPU gamma ramp. Turn correction on to load the profile."
        }
    }
}

struct GammaCurve {
    let samples: [Float]

    static let identity = GammaCurve(samples: [0, 1])

    init(samples: [Float]) {
        self.samples = samples
    }

    func mapped(_ input: Float) -> Float {
        let position = clamped(input) * Float(samples.count - 1)
        let low = Int(position)
        let high = min(low + 1, samples.count - 1)
        let fraction = position - Float(low)
        return samples[low] + fraction * (samples[high] - samples[low])
    }

    func inverse(_ output: Float) -> Float {
        if output <= samples[0] { return 0 }
        if output > samples[samples.count - 1] { return 1 }

        var low = 0
        var high = samples.count - 1
        while high - low > 1 {
            let middle = (low + high) / 2
            if samples[middle] < output {
                low = middle
            } else {
                high = middle
            }
        }
        let fraction = (output - samples[low]) / (samples[high] - samples[low])
        return (Float(low) + fraction) / Float(samples.count - 1)
    }

    var nondecreasing: GammaCurve {
        var ceiling: Float = 0
        let values = samples.map { value in
            ceiling = max(ceiling, clamped(value))
            return ceiling
        }
        return GammaCurve(samples: values)
    }
}

struct GammaRamp {
    let channels: [GammaCurve]

    static let identity = GammaRamp(channels: [.identity, .identity, .identity])

    static func profile(_ profile: ColorSyncProfile) throws -> GammaRamp {
        var sampleCount = 0
        guard let data = ColorSyncProfileCreateDisplayTransferTablesFromVCGT(profile, &sampleCount)?
            .takeRetainedValue() as Data? else {
            let tags = ColorSyncProfileCopyTagSignatures(profile)?.takeRetainedValue() as? [String]
            if tags?.contains("vcgt") == true { throw CorrectionError.invalidCalibration }
            return .identity
        }
        guard sampleCount >= 2, data.count / MemoryLayout<Float>.stride / 3 == sampleCount else {
            throw CorrectionError.invalidCalibration
        }
        let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        guard samples.allSatisfy(\.isFinite) else { throw CorrectionError.invalidCalibration }
        return GammaRamp(channels: (0..<3).map { channel in
            let offset = channel * sampleCount
            return GammaCurve(samples: Array(samples[offset..<(offset + sampleCount)]))
        })
    }

    static func current(displayID: CGDirectDisplayID, fallback: ColorSyncProfile) throws -> GammaRamp {
        if let live = live(displayID: displayID) { return live }
        let profileRamp = try profile(fallback)
        return GammaRamp(channels: profileRamp.channels.map(\.nondecreasing))
    }

    static func live(displayID: CGDirectDisplayID) -> GammaRamp? {
        let capacity = max(CGDisplayGammaTableCapacity(displayID), 256)
        var red = [CGGammaValue](repeating: 0, count: Int(capacity))
        var green = red
        var blue = red
        var filled: UInt32 = 0
        let result = CGGetDisplayTransferByTable(displayID, capacity, &red, &green, &blue, &filled)

        if result == .success, filled >= 2, filled <= capacity {
            let ramp = [red, green, blue].map { Array($0.prefix(Int(filled))) }
            if ramp.allSatisfy({ values in values.allSatisfy(\.isFinite) && values.last! > values.first! }) {
                return GammaRamp(channels: ramp.map { GammaCurve(samples: $0).nondecreasing })
            }
        }
        return nil
    }
}

private func clamped(_ value: Float) -> Float {
    min(max(value, 0), 1)
}

struct CorrectionTable {
    static let side = 65
    static let byteCount = side * side * side * 8

    let image: CGImage
    let colorSpace: CGColorSpace
    let inputScale: Double

    init(profile selected: ColorSyncProfile, displayID: CGDirectDisplayID) throws {
        let colorSpace = CGDisplayCopyColorSpace(displayID)
        guard colorSpace.model == .rgb,
              let active = ColorSyncProfileCreateWithDisplayID(displayID)?.takeRetainedValue() else {
            throw CorrectionError.unavailableDisplayProfile
        }

        // The backdrop receives desktop RGB after its usual display-profile conversion.
        // Build a correction from that space into the imported profile’s device space.
        let working: ColorSyncProfile
        if let data = colorSpace.copyICCData(),
           let profile = ColorSyncProfileCreate(data, nil)?.takeRetainedValue() {
            working = profile
        } else {
            working = active
        }

        let currentRamp = try GammaRamp.current(displayID: displayID, fallback: active)
        let selectedRamp = try GammaRamp.profile(selected)
        let converted = try Self.sampleTransform(from: working, to: selected)
        let rgba = Self.pack(converted, currentRamp: currentRamp, selectedRamp: selectedRamp)

        try self.init(rgba16: rgba.withUnsafeBytes { Data($0) }, colorSpace: colorSpace)
    }

    // A cube uses side × side² pixels. Bound the size before multiplying dimensions
    // supplied by a preset, and keep the image height within 16,384 pixels.
    static let allowedSides = 2...128

    static func byteCount(side: Int) throws -> Int {
        guard allowedSides.contains(side) else { throw CorrectionError.invalidHDRLUT }
        return side * side * side * 8
    }

    init(rgba16 data: Data, colorSpace: CGColorSpace, floatingPoint: Bool = false,
         inputScale: Double = 1, side: Int = CorrectionTable.side) throws {
        // Core Animation stores blue slices vertically and varies red fastest.
        var bitmapInfo: CGBitmapInfo = [.byteOrder16Little,
                                        CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)]
        if floatingPoint { bitmapInfo.insert(.floatComponents) }
        guard data.count == (try Self.byteCount(side: side)), let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(
                width: side, height: side * side,
                bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: side * 8,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else {
            throw CorrectionError.unavailableImage
        }
        self.image = image
        self.colorSpace = colorSpace
        self.inputScale = inputScale
    }

    static func readDisplayProfile(at url: URL) throws -> ColorSyncProfile {
        guard url.isFileURL else { throw CorrectionError.unreadableProfile }
        let file = url.resolvingSymlinksInPath()
        let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values?.isRegularFile == true, let size = values?.fileSize, size >= 132,
              let data = try? Data(contentsOf: file, options: .mappedIfSafe) else {
            throw CorrectionError.unreadableProfile
        }
        guard data.count >= 132,
              data[36..<40].elementsEqual("acsp".utf8),
              data[12..<16].elementsEqual("mntr".utf8),
              data[16..<20].elementsEqual("RGB ".utf8) else {
            throw CorrectionError.unsupportedProfile
        }
        guard let profile = ColorSyncProfileCreate(data as CFData, nil)?.takeRetainedValue() else {
            throw CorrectionError.unreadableProfile
        }
        return profile
    }

    private static func sampleTransform(from source: ColorSyncProfile, to target: ColorSyncProfile) throws -> [Float] {
        let profileKey = kColorSyncProfile.takeUnretainedValue() as String
        let directionKey = kColorSyncTransformTag.takeUnretainedValue() as String
        let intentKey = kColorSyncRenderingIntent.takeUnretainedValue() as String
        let blackPointKey = kColorSyncBlackPointCompensation.takeUnretainedValue() as String
        let intent = kColorSyncRenderingIntentRelative.takeUnretainedValue()
        let stages: [[String: Any]] = [
            [profileKey: source, directionKey: kColorSyncTransformDeviceToPCS.takeUnretainedValue(),
             intentKey: intent, blackPointKey: false],
            [profileKey: target, directionKey: kColorSyncTransformPCSToDevice.takeUnretainedValue(),
             intentKey: intent, blackPointKey: false]
        ]
        guard let transform = ColorSyncTransformCreate(stages as CFArray, nil)?.takeRetainedValue() else {
            throw CorrectionError.unavailableTransform
        }

        let limit = Float(side - 1)
        var input = [Float]()
        input.reserveCapacity(side * side * side * 3)
        for blue in 0..<side {
            for green in 0..<side {
                for red in 0..<side {
                    input.append(Float(red) / limit)
                    input.append(Float(green) / limit)
                    input.append(Float(blue) / limit)
                }
            }
        }

        var output = [Float](repeating: .nan, count: input.count)
        let layout = ColorSyncDataLayout(kColorSyncAlphaNone.rawValue)
        let rowBytes = side * 3 * MemoryLayout<Float>.stride
        let success = input.withUnsafeBytes { source in
            output.withUnsafeMutableBytes { destination in
                ColorSyncTransformConvert(transform, side, side * side,
                                          destination.baseAddress, kColorSync32BitFloat, layout, rowBytes,
                                          source.baseAddress, kColorSync32BitFloat, layout, rowBytes, nil)
            }
        }
        guard success, output.allSatisfy(\.isFinite) else { throw CorrectionError.unavailableTransform }
        return output
    }

    private static func pack(_ input: [Float], currentRamp: GammaRamp, selectedRamp: GammaRamp) -> [UInt16] {
        var rgba = [UInt16]()
        rgba.reserveCapacity(input.count / 3 * 4)

        // Keep reference black at the baseline black code.
        rgba.append(contentsOf: [0, 0, 0, .max])
        for offset in stride(from: 3, to: input.count, by: 3) {
            for channel in 0..<3 {
                let desired = selectedRamp.channels[channel].mapped(input[offset + channel])
                let code = currentRamp.channels[channel].inverse(desired)
                rgba.append(UInt16((clamped(code) * Float(UInt16.max)).rounded()).littleEndian)
            }
            rgba.append(.max)
        }
        return rgba
    }
}
