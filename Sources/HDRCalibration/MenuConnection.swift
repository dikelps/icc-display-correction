import AppKit

@MainActor
final class MenuConnection {
    enum Request {
        case begin(String), preview(URL), commit(URL), cancel
    }
    private(set) var appURL: URL?
    private var channel: CalibrationChannel?
    private var pending: CheckedContinuation<Void, Error>?
    var onDisconnect: (() -> Void)?

    static func locate() throws -> URL {
        let name = "3D LUT Display Correction.app"
        let candidates = [Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent(name),
                          URL(fileURLWithPath: "/Applications/" + name),
                          NSWorkspace.shared.urlForApplication(withBundleIdentifier: CalibrationLink.menuID)]
        for case let item? in candidates {
            if let bundle = Bundle(url: item), bundle.bundleIdentifier == CalibrationLink.menuID,
               let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
               (Int(build) ?? 0) >= 12 { return item.resolvingSymlinksInPath() }
        }
        throw DisplayIssue("Keep the matching 3D LUT Display Correction app alongside HDR Calibration or install both apps in Applications.")
    }

    func connect(display: String) async throws {
        let appURL = try Self.locate()
        let app: NSRunningApplication
        if let existing = NSRunningApplication.runningApplications(withBundleIdentifier: CalibrationLink.menuID).first {
            guard existing.bundleURL?.resolvingSymlinksInPath().path == appURL.path else {
                throw DisplayIssue("Quit the other copy of 3D LUT Display Correction, then retry.")
            }
            app = existing
        } else {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            app = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
        }
        var opened: CalibrationChannel?
        for _ in 0..<60 {
            try Task.checkCancellation()
            if let fd = try? CalibrationLink.open(pid: app.processIdentifier, server: false) {
                opened = CalibrationChannel(fd, peer: CalibrationLink.menuID, pid: app.processIdentifier)
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let connection = opened else {
            throw DisplayIssue("The menu app did not respond. Quit it and open the current version.")
        }
        self.appURL = appURL
        channel = connection
        connection.onMessage = { [weak self, weak connection] row in
            guard let self, let reply = self.pending,
                  let response = try? JSONDecoder().decode(String.self, from: row)
            else { connection?.close(); return }
            self.pending = nil
            if response.isEmpty { reply.resume() }
            else { reply.resume(throwing: DisplayIssue(response)) }
        }
        connection.onClose = { [weak self] in
            guard let self else { return }
            self.failPending("The menu app disconnected.")
            self.channel = nil
            self.onDisconnect?()
        }
        // A freshly launched menu app may still be reloading the last LUT.
        for attempt in 0...40 {
            do {
                try await send(.begin(display))
                return
            } catch let error as DisplayIssue where error.message == CalibrationLink.preparing && attempt < 40 {
                try await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    private func failPending(_ message: String) {
        let before = pending
        pending = nil
        before?.resume(throwing: DisplayIssue(message))
    }

    private var serial = 0
    func send(_ request: Request) async throws {
        guard let connection = channel, pending == nil else { throw DisplayIssue("The menu app is unavailable.") }
        let command: CalibrationCommand
        switch request {
        case .begin(let display): command = .start(display: display, filterLevel: DesktopLayers.correction.rawValue)
        case .preview(let url): command = .preview(url.path)
        case .commit(let url): command = .commit(url.path)
        case .cancel: command = .cancel
        }
        serial += 1
        let number = serial
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pending = continuation
            connection.send(command)
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
                guard let self, self.serial == number, self.pending != nil else { return }
                self.failPending("Timed out waiting for 3D LUT Display Correction.")
                self.close()
            }
        }
    }

    func close() {
        onDisconnect = nil
        channel?.close()
        channel = nil
    }
}
