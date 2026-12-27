// The model engines. Each takes one tile of a fixed size and returns it scaled; the tiler stitches tiles together.
// Apple's two scalers run through VideoToolbox's frame processor, the open models through Core ML.
import CoreImage
import CoreML
import Foundation
import VideoToolbox

/// One model pass over fixed-size tiles. The returned image wraps a buffer the engine reuses,
/// so callers render it before asking for the next tile.
public protocol TileEngine: AnyObject {
    var factor: Double { get }
    var tileWidth: Int { get }
    var tileHeight: Int { get }
    /// Tile origins must be multiples of this so a fractional factor lands on whole output pixels.
    var align: Int { get }
    func upscale(_ tile: CIImage, colorSpace: CGColorSpace) throws -> CIImage
}

enum Engines {
    /// Builds the engine for a pass over an image of `width` × `height`.
    static func make(_ id: EngineID, factor: Double, width: Int, height: Int, compute: ComputeChoice, context: CIContext) throws -> TileEngine {
        let lowMemory = ProcessInfo.processInfo.physicalMemory <= 8 << 30
        switch id {
        case .appleSR:
            #if compiler(>=6.2)
            guard #available(macOS 26.0, *) else { throw NitidError.engineUnavailable("Apple Super Resolution needs macOS 26.") }
            // On an M4, 1920-pixel tiles do the most pixels per second but Apple's model then holds about 3 GB;
            // 512-pixel tiles hold about 1 GB, which an 8 GB Mac can spare.
            let side = lowMemory ? 512 : 1920
            return try AppleSRScaler(width: Tiler.balanced(length: width, maxTile: side, align: 1),
                                     height: Tiler.balanced(length: height, maxTile: side, align: 1), context: context)
            #else
            throw NitidError.engineUnavailable("This build was compiled without the macOS 26 SDK.")
            #endif
        case .appleFast:
            #if compiler(>=6.2)
            guard #available(macOS 26.0, *) else { throw NitidError.engineUnavailable("Apple Fast Super Resolution needs macOS 26.") }
            let side = FastScaler.maxSide(factor), floor = FastScaler.minSide
            let fit = { (n: Int) in max(floor, Tiler.balanced(length: n, maxTile: side, align: 2)) }
            return try FastSRScaler(width: fit(width), height: fit(height), factor: factor, context: context)
            #else
            throw NitidError.engineUnavailable("This build was compiled without the macOS 26 SDK.")
            #endif
        case .esrganPhoto, .esrganArt, .esrganFast:
            return try CoreMLScaler(id, compute: compute, context: context)
        case .lanczos, .none:
            throw NitidError.engineUnavailable("\(id.label) has no model pass.")
        }
    }
}

func makeBuffer(_ attributes: [String: Any], width: Int, height: Int, format: OSType) throws -> CVPixelBuffer {
    var attrs = attributes
    attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = attrs[kCVPixelBufferIOSurfacePropertiesKey as String] ?? [String: Any]()
    var buffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(nil, width, height, format, attrs as CFDictionary, &buffer)
    guard status == kCVReturnSuccess, let buffer else { throw NitidError.engineUnavailable("Couldn't make a \(width)×\(height) frame (\(status)).") }
    return buffer
}

/// Tags a YUV buffer so Core Image converts to and from it with the same matrix and primaries.
func tagVideo(_ buffer: CVPixelBuffer, colorSpace: CGColorSpace) {
    let p3 = colorSpace.name == CGColorSpace.displayP3
    CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, p3 ? kCVImageBufferColorPrimaries_P3_D65 : kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
}

// VTFrameProcessor super-resolution APIs ship in the macOS 26 SDK (Swift 6.2+).
#if compiler(>=6.2)
@available(macOS 26.0, *)
extension VTFrameProcessor {
    /// Waits on the completion handler: in testing the synchronous call returned before writing any pixels.
    func runToCompletion(_ parameters: any VTFrameProcessorParameters) throws {
        let done = DispatchSemaphore(value: 0)
        var failure: Error?
        process(parameters: parameters) { _, error in
            failure = error
            done.signal()
        }
        done.wait()
        if let failure { throw failure }
    }
}

@available(macOS 26.0, *)
final class AppleSRScaler: TileEngine {
    let factor: Double
    let tileWidth: Int
    let tileHeight: Int
    let align = 1
    private let processor = VTFrameProcessor()
    private let input: CVPixelBuffer
    private let output: CVPixelBuffer
    private let context: CIContext
    private var frame: Int64 = 0

    init(width: Int, height: Int, context: CIContext) throws {
        let scale = VTSuperResolutionScalerConfiguration.supportedScaleFactors.max() ?? 4
        guard let config = VTSuperResolutionScalerConfiguration(frameWidth: width, frameHeight: height, scaleFactor: scale, inputType: .image,
                                                                usePrecomputedFlow: false, qualityPrioritization: .normal,
                                                                revision: VTSuperResolutionScalerConfiguration.defaultRevision)
        else { throw NitidError.engineUnavailable("Apple Super Resolution can't take a \(width)×\(height) tile.") }
        // Without its model the processor returns untouched (blank) frames and no error, so refuse up front.
        guard config.configurationModelStatus == .ready else { throw NitidError.modelNotReady("Download Apple's Super Resolution model first.") }
        let format = config.supportedPixelFormats.first ?? kCVPixelFormatType_64RGBAHalf
        input = try makeBuffer(config.sourcePixelBufferAttributes, width: width, height: height, format: format)
        output = try makeBuffer(config.destinationPixelBufferAttributes, width: width * scale, height: height * scale, format: format)
        try processor.startSession(configuration: config)
        (factor, tileWidth, tileHeight, self.context) = (Double(scale), width, height, context)
    }

    deinit { processor.endSession() }

    func upscale(_ tile: CIImage, colorSpace: CGColorSpace) throws -> CIImage {
        context.render(tile, to: input, bounds: CGRect(x: 0, y: 0, width: tileWidth, height: tileHeight), colorSpace: colorSpace)
        frame += 1
        let time = CMTime(value: frame, timescale: 1)
        guard let source = VTFrameProcessorFrame(buffer: input, presentationTimeStamp: time),
              let destination = VTFrameProcessorFrame(buffer: output, presentationTimeStamp: time),
              let parameters = VTSuperResolutionScalerParameters(sourceFrame: source, previousFrame: nil, previousOutputFrame: nil, opticalFlow: nil,
                                                                 submissionMode: .random, destinationFrame: destination)
        else { throw NitidError.engineUnavailable("Apple Super Resolution rejected a tile.") }
        try processor.runToCompletion(parameters)
        return CIImage(cvPixelBuffer: output, options: [.colorSpace: colorSpace])
    }
}
#endif

public enum FastScaler {
    public static func scales() -> [Double] {
        #if compiler(>=6.2)
        guard #available(macOS 26.0, *) else { return [] }
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) { return VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors.map(Double.init) }
        #endif
        return VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(frameWidth: 256, frameHeight: 256).map(Double.init)
        #else
        return []
        #endif
    }

    static var minSide: Int {
        #if compiler(>=6.2)
        guard #available(macOS 26.0, *), let d = VTLowLatencySuperResolutionScalerConfiguration.minimumDimensions else { return 96 }
        return Int(max(d.width, d.height))
        #else
        return 96
        #endif
    }

    /// The largest even square tile the fast scaler takes at this factor.
    static func maxSide(_ factor: Double) -> Int {
        #if compiler(>=6.2)
        guard #available(macOS 26.0, *) else { return 0 }
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) {
            let dim = VTLowLatencySuperResolutionScalerConfiguration.maximumDimension(forSpatialScaleFactor: Float(factor)) ?? 0
            let pixels = VTLowLatencySuperResolutionScalerConfiguration.maximumPixelCount(forSpatialScaleFactor: Float(factor)) ?? 0
            let side = min(dim, Int(Double(pixels).squareRoot()))
            return side - side % 2
        }
        #endif
        var lo = minSide, hi = Int(VTLowLatencySuperResolutionScalerConfiguration.maximumDimensions?.width ?? 1280)
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(frameWidth: mid, frameHeight: mid).contains(Float(factor)) { lo = mid } else { hi = mid - 1 }
        }
        return lo - lo % 2
        #else
        return 0
        #endif
    }
}

#if compiler(>=6.2)
@available(macOS 26.0, *)
final class FastSRScaler: TileEngine {
    let factor: Double
    let tileWidth: Int
    let tileHeight: Int
    let align: Int
    private let processor = VTFrameProcessor()
    private let input: CVPixelBuffer
    private let output: CVPixelBuffer
    private let context: CIContext
    private var frame: Int64 = 0

    init(width: Int, height: Int, factor: Double, context: CIContext) throws {
        let config = VTLowLatencySuperResolutionScalerConfiguration(frameWidth: width, frameHeight: height, scaleFactor: Float(factor))
        guard VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(frameWidth: width, frameHeight: height).contains(Float(factor)),
              let format = config.supportedPixelFormats.first
        else { throw NitidError.engineUnavailable("Apple Fast Super Resolution can't scale a \(width)×\(height) tile by \(factor)×.") }
        let out = config.destinationPixelBufferAttributes
        input = try makeBuffer(config.sourcePixelBufferAttributes, width: width, height: height, format: format)
        output = try makeBuffer(out, width: out[kCVPixelBufferWidthKey as String] as? Int ?? Int(Double(width) * factor),
                                height: out[kCVPixelBufferHeightKey as String] as? Int ?? Int(Double(height) * factor), format: format)
        try processor.startSession(configuration: config)
        (self.factor, tileWidth, tileHeight, self.context) = (factor, width, height, context)
        align = factor == factor.rounded() ? 1 : 2
    }

    deinit { processor.endSession() }

    func upscale(_ tile: CIImage, colorSpace: CGColorSpace) throws -> CIImage {
        tagVideo(input, colorSpace: colorSpace)
        context.render(tile, to: input, bounds: CGRect(x: 0, y: 0, width: tileWidth, height: tileHeight), colorSpace: colorSpace)
        frame += 1
        let time = CMTime(value: frame, timescale: 30)
        guard let source = VTFrameProcessorFrame(buffer: input, presentationTimeStamp: time),
              let destination = VTFrameProcessorFrame(buffer: output, presentationTimeStamp: time)
        else { throw NitidError.engineUnavailable("Apple Fast Super Resolution rejected a tile.") }
        try processor.runToCompletion(VTLowLatencySuperResolutionScalerParameters(sourceFrame: source, destinationFrame: destination))
        tagVideo(output, colorSpace: colorSpace)
        return CIImage(cvPixelBuffer: output, options: [.colorSpace: colorSpace])
    }
}
#endif

final class CoreMLScaler: TileEngine {
    let factor: Double
    let tileWidth: Int
    let tileHeight: Int
    let align = 1
    private let model: MLModel
    private let input: CVPixelBuffer
    private let output: CVPixelBuffer
    private let inputName: String
    private let outputName: String
    private let context: CIContext

    init(_ id: EngineID, compute: ComputeChoice, context: CIContext) throws {
        guard let url = ModelStore.url(for: id) else { throw NitidError.engineUnavailable("\(id.label) isn't installed in this copy of the app.") }
        let config = MLModelConfiguration()
        config.computeUnits = [.neuralEngine: .cpuAndNeuralEngine, .gpu: .cpuAndGPU, .cpu: .cpuOnly, .all: .all][compute]!
        model = try MLModel(contentsOf: url, configuration: config)
        guard let (inName, inDesc) = model.modelDescription.inputDescriptionsByName.first,
              let (outName, outDesc) = model.modelDescription.outputDescriptionsByName.first,
              let inSize = inDesc.imageConstraint, let outSize = outDesc.imageConstraint
        else { throw NitidError.engineUnavailable("\(id.label) isn't an image-to-image model.") }
        input = try makeBuffer([:], width: inSize.pixelsWide, height: inSize.pixelsHigh, format: inSize.pixelFormatType)
        output = try makeBuffer([:], width: outSize.pixelsWide, height: outSize.pixelsHigh, format: outSize.pixelFormatType)
        (inputName, outputName, tileWidth, tileHeight, self.context) = (inName, outName, inSize.pixelsWide, inSize.pixelsHigh, context)
        factor = Double(outSize.pixelsWide) / Double(inSize.pixelsWide)
    }

    func upscale(_ tile: CIImage, colorSpace: CGColorSpace) throws -> CIImage {
        context.render(tile, to: input, bounds: CGRect(x: 0, y: 0, width: tileWidth, height: tileHeight), colorSpace: colorSpace)
        let options = MLPredictionOptions()
        options.outputBackings = [outputName: output]
        _ = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: input)]), options: options)
        return CIImage(cvPixelBuffer: output, options: [.colorSpace: colorSpace])
    }
}
