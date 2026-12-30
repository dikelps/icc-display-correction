import AppKit
import Darwin

/// Reserve the last three desktop levels below the screen saver. Both kinds
/// of patches stay above menus, help tags and dragging windows. Only the
/// verification patch is transformed by the compositor.
enum DesktopLayers {
    static let measurement = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
    static let correction = NSWindow.Level(rawValue: measurement.rawValue - 1)
    static let verification = NSWindow.Level(rawValue: correction.rawValue - 1)
}

enum DesktopRange: String, Codable {
    case sdr = "SDR", hdr = "HDR", unknown = "Checking"

    // A movie can change EDR headroom without changing the desktop's HDR switch.
    // Treat internal EDR panels separately until a persistent mode is available.
    static func resolve(internalPanel: Bool, supportsHDR: Bool?, enabled: Bool?,
                        potential: CGFloat) -> Self {
        if internalPanel { return .sdr }
        if let enabled {
            if enabled && supportsHDR == false { return .unknown }
            return enabled ? .hdr : .sdr
        }
        if supportsHDR == false || (supportsHDR == nil && potential <= 1) { return .sdr }
        return .unknown
    }
}

private enum HDRModeQuery {
    typealias Query = @convention(c) (CGDirectDisplayID) -> UInt8
    // Both interfaces are optional and private. No linkage to private frameworks.
    private static let libraries = ["SkyLight", "CoreDisplay"].compactMap {
        dlopen("/System/Library/PrivateFrameworks/\($0).framework/\($0)", RTLD_LAZY | RTLD_LOCAL)
    }
    private static func find(_ names: [String]) -> Query? {
        for name in names {
            for library in libraries {
                if let address = dlsym(library, name) {
                    return unsafeBitCast(address, to: Query.self)
                }
            }
        }
        return nil
    }
    static let enabled = find(["SLSDisplayIsHDRModeEnabled", "CoreDisplay_Display_IsHDRModeEnabled", "CGSIsHDREnabled"])
    static let supports = find(["SLSDisplaySupportsHDRMode", "CoreDisplay_Display_SupportsHDRMode"])
}

struct Display {
    let screen: NSScreen
    let id: CGDirectDisplayID
    let uuid: CFUUID
    let key: String
    let range: DesktopRange

    @MainActor init?(screen: NSScreen) {
        guard let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(n.uint32Value)?.takeRetainedValue() else { return nil }
        let id = n.uint32Value
        self.screen = screen
        self.id = id
        self.uuid = uuid
        key = CFUUIDCreateString(nil, uuid) as String
        range = DesktopRange.resolve(internalPanel: CGDisplayIsBuiltin(id) != 0,
                                     supportsHDR: HDRModeQuery.supports.map { $0(id) != 0 },
                                     enabled: HDRModeQuery.enabled.map { $0(id) != 0 },
                                     potential: screen.maximumPotentialExtendedDynamicRangeColorComponentValue)
    }

    var mirrored: Bool { CGDisplayIsInMirrorSet(id) != 0 }
    @MainActor static var all: [Display] { NSScreen.screens.compactMap(Display.init(screen:)) }
    @MainActor var label: String {
        let name = screen.localizedName
        return NSScreen.screens.filter { $0.localizedName == name }.count > 1
            ? "\(name) (\(key.prefix(8)))" : name
    }
}

struct DisplayIssue: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
