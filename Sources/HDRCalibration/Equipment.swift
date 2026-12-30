import Foundation
import CryptoKit

struct SpectralCorrection: Codable, Identifiable, Hashable {
    let key: String
    let title: String
    let group: String
    let installedFile: String?
    let sha256: String
    var id: String { key }

    static func load() throws -> [Self] {
        guard let root = Bundle.main.resourceURL?.appendingPathComponent("MeterCorrections.bundle")
        else { throw DisplayIssue("The meter correction library is missing.") }
        return try load(root: root, installed: [
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/ArgyllCMS"),
            URL(fileURLWithPath: "/Library/ArgyllCMS", isDirectory: true)
        ])
    }

    static func load(root: URL, installed: [URL]) throws -> [Self] {
        let entries = try JSONDecoder().decode([Self].self, from: Data(contentsOf: root.appendingPathComponent("Library.json")))
        guard entries.contains(where: { $0.installedFile == nil }),
              Set(entries.map(\.key)).count == entries.count else {
            throw DisplayIssue("The meter correction catalog is invalid.")
        }
        return try entries.filter { entry in
            let name = entry.installedFile ?? entry.key + ".ccss"
            guard entry.key.wholeMatch(of: /[a-z0-9]+/) != nil,
                  name.hasSuffix(".ccss"), !name.contains("/") else {
                throw DisplayIssue("The meter correction catalog is invalid.")
            }
            let directories = entry.installedFile == nil ? [root] : installed
            for directory in directories {
                let file = directory.appendingPathComponent(name)
                guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      size > 0, size <= 1_048_576, let data = try? Data(contentsOf: file),
                      data.starts(with: Data("CCSS".utf8)), data.digest == entry.sha256 else { continue }
                return true
            }
            if entry.installedFile != nil { return false }
            throw DisplayIssue("The app is missing a valid copy of \(entry.title). Reinstall HDR Calibration.")
        }
    }
}

extension Data {
    var digest: String { SHA256.hash(data: self).map { String(format: "%02x", $0) }.joined() }
}

struct Meter: Identifiable, Equatable {
    let port: Int
    let transport: String
    let name: String
    var id: String { "\(name) · \(transport)" }

    // Do not offer serial devices, printers or meters unable to use spectral samples.
    static func parse(_ output: String) -> [Self] {
        let ports = output.components(separatedBy: "-c listno")
        guard ports.count > 1 else { return [] }
        let found: [Meter] = ports[1].split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "=", maxSplits: 1)
            guard fields.count == 2, let n = Int(fields[0].trimmingCharacters(in: .whitespaces)),
                  n > 0 else { return nil }
            let value = fields[1].trimmingCharacters(in: CharacterSet(charactersIn: " '\r"))
            guard let colon = value.firstIndex(of: ":") else { return nil }
            let transport = String(value[..<colon])
            guard transport.lowercased().hasPrefix("hid") || transport.lowercased().hasPrefix("usb") else { return nil }
            let normalized = value.lowercased().filter { $0.isLetter || $0.isNumber }
            let name: String
            if normalized.contains("calibrite") && normalized.contains("display") {
                name = normalized.contains("plus") ? "Display Plus" : normalized.contains("pro") ? "Display Pro" : "Calibrite Display"
            } else if ["i1displaypro", "i1display3", "colormunkidisplay"].contains(where: normalized.contains) {
                name = "i1Display3"
            } else if let model = ["Spyder4", "Spyder5"].first(where: { normalized.contains($0.lowercased()) }) {
                name = model
            } else { return nil }
            return Meter(port: n, transport: transport, name: name)
        }
        // A generic USB transport label is not always a unique device path.
        let grouped = Dictionary(grouping: found, by: \.id)
        return found.map { meter in
            guard grouped[meter.id]?.count != 1 else { return meter }
            return Meter(port: meter.port, transport: "\(meter.transport) (port \(meter.port))", name: meter.name)
        }
    }

    /// The -c list can change order whenever a USB device is reconnected.
    func resolve(in meters: [Self]) throws -> Self {
        guard let current = meters.first(where: { $0.id == id }) else {
            throw DisplayIssue("The selected meter is no longer connected. Refresh the equipment list and check the meter.")
        }
        return current
    }
}

struct MeterTools {
    let executable: URL
    let version: String
    let devices: [Meter]
    static let version = "3.5.0"
    static let archiveURL = URL(string: "https://www.argyllcms.com/Argyll_V3.5.0_macOS11_arm64_bin.tgz")!
    static let archiveHash = "b1f27d638ddca054db3f5ff866410d5b36f179770cee5591f116352b1853d957"
    static let binaryHash = "cdee16a51f4affa0eb5cb2dda1f07d0e3fb8b1f03fe62a838d4ff6d5ff5391f3"
    static let tools = CalibrationLink.support.appendingPathComponent("Tools", isDirectory: true)

    static func run(_ executable: URL, _ arguments: [String], allowFailure: Bool = false) throws -> String {
        let proc = Process(), output = Pipe()
        proc.executableURL = executable
        proc.arguments = arguments
        proc.standardOutput = output
        proc.standardError = output
        proc.standardInput = FileHandle.nullDevice
        proc.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
        try proc.run()
        let timeout = DispatchWorkItem { if proc.isRunning { proc.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: timeout)
        defer { timeout.cancel() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        // spotread -? exits with a failure code even when the list is valid.
        // A terminated or timed-out process can leave a truncated list.
        if allowFailure && proc.terminationReason != .exit { return "" }
        guard allowFailure || proc.terminationStatus == 0 else { throw DisplayIssue("Unable to run \(executable.lastPathComponent).") }
        return String(decoding: data, as: UTF8.self)
    }

    static func inspect(_ path: URL) throws -> Self {
        try inspect(path) { try run(path, ["-?"], allowFailure: true) }
    }

    static func inspect(_ path: URL, readHelp: () throws -> String) throws -> Self {
        // Retry one incomplete startup, before taking control of the display.
        for _ in 0..<2 {
            let help = try readHelp()
            guard help.contains("Measure spot values"),
                  let v = help.firstMatch(of: /Version ([0-9.]+)/) else { continue }
            guard String(v.1).compare("3.0", options: .numeric) != .orderedAscending else {
                throw DisplayIssue("ArgyllCMS \(v.1) is too old. Use version 3.0 or newer.")
            }
            guard help.contains("-c listno") else { continue }
            return Self(executable: path, version: String(v.1), devices: Meter.parse(help))
        }
        throw DisplayIssue("ArgyllCMS did not finish checking for meters. Close other meter tools and click Refresh.")
    }

    static func discover() throws -> Self? {
        let fm = FileManager.default
        let dl = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/DisplayCAL/dl")
        let existing = ((try? fm.contentsOfDirectory(at: dl, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("Argyll_V") }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedDescending }
            .map { $0.appendingPathComponent("bin/spotread") }
        let packaged = tools.appendingPathComponent("Argyll_V\(version)/bin/spotread")
        let paths = [packaged, URL(fileURLWithPath: "/opt/homebrew/bin/spotread"),
                     URL(fileURLWithPath: "/usr/local/bin/spotread")] + existing
        var failure: Error?
        for url in paths where fm.isExecutableFile(atPath: url.path) {
            if url == packaged, (try? Data(contentsOf: url).digest) != binaryHash { continue }
            do { return try inspect(url) }
            catch { failure = failure ?? error }
        }
        if let failure { throw failure }
        return nil
    }

    static func install(_ archive: URL, under base: URL = tools) throws -> Self {
        let fm = FileManager.default
        guard try Data(contentsOf: archive, options: .mappedIfSafe).digest == archiveHash else {
            throw DisplayIssue("The ArgyllCMS download did not match the expected checksum. No tools were installed.")
        }
        let name = "Argyll_V\(version)"
        let scratch = base.appendingPathComponent(".install-" + UUID().uuidString)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        _ = try run(URL(fileURLWithPath: "/usr/bin/tar"),
                    ["-xzf", archive.path, "-C", scratch.path, "\(name)/bin/spotread", "\(name)/bin/License.txt", "\(name)/License.txt"])
        let folder = scratch.appendingPathComponent(name)
        let program = folder.appendingPathComponent("bin/spotread")
        guard try Data(contentsOf: program).digest == binaryHash, fm.isExecutableFile(atPath: program.path) else {
            throw DisplayIssue("The meter utility could not be verified.")
        }
        _ = try inspect(program)
        let destination = base.appendingPathComponent(name)
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: folder)
        } else {
            try fm.moveItem(at: folder, to: destination)
        }
        return try inspect(destination.appendingPathComponent("bin/spotread"))
    }

    static func download() async throws -> Self {
        let (archive, response) = try await URLSession.shared.download(from: archiveURL)
        defer { try? FileManager.default.removeItem(at: archive) }
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              response.url?.scheme == "https" else { throw DisplayIssue("Could not download ArgyllCMS. Check your connection and retry.") }
        return try install(archive)
    }
}
