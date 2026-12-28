import ColorSync
import CoreGraphics
import Foundation

struct SystemCalibrationProfile {
    static let userProfileDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/ColorSync/Profiles/ICC Display Correction", isDirectory: true)

    private let sRGB: ColorSyncProfile
    private let calibrationTag: Data
    private let calibrationRamp: GammaRamp

    init?(source: ColorSyncProfile) throws {
        guard let calibrationTag = Self.tag("vcgt", in: source) else { return nil }
        guard let sRGB = ColorSyncProfileCreateWithName(kColorSyncSRGBProfile.takeUnretainedValue())?
            .takeRetainedValue() else { throw CorrectionError.unavailableSystemProfile }
        self.sRGB = sRGB
        self.calibrationTag = calibrationTag
        calibrationRamp = try GammaRamp.profile(source)
    }

    @MainActor
    func activate(displayID: CGDirectDisplayID, uuid: CFUUID, displayName: String,
                  directory: URL = Self.userProfileDirectory,
                  confirmChange: (_ replacing: Bool) -> Bool) async throws -> Bool {
        let fileManager = FileManager.default
        let key = CFUUIDCreateString(nil, uuid) as String
        let url = directory.appendingPathComponent(key).appendingPathExtension("icc")
        let exists = fileManager.fileExists(atPath: url.path)

        // A compatible profile already selected by the user can also supply the calibration.
        if !exists && isActive(displayID: displayID) { return true }

        let saved = exists ? ColorSyncProfileCreateWithURL(url as CFURL, nil)?.takeRetainedValue() : nil
        if saved.map(matches) != true {
            guard confirmChange(exists) else { return false }
            let name = "\(displayName) sRGB Calibration (\(key.prefix(8)))"
            let data = try makeProfile(named: name)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }

        // Read the installed calibration before rebuilding the display-wide lookup table.
        guard !isActive(displayID: displayID) else { return true }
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
        return zip(live.channels, calibrationRamp.channels).allSatisfy { liveCurve, desiredCurve in
            let last = Float(liveCurve.samples.count - 1)
            return liveCurve.samples.enumerated().allSatisfy { index, value in
                abs(value - desiredCurve.mapped(Float(index) / last)) <= 1.0 / 1023.0
            }
        }
    }

    private func matches(_ candidate: ColorSyncProfile) -> Bool {
        guard Self.tag("vcgt", in: candidate) == calibrationTag,
              let baseHeader = ColorSyncProfileCopyHeader(sRGB)?.takeRetainedValue() as Data?,
              let header = ColorSyncProfileCopyHeader(candidate)?.takeRetainedValue() as Data?,
              baseHeader.count >= 80, header.count >= 80,
              baseHeader[8..<24] == header[8..<24], baseHeader[64..<80] == header[64..<80],
              let baseTags = Self.encodingTags(in: sRGB),
              baseTags == Self.encodingTags(in: candidate) else { return false }
        return baseTags.allSatisfy { Self.tag($0, in: sRGB) == Self.tag($0, in: candidate) }
    }

    private func makeProfile(named name: String) throws -> Data {
        guard let profile = ColorSyncProfileCreateMutableCopy(sRGB)?.takeRetainedValue() else {
            throw CorrectionError.unavailableSystemProfile
        }
        ColorSyncProfileSetTag(profile, "vcgt" as CFString, calibrationTag as CFData)
        ColorSyncProfileSetTag(profile, "desc" as CFString, Self.descriptionTag(name) as CFData)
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

    private static func descriptionTag(_ name: String) -> Data {
        // The built-in sRGB profile uses the ICC v2 text description format.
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
}
