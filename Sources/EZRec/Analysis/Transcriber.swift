import AVFoundation
import Foundation
import Speech

/// On-device speech-to-text (SpeechAnalyzer / SpeechTranscriber) with word timings.
enum Transcriber {
    struct Word: Sendable {
        var text: String
        var start: Double
        var end: Double
    }

    struct LanguageOption: Identifiable, Hashable {
        let id: String       // locale identifier
        let name: String
    }

    static func supportedLanguages() async -> [LanguageOption] {
        let locales = await SpeechTranscriber.supportedLocales
        let current = Locale.current
        return locales
            .map { LanguageOption(id: $0.identifier, name: current.localizedString(forIdentifier: $0.identifier) ?? $0.identifier) }
            .sorted { $0.name < $1.name }
    }

    /// Picks the supported language closest to `id` (e.g. en_DE → en_US).
    static func bestMatch(for id: String, in options: [LanguageOption]) async -> String? {
        func key(_ s: String) -> String { s.replacingOccurrences(of: "-", with: "_").lowercased() }
        if options.contains(where: { key($0.id) == key(id) }) { return options.first { key($0.id) == key(id) }?.id }
        if let eq = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: id)),
           let match = options.first(where: { key($0.id) == key(eq.identifier) }) {
            return match.id
        }
        let lang = Locale(identifier: id).language.languageCode?.identifier
        let sameLanguage = options.filter { Locale(identifier: $0.id).language.languageCode?.identifier == lang }
        return sameLanguage.first { key($0.id).hasSuffix("_us") }?.id
            ?? sameLanguage.first?.id
            ?? options.first { key($0.id) == "en_us" }?.id
    }

    static func transcribe(wavURL: URL, localeID: String,
                           status: @escaping @Sendable (String) -> Void) async throws -> [Word] {
        guard SpeechTranscriber.isAvailable else {
            throw EZRecError.message("On-device speech recognition isn't available on this Mac.")
        }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: localeID)) else {
            throw EZRecError.message("Captions aren't supported for \(localeID) yet. Pick another language.")
        }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                            reportingOptions: [], attributeOptions: [.audioTimeRange])

        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            status("Downloading speech model…")
            try await request.downloadAndInstall()
        }
        status("Transcribing…")

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collector = Task { () throws -> [Word] in
            var words: [Word] = []
            for try await result in transcriber.results {
                let text = result.text
                for run in text.runs {
                    let piece = String(text[run.range].characters)
                    let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    let range = run.audioTimeRange
                    let isPunctuation = trimmed.unicodeScalars.allSatisfy { CharacterSet.punctuationCharacters.contains($0) }
                    if (isPunctuation || range == nil), !words.isEmpty {
                        // Attach punctuation / untimed fragments to the previous word.
                        words[words.count - 1].text += isPunctuation ? trimmed : " " + trimmed
                        if let r = range { words[words.count - 1].end = max(words[words.count - 1].end, r.end.seconds) }
                        continue
                    }
                    guard let r = range else { continue }
                    // Split multi-word runs evenly across their time range.
                    let parts = trimmed.split(separator: " ").map(String.init)
                    let start = r.start.seconds, end = r.end.seconds
                    let step = (end - start) / Double(max(1, parts.count))
                    for (i, part) in parts.enumerated() {
                        words.append(Word(text: part, start: start + step * Double(i), end: start + step * Double(i + 1)))
                    }
                }
            }
            return words
        }

        let file = try AVAudioFile(forReading: wavURL)
        do {
            if let last = try await analyzer.analyzeSequence(from: file) {
                try await analyzer.finalizeAndFinish(through: last)
            } else {
                await analyzer.cancelAndFinishNow()
            }
        } catch {
            collector.cancel()
            throw error
        }
        return try await collector.value.sorted { $0.start < $1.start }
    }

    /// Groups words into short, readable caption chunks.
    static func captions(from words: [Word], maxWords: Int = 8, maxChars: Int = 44,
                         maxDuration: Double = 3.4) -> [Caption] {
        var captions: [Caption] = []
        var current: [Word] = []

        func flush() {
            guard let first = current.first, let last = current.last else { return }
            captions.append(Caption(start: first.start, end: last.end,
                                    text: current.map(\.text).joined(separator: " ")))
            current.removeAll()
        }

        for w in words {
            if let last = current.last, let first = current.first {
                let chars = current.reduce(0) { $0 + $1.text.count + 1 } + w.text.count
                let endsSentence = last.text.last.map { ".?!".contains($0) } ?? false
                if w.start - last.end > 0.7 || current.count >= maxWords || chars > maxChars
                    || w.end - first.start > maxDuration || endsSentence {
                    flush()
                }
            }
            current.append(w)
        }
        flush()

        // Hold each caption a little longer (but never into the next one) and
        // make sure nothing flashes by too quickly.
        for i in captions.indices {
            let nextStart = i + 1 < captions.count ? captions[i + 1].start : .greatestFiniteMagnitude
            let wanted = max(captions[i].end + 0.35, captions[i].start + 0.9)
            captions[i].end = max(captions[i].end, min(wanted, nextStart - 0.02))
        }
        return captions
    }
}
