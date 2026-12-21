#if os(macOS)
import SwiftUI

@main
@MainActor
struct BeatmatchApp: App {
    @StateObject private var model = PlaylistModel()
    @ObservedObject private var lang = LanguageStore.shared
    @ObservedObject private var localAPI = LocalAPIController.shared

    var body: some Scene {
        WindowGroup {
            PlaylistView(model: model)
        }
        .defaultSize(width: 1180, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(lang.t("Legg til låter…", "Add Songs…")) { model.addFromPanel() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                Button(lang.t("Render miks…", "Render Mix…")) { model.renderPlaylistFromPanel() }
                    .keyboardShortcut("r")
                    .disabled(model.songs.count < 2 || model.busy)
                Divider()
                Button(lang.t("Set-avspiller", "Set Player")) { FullSetPlayerWindowController.shared.open(model: model) }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                    .disabled(model.songs.isEmpty)
                Button(lang.t("Intensitetskurve", "Intensity Curve")) { IntensityWindowController.shared.open(model: model) }
                    .keyboardShortcut("i")
            }
            CommandGroup(replacing: .saveItem) {
                Button(lang.t("Lagre sett…", "Save Set…")) { model.saveSetFromPanel() }
                    .keyboardShortcut("s", modifiers: .command)
                Button(lang.t("Åpne sett…", "Load Set…")) { model.loadSetFromPanel() }
                    .keyboardShortcut("o", modifiers: .command)
            }
            CommandGroup(replacing: .undoRedo) {
                Button(lang.t("Angre overgangsendring", "Undo Transition Edit")) {
                    if let pair = model.selectedTransition() {
                        model.undoTransition(from: pair.from, to: pair.to)
                    }
                }
                .keyboardShortcut("z", modifiers: .command)
                .disabled({
                    guard let pair = model.selectedTransition() else { return true }
                    return !model.canUndo(from: pair.from, to: pair.to)
                }())

                Button(lang.t("Gjør om overgangsendring", "Redo Transition Edit")) {
                    if let pair = model.selectedTransition() {
                        model.redoTransition(from: pair.from, to: pair.to)
                    }
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled({
                    guard let pair = model.selectedTransition() else { return true }
                    return !model.canRedo(from: pair.from, to: pair.to)
                }())
            }
            CommandMenu(lang.t("Overgang", "Transition")) {
                Button(lang.t("Forhåndsvis", "Preview")) {
                    if let pair = model.selectedTransition() {
                        model.renderTransition(from: pair.from, to: pair.to, play: true, save: false)
                    }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(model.busy || model.selectedTransition() == nil)

                Button(lang.t("Bruk markøren som sløyfestart", "Use Playhead as Loop Start")) {
                    if let pair = model.selectedTransition() {
                        model.setLoopStartFromPlayhead(from: pair.from, to: pair.to)
                    }
                }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(model.selectedTransition()?.from.analysis == nil)

                Divider()

                Button(lang.t("Forrige overgang", "Previous Transition")) {
                    model.selectAdjacentSong(by: -1)
                }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(model.songs.count < 2)

                Button(lang.t("Neste overgang", "Next Transition")) {
                    model.selectAdjacentSong(by: 1)
                }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(model.songs.count < 2)

                Divider()

                Button(lang.t("Nullstill overgang", "Reset Transition")) {
                    if let pair = model.selectedTransition() {
                        model.resetTransition(from: pair.from, to: pair.to)
                    }
                }
                .keyboardShortcut(.delete, modifiers: [.command, .shift])
                .disabled(model.busy || model.selectedTransition() == nil)
            }
            CommandMenu(lang.t("Lokalt API", "Local API")) {
                Button {
                    localAPI.enabled.toggle()
                } label: {
                    let portSuffix = localAPI.activePort.map { " (127.0.0.1:\($0))" } ?? ""
                    let title = lang.t("Lokalt API", "Local API") + portSuffix
                    if localAPI.enabled {
                        Label(title, systemImage: "checkmark")
                    } else {
                        Text(title)
                    }
                }
                Divider()
                Button(lang.t("Ny API-token", "Rotate API Token")) {
                    localAPI.rotateToken()
                }
            }
            CommandMenu(lang.t("Språk", "Language")) {
                ForEach(AppLanguage.allCases) { option in
                    Button {
                        lang.language = option
                    } label: {
                        if lang.language == option {
                            Label(option.displayName, systemImage: "checkmark")
                        } else {
                            Text(option.displayName)
                        }
                    }
                }
            }
        }
    }
}
#else
@main
enum BeatmatchMain {
    static func main() {
        print("Phadio's window is macOS 14 or newer. Build it there with scripts/build_app.sh.")
        print("The audio engine and its tests build on this machine with swift test.")
    }
}
#endif
