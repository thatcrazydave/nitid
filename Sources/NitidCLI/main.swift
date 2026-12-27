// nitid-cli: the app's engine from the terminal, for scripted batches and for measuring each engine.
//   nitid-cli caps                         what this Mac offers
//   nitid-cli download image|video         fetch Apple's model
//   nitid-cli [--engine appleSR] [--scale 4] [--format png] [--out DIR] [...] FILES
import Foundation
import NitidCore

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

/// `fail` where a value is expected, so a bad flag reads as `X(rawValue:) ?? bad("...")`.
func bad<T>(_ message: String) -> T { fail(message) }

func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
}

// Line-buffered so progress shows up as it happens when piped.
setvbuf(stdout, nil, _IOLBF, 0)
var args = Array(CommandLine.arguments.dropFirst())
if args.first == "caps" {
    let m = Capabilities.machine()
    print("\(m.chip), \(m.memoryGB) GB, macOS \(m.macOS), Neural Engine cores: \(m.neuralEngineCores.map(String.init) ?? "unknown")")
    for e in Capabilities.engines() { print("  \(e.id.rawValue): \(e.state) on \(e.device), native \(e.nativeScales) — \(e.note)") }
    print("  Apple video model: \(AppleModels.state(.video))")
    print("  hardware video encoders: \(VideoCaps.available().map(\.rawValue).joined(separator: ", "))")
    exit(0)
}
if args.first == "download" {
    let kind: AppleModels.Kind = args.dropFirst().first == "video" ? .video : .image
    let done = DispatchSemaphore(value: 0)
    var failure: String?
    Task {
        do {
            try await AppleModels.download(kind) { print(String(format: "  %.0f%%", $0 * 100)) }
            print("ready")
        } catch {
            failure = error.localizedDescription
        }
        done.signal()
    }
    done.wait()
    if let failure { fail(failure) }
    exit(0)
}

var settings = JobSettings()
var outDir: URL?
var files: [URL] = []
while !args.isEmpty {
    let a = args.removeFirst()
    func value() -> String { args.isEmpty ? bad("\(a) needs a value") : args.removeFirst() }
    switch a {
    case "--engine": settings.engine = EngineID(rawValue: value()) ?? bad("engines: \(EngineID.allCases.map(\.rawValue))")
    case "--scale": settings.scale = Double(value()) ?? bad("--scale takes a number")
    case "--compute": settings.compute = ComputeChoice(rawValue: value()) ?? bad("compute: \(ComputeChoice.allCases.map(\.rawValue))")
    case "--denoise": settings.denoise = Strength(rawValue: Int(value()) ?? -1) ?? bad("--denoise 0-3")
    case "--sharpen": settings.sharpen = Strength(rawValue: Int(value()) ?? -1) ?? bad("--sharpen 0-3")
    case "--format": settings.format = ImageFormat(rawValue: value()) ?? bad("formats: \(ImageFormat.allCases.map(\.rawValue))")
    case "--quality": settings.quality = Double(value()) ?? bad("--quality 0-1")
    case "--sixteen": settings.sixteenBit = true
    case "--metadata": settings.metadata = MetadataChoice(rawValue: value()) ?? bad("metadata: \(MetadataChoice.allCases.map(\.rawValue))")
    case "--power": settings.power = PowerMode(rawValue: value()) ?? bad("power: \(PowerMode.allCases.map(\.rawValue))")
    case "--codec": settings.videoCodec = VideoCodec(rawValue: value()) ?? bad("codecs: \(VideoCodec.allCases.map(\.rawValue))")
    case "--fit": settings.videoFit = VideoFit(rawValue: Int(value()) ?? -1) ?? bad("fit: \(VideoFit.allCases.map(\.rawValue))")
    case "--video-quality": settings.videoQuality = Double(value()) ?? bad("--video-quality 0-1")
    case "--out": outDir = URL(fileURLWithPath: value(), isDirectory: true)
    default: files.append(URL(fileURLWithPath: a))
    }
}
guard !files.isEmpty else { fail("usage: nitid-cli caps | download image|video | [options] FILES") }

var failures = 0
for file in files {
    let dir = outDir ?? file.deletingLastPathComponent()
    let start = Date(), cpu0 = cpuSeconds()
    var last = -1
    do {
        let report: (JobProgress) -> Void = { p in
            let step = Int(p.fraction * 10)
            if step != last { last = step; print(String(format: "  %3.0f%%  %@", p.fraction * 100, p.status)) }
        }
        let isVideo = VideoJob.extensions.contains(file.pathExtension.lowercased())
        let out = isVideo ? try VideoJob.run(file, to: dir, settings: settings, control: JobControl(), progress: report)
                          : try ImageJob.run(file, to: dir, settings: settings, control: JobControl(), progress: report)
        let wall = Date().timeIntervalSince(start), cpu = cpuSeconds() - cpu0
        print(String(format: "%@ -> %@  %.2f s, CPU %.2f s (%.0f%% of one core)", file.lastPathComponent, out.path, wall, cpu, 100 * cpu / wall))
    } catch {
        failures += 1
        print("\(file.lastPathComponent): \(error.localizedDescription)")
    }
}
exit(failures == 0 ? 0 : 1)
