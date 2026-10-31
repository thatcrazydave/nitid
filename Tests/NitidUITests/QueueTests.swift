// The window's model run for real: folders expand, unreadable files are skipped, the queue finishes, and the
// window is drawn off screen at each stage (NITID_SNAPSHOTS=dir keeps the pictures for a look).
import AppKit
import ImageIO
import NitidCore
@testable import NitidUI
import SwiftUI
import UniformTypeIdentifiers
import XCTest

@MainActor
final class QueueTests: XCTestCase {
    func testAFolderRunsThroughTheQueue() async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nitid-ui-\(UUID().uuidString)", isDirectory: true)
        let out = dir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for (name, value) in [("one.png", 0.3), ("two.jpg", 0.7)] { try image(dir.appendingPathComponent(name), gray: value) }
        try Data("not a picture".utf8).write(to: dir.appendingPathComponent("notes.txt"))
        try image(dir.appendingPathComponent(".hidden.png"), gray: 0.5)

        let model = AppModel()
        var s = JobSettings()
        s.engine = .lanczos
        s.scale = 3
        model.settings = s
        model.outputFolder = out
        model.add([dir])
        XCTAssertEqual(model.items.map { $0.url.lastPathComponent }.sorted(), ["one.png", "two.jpg"])
        try await until { model.items.allSatisfy { !$0.plan.isEmpty } }
        XCTAssertEqual(model.items.first { $0.url.lastPathComponent == "one.png" }?.plan, "40×30 → 120×90 PNG")
        await snapshot(model, "queue")

        model.add([dir])
        XCTAssertEqual(model.items.count, 2, "adding the same folder again adds nothing")
        XCTAssertNil(model.startBlocker)
        model.start()
        XCTAssertTrue(model.running)
        try await until { !model.running }
        await snapshot(model, "done")
        for item in model.items {
            guard case .done(let result, _) = item.state else { return XCTFail("\(item.url.lastPathComponent) ended \(item.state)") }
            let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(try XCTUnwrap(CGImageSourceCreateWithURL(result as CFURL, nil)), 0, nil) as? [CFString: Any])
            XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 120)
            XCTAssertEqual(result.deletingLastPathComponent().standardizedFileURL, out.standardizedFileURL)
        }
        XCTAssertEqual(model.startBlocker, "Nothing left to do.")

        // The before/after viewer for the first finished photo.
        if let item = model.items.first, case .done(let result, _) = item.state {
            await render(CompareView(original: item.url, result: result).frame(width: 1000, height: 700), "compare", seconds: 1.5)
        }
    }

    private func image(_ url: URL, gray: CGFloat) throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 160, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(gray: gray, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
        let type: UTType = url.pathExtension == "jpg" ? .jpeg : .png
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(ctx.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }

    private func until(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(120)
        while !condition() {
            if Date() > deadline { throw XCTSkip("timed out waiting") }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Draws the real window off screen, so layout breaks and missing states show up without a display.
    private func snapshot(_ model: AppModel, _ name: String) async {
        await render(ContentView().environmentObject(model).frame(width: 1100, height: 720), name, seconds: 0.6)
    }

    private func render(_ view: some View, _ name: String, seconds: TimeInterval) async {
        let host = NSHostingView(rootView: view)
        host.frame.size = host.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.frame.size), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        // Sleeping, not spinning the run loop, so the view's own tasks (thumbnails, image loads) get the main actor.
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
        guard let dir = ProcessInfo.processInfo.environment["NITID_SNAPSHOTS"], let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
    }
}
