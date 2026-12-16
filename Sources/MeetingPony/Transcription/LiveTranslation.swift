import Foundation
import Speech
import Translation

/// Availability of on-device translation from a spoken language to English.
enum TranslationAvailabilityState: String, Sendable, Equatable, Hashable {
    /// Spoken language is already English; no translation needed.
    case alreadyEnglish
    /// On-device translation pack to English is installed and ready immediately.
    case installed
    /// Supported by Apple Translation, needs one-time on-device download via macOS sheet.
    case needsDownload
    /// Speech recognition is supported, but Apple Translation does not support this language to English.
    case unsupported

    var canTranslateToEnglish: Bool {
        self == .installed || self == .needsDownload
    }
}

/// Describes one speech recognition locale supported on-device by macOS SpeechAnalyzer.
struct SupportedSpeechLanguage: Identifiable, Sendable, Hashable {
    /// Canonical locale identifier, e.g. `"en_US"`, `"ko_KR"`, `"pl_PL"`.
    let id: String
    /// Full localized display name, e.g. `"Korean (South Korea)"`.
    let displayName: String
    /// Compact label for toolbar chrome, e.g. `"Korean"`.
    let shortName: String
    /// True when `SpeechTranscriber` supports this locale (false uses `DictationTranscriber` fallback).
    let supportsSpeechTranscriber: Bool
    /// Source `Locale.Language` to pass into `TranslationSession` (nil if English or unsupported).
    let translationSourceIdentifier: String?
    /// Current on-device availability of `<language> -> English` translation.
    var translationState: TranslationAvailabilityState

    var locale: Locale { Locale(identifier: id) }

    var isEnglish: Bool {
        translationState == .alreadyEnglish
    }

    var translationSourceLanguage: Locale.Language? {
        translationSourceIdentifier.map { Locale.Language(identifier: $0) }
    }

    static let englishUS = SupportedSpeechLanguage(
        id: "en_US",
        displayName: "English (United States)",
        shortName: "English",
        supportsSpeechTranscriber: true,
        translationSourceIdentifier: nil,
        translationState: .alreadyEnglish
    )

    static func shortDisplayName(for localeIdentifier: String) -> String {
        let locale = Locale(identifier: localeIdentifier)
        let displayLocale = Locale(identifier: "en_US")
        if let code = locale.language.languageCode?.identifier,
           let langName = displayLocale.localizedString(forLanguageCode: code) {
            return langName
        }
        return displayLocale.localizedString(forIdentifier: localeIdentifier) ?? localeIdentifier
    }

    static func fullDisplayName(for localeIdentifier: String) -> String {
        let displayLocale = Locale(identifier: "en_US")
        return displayLocale.localizedString(forIdentifier: localeIdentifier) ?? localeIdentifier
    }

    static func isEnglishLocale(_ identifier: String) -> Bool {
        let locale = Locale(identifier: identifier)
        return locale.language.languageCode?.identifier.lowercased() == "en"
    }
}

/// Discovers all on-device supported SpeechAnalyzer locales (both SpeechTranscriber and
/// DictationTranscriber) and resolves their Apple Translation availability to English.
enum SpeechLanguageCatalog {
    static let targetEnglishLanguage = Locale.Language(identifier: "en")

    static func loadSupportedLanguages() async -> [SupportedSpeechLanguage] {
        async let speechLocalesTask = SpeechTranscriber.supportedLocales
        async let dictLocalesTask = DictationTranscriber.supportedLocales
        let speechIDs = Set(await speechLocalesTask.map(\.identifier))
        let dictIDs = Set(await dictLocalesTask.map(\.identifier))
        let allIDs = speechIDs.union(dictIDs)

        let availability = LanguageAvailability()
        let displayLocale = Locale(identifier: "en_US")

        var results: [SupportedSpeechLanguage] = []
        results.reserveCapacity(allIDs.count)

        for id in allIDs {
            let locale = Locale(identifier: id)
            let (sourceID, state) = await resolveTranslationStatus(for: locale, availability: availability)
            let displayName = displayLocale.localizedString(forIdentifier: id) ?? id
            let shortName = SupportedSpeechLanguage.shortDisplayName(for: id)
            results.append(
                SupportedSpeechLanguage(
                    id: id,
                    displayName: displayName,
                    shortName: shortName,
                    supportsSpeechTranscriber: speechIDs.contains(id),
                    translationSourceIdentifier: sourceID,
                    translationState: state
                )
            )
        }

        // Pin English (United States) first, then English variants, then all others alphabetically.
        return results.sorted { lhs, rhs in
            if lhs.id == "en_US" { return true }
            if rhs.id == "en_US" { return false }
            if lhs.isEnglish != rhs.isEnglish { return lhs.isEnglish }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
    }

    static func resolveTranslationStatus(
        for locale: Locale,
        availability: LanguageAvailability = LanguageAvailability()
    ) async -> (sourceIdentifier: String?, state: TranslationAvailabilityState) {
        let code = locale.language.languageCode?.identifier.lowercased()
        if code == "en" {
            return (nil, .alreadyEnglish)
        }

        let directStatus = await availability.status(from: locale.language, to: targetEnglishLanguage)
        switch directStatus {
        case .installed:
            return (locale.language.minimalIdentifier, .installed)
        case .supported:
            return (locale.language.minimalIdentifier, .needsDownload)
        case .unsupported:
            break
        @unknown default:
            break
        }

        // Some speech locales (e.g. `yue_CN`) only match Apple Translation by bare language code (`yue`).
        if let code {
            let fallbackLang = Locale.Language(identifier: code)
            let fallbackStatus = await availability.status(from: fallbackLang, to: targetEnglishLanguage)
            switch fallbackStatus {
            case .installed:
                return (fallbackLang.minimalIdentifier, .installed)
            case .supported:
                return (fallbackLang.minimalIdentifier, .needsDownload)
            case .unsupported:
                break
            @unknown default:
                break
            }
        }

        return (nil, .unsupported)
    }
}

// MARK: - Translation Service Protocol & On-Device Implementation

enum LiveTranslationError: LocalizedError, Equatable {
    case unsupportedLanguage(String)
    case languagePackNotInstalled(languageName: String)

    var errorDescription: String? {
        switch self {
        case .unsupportedLanguage(let name):
            return "On-device English translation isn’t available for \(name)."
        case .languagePackNotInstalled(let name):
            return "Download the \(name) → English translation pack to enable live translation."
        }
    }
}

/// Abstraction over on-device text translation so the live pipeline is fully testable.
protocol LiveTextTranslating: Sendable {
    func availability(for localeIdentifier: String) async -> (sourceIdentifier: String?, state: TranslationAvailabilityState)
    func translate(_ text: String, fromLocale localeIdentifier: String) async throws -> String
}

/// On-device Apple Translation engine backed by `TranslationSession` (macOS 26+).
/// Uses `TranslationSession(installedSource:target:)` for installed packs.
actor AppleLiveTranslator: LiveTextTranslating {
    private var installedSessions: [String: TranslationSession] = [:]

    func invalidateSessions() {
        installedSessions.removeAll()
    }

    func availability(for localeIdentifier: String) async -> (sourceIdentifier: String?, state: TranslationAvailabilityState) {
        await SpeechLanguageCatalog.resolveTranslationStatus(for: Locale(identifier: localeIdentifier))
    }

    func translate(_ text: String, fromLocale localeIdentifier: String) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if SupportedSpeechLanguage.isEnglishLocale(localeIdentifier) {
            return trimmed
        }

        let (sourceID, state) = await availability(for: localeIdentifier)
        let displayName = SupportedSpeechLanguage.shortDisplayName(for: localeIdentifier)

        guard let sourceID else {
            throw LiveTranslationError.unsupportedLanguage(displayName)
        }

        let key = Self.normalizedKey(sourceID)
        let session: TranslationSession
        if let existing = installedSessions[key] {
            session = existing
        } else {
            guard state == .installed else {
                throw LiveTranslationError.languagePackNotInstalled(languageName: displayName)
            }
            let created = TranslationSession(
                installedSource: Locale.Language(identifier: sourceID),
                target: SpeechLanguageCatalog.targetEnglishLanguage
            )
            installedSessions[key] = created
            session = created
        }

        do {
            let response = try await session.translate(trimmed)
            return response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            // If the pack was removed or not yet installed, clear cached session and surface a clear message.
            installedSessions.removeValue(forKey: key)
            let (_, latestState) = await availability(for: localeIdentifier)
            if latestState == .needsDownload {
                throw LiveTranslationError.languagePackNotInstalled(languageName: displayName)
            }
            throw error
        }
    }

    private static func normalizedKey(_ identifier: String) -> String {
        identifier.replacingOccurrences(of: "_", with: "-").lowercased()
    }
}
