// Planning, tiling and the photo pipeline. Expected values come from the arithmetic of the rules, the EXIF
// orientation spec and the input pixels themselves; model engines are tested only where this Mac has them.
import CoreGraphics
import ImageIO
@testable import NitidCore
import UniformTypeIdentifiers
import XCTest

final class PlanningTests: XCTestCase {
    func testPassesUseTheModelFirstThenFinishWithLanczos() {
        XCTAssertTrue(Capabilities.passes(target: 3, native: [4]) == ([4], 0.75))
        XCTAssertTrue(Capabilities.passes(target: 2, native: [4]) == ([4], 0.5))
        XCTAssertTrue(Capabilities.passes(target: 6, native: [4]) == ([4], 1.5))
        XCTAssertTrue(Capabilities.passes(target: 16, native: [4]) == ([4, 4], 1))
        XCTAssertTrue(Capabilities.passes(target: 8, native: [1.5, 2, 4]) == ([4, 2], 1))
        XCTAssertTrue(Capabilities.passes(target: 1.5, native: [1.5, 2, 4]) == ([1.5], 1))
        XCTAssertTrue(Capabilities.passes(target: 1, native: [4]) == ([], 1))
        XCTAssertTrue(Capabilities.passes(target: 4, native: []) == ([], 4))
    }

    func testTileOriginsCoverEverySideWithoutGaps() {
        XCTAssertEqual(Tiler.origins(length: 2400, tile: 1216, overlap: 32, align: 1), [0, 1184])
        XCTAssertEqual(Tiler.origins(length: 100, tile: 256, overlap: 16, align: 1), [0])
        // 0-480, 448-928, 522-1002: the last tile is pulled back onto the 2-pixel grid and padded one pixel.
        XCTAssertEqual(Tiler.origins(length: 1001, tile: 480, overlap: 32, align: 2), [0, 448, 522])
        for (length, tile) in [(5000, 1920), (257, 256), (4032, 256), (1919, 960)] {
            let o = Tiler.overlap(tile: tile, align: 1)
            let xs = Tiler.origins(length: length, tile: tile, overlap: o, align: 1)
            XCTAssertEqual(xs.first, 0)
            XCTAssertGreaterThanOrEqual(xs.last! + tile, length)
            for (a, b) in zip(xs, xs.dropFirst()) { XCTAssertGreaterThanOrEqual(a + tile - b, o, "gap or thin overlap at \(b) for \(length)/\(tile)") }
        }
    }

    func testBalancedTilesSplitTheWorkEvenly() {
        XCTAssertEqual(Tiler.balanced(length: 2400, maxTile: 1920, align: 1), 1216)
        XCTAssertEqual(Tiler.balanced(length: 1000, maxTile: 1920, align: 1), 1000)
        XCTAssertEqual(Tiler.balanced(length: 999, maxTile: 960, align: 2), 516)
        XCTAssertEqual(Tiler.balanced(length: 999, maxTile: 1920, align: 2), 1000)
    }

    func testCanvasFeathersOnlyTheSharedStrip() throws {
        let canvas = try Canvas(width: 100, height: 4, sixteen: false)
        func tile(_ value: UInt8, width: Int) -> [UInt8] { Array(repeating: value, count: width * 4 * 4) }
        tile(200, width: 60).withUnsafeBytes { canvas.blend($0.baseAddress!, tileRowBytes: 240, tileWidth: 60, tileHeight: 4, x: 0, y: 0, featherLeft: 0, featherTop: 0) }
        tile(100, width: 60).withUnsafeBytes { canvas.blend($0.baseAddress!, tileRowBytes: 240, tileWidth: 60, tileHeight: 4, x: 40, y: 0, featherLeft: 20, featherTop: 0) }
        let px = { (x: Int) in Int(canvas.base.load(fromByteOffset: 2 * canvas.rowBytes + x * 4, as: UInt8.self)) }
        XCTAssertEqual(px(39), 200)
        XCTAssertEqual(px(40), 198, accuracy: 1)  // weight 0.5/20 of the new tile
        XCTAssertEqual(px(49), 150, accuracy: 3)  // halfway across the strip
        XCTAssertEqual(px(59), 103, accuracy: 1)
        XCTAssertEqual(px(60), 100)
        XCTAssertEqual(px(99), 100)
    }
}

final class ImagePipelineTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("nitid-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    // MARK: Fixtures

    /// Writes a test image drawn by `draw` into a context of the given colour space and format.
    @discardableResult
    func write(_ name: String, width: Int, height: Int, type: UTType, space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!,
               bits: Int = 8, alpha: Bool = false, properties: [CFString: Any] = [:], draw: (CGContext) -> Void) throws -> URL {
        let components = space.numberOfComponents + (alpha ? 1 : 0)
        let info: UInt32 = alpha ? CGImageAlphaInfo.premultipliedLast.rawValue : (space.model == .cmyk || space.model == .monochrome ? CGImageAlphaInfo.none.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue)
        let perPixel = space.model == .rgb ? 4 : components
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: bits, bytesPerRow: width * perPixel * bits / 8,
                                          space: space, bitmapInfo: info | (bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0)))
        draw(ctx)
        let url = dir.appendingPathComponent(name)
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(ctx.makeImage()), properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }

    func props(_ url: URL) throws -> [CFString: Any] {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    /// RGBA of one pixel, read back through an sRGB context, (0, 0) at the top left.
    func pixel(_ url: URL, _ x: Int, _ y: Int) throws -> [Int] {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var px = [UInt8](repeating: 0, count: 4)
        let ctx = try XCTUnwrap(CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
        return px.map(Int.init)
    }

    func run(_ url: URL, _ edit: (inout JobSettings) -> Void) throws -> URL {
        var s = JobSettings()
        s.engine = .lanczos
        s.scale = 2
        edit(&s)
        return try ImageJob.run(url, to: dir, settings: s, control: JobControl()) { _ in }
    }

    // MARK: Cases

    func testColourSurvivesUnchangedInFlatAreas() throws {
        let url = try write("flat.png", width: 64, height: 64, type: .png) { $0.setFillColor(red: 200 / 255, green: 100 / 255, blue: 50 / 255, alpha: 1); $0.fill(CGRect(x: 0, y: 0, width: 64, height: 64)) }
        let out = try run(url) { $0.scale = 4 }
        let p = try props(out)
        XCTAssertEqual(p[kCGImagePropertyPixelWidth] as? Int, 256)
        XCTAssertEqual(p[kCGImagePropertyPixelHeight] as? Int, 256)
        let c = try pixel(out, 128, 128)
        XCTAssertEqual(c[0], 200, accuracy: 1); XCTAssertEqual(c[1], 100, accuracy: 1); XCTAssertEqual(c[2], 50, accuracy: 1)
    }

    func testOrientationIsAppliedBeforeScaling() throws {
        // Stored 40×20, left half red. EXIF 6 means "rotate 90° clockwise to display", so red ends up on top.
        let url = try write("rotated.jpg", width: 40, height: 20, type: .jpeg, properties: [kCGImagePropertyOrientation: 6]) { ctx in
            ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
            ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1); ctx.fill(CGRect(x: 20, y: 0, width: 20, height: 20))
        }
        let out = try run(url) { $0.format = .png }
        let p = try props(out)
        XCTAssertEqual(p[kCGImagePropertyPixelWidth] as? Int, 40)
        XCTAssertEqual(p[kCGImagePropertyPixelHeight] as? Int, 80)
        XCTAssertEqual(p[kCGImagePropertyOrientation] as? Int ?? 1, 1)
        let top = try pixel(out, 20, 10), bottom = try pixel(out, 20, 70)
        XCTAssertGreaterThan(top[0], 200); XCTAssertLessThan(top[2], 60)
        XCTAssertGreaterThan(bottom[2], 200); XCTAssertLessThan(bottom[0], 60)
    }

    func testTransparencyIsKept() throws {
        let url = try write("alpha.png", width: 32, height: 32, type: .png, alpha: true) { ctx in
            ctx.clear(CGRect(x: 0, y: 0, width: 32, height: 32))
            ctx.setFillColor(red: 0, green: 1, blue: 0, alpha: 1); ctx.fill(CGRect(x: 16, y: 0, width: 16, height: 32))
        }
        let out = try run(url) { _ in }
        XCTAssertEqual(try props(out)[kCGImagePropertyHasAlpha] as? Bool, true)
        XCTAssertLessThan(try pixel(out, 8, 32)[3], 5)
        let solid = try pixel(out, 56, 32)
        XCTAssertGreaterThan(solid[3], 250); XCTAssertGreaterThan(solid[1], 250)
    }

    func testSixteenBitTiffStaysSixteenBit() throws {
        let url = try write("deep.tiff", width: 48, height: 16, type: .tiff, bits: 16) { ctx in
            let g = CGGradient(colorsSpace: ctx.colorSpace, colors: [CGColor(gray: 0, alpha: 1), CGColor(gray: 1, alpha: 1)] as CFArray, locations: nil)!
            ctx.drawLinearGradient(g, start: .zero, end: CGPoint(x: 48, y: 0), options: [])
        }
        XCTAssertEqual(try props(url)[kCGImagePropertyDepth] as? Int, 16)
        let out = try run(url) { _ in }
        XCTAssertEqual(out.pathExtension, "tiff")
        XCTAssertEqual(try props(out)[kCGImagePropertyDepth] as? Int, 16)
    }

    func testCMYKAndGreyBecomeRGBWithTheSameLook() throws {
        let cmyk = try write("print.jpg", width: 32, height: 32, type: .jpeg, space: CGColorSpaceCreateDeviceCMYK()) { ctx in
            ctx.setFillColor(CGColor(genericCMYKCyan: 0, magenta: 0, yellow: 0, black: 0, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }
        let out = try run(cmyk) { $0.format = .png }
        XCTAssertEqual(try props(out)[kCGImagePropertyColorModel] as? String, kCGImagePropertyColorModelRGB as String)
        XCTAssertGreaterThan(try pixel(out, 32, 32)[0], 240)  // no ink is white paper
        let grey = try write("grey.png", width: 32, height: 32, type: .png, space: CGColorSpace(name: CGColorSpace.linearGray)!) { ctx in
            ctx.setFillColor(gray: 0.2, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }
        // The reference is how ColorSync itself draws the grey original into sRGB.
        let want = try pixel(grey, 16, 16)[0]
        let g = try pixel(try run(grey) { _ in }, 32, 32)
        XCTAssertEqual(g[0], want, accuracy: 2); XCTAssertEqual(g[1], g[0], accuracy: 1); XCTAssertEqual(g[2], g[0], accuracy: 1)
    }

    func testDisplayP3StaysDisplayP3() throws {
        let url = try write("wide.png", width: 32, height: 32, type: .png, space: CGColorSpace(name: CGColorSpace.displayP3)!) { ctx in
            ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }
        let out = try run(url) { _ in }
        XCTAssertEqual(try props(out)[kCGImagePropertyProfileName] as? String, "Display P3")
    }

    func testLocationIsRemovedWhenAsked() throws {
        let meta: [CFString: Any] = [kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 6.5, kCGImagePropertyGPSLatitudeRef: "N"],
                                     kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:10:31 12:00:00"]]
        let url = try write("trip.jpg", width: 32, height: 32, type: .jpeg, properties: meta) { $0.setFillColor(gray: 0.5, alpha: 1); $0.fill(CGRect(x: 0, y: 0, width: 32, height: 32)) }
        XCTAssertNotNil(try props(url)[kCGImagePropertyGPSDictionary])
        let kept = try props(try run(url) { $0.metadata = .keep })
        XCTAssertNotNil(kept[kCGImagePropertyGPSDictionary])
        let noGPS = try props(try run(url) { $0.metadata = .noLocation })
        XCTAssertNil(noGPS[kCGImagePropertyGPSDictionary])
        XCTAssertEqual((noGPS[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifDateTimeOriginal] as? String, "2026:10:31 12:00:00")
        let stripped = try props(try run(url) { $0.metadata = .strip })
        XCTAssertNil(stripped[kCGImagePropertyGPSDictionary])
        XCTAssertNil((stripped[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifDateTimeOriginal])
    }

    func testRemovingLocationKeepsOnlyPlaceFreeFields() {
        let props: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 6.5],
            kCGImagePropertyMakerAppleDictionary: ["8": [1.0, 2.0]],
            kCGImagePropertyMakerCanonDictionary: ["LensModel": "EF"],
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCCity: "Lagos", kCGImagePropertyIPTCCaptionAbstract: "Beach",
                                             kCGImagePropertyIPTCKeywords: ["sea"], kCGImagePropertyIPTCContentLocationName: ["Lekki"],
                                             kCGImagePropertyIPTCContentLocationCode: ["NGA"], kCGImagePropertyIPTCCreatorContactInfo: ["CiAdrCity": "Lagos"],
                                             kCGImagePropertyIPTCExtLocationCreated: [[kCGImagePropertyIPTCExtLocationCity: "Lagos"]],
                                             kCGImagePropertyIPTCExtLocationShown: [[kCGImagePropertyIPTCExtLocationCountryName: "Nigeria"]]],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifFNumber: 1.8],
            kCGImageProperty8BIMDictionary: [kCGImageProperty8BIMLayerNames: ["Lagos beach"]],
        ]
        let out = ImageJob.metadata(props, .noLocation)
        XCTAssertNil(out[kCGImagePropertyGPSDictionary])
        XCTAssertNil(out[kCGImagePropertyMakerAppleDictionary])
        XCTAssertNil(out[kCGImagePropertyMakerCanonDictionary])
        let iptc = out[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
        XCTAssertEqual(iptc?.keys.map { $0 as String }.sorted(), [kCGImagePropertyIPTCCaptionAbstract, kCGImagePropertyIPTCKeywords].map { $0 as String }.sorted())
        XCTAssertNil(out[kCGImageProperty8BIMDictionary])
        XCTAssertEqual((out[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifFNumber] as? Double, 1.8)
        XCTAssertNotNil(ImageJob.metadata(props, .keep)[kCGImagePropertyMakerAppleDictionary])
    }

    func testFormatLimitsAreCaughtBeforeWork() throws {
        let url = try write("strip.jpg", width: 20000, height: 2, type: .jpeg) { $0.setFillColor(gray: 0.5, alpha: 1); $0.fill(CGRect(x: 0, y: 0, width: 20000, height: 2)) }
        var s = JobSettings()
        s.engine = .lanczos
        s.scale = 4
        XCTAssertThrowsError(try ImageJob.plan(url, settings: s)) { XCTAssertEqual(($0 as? NitidError).map { if case .tooLarge = $0 { return true } else { return false } }, true) }
        s.format = .png
        XCTAssertEqual(try ImageJob.plan(url, settings: s).outWidth, 80000)
        // 2000² at 16× is 32000², 1,024 megapixels: just past the ceiling.
        let big = try write("big.png", width: 2000, height: 2000, type: .png) { $0.setFillColor(gray: 0.5, alpha: 1); $0.fill(CGRect(x: 0, y: 0, width: 2000, height: 2000)) }
        s.scale = 16
        XCTAssertThrowsError(try ImageJob.plan(big, settings: s))
        s.scale = 8
        XCTAssertEqual(try ImageJob.plan(big, settings: s).outWidth, 16000)
    }

    func testTimeLeftAppearsOnceTheRateIsKnown() {
        let now = Date()
        XCTAssertEqual(JobProgress.left(since: now.addingTimeInterval(-10), done: 1, total: 10), "")
        XCTAssertEqual(JobProgress.left(since: now.addingTimeInterval(-10), done: 2, total: 10), ", about 40 s left")
        XCTAssertEqual(JobProgress.left(since: now.addingTimeInterval(-120), done: 2, total: 12), ", about 10 min left")
        XCTAssertEqual(JobProgress.left(since: now.addingTimeInterval(-10), done: 10, total: 10), "")
    }

    func testOutputsNeverOverwrite() throws {
        let url = try write("same.png", width: 16, height: 16, type: .png) { $0.setFillColor(gray: 0.5, alpha: 1); $0.fill(CGRect(x: 0, y: 0, width: 16, height: 16)) }
        XCTAssertEqual(try run(url) { _ in }.lastPathComponent, "same@2x.png")
        XCTAssertEqual(try run(url) { _ in }.lastPathComponent, "same@2x 2.png")
        let hidden = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix(".nitid-") }
        XCTAssertEqual(hidden, [], "no half-written files left behind")
    }

    func testStoppingLeavesNoFile() throws {
        let url = try write("stop.png", width: 64, height: 64, type: .png) { $0.setFillColor(gray: 0.5, alpha: 1); $0.fill(CGRect(x: 0, y: 0, width: 64, height: 64)) }
        let control = JobControl()
        control.cancel()
        var s = JobSettings()
        s.engine = .lanczos
        XCTAssertThrowsError(try ImageJob.run(url, to: dir, settings: s, control: control) { _ in }) { XCTAssertEqual($0 as? NitidError, .cancelled) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), ["stop.png"])
    }

    // MARK: Model engines, where this Mac has them

    /// A real photo, shrunk so the test is quick; macOS ships it as the default aerial wallpaper.
    func photo(width: Int) throws -> URL {
        let src = URL(fileURLWithPath: "/System/Library/Wallpapers/.default/DefaultAerial.jpg")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: src.path), "no sample photo on this Mac")
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(src as CFURL, nil))
        let small = try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: width] as CFDictionary))
        let url = dir.appendingPathComponent("photo-\(width).png")
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, small, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }

    func testAppleSuperResolutionTilesWithoutASeam() throws {
        try XCTSkipUnless(Capabilities.engine(.appleSR).usable, "Apple Super Resolution isn't ready on this Mac")
        // 2400 wide needs two tiles, which meet around x = 1200.
        let url = try photo(width: 2400)
        let w = try props(url)[kCGImagePropertyPixelWidth] as! Int, h = try props(url)[kCGImagePropertyPixelHeight] as! Int
        let sr = try run(url) { $0.engine = .appleSR; $0.scale = 4 }
        let lz = try run(url) { $0.engine = .lanczos; $0.scale = 4 }
        XCTAssertEqual(try props(sr)[kCGImagePropertyPixelWidth] as? Int, w * 4)
        XCTAssertEqual(try props(sr)[kCGImagePropertyPixelHeight] as? Int, h * 4)
        // A seam would show as a band where the model's output departs from plain resampling more than elsewhere.
        let seam = try difference(sr, lz, columns: (w * 4 / 2 - 64)..<(w * 4 / 2 + 64))
        let away = try difference(sr, lz, columns: (w * 4 / 4 - 64)..<(w * 4 / 4 + 64))
        XCTAssertLessThan(seam, away * 1.5 + 1, "seam band \(seam) vs elsewhere \(away)")
    }

    func testAppleFastHandlesFractionalScaleAndOddSizes() throws {
        try XCTSkipUnless(Capabilities.engine(.appleFast).usable, "Apple Fast Super Resolution isn't on this Mac")
        let url = try write("odd.png", width: 333, height: 221, type: .png) { ctx in
            ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: 333, height: 221))
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1); ctx.fill(CGRect(x: 100, y: 60, width: 120, height: 90))
        }
        let out = try run(url) { $0.engine = .appleFast; $0.scale = 1.5 }
        XCTAssertEqual(try props(out)[kCGImagePropertyPixelWidth] as? Int, 500)  // 333 × 1.5 = 499.5
        XCTAssertEqual(try props(out)[kCGImagePropertyPixelHeight] as? Int, 332)  // 221 × 1.5 = 331.5
        let blue = try pixel(out, 20, 20), white = try pixel(out, 240, 160)
        XCTAssertEqual(blue[0], 51, accuracy: 6); XCTAssertEqual(blue[1], 128, accuracy: 6); XCTAssertEqual(blue[2], 204, accuracy: 6)
        XCTAssertGreaterThan(white[0], 240)
    }

    func testOpenModelRunsOnTheNeuralEngine() throws {
        try XCTSkipUnless(Capabilities.engine(.esrganFast).usable, "set NITID_MODELS to models/compiled to test the open models")
        let url = try photo(width: 300)
        let out = try run(url) { $0.engine = .esrganFast; $0.scale = 4; $0.compute = .neuralEngine }
        XCTAssertEqual(try props(out)[kCGImagePropertyPixelWidth] as? Int, (try props(url)[kCGImagePropertyPixelWidth] as! Int) * 4)
        let a = try pixel(url, 150, 80), b = try pixel(out, 600, 320)
        for k in 0..<3 { XCTAssertEqual(a[k], b[k], accuracy: 40, "colour moved at channel \(k)") }
    }

    /// Mean absolute difference between two same-sized images inside a band of columns.
    func difference(_ a: URL, _ b: URL, columns: Range<Int>) throws -> Double {
        func gray(_ url: URL) throws -> (pixels: [UInt8], width: Int, height: Int) {
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil)), 0, nil))
            var px = [UInt8](repeating: 0, count: image.width * image.height)
            let ctx = try XCTUnwrap(CGContext(data: &px, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width,
                                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return (px, image.width, image.height)
        }
        let x = try gray(a), y = try gray(b)
        var total = 0, n = 0
        for row in stride(from: 0, to: x.height, by: 2) {
            for col in columns { total += abs(Int(x.pixels[row * x.width + col]) - Int(y.pixels[row * y.width + col])); n += 1 }
        }
        return Double(total) / Double(n)
    }
}
