import AppKit
import ObjectiveC
import QuartzCore

@MainActor
final class CompositorOverlay: NSWindow {
    private static let refreshAnimationKey = "refreshBackdrop"
    private let backdrop: CALayer

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(screen: NSScreen, table: CorrectionTable) throws {
        backdrop = try Self.makeBackdrop(image: table.image)
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)

        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = NSColor(white: 0, alpha: 0.001)
        hasShadow = false
        ignoresMouseEvents = true
        animationBehavior = .none
        colorSpace = NSColorSpace(cgColorSpace: table.colorSpace)
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .stationary, .ignoresCycle]
        setFrame(screen.frame, display: false)

        let host = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
        host.wantsLayer = true
        host.layerUsesCoreImageFilters = false
        backdrop.frame = host.bounds
        backdrop.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        host.layer?.addSublayer(backdrop)
        contentView = host

        // Recreate this window’s layer hosting with the backdrop already in its tree.
        // Each option is local to the overlay window.
        let hosting = NSSelectorFromString("setCanHostLayersInWindowServer:")
        guard responds(to: hosting) else { throw CorrectionError.unavailableCompositor }
        if responds(to: NSSelectorFromString("setShouldAutoFlattenLayerTree:")) {
            setValue(false, forKey: "shouldAutoFlattenLayerTree")
        }
        setValue(false, forKey: "canHostLayersInWindowServer")
        setValue(true, forKey: "canHostLayersInWindowServer")
    }

    func setFullscreenRefresh(_ enabled: Bool) {
        let key = Self.refreshAnimationKey
        let isRefreshing = backdrop.animation(forKey: key) != nil
        guard enabled != isRefreshing else { return }
        if !enabled {
            backdrop.removeAnimation(forKey: key)
            return
        }

        // WindowServer can miss updates from a fullscreen video surface behind the backdrop.
        // One Float step keeps WindowServer refreshing the backdrop without a visible fade.
        let refresh = CABasicAnimation(keyPath: "opacity")
        refresh.fromValue = NSNumber(value: Float(1).nextDown)
        refresh.toValue = NSNumber(value: Float(1))
        refresh.duration = 1
        refresh.autoreverses = true
        refresh.repeatCount = .infinity
        backdrop.add(refresh, forKey: key)
    }

    private static func makeBackdrop(image: CGImage) throws -> CALayer {
        guard let filterClass = NSClassFromString("CAFilter"),
              let backdropClass = NSClassFromString("CABackdropLayer") else {
            throw CorrectionError.unavailableCompositor
        }

        let filterFactory = NSSelectorFromString("filterWithType:")
        let layerFactory = NSSelectorFromString("layer")
        guard let filterMethod = class_getClassMethod(filterClass, filterFactory),
              let layerMethod = class_getClassMethod(backdropClass, layerFactory) else {
            throw CorrectionError.unavailableCompositor
        }

        typealias FilterFactory = @convention(c) (AnyObject, Selector, NSString) -> Unmanaged<AnyObject>?
        typealias LayerFactory = @convention(c) (AnyObject, Selector) -> Unmanaged<AnyObject>?
        let createFilter = unsafeBitCast(method_getImplementation(filterMethod), to: FilterFactory.self)
        let createLayer = unsafeBitCast(method_getImplementation(layerMethod), to: LayerFactory.self)

        guard let filter = createFilter(filterClass as AnyObject, filterFactory, "lut")?
                .takeUnretainedValue() as? NSObject,
              let backdrop = createLayer(backdropClass as AnyObject, layerFactory)?
                .takeUnretainedValue() as? CALayer,
              filter.responds(to: NSSelectorFromString("inputKeys")),
              let keys = filter.perform(NSSelectorFromString("inputKeys"))?.takeUnretainedValue() as? [String],
              keys.contains("inputColorMap"), keys.contains("inputScale"),
              backdrop.responds(to: NSSelectorFromString("setWindowServerAware:")) else {
            throw CorrectionError.unavailableCompositor
        }

        filter.setValue(image, forKey: "inputColorMap")
        filter.setValue(1, forKey: "inputScale")
        backdrop.setValue(true, forKey: "windowServerAware")
        if backdrop.responds(to: NSSelectorFromString("setAllowsSubstituteColor:")) {
            backdrop.setValue(true, forKey: "allowsSubstituteColor")
        }
        if backdrop.responds(to: NSSelectorFromString("setAllowsInPlaceFiltering:")) {
            backdrop.setValue(false, forKey: "allowsInPlaceFiltering")
        }
        if backdrop.responds(to: NSSelectorFromString("setScale:")) {
            backdrop.setValue(1.0, forKey: "scale")
        }
        backdrop.masksToBounds = true
        backdrop.filters = [filter]
        return backdrop
    }
}
