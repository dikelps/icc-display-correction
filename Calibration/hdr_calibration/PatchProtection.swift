import AppKit

// Keep ordinary windows behind both kinds of patches. The tagged patch MUST
// remain below CompositorOverlay so the meter sees the LUT and dither.
struct PatchProtection {
    enum Failure: Error { case unavailableWindowList }
    static let filterLevel = DesktopLayers.correction.rawValue
    static func level(raw: Bool) -> NSWindow.Level {
        raw ? DesktopLayers.measurement : DesktopLayers.verification
    }

    let raw: Bool
    let screen: CGRect  // Quartz global coordinates, including secondary displays
    let patch: Int
    let appPIDs: Set<pid_t>

    // The front-to-back list contains bounds even without access to window
    // contents. Never read window titles, capture the desktop or hide other apps.
    func clear(_ windows: [[String: Any]]) -> Bool {
        let side = min(screen.width, screen.height) * 0.05
        let spot = CGRect(x: screen.midX - side/2, y: screen.midY - side/2, width: side, height: side)
        var foundFilter = false
        for w in windows {
            guard let number = w[kCGWindowNumber as String] as? Int,
                  let dict = w[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict) else { return false }
            if number == patch {
                return bounds.contains(spot) && (raw || foundFilter)
            }
            if !bounds.intersects(spot) || (w[kCGWindowAlpha as String] as? Double) == 0 { continue }
            // Accept exactly one matching desktop overlay, only on the
            // corrected path. An app dialog or a second filter is an obstruction.
            guard !raw, !foundFilter,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t, appPIDs.contains(pid),
                  (w[kCGWindowLayer as String] as? Int) == Self.filterLevel,
                  bounds.insetBy(dx: -1, dy: -1).contains(screen),
                  screen.insetBy(dx: -1, dy: -1).contains(bounds) else { return false }
            foundFilter = true
        }
        return false
    }

    func clear() throws -> Bool {
        // A long batch performs thousands of checks in a single command.
        try autoreleasepool {
            let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
            guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]
            else { throw Failure.unavailableWindowList }
            return clear(windows)
        }
    }
}
