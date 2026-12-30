import AppKit

@main
struct PatchProtectionCheck {
    static func main() {
        typealias Window = [String: Any]
        let screen = CGRect(x: -1920, y: 160, width: 1920, height: 1080)
        let center = CGRect(x: -968, y: 694, width: 12, height: 12)
        let level = DesktopLayers.correction.rawValue
        let raw = PatchProtection(raw: true, screen: screen, patch: 1, appPIDs: [99])
        let corrected = PatchProtection(raw: false, screen: screen, patch: 1, appPIDs: [99])

        func window(_ id: Int, _ rect: CGRect, pid: Int = 10,
                    layer: Int = 100, alpha: Double = 1) -> Window {
            [kCGWindowNumber as String: NSNumber(value: id),
             kCGWindowOwnerPID as String: NSNumber(value: pid),
             kCGWindowAlpha as String: NSNumber(value: alpha),
             kCGWindowBounds as String: rect.dictionaryRepresentation,
             kCGWindowLayer as String: NSNumber(value: layer)]
        }
        let patch = window(1, screen.insetBy(dx: 600, dy: 300))
        let filter = window(2, screen, pid: 99, layer: level)
        let block = window(3, center)
        let away = window(4, center.offsetBy(dx: 250, dy: 50))
        precondition(PatchProtection.level(raw: true).rawValue > level)
        precondition(PatchProtection.level(raw: false).rawValue == level - 1)
        for menu in [NSWindow.Level.mainMenu, .statusBar, .popUpMenu] {
            precondition(PatchProtection.level(raw: false).rawValue > menu.rawValue)
        }
        for key in [CGWindowLevelKey.overlayWindow, .helpWindow, .draggingWindow] {
            precondition(PatchProtection.level(raw: false).rawValue > Int(CGWindowLevelForKey(key)))
        }
        precondition(PatchProtection.level(raw: true).rawValue < NSWindow.Level.screenSaver.rawValue)
        let menu = window(9, center, layer: NSWindow.Level.popUpMenu.rawValue)
        precondition(corrected.clear([filter, patch, menu]))
        precondition(raw.clear([patch, menu]))
        precondition(!corrected.clear([window(10, screen, pid: 99, layer: NSWindow.Level.statusBar.rawValue), patch]))
        precondition(raw.clear([patch, filter]))
        precondition(raw.clear([away, patch, block]))
        precondition(!raw.clear([filter, patch]))
        precondition(!raw.clear([block, patch]))
        precondition(corrected.clear([filter, patch, block]))
        precondition(corrected.clear([away, filter, patch]))
        precondition(corrected.clear([window(5, center, alpha: 0), filter, patch]))
        precondition(!corrected.clear([block, filter, patch]))
        precondition(!corrected.clear([filter, block, patch]))
        precondition(!corrected.clear([filter, filter, patch]))
        precondition(!corrected.clear([patch, filter]))
        precondition(!corrected.clear([filter]))
        precondition(!corrected.clear([filter, window(1, center)]))
        precondition(!corrected.clear([window(6, center, pid: 99, layer: level), patch]))
        precondition(!corrected.clear([window(7, screen, pid: 98, layer: level), patch]))
        precondition(!corrected.clear([window(8, screen, pid: 99, layer: level + 1), patch]))
        print("Patch layering and obstruction checks passed.")
    }
}
