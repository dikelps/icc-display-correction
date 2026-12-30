import AppKit
import Darwin
import Metal
import QuartzCore

enum PatchError: Error {
    case metalUnavailable, commandFailed, invalidPatch, displayUnavailable, unexpectedPixel
    case invalidExposure
}

struct Patch {
    let rgb: SIMD3<Float>
    let area: Double

    init(_ rgb: SIMD3<Float>, area: Double) throws {
        guard rgb.x.isFinite, rgb.y.isFinite, rgb.z.isFinite,
              (0...50).contains(rgb.x), (0...50).contains(rgb.y), (0...50).contains(rgb.z),
              area.isFinite, (0.01...1).contains(area) else { throw PatchError.invalidPatch }
        self.rgb = rgb
        self.area = area
    }
}


struct PixelPatch {
    let width: Int
    let height: Int
    let left: Int
    let top: Int

    init(width: Int, height: Int, area: Double) {
        let scale = sqrt(area)
        self.width = max(1, Int((Double(width) * scale).rounded()))
        self.height = max(1, Int((Double(height) * scale).rounded()))
        left = (width - self.width) / 2
        top = (height - self.height) / 2
    }

    func frame(in screen: CGRect, pixelHeight: Int, backingScale: CGFloat) -> CGRect {
        let bottom = pixelHeight - top - height
        return CGRect(x: screen.minX + CGFloat(left) / backingScale,
                      y: screen.minY + CGFloat(bottom) / backingScale,
                      width: CGFloat(width) / backingScale,
                      height: CGFloat(height) / backingScale)
    }
}

final class DrawPatch {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw PatchError.metalUnavailable
        }
        self.device = device
        self.queue = queue
        let source = """
        #include <metal_stdlib>
        using namespace metal;

        vertex float4 patch_vertex(uint vertexID [[vertex_id]]) {
            const float2 triangle[] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
            return float4(triangle[vertexID], 0, 1);
        }

        fragment half4 patch_color(constant float4 &rgb [[buffer(0)]]) {
            return half4(rgb);
        }
        """
        let library = try device.makeLibrary(source: source, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "patch_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: "patch_color")
        descriptor.colorAttachments[0].pixelFormat = .rgba16Float
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    func draw(_ patch: Patch, into texture: MTLTexture, fillsDrawable: Bool = false,
              present drawable: CAMetalDrawable? = nil) throws {
        let pass = MTLRenderPassDescriptor()
        let attachment = pass.colorAttachments[0]!
        attachment.texture = texture
        attachment.loadAction = .clear
        attachment.storeAction = .store
        attachment.clearColor = MTLClearColorMake(0, 0, 0, 1)
        guard let commands = queue.makeCommandBuffer(), let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else {
            throw PatchError.commandFailed
        }
        let bounds = PixelPatch(width: texture.width, height: texture.height,
                                area: fillsDrawable ? 1 : patch.area)
        encoder.setViewport(MTLViewport(originX: Double(bounds.left), originY: Double(bounds.top),
                                        width: Double(bounds.width), height: Double(bounds.height),
                                        znear: 0, zfar: 1))
        encoder.setScissorRect(MTLScissorRect(x: bounds.left, y: bounds.top,
                                              width: bounds.width, height: bounds.height))
        encoder.setRenderPipelineState(pipeline)
        var rgba = SIMD4<Float>(patch.rgb.x, patch.rgb.y, patch.rgb.z, 1)
        encoder.setFragmentBytes(&rgba, length: MemoryLayout.size(ofValue: rgba), index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        if let drawable { commands.present(drawable) }
        commands.commit()
        commands.waitUntilCompleted()
        if let error = commands.error { throw error }
        guard commands.status == .completed else { throw PatchError.commandFailed }
    }

    func verifyOffscreen() throws {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 80, height: 60, mipmapped: false)
        descriptor.usage = [.renderTarget]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw PatchError.metalUnavailable }
        let rgb = SIMD3<Float>(0.0039, 1.25, 2.5)
        try draw(Patch(rgb, area: 0.25), into: texture)
        func sample(x: Int, y: Int) -> [Float16] {
            var pixel = [Float16](repeating: 0, count: 4)
            pixel.withUnsafeMutableBytes { bytes in
                texture.getBytes(bytes.baseAddress!, bytesPerRow: bytes.count, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
            }
            return pixel
        }
        let expected = [Float16(rgb.x), Float16(rgb.y), Float16(rgb.z), 1]
        guard sample(x: 40, y: 30) == expected,
              sample(x: 20, y: 15) == expected,
              sample(x: 19, y: 15) == [0, 0, 0, 1],
              sample(x: 60, y: 45) == [0, 0, 0, 1] else { throw PatchError.unexpectedPixel }
        try draw(Patch(rgb, area: 0.25), into: texture, fillsDrawable: true)
        guard sample(x: 0, y: 0) == expected,
              sample(x: 40, y: 30) == expected,
              sample(x: 79, y: 59) == expected else { throw PatchError.unexpectedPixel }
        print("Metal readback matched the shadow and HDR values in both window modes.")
    }
}

@main
struct DesktopPatch {
    @MainActor private static func selected() throws -> (NSScreen, CGDirectDisplayID, CFUUID) {
        let label = ProcessInfo.processInfo.environment["CALIBRATE_DISPLAY"]
        let candidates = NSScreen.screens.compactMap { screen -> (NSScreen, CGDirectDisplayID, CFUUID)? in
            guard let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  let uuid = CGDisplayCreateUUIDFromDisplayID(n.uint32Value)?.takeRetainedValue() else { return nil }
            let key = CFUUIDCreateString(nil, uuid) as String
            if let label, label == screen.localizedName || label == key {
                return (screen, n.uint32Value, uuid)
            }
            return nil
        }
        guard candidates.count == 1, let one = candidates.first else { throw PatchError.displayUnavailable }
        return one
    }

    @MainActor private static func inspect(prepare: Bool) async throws {
        let (screen, id, uuid) = try selected()
        let profile = try SystemCalibrationProfile.hdrDisplayP3()
        let range = Display(screen: screen)?.range ?? .unknown
        if prepare && range != .hdr { throw PatchError.displayUnavailable }
        if prepare && !profile.isActive(displayID: id) {
            let applied = try await profile.activate(displayID: id, uuid: uuid,
                                                     displayName: screen.localizedName,
                                                     confirmSelection: true) { change in
                let alert = NSAlert()
                alert.messageText = "Use HDR Display P3 for \(screen.localizedName)?"
                alert.informativeText = "Measurement requires the app’s HDR Display P3 profile with a linear GPU gamma ramp. It will remain selected after calibration."
                alert.addButton(withTitle: change == .select ? "Select" : "Install and Select")
                alert.addButton(withTitle: "Cancel")
                return alert.runModal() == .alertFirstButtonReturn
            }
            guard applied else { throw PatchError.displayUnavailable }
        }
        guard let first = NSScreen.screens.first else { throw PatchError.displayUnavailable }
        let state: [String: Any] = [
            "display": screen.localizedName,
            "uuid": CFUUIDCreateString(nil, uuid) as String,
            "default": first == screen,
            "profile": profile.isActive(displayID: id),
            "range": range.rawValue,
            "pixels": [Int(screen.frame.width * screen.backingScaleFactor),
                       Int(screen.frame.height * screen.backingScaleFactor)],
            "headroom": screen.maximumPotentialExtendedDynamicRangeColorComponentValue,
            "mirrored": CGDisplayIsInMirrorSet(id) != 0
        ]
        print(String(decoding: try JSONSerialization.data(withJSONObject: state), as: UTF8.self))
    }

    @MainActor static func main() async {
        do {
            let options = Array(CommandLine.arguments.dropFirst())
            if options.count == 2, options[0] == "--active-preset" {
                // A filename alone is ambiguous after copying a session folder.
                // Resolve the bookmark without showing UI or mounting a volume.
                let bookmark = FileHandle.standardInput.readDataToEndOfFile()
                guard !bookmark.isEmpty else { exit(1) }
                var stale = false
                let active = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                     relativeTo: nil, bookmarkDataIsStale: &stale)
                func location(_ url: URL) -> String {
                    url.resolvingSymlinksInPath().standardizedFileURL.path
                }
                let app = location(URL(fileURLWithPath: options[1]))
                let running = NSRunningApplication.runningApplications(withBundleIdentifier: "local.icc-display-correction")
                guard active.isFileURL,
                      running.contains(where: { $0.bundleURL.map(location) == app && !$0.isTerminated })
                else { exit(1) }
                FileHandle.standardOutput.write(Data(location(active).utf8))
                return
            }
            if options == ["--list"] {
                for screen in NSScreen.screens {
                    guard let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                          let uuid = CGDisplayCreateUUIDFromDisplayID(n.uint32Value)?.takeRetainedValue() else { continue }
                    print("\(screen.localizedName)  \(CFUUIDCreateString(nil, uuid) as String)")
                }
                return
            }
            if options == ["--check"] || options == ["--prepare"] {
                try await inspect(prepare: options == ["--prepare"])
                return
            }
            let renderer = try DrawPatch()
            if options == ["--self-test"] {
                try renderer.verifyOffscreen()
                return
            }
            guard let mode = options.first, ["--display", "--untagged", "--pq"].contains(mode),
                  options.count == 1 || options.dropFirst().elementsEqual(["--full-screen"]) else {
                print("Usage: hdr-patch (--display | --untagged | --pq) [--full-screen]")
                print("       hdr-patch --self-test")
                exit(2)
            }
            try showPatches(renderer, untagged: mode == "--untagged", pq: mode == "--pq", fullScreen: options.count == 2)
        } catch {
            FileHandle.standardError.write(Data("Patch renderer stopped: \(error)\n".utf8))
            exit(1)
        }
    }

    @MainActor private static func showPatches(_ renderer: DrawPatch, untagged: Bool, pq: Bool,
                                               fullScreen: Bool) throws {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let (screen, id, _) = try selected()
        let calibration = try SystemCalibrationProfile.hdrDisplayP3()
        guard Display(screen: screen)?.range == .hdr, calibration.isActive(displayID: id)
        else { throw PatchError.displayUnavailable }

        let display = screen.frame
        let scale = screen.backingScaleFactor
        let pixelWidth = Int((display.width * scale).rounded())
        let pixelHeight = Int((display.height * scale).rounded())

        func patchFrame(area: Double) -> CGRect {
            if fullScreen { return display }
            let bounds = PixelPatch(width: pixelWidth, height: pixelHeight, area: area)
            return bounds.frame(in: display, pixelHeight: pixelHeight, backingScale: scale)
        }

        let initialFrame = patchFrame(area: 0.10)
        let window = NSWindow(contentRect: initialFrame, styleMask: .borderless,
                              backing: .buffered, defer: false, screen: screen)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        // Native drive measurements bypass the correction. Tagged verification goes through it.
        window.level = PatchProtection.level(raw: untagged)
        window.animationBehavior = .none
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.hasShadow = false
        window.backgroundColor = .black
        window.setFrame(initialFrame, display: false)

        let view = NSView(frame: CGRect(origin: .zero, size: initialFrame.size))
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.pixelFormat = .rgba16Float
        let space = pq ? CGColorSpace.itur_2100_PQ : CGColorSpace.extendedLinearDisplayP3
        layer.colorspace = untagged ? nil : CGColorSpace(name: space)
        if !untagged && layer.colorspace?.name != space { throw PatchError.invalidPatch }
        layer.frame = view.bounds
        layer.contentsScale = scale
        layer.drawableSize = CGSize(width: initialFrame.width * scale, height: initialFrame.height * scale)
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        if #available(macOS 26.0, *) {
            layer.preferredDynamicRange = .high
            layer.contentsHeadroom = screen.maximumPotentialExtendedDynamicRangeColorComponentValue
        } else {
            layer.wantsExtendedDynamicRangeContent = true
        }
        view.layer = layer
        view.wantsLayer = true
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.close() }
        let owners = NSRunningApplication.runningApplications(withBundleIdentifier: "local.icc-display-correction")
        let protection = PatchProtection(raw: untagged, screen: CGDisplayBounds(id),
                                         patch: window.windowNumber, appPIDs: Set(owners.map(\.processIdentifier)))

        var currentFrame = initialFrame
        func render(_ patch: Patch) throws {
            if pq && patch.rgb.max() > 1 { throw PatchError.invalidPatch }
            let frame = patchFrame(area: patch.area)
            if frame != currentFrame {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                window.setFrame(frame, display: false)
                view.setFrameSize(frame.size)
                layer.frame = view.bounds
                layer.drawableSize = CGSize(width: frame.width * scale, height: frame.height * scale)
                CATransaction.commit()
                currentFrame = frame
            }

            guard let drawable = layer.nextDrawable(),
                  drawable.texture.width == Int(layer.drawableSize.width),
                  drawable.texture.height == Int(layer.drawableSize.height) else {
                throw PatchError.commandFailed
            }
            try renderer.draw(patch, into: drawable.texture, fillsDrawable: !fullScreen, present: drawable)
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }

        try render(Patch(.zero, area: 0.10))
        print("READY \(screen.maximumPotentialExtendedDynamicRangeColorComponentValue)")
        fflush(stdout)
        var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        var lastCommand = Date()
        var shown: String?
        var exposing = false
        var interrupted = false
        while Date().timeIntervalSince(lastCommand) < 75 {
            // Latch a transient covering window even if it disappears before
            // the colorimeter finishes integrating. Poll only while measuring.
            if exposing && !interrupted { interrupted = try !protection.clear() }
            if Darwin.poll(&input, 1, 0) > 0 {
                guard let line = readLine(), line != "quit" else { return }
                let fields = line.split(separator: " ")
                guard screen.frame == display, screen.backingScaleFactor == scale,
                      CGDisplayIsOnline(id) != 0, CGDisplayBounds(id) == protection.screen,
                      Display(screen: screen)?.range == .hdr, CGDisplayIsInMirrorSet(id) == 0
                else { throw PatchError.displayUnavailable }
                lastCommand = Date()
                if fields.count == 2 {
                    let begin = fields[0] == "begin"
                    guard begin || fields[0] == "end", begin != exposing,
                          String(fields[1]) == shown else { throw PatchError.invalidExposure }
                    if begin { interrupted = try !protection.clear() }
                    exposing = begin && !interrupted
                    print("\(interrupted ? "BLOCKED" : "CLEAR") \(fields[1])")
                    fflush(stdout)
                    continue
                }
                guard !exposing else { throw PatchError.invalidExposure }
                guard fields.count == 5, let red = Float(fields[1]), let green = Float(fields[2]),
                      let blue = Float(fields[3]), let area = Double(fields[4]) else { throw PatchError.invalidPatch }
                try render(Patch(SIMD3(red, green, blue), area: area))
                shown = String(fields[0])
                print("PATCH \(fields[0]) \(screen.maximumExtendedDynamicRangeColorComponentValue)")
                fflush(stdout)
                lastCommand = Date()
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        }
    }
}
