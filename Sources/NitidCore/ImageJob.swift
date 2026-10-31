// One photo from file to file: read with its orientation and colour, denoise, model passes, final resample and
// sharpen, then write through ImageIO (HEIC goes to the media engine) with the metadata the person chose to keep.
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct JobProgress: Sendable {
    public var fraction: Double
    public var status: String

    /// "about 4 min left", once enough of the job is done for the rate to mean something.
    static func left(since start: Date, done: Int, total: Int) -> String {
        guard done >= 2, done < total else { return "" }
        let seconds = Date().timeIntervalSince(start) / Double(done) * Double(total - done)
        return seconds < 90 ? ", about \(max(5, Int(seconds / 5) * 5)) s left" : ", about \(Int((seconds / 60).rounded())) min left"
    }
}

public struct ImagePlan: Sendable {
    public let width: Int
    public let height: Int
    public let outWidth: Int
    public let outHeight: Int
    public let format: ImageFormat
    public let modelPasses: [Double]
}

public enum ImageJob {
    /// Past this a single result outgrows what ImageIO encodes reliably and what a laptop has free to hold it.
    static let maxPixels = 1_000_000_000

    public static let extensions: Set<String> = ["jpg", "jpeg", "heic", "heif", "png", "tif", "tiff", "webp", "bmp", "gif", "avif", "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2"]

    /// Output size and format for an input, checked against format limits before any work starts.
    public static func plan(_ input: URL, settings: JobSettings) throws -> ImagePlan {
        guard let source = CGImageSourceCreateWithURL(input as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              var w = props[kCGImagePropertyPixelWidth] as? Int, var h = props[kCGImagePropertyPixelHeight] as? Int
        else { throw NitidError.unreadable("\(input.lastPathComponent) isn't an image this Mac can read.") }
        if let o = props[kCGImagePropertyOrientation] as? Int, o >= 5 { swap(&w, &h) }
        let format = outputFormat(settings.format, sourceType: CGImageSourceGetType(source) as String?)
        let scale = settings.engine == .none ? 1 : settings.scale
        let ow = Int((Double(w) * scale).rounded()), oh = Int((Double(h) * scale).rounded())
        let limit = format == .jpeg ? 65_500 : format == .heic ? 32_768 : 1 << 20
        guard ow <= limit, oh <= limit else {
            throw NitidError.tooLarge("\(ow)×\(oh) is larger than \(format.label) can hold. Pick a smaller scale or PNG.")
        }
        guard ow * oh <= maxPixels else {
            throw NitidError.tooLarge("\(ow)×\(oh) is \(ow * oh / 1_000_000) megapixels; Nitid makes up to \(maxPixels / 1_000_000). Pick a smaller scale.")
        }
        let passes = Capabilities.passes(target: scale, native: Capabilities.engine(settings.engine).nativeScales)
        return ImagePlan(width: w, height: h, outWidth: ow, outHeight: oh, format: format, modelPasses: settings.engine.hasModel ? passes.model : [])
    }

    @discardableResult
    public static func run(_ input: URL, to directory: URL, settings: JobSettings, control: JobControl,
                           progress: (JobProgress) -> Void) throws -> URL {
        let plan = try plan(input, settings: settings)
        guard let source = CGImageSourceCreateWithURL(input as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let original = CIImage(contentsOf: input, options: [.applyOrientationProperty: true])
        else { throw NitidError.unreadable("\(input.lastPathComponent) couldn't be opened.") }
        let image = original.transformed(by: CGAffineTransform(translationX: -original.extent.minX, y: -original.extent.minY))
        let rgb = (props[kCGImagePropertyColorModel] as? String) == (kCGImagePropertyColorModelRGB as String)
        let colorSpace = rgb ? (image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!) : CGColorSpace(name: CGColorSpace.sRGB)!
        let hasAlpha = props[kCGImagePropertyHasAlpha] as? Bool ?? false
        let sixteen = (plan.format == .png || plan.format == .tiff) && (settings.sixteenBit || (settings.format == .same && (props[kCGImagePropertyDepth] as? Int ?? 8) > 8))
        let context = makeContext(settings.power)
        try checkSpace(bytes: plan.outWidth * plan.outHeight * (sixteen ? 8 : 4), directory: directory)

        var current = denoise(image.unpremultiplyingAlpha().settingAlphaOne(in: image.extent), settings.denoise)
        var canvases: [Canvas] = []
        if !plan.modelPasses.isEmpty {
            var engines: [TileEngine] = []
            var size = (plan.width, plan.height), total = 0
            for f in plan.modelPasses {
                let e = try Engines.make(settings.engine, factor: f, width: size.0, height: size.1, compute: settings.compute, context: context)
                total += Tiler.tileCount(width: size.0, height: size.1, engine: e)
                engines.append(e)
                size = (Int((Double(size.0) * f).rounded()), Int((Double(size.1) * f).rounded()))
            }
            var done = 0
            let started = Date()
            for (n, engine) in engines.enumerated() {
                let label = engines.count > 1 ? "Pass \(n + 1) of \(engines.count): " : ""
                let canvas = try Tiler.pass(current, engine: engine, colorSpace: colorSpace, sixteen: sixteen, context: context,
                                            tileDone: {
                                                done += 1
                                                progress(JobProgress(fraction: 0.9 * Double(done) / Double(total),
                                                                     status: "\(label)tile \(done) of \(total)" + JobProgress.left(since: started, done: done, total: total)))
                                            },
                                            checkpoint: { try control.checkpoint(settings.power) { progress(JobProgress(fraction: 0.9 * Double(done) / Double(total), status: $0)) } })
                // Keep only the canvas the next step reads; the one before it can go.
                canvases = [canvas]
                current = canvas.image(colorSpace: colorSpace)
            }
        }
        try control.checkpoint(settings.power) { _ in }
        progress(JobProgress(fraction: 0.92, status: "Saving \(plan.format.label)…"))
        var final = resample(current, width: plan.outWidth, height: plan.outHeight)
        final = sharpen(final, settings.sharpen)
        if hasAlpha {
            let alpha = resample(image, width: plan.outWidth, height: plan.outHeight)
            final = final.applyingFilter("CIBlendWithAlphaMask", parameters: [kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: alpha])
        }
        // When the last model pass already is the result, the encoder reads its pixels directly: no second full-size render.
        let direct = canvases.first.flatMap { c in
            c.width == plan.outWidth && c.height == plan.outHeight && settings.sharpen == .off && !hasAlpha ? c.cgImage(colorSpace: colorSpace) : nil
        }
        let rect = CGRect(x: 0, y: 0, width: plan.outWidth, height: plan.outHeight)
        guard let picture = direct ?? context.createCGImage(final, from: rect, format: sixteen ? .RGBA16 : .RGBA8, colorSpace: colorSpace, deferred: true) else {
            throw NitidError.writeFailed("Couldn't render the \(plan.outWidth)×\(plan.outHeight) result.")
        }
        let url = try write(picture, format: plan.format, properties: metadata(props, settings.metadata), quality: settings.quality,
                            name: outputName(input, settings: settings, ext: fileExtension(plan.format)), directory: directory)
        withExtendedLifetime(canvases) {}
        progress(JobProgress(fraction: 1, status: "Done"))
        return url
    }

    /// The scratch canvas can spill to disk and the result needs room too, so both volumes are checked up front.
    static func checkSpace(bytes: Int, directory: URL) throws {
        for (dir, need) in [(FileManager.default.temporaryDirectory, bytes), (directory, bytes / 2)] {
            let free = (try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
            if let free, free < Int64(need) {
                throw NitidError.tooLarge("This needs about \(need / 1_000_000_000 + 1) GB free on \(dir.lastPathComponent); there's \(free / 1_000_000_000) GB.")
            }
        }
    }

    static func makeContext(_ power: PowerMode) -> CIContext {
        CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!, .workingFormat: CIFormat.RGBAh,
                            .cacheIntermediates: false, .priorityRequestLow: power == .cool, .name: "Nitid"])
    }

    static func denoise(_ image: CIImage, _ s: Strength) -> CIImage {
        guard s != .off else { return image }
        let level = [0, 0.01, 0.02, 0.04][s.rawValue]
        return image.clampedToExtent().applyingFilter("CINoiseReduction", parameters: ["inputNoiseLevel": level, "inputSharpness": 0.4]).cropped(to: image.extent)
    }

    static func sharpen(_ image: CIImage, _ s: Strength) -> CIImage {
        guard s != .off else { return image }
        let amount = [0, 0.25, 0.5, 0.8][s.rawValue]
        return image.clampedToExtent().applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: 1.5, kCIInputIntensityKey: amount]).cropped(to: image.extent)
    }

    /// Lanczos to an exact size; a no-op when the image already has it.
    static func resample(_ image: CIImage, width: Int, height: Int) -> CIImage {
        let w = image.extent.width, h = image.extent.height
        guard Int(w) != width || Int(h) != height else { return image }
        let sy = CGFloat(height) / h, aspect = (CGFloat(width) / w) / sy
        return image.clampedToExtent()
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: sy, kCIInputAspectRatioKey: aspect])
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }

    static func outputFormat(_ choice: ImageFormat, sourceType: String?) -> ImageFormat {
        guard choice == .same else { return choice }
        switch sourceType.flatMap(UTType.init) {
        case .some(let t) where t.conforms(to: .heic) || t.conforms(to: .heif): return .heic
        case .some(let t) where t.conforms(to: .jpeg): return .jpeg
        case .some(let t) where t.conforms(to: .tiff): return .tiff
        default: return .png
        }
    }

    static func fileExtension(_ f: ImageFormat) -> String { ["heic": "heic", "jpeg": "jpg", "png": "png", "tiff": "tiff"][f.rawValue] ?? "png" }

    static func outputName(_ input: URL, settings: JobSettings, ext: String) -> String {
        let base = input.deletingPathExtension().lastPathComponent
        guard settings.engine != .none else { return "\(base) converted.\(ext)" }
        let s = settings.scale == settings.scale.rounded() ? String(Int(settings.scale)) : String(settings.scale)
        return "\(base)@\(s)x.\(ext)"
    }

    /// The source's metadata for the new file: orientation is already applied and sizes change, so both are dropped.
    static func metadata(_ props: [CFString: Any], _ choice: MetadataChoice) -> [CFString: Any] {
        guard choice != .strip else { return [:] }
        var out = props.filter { $0.value is [CFString: Any] }
        if var tiff = out[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = nil
            out[kCGImagePropertyTIFFDictionary] = tiff
        }
        if var exif = out[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif[kCGImagePropertyExifPixelXDimension] = nil
            exif[kCGImagePropertyExifPixelYDimension] = nil
            out[kCGImagePropertyExifDictionary] = exif
        }
        if choice == .noLocation {
            // An allowlist, so a place stored in a field nobody listed (maker notes, IPTC extensions) is dropped by default.
            out = out.filter { Self.placeFreeBlocks.contains($0.key) }
            if let iptc = out[kCGImagePropertyIPTCDictionary] as? [CFString: Any] {
                out[kCGImagePropertyIPTCDictionary] = iptc.filter { Self.placeFreeIPTC.contains($0.key) }
            }
        }
        out[kCGImagePropertyOrientation] = 1
        return out
    }

    static let placeFreeBlocks: Set<CFString> = [kCGImagePropertyTIFFDictionary, kCGImagePropertyExifDictionary, kCGImagePropertyExifAuxDictionary,
                                                 kCGImagePropertyIPTCDictionary, kCGImagePropertyPNGDictionary, kCGImagePropertyJFIFDictionary]
    static let placeFreeIPTC: Set<CFString> = [
        kCGImagePropertyIPTCObjectName, kCGImagePropertyIPTCHeadline, kCGImagePropertyIPTCCaptionAbstract, kCGImagePropertyIPTCKeywords,
        kCGImagePropertyIPTCCategory, kCGImagePropertyIPTCSupplementalCategory, kCGImagePropertyIPTCByline, kCGImagePropertyIPTCBylineTitle,
        kCGImagePropertyIPTCCredit, kCGImagePropertyIPTCSource, kCGImagePropertyIPTCCopyrightNotice, kCGImagePropertyIPTCRightsUsageTerms,
        kCGImagePropertyIPTCDateCreated, kCGImagePropertyIPTCTimeCreated, kCGImagePropertyIPTCDigitalCreationDate,
        kCGImagePropertyIPTCDigitalCreationTime, kCGImagePropertyIPTCStarRating, kCGImagePropertyIPTCOriginatingProgram,
        kCGImagePropertyIPTCProgramVersion,
    ]

    /// Encodes into a hidden file that is renamed only once complete, so a stopped or failed save leaves nothing behind.
    static func write(_ cg: CGImage, format: ImageFormat, properties: [CFString: Any], quality: Double, name: String, directory: URL) throws -> URL {
        let type: UTType = [.heic: .heic, .jpeg: .jpeg, .png: .png, .tiff: .tiff][format] ?? .png
        let temp = directory.appendingPathComponent(".nitid-\(UUID().uuidString).\(fileExtension(format))")
        guard let dest = CGImageDestinationCreateWithURL(temp as CFURL, type.identifier as CFString, 1, nil) else {
            throw NitidError.writeFailed("Can't write to \(directory.path).")
        }
        var options = properties
        if format.isLossy { options[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(dest, cg, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            try? FileManager.default.removeItem(at: temp)
            throw NitidError.writeFailed("Saving \(name) failed. Check free space in \(directory.lastPathComponent).")
        }
        let final = uniqueURL(directory.appendingPathComponent(name))
        try FileManager.default.moveItem(at: temp, to: final)
        return final
    }

    static func uniqueURL(_ url: URL) -> URL {
        var candidate = url, n = 2
        let base = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = url.deletingLastPathComponent().appendingPathComponent("\(base) \(n).\(ext)")
            n += 1
        }
        return candidate
    }
}

extension EngineID {
    var hasModel: Bool { self != .lanczos && self != .none }
}
