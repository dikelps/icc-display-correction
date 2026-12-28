import ColorSync
import CoreGraphics
import Foundation

enum WorkingColorSpace: String, CaseIterable {
    case sRGB, displayP3, rec2020, adobeRGB

    var name: String {
        switch self {
        case .sRGB: "sRGB"
        case .displayP3: "Display P3"
        case .rec2020: "Rec.2020 primaries"
        case .adobeRGB: "Adobe RGB primaries"
        }
    }

    fileprivate var standardProfileName: CFString {
        switch self {
        case .sRGB: kColorSyncSRGBProfile.takeUnretainedValue()
        case .displayP3: kColorSyncDisplayP3Profile.takeUnretainedValue()
        case .rec2020: kColorSyncITUR2020Profile.takeUnretainedValue()
        case .adobeRGB: kColorSyncAdobeRGB1998Profile.takeUnretainedValue()
        }
    }
}

struct SystemCalibrationProfile {
    enum Change { case create, replace, select }

    static let userProfileDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/ColorSync/Profiles/ICC Display Correction", isDirectory: true)

    private static let colorantTags = ["rXYZ", "gXYZ", "bXYZ"]
    private static let workingEncodingTags = colorantTags + ["rTRC", "gTRC", "bTRC", "wtpt", "chad"]
    private static let linearCalibrationTag: Data = {
        let samples = (0...255).map { UInt16($0) * 257 }
        // A table-form vcgt with three channels of 256 big-endian 16-bit samples.
        let entries = [UInt16(3), UInt16(samples.count), UInt16(2)] + samples + samples + samples
        var tag = Data("vcgt".utf8)
        tag.append(Data(count: 8)) // Reserved bytes and table type zero.
        tag.append(entries.map(\.bigEndian).withUnsafeBytes { Data($0) })
        return tag
    }()

    let usesLinearRamp: Bool
    private let space: WorkingColorSpace
    private let baseProfile: ColorSyncProfile
    private let calibrationTag: Data
    private let calibrationRamp: GammaRamp

    init(source: ColorSyncProfile, space: WorkingColorSpace) throws {
        let sourceTag = Self.tag("vcgt", in: source)
        usesLinearRamp = sourceTag == nil
        self.space = space
        baseProfile = try Self.makeBaseProfile(for: space)
        calibrationTag = sourceTag ?? Self.linearCalibrationTag
        calibrationRamp = try GammaRamp.profile(source)
    }

    @MainActor
    func activate(displayID: CGDirectDisplayID, uuid: CFUUID, displayName: String,
                  directory: URL = Self.userProfileDirectory,
                  confirmSelection: Bool = false,
                  confirmChange: (Change) -> Bool) async throws -> Bool {
        let fileManager = FileManager.default
        let key = CFUUIDCreateString(nil, uuid) as String
        let url = directory.appendingPathComponent(key).appendingPathExtension("icc")
        let exists = fileManager.fileExists(atPath: url.path)

        // A compatible profile already selected by the user can also supply the calibration.
        if !exists && isActive(displayID: displayID) { return true }

        let saved = exists ? ColorSyncProfileCreateWithURL(url as CFURL, nil)?.takeRetainedValue() : nil
        if saved.map(matches) == true {
            if isActive(displayID: displayID) { return true }
            if confirmSelection && !confirmChange(.select) { return false }
        } else {
            guard confirmChange(exists ? .replace : .create) else { return false }
            let name = "\(displayName) \(space.name) Calibration (\(key.prefix(8)))"
            let data = try makeProfile(named: name)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }

        // Refresh the selected URL even when we replaced the profile already at that path.
        try Self.select(url, for: uuid)
        for _ in 0..<25 {
            if isActive(displayID: displayID) { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw CorrectionError.systemCalibrationNotLoaded
    }

    private static func select(_ url: URL, for uuid: CFUUID) throws {
        let deviceClass = kColorSyncDisplayDeviceClass.takeUnretainedValue()
        let defaultKey = kColorSyncDeviceDefaultProfileID.takeUnretainedValue() as String
        let info = ColorSyncDeviceCopyDeviceInfo(deviceClass, uuid)?.takeRetainedValue() as NSDictionary?
        let factory = info?[kColorSyncFactoryProfiles.takeUnretainedValue()] as? NSDictionary
        let slot = factory?[defaultKey]
        let profileID = (slot as? String) ?? (slot as? NSNumber)?.stringValue ?? defaultKey
        guard ColorSyncDeviceSetCustomProfiles(deviceClass, uuid, [profileID: url] as CFDictionary) else {
            throw CorrectionError.systemProfileNotSelected
        }
    }

    private func isActive(displayID: CGDirectDisplayID) -> Bool {
        guard let active = ColorSyncProfileCreateWithDisplayID(displayID)?.takeRetainedValue(),
              matches(active), let live = GammaRamp.live(displayID: displayID) else { return false }
        if let bytes = CGDisplayCopyColorSpace(displayID).copyICCData(),
           let working = ColorSyncProfileCreate(bytes, nil)?.takeRetainedValue(),
           !Self.workingEncodingTags.allSatisfy({ Self.tag($0, in: baseProfile) == Self.tag($0, in: working) }) {
            return false
        }
        return zip(live.channels, calibrationRamp.channels).allSatisfy { liveCurve, desiredCurve in
            let last = Float(liveCurve.samples.count - 1)
            return liveCurve.samples.enumerated().allSatisfy { index, value in
                abs(value - desiredCurve.mapped(Float(index) / last)) <= 1.0 / 1023.0
            }
        }
    }

    private func matches(_ candidate: ColorSyncProfile) -> Bool {
        guard Self.tag("vcgt", in: candidate) == calibrationTag,
              let baseHeader = ColorSyncProfileCopyHeader(baseProfile)?.takeRetainedValue() as Data?,
              let header = ColorSyncProfileCopyHeader(candidate)?.takeRetainedValue() as Data?,
              baseHeader.count >= 80, header.count >= 80,
              baseHeader[8..<24] == header[8..<24], baseHeader[64..<80] == header[64..<80],
              let baseTags = Self.encodingTags(in: baseProfile),
              baseTags == Self.encodingTags(in: candidate) else { return false }
        return baseTags.allSatisfy { Self.tag($0, in: baseProfile) == Self.tag($0, in: candidate) }
    }

    private static func makeBaseProfile(for space: WorkingColorSpace) throws -> ColorSyncProfile {
        guard let standard = ColorSyncProfileCreateWithName(space.standardProfileName)?.takeRetainedValue() else {
            throw CorrectionError.unavailableSystemProfile
        }
        if space == .sRGB || space == .displayP3 { return standard }

        // These D65 colorants are adapted to the same D50 PCS as Display P3.
        // Retain its sRGB transfer curve for SDR and replace only the primaries.
        guard let p3 = ColorSyncProfileCreateWithName(WorkingColorSpace.displayP3.standardProfileName)?.takeRetainedValue(),
              let profile = ColorSyncProfileCreateMutableCopy(p3)?.takeRetainedValue() else {
            throw CorrectionError.unavailableSystemProfile
        }
        for signature in colorantTags {
            guard let colorant = tag(signature, in: standard) else { throw CorrectionError.unavailableSystemProfile }
            ColorSyncProfileSetTag(profile, signature as CFString, colorant as CFData)
        }
        return profile
    }

    private func makeProfile(named name: String) throws -> Data {
        guard let profile = ColorSyncProfileCreateMutableCopy(baseProfile)?.takeRetainedValue() else {
            throw CorrectionError.unavailableSystemProfile
        }
        ColorSyncProfileSetTag(profile, "vcgt" as CFString, calibrationTag as CFData)
        let usesLegacyDescription = Self.tag("desc", in: baseProfile)?.starts(with: "desc".utf8) == true
        let description = usesLegacyDescription ? Self.legacyDescriptionTag(name) : Self.descriptionTag(name)
        ColorSyncProfileSetTag(profile, "desc" as CFString, description as CFData)
        guard ColorSyncProfileVerify(profile, nil, nil),
              let data = ColorSyncProfileCopyData(profile, nil)?.takeRetainedValue() as Data? else {
            throw CorrectionError.unavailableSystemProfile
        }
        return data
    }

    private static func encodingTags(in profile: ColorSyncProfile) -> Set<String>? {
        let tags = ColorSyncProfileCopyTagSignatures(profile)?.takeRetainedValue() as? [String]
        return tags.map { Set($0).subtracting(["desc", "vcgt"]) }
    }

    private static func tag(_ signature: String, in profile: ColorSyncProfile) -> Data? {
        ColorSyncProfileCopyTag(profile, signature as CFString)?.takeRetainedValue() as Data?
    }

    private static func legacyDescriptionTag(_ name: String) -> Data {
        let ascii = name.data(using: .ascii, allowLossyConversion: true) ?? Data("sRGB Calibration".utf8)
        let length = UInt32(ascii.count + 1).bigEndian
        var tag = Data("desc".utf8)
        tag.append(Data(count: 4))
        withUnsafeBytes(of: length) { tag.append(contentsOf: $0) }
        tag.append(ascii)
        tag.append(0)
        tag.append(Data(count: 78))
        return tag
    }

    private static func descriptionTag(_ name: String) -> Data {
        // The ICC v4 description contains one UTF-16BE record for en-US.
        let text = name.utf16.map { $0.bigEndian }.withUnsafeBytes { Data($0) }
        var tag = Data("mluc".utf8)
        func append(_ number: UInt32) {
            withUnsafeBytes(of: number.bigEndian) { tag.append(contentsOf: $0) }
        }
        append(0)  // Reserved.
        append(1)  // Record count.
        append(12) // Record size.
        tag.append(contentsOf: "enUS".utf8)
        append(UInt32(text.count))
        append(28) // Text offset from the start of the tag.
        tag.append(text)
        return tag
    }
}
