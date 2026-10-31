// The choices a person makes in the app's dropdowns, shared by the app, the command line and the tests.
// Labels live here so every surface names an option the same way.
import Foundation

public enum EngineID: String, Codable, CaseIterable, Identifiable, Sendable {
    case appleSR, appleFast, esrganPhoto, esrganArt, esrganFast, lanczos, none
    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .appleSR: return "Apple Super Resolution"
        case .appleFast: return "Apple Fast Super Resolution"
        case .esrganPhoto: return "Real-ESRGAN Photo"
        case .esrganArt: return "Real-ESRGAN Illustration"
        case .esrganFast: return "Real-ESRGAN Fast"
        case .lanczos: return "Lanczos (no model)"
        case .none: return "None (convert only)"
        }
    }

    public var isCoreML: Bool { self == .esrganPhoto || self == .esrganArt || self == .esrganFast }
}

public enum ComputeChoice: String, Codable, CaseIterable, Identifiable, Sendable {
    case neuralEngine, gpu, cpu, all
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .neuralEngine: return "Neural Engine (coolest)"
        case .gpu: return "GPU"
        case .cpu: return "CPU only"
        case .all: return "Neural Engine + GPU + CPU"
        }
    }
}

public enum Strength: Int, Codable, CaseIterable, Identifiable, Sendable {
    case off, light, medium, strong
    public var id: Int { rawValue }
    public var label: String { ["Off", "Light", "Medium", "Strong"][rawValue] }
}

public enum ImageFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case same, heic, jpeg, png, tiff
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .same: return "Same as original"
        case .heic: return "HEIC (media engine)"
        case .jpeg: return "JPEG"
        case .png: return "PNG"
        case .tiff: return "TIFF"
        }
    }
    public var isLossy: Bool { self == .heic || self == .jpeg }
}

public enum MetadataChoice: String, Codable, CaseIterable, Identifiable, Sendable {
    case keep, noLocation, strip
    public var id: String { rawValue }
    public var label: String { ["Keep all", "Keep, remove location", "Remove all"][Self.allCases.firstIndex(of: self)!] }
}

public enum PowerMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case cool, balanced, fast
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .cool: return "Cool and quiet"
        case .balanced: return "Balanced"
        case .fast: return "Fastest"
        }
    }
    /// The thermal state at which work pauses between tiles or frames until the Mac cools.
    var pauseAt: ProcessInfo.ThermalState {
        switch self {
        case .cool: return .fair
        case .balanced: return .serious
        case .fast: return .critical
        }
    }
}

public enum VideoCodec: String, Codable, CaseIterable, Identifiable, Sendable {
    case hevc, hevc10, h264, prores422, prores422HQ, prores422LT, prores4444
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .hevc: return "HEVC 8-bit"
        case .hevc10: return "HEVC 10-bit"
        case .h264: return "H.264"
        case .prores422: return "ProRes 422"
        case .prores422HQ: return "ProRes 422 HQ"
        case .prores422LT: return "ProRes 422 LT"
        case .prores4444: return "ProRes 4444"
        }
    }
    public var isProRes: Bool { rawValue.hasPrefix("prores") }
}

/// The longest edge a video may come out at; `.native` keeps whatever the scale gives.
public enum VideoFit: Int, Codable, CaseIterable, Identifiable, Sendable {
    case native = 0, k8 = 7680, k4 = 3840, q1440 = 2560, p1080 = 1920
    public var id: Int { rawValue }
    public var label: String {
        switch self {
        case .native: return "Full scale"
        case .k8: return "Fit 8K (7680)"
        case .k4: return "Fit 4K (3840)"
        case .q1440: return "Fit 1440p (2560)"
        case .p1080: return "Fit 1080p (1920)"
        }
    }
}

public struct JobSettings: Codable, Equatable, Sendable {
    public var engine: EngineID = .appleSR
    public var scale: Double = 4
    public var compute: ComputeChoice = .neuralEngine
    public var denoise: Strength = .off
    public var sharpen: Strength = .off
    public var format: ImageFormat = .same
    public var quality: Double = 0.9
    public var sixteenBit = false
    public var metadata: MetadataChoice = .keep
    public var power: PowerMode = .balanced
    public var videoCodec: VideoCodec = .hevc
    public var videoFit: VideoFit = .native
    public var videoQuality: Double = 0.8

    public init() {}
}
