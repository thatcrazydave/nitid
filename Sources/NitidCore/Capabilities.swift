// What this Mac can do, asked of the system at run time so every dropdown lists exactly what the chip offers:
// Apple's scalers and their scale factors, the bundled Core ML models, and the hardware video encoders.
import CoreML
import Foundation
import VideoToolbox

public struct MachineInfo: Sendable {
    public let chip: String
    public let memoryGB: Int
    public let macOS: String
    public let neuralEngineCores: Int?
    public let appleSilicon: Bool
}

public enum ModelState: Equatable, Sendable {
    case ready, needsDownload, downloading(Double), missing, unsupported
}

public struct EngineInfo: Identifiable, Sendable {
    public let id: EngineID
    public let device: String
    public let nativeScales: [Double]
    public let state: ModelState
    public let note: String
    public var usable: Bool { state == .ready }
}

public enum NitidError: LocalizedError, Equatable {
    case unreadable(String), engineUnavailable(String), modelNotReady(String), tooLarge(String)
    case writeFailed(String), cancelled, video(String)

    public var errorDescription: String? {
        switch self {
        case .unreadable(let s), .engineUnavailable(let s), .modelNotReady(let s), .tooLarge(let s),
             .writeFailed(let s), .video(let s): return s
        case .cancelled: return "Stopped."
        }
    }
}

public enum Capabilities {
    public static func machine() -> MachineInfo {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var chars = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("machdep.cpu.brand_string", &chars, &size, nil, 0)
        var cores: Int?
        if #available(macOS 14.0, *) {
            cores = MLComputeDevice.allComputeDevices.compactMap { device -> Int? in
                if case .neuralEngine(let ane) = device { return ane.totalCoreCount }
                return nil
            }.first
        }
        #if arch(arm64)
        let arm = true
        #else
        let arm = false
        #endif
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return MachineInfo(chip: String(cString: chars), memoryGB: Int(ProcessInfo.processInfo.physicalMemory >> 30),
                           macOS: "\(v.majorVersion).\(v.minorVersion)", neuralEngineCores: cores, appleSilicon: arm)
    }

    public static func engines() -> [EngineInfo] { EngineID.allCases.map(engine) }

    public static func engine(_ id: EngineID) -> EngineInfo {
        let arm = machine().appleSilicon
        switch id {
        case .appleSR:
            #if compiler(>=6.2)
            guard #available(macOS 26.0, *), VTSuperResolutionScalerConfiguration.isSupported else {
                return EngineInfo(id: id, device: "Neural Engine", nativeScales: [], state: .unsupported, note: "Needs macOS 26 on Apple silicon.")
            }
            return EngineInfo(id: id, device: "Neural Engine", nativeScales: VTSuperResolutionScalerConfiguration.supportedScaleFactors.map(Double.init),
                              state: AppleModels.state(.image), note: "Apple's highest-quality model.")
            #else
            return EngineInfo(id: id, device: "Neural Engine", nativeScales: [], state: .unsupported, note: "Built without the macOS 26 SDK.")
            #endif
        case .appleFast:
            #if compiler(>=6.2)
            guard #available(macOS 26.0, *), VTLowLatencySuperResolutionScalerConfiguration.isSupported else {
                return EngineInfo(id: id, device: "Neural Engine", nativeScales: [], state: .unsupported, note: "Needs macOS 26 on Apple silicon.")
            }
            return EngineInfo(id: id, device: "Neural Engine", nativeScales: FastScaler.scales(), state: .ready,
                              note: "Quicker and cooler, a little less detail.")
            #else
            return EngineInfo(id: id, device: "Neural Engine", nativeScales: [], state: .unsupported, note: "Built without the macOS 26 SDK.")
            #endif
        case .esrganPhoto, .esrganArt, .esrganFast:
            let found = ModelStore.url(for: id) != nil
            let note = id == .esrganPhoto ? "Open model for photos." : id == .esrganArt ? "Open model for drawings and anime." : "Small open model, quick."
            return EngineInfo(id: id, device: arm ? "Neural Engine" : "GPU", nativeScales: [4], state: found ? .ready : .missing, note: note)
        case .lanczos:
            return EngineInfo(id: id, device: "GPU", nativeScales: [], state: .ready, note: "Classic resampling, no model.")
        case .none:
            return EngineInfo(id: id, device: "—", nativeScales: [], state: .ready, note: "Keeps the size; converts, denoises or sharpens.")
        }
    }

    /// Scales offered in the dropdown for an engine.
    public static func scaleChoices(for id: EngineID) -> [Double] {
        switch id {
        case .none: return [1]
        case .lanczos: return [1.25, 1.5, 2, 3, 4, 6, 8]
        default: return [1.5, 2, 3, 4, 6, 8, 16]
        }
    }

    /// Splits a target scale into model passes plus one final resample. The first pass always runs the chosen model;
    /// later passes run it only when they overshoot by at most 1.5×, otherwise Lanczos finishes the remainder.
    public static func passes(target: Double, native: [Double]) -> (model: [Double], resample: Double) {
        guard !native.isEmpty, target > 1.0001 else { return ([], target) }
        var remaining = target, model: [Double] = []
        while remaining > 1.0001 {
            let over = native.filter { $0 >= remaining - 1e-6 }.min()
            if let f = over {
                if model.isEmpty || f / remaining <= 1.5 { model.append(f); remaining /= f }
                break
            }
            let f = native.max()!
            model.append(f)
            remaining /= f
        }
        return (model, remaining)
    }
}

/// Apple's downloadable super-resolution models: one for still images, one for video.
public enum AppleModels {
    public enum Kind: Sendable { case image, video }

    public static func state(_ kind: Kind) -> ModelState {
        #if compiler(>=6.2)
        guard #available(macOS 26.0, *), let c = config(kind) else { return .unsupported }
        switch c.configurationModelStatus {
        case .ready: return .ready
        case .downloading: return .downloading(Double(c.configurationModelPercentageAvailable))
        default: return .needsDownload
        }
        #else
        return .unsupported
        #endif
    }

    /// Downloads through the system. A failed download can still leave the model installed, so the status decides.
    public static func download(_ kind: Kind, progress: @escaping @Sendable (Double) -> Void) async throws {
        #if compiler(>=6.2)
        guard #available(macOS 26.0, *), let c = config(kind) else { throw NitidError.engineUnavailable("This Mac can't run Apple's model.") }
        if c.configurationModelStatus == .ready { return }
        let poll = Task {
            while !Task.isCancelled {
                progress(Double(c.configurationModelPercentageAvailable))
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        defer { poll.cancel() }
        let failure: Error? = await withCheckedContinuation { done in
            c.downloadConfigurationModel { done.resume(returning: $0) }
        }
        if c.configurationModelStatus == .ready { progress(1); return }
        throw NitidError.modelNotReady("Apple's model didn't finish downloading (\(failure?.localizedDescription ?? "no reason given")). Check the connection and try again.")
        #else
        throw NitidError.engineUnavailable("This build was compiled without the macOS 26 SDK.")
        #endif
    }

    #if compiler(>=6.2)
    @available(macOS 26.0, *)
    static func config(_ kind: Kind) -> VTSuperResolutionScalerConfiguration? {
        let scale = VTSuperResolutionScalerConfiguration.supportedScaleFactors.first ?? 4
        return kind == .image
            ? VTSuperResolutionScalerConfiguration(frameWidth: 256, frameHeight: 256, scaleFactor: scale, inputType: .image,
                                                   usePrecomputedFlow: false, qualityPrioritization: .normal, revision: VTSuperResolutionScalerConfiguration.defaultRevision)
            : VTSuperResolutionScalerConfiguration(frameWidth: 1920, frameHeight: 1080, scaleFactor: scale, inputType: .video,
                                                   usePrecomputedFlow: false, qualityPrioritization: .normal, revision: VTSuperResolutionScalerConfiguration.defaultRevision)
    }
    #endif
}

/// Finds the compiled Core ML models: inside the app, or in `NITID_MODELS` for the command line and tests.
public enum ModelStore {
    static func fileName(_ id: EngineID) -> String? {
        switch id {
        case .esrganPhoto: return "RealESRGAN_x4plus"
        case .esrganArt: return "RealESRGAN_x4plus_anime_6B"
        case .esrganFast: return "realesr-general-x4v3"
        default: return nil
        }
    }

    public static func url(for id: EngineID) -> URL? {
        guard let name = fileName(id) else { return nil }
        let dirs = [ProcessInfo.processInfo.environment["NITID_MODELS"].map { URL(fileURLWithPath: $0) },
                    Bundle.main.resourceURL?.appendingPathComponent("Models")].compactMap { $0 }
        return dirs.map { $0.appendingPathComponent("\(name).mlmodelc") }.first { FileManager.default.fileExists(atPath: $0.path) }
    }
}

/// Hardware video encoders and the largest frame each accepts, found by asking VideoToolbox once per codec.
public enum VideoCaps {
    private static let cache = NSCache<NSString, NSNumber>()

    public static func codecType(_ c: VideoCodec) -> CMVideoCodecType {
        switch c {
        case .hevc, .hevc10: return kCMVideoCodecType_HEVC
        case .h264: return kCMVideoCodecType_H264
        case .prores422: return kCMVideoCodecType_AppleProRes422
        case .prores422HQ: return kCMVideoCodecType_AppleProRes422HQ
        case .prores422LT: return kCMVideoCodecType_AppleProRes422LT
        case .prores4444: return kCMVideoCodecType_AppleProRes4444
        }
    }

    public static func hardwareAccepts(_ c: VideoCodec, width: Int, height: Int) -> Bool {
        let key = "\(c.rawValue)-\(width)x\(height)" as NSString
        if let hit = cache.object(forKey: key) { return hit.boolValue }
        var session: VTCompressionSession?
        let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true] as CFDictionary
        let ok = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: codecType(c),
                                            encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                            outputCallback: nil, refcon: nil, compressionSessionOut: &session) == noErr
        if let session { VTCompressionSessionInvalidate(session) }
        cache.setObject(NSNumber(value: ok), forKey: key)
        return ok
    }

    public static func available() -> [VideoCodec] { VideoCodec.allCases.filter { hardwareAccepts($0, width: 1920, height: 1080) } }
}
