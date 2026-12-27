// One video from file to file: the media engine decodes, the chosen model scales each frame, the media engine
// encodes, and audio is copied untouched. Apple's video model also sees the previous frame, which keeps detail steady.
import AVFoundation
import CoreImage
import Foundation
import VideoToolbox

public struct VideoPlan: Sendable {
    public let width: Int
    public let height: Int
    public let outWidth: Int
    public let outHeight: Int
    public let fps: Double
    public let seconds: Double
    public let codec: VideoCodec
    public let fileType: AVFileType
}

public enum VideoJob {
    public static let extensions: Set<String> = ["mov", "mp4", "m4v"]

    struct Source {
        let asset: AVURLAsset
        let video: AVAssetTrack
        let audio: [AVAssetTrack]
        let audioFormats: [CMFormatDescription?]
        let size: CGSize
        let transform: CGAffineTransform
        let fps: Double
        let duration: CMTime
        let format: CMFormatDescription?
    }

    static func blocking<T>(_ work: @escaping () async throws -> T) throws -> T {
        let done = DispatchSemaphore(value: 0)
        var result: Result<T, Error>!
        Task.detached {
            do { result = .success(try await work()) } catch { result = .failure(error) }
            done.signal()
        }
        done.wait()
        return try result.get()
    }

    static func load(_ url: URL) throws -> Source {
        let asset = AVURLAsset(url: url)
        guard let video = try? blocking({ try await asset.loadTracks(withMediaType: .video).first }) else {
            throw NitidError.unreadable("\(url.lastPathComponent) has no video this Mac can read.")
        }
        let audio = (try? blocking { try await asset.loadTracks(withMediaType: .audio) }) ?? []
        let audioFormats = try audio.map { track in try blocking { try await track.load(.formatDescriptions).first } }
        let (size, transform, fps, formats) = try blocking { try await video.load(.naturalSize, .preferredTransform, .nominalFrameRate, .formatDescriptions) }
        let duration = try blocking { try await asset.load(.duration) }
        return Source(asset: asset, video: video, audio: audio, audioFormats: audioFormats, size: size, transform: transform, fps: Double(fps),
                      duration: duration, format: formats.first)
    }

    static func isHDR(_ format: CMFormatDescription?) -> Bool {
        guard let format, let tf = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String else { return false }
        return tf == kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String || tf == kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String
    }

    public static func plan(_ input: URL, settings: JobSettings) throws -> VideoPlan {
        try plan(load(input), settings: settings)
    }

    static func plan(_ s: Source, settings: JobSettings) throws -> VideoPlan {
        let w = Int(s.size.width), h = Int(s.size.height)
        if settings.engine == .appleSR, max(w, h) > 1920 || min(w, h) > 1080 {
            throw NitidError.engineUnavailable("Apple's video model takes up to 1920×1080; this video is \(w)×\(h). Use Apple Fast or Real-ESRGAN.")
        }
        let scale = settings.engine == .none ? 1 : settings.scale
        var ow = Double(w) * scale, oh = Double(h) * scale
        if settings.videoFit != .native, max(ow, oh) > Double(settings.videoFit.rawValue) {
            let k = Double(settings.videoFit.rawValue) / max(ow, oh)
            (ow, oh) = (ow * k, oh * k)
        }
        let even = { (v: Double) in max(2, Int(v.rounded()) / 2 * 2) }
        // 8-bit codecs would band HDR, so HDR sources move to 10-bit HEVC.
        let codec = isHDR(s.format) && (settings.videoCodec == .hevc || settings.videoCodec == .h264) ? .hevc10 : settings.videoCodec
        let (outW, outH) = (even(ow), even(oh))
        guard VideoCaps.hardwareAccepts(codec, width: outW, height: outH) else {
            throw NitidError.tooLarge("\(outW)×\(outH) is larger than this Mac's \(codec.label) encoder takes. Pick a Fit size or a smaller scale.")
        }
        let pcm = s.audioFormats.contains { $0.map { CMFormatDescriptionGetMediaSubType($0) == kAudioFormatLinearPCM } ?? false }
        return VideoPlan(width: w, height: h, outWidth: outW, outHeight: outH, fps: s.fps, seconds: s.duration.seconds,
                         codec: codec, fileType: codec.isProRes || pcm ? .mov : .mp4)
    }

    @discardableResult
    public static func run(_ input: URL, to directory: URL, settings: JobSettings, control: JobControl,
                           progress: (JobProgress) -> Void) throws -> URL {
        let source = try load(input)
        let plan = try plan(source, settings: settings)
        let context = ImageJob.makeContext(settings.power)
        let scaler = try FrameScaler(settings: settings, width: plan.width, height: plan.height, context: context)

        let reader = try AVAssetReader(asset: source.asset)
        let tenBit = (source.format.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent) as? Int } ?? 8) > 8
        let videoOut = AVAssetReaderTrackOutput(track: source.video, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        videoOut.alwaysCopiesSampleData = false
        reader.add(videoOut)
        let audioOuts = source.audio.map { AVAssetReaderTrackOutput(track: $0, outputSettings: nil) }
        audioOuts.forEach(reader.add)

        let ext = plan.fileType == .mov ? "mov" : "mp4"
        let temp = directory.appendingPathComponent(".nitid-\(UUID().uuidString).\(ext)")
        let writer = try AVAssetWriter(outputURL: temp, fileType: plan.fileType)
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: writerSettings(plan, source: source, quality: settings.videoQuality))
        videoIn.expectsMediaDataInRealTime = false
        videoIn.transform = source.transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: encoderFormat(plan.codec),
            kCVPixelBufferWidthKey as String: plan.outWidth, kCVPixelBufferHeightKey as String: plan.outHeight,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        writer.add(videoIn)
        let audioIns = source.audioFormats.map { format -> AVAssetWriterInput in
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: format)
            input.expectsMediaDataInRealTime = false
            writer.add(input)
            return input
        }

        func cleanUp() {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: temp)
        }
        guard reader.startReading() else { cleanUp(); throw NitidError.video("Couldn't read \(input.lastPathComponent): \(reader.error?.localizedDescription ?? "unknown error").") }
        guard writer.startWriting() else { cleanUp(); throw NitidError.video("Couldn't start the \(plan.codec.label) file: \(writer.error?.localizedDescription ?? "unknown error").") }
        writer.startSession(atSourceTime: .zero)

        // One thread feeds every track in turn, so the writer always gets the interleaving it waits for.
        var videoDone = false, audioDone = Array(repeating: false, count: audioIns.count), frames = 0
        let total = max(1, Int((plan.seconds * plan.fps).rounded())), started = Date()
        do {
            while !videoDone || audioDone.contains(false) {
                var moved = false
                if !videoDone, videoIn.isReadyForMoreMediaData {
                    if let sample = videoOut.copyNextSampleBuffer(), let frame = CMSampleBufferGetImageBuffer(sample) {
                        try control.checkpoint(settings.power) { progress(JobProgress(fraction: Double(frames) / Double(total), status: $0)) }
                        let time = CMSampleBufferGetPresentationTimeStamp(sample)
                        guard let pool = adaptor.pixelBufferPool else { throw NitidError.video("The encoder has no frames to write into.") }
                        var out: CVPixelBuffer?
                        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
                        guard let out else { throw NitidError.video("Out of memory for a \(plan.outWidth)×\(plan.outHeight) frame.") }
                        try scaler.scale(frame, time: time, into: out, plan: plan, sharpen: settings.sharpen)
                        guard adaptor.append(out, withPresentationTime: time) else { throw NitidError.video("The encoder stopped: \(writer.error?.localizedDescription ?? "unknown error").") }
                        frames += 1
                        progress(JobProgress(fraction: min(0.99, Double(frames) / Double(total)), status: "Frame \(frames) of \(total)" + JobProgress.left(since: started, done: frames, total: total)))
                    } else {
                        videoIn.markAsFinished()
                        videoDone = true
                    }
                    moved = true
                }
                for (k, input) in audioIns.enumerated() where !audioDone[k] && input.isReadyForMoreMediaData {
                    if let sample = audioOuts[k].copyNextSampleBuffer() { input.append(sample) } else { input.markAsFinished(); audioDone[k] = true }
                    moved = true
                }
                if reader.status == .failed { throw NitidError.video("Reading stopped: \(reader.error?.localizedDescription ?? "unknown error").") }
                if !moved { usleep(1000) }
            }
        } catch {
            cleanUp()
            throw error
        }
        let finished = DispatchSemaphore(value: 0)
        writer.finishWriting { finished.signal() }
        finished.wait()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: temp)
            throw NitidError.video("Saving the video failed: \(writer.error?.localizedDescription ?? "unknown error").")
        }
        let name = ImageJob.outputName(input, settings: settings, ext: ext)
        let final = ImageJob.uniqueURL(directory.appendingPathComponent(name))
        try FileManager.default.moveItem(at: temp, to: final)
        progress(JobProgress(fraction: 1, status: "Done"))
        return final
    }

    /// The pixel format each hardware encoder takes without converting on the CPU first.
    static func encoderFormat(_ codec: VideoCodec) -> OSType {
        switch codec {
        case .hevc, .h264: return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        case .hevc10: return kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        case .prores422, .prores422HQ, .prores422LT: return kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
        case .prores4444: return kCVPixelFormatType_4444AYpCbCr16
        }
    }

    static func writerSettings(_ plan: VideoPlan, source: Source, quality: Double) -> [String: Any] {
        let codec: AVVideoCodecType = [.hevc: .hevc, .hevc10: .hevc, .h264: .h264, .prores422: .proRes422, .prores422HQ: .proRes422HQ,
                                       .prores422LT: .proRes422LT, .prores4444: .proRes4444][plan.codec]!
        var colour: [String: Any] = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                     AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
        if let f = source.format {
            let pick = { (k: CFString) in CMFormatDescriptionGetExtension(f, extensionKey: k) as? String }
            if let p = pick(kCMFormatDescriptionExtension_ColorPrimaries) { colour[AVVideoColorPrimariesKey] = p }
            if let t = pick(kCMFormatDescriptionExtension_TransferFunction) { colour[AVVideoTransferFunctionKey] = t }
            if let m = pick(kCMFormatDescriptionExtension_YCbCrMatrix) { colour[AVVideoYCbCrMatrixKey] = m }
        }
        var settings: [String: Any] = [AVVideoCodecKey: codec, AVVideoWidthKey: plan.outWidth, AVVideoHeightKey: plan.outHeight, AVVideoColorPropertiesKey: colour]
        if !plan.codec.isProRes {
            // Bits per pixel per frame: about 0.1 at the default quality, which is 25 Mbps for 4K30 HEVC.
            let bpp = (plan.codec == .h264 ? 1.6 : 1) * (0.02 + 0.1 * quality)
            var compression: [String: Any] = [AVVideoAverageBitRateKey: Int(Double(plan.outWidth * plan.outHeight) * max(plan.fps, 1) * bpp),
                                              AVVideoExpectedSourceFrameRateKey: max(plan.fps, 1), AVVideoMaxKeyFrameIntervalDurationKey: 2]
            if plan.codec == .hevc10 { compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String }
            settings[AVVideoCompressionPropertiesKey] = compression
        }
        return settings
    }
}

/// Scales one decoded frame into an encoder frame, with whichever engine was chosen.
final class FrameScaler {
    private let settings: JobSettings
    private let context: CIContext
    private let factor: Double
    private let tiled: TileEngine?
    private let temporal: AnyObject?
    private let turn: Bool

    init(settings: JobSettings, width: Int, height: Int, context: CIContext) throws {
        (self.settings, self.context) = (settings, context)
        let native = Capabilities.engine(settings.engine).nativeScales
        factor = settings.engine.hasModel ? (Capabilities.passes(target: settings.scale, native: native).model.first ?? 1) : 1
        // Apple's video model takes landscape up to 1920×1080, so portrait frames are turned for it and back.
        turn = settings.engine == .appleSR && height > width
        let (w, h) = turn ? (height, width) : (width, height)
        if settings.engine == .appleSR {
            #if compiler(>=6.2)
            guard #available(macOS 26.0, *) else { throw NitidError.engineUnavailable("Apple Super Resolution needs macOS 26.") }
            temporal = try VideoSRScaler(width: w, height: h, context: context)
            tiled = nil
            #else
            throw NitidError.engineUnavailable("This build was compiled without the macOS 26 SDK.")
            #endif
        } else if settings.engine.hasModel {
            tiled = try Engines.make(settings.engine, factor: factor, width: w, height: h, compute: settings.compute, context: context)
            temporal = nil
        } else {
            (tiled, temporal) = (nil, nil)
        }
    }

    func scale(_ frame: CVPixelBuffer, time: CMTime, into out: CVPixelBuffer, plan: VideoPlan, sharpen: Strength) throws {
        let colorSpace = CVImageBufferGetColorSpace(frame)?.takeUnretainedValue() ?? CGColorSpace(name: CGColorSpace.itur_709)!
        var image = CIImage(cvPixelBuffer: frame)
        if turn { image = image.oriented(.right) }
        image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        var canvas: Canvas?
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), let sr = temporal as? VideoSRScaler {
            image = try sr.scale(image, time: time, colorSpace: colorSpace)
        } else if let engine = tiled {
            if Int(image.extent.width) == engine.tileWidth, Int(image.extent.height) == engine.tileHeight {
                image = try engine.upscale(image, colorSpace: colorSpace)
            } else {
                canvas = try Tiler.pass(image, engine: engine, colorSpace: colorSpace, sixteen: tenBit(frame), context: context, tileDone: {}, checkpoint: {})
                image = canvas!.image(colorSpace: colorSpace)
            }
        }
        #else
        if let engine = tiled {
            if Int(image.extent.width) == engine.tileWidth, Int(image.extent.height) == engine.tileHeight {
                image = try engine.upscale(image, colorSpace: colorSpace)
            } else {
                canvas = try Tiler.pass(image, engine: engine, colorSpace: colorSpace, sixteen: tenBit(frame), context: context, tileDone: {}, checkpoint: {})
                image = canvas!.image(colorSpace: colorSpace)
            }
        }
        #endif
        if turn { image = image.oriented(.left) }
        image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        image = ImageJob.sharpen(ImageJob.resample(image, width: plan.outWidth, height: plan.outHeight), sharpen)
        CVBufferPropagateAttachments(frame, out)
        // The canvas backs `image`, so it has to outlive the render.
        withExtendedLifetime(canvas) {
            context.render(image, to: out, bounds: CGRect(x: 0, y: 0, width: plan.outWidth, height: plan.outHeight), colorSpace: colorSpace)
        }
    }

    private func tenBit(_ frame: CVPixelBuffer) -> Bool {
        CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    }
}

#if compiler(>=6.2)
/// Apple's video super resolution: each frame is scaled with the one before it, so fine detail doesn't shimmer.
@available(macOS 26.0, *)
final class VideoSRScaler {
    private let processor = VTFrameProcessor()
    private let inputs: [CVPixelBuffer]
    private let outputs: [CVPixelBuffer]
    private let context: CIContext
    private let width: Int
    private let height: Int
    private var count = 0

    init(width: Int, height: Int, context: CIContext) throws {
        let scale = VTSuperResolutionScalerConfiguration.supportedScaleFactors.max() ?? 4
        guard let config = VTSuperResolutionScalerConfiguration(frameWidth: width, frameHeight: height, scaleFactor: scale, inputType: .video,
                                                                usePrecomputedFlow: false, qualityPrioritization: .normal,
                                                                revision: VTSuperResolutionScalerConfiguration.defaultRevision)
        else { throw NitidError.engineUnavailable("Apple's video model takes frames up to 1920×1080; this one is \(width)×\(height). Use Apple Fast or Real-ESRGAN.") }
        guard config.configurationModelStatus == .ready else { throw NitidError.modelNotReady("Download Apple's video model first.") }
        let format = config.supportedPixelFormats.first ?? kCVPixelFormatType_64RGBAHalf
        inputs = try (0..<2).map { _ in try makeBuffer(config.sourcePixelBufferAttributes, width: width, height: height, format: format) }
        outputs = try (0..<2).map { _ in try makeBuffer(config.destinationPixelBufferAttributes, width: width * scale, height: height * scale, format: format) }
        try processor.startSession(configuration: config)
        (self.context, self.width, self.height) = (context, width, height)
    }

    deinit { processor.endSession() }

    func scale(_ image: CIImage, time: CMTime, colorSpace: CGColorSpace) throws -> CIImage {
        let i = count % 2, p = 1 - i
        context.render(image, to: inputs[i], bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: colorSpace)
        let first = count == 0
        guard let source = VTFrameProcessorFrame(buffer: inputs[i], presentationTimeStamp: time),
              let destination = VTFrameProcessorFrame(buffer: outputs[i], presentationTimeStamp: time),
              let parameters = VTSuperResolutionScalerParameters(
                  sourceFrame: source,
                  previousFrame: first ? nil : VTFrameProcessorFrame(buffer: inputs[p], presentationTimeStamp: previous),
                  previousOutputFrame: first ? nil : VTFrameProcessorFrame(buffer: outputs[p], presentationTimeStamp: previous),
                  opticalFlow: nil, submissionMode: first ? .random : .sequential, destinationFrame: destination)
        else { throw NitidError.video("Apple's video model rejected a frame.") }
        try processor.runToCompletion(parameters)
        count += 1
        previous = time
        return CIImage(cvPixelBuffer: outputs[i], options: [.colorSpace: colorSpace])
    }

    private var previous = CMTime.zero
}
#endif
