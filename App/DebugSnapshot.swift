#if DEBUG
import AppKit
import SwiftUI

/// Debug builds only: `LANLATCH_SNAPSHOT=<dir>` renders the Settings window offscreen (light and dark) to PNGs
/// and quits, so the layout can be checked without capturing the screen. The engine never starts.
@MainActor
enum DebugSnapshot {
    static func schedule(into dir: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            MainActor.assumeIsolated { run(into: dir) }
        }
    }

    /// `LANLATCH_UPDATE_SELFTEST=1` (with `LANLATCH_RELEASES_URL`): check, download, install and relaunch.
    static func scheduleUpdateTest() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            MainActor.assumeIsolated {
                let model = AppModel(startEngine: false)
                Task {
                    await model.checkForUpdates()
                    FileHandle.standardError.write(Data("update check: \(model.updateState)\n".utf8))
                    await model.installUpdate()
                    FileHandle.standardError.write(Data("install: \(model.updateState)\n".utf8))
                    exit(1)
                }
            }
        }
    }

    private static func run(into dir: String) {
        FileHandle.standardError.write(Data("snapshot start\n".utf8))
        let model = AppModel(startEngine: false)
        model.refreshNetworkSummary()
        let pages: [(String, SettingsView.Item?)] = [
            ("activity", .activity), ("general", .general),
        ]
        for (name, item) in pages {
            for (suffix, appearance) in [("dark", NSAppearance.Name.darkAqua)] {
                let view = SettingsView(model: model, initialSelection: item)
                render(view, size: NSSize(width: 900, height: 1500), appearance: appearance,
                       to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(suffix).png"))
            }
        }
        render(MenuBarView(model: model), size: NSSize(width: 340, height: 520), appearance: .darkAqua,
               to: URL(fileURLWithPath: dir).appendingPathComponent("menubar-dark.png"))
        exit(0)
    }

    private static func render(_ view: some View, size: NSSize, appearance: NSAppearance.Name, to url: URL) {
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -20000, y: -20000), size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "LanLatch Settings"
        window.appearance = NSAppearance(named: appearance)
        window.contentView = NSHostingView(rootView: view)
        window.orderFrontRegardless()
        for _ in 0..<5 { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }
        guard let frame = window.contentView?.superview,
              let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
        frame.cacheDisplay(in: frame.bounds, to: rep)
        FileHandle.standardError.write(Data("rendered \(url.lastPathComponent)\n".utf8))
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        window.orderOut(nil)
    }
}
#endif
