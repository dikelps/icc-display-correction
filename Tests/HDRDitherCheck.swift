import AppKit
import CryptoKit

/// Offline check for the optional HDR output stage. Does not open a window.
@main
struct HDRDitherCheck {
    private static func reject(_ evaluate: () throws -> Void) {
        do {
            try evaluate()
            fatalError("Invalid HDR dither accepted")
        } catch CorrectionError.invalidHDRDither {
            return
        } catch {
            fatalError("Unexpected error: \(error)")
        }
    }

    @MainActor
    static func main() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let n = CorrectionTable.side
        let data = [UInt16](repeating: 0x3c00, count: 4 * n * n * n).withUnsafeBytes { Data($0) }
        for file in ["Shaper.rgba16f", "LUT.rgba16f"] {
            try data.write(to: folder.appendingPathComponent(file))
        }
        func load() throws -> HDRCorrection { try HDRCorrection(from: folder, mode: .hdrShapedLUT) }
        let json = folder.appendingPathComponent("Preset.json")
        let tile = folder.appendingPathComponent("Dither.r8")
        let plain = try load()
        precondition(!plain.usesDisplayP3Profile && plain.dither == nil)
        try Data(#"{"workingColorSpace":"displayP3"}"#.utf8).write(to: json)
        let legacy = try load()
        precondition(legacy.usesDisplayP3Profile && legacy.dither == nil)
        try Data(#"{"workingColorSpace":"displayP3","dither":{"amplitude":0.01,"scale":0.5}}"#.utf8).write(to: json)
        reject { _ = try load() }
        for size in [4095, 4096, 4097] {
            try Data(count: size).write(to: tile)
            reject { _ = try load() }
        }

        try Data((0..<4096).map { UInt8(truncatingIfNeeded: $0) }).write(to: tile)
        for bad in [HDRDither.Settings(amplitude: 0.04, scale: 1),
                    .init(amplitude: -0.1, scale: 1), .init(amplitude: .nan, scale: 1),
                    .init(amplitude: 0.01, scale: 0), .init(amplitude: 0.01, scale: 2)] {
            reject { _ = try HDRDither(settings: bad, directory: folder) }
        }
        let hdr = try load()
        precondition(hdr.usesDisplayP3Profile && hdr.tables.count == 2)
        guard let dither = hdr.dither else { fatalError("Dither missing") }
        let rect = CGRect(x: 0, y: 0, width: 3008, height: 1692)
        let layer = dither.layer(in: rect, backingScale: 2)
        let tiles = layer.sublayers ?? []
        precondition(tiles.count == 24 && layer.masksToBounds)
        precondition(tiles.allSatisfy { $0.animationKeys() == nil && $0.opacity == 0.01 })
        let cover = tiles.reduce(CGRect.null) { $0.union($1.frame) }
        precondition(cover.contains(rect))
        precondition(tiles.reduce(CGFloat.zero) { $0 + $1.bounds.width * $1.bounds.height } == cover.width * cover.height)
        let ref = tiles.first?.contents
        precondition(ref != nil && tiles.allSatisfy { $0.contents as AnyObject? === ref as AnyObject? })
        for density in [0.5, 1.0] {
            let pattern = try HDRDither(settings: .init(amplitude: 0.0075, scale: density), directory: folder)
            for backingScale in [CGFloat(1), CGFloat(2)] {
                let bounds = CGRect(x: 0, y: 0, width: 1921, height: 1081)
                let group = pattern.layer(in: bounds, backingScale: backingScale)
                let pieces = group.sublayers ?? []
                precondition(group.animationKeys() == nil && group.masksToBounds)
                let side = 512 / (backingScale * CGFloat(density))
                let columns = Int(ceil(bounds.width / side))
                precondition(pieces.count == columns * Int(ceil(bounds.height / side)))
                for (i, part) in pieces.enumerated() {
                    let expected = CGRect(x: CGFloat(i % columns) * side, y: CGFloat(i / columns) * side,
                                          width: side, height: side)
                    precondition(part.frame == expected && part.contentsScale == backingScale * CGFloat(density))
                    precondition(part.opacity == 0.0075 && part.animationKeys() == nil)
                    precondition(part.minificationFilter == .nearest && part.magnificationFilter == .nearest)
                }
            }
        }
        // Reject malformed dimensions before multiplying or reserving storage.
        func layout(_ first: Int, _ second: Int, _ domain: Double, _ factor: Double) throws {
            let fields: [String: Any] = ["shaperSide": first, "lutSide": second,
                                         "domain": domain, "lutInputScale": factor]
            let options: [String: Any] = ["workingColorSpace": "displayP3", "layout": fields]
            try JSONSerialization.data(withJSONObject: options).write(to: json)
        }
        for v in [(1,n,3.0,1.0), (n,-1,3,1), (n,Int.max,3,1), (129,n,3,1),
                  (n,n,0,1), (n,n,9,1), (n,n,3,0), (n,n,3,8)] {
            try layout(v.0,v.1,v.2,v.3)
            do {
                _ = try load()
                fatalError("Invalid preset layout accepted")
            } catch CorrectionError.invalidHDRPresetSettings {}
        }
        try layout(n,n+1,3,1)
        do { _ = try load(); fatalError("Wrong LUT size accepted") }
        catch CorrectionError.invalidHDRLUT {}
        try layout(n,n,3,2)
        do { _ = try load(); fatalError("Out-of-range shaper accepted") }
        catch CorrectionError.invalidHDRShaper {}
        let small = [UInt16](repeating: 0x3c00, count: 4*5*5*5).withUnsafeBytes {Data($0)}
        try small.write(to:folder.appendingPathComponent("LUT.rgba16f"))
        try layout(n,5,5.4375,0.8)
        let resized = try load()
        precondition(resized.tables.map(\.inputScale)==[1/5.4375,0.8])
        precondition(resized.tables.map{$0.image.width} == [65,5])
        let display = UUID().uuidString
        var meta = try JSONSerialization.jsonObject(with: Data(contentsOf: json)) as! [String: Any]
        func digest(_ bytes: Data) -> String {
            SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
        func save() throws { try JSONSerialization.data(withJSONObject: meta).write(to: json) }
        meta["formatVersion"] = 2
        meta["displayUUID"] = display
        meta["verified"] = false
        meta["hashes"] = ["Shaper.rgba16f": digest(data), "LUT.rgba16f": digest(small)]
        try save()
        do { _ = try load(); fatalError("Unverified preview accepted") }
        catch CorrectionError.unverifiedHDRPreset {}
        _ = try HDRCorrection(from: folder, mode: .hdrShapedLUT, displayKey: display, temporary: true)
        meta["verified"] = true
        meta["measured"] = ["consistent": false, "number": 24] as [String: Any]
        try save()
        do { _ = try load(); fatalError("Failed check accepted") }
        catch CorrectionError.unverifiedHDRPreset {}
        meta["measured"] = ["consistent": true, "number": 24] as [String: Any]
        try save()
        do {
            _ = try HDRCorrection(from: folder, mode: .hdrShapedLUT, displayKey: UUID().uuidString)
            fatalError("Wrong display accepted")
        } catch CorrectionError.wrongHDRDisplay {}
        _ = try HDRCorrection(from: folder, mode: .hdrShapedLUT, displayKey: display)
        var changed = small
        changed[0] = 1
        try changed.write(to: folder.appendingPathComponent("LUT.rgba16f"))
        do { _ = try load(); fatalError("Changed LUT accepted") }
        catch CorrectionError.damagedHDRPreset {}
        print("Passed legacy, verification, identity, checksum, layout, dither and texture checks.")
        for argument in CommandLine.arguments.dropFirst() {
            let input = URL(fileURLWithPath: argument, isDirectory: true)
            let preset = try HDRCorrection(from: input, mode: .hdrShapedLUT)
            precondition(preset.tables.count == 2)
            let descriptor = input.appendingPathComponent("Preset.json")
            var layout: [String: NSNumber]?
            if fm.fileExists(atPath: descriptor.path) {
                let data = try Data(contentsOf: descriptor)
                let settings = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                layout = settings?["layout"] as? [String: NSNumber]
            }
            precondition(preset.tables[0].inputScale == 1.0 / (layout?["domain"]?.doubleValue ?? 3))
            precondition(preset.tables[1].inputScale == (layout?["lutInputScale"]?.doubleValue ?? 1))
            for (table, key) in zip(preset.tables, ["shaperSide","lutSide"]) {
                let size = layout?[key]?.intValue ?? n
                precondition(table.image.width == size && table.image.height == size * size)
                precondition(table.image.bitmapInfo.contains(.floatComponents))
                precondition(table.colorSpace.name == CGColorSpace.extendedLinearDisplayP3)
            }
            print("Validated \(input.lastPathComponent) with \(preset.dither == nil ? "no" : "static") dithering.")
        }
    }
}
