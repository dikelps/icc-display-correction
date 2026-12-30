import AppKit
import SwiftUI

struct ScreenChoice: Identifiable, Equatable {
    let id, name: String
    let range: DesktopRange
    let mirrored: Bool
    let number: CGDirectDisplayID
    let pixels: CGSize
    var ready: Bool { range == .hdr && !mirrored }

    static func preferred(_ screens: [Self], previous: String?) -> String {
        let usable = screens.filter(\.ready)
        if let previous, usable.contains(where: { $0.id == previous }) { return previous }
        if usable.count > 1 { return "" }
        return usable.first?.id ?? screens.first?.id ?? ""
    }
}

extension ScreenChoice {
    @MainActor init(_ d: Display) {
        id = d.key
        name = d.label
        number = d.id
        range = d.range
        mirrored = d.mirrored
        pixels = d.screen.convertRectToBacking(d.screen.frame).size
    }
}

struct LuminanceTargets {
    let white: Double
    let peak: Double?

    init(white: String, peak: String, limit: Double) throws {
        func value(_ text: String) -> Double? {
            Double(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
        }
        guard let paper = value(white), paper.isFinite, (30..<2000).contains(paper) else {
            throw DisplayIssue("Enter paper white from 30 to under 2,000 nits.")
        }
        guard paper < limit else {
            throw DisplayIssue("Lower paper white below the estimated usable peak of \(String(format: "%.1f", limit)) nits.")
        }
        self.white = paper
        if peak.trimmingCharacters(in: .whitespaces).isEmpty { self.peak = nil }
        else {
            guard let high = value(peak), high.isFinite, high > paper, high <= 2000 else {
                throw DisplayIssue("Enter a peak above paper white and up to 2,000 nits, or leave it blank for Auto.")
            }
            self.peak = high
        }
    }
}

@MainActor
final class CalibrationModel: ObservableObject {
    enum Step: Int { case equipment, adjust, targets, running, review, done }

    @Published var step: Step = .equipment
    @Published var screens: [ScreenChoice] = []
    @Published var displayID = "" { didSet { if oldValue != displayID { restoreTechnology() } } }
    @Published var meterID = "" { didSet { if oldValue != meterID { restoreTechnology() } } }
    @Published var technology = ""
    @Published var tools: MeterTools?
    @Published var paper = "105"
    @Published var peak = ""
    @Published var activity = ""
    @Published var message = ""
    @Published var progressText = ""
    @Published var progress = 0
    @Published var scanCount = 0
    @Published var scanTotal = 9
    @Published var reading: EngineEvent?
    @Published var result: EngineEvent?
    @Published var saved: URL?
    @Published var diagnostics: URL?
    @Published var choices: [SpectralCorrection] = []

    weak var window: NSWindow?
    private var worker: Engine?
    private var releasingMeter = false
    private var quitWhenReleased: (() -> Void)?
    private var menu: MenuConnection?
    private var pendingFolder: URL?
    private var taskID = UUID()
    private var activityID: NSObjectProtocol?
    private var stability: ScreenChoice?
    private var timer: Timer?
    private var finishing = false
    private var awaitingScanStart = false
    private var engineFailure: String?
    private var installError: String?
    private let defaults = UserDefaults.standard

    var busy: Bool { !activity.isEmpty }
    var hasLease: Bool { menu != nil }
    var screen: ScreenChoice? { screens.first { $0.id == displayID } }
    var meters: [Meter] { tools?.devices ?? [] }
    var meter: Meter? { meters.first { $0.id == meterID } }
    var canBegin: Bool {
        screen?.ready == true && meter != nil && choices.contains { $0.id == technology } && !busy
    }
    var canAdvance: Bool { reading != nil && !busy && scanCount == 0 }
    var limit: Double { min(reading?.ceiling ?? 0, 2000) }
    var targetError: String? {
        do { _ = try LuminanceTargets(white: paper, peak: peak, limit: limit); return nil }
        catch { return error.localizedDescription }
    }
    var targetDescription: String {
        guard let t = try? LuminanceTargets(white: paper, peak: peak, limit: limit) else { return "" }
        let cap = min(t.peak ?? limit, limit)
        let value = String(format: "%.1f", cap)
        if let high = t.peak, high <= limit { return "HDR highlights will be limited to \(value) nits or the measured usable peak, whichever is lower." }
        return "Estimated usable peak after white balance is \(value) nits. The full measurement will confirm it."
    }
    var gearKey: String { "Correction.\(displayID).\(meterID)" }

    func start() {
        do { choices = try SpectralCorrection.load() }
        catch { installError = error.localizedDescription }
        refreshScreens()
        refreshEquipment()
        if let d = Display.all.first(where: { $0.key == displayID }),
           d.screen.visibleFrame.width > 1800 {
            arrangeWindow(on: d)
        }
        let timer = Timer(timeInterval: 1.4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshScreens() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func refreshScreens() {
        let items = Display.all.map(ScreenChoice.init)
        if let stability, menu != nil, items.first(where: { $0.id == stability.id }) != stability {
            abort("The display or its HDR mode changed. Check the settings and start again.")
        }
        if items != screens { screens = items }
        guard step == .equipment else { return }
        if !items.contains(where: { $0.id == displayID }) {
            let preferred = ScreenChoice.preferred(items, previous: defaults.string(forKey: "Display"))
            if preferred != displayID { displayID = preferred }
        }
    }

    private func restoreTechnology() {
        guard step == .equipment else { return }
        let hash = defaults.string(forKey: gearKey)
        technology = choices.first { $0.sha256 == hash }?.id ?? ""
        message = installError ?? ""
    }

    func refreshEquipment(download: Bool = false) {
        guard !busy, step == .equipment else { return }
        guard installError == nil else { message = installError!; return }
        activity = download ? "Getting ArgyllCMS…" : "Looking for meters…"
        let token = taskID
        Task {
            defer { if taskID == token { activity = "" } }
            do {
                let found: MeterTools?
                if download { found = try await MeterTools.download() }
                else { found = try await Task.detached { try MeterTools.discover() }.value }
                guard taskID == token else { return }
                tools = found
                let previous = defaults.string(forKey: "Meter")
                if !meters.contains(where: { $0.id == meterID }) {
                    meterID = meters.first { $0.id == previous }?.id ?? (meters.count == 1 ? meters[0].id : "")
                }
                message = ""
            } catch {
                guard taskID == token else { return }
                tools = nil
                message = error.localizedDescription
            }
        }
    }

    func getTools() {
        let alert = NSAlert()
        alert.messageText = "Get ArgyllCMS?"
        alert.informativeText = "Download ArgyllCMS \(MeterTools.version) from www.argyllcms.com and install its verified meter utility in your Application Support folder. The meter corrections are already included."
        alert.addButton(withTitle: "Download")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { refreshEquipment(download: true) }
    }

    func prepare() {
        refreshScreens()
        guard canBegin, let target = screen, let tools, let meter else { return }
        let token = UUID()
        taskID = token
        message = ""
        diagnostics = nil
        stability = target
        activity = "Checking equipment…"
        let link = MenuConnection()
        menu = link
        link.onDisconnect = { [weak self] in
            if self?.taskID == token { self?.abort("The menu app closed. Open it and retry.") }
        }
        Task {
            do {
                try await resolveMeter(tools, meter, token)
                guard token == taskID else { return }
                activity = "Preparing display…"
                try await link.connect(display: target.id)
                guard token == taskID else { link.close(); return }
                guard let d = Display.all.first(where: { $0.key == target.id && $0.range == .hdr && !$0.mirrored })
                else { throw DisplayIssue("Enable HDR on the selected display.") }
                let profile = try SystemCalibrationProfile.hdrDisplayP3()
                let accepted = try await profile.activate(displayID: d.id, uuid: d.uuid, displayName: d.label) { change in
                    let alert = NSAlert()
                    alert.messageText = "Prepare \(d.label) for HDR?"
                    alert.informativeText = "Use Display P3 with a linear GPU ramp so the meter and desktop correction use the same signal. This profile stays selected when correction is off. Other displays are unchanged."
                    alert.addButton(withTitle: change == .replace ? "Update and Apply" : "Create and Apply")
                    alert.addButton(withTitle: "Cancel")
                    NSApp.activate()
                    return alert.runModal() == .alertFirstButtonReturn && self.taskID == token &&
                        Display.all.contains { $0.key == target.id && $0.range == .hdr }
                }
                guard token == taskID else { return }
                guard accepted else { abort(); return }
                defaults.set(displayID, forKey: "Display")
                defaults.set(meterID, forKey: "Meter")
                defaults.set(choices.first { $0.id == technology }?.sha256, forKey: gearKey)
                activityID = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled, .idleSystemSleepDisabled],
                                                                   reason: "Measuring the HDR display")
                arrangeWindow(on: d)
                startAdjustment(checked: true)
            } catch { if taskID == token { abort(error.localizedDescription) } }
        }
    }

    private func arrangeWindow(on display: Display) {
        guard let window else { return }
        guard window.frame.intersects(display.screen.frame) || window.screen == nil else { return }
        let screen = display.screen.frame
        let area = display.screen.visibleFrame
        let gap = CGFloat(16)
        let patchEdge = screen.midX + screen.width * sqrt(0.1) / 2
        let room = area.maxX - patchEdge - 2 * gap
        let alternate = Display.all.first {
            $0.key != display.key && !$0.mirrored && $0.screen.visibleFrame.width > window.frame.width
        }
        if let alternate, room < window.frame.width {
            let box = alternate.screen.visibleFrame
            window.setFrameOrigin(NSPoint(x: box.midX - window.frame.width / 2, y: box.midY - window.frame.height / 2))
            return
        }
        let width = min(564, max(380, floor(room)))
        window.setContentSize(NSSize(width: width, height: min(514, area.height - 42)))
        let x = max(area.minX, area.maxX - window.frame.width - gap)
        let y = max(area.minY, area.midY - window.frame.height / 2)
        window.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private func restoreWindow() {
        guard let window, let area = window.screen?.visibleFrame else { return }
        window.setContentSize(NSSize(width: 564, height: min(514, area.height - 42)))
        var origin = window.frame.origin
        origin.x = min(origin.x, area.maxX - window.frame.width - 16)
        origin.y = max(origin.y, area.minY)
        window.setFrameOrigin(origin)
    }

    private func resolveMeter(_ previous: MeterTools, _ meter: Meter, _ token: UUID) async throws {
        let latest = try await Task.detached { try MeterTools.inspect(previous.executable) }.value
        guard taskID == token else { return }
        _ = try meter.resolve(in: latest.devices)
        tools = latest
    }

    func startAdjustment(checked: Bool = false) {
        reading = nil
        awaitingScanStart = false
        scanCount = 1
        message = ""
        activity = ""
        finishing = false
        step = .adjust
        if checked { startWorker(adjust: true) }
        else { checkAndStart(adjust: true) }
    }

    func recheck() {
        guard canAdvance else { return }
        awaitingScanStart = true
        scanCount = 1
        reading = nil
        worker?.send("scan")
    }

    func finishAdjustment() {
        guard canAdvance else { return }
        activity = "Finishing the scan…"
        finishing = true
        worker?.send("finish")
    }

    func measure() {
        guard !busy, step == .targets, targetError == nil else { return }
        progress = 0
        progressText = "Preparing measurement…"
        result = nil
        message = ""
        step = .running
        let root = CalibrationLink.sessions.appendingPathComponent(displayID, isDirectory: true)
        pendingFolder = root.appendingPathComponent(".Measuring-" + UUID().uuidString, isDirectory: true)
        checkAndStart(adjust: false)
    }

    // There can be a long pause while a user adjusts their targets. Avoid
    // opening another instrument at an old ArgyllCMS port number.
    private func checkAndStart(adjust: Bool) {
        guard let tools, let meter else { abort("Reconnect the selected meter."); return }
        let token = taskID
        activity = "Checking meter…"
        Task {
            do {
                try await resolveMeter(tools, meter, token)
                guard token == taskID else { return }
                activity = ""
                startWorker(adjust: adjust)
            } catch { if token == taskID { abort(error.localizedDescription) } }
        }
    }

    private func startWorker(adjust: Bool) {
        guard let app = menu?.appURL, let meter, let tools, worker == nil else {
            abort("Reconnect the meter and the menu app.")
            return
        }
        let engine = Engine()
        worker = engine
        engineFailure = nil
        let token = taskID
        engine.onEvent = { [weak self] event in
            guard let self, self.taskID == token else { return }
            self.handle(event)
        }
        engine.onExit = { [weak self] status, detail in
            guard let self, self.taskID == token else { return }
            self.worker = nil
            self.activity = ""
            if status != 0 || self.engineFailure != nil {
                let error = self.engineFailure ?? (detail.isEmpty ? "The meter disconnected. Check its position and retry." : detail)
                self.abort(error)
            } else if adjust && self.finishing, self.reading != nil {
                self.finishing = false
                self.message = ""
                self.step = .targets
            } else if !adjust, self.result != nil {
                self.message = ""
                self.allowSleep()
                self.restoreWindow()
                self.step = .review
            } else {
                self.abort("The calibration ended without a complete result.")
            }
        }
        do {
            var arguments = [adjust ? "adjust" : "calibrate", "--display", displayID, "--port", String(meter.port),
                             "--instrument", meter.name, "--correction", technology,
                             "--spotread", tools.executable.path, "--app", app.path]
            if !adjust, let pendingFolder {
                let t = try LuminanceTargets(white: paper, peak: peak, limit: limit)
                arguments += ["--output", pendingFolder.path, "--white", String(t.white)]
                if let cap = t.peak { arguments += ["--peak", String(cap)] }
            }
            try engine.start(arguments: arguments)
        } catch {
            worker = nil
            abort(error.localizedDescription)
        }
    }

    private func handle(_ event: EngineEvent) {
        switch event.event {
        case "scanning":
            awaitingScanStart = false
            reading = nil
            scanCount = event.count ?? 1
            scanTotal = event.total ?? 9
        case "balance":
            // A live white exposure may finish between the Recheck click and
            // the worker receiving the request. It belongs to the prior scan.
            guard !awaitingScanStart else { return }
            guard event.rgb?.count == 3, event.xy?.count == 2, let limit = event.ceiling, limit > 0 else { return }
            reading = event
            scanCount = 0
            message = ""
        case "notice": message = event.message ?? ""
        case "reading":
            progress = event.count ?? progress
            switch event.stage {
            case "Characterize": progressText = "Measuring the panel"
            case "Refine": progressText = "Refining the profile"
            case "Feedback": progressText = "Checking grays and colors through the preview"
            case "Check": progressText = "Verifying the corrected image"
            default: break
            }
        case "progress":
            guard let text = event.message else { return }
            if text.contains("Learning") { progressText = "Fitting the measured colors" }
            if text.contains("Solving") || text.contains("Fitting") || text.contains("volume") { progressText = "Building the 3D LUT" }
            if text.contains("Applying corrections") { progressText = "Applying the final adjustments" }
            if text.contains("Waiting for the center") { progressText = "Waiting for the meter spot to clear" }
            if text.contains("confirming") { progressText = "Repeating an unexpected reading" }
        case "apply":
            let token = taskID
            guard let path = event.path, let menu else { abort("The correction preview is unavailable."); return }
            let url = URL(fileURLWithPath: path)
            guard url.deletingLastPathComponent().standardizedFileURL.path == pendingFolder?.standardizedFileURL.path
            else { abort("The temporary correction is outside the current session."); return }
            Task {
                do {
                    try await menu.send(.preview(url))
                    if taskID == token { worker?.send("applied") }
                } catch { if taskID == token { abort(error.localizedDescription) } }
            }
        case "complete":
            if event.total == 24, event.path != nil, event.nits != nil, event.peak != nil, event.xy?.count == 2 {
                result = event
            }
        case "error": engineFailure = event.message
        default: break
        }
    }

    func save() {
        guard step == .review, let result, let path = result.path, let staged = pendingFolder,
              let menu, !busy else { return }
        let token = taskID
        activity = "Saving…"
        Task {
            do {
                let source = URL(fileURLWithPath: path).standardizedFileURL
                guard source.deletingLastPathComponent().path == staged.standardizedFileURL.path,
                      source.pathExtension == "hdrlut",
                      FileManager.default.fileExists(atPath: source.deletingPathExtension().appendingPathExtension("check.json").path)
                else { throw DisplayIssue("The verified preset or its check report is missing.") }
                let timestamp = DateFormatter()
                timestamp.locale = Locale(identifier: "en_US_POSIX")
                timestamp.dateFormat = "yyyyMMdd-HHmmss"
                let destination = staged.deletingLastPathComponent()
                    .appendingPathComponent("Session " + timestamp.string(from: Date()), isDirectory: true)
                try FileManager.default.moveItem(at: staged, to: destination)
                let permanent = destination.appendingPathComponent(source.lastPathComponent)
                pendingFolder = nil
                diagnostics = destination
                try await menu.send(.commit(permanent))
                guard token == taskID else { return }
                saved = permanent
                diagnostics = nil
                step = .done
                activity = ""
                release()
            } catch {
                if token == taskID {
                    let prefix = pendingFolder == nil ? "Saved, but the menu app could not enable the file. " : ""
                    abort(prefix + error.localizedDescription)
                }
            }
        }
    }

    func reveal(_ file: URL?) {
        if let file { NSWorkspace.shared.activateFileViewerSelecting([file]) }
    }

    func newCalibration() {
        saved = nil
        result = nil
        reading = nil
        step = .equipment
        message = ""
        refreshScreens()
        refreshEquipment()
    }

    private func release() {
        taskID = UUID()
        stability = nil
        menu?.close()
        menu = nil
        allowSleep()
    }

    private func allowSleep() {
        if let id = activityID { ProcessInfo.processInfo.endActivity(id); activityID = nil }
    }

    func abort(_ reason: String = "") {
        guard !releasingMeter else { return }
        let folder = pendingFolder
        pendingFolder = nil
        let prior = worker
        let key = displayID
        worker = nil
        prior?.cancel()
        release()
        releasingMeter = prior != nil
        activity = releasingMeter ? "Releasing meter…" : ""
        message = reason
        reading = nil
        result = nil
        finishing = false
        step = .equipment
        restoreWindow()
        // Never touch a user's existing session. Only discard our own unfinished
        // directory on cancellation. A failed check retains its diagnostic data.
        let clean = { [weak self] in
            guard let self else { return }
            defer {
                self.releasingMeter = false
                self.activity = ""
                let quit = self.quitWhenReleased
                self.quitWhenReleased = nil
                quit?()
            }
            guard let folder, folder.lastPathComponent.hasPrefix(".Measuring-"),
                  folder.deletingLastPathComponent().path == CalibrationLink.sessions.appendingPathComponent(key).path,
                  FileManager.default.fileExists(atPath: folder.path) else { return }
            if reason.isEmpty { try? FileManager.default.removeItem(at: folder) }
            else {
                let report = folder.deletingLastPathComponent().appendingPathComponent("Incomplete " + String(folder.lastPathComponent.suffix(8)))
                do {
                    try FileManager.default.moveItem(at: folder, to: report)
                    self.diagnostics = report
                } catch { self.diagnostics = folder }
            }
        }
        if let prior {
            prior.onExit = { [prior] _, _ in
                prior.onExit = nil
                clean()
            }
        } else { clean() }
    }

    func confirmStop() -> Bool {
        if step == .review && busy { return false }
        guard hasLease && (step == .running || step == .review) else { return true }
        let alert = NSAlert()
        alert.messageText = "Stop this calibration?"
        alert.informativeText = "The unfinished session will be discarded. Your last saved correction will remain available."
        alert.addButton(withTitle: "Keep Going")
        alert.addButton(withTitle: "Stop Calibration")
        return alert.runModal() == .alertSecondButtonReturn
    }

    func shutdown(_ completion: @escaping () -> Void) -> Bool {
        timer?.invalidate()
        abort()
        guard releasingMeter else { return true }
        quitWhenReleased = completion
        return false
    }
}
