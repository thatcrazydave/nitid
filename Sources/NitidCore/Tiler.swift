// Runs a model over an image of any size: overlapping tiles, each feathered into a canvas so no seam shows.
// The canvas lives in anonymous memory, or in a temporary file once it is large, so the system can page it out.
import CoreImage
import Foundation

public final class JobControl: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    public init() {}
    public func cancel() { lock.lock(); stopped = true; lock.unlock() }
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    /// Called between tiles and frames: stops on cancel, and rests while the Mac is hotter than the power mode allows.
    func checkpoint(_ power: PowerMode, report: (String) -> Void) throws {
        if isCancelled { throw NitidError.cancelled }
        let mode = ProcessInfo.processInfo.isLowPowerModeEnabled ? PowerMode.cool : power
        // A hot room can hold the state up for good, so each rest is capped and the work carries on afterwards.
        // Cool mode rests briefly and often, which spreads the heat out instead of stalling the job.
        let cap = mode == .cool ? 6.0 : 30
        var rested = 0.0
        while ProcessInfo.processInfo.thermalState.rawValue >= mode.pauseAt.rawValue, rested < cap {
            if rested == 0 { report("Letting the Mac cool down…") }
            Thread.sleep(forTimeInterval: 1)
            rested += 1
            if isCancelled { throw NitidError.cancelled }
        }
    }
}

final class Canvas {
    let width: Int
    let height: Int
    let sixteen: Bool
    let rowBytes: Int
    let base: UnsafeMutableRawPointer
    private let length: Int
    private let file: URL?
    private var bpp: Int { sixteen ? 8 : 4 }

    init(width: Int, height: Int, sixteen: Bool) throws {
        (self.width, self.height, self.sixteen) = (width, height, sixteen)
        rowBytes = width * (sixteen ? 8 : 4)
        length = rowBytes * height
        var fd: Int32 = -1
        if UInt64(length) > ProcessInfo.processInfo.physicalMemory / 4 {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("nitid-\(UUID().uuidString).canvas")
            fd = open(url.path, O_RDWR | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0, ftruncate(fd, off_t(length)) == 0 else {
                if fd >= 0 { close(fd); unlink(url.path) }
                throw NitidError.tooLarge("Not enough free disk space for a \(width)×\(height) image.")
            }
            file = url
        } else {
            file = nil
        }
        let flags = fd >= 0 ? MAP_SHARED : MAP_ANON | MAP_PRIVATE
        let p = mmap(nil, length, PROT_READ | PROT_WRITE, flags, fd, 0)
        if fd >= 0 { close(fd) }
        guard let p, p != MAP_FAILED else {
            if let file { unlink(file.path) }
            throw NitidError.tooLarge("Not enough memory for a \(width)×\(height) image.")
        }
        base = p
    }

    deinit {
        munmap(base, length)
        if let file { unlink(file.path) }
    }

    /// The pixels as a CGImage reading straight from this memory, so saving needs no second render.
    func cgImage(colorSpace: CGColorSpace) -> CGImage? {
        guard let provider = CGDataProvider(dataInfo: nil, data: base, size: length, releaseData: { _, _, _ in }) else { return nil }
        var info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        if sixteen { info.formUnion([.floatComponents, .byteOrder16Little]) }
        return CGImage(width: width, height: height, bitsPerComponent: sixteen ? 16 : 8, bitsPerPixel: bpp * 8, bytesPerRow: rowBytes, space: colorSpace,
                       bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    func image(colorSpace: CGColorSpace) -> CIImage {
        CIImage(bitmapData: Data(bytesNoCopy: base, count: length, deallocator: .none), bytesPerRow: rowBytes,
                size: CGSize(width: width, height: height), format: sixteen ? .RGBAh : .RGBA8, colorSpace: colorSpace)
    }

    /// Writes a rendered tile at (x, y) from the top-left, ramping it in over the strips it shares with tiles already placed.
    func blend(_ tile: UnsafeRawPointer, tileRowBytes: Int, tileWidth: Int, tileHeight: Int, x: Int, y: Int, featherLeft: Int, featherTop: Int) {
        let columns = min(tileWidth, width - x), rows = min(tileHeight, height - y)
        guard columns > 0, rows > 0 else { return }
        for row in 0..<rows {
            let dst = base + (y + row) * rowBytes + x * bpp, src = tile + row * tileRowBytes
            let wy: Float = row < featherTop ? (Float(row) + 0.5) / Float(featherTop) : 1
            var col = 0
            while col < columns {
                let wx: Float = col < featherLeft ? (Float(col) + 0.5) / Float(featherLeft) : 1
                let a = wx * wy
                if a >= 1 {
                    memcpy(dst + col * bpp, src + col * bpp, (columns - col) * bpp)
                    break
                }
                if sixteen {
                    let d = (dst + col * 8).assumingMemoryBound(to: Float16.self), s = (src + col * 8).assumingMemoryBound(to: Float16.self)
                    for k in 0..<4 { d[k] = Float16(Float(d[k]) * (1 - a) + Float(s[k]) * a) }
                } else {
                    let d = (dst + col * 4).assumingMemoryBound(to: UInt8.self), s = (src + col * 4).assumingMemoryBound(to: UInt8.self)
                    for k in 0..<4 { d[k] = UInt8((Float(d[k]) * (1 - a) + Float(s[k]) * a).rounded()) }
                }
                col += 1
            }
        }
    }
}

enum Tiler {
    /// Tile origins along one side. Every tile has the full tile size; the last is pulled back to end at the edge
    /// (or padded past it when the side is shorter than a tile), and origins stay on the engine's alignment.
    static func origins(length: Int, tile: Int, overlap: Int, align: Int) -> [Int] {
        guard length > tile else { return [0] }
        let step = max(align, (tile - overlap) / align * align)
        var result = Array(stride(from: 0, to: length - tile, by: step))
        let last = (length - tile + align - 1) / align * align
        if result.last.map({ $0 < last }) ?? true { result.append(last) }
        return result
    }

    /// The smallest tile, up to `maxTile`, that covers `length` in as few tiles as the largest one would,
    /// so no tile repeats work its neighbour already did.
    static func balanced(length: Int, maxTile: Int, align: Int) -> Int {
        guard length > maxTile else { return length + (align - length % align) % align }
        let o = overlap(tile: maxTile, align: align)
        let n = (length - o + (maxTile - o) - 1) / (maxTile - o)
        let t = (length + (n - 1) * o + n - 1) / n
        return min(maxTile, t + (align - t % align) % align)
    }

    static func overlap(tile: Int, align: Int) -> Int {
        let o = max(8, min(tile / 8, 32))
        return o / align * align
    }

    static func tileCount(width: Int, height: Int, engine: TileEngine) -> Int {
        let ox = overlap(tile: engine.tileWidth, align: engine.align), oy = overlap(tile: engine.tileHeight, align: engine.align)
        return origins(length: width, tile: engine.tileWidth, overlap: ox, align: engine.align).count
            * origins(length: height, tile: engine.tileHeight, overlap: oy, align: engine.align).count
    }

    /// One model pass over `source`, whose extent starts at the origin. Returns the scaled pixels.
    static func pass(_ source: CIImage, engine: TileEngine, colorSpace: CGColorSpace, sixteen: Bool, context: CIContext,
                     tileDone: () -> Void, checkpoint: () throws -> Void) throws -> Canvas {
        let w = Int(source.extent.width), h = Int(source.extent.height), f = engine.factor
        let canvas = try Canvas(width: Int((Double(w) * f).rounded()), height: Int((Double(h) * f).rounded()), sixteen: sixteen)
        let tw = engine.tileWidth, th = engine.tileHeight
        let ow = Int((Double(tw) * f).rounded()), oh = Int((Double(th) * f).rounded())
        let xs = origins(length: w, tile: tw, overlap: overlap(tile: tw, align: engine.align), align: engine.align)
        let ys = origins(length: h, tile: th, overlap: overlap(tile: th, align: engine.align), align: engine.align)
        let tileRowBytes = ow * (sixteen ? 8 : 4)
        let scratch = UnsafeMutableRawPointer.allocate(byteCount: tileRowBytes * oh, alignment: 64)
        defer { scratch.deallocate() }
        let clamped = source.clampedToExtent()
        for (j, y) in ys.enumerated() {
            for (i, x) in xs.enumerated() {
                try checkpoint()
                // Core Image counts y from the bottom; tiles are planned from the top.
                let rect = CGRect(x: x, y: h - y - th, width: tw, height: th)
                let tile = clamped.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
                let out = try engine.upscale(tile, colorSpace: colorSpace)
                context.render(out, toBitmap: scratch, rowBytes: tileRowBytes, bounds: CGRect(x: 0, y: 0, width: ow, height: oh),
                               format: sixteen ? .RGBAh : .RGBA8, colorSpace: colorSpace)
                let left = i > 0 ? Int(Double(xs[i - 1] + tw - x) * f) : 0
                let top = j > 0 ? Int(Double(ys[j - 1] + th - y) * f) : 0
                canvas.blend(scratch, tileRowBytes: tileRowBytes, tileWidth: ow, tileHeight: oh,
                             x: Int((Double(x) * f).rounded()), y: Int((Double(y) * f).rounded()), featherLeft: left, featherTop: top)
                tileDone()
            }
        }
        return canvas
    }
}
