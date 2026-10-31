// The window: the queue on the left, every choice the chip offers on the right, Start at the bottom,
// and a before/after viewer for finished photos.
import AppKit
import ImageIO
import NitidCore
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

public struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var comparing: QueueItem?

    public init() {}

    public var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                QueueView(comparing: $comparing)
                Divider()
                RunBar()
            }
            Divider()
            InspectorView().frame(width: 340)
        }
        .sheet(item: $comparing) { item in
            if case .done(let result, _) = item.state { CompareView(original: item.url, result: result) }
        }
        .alert(model.notice ?? "", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("OK", role: .cancel) {}
        }
    }
}

// MARK: Queue

struct QueueView: View {
    @EnvironmentObject var model: AppModel
    @Binding var comparing: QueueItem?
    @State private var targeted = false

    var body: some View {
        Group {
            if model.items.isEmpty {
                VStack(spacing: 14) {
                    Image(systemName: "photo.stack").font(.system(size: 44, weight: .light)).foregroundStyle(.secondary)
                    Text("Drop photos, videos or folders").font(.title3)
                    Text("Everything runs on this Mac's Neural Engine and media engine. Nothing is uploaded.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 360)
                    Button("Add Files…") { model.pickFiles() }.controlSize(.large)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: 14).strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                    .foregroundStyle(targeted ? Color.accentColor : Color.secondary.opacity(0.35)).padding(20))
            } else {
                List(selection: $model.selection) {
                    ForEach(model.items) { item in
                        QueueRow(item: item, compare: { comparing = item }).tag(item.id)
                    }
                    .onDelete { model.remove(Set($0.map { model.items[$0].id })) }
                }
                .onDeleteCommand { model.remove(model.selection) }
                .contextMenu(forSelectionType: QueueItem.ID.self) { ids in
                    Button("Remove") { model.remove(ids) }
                    Button("Show Original in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting(model.items.filter { ids.contains($0.id) }.map(\.url))
                    }
                }
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
            Task { @MainActor in
                var urls: [URL] = []
                for provider in providers {
                    if let url = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? Data,
                       let fileURL = URL(dataRepresentation: url, relativeTo: nil) { urls.append(fileURL) }
                }
                model.add(urls)
            }
            return true
        }
    }
}

struct QueueRow: View {
    let item: QueueItem
    let compare: () -> Void
    @State private var thumbnail: NSImage?

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let thumbnail { Image(nsImage: thumbnail).resizable().aspectRatio(contentMode: .fill) } else { Color.secondary.opacity(0.15) }
            }
            .frame(width: 52, height: 52).clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(alignment: .bottomTrailing) {
                if item.kind == .video { Image(systemName: "video.fill").font(.caption2).padding(3).background(.black.opacity(0.6), in: Circle()).foregroundStyle(.white).padding(3) }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(item.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                if let problem = item.problem {
                    Text(problem).font(.caption).foregroundStyle(.orange).lineLimit(2)
                } else {
                    Text(item.plan).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            Spacer(minLength: 12)
            status.frame(width: 190, alignment: .trailing)
        }
        .padding(.vertical, 4)
        .task(id: item.url) {
            let request = QLThumbnailGenerator.Request(fileAt: item.url, size: CGSize(width: 104, height: 104), scale: 1, representationTypes: .thumbnail)
            thumbnail = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage
        }
    }

    @ViewBuilder private var status: some View {
        switch item.state {
        case .waiting:
            Text(item.problem == nil ? "Waiting" : "Can't run").font(.caption).foregroundStyle(.secondary)
        case .working(let fraction, let text):
            VStack(alignment: .trailing, spacing: 3) {
                ProgressView(value: fraction).frame(width: 170)
                Text(text).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        case .done(let result, let seconds):
            HStack(spacing: 8) {
                Text(seconds < 10 ? String(format: "%.1f s", seconds) : Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow)))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                if item.kind == .image { Button("Compare", action: compare).controlSize(.small) }
                Button { NSWorkspace.shared.activateFileViewerSelecting([result]) } label: { Image(systemName: "magnifyingglass") }
                    .controlSize(.small).help("Show in Finder")
            }
        case .failed(let message):
            Text(message).font(.caption).foregroundStyle(.red).lineLimit(2).multilineTextAlignment(.trailing).help(message)
        case .stopped:
            Text("Stopped").font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: Run bar

struct RunBar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 12) {
            Button { model.pickFiles() } label: { Label("Add", systemImage: "plus") }
            if model.items.contains(where: \.isDone) { Button("Clear Finished") { model.clearFinished() } }
            Spacer()
            thermalBadge
            if let blocker = model.startBlocker, !model.items.isEmpty {
                Text(blocker).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if model.running {
                Button("Stop") { model.stop() }.keyboardShortcut(".", modifiers: .command).controlSize(.large)
            } else {
                Button(model.waiting > 1 ? "Start \(model.waiting) Items" : "Start") { model.start() }
                    .keyboardShortcut(.return, modifiers: .command).buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(model.startBlocker != nil)
            }
        }
        .padding(12)
    }

    private var thermalBadge: some View {
        let (text, colour): (String, Color) = switch model.thermal {
        case .nominal: ("Cool", .green)
        case .fair: ("Warm", .yellow)
        case .serious: ("Hot, slowing down", .orange)
        default: ("Very hot, pausing", .red)
        }
        return Label(text, systemImage: "thermometer.medium").font(.caption).foregroundStyle(colour)
            .help("How warm macOS says this Mac is. Nitid rests between tiles when it's warmer than the power setting allows.")
    }
}

// MARK: Inspector

struct InspectorView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Form {
            Section {
                LabeledContent("Chip", value: model.machine.chip.isEmpty ? "Unknown" : model.machine.chip)
                LabeledContent("Neural Engine", value: model.machine.neuralEngineCores.map { "\($0) cores" } ?? (model.machine.appleSilicon ? "Yes" : "None"))
                LabeledContent("Memory", value: "\(model.machine.memoryGB) GB")
                LabeledContent("macOS", value: model.machine.macOS)
            } header: { Text("This Mac") }

            Section {
                Picker("Engine", selection: Binding(get: { model.settings.engine }, set: { model.choose($0) })) {
                    ForEach(model.engines) { e in
                        Text(e.usable ? e.id.label : "\(e.id.label) (\(stateWord(e.state)))").tag(e.id)
                    }
                }
                engineNote
                Picker("Scale", selection: $model.settings.scale) {
                    ForEach(Capabilities.scaleChoices(for: model.settings.engine), id: \.self) { s in
                        Text(s == s.rounded() ? "\(Int(s))×" : "\(s.formatted())×").tag(s)
                    }
                }
                .disabled(model.settings.engine == .none)
                if model.settings.engine.isCoreML {
                    Picker("Run on", selection: $model.settings.compute) {
                        ForEach(ComputeChoice.allCases) { Text($0.label).tag($0) }
                    }
                }
            } header: { Text("Upscale") }

            Section {
                Picker("Reduce noise", selection: $model.settings.denoise) { ForEach(Strength.allCases) { Text($0.label).tag($0) } }
                Picker("Sharpen", selection: $model.settings.sharpen) { ForEach(Strength.allCases) { Text($0.label).tag($0) } }
            } header: { Text("Clean up") } footer: { Text("Runs on the GPU before and after the model.").font(.caption).foregroundStyle(.secondary) }

            Section {
                Picker("Format", selection: $model.settings.format) { ForEach(ImageFormat.allCases) { Text($0.label).tag($0) } }
                if model.settings.format.isLossy || model.settings.format == .same {
                    LabeledContent("Quality") {
                        HStack {
                            Slider(value: $model.settings.quality, in: 0.5...1)
                            Text("\(Int(model.settings.quality * 100))").monospacedDigit().frame(width: 30)
                        }
                    }
                }
                if model.settings.format == .png || model.settings.format == .tiff {
                    Toggle("16 bits per channel", isOn: $model.settings.sixteenBit)
                }
                Picker("Metadata", selection: $model.settings.metadata) { ForEach(MetadataChoice.allCases) { Text($0.label).tag($0) } }
            } header: { Text("Photos") }

            Section {
                Picker("Codec", selection: $model.settings.videoCodec) { ForEach(model.codecs) { Text($0.label).tag($0) } }
                Picker("Size", selection: $model.settings.videoFit) { ForEach(VideoFit.allCases) { Text($0.label).tag($0) } }
                if !model.settings.videoCodec.isProRes {
                    LabeledContent("Quality") {
                        HStack {
                            Slider(value: $model.settings.videoQuality, in: 0.2...1)
                            Text("\(Int(model.settings.videoQuality * 100))").monospacedDigit().frame(width: 30)
                        }
                    }
                }
                if model.settings.engine == .appleSR { modelRow("Apple video model", state: model.videoModel, kind: .video) }
            } header: { Text("Videos") } footer: {
                Text("Decoded and encoded on the media engine; sound is copied as it is.").font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Picker("Power", selection: $model.settings.power) { ForEach(PowerMode.allCases) { Text($0.label).tag($0) } }
                LabeledContent("Save to") {
                    HStack {
                        Text(model.outputFolder?.lastPathComponent ?? "Next to originals").lineLimit(1).truncationMode(.middle)
                        Button("Choose…") { model.pickOutputFolder() }.controlSize(.small)
                        if model.outputFolder != nil { Button("Reset") { model.outputFolder = nil }.controlSize(.small) }
                    }
                }
            } header: { Text("Output") } footer: {
                Text(powerNote).font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .disabled(model.running)
    }

    @ViewBuilder private var engineNote: some View {
        let e = model.engine
        VStack(alignment: .leading, spacing: 4) {
            Text("\(e.note) Runs on the \(e.device).").font(.caption).foregroundStyle(.secondary)
            if e.id == .appleSR { modelRow("Apple photo model", state: e.state, kind: .image) }
        }
    }

    @ViewBuilder private func modelRow(_ title: String, state: ModelState, kind: AppleModels.Kind) -> some View {
        HStack {
            Text(title).font(.caption)
            Spacer()
            if let p = model.downloading[kind] {
                ProgressView(value: p).frame(width: 90)
            } else if state == .ready {
                Label("Ready", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
            } else if state == .needsDownload {
                Button("Download") { model.download(kind) }.controlSize(.small)
            } else {
                Text(stateWord(state)).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var powerNote: String {
        switch model.settings.power {
        case .cool: return "Rests as soon as the Mac gets warm and keeps the GPU at low priority. Slowest, coolest, quietest."
        case .balanced: return "Rests when the Mac gets hot."
        case .fast: return "Only rests when the Mac is very hot."
        }
    }

    private func stateWord(_ s: ModelState) -> String {
        switch s {
        case .ready: return "ready"
        case .needsDownload: return "download needed"
        case .downloading(let p): return "downloading \(Int(p * 100))%"
        case .missing: return "not installed"
        case .unsupported: return "not on this Mac"
        }
    }
}

// MARK: Before / after

struct CompareView: View {
    let original: URL
    let result: URL
    @Environment(\.dismiss) private var dismiss
    @State private var before: CGImage?
    @State private var after: CGImage?
    @State private var split = 0.5
    @State private var zoom = 1.0
    @State private var offset = CGSize.zero
    @State private var dragStart = CGSize.zero

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                ZStack {
                    if let before, let after {
                        let size = fitted(after, in: geo.size)
                        ZStack(alignment: .topLeading) {
                            Image(decorative: before, scale: 1).resizable().interpolation(.medium).frame(width: size.width, height: size.height)
                            Image(decorative: after, scale: 1).resizable().interpolation(.high).frame(width: size.width, height: size.height)
                                .mask(alignment: .leading) { Rectangle().frame(width: size.width * split) }
                        }
                        .frame(width: size.width, height: size.height)
                        .scaleEffect(zoom)
                        .offset(offset)
                        Rectangle().fill(.white).frame(width: 2).shadow(radius: 2)
                            .position(x: geo.size.width / 2 + (split - 0.5) * size.width * zoom + offset.width, y: geo.size.height / 2)
                            .allowsHitTesting(false)
                    } else {
                        ProgressView()
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    guard case .active(let p) = phase, let after else { return }
                    let size = fitted(after, in: geo.size)
                    let left = geo.size.width / 2 - size.width * zoom / 2 + offset.width
                    split = min(1, max(0, (p.x - left) / (size.width * zoom)))
                }
                .gesture(DragGesture().onChanged { v in
                    offset = CGSize(width: dragStart.width + v.translation.width, height: dragStart.height + v.translation.height)
                }.onEnded { _ in dragStart = offset })
                .gesture(MagnificationGesture().onChanged { zoom = min(16, max(1, $0)) })
            }
            .background(Color.black)
            HStack {
                Text("Original").foregroundStyle(.secondary)
                Spacer()
                Text("Zoom")
                Slider(value: $zoom, in: 1...16).frame(width: 220)
                Button("Fit") { (zoom, offset, dragStart) = (1, .zero, .zero) }
                Spacer()
                Text("Upscaled").foregroundStyle(.secondary)
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(minWidth: 900, minHeight: 640)
        .task {
            // Downsampled for the screen so a 140-megapixel result opens instantly and in bounded memory.
            let (a, b) = await Task.detached { (Self.load(original), Self.load(result)) }.value
            (before, after) = (a, b)
        }
    }

    private func fitted(_ image: CGImage, in box: CGSize) -> CGSize {
        let k = min(box.width / CGFloat(image.width), box.height / CGFloat(image.height))
        return CGSize(width: CGFloat(image.width) * k, height: CGFloat(image.height) * k)
    }

    nonisolated static func load(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                              kCGImageSourceThumbnailMaxPixelSize: 6000] as CFDictionary)
    }
}
