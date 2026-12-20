#if os(macOS)
import CoreMIDI
import Foundation

public enum MidiControlTarget: String, CaseIterable, Identifiable, Sendable {
    case crossfader = "Crossfader"
    case faderA = "Fader A"
    case faderB = "Fader B"
    case eqHighA = "Deck A Høy"
    case eqMidA = "Deck A Midt"
    case eqLowA = "Deck A Lav"
    case filterA = "Deck A Filter"
    case eqHighB = "Deck B Høy"
    case eqMidB = "Deck B Midt"
    case eqLowB = "Deck B Lav"
    case filterB = "Deck B Filter"
    case playA = "Deck A Spill/Pause"
    case cueA = "Deck A Cue"
    case playB = "Deck B Spill/Pause"
    case cueB = "Deck B Cue"

    public var id: String { rawValue }

    public var localizedName: String {
        switch self {
        case .crossfader: return "Crossfader"
        case .faderA: return "Fader A"
        case .faderB: return "Fader B"
        case .eqHighA: return L("Deck A Høy", "Deck A High")
        case .eqMidA: return L("Deck A Midt", "Deck A Mid")
        case .eqLowA: return L("Deck A Lav", "Deck A Low")
        case .filterA: return "Deck A Filter"
        case .eqHighB: return L("Deck B Høy", "Deck B High")
        case .eqMidB: return L("Deck B Midt", "Deck B Mid")
        case .eqLowB: return L("Deck B Lav", "Deck B Low")
        case .filterB: return "Deck B Filter"
        case .playA: return L("Deck A Spill/Pause", "Deck A Play/Pause")
        case .cueA: return "Deck A Cue"
        case .playB: return L("Deck B Spill/Pause", "Deck B Play/Pause")
        case .cueB: return "Deck B Cue"
        }
    }
}

public struct MidiBinding: Hashable, Sendable {
    public var isNote: Bool
    public var number: UInt8
}

/// Lightweight native Apple CoreMIDI controller (zero external dependencies).
/// Safe no-op when no MIDI devices are connected.
@MainActor
public final class LiveMidiController: ObservableObject {
    @Published public private(set) var deviceNames: [String] = []
    @Published public var isLearnMode: Bool = false
    @Published public var learnTarget: MidiControlTarget? = nil
    @Published public private(set) var lastEventDescription: String = ""

    private var clientRef: MIDIClientRef = 0
    private var inputPortRef: MIDIPortRef = 0
    private var connectedSources: [MIDIEndpointRef] = []

    /// Default DJ CC/Note mappings (overridable via MIDI-læring).
    public var bindings: [MidiBinding: MidiControlTarget] = [
        MidiBinding(isNote: false, number: 8): .crossfader,
        MidiBinding(isNote: false, number: 7): .faderA,
        MidiBinding(isNote: false, number: 11): .faderB,
        MidiBinding(isNote: false, number: 16): .eqHighA,
        MidiBinding(isNote: false, number: 17): .eqMidA,
        MidiBinding(isNote: false, number: 18): .eqLowA,
        MidiBinding(isNote: false, number: 19): .filterA,
        MidiBinding(isNote: false, number: 20): .eqHighB,
        MidiBinding(isNote: false, number: 21): .eqMidB,
        MidiBinding(isNote: false, number: 22): .eqLowB,
        MidiBinding(isNote: false, number: 23): .filterB,
        MidiBinding(isNote: true, number: 60): .playA,
        MidiBinding(isNote: true, number: 61): .cueA,
        MidiBinding(isNote: true, number: 62): .playB,
        MidiBinding(isNote: true, number: 63): .cueB,
    ]

    public var onControl: ((MidiControlTarget, Double) -> Void)?

    public init() {
        setupMIDI()
    }

    deinit {
        if inputPortRef != 0 { MIDIPortDispose(inputPortRef) }
        if clientRef != 0 { MIDIClientDispose(clientRef) }
    }

    private func setupMIDI() {
        let clientStatus = MIDIClientCreateWithBlock("BeatmatchLiveMIDI" as CFString, &clientRef) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshSources()
            }
        }
        guard clientStatus == noErr else { return }

        let portStatus = MIDIInputPortCreateWithProtocol(
            clientRef,
            "BeatmatchLiveMIDIIn" as CFString,
            ._1_0,
            &inputPortRef
        ) { [weak self] eventListPtr, _ in
            for packetPtr in eventListPtr.unsafeSequence() {
                let packet = packetPtr.pointee
                let wordCount = min(Int(packet.wordCount), 64)
                guard wordCount > 0 else { continue }
                var wordsCopy = packet.words
                withUnsafeBytes(of: &wordsCopy) { raw in
                    let words = raw.bindMemory(to: UInt32.self)
                    for wIdx in 0..<min(wordCount, words.count) {
                        let word = words[wIdx]
                        // UMP Message Type 0x2 = MIDI 1.0 Channel Voice Message
                        let msgType = (word >> 28) & 0x0F
                        guard msgType == 0x2 else { continue }
                        let status = UInt8((word >> 16) & 0xF0)
                        let data1 = UInt8((word >> 8) & 0x7F)
                        let data2 = UInt8(word & 0x7F)
                        if status == 0xB0 || (status == 0x90 && data2 > 0) {
                            let isNote = (status == 0x90)
                            let norm = Double(data2) / 127.0
                            Task { @MainActor [weak self] in
                                self?.handleIncoming(isNote: isNote, number: data1, normalizedValue: norm)
                            }
                        }
                    }
                }
            }
        }
        guard portStatus == noErr else { return }
        refreshSources()
    }

    public func refreshSources() {
        guard inputPortRef != 0 else { return }
        for src in connectedSources {
            MIDIPortDisconnectSource(inputPortRef, src)
        }
        connectedSources.removeAll()

        let count = MIDIGetNumberOfSources()
        var names: [String] = []
        for i in 0..<count {
            let src = MIDIGetSource(i)
            guard src != 0 else { continue }
            var cfName: Unmanaged<CFString>?
            if MIDIObjectGetStringProperty(src, kMIDIPropertyDisplayName, &cfName) == noErr,
               let name = cfName?.takeRetainedValue() as String? {
                names.append(name)
            } else {
                names.append(L("MIDI-enhet \(i + 1)", "MIDI Device \(i + 1)"))
            }
            if MIDIPortConnectSource(inputPortRef, src, nil) == noErr {
                connectedSources.append(src)
            }
        }
        deviceNames = names
    }

    private func handleIncoming(isNote: Bool, number: UInt8, normalizedValue: Double) {
        let key = MidiBinding(isNote: isNote, number: number)
        lastEventDescription = isNote ? "Note \(number)" : "CC \(number) (\(Int((normalizedValue * 100).rounded()))%)"

        if isLearnMode, let target = learnTarget {
            bindings[key] = target
            learnTarget = nil
            isLearnMode = false
            return
        }

        if let target = bindings[key] {
            onControl?(target, normalizedValue)
        }
    }
}
#endif
