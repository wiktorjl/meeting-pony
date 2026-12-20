import FluidAudio
import Foundation

/// Share the compiled weights. Each input owns its own manager and decoder state.
actor ParakeetModel {
    static let shared = ParakeetModel()
    private static let version = AsrModelVersion.ultra
    private static let directory = AsrModels.defaultCacheDirectory(for: version)
    private var loading: Task<AsrModels, Error>?

    static var installed: Bool { AsrModels.modelsExist(at: directory, version: version) }

    // Ultra has the same 25 languages as Parakeet v3. FluidAudio's script
    // filter also accepts languages outside that set, so check both.
    static func language(for locale: String) -> Language? {
        guard let code = Locale(identifier: locale).language.languageCode?.identifier,
              ["bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu", "it",
               "lv", "lt", "mt", "pl", "pt", "ro", "ru", "sk", "sl", "es", "sv", "uk"].contains(code)
        else { return nil }
        return Language(rawValue: code)
    }

    /// Only app setup and the opt-in benchmark may download weights. A live
    /// session never waits for the network or changes engines after a download.
    @discardableResult
    func prepare(download: Bool) async throws -> AsrModels {
        if let loading { return try await loading.value }
        let task = Task.detached(priority: .userInitiated) {
            if download && !Self.installed {
                return try await AsrModels.downloadAndLoad(version: Self.version)
            }
            return try AsrModels.loadLocal(from: Self.directory, version: Self.version)
        }
        loading = task
        do {
            return try await task.value
        } catch {
            loading = nil
            throw error
        }
    }

    func decoder(for language: Language) async throws -> ParakeetStream.Decoder {
        let manager = AsrManager()
        let models = try await prepare(download: false)
        try await manager.loadModels(models)
        return { samples in
            var state = try TdtDecoderState(decoderLayers: Self.version.decoderLayers)
            let minimum = ASRConstants.minimumRequiredSamples(forSampleRate: 16_000)
            // A short reply at Stop may be shorter than the model minimum.
            let input = samples.count < minimum ? samples + Array(repeating: 0, count: minimum - samples.count) : samples
            let result = try await manager.transcribe(input, decoderState: &state, language: language)
            let words = Self.words(from: result.tokenTimings ?? [], duration: Double(samples.count) / 16_000)
            if words.isEmpty && !result.text.isEmpty { throw ASRError.invalidAudioData }
            return words
        }
    }

    /// Collapse SentencePiece fragments into whole words before splitting by
    /// speaker. Punctuation travels with its word and can't lower its confidence.
    static func words(from tokens: [TokenTiming], duration: Double) -> [TimedWord] {
        var words: [TimedWord] = []
        var text = "", start = 0.0, end = 0.0
        var weakest: Double?
        func flush() {
            let word = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !word.isEmpty else { return }
            let lo = min(max(0, start), max(0, duration - 0.001))
            let hi = min(duration, max(lo + 0.001, end))
            words.append(TimedWord(text: (words.isEmpty ? "" : " ") + word, start: lo, end: hi,
                                   confidence: weakest))
            text = ""
            weakest = nil
        }
        for token in tokens where !token.token.isEmpty && token.token != "<unk>" {
            let piece = token.token.replacingOccurrences(of: "▁", with: " ")
            if piece.first?.isWhitespace == true { flush() }
            if text.isEmpty { start = token.startTime }
            text += piece
            end = token.endTime
            if piece.contains(where: { $0.isLetter || $0.isNumber }) {
                // A confident suffix must not hide uncertainty in the name or
                // digit that precedes it.
                weakest = min(weakest ?? 1, Double(token.confidence))
            }
        }
        flush()
        return words
    }
}
