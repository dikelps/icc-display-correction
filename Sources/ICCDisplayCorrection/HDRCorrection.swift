import CoreGraphics
import CryptoKit
import Foundation

enum CorrectionMode: String, CaseIterable, Codable {
    case icc
    case hdrGrayBalance
    case hdrLUT = "hdrLuminance"
    case hdrShapedLUT

    var name: String {
        switch self {
        case .icc: "SDR ICC Profile"
        case .hdrGrayBalance: "HDR Gray Balance"
        case .hdrLUT: "HDR 3D LUT"
        case .hdrShapedLUT: "HDR Shaper + 3D LUT"
        }
    }

    var fileExtensions: [String] {
        switch self {
        case .icc: ["icc", "icm"]
        case .hdrGrayBalance: ["json"]
        case .hdrLUT: ["rgba16f"]
        case .hdrShapedLUT: ["hdrlut"]
        }
    }

    init?(url: URL) {
        guard let mode = Self.allCases.first(where: { $0.fileExtensions.contains(url.pathExtension.lowercased()) }) else {
            return nil
        }
        self = mode
    }
}

struct HDRCorrection {
    private static let domain = 3.0
    private static let halfOne: UInt16 = 0x3c00
    private static let halfExponentMask: UInt16 = 0x7c00
    private static let largestFiniteHalf = 65_504.0

    private struct GainPoint: Decodable {
        let value: Double
        let rgb: [Double]
    }

    private struct Layout: Decodable {
        let shaperSide: Int
        let lutSide: Int
        let domain: Double
        let lutInputScale: Double

        func validate() throws {
            guard CorrectionTable.allowedSides.contains(shaperSide),
                  CorrectionTable.allowedSides.contains(lutSide),
                  (1...8).contains(domain), (0.25...4).contains(lutInputScale) else {
                throw CorrectionError.invalidHDRPresetSettings
            }
        }
    }

    private struct PresetSettings: Decodable {
        struct OpticalCheck: Decodable {
            let consistent: Bool
            let number: Int
        }
        let layout: Layout?
        let workingColorSpace: String
        let formatVersion: Int?
        let displayUUID: String?
        let verified: Bool?
        let measured: OpticalCheck?
        let hashes: [String: String]?
        let dither: HDRDither.Settings?
    }

    let tables: [CorrectionTable]
    let dither: HDRDither?
    let usesDisplayP3Profile: Bool

    init(from url: URL, mode: CorrectionMode, displayKey: String? = nil, temporary: Bool = false) throws {
        let file = url.resolvingSymlinksInPath()
        let domain = Self.domain
        let stages: [(pixels: Data, inputScale: Double, side: Int)]
        var usesDisplayP3Profile = false
        var dither: HDRDither?
        switch mode {
        case .icc:
            throw CorrectionError.unsupportedCorrectionFile
        case .hdrGrayBalance:
            let data = try Self.readFile(file)
            stages = [(try Self.grayBalancePixels(from: data), 1 / domain, CorrectionTable.side)]
        case .hdrLUT:
            stages = [(try Self.readLUT(file), 1 / domain, CorrectionTable.side)]
        case .hdrShapedLUT:
            let shaperFile = file.appendingPathComponent("Shaper.rgba16f")
            let lutFile = file.appendingPathComponent("LUT.rgba16f")
            guard file.isFileURL, (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  (try? shaperFile.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  (try? lutFile.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                throw CorrectionError.invalidHDRLUTPair
            }
            var layout = Layout(shaperSide: CorrectionTable.side, lutSide: CorrectionTable.side,
                                domain: domain, lutInputScale: 1)
            var recordedHashes: [String: String]?
            let settingsFile = file.appendingPathComponent("Preset.json")
            if FileManager.default.fileExists(atPath: settingsFile.path) {
                let data = try Self.readFile(settingsFile)
                guard let settings = try? JSONDecoder().decode(PresetSettings.self, from: data),
                      settings.workingColorSpace == "displayP3" else {
                    throw CorrectionError.invalidHDRPresetSettings
                }
                if let version = settings.formatVersion {
                    guard version == 2, let id = settings.displayUUID, UUID(uuidString: id) != nil,
                          let verified = settings.verified,
                          let hashes = settings.hashes else { throw CorrectionError.invalidHDRPresetSettings }
                    if let displayKey, id != displayKey { throw CorrectionError.wrongHDRDisplay }
                    guard temporary || (verified && settings.measured?.consistent == true && settings.measured?.number == 24) else {
                        throw CorrectionError.unverifiedHDRPreset
                    }
                    guard (settings.dither != nil) == (hashes["Dither.r8"] != nil) else { throw CorrectionError.damagedHDRPreset }
                    recordedHashes = hashes
                } else if settings.verified != nil || settings.hashes != nil || settings.displayUUID != nil {
                    throw CorrectionError.invalidHDRPresetSettings
                } else if let displayKey {
                    // Older packages record the display only in the adjacent optical check.
                    let report = file.deletingPathExtension().appendingPathExtension("check.json")
                    if let size = try? report.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 131072,
                       let data = try? Data(contentsOf: report),
                       let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let record = doc["data"] as? [String: Any],
                       let device = record["device"] as? [String: Any], let id = device["uuid"] as? String,
                       id != displayKey { throw CorrectionError.wrongHDRDisplay }
                }
                layout = settings.layout ?? layout
                try layout.validate()
                usesDisplayP3Profile = true
                if let settings = settings.dither {
                    dither = try HDRDither(settings: settings, directory: file, expectedDigest: recordedHashes?["Dither.r8"])
                }
            }
            let shaper = try Self.readLUT(shaperFile, side: layout.shaperSide)
            let lut = try Self.readLUT(lutFile, side: layout.lutSide)
            if let hashes = recordedHashes {
                for (name, pixels) in [("Shaper.rgba16f", shaper), ("LUT.rgba16f", lut)] {
                    let digest = SHA256.hash(data: pixels).map { String(format: "%02x", $0) }.joined()
                    guard hashes[name] == digest else { throw CorrectionError.damagedHDRPreset }
                }
            }
            try Self.validateShaper(shaper, layout: layout)
            stages = [(shaper, 1 / layout.domain, layout.shaperSide), (lut, layout.lutInputScale, layout.lutSide)]
        }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) else {
            throw CorrectionError.unavailableDisplayProfile
        }
        self.usesDisplayP3Profile = usesDisplayP3Profile
        self.dither = dither
        tables = try stages.map { stage in
            try CorrectionTable(rgba16: stage.pixels, colorSpace: colorSpace, floatingPoint: true,
                                inputScale: stage.inputScale, side: stage.side)
        }
    }

    private static func readFile(_ url: URL, expectedSize: Int? = nil) throws -> Data {
        let file = url.resolvingSymlinksInPath()
        guard file.isFileURL, let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let length = values.fileSize,
              length <= (expectedSize == nil ? 1_048_576 : 32_000_000) else { throw CorrectionError.unreadableHDRCorrection }
        if let expectedSize, values.fileSize != expectedSize { throw CorrectionError.invalidHDRLUT }
        guard let data = try? Data(contentsOf: file) else { throw CorrectionError.unreadableHDRCorrection }
        return data
    }

    private static func readLUT(_ url: URL, side: Int = CorrectionTable.side) throws -> Data {
        let expected = try CorrectionTable.byteCount(side: side)
        let data = try readFile(url, expectedSize: expected)
        try validateLUTPixels(data, expectedSize: expected)
        return data
    }

    private static func validateShaper(_ data: Data, layout: Layout) throws {
        let side = layout.shaperSide
        let upper = halfBits(1 / layout.lutInputScale)
        let valid = data.withUnsafeBytes { bytes in
            let components = bytes.bindMemory(to: UInt16.self)
            func sample(_ index: Int) -> UInt16 {
                let bits = UInt16(littleEndian: components[index])
                return bits == 0x8000 ? 0 : bits
            }
            for (channel, stride) in [1, side, side * side].enumerated() {
                // The shaper is a 1D curve per channel, packed in Core Animation's cube layout.
                // Nonnegative half-floats have the same order as their bit patterns.
                let knots = (0..<side).map { sample(4 * $0 * stride + channel) }
                guard knots.allSatisfy({ $0 <= upper }),
                      zip(knots, knots.dropFirst()).allSatisfy({ $0.0 <= $0.1 }) else { return false }
                for pixel in 0..<(components.count / 4) {
                    if sample(4 * pixel + channel) != knots[(pixel / stride) % side] { return false }
                }
            }
            return true
        }
        guard valid else { throw CorrectionError.invalidHDRShaper }
    }

    private static func grayBalancePixels(from data: Data) throws -> Data {
        guard let points = try? JSONDecoder().decode([GainPoint].self, from: data),
              points.count >= 2, points.first?.value == 0, points.last?.value == domain,
              zip(points, points.dropFirst()).allSatisfy({ $0.0.value < $0.1.value }),
              points.allSatisfy({ point in
                  point.rgb.count == 3 && point.rgb.allSatisfy { $0 >= 0 && $0 <= largestFiniteHalf / domain }
              }) else { throw CorrectionError.invalidHDRCurves }

        let side = CorrectionTable.side
        var channels = Array(repeating: [UInt16](), count: 3)
        var upper = 1
        for index in 0..<side {
            let input = Double(index) * domain / Double(side - 1)
            while points[upper].value < input { upper += 1 }
            let low = points[upper - 1]
            let high = points[upper]
            let fraction = (input - low.value) / (high.value - low.value)
            for channel in 0..<3 {
                let gain = low.rgb[channel] + fraction * (high.rgb[channel] - low.rgb[channel])
                channels[channel].append(halfBits(input * gain).littleEndian)
            }
        }

        let alpha = halfOne.littleEndian
        var pixels = [UInt16]()
        pixels.reserveCapacity(CorrectionTable.byteCount / MemoryLayout<UInt16>.size)
        for blue in channels[2] {
            for green in channels[1] {
                for red in channels[0] {
                    pixels.append(red)
                    pixels.append(green)
                    pixels.append(blue)
                    pixels.append(alpha)
                }
            }
        }
        return pixels.withUnsafeBytes { Data($0) }
    }

    private static func validateLUTPixels(_ data: Data, expectedSize: Int) throws {
        guard data.count == expectedSize else { throw CorrectionError.invalidHDRLUT }
        let valid = data.withUnsafeBytes { bytes in
            let components = bytes.bindMemory(to: UInt16.self)
            return components.indices.allSatisfy { index in
                let bits = UInt16(littleEndian: components[index])
                return index % 4 == 3 ? bits == halfOne : bits & halfExponentMask != halfExponentMask
            }
        }
        guard valid else { throw CorrectionError.invalidHDRLUT }
    }

    // Encode nonnegative IEEE binary16 samples on both Apple silicon and Intel.
    private static func halfBits(_ value: Double) -> UInt16 {
        if value < 0x1.0p-14 {
            return UInt16((value * 0x1.0p24).rounded(.toNearestOrEven))
        }
        let exponent = UInt16(value.exponent + 15) << 10
        let fraction = UInt16(((value.significand - 1) * 1024).rounded(.toNearestOrEven))
        return exponent + fraction
    }
}
