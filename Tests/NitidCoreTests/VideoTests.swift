// The video pipeline end to end on clips made here: size, frame count, sound, rotation and encoder limits.
import AVFoundation
@testable import NitidCore
import XCTest

final class VideoPipelineTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("nitid-video-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    /// A clip of `frames` frames at 30 fps with a moving bar, one second of 48 kHz PCM sound, and an optional rotation.
    func clip(_ name: String, width: Int, height: Int, frames: Int = 30, transform: CGAffineTransform = .identity) throws -> URL {
        let url = dir.appendingPathComponent(name)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height])
        video.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        var asbd = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                                               mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: format)
        writer.add(video)
        writer.add(audio)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for n in 0..<frames {
            while !video.isReadyForMoreMediaData { usleep(1000) }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
            let buffer = try XCTUnwrap(pb)
            CVPixelBufferLockBaseAddress(buffer, [])
            let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<height {
                for x in 0..<width {
                    let bar = abs(x - n * width / frames) < width / 10
                    let p = base + y * row + x * 4
                    (p[0], p[1], p[2], p[3]) = (bar ? 255 : 60, bar ? 255 : 90, bar ? 255 : UInt8(y * 255 / height), 255)
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(n), timescale: 30)))
        }
        // One second of a 440 Hz tone.
        let samples = (0..<48000).map { Int16(8000 * sin(Double($0) * 2 * .pi * 440 / 48000)) }
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: samples.count * 2, blockAllocator: nil, customBlockSource: nil,
                                           offsetToData: 0, dataLength: samples.count * 2, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        samples.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: samples.count * 2) }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: format!, sampleCount: samples.count,
                                                             presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &sample)
        while !audio.isReadyForMoreMediaData { usleep(1000) }
        XCTAssertTrue(audio.append(try XCTUnwrap(sample)))
        video.markAsFinished()
        audio.markAsFinished()
        let done = expectation(description: "written")
        writer.finishWriting { done.fulfill() }
        wait(for: [done], timeout: 30)
        XCTAssertEqual(writer.status, .completed, writer.error?.localizedDescription ?? "")
        return url
    }

    struct Probe { let width: Int; let height: Int; let frames: Int; let audioTracks: Int; let seconds: Double; let transform: CGAffineTransform }

    func probe(_ url: URL) throws -> Probe {
        let asset = AVURLAsset(url: url)
        let track = try XCTUnwrap(try VideoJob.blocking { try await asset.loadTracks(withMediaType: .video).first })
        let (size, transform) = try VideoJob.blocking { try await track.load(.naturalSize, .preferredTransform) }
        let audio = try VideoJob.blocking { try await asset.loadTracks(withMediaType: .audio) }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        reader.startReading()
        var frames = 0
        while let s = output.copyNextSampleBuffer() { frames += CMSampleBufferGetNumSamples(s) }
        let seconds = try VideoJob.blocking { try await asset.load(.duration) }.seconds
        return Probe(width: Int(size.width), height: Int(size.height), frames: frames, audioTracks: audio.count, seconds: seconds, transform: transform)
    }

    func run(_ url: URL, _ edit: (inout JobSettings) -> Void) throws -> URL {
        var s = JobSettings()
        s.engine = .lanczos
        s.scale = 2
        s.videoCodec = .hevc
        edit(&s)
        return try VideoJob.run(url, to: dir, settings: s, control: JobControl()) { _ in }
    }

    func testEveryFrameAndTheSoundComeThrough() throws {
        let src = try clip("bar.mov", width: 320, height: 180)
        let out = try run(src) { _ in }
        // PCM sound can't go in an MP4, so the result is a QuickTime file.
        XCTAssertEqual(out.pathExtension, "mov")
        let p = try probe(out)
        XCTAssertEqual(p.width, 640); XCTAssertEqual(p.height, 360)
        XCTAssertEqual(p.frames, 30)
        XCTAssertEqual(p.audioTracks, 1)
        XCTAssertEqual(p.seconds, 1, accuracy: 0.05)
    }

    func testFitShrinksToTheChosenEdgeAndRotationIsKept() throws {
        let src = try clip("turned.mov", width: 320, height: 180, frames: 6, transform: CGAffineTransform(rotationAngle: .pi / 2))
        let out = try run(src) { $0.scale = 8; $0.videoFit = .p1080 }
        let p = try probe(out)
        XCTAssertEqual(p.width, 1920); XCTAssertEqual(p.height, 1080)  // 2560 × 1440 fitted to a 1920 edge
        XCTAssertEqual(p.transform, try probe(src).transform)
    }

    func testEncoderLimitsAreCaughtBeforeWork() throws {
        let src = try clip("wide.mov", width: 1280, height: 720, frames: 2)
        var s = JobSettings()
        s.engine = .lanczos
        s.scale = 8
        s.videoCodec = .h264
        XCTAssertThrowsError(try VideoJob.plan(src, settings: s))  // 10240 × 5760 is past every H.264 encoder
    }

    func testAppleVideoModelSizeIsCheckedBeforeWork() throws {
        var s = JobSettings()
        s.engine = .appleSR
        s.scale = 2
        XCTAssertNoThrow(try VideoJob.plan(try clip("hd.mov", width: 1280, height: 720, frames: 1), settings: s))
        XCTAssertNoThrow(try VideoJob.plan(try clip("tall-hd.mov", width: 1080, height: 1920, frames: 1), settings: s))
        XCTAssertThrowsError(try VideoJob.plan(try clip("qhd.mov", width: 2560, height: 1440, frames: 1), settings: s))
    }

    func testStoppingDeletesThePartialFile() throws {
        let src = try clip("stop.mov", width: 160, height: 90, frames: 4)
        let control = JobControl()
        control.cancel()
        var s = JobSettings()
        s.engine = .lanczos
        XCTAssertThrowsError(try VideoJob.run(src, to: dir, settings: s, control: control) { _ in }) { XCTAssertEqual($0 as? NitidError, .cancelled) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), ["stop.mov"])
    }

    func testAppleFastScalesVideoOnTheNeuralEngine() throws {
        try XCTSkipUnless(Capabilities.engine(.appleFast).usable, "Apple Fast Super Resolution isn't on this Mac")
        let out = try run(try clip("fast.mov", width: 320, height: 180)) { $0.engine = .appleFast; $0.scale = 2 }
        let p = try probe(out)
        XCTAssertEqual(p.width, 640); XCTAssertEqual(p.frames, 30); XCTAssertEqual(p.audioTracks, 1)
    }

    func testAppleVideoModelKeepsPortraitUpright() throws {
        try XCTSkipUnless(Capabilities.engine(.appleSR).usable && AppleModels.state(.video) == .ready, "Apple's video model isn't ready on this Mac")
        let out = try run(try clip("tall.mov", width: 180, height: 320, frames: 4)) { $0.engine = .appleSR; $0.scale = 4 }
        let p = try probe(out)
        XCTAssertEqual(p.width, 720); XCTAssertEqual(p.height, 1280); XCTAssertEqual(p.frames, 4)
    }
}
