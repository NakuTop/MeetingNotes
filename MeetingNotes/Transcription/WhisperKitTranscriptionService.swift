import Foundation
@preconcurrency import WhisperKit

enum WhisperDecodingPolicy {
    static var options: DecodingOptions {
        DecodingOptions(
            task: .transcribe,
            language: nil,
            detectLanguage: true,
            skipSpecialTokens: true,
            wordTimestamps: true
        )
    }
}

enum WhisperLanguagePolicy {
    private static let supportedLanguages: Set<String> = ["zh", "en"]

    static func accepts(language: String) -> Bool {
        supportedLanguages.contains(language)
    }
}

struct WhisperTranscriptSegment: Equatable, Sendable {
    let start: TimeInterval
    let end: TimeInterval
    let text: String
    var words: [TranscriptWordTiming] = []
}

enum WhisperTranscriptDraftBuilder {
    static func makeDrafts(
        resultLanguage: String,
        resultText: String,
        segments: [WhisperTranscriptSegment],
        sampleCount: Int,
        startingAt: TimeInterval
    ) -> [TranscriptDraft] {
        guard WhisperLanguagePolicy.accepts(language: resultLanguage) else {
            return []
        }
        if segments.isEmpty {
            guard let text = TranscriptTextSanitizer.nonEmpty(resultText) else {
                return []
            }
            return [
                TranscriptDraft(
                    startTime: startingAt,
                    endTime: startingAt
                        + Double(sampleCount)
                        / WhisperKitTranscriptionService.sampleRate,
                    text: text
                )
            ]
        }

        return segments.compactMap { segment in
            guard let text = TranscriptTextSanitizer.nonEmpty(segment.text) else {
                return nil
            }
            return TranscriptDraft(
                startTime: startingAt + segment.start,
                endTime: startingAt + segment.end,
                text: text,
                words: TranscriptWordAlignment.retainingWords(
                    segment.words.map {
                        TranscriptWordTiming(text: $0.text, startTime: startingAt + $0.startTime,
                                             endTime: startingAt + $0.endTime)
                    }, for: text, startTime: startingAt + segment.start, endTime: startingAt + segment.end
                )
            )
        }
    }
}

actor WhisperKitTranscriptionService:
    TranscriptionService,
    TranscriptionModelPreparing {
    static let sampleRate = 16_000.0

    private let model: String?
    private let persistentModelFolder: URL?
    private let download: Bool?
    private let modelFileStore: TranscriptionModelFileStore
    private var whisperKit: WhisperKit?
    private var preparationInProgress = false
    private var preparationWaiters: [CheckedContinuation<Void, Error>] = []

    init(
        model: String? = nil,
        persistentModelFolder: URL? = nil,
        download: Bool? = nil,
        modelFileStore: TranscriptionModelFileStore = .init()
    ) {
        self.model = model
        self.persistentModelFolder = persistentModelFolder
        self.download = download
        self.modelFileStore = modelFileStore
    }

    func prepare() async throws {
        guard whisperKit == nil else {
            return
        }
        if preparationInProgress {
            return try await withCheckedThrowingContinuation { continuation in
                preparationWaiters.append(continuation)
            }
        }

        preparationInProgress = true
        do {
            let shouldDownload = download ?? {
                guard let folder = persistentModelFolder else {
                    return true
                }
                return !modelFileStore.hasCompleteModel(at: folder)
            }()
            if let folder = persistentModelFolder,
               !shouldDownload {
                // Model already cached locally — load offline
                let config = WhisperKitConfig(
                    modelFolder: folder.path,
                    verbose: false,
                    prewarm: true,
                    load: true,
                    download: false
                )
                whisperKit = try await WhisperKit(config)
            } else {
                // First launch — download to Hub cache, then persist
                let config = WhisperKitConfig(
                    model: model,
                    verbose: false,
                    prewarm: true,
                    load: true,
                    download: true
                )
                whisperKit = try await WhisperKit(config)
                // Copy downloaded model to persistent folder for offline use
                if let folder = persistentModelFolder,
                   let downloadedPath = whisperKit?.modelFolder {
                    try modelFileStore.installModel(
                        from: downloadedPath,
                        to: folder
                    )
                }
            }
            if let tokenizer = whisperKit?.tokenizer {
                whisperKit?.tokenizer = WhisperWordTimingTokenizer(base: tokenizer)
            }
            finishPreparation(with: .success(()))
        } catch {
            finishPreparation(with: .failure(error))
            throw error
        }
    }

    func transcribe(
        samples: [Float],
        startingAt: TimeInterval
    ) async throws -> [TranscriptDraft] {
        try await transcribe(samples: samples, startingAt: startingAt, terms: [])
    }

    func transcribe(samples: [Float], startingAt: TimeInterval, terms: [String], language: String? = nil) async throws -> [TranscriptDraft] {
        if whisperKit == nil {
            try await prepare()
        }
        guard let whisperKit else {
            return []
        }

        var options = WhisperDecodingPolicy.options
        if let language, WhisperLanguagePolicy.accepts(language: language) {
            options.language = language
            options.detectLanguage = false
            options.usePrefillPrompt = true
        }
        if !terms.isEmpty, let tokenizer = whisperKit.tokenizer {
            options.promptTokens = Array(tokenizer.encode(text: " " + terms.joined(separator: "、")).prefix(120))
        }
        let results = try await whisperKit.transcribe(audioArray: samples, decodeOptions: options)
        var drafts: [TranscriptDraft] = []
        for result in results {
            drafts.append(
                contentsOf: WhisperTranscriptDraftBuilder.makeDrafts(
                    resultLanguage: result.language,
                    resultText: result.text,
                    segments: result.segments.map {
                        WhisperTranscriptSegment(
                            start: Double($0.start),
                            end: Double($0.end),
                            text: $0.text,
                            words: ($0.words ?? []).map {
                                TranscriptWordTiming(text: $0.word, startTime: Double($0.start), endTime: Double($0.end))
                            }
                        )
                    },
                    sampleCount: samples.count,
                    startingAt: startingAt
                )
            )
        }
        let original = TranscriptMerger().merge(drafts)
        let repetitive = original.contains { ASRRetry.suspect($0.text) }
        guard (original.isEmpty || repetitive), ASRRetry.voiced(samples) else { return original }
        try Task.checkCancellation()
        // One deterministic rescue pass. No recursive retries, no appending
        // overlapping guesses and no mutation of saved transcript corrections.
        options.language = language ?? results.first(where: { WhisperLanguagePolicy.accepts(language: $0.language) })?.language
            ?? (UserDefaults.standard.string(forKey: "asr.retryLanguage") == "en" ? "en" : "zh")
        options.usePrefillPrompt = true
        options.detectLanguage = false
        options.promptTokens = nil
        var recovered: [TranscriptDraft] = []
        do {
            let retry = try await whisperKit.transcribe(audioArray: samples, decodeOptions: options)
            for result in retry {
                let segments = result.segments.filter { $0.noSpeechProb < 0.8 && $0.avgLogprob > -1.4 }
                guard !segments.isEmpty else { continue }
                recovered += WhisperTranscriptDraftBuilder.makeDrafts(
                    resultLanguage: options.language ?? result.language, resultText: result.text,
                    segments: segments.map { segment in
                        WhisperTranscriptSegment(start: Double(segment.start), end: Double(segment.end),
                            text: segment.text, words: (segment.words ?? []).map {
                                .init(text: $0.word, startTime: Double($0.start), endTime: Double($0.end))
                            })
                    }, sampleCount: samples.count, startingAt: startingAt)
            }
        } catch { try Task.checkCancellation() }
        let rescued = TranscriptMerger().merge(recovered).filter { !ASRRetry.suspect($0.text) }
        let good = original.filter { !ASRRetry.suspect($0.text) }
        let additions = rescued.filter { row in
            !good.contains { $0.endTime > row.startTime && $0.startTime < row.endTime }
        }
        await MainActor.run { ASRStatus.shared.retried(recovered: !additions.isEmpty) }
        return additions.isEmpty ? original : TranscriptMerger().merge(good + additions)
    }

    private func finishPreparation(with result: Result<Void, Error>) {
        preparationInProgress = false
        let waiters = preparationWaiters
        preparationWaiters.removeAll(keepingCapacity: true)
        for waiter in waiters {
            switch result {
            case .success:
                waiter.resume()
            case let .failure(error):
                waiter.resume(throwing: error)
            }
        }
    }
}
