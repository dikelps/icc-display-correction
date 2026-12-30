import AppKit
import QuartzCore
import CryptoKit

/// Optional output stage for a measured HDR preset. A stationary black-alpha
/// pattern distributes rounding errors spatially. The calibrated LUT includes
/// compensation for its mean attenuation. No frame clock or animation is used.
struct HDRDither {
    struct Settings: Decodable {
        let amplitude: Float
        let scale: Double
    }

    private let settings: Settings
    private let texture: CGImage

    init(settings: Settings, directory: URL, expectedDigest: String? = nil) throws {
        let file = directory.appendingPathComponent("Dither.r8")
        guard settings.amplitude.isFinite, (0...0.03).contains(settings.amplitude),
              settings.scale == 0.5 || settings.scale == 1,
              let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, values.fileSize == 64 * 64,
              let ranks = try? Data(contentsOf: file), ranks.count == 64 * 64 else {
            throw CorrectionError.invalidHDRDither
        }

        if let expectedDigest, SHA256.hash(data: ranks).map({ String(format: "%02x", $0) }).joined() != expectedDigest {
            throw CorrectionError.damagedHDRPreset
        }
        // The average attenuation is amplitude / 2 only for a balanced tile.
        var counts = [Int](repeating: 0, count: 256)
        for rank in ranks { counts[Int(rank)] += 1 }
        guard counts.allSatisfy({ $0 == 16 }) else { throw CorrectionError.invalidHDRDither }

        // Repeat a small texture on the GPU instead of allocating a screen-sized bitmap.
        let side = 512
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        for y in 0..<side {
            for x in 0..<side {
                pixels[(y * side + x) * 4 + 3] = ranks[(y % 64) * 64 + (x % 64)]
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(width: side, height: side, bitsPerComponent: 8,
                                  bitsPerPixel: 32, bytesPerRow: side * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false,
                                  intent: .defaultIntent) else { throw CorrectionError.unavailableImage }
        self.texture = image
        self.settings = settings
    }

    @MainActor
    func layer(in bounds: CGRect, backingScale: CGFloat) -> CALayer {
        let root = CALayer()
        root.frame = bounds
        root.masksToBounds = true
        let scale = backingScale * settings.scale
        let side = CGFloat(texture.width) / scale
        for y in 0..<Int(ceil(bounds.height / side)) {
            for x in 0..<Int(ceil(bounds.width / side)) {
                let tile = CALayer()
                tile.frame = CGRect(x: CGFloat(x) * side, y: CGFloat(y) * side, width: side, height: side)
                tile.contentsScale = scale
                tile.contents = texture
                tile.magnificationFilter = .nearest
                tile.minificationFilter = .nearest
                tile.opacity = settings.amplitude
                root.addSublayer(tile)
            }
        }
        return root
    }
}
