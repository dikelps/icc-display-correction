import AppKit

/// Deterministic display-mode, preference migration, picker and input validation.
@main
enum DesktopCheck {
    @MainActor static func main() async throws {
        func mode(_ supports: Bool?, _ on: Bool?, _ potential: CGFloat = 3, _ builtin: Bool = false) -> DesktopRange {
            DesktopRange.resolve(internalPanel: builtin, supportsHDR: supports, enabled: on, potential: potential)
        }
        precondition(mode(true, true, 1) == .hdr)
        precondition(mode(true, false) == .sdr)
        precondition(mode(true, nil) == .unknown)
        precondition(mode(nil, nil) == .unknown)
        precondition(mode(false, nil, 1) == .sdr)
        precondition(mode(false, true) == .unknown)
        precondition(mode(true, true, 3, true) == .sdr)
        func screen(_ id: String, _ range: DesktopRange, mirrored: Bool = false) -> ScreenChoice {
            ScreenChoice(id: id, name: "Monitor", range: range, mirrored: mirrored, number: 1,
                         pixels: CGSize(width: 3840, height: 2160))
        }
        let first = screen("1", .hdr), second = screen("2", .hdr)
        let mirrors = [screen("3", .hdr, mirrored: true), screen("4", .sdr)]
        precondition(ScreenChoice.preferred([first, second], previous: nil).isEmpty)
        precondition(ScreenChoice.preferred([first, second], previous: "2") == "2")
        precondition(ScreenChoice.preferred(mirrors + [first], previous: "3") == "1")
        precondition(ScreenChoice.preferred([], previous: "1").isEmpty)

        struct Old: Encodable {
            let mode = "hdrShapedLUT"
            let enabled = true
            let files: [String: CorrectionFile]
        }
        let file = CorrectionFile(bookmark: Data([1, 2]), name: "test.hdrlut")
        let icc = CorrectionFile(bookmark: Data([3, 4]), name: "test.icc")
        let encoded = try PropertyListEncoder().encode(Old(files: ["hdrShapedLUT": file, "icc": icc]))
        var record = try PropertyListDecoder().decode(DisplayCorrection.self, from: encoded)
        var other = record
        record.select(.sdr)
        precondition(record.mode == .icc && !record.enabled && record.selectedFile?.name == icc.name)
        record.enabled = true
        record.select(.hdr)
        precondition(record.enabled && record.selectedFile?.name == file.name)
        record.enabled = false
        record.select(.sdr)
        precondition(record.enabled)
        record.select(.unknown)
        precondition(record.mode == .icc && record.enabled)
        record.select(.hdr)
        precondition(!record.enabled && other.enabled)
        other.select(.sdr)
        precondition(!other.enabled && other.files.count == 2)

        let example = """
         -c listno            Set instrument port from the following list (default 1)
           1 = '/dev/cu.Bluetooth-Incoming-Port'
           2 = 'hid17: (X-Rite i1 DisplayPro, ColorMunki Display)'
           3 = 'usb14: (Calibrite Display Plus HL)'
           4 = 'usb15: (Other equipment)'
           5 = 'usb16: (DataColor SpyderX)'
           6 = '/dev/cu.ble: (X-Rite i1 DisplayPro)'
           7 = 'usb17: (Datacolor Spyder 5)'
        """
        let meters = Meter.parse(example)
        precondition(meters.count == 3 && meters[0].port == 2 && meters[1].port == 3 && meters[2].port == 7)
        let utility = URL(fileURLWithPath: "/test/spotread")
        let header = "Measure spot values, Version 3.5.0\n"
        var requests = 0
        let retried = try MeterTools.inspect(utility) {
            requests += 1
            return requests == 1 ? "" : header + example
        }
        precondition(requests == 2 && retried.devices == meters && retried.version == "3.5.0")
        do {
            _ = try MeterTools.inspect(utility) { header }
            preconditionFailure("A partial meter list was accepted.")
        } catch let problem as DisplayIssue {
            precondition(problem.message.contains("Refresh"))
        }
        do {
            _ = try MeterTools.inspect(utility) { "Measure spot values, Version 2.3.1\n" + example }
            preconditionFailure("An outdated version was accepted.")
        } catch let problem as DisplayIssue {
            precondition(problem.message.contains("2.3.1"))
        }
        let changed = Meter.parse(example.replacingOccurrences(of: "2 = 'hid17", with: "1 = 'hid17"))
        let moved = try meters[0].resolve(in: changed)
        precondition(moved.port == 1 && moved.id == meters[0].id)
        precondition((try? meters[0].resolve(in: Array(changed.dropFirst()))) == nil)
        let pair = Meter.parse(example + "\n 8 = 'hid17: (X-Rite i1 DisplayPro)'")
        precondition(pair.count == 4 && Set(pair.map(\.id)).count == 4)
        precondition((try? meters[0].resolve(in: pair)) == nil)
        let t = try LuminanceTargets(white: "105,5", peak: "", limit: 350)
        precondition(t.peak == nil && t.white == 105.5)
        for (paper, peak) in [("0", ""), ("nan", "400"), ("105", "105"), ("100", "Inf"), ("350", "500"), ("105", "2001")] {
            precondition((try? LuminanceTargets(white: paper, peak: peak, limit: 350)) == nil)
        }
        let dir = CalibrationLink.sessions.appendingPathComponent("screen/Session 1/Demo.hdrlut")
        let valid = try CalibrationLink.localPackage(dir.path, display: "screen")
        precondition(valid.path == dir.path)
        precondition((try? CalibrationLink.localPackage(dir.path, display: "other")) == nil)
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let library = parent.appendingPathComponent("MeterCorrections.bundle")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: false)
        let bundled = Data("CCSS bundled".utf8)
        let local = Data("CCSS installed".utf8)
        let catalog = [
            SpectralCorrection(key: "led", title: "LED", group: "LCD", installedFile: nil, sha256: bundled.digest),
            SpectralCorrection(key: "pfs", title: "PFS", group: "LCD", installedFile: "PFS.ccss", sha256: local.digest)
        ]
        try JSONEncoder().encode(catalog).write(to: library.appendingPathComponent("Library.json"))
        let sample = library.appendingPathComponent("led.ccss")
        let external = parent.appendingPathComponent("PFS.ccss")
        try bundled.write(to: sample)
        let clean = try SpectralCorrection.load(root: library, installed: [])
        precondition(clean.map(\.key) == ["led"])
        try bundled.write(to: external)
        let mismatch = try SpectralCorrection.load(root: library, installed: [parent])
        precondition(mismatch == clean)
        try local.write(to: external)
        let complete = try SpectralCorrection.load(root: library, installed: [parent])
        precondition(complete == catalog)
        try local.write(to: sample)
        precondition((try? SpectralCorrection.load(root: library, installed: [parent])) == nil)
        let uuid = CFUUIDCreate(nil)!
        let key = CFUUIDCreateString(nil, uuid) as String
        let target = parent.appendingPathComponent(key + "-hdr.icc")
        let original = Data("Mismatched local copy".utf8)
        try original.write(to: target)
        var asked = false
        let accepted = try await SystemCalibrationProfile.hdrDisplayP3().activate(
            displayID: 0, uuid: uuid, displayName: "Simulated", directory: parent, confirmSelection: true
        ) { change in
            asked = change == .replace
            return false
        }
        let remaining = try Data(contentsOf: target)
        precondition(asked && !accepted && original == remaining)
        print("Display state, legacy migration, independent enablement, meter detection, targets and session checks passed.")
        if let archive = CommandLine.arguments.dropFirst().first {
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: scratch) }
            let installed = try MeterTools.install(URL(fileURLWithPath: archive), under: scratch)
            print("Checked official archive and utility", installed.version, installed.devices.map(\.name))
        }
    }
}
