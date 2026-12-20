#if os(macOS)
import Foundation
import os
import SwiftUI

public enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case nb = "nb"
    case en = "en"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .nb: return "Norsk"
        case .en: return "English"
        }
    }

    public var shortCode: String {
        switch self {
        case .nb: return "NO"
        case .en: return "EN"
        }
    }

    /// Thread-safe mirror of the active language so nonisolated helpers can read it without MainActor hops.
    private static let lock = OSAllocatedUnfairLock<AppLanguage>(
        initialState: AppLanguage(rawValue: UserDefaults.standard.string(forKey: LanguageStore.defaultsKey) ?? "") ?? .nb
    )

    public nonisolated static var current: AppLanguage {
        lock.withLock { $0 }
    }

    nonisolated static func setCurrent(_ lang: AppLanguage) {
        lock.withLock { $0 = lang }
    }
}

@MainActor
public final class LanguageStore: ObservableObject {
    public nonisolated static let defaultsKey = "beatmatch.language"
    public static let shared = LanguageStore()

    private let defaults: UserDefaults

    @Published public var language: AppLanguage {
        willSet {
            guard newValue != language else { return }
            if defaults === UserDefaults.standard {
                AppLanguage.setCurrent(newValue)
            }
        }
        didSet {
            guard language != oldValue else { return }
            defaults.set(language.rawValue, forKey: Self.defaultsKey)
        }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.string(forKey: Self.defaultsKey).flatMap(AppLanguage.init(rawValue:)) ?? .nb
        self.language = saved
        if defaults === UserDefaults.standard {
            AppLanguage.setCurrent(saved)
        }
    }

    public var isEnglish: Bool { language == .en }

    public func t(_ nb: String, _ en: String) -> String {
        language == .en ? en : nb
    }
}

/// Lightweight inline localization helper safe to call from any thread.
/// SwiftUI views should observe LanguageStore.shared so they re-render immediately on language change.
public nonisolated func L(_ nb: String, _ en: String) -> String {
    AppLanguage.current == .en ? en : nb
}
#endif
