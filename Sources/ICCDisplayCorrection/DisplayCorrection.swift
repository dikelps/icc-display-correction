import Foundation

struct CorrectionFile: Codable {
    var bookmark: Data
    let name: String

    init(url: URL) throws {
        bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        name = url.lastPathComponent
    }

    init(bookmark: Data, name: String) {
        self.bookmark = bookmark
        self.name = name
    }

    mutating func resolve() throws -> URL {
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        if stale {
            bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        return url
    }
}

struct DisplayCorrection: Codable {
    var mode: CorrectionMode = .icc
    var enabled = false
    var files: [String: CorrectionFile] = [:]

    // Keep mode/enabled readable by the previous menu app and the CLI recheck.
    // While it is absent, only the active legacy mode inherits enablement.
    var enabledByMode: [String: Bool]?

    mutating func select(_ range: DesktopRange) {
        guard range != .unknown else { return }
        let next: CorrectionMode = range == .hdr ? .hdrShapedLUT : .icc
        guard next != mode else { return }
        var enabledStates = enabledByMode ?? [:]
        enabledStates[mode.rawValue] = enabled
        mode = next
        enabled = enabledStates[next.rawValue] == true && selectedFile != nil
        enabledByMode = enabledStates
    }

    var selectedFile: CorrectionFile? {
        get { files[mode.rawValue] }
        set { files[mode.rawValue] = newValue }
    }

    mutating func resolve() throws -> URL {
        guard var file = selectedFile else { throw CorrectionError.unsupportedCorrectionFile }
        let url = try file.resolve()
        selectedFile = file
        return url
    }
}

struct LegacyProfileChoice: Decodable {
    let bookmark: Data
    let name: String
    let enabled: Bool
}
