// The app's state: the queue, the chosen settings (kept between launches) and the one job running at a time.
// Work runs on its own thread at the power mode's priority; the window only ever reads published state.
import AppKit
import NitidCore
import SwiftUI

public struct QueueItem: Identifiable {
    public enum Kind: Sendable { case image, video }
    public enum State: Equatable {
        case waiting, working(Double, String), done(URL, Double), failed(String), stopped
    }

    public let id = UUID()
    public let url: URL
    public let kind: Kind
    public var plan = ""
    public var problem: String?
    public var state = State.waiting

    public var isDone: Bool { if case .done = state { return true } else { return false } }
}

@MainActor
public final class AppModel: ObservableObject {
    @Published public var settings: JobSettings { didSet { if settings != oldValue { save(); replan() } } }
    @Published var outputFolder: URL? { didSet { UserDefaults.standard.set(outputFolder?.path, forKey: "outputFolder") } }
    @Published public private(set) var items: [QueueItem] = []
    @Published var selection = Set<QueueItem.ID>()
    @Published private(set) var machine = Capabilities.machine()
    @Published private(set) var engines = Capabilities.engines()
    @Published private(set) var videoModel = AppleModels.state(.video)
    @Published private(set) var downloading: [AppleModels.Kind: Double] = [:]
    @Published public private(set) var running = false
    @Published private(set) var thermal = ProcessInfo.processInfo.thermalState
    @Published var notice: String?

    let codecs = VideoCaps.available()
    private var control: JobControl?
    private var activity: NSObjectProtocol?
    private var planGeneration = 0

    public init() {
        let saved = UserDefaults.standard.data(forKey: "settings").flatMap { try? JSONDecoder().decode(JobSettings.self, from: $0) }
        settings = saved ?? JobSettings()
        outputFolder = UserDefaults.standard.string(forKey: "outputFolder").map { URL(fileURLWithPath: $0, isDirectory: true) }
        if !engine.usable, let usable = engines.first(where: \.usable), saved == nil { settings.engine = usable.id }
        NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.thermal = ProcessInfo.processInfo.thermalState }
        }
    }

    var engine: EngineInfo { engines.first { $0.id == settings.engine } ?? Capabilities.engine(settings.engine) }
    var waiting: Int { items.filter { !$0.isDone && $0.problem == nil }.count }

    public var startBlocker: String? {
        if running { return nil }
        if waiting == 0 { return items.isEmpty ? "Add photos or videos first." : "Nothing left to do." }
        switch engine.state {
        case .ready: break
        case .needsDownload, .downloading: return "Download \(settings.engine.label)'s model first."
        case .missing: return "\(settings.engine.label) isn't in this copy of the app."
        case .unsupported: return "\(settings.engine.label) needs macOS 26 on Apple silicon."
        }
        if settings.engine == .appleSR, videoModel != .ready, items.contains(where: { $0.kind == .video && !$0.isDone }) {
            return "Download Apple's video model first."
        }
        return nil
    }

    func choose(_ id: EngineID) {
        var s = settings
        s.engine = id
        let choices = Capabilities.scaleChoices(for: id)
        if !choices.contains(s.scale) { s.scale = choices.contains(4) ? 4 : choices.last ?? 1 }
        settings = s
    }

    // MARK: Queue

    public func add(_ urls: [URL]) {
        let known = Set(items.map(\.url))
        var found: [URL] = []
        for url in urls {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])
                while let file = walker?.nextObject() as? URL { found.append(file) }
            } else {
                found.append(url)
            }
        }
        let fresh = found.compactMap { url -> QueueItem? in
            let ext = url.pathExtension.lowercased()
            guard !known.contains(url) else { return nil }
            if ImageJob.extensions.contains(ext) { return QueueItem(url: url, kind: .image) }
            if VideoJob.extensions.contains(ext) { return QueueItem(url: url, kind: .video) }
            return nil
        }
        if fresh.isEmpty, !found.isEmpty { notice = "None of those are photos or videos Nitid can read." }
        items += fresh
        replan()
    }

    func remove(_ ids: Set<QueueItem.ID>) {
        items.removeAll { ids.contains($0.id) && !isActive($0) }
        selection.subtract(ids)
    }

    public func clearFinished() { items.removeAll { $0.isDone } }

    public func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [.image, .movie, .folder]
        if panel.runModal() == .OK { add(panel.urls) }
    }

    func pickOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Save Here"
        if panel.runModal() == .OK { outputFolder = panel.url }
    }

    private func isActive(_ item: QueueItem) -> Bool { if case .working = item.state { return true } else { return false } }

    /// Output sizes and problems for every item, worked out off the main thread; a newer pass wins.
    private func replan() {
        planGeneration += 1
        let generation = planGeneration, settings = settings, jobs = items.map { ($0.id, $0.url, $0.kind) }
        Task.detached(priority: .utility) {
            var plans: [UUID: (String, String?)] = [:]
            for (id, url, kind) in jobs {
                do {
                    if kind == .image {
                        let p = try ImageJob.plan(url, settings: settings)
                        plans[id] = ("\(p.width)×\(p.height) → \(p.outWidth)×\(p.outHeight) \(p.format.label.components(separatedBy: " ").first ?? "")", nil)
                    } else {
                        let p = try VideoJob.plan(url, settings: settings)
                        let length = Duration.seconds(p.seconds).formatted(.time(pattern: .minuteSecond))
                        plans[id] = ("\(p.width)×\(p.height) → \(p.outWidth)×\(p.outHeight) \(p.codec.label), \(length)", nil)
                    }
                } catch {
                    plans[id] = ("", error.localizedDescription)
                }
            }
            await MainActor.run { [plans] in
                guard generation == self.planGeneration else { return }
                for i in self.items.indices {
                    if let (plan, problem) = plans[self.items[i].id] { (self.items[i].plan, self.items[i].problem) = (plan, problem) }
                }
            }
        }
    }

    // MARK: Running

    public func start() {
        guard startBlocker == nil, !running else { return }
        let control = JobControl()
        self.control = control
        running = true
        let settings = settings, folder = outputFolder
        for i in items.indices where !items[i].isDone && items[i].problem == nil { items[i].state = .waiting }
        let jobs = items.filter { $0.state == .waiting && $0.problem == nil }.map { ($0.id, $0.url, $0.kind) }
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Upscaling photos and videos")
        let worker = Thread { [weak self] in
            for (id, url, kind) in jobs {
                if control.isCancelled { break }
                let started = Date()
                var lastSent = -1.0, lastStatus = ""
                let report: (JobProgress) -> Void = { p in
                    // Sends at most every whole percent or on a new status, so a fast job doesn't flood the window.
                    guard p.fraction - lastSent >= 0.01 || p.status != lastStatus else { return }
                    (lastSent, lastStatus) = (p.fraction, p.status)
                    Task { @MainActor in self?.set(id, .working(p.fraction, p.status)) }
                }
                Task { @MainActor in self?.set(id, .working(0, "Starting…")) }
                let outcome: QueueItem.State
                do {
                    let dir = folder ?? url.deletingLastPathComponent()
                    let result = kind == .video
                        ? try VideoJob.run(url, to: dir, settings: settings, control: control, progress: report)
                        : try ImageJob.run(url, to: dir, settings: settings, control: control, progress: report)
                    outcome = .done(result, Date().timeIntervalSince(started))
                } catch NitidError.cancelled {
                    outcome = .stopped
                } catch {
                    outcome = .failed(error.localizedDescription)
                }
                Task { @MainActor in self?.set(id, outcome) }
            }
            Task { @MainActor in self?.finish() }
        }
        worker.qualityOfService = settings.power == .cool ? .utility : .userInitiated
        worker.name = "Nitid worker"
        worker.start()
    }

    public func stop() { control?.cancel() }

    private func set(_ id: QueueItem.ID, _ state: QueueItem.State) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].state = state
        NSApp?.dockTile.badgeLabel = running && waiting > 0 ? String(waiting) : nil
    }

    private func finish() {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        running = false
        control = nil
        NSApp?.dockTile.badgeLabel = nil
        NSApp?.requestUserAttention(.informationalRequest)
    }

    // MARK: Models

    func download(_ kind: AppleModels.Kind) {
        downloading[kind] = 0
        Task {
            do {
                try await AppleModels.download(kind) { p in Task { @MainActor in self.downloading[kind] = p } }
            } catch {
                notice = error.localizedDescription
            }
            downloading[kind] = nil
            refreshModels()
        }
    }

    func refreshModels() {
        engines = Capabilities.engines()
        videoModel = AppleModels.state(.video)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(data, forKey: "settings") }
    }
}
