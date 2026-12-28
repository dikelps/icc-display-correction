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

private struct Display {
    let screen: NSScreen
    let id: CGDirectDisplayID
    let uuid: CFUUID?
    let key: String

    init?(screen: NSScreen) {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        self.screen = screen
        id = number.uint32Value
        uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue()
        if let uuid {
            key = CFUUIDCreateString(nil, uuid) as String
        } else {
            key = "display-\(id)"
        }
    }
}

private struct ProfileChoice: Codable {
    var bookmark: Data
    let name: String
    var enabled: Bool

    init(url: URL) throws {
        bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        name = url.lastPathComponent
        enabled = true
    }

    mutating func resolve() throws -> URL {
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: .withoutUI,
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        if stale {
            bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        return url
    }
}

@MainActor
private final class AppController: NSObject, NSApplicationDelegate {
    private let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
        ?? "3D LUT Display Correction"
    private let defaults = UserDefaults.standard
    private let profilesKey = "DisplayProfiles"
    private let selectedKey = "SelectedDisplay"
    private var statusItem: NSStatusItem?
    private var choices: [String: ProfileChoice] = [:]
    private var overlays: [String: CompositorOverlay] = [:]
    private var errors: [String: String] = [:]
    private var displayKey: String?
    private var preparingDisplayKey: String?
    private var refreshScheduled = false

    private var displays: [Display] { NSScreen.screens.compactMap(Display.init(screen:)) }

    private var selectedDisplay: Display? {
        let connected = displays
        return connected.first(where: { $0.key == displayKey }) ?? connected.first
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        if let data = defaults.data(forKey: profilesKey) {
            choices = (try? PropertyListDecoder().decode([String: ProfileChoice].self, from: data)) ?? [:]
        }
        displayKey = defaults.string(forKey: selectedKey)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        NotificationCenter.default.addObserver(self, selector: #selector(scheduleRefresh(_:)),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(scheduleRefresh(_:)),
                                                         name: NSWorkspace.screensDidWakeNotification, object: nil)
        let profileChanged = Notification.Name(kColorSyncDisplayDeviceProfilesNotification.takeUnretainedValue() as String)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(scheduleRefresh(_:)),
                                                            name: profileChanged, object: nil)
        refreshDisplays()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        importProfile(url)
    }

    func applicationWillTerminate(_ notification: Notification) {
        for overlay in overlays.values { overlay.close() }
    }

    private func renderMenu() {
        let connected = displays
        let selected = selectedDisplay
        let choice = selected.flatMap { choices[$0.key] }
        let enabled = selected.flatMap { overlays[$0.key] } != nil
        let menu = NSMenu()
        menu.autoenablesItems = false

        let displayItem = NSMenuItem(title: selected?.screen.localizedName ?? "No display connected",
                                     action: nil, keyEquivalent: "")
        let displayMenu = NSMenu()
        for display in connected {
            let item = command(display.screen.localizedName, #selector(selectDisplay(_:)))
            item.representedObject = display.key
            item.state = display.key == selected?.key ? .on : .off
            displayMenu.addItem(item)
        }
        if !connected.isEmpty { displayItem.submenu = displayMenu }
        menu.addItem(displayItem)

        if let choice {
            let shownName = choice.name.count > 56 ? String(choice.name.prefix(53)) + "…" : choice.name
            let item = NSMenuItem(title: shownName, action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.toolTip = choice.name
            menu.addItem(item)
        }
        if let key = selected?.key, let error = errors[key] {
            let item = command("Show Correction Error…", #selector(showCorrectionError))
            item.toolTip = error
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let choose = command("Choose ICC Profile…", #selector(chooseProfile), shortcut: "o")
        choose.isEnabled = selected != nil && preparingDisplayKey == nil
        menu.addItem(choose)
        let toggleTitle = enabled ? "Turn Correction Off" : "Turn Correction On"
        let isPreparingThisDisplay = preparingDisplayKey != nil && preparingDisplayKey == selected?.key
        let toggle = command(isPreparingThisDisplay ? "Preparing System Calibration…" : toggleTitle,
                             #selector(toggleCorrection))
        toggle.isEnabled = choice != nil && preparingDisplayKey == nil
        menu.addItem(toggle)
        if overlays.count > 1 {
            let turnAllOff = command("Turn All Corrections Off", #selector(turnAllOff))
            turnAllOff.isEnabled = preparingDisplayKey == nil
            menu.addItem(turnAllOff)
        }
        menu.addItem(.separator())
        menu.addItem(command("Quit \(appName)", #selector(quit), shortcut: "q"))

        let symbol = overlays.isEmpty ? "circle.lefthalf.filled" : "circle.fill"
        statusItem?.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: appName)
        statusItem?.button?.toolTip = "\(appName) is \(overlays.isEmpty ? "off" : "on")"
        statusItem?.menu = menu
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

    @objc private func chooseProfile() {
        guard preparingDisplayKey == nil, let display = selectedDisplay else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose an ICC Profile for \(display.screen.localizedName)"
        panel.prompt = "Apply"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "icc"), UTType(filenameExtension: "icm")].compactMap { $0 }
        NSApplication.shared.activate()
        panel.begin { [weak self] result in
            if result == .OK, let url = panel.url { self?.importProfile(url, displayKey: display.key) }
        }
    }

    private func importProfile(_ url: URL, displayKey: String? = nil) {
        guard preparingDisplayKey == nil else { return }
        let target = displayKey.flatMap { key in displays.first(where: { $0.key == key }) }
        guard let display = displayKey == nil ? selectedDisplay : target else {
            showAlert("Connect the selected display before applying its profile.")
            return
        }
        do {
            enableCorrection(try ProfileChoice(url: url), from: url, on: display)
        } catch {
            showAlert(error.localizedDescription)
        }
    }

    @objc private func toggleCorrection() {
        guard preparingDisplayKey == nil, let display = selectedDisplay,
              var choice = choices[display.key] else { return }
        if let overlay = overlays.removeValue(forKey: display.key) {
            overlay.close()
            choice.enabled = false
            choices[display.key] = choice
            saveChoices()
            renderMenu()
            return
        }
        do {
            let url = try choice.resolve()
            choice.enabled = true
            enableCorrection(choice, from: url, on: display)
        } catch {
            errors[display.key] = error.localizedDescription
            showAlert(error.localizedDescription)
            renderMenu()
        }
    }

    @objc private func turnAllOff() {
        guard preparingDisplayKey == nil else { return }
        for overlay in overlays.values { overlay.close() }
        overlays.removeAll()
        for key in Array(choices.keys) { choices[key]?.enabled = false }
        saveChoices()
        renderMenu()
    }

    private func enableCorrection(_ choice: ProfileChoice, from url: URL, on display: Display) {
        preparingDisplayKey = display.key
        renderMenu()
        Task { [weak self] in
            guard let self else { return }
            var refreshExisting = false
            defer {
                preparingDisplayKey = nil
                if refreshExisting { refreshDisplays() } else { renderMenu() }
            }

            do {
                let profile = try CorrectionTable.readDisplayProfile(at: url)
                if let uuid = display.uuid, let calibration = try SystemCalibrationProfile(source: profile) {
                    let name = display.screen.localizedName
                    guard try await calibration.activate(displayID: display.id, uuid: uuid, displayName: name,
                                                         confirmChange: { self.confirmSystemProfileChange($0, display: name) }) else {
                        return
                    }
                }

                guard let connected = displays.first(where: { $0.key == display.key && $0.id == display.id }) else {
                    throw CorrectionError.unavailableDisplayProfile
                }
                try apply(profile, to: connected)
                choices[display.key] = choice
                errors[display.key] = nil
                saveChoices()
            } catch {
                refreshExisting = overlays[display.key] != nil
                errors[display.key] = error.localizedDescription
                showAlert(error.localizedDescription)
            }
        }
    }

    private func confirmSystemProfileChange(_ replacing: Bool, display name: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = replacing ? "Update the System Calibration Profile?" : "Create a System Calibration Profile?"
        let action = replacing ? "replace its saved" : "save an"
        alert.informativeText = "\(appName) will \(action) sRGB profile with these RGB calibration curves and select it in macOS for \(name)."
        alert.addButton(withTitle: replacing ? "Update and Apply" : "Create and Apply")
        alert.addButton(withTitle: "Cancel")
        NSApplication.shared.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func apply(_ profile: ColorSyncProfile, to display: Display) throws {
        let table = try CorrectionTable(profile: profile, displayID: display.id)
        let next = try CompositorOverlay(screen: display.screen, table: table)
        // Order both operations in one transaction so two corrections never stack.
        CATransaction.begin()
        overlays[display.key]?.close()
        next.orderFrontRegardless()
        overlays[display.key] = next
        CATransaction.commit()
    }

    @objc private func scheduleRefresh(_ notification: Notification) {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            self.refreshDisplays()
        }
    }

    private func refreshDisplays() {
        let connected = displays
        let keys = Set(connected.map(\.key))
        for key in Array(overlays.keys) where !keys.contains(key) {
            overlays.removeValue(forKey: key)?.close()
        }
        for display in connected {
            guard display.key != preparingDisplayKey, var choice = choices[display.key], choice.enabled else { continue }
            do {
                let url = try choice.resolve()
                let profile = try CorrectionTable.readDisplayProfile(at: url)
                try apply(profile, to: display)
                choices[display.key] = choice
                errors[display.key] = nil
            } catch {
                overlays.removeValue(forKey: display.key)?.close()
                choice.enabled = false
                choices[display.key] = choice
                errors[display.key] = error.localizedDescription
            }
        }
        saveChoices()
        renderMenu()
    }

    private func saveChoices() {
        if let data = try? PropertyListEncoder().encode(choices) { defaults.set(data, forKey: profilesKey) }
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
