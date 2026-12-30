import AppKit
import ColorSync
import QuartzCore
import UniformTypeIdentifiers

@main
struct ICCDisplayCorrectionApp {
    @MainActor
    static func main() {
        let application = NSApplication.shared
        let controller = AppController()
        application.setActivationPolicy(.accessory)
        application.delegate = controller
        application.run()
        withExtendedLifetime(controller) {}
    }
}

@MainActor
private final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private static let fullscreenRefreshBrowsers = ["org.mozilla.firefox", "com.apple.Safari"]
    private let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
        ?? "3D LUT Display Correction"
    private let defaults = UserDefaults.standard
    private let correctionsKey = "DisplayCorrections"
    private let selectedKey = "SelectedDisplay"
    private var statusItem: NSStatusItem?
    private var choices: [String: DisplayCorrection] = [:]
    private var overlays: [String: CompositorOverlay] = [:]
    private var errors: [String: String] = [:]
    private var displayKey: String?
    private var preparing: [String: UUID] = [:]
    private var ranges: [String: DesktopRange] = [:]
    private var displayIDs: [String: CGDirectDisplayID] = [:]
    private var refreshScheduled = false
    private var fullscreenMonitor: Timer?
    private var rangeMonitor: Timer?
    private var service: MenuService?
    private var session: (id: UUID, key: String, preview: String?)?
    private var terminating = false

    private var displays: [Display] { Display.all }
    private var selectedDisplay: Display? {
        let connected = displays
        return connected.first(where: { $0.key == displayKey }) ?? connected.first
    }
    private func locked(_ key: String) -> Bool {
        preparing[key] != nil || session?.key == key || ranges[key] == .unknown
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        let decoder = PropertyListDecoder()
        if let data = defaults.data(forKey: correctionsKey) {
            choices = (try? decoder.decode([String: DisplayCorrection].self, from: data)) ?? [:]
        } else if let data = defaults.data(forKey: "DisplayProfiles"),
                  let saved = try? decoder.decode([String: LegacyProfileChoice].self, from: data) {
            choices = saved.mapValues { profile in
                DisplayCorrection(enabled: profile.enabled,
                                  files: [CorrectionMode.icc.rawValue: CorrectionFile(bookmark: profile.bookmark, name: profile.name)])
            }
        }
        displayKey = defaults.string(forKey: selectedKey)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        NotificationCenter.default.addObserver(self, selector: #selector(scheduleRefresh(_:)),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(scheduleRefresh(_:)),
                                                         name: NSWorkspace.screensDidWakeNotification, object: nil)
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didLaunchApplicationNotification,
                     NSWorkspace.didTerminateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(updateFullscreenMonitoring(_:)),
                                                             name: name, object: nil)
        }
        let profileChanged = Notification.Name(kColorSyncDisplayDeviceProfilesNotification.takeUnretainedValue() as String)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(scheduleRefresh(_:)),
                                                            name: profileChanged, object: nil)
        do {
            service = try MenuService { [weak self] id, command in
                guard let self else { throw DisplayIssue("The menu app is closing.") }
                try self.processSession(id, command)
            }
        } catch {
            NSLog("Unable to offer HDR calibration: %@", error.localizedDescription)
        }
        // A mode switch does not always change the desktop dimensions.
        let poll = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.detectChanges() }
        }
        poll.tolerance = 0.35
        RunLoop.main.add(poll, forMode: .common)
        rangeMonitor = poll
        refreshDisplays()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let url = urls.first { importCorrection(url) }
    }

    func applicationWillTerminate(_ notification: Notification) {
        terminating = true
        service?.stop()
        rangeMonitor?.invalidate()
        fullscreenMonitor?.invalidate()
        for overlay in overlays.values { overlay.close() }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        detectChanges()
    }

    private func renderMenu() {
        guard let statusItem else { return }
        let connected = displays
        let selected = selectedDisplay
        let key = selected?.key ?? ""
        let range = ranges[key] ?? .unknown
        let busy = session?.key == key
        let editable = selected != nil && !locked(key)
        let enabled = overlays[key] != nil
        let file = range != .unknown ? choices[key]?.selectedFile : nil
        let menu = statusItem.menu ?? NSMenu()
        menu.removeAllItems()
        menu.autoenablesItems = false
        menu.delegate = self
        let displayItem = NSMenuItem(title: selected?.label ?? "No display connected",
                                     action: nil, keyEquivalent: "")
        let displayMenu = NSMenu()
        for display in connected {
            let item = command("\(display.label) · \(display.range.rawValue)", #selector(selectDisplay(_:)))
            item.representedObject = display.key
            item.state = display.key == key ? .on : .off
            displayMenu.addItem(item)
        }
        if !connected.isEmpty { displayItem.submenu = displayMenu }
        menu.addItem(displayItem)

        let line = busy ? "Calibration in progress" : (enabled ? "Correction on" : "Correction off")
        let summary = range == .unknown ? "Checking display mode…" : "\(range.rawValue) · \(line)"
        let status = NSMenuItem(title: summary, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        if !busy, let name = file?.name {
            let shown = name.count > 56 ? String(name.prefix(53)) + "…" : name
            let item = NSMenuItem(title: shown, action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.toolTip = name
            menu.addItem(item)
        }
        if let error = errors[key] {
            let item = command("Show Correction Error…", #selector(showCorrectionError))
            item.toolTip = error
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let choose = command("Choose ICC Profile…", #selector(chooseProfile), shortcut: range == .sdr ? "o" : "")
        choose.isEnabled = editable && range == .sdr
        menu.addItem(choose)
        let hdr = command("Choose HDR Correction…", #selector(chooseHDRCorrection), shortcut: range == .hdr ? "o" : "")
        hdr.isEnabled = editable && range == .hdr && selected?.mirrored == false
        menu.addItem(hdr)
        menu.addItem(.separator())
        let title = enabled ? "Turn Correction Off" : "Turn Correction On"
        let toggle = command(preparing[key] == nil ? title : "Preparing Correction…", #selector(toggleCorrection))
        toggle.isEnabled = editable && file != nil && !(range == .hdr && selected?.mirrored == true)
        menu.addItem(toggle)
        if range == .hdr, file != nil, !busy {
            let reveal = command("Show in Folder", #selector(revealFile))
            reveal.isEnabled = editable
            menu.addItem(reveal)
        }
        if overlays.count > 1 {
            let stop = command("Turn All Corrections Off", #selector(turnAllOff))
            stop.isEnabled = preparing.isEmpty && session == nil
            menu.addItem(stop)
        }
        menu.addItem(.separator())
        menu.addItem(command("Quit \(appName)", #selector(quit), shortcut: "q"))
        let symbol = overlays.isEmpty ? "circle.lefthalf.filled" : "circle.fill"
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: appName)
        statusItem.button?.toolTip = "\(appName) · \(summary)"
        if statusItem.menu == nil { statusItem.menu = menu }
        monitorFullscreenWindows(on: connected)
    }

    private func command(_ title: String, _ action: Selector, shortcut: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: shortcut)
        item.target = self
        return item
    }

    @objc private func selectDisplay(_ item: NSMenuItem) {
        guard let key = item.representedObject as? String else { return }
        displayKey = key
        defaults.set(key, forKey: selectedKey)
        renderMenu()
    }

    @objc private func revealFile() {
        guard let display = selectedDisplay, var choice = choices[display.key] else { return }
        do { NSWorkspace.shared.activateFileViewerSelecting([try choice.resolve()]) }
        catch { showAlert(error.localizedDescription) }
    }

    @objc private func chooseProfile() { chooseCorrectionFile(.icc) }
    @objc private func chooseHDRCorrection() { chooseCorrectionFile(.hdrShapedLUT) }

    private func chooseCorrectionFile(_ mode: CorrectionMode) {
        guard let display = selectedDisplay, !locked(display.key),
              display.range == (mode == .icc ? .sdr : .hdr) else { return }
        let panel = NSOpenPanel()
        let title = mode == .icc ? "Choose an ICC Profile" : "Choose an HDR Correction"
        panel.title = "\(title) for \(display.label)"
        panel.prompt = "Apply"
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = mode.fileExtensions.compactMap {
            UTType(filenameExtension: $0, conformingTo: mode == .hdrShapedLUT ? .package : .data)
        }
        if mode == .hdrShapedLUT {
            let root = CalibrationLink.sessions.appendingPathComponent(display.key)
            if FileManager.default.fileExists(atPath: root.path) { panel.directoryURL = root }
        }
        NSApplication.shared.activate()
        panel.begin { [weak self] result in
            if result == .OK, let url = panel.url { self?.importCorrection(url, key: display.key) }
        }
    }

    private func importCorrection(_ url: URL, key: String? = nil) {
        detectChanges()
        guard let display = key.map({ id in displays.first(where: { $0.key == id }) }) ?? selectedDisplay else {
            showAlert("Connect the selected display before applying its correction.")
            return
        }
        guard !locked(display.key) else {
            showAlert("Wait for display setup or calibration to finish before changing its correction.")
            return
        }
        do {
            let expected: CorrectionMode = display.range == .hdr ? .hdrShapedLUT : .icc
            guard display.range != .unknown, CorrectionMode(url: url) == expected else {
                throw CorrectionError.unsupportedCorrectionFile
            }
            var choice = choices[display.key] ?? DisplayCorrection()
            choice.select(display.range)
            choice.selectedFile = try CorrectionFile(url: url)
            choice.enabled = true
            activate(choice, on: display, interactive: true)
        } catch { showAlert(error.localizedDescription) }
    }

    @objc private func toggleCorrection() {
        detectChanges()
        guard let d = selectedDisplay, !locked(d.key), var choice = choices[d.key] else { return }
        if let overlay = overlays.removeValue(forKey: d.key) {
            overlay.close()
            choice.enabled = false
            choices[d.key] = choice
            errors.removeValue(forKey: d.key)
            saveChoices()
            renderMenu()
            return
        }
        choice.enabled = true
        activate(choice, on: d, interactive: true)
    }

    @objc private func turnAllOff() {
        guard preparing.isEmpty, session == nil else { return }
        for (key, overlay) in overlays { overlay.close(); choices[key]?.enabled = false }
        overlays.removeAll()
        saveChoices()
        renderMenu()
    }


    private func activate(_ selection: DisplayCorrection, on d: Display, interactive: Bool) {
        let key = d.key
        guard !locked(key), d.range != .unknown else { return }
        let task = UUID()
        preparing[key] = task
        renderMenu()
        Task { @MainActor [weak self] in
            guard let self else { return }
            var choice = selection
            defer {
                if preparing[key] == task { preparing[key] = nil }
                renderMenu()
            }
            @MainActor func connected() -> Display? {
                guard preparing[key] == task, session?.key != key else { return nil }
                return displays.first { $0.key == key && $0.id == d.id && $0.range == d.range }
            }
            do {
                guard connected() != nil else { return }
                let url = try choice.resolve()
                let isHDR = d.range == .hdr
                guard choice.mode == (isHDR ? .hdrShapedLUT : .icc) else {
                    throw CorrectionError.unsupportedCorrectionFile
                }
                let profile: ColorSyncProfile?
                let calibration: SystemCalibrationProfile
                var hdr: HDRCorrection?
                if isHDR {
                    guard !d.mirrored else { throw DisplayIssue("Turn off mirroring before applying HDR correction.") }
                    let correction = try HDRCorrection(from: url, mode: .hdrShapedLUT, displayKey: key)
                    guard correction.usesDisplayP3Profile else { throw CorrectionError.invalidHDRPresetSettings }
                    profile = nil
                    hdr = correction
                    calibration = try .hdrDisplayP3()
                } else {
                    let icc = try CorrectionTable.readDisplayProfile(at: url)
                    profile = icc
                    calibration = try SystemCalibrationProfile(source: icc)
                }
                let name = d.label
                let ready = try await calibration.activate(displayID: d.id, uuid: d.uuid, displayName: name) { change in
                    guard connected() != nil else { return false }
                    return self.confirmSystemProfileChange(change, display: name,
                                    usesLinearRamp: calibration.usesLinearRamp, isHDR: isHDR) && connected() != nil
                }
                guard let target = connected() else { return }
                guard ready else {
                    if !interactive { choices[key]?.enabled = false; saveChoices() }
                    return
                }
                if let hdr {
                    try apply(hdr.tables, to: target, dither: hdr.dither)
                } else if let profile {
                    try apply([try CorrectionTable(profile: profile, displayID: target.id)], to: target)
                }
                choices[key] = choice
                errors[key] = nil
                saveChoices()
            } catch {
                guard connected() != nil else { return }
                if !interactive || !(currentProfileMatches(d)) {
                    overlays.removeValue(forKey: key)?.close()
                    choices[key]?.enabled = false
                    saveChoices()
                }
                errors[key] = error.localizedDescription
                if interactive { showAlert(error.localizedDescription) }
            }
        }
    }

    private func currentProfileMatches(_ d: Display) -> Bool {
        do {
            if d.range == .hdr {
                return try SystemCalibrationProfile.hdrDisplayP3().isActive(displayID: d.id)
            }
            guard var choice = choices[d.key], choice.mode == .icc else { return false }
            let profile = try CorrectionTable.readDisplayProfile(at: choice.resolve())
            return try SystemCalibrationProfile(source: profile).isActive(displayID: d.id)
        } catch { return false }
    }

    private func confirmSystemProfileChange(_ change: SystemCalibrationProfile.Change, display name: String,
                                            usesLinearRamp: Bool, isHDR: Bool = false) -> Bool {
        let alert = NSAlert()
        let profileName = isHDR ? "HDR Display P3" : "Display P3"
        let article = isHDR ? "an" : "a"
        let standardRamp = usesLinearRamp
            ? "This ICC has no GPU calibration curves. The profile will load a linear (1.0) GPU gamma ramp."
            : "The profile will load the imported RGB calibration curves."
        let ramp = isHDR ? "The HDR preset uses a linear (1.0) GPU gamma ramp." : standardRamp
        switch change {
        case .create:
            alert.messageText = "Create a System Calibration Profile?"
            alert.informativeText = "Create and select \(article) \(profileName) profile in macOS for \(name).\n\n\(ramp)"
            alert.addButton(withTitle: "Create and Apply")
        case .replace:
            alert.messageText = "Update the System Calibration Profile?"
            alert.informativeText = "Replace the saved calibration profile for \(name) with \(profileName) and select it in macOS.\n\n\(ramp)"
            alert.addButton(withTitle: "Update and Apply")
        case .select:
            alert.messageText = "Switch the System Calibration Profile?"
            alert.informativeText = "Select the saved \(profileName) calibration profile for \(name) in macOS."
            alert.addButton(withTitle: "Switch and Apply")
        }
        alert.addButton(withTitle: "Cancel")
        NSApplication.shared.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func apply(_ tables: [CorrectionTable], to display: Display, dither: HDRDither? = nil) throws {
        let next = try CompositorOverlay(screen: display.screen, tables: tables, dither: dither)
        present(next, on: display)
    }

    private func present(_ next: CompositorOverlay, on display: Display) {
        // Order both operations in one transaction so two corrections never stack.
        CATransaction.begin()
        overlays[display.key]?.close()
        next.orderFrontRegardless()
        overlays[display.key] = next
        CATransaction.commit()
    }

    @objc private func updateFullscreenMonitoring(_: Notification?) {
        monitorFullscreenWindows(on: displays)
    }

    private func monitorFullscreenWindows(on connected: [Display]) {
        let browsers = Set(Self.fullscreenRefreshBrowsers.flatMap { bundleID in
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier)
        })
        guard !overlays.isEmpty, !browsers.isEmpty else {
            fullscreenMonitor?.invalidate()
            fullscreenMonitor = nil
            for overlay in overlays.values { overlay.setFullscreenRefresh(false) }
            return
        }

        if fullscreenMonitor == nil {
            // A window can enter fullscreen in the current Space, without an app or Space change notification.
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateFullscreenMonitoring(nil)
                }
            }
            timer.tolerance = 0.25
            RunLoop.main.add(timer, forMode: .common)
            fullscreenMonitor = timer
        }
        refreshFullscreenOverlays(for: browsers, on: connected)
    }

    private func refreshFullscreenOverlays(for browsers: Set<pid_t>, on connected: [Display]) {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return }
        let pid = ProcessInfo.processInfo.processIdentifier
        let frames = windows.compactMap { window -> (owner: pid_t, frame: CGRect)? in
            guard let owner = window[kCGWindowOwnerPID as String] as? pid_t, owner != pid,
                  let level = window[kCGWindowLayer as String] as? Int, (0..<NSWindow.Level.statusBar.rawValue).contains(level),
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let info = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: info) else { return nil }
            return (owner, frame)
        }
        for display in connected {
            guard let overlay = overlays[display.key] else { continue }
            let bounds = CGDisplayBounds(display.id).insetBy(dx: 1, dy: 1)
            let fullscreenWindow = frames.first { $0.frame.contains(bounds) }
            overlay.setFullscreenRefresh(fullscreenWindow.map { browsers.contains($0.owner) } ?? false)
        }
    }


    private func detectChanges() {
        let connected = displays
        let keys = Set(connected.map(\.key))
        let changed = connected.filter { displayIDs[$0.key] != $0.id || ranges[$0.key] != $0.range }
        let stale = Set(ranges.keys).subtracting(keys)
        guard !changed.isEmpty || !stale.isEmpty else { return }
        // Suspend first. Do not display the previous mode's transform while
        // ColorSync and the display driver converge on the new configuration.
        for key in stale.union(changed.map(\.key)) {
            preparing[key] = nil
            overlays.removeValue(forKey: key)?.close()
            if session?.key == key { session = nil }
            ranges[key] = keys.contains(key) ? .unknown : nil
            displayIDs[key] = nil
        }
        renderMenu()
        scheduleRefresh()
    }

    @objc private func scheduleRefresh(_ notification: Notification? = nil) {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            self.refreshDisplays()
        }
    }

    private func refreshDisplays() {
        guard !terminating else { return }
        let connected = displays
        let keys = Set(connected.map(\.key))
        for key in Set(ranges.keys).subtracting(keys) {
            overlays.removeValue(forKey: key)?.close()
            preparing[key] = nil
            displayIDs[key] = nil
            ranges[key] = nil
            if session?.key == key { session = nil }
        }
        for d in connected {
            let key = d.key
            let changed = ranges[key] != d.range || displayIDs[key] != d.id
            ranges[key] = d.range
            displayIDs[key] = d.id
            if changed {
                preparing[key] = nil
                overlays.removeValue(forKey: key)?.close()
                if session?.key == key { session = nil }
                errors[key] = nil
            }
            guard d.range != .unknown else { continue }
            if session?.key == key {
                if d.mirrored || (session?.preview != nil && !currentProfileMatches(d)) {
                    overlays.removeValue(forKey: key)?.close()
                    session = nil
                } else { continue }
            }
            guard preparing[key] == nil else { continue }
            var choice = choices[key] ?? DisplayCorrection()
            choice.select(d.range)
            if choices[key] != nil { choices[key] = choice }
            if d.range == .hdr && d.mirrored {
                overlays.removeValue(forKey: key)?.close()
                continue
            }
            if choice.enabled, choice.selectedFile != nil {
                if let overlay = overlays[key], overlay.frame.equalTo(d.screen.frame), currentProfileMatches(d) { continue }
                overlays.removeValue(forKey: key)?.close()
                activate(choice, on: d, interactive: false)
            }
        }
        saveChoices()
        renderMenu()
    }

    private func processSession(_ token: UUID, _ command: CalibrationCommand) throws {
        guard !terminating else { throw DisplayIssue("The menu app is closing.") }
        switch command {
        case .start(let key, let filterLevel):
            guard filterLevel == DesktopLayers.correction.rawValue else {
                throw DisplayIssue("The two apps use different window levels. Install both from the same build.")
            }
            if preparing[key] != nil { throw DisplayIssue(CalibrationLink.preparing) }
            guard session == nil, !locked(key), ranges[key] == .hdr,
                  displays.contains(where: { $0.key == key && $0.range == .hdr && !$0.mirrored }) else {
                throw DisplayIssue("Select an available HDR display and wait for any other setup to finish.")
            }
            session = (token, key, nil)
            overlays.removeValue(forKey: key)?.close()
            errors[key] = nil
        case .cancel:
            guard session?.id == token, let key = session?.key else { return }
            session = nil
            overlays.removeValue(forKey: key)?.close()
            refreshDisplays()
            return
        case .preview(let path), .commit(let path):
            let permanent: Bool
            if case .commit = command { permanent = true } else { permanent = false }
            guard let lease = session, lease.id == token, ranges[lease.key] == .hdr,
                  let display = displays.first(where: { $0.key == lease.key && $0.range == .hdr && !$0.mirrored }),
                  try SystemCalibrationProfile.hdrDisplayP3().isActive(displayID: display.id) else {
                throw DisplayIssue("The display, HDR profile or calibration session changed. Check the display and retry.")
            }
            let url = try CalibrationLink.localPackage(path, display: lease.key)
            if permanent {
                guard url.lastPathComponent == lease.preview, url.deletingLastPathComponent().lastPathComponent.hasPrefix("Session ") else {
                    throw DisplayIssue("Verify the final correction before saving it.")
                }
            }
            let correction = try HDRCorrection(from: url, mode: .hdrShapedLUT, displayKey: lease.key, temporary: !permanent)
            guard correction.usesDisplayP3Profile else { throw CorrectionError.invalidHDRPresetSettings }
            let file = permanent ? try CorrectionFile(url: url) : nil
            try apply(correction.tables, to: display, dither: correction.dither)
            if let file {
                var choice = choices[lease.key] ?? DisplayCorrection()
                choice.select(.hdr)
                choice.selectedFile = file
                choice.enabled = true
                choices[lease.key] = choice
                session = nil
                saveChoices()
            } else { session?.preview = url.lastPathComponent }
        }
        renderMenu()
    }

    private func saveChoices() {
        if let data = try? PropertyListEncoder().encode(choices) { defaults.set(data, forKey: correctionsKey) }
    }

    @objc private func showCorrectionError() {
        if let key = selectedDisplay?.key, let error = errors[key] { showAlert(error) }
    }

    private func showAlert(_ message: String) {
        let alert = NSAlert()
        alert.messageText = appName
        alert.informativeText = message
        alert.alertStyle = .warning
        NSApplication.shared.activate()
        alert.runModal()
    }

    @objc private func quit() { NSApplication.shared.terminate(nil) }
}
