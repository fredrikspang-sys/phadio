#if os(macOS)
import AppKit
import Combine
import SwiftUI

@MainActor
final class IntensityWindowController: NSObject, NSWindowDelegate {
    static let shared = IntensityWindowController()

    private var window: NSWindow?
    private var langCancellable: AnyCancellable?

    func open(model: PlaylistModel) {
        if let existing = window {
            existing.title = L("Intensitetskurve", "Intensity Curve")
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let rootView = ScrollView {
            IntensityPane(model: model)
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 560, minHeight: 480)

        let hosting = NSHostingView(rootView: rootView)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = L("Intensitetskurve", "Intensity Curve")
        win.minSize = NSSize(width: 560, height: 480)
        win.contentView = hosting
        win.isReleasedWhenClosed = false
        win.delegate = self
        if !win.setFrameUsingName("BeatmatchIntensityWindow") {
            win.center()
        }
        win.setFrameAutosaveName("BeatmatchIntensityWindow")
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = win

        langCancellable = LanguageStore.shared.$language
            .receive(on: DispatchQueue.main)
            .sink { [weak win] lang in
                win?.title = lang == .en ? "Intensity Curve" : "Intensitetskurve"
            }
    }

    func windowWillClose(_ notification: Notification) {
        langCancellable?.cancel()
        langCancellable = nil
        window = nil
    }
}
#endif
