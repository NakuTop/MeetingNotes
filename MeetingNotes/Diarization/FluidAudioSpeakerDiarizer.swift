@preconcurrency import CoreML
import AVFoundation
import FluidAudio
import Foundation
import os

protocol DiarizationEngine: VoiceprintExtracting {
    func prepareModels(directory: URL) async throws

    func process(
        audioSource: DiarizationDiskAudioSource,
        audioLoadingSeconds: TimeInterval
    ) async throws -> [SpeakerInterval]

    func process(audioSource: DiarizationDiskAudioSource, audioLoadingSeconds: TimeInterval,
                 speakerCount: SpeakerCountConstraint) async throws -> [SpeakerInterval]
    func analyze(audioSource: DiarizationDiskAudioSource, audioLoadingSeconds: TimeInterval,
                 speakerCount: SpeakerCountConstraint, reviewSpans: [SpeakerReviewSpan]) async throws -> SpeakerDiarizationAnalysis
}

extension DiarizationEngine {
    func analyze(audioSource: DiarizationDiskAudioSource, audioLoadingSeconds: TimeInterval,
                 speakerCount: SpeakerCountConstraint, reviewSpans: [SpeakerReviewSpan]) async throws -> SpeakerDiarizationAnalysis {
        .init(intervals: try await process(audioSource: audioSource, audioLoadingSeconds: audioLoadingSeconds,
                                          speakerCount: speakerCount))
    }
    func extractVoiceprint(samples: [Float]) async throws -> VoiceprintEmbedding {
        throw VoiceprintError.invalidEmbedding
    }
    func process(audioSource: DiarizationDiskAudioSource, audioLoadingSeconds: TimeInterval,
                 speakerCount: SpeakerCountConstraint) async throws -> [SpeakerInterval] {
        guard speakerCount == .automatic else { throw SpeakerDiarizationError.unsupportedSpeakerCount }
        return try await process(audioSource: audioSource, audioLoadingSeconds: audioLoadingSeconds)
    }
}

protocol DiarizationAudioConverting: Sendable {
    func convert(
        inputURL: URL,
        rawOutputURL: URL,
        targetSampleRate: Int
    ) async throws -> Int
}

struct DiarizationTimelineLimits: Sendable {
    let maximumTimelineFrames: Int64
    let maximumSingleGapFrames: Int64
    let maximumTimelineByteCount: Int64

    // The local diarization path intentionally supports at most a 12-hour
    // stitched meeting with no single positive gap longer than 2 hours.
    static let production = DiarizationTimelineLimits(
        maximumTimelineFrames: 12 * 60 * 60 * 48_000,
        maximumSingleGapFrames: 2 * 60 * 60 * 48_000,
        maximumTimelineByteCount:
            12 * 60 * 60 * 48_000
                * Int64(MemoryLayout<Float>.stride)
    )
}

struct DiarizationDiskAudioSource: StreamingAudioSampleSource {
    private let mappedData: Data
    let fileURL: URL
    let sampleCount: Int

    init(mappedData: Data, fileURL: URL) throws {
        guard mappedData.count.isMultiple(
            of: MemoryLayout<Float>.stride
        ) else {
            throw SpeakerDiarizationError.conversionFailed
        }
        self.mappedData = mappedData
        self.fileURL = fileURL
        sampleCount = mappedData.count / MemoryLayout<Float>.stride
    }

    func copySamples(
        into destination: UnsafeMutablePointer<Float>,
        offset: Int,
        count: Int
    ) throws {
        guard count > 0, sampleCount > 0 else {
            return
        }
        let clampedOffset = max(0, offset)
        guard clampedOffset < sampleCount else {
            return
        }
        let available = min(sampleCount - clampedOffset, count)
        mappedData.withUnsafeBytes { rawBuffer in
            let floats = rawBuffer.bindMemory(to: Float.self)
            destination.update(
                from: floats.baseAddress!.advanced(by: clampedOffset),
                count: available
            )
        }
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}

actor FluidAudioSpeakerDiarizer: SpeakerDiarizing, VoiceprintExtracting {
    private static let logger = Logger(
        subsystem: "MeetingNotes",
        category: "SpeakerDiarization"
    )
    private static let sourceSampleRate = 48_000
    private static let targetSampleRate = 16_000
    private static let bufferFrameCount: AVAudioFrameCount = 16_384
    // Some CAF recordings declare one final 48 kHz encoder packet whose
    // decoded payload is shorter. Never synthesize more than that one packet.
    private static let maximumDecodedTailShortfallFrames: Int64 = 1_024
    // FluidAudio 0.12.6 diarization timestamps follow the segmentation
    // model's output grid over its 10-second window, rather than exact 16 kHz
    // sample positions. One tenth of a second is a conservative frame bound.
    private static let modelFrameEndTolerance: TimeInterval = 0.1

    private let modelsDirectory: URL
    private let sourceLoader: any MeetingTrackAudioSourceLoading
    private let engine: any DiarizationEngine
    private let converter: any DiarizationAudioConverting
    private let temporaryDirectory: URL
    private let timelineLimits: DiarizationTimelineLimits
    private var modelsArePrepared = false
    private var operationIsActive = false
    private var operationWaiters: [OperationWaiter] = []

    init(
        modelsDirectory: URL,
        sourceLoader: any MeetingTrackAudioSourceLoading
    ) {
        self.modelsDirectory = modelsDirectory
        self.sourceLoader = sourceLoader
        engine = OfflineFluidAudioDiarizationEngine()
        converter = AVAudioDiarizationConverter()
        temporaryDirectory = FileManager.default.temporaryDirectory
        timelineLimits = .production
    }

    init(
        modelsDirectory: URL,
        sourceLoader: any MeetingTrackAudioSourceLoading,
        engine: any DiarizationEngine,
        converter: any DiarizationAudioConverting,
        temporaryDirectory: URL,
        timelineLimits: DiarizationTimelineLimits = .production
    ) {
        self.modelsDirectory = modelsDirectory
        self.sourceLoader = sourceLoader
        self.engine = engine
        self.converter = converter
        self.temporaryDirectory = temporaryDirectory
        self.timelineLimits = timelineLimits
    }

    func diarize(
        source: MeetingAudioSource
    ) async throws -> [SpeakerInterval] {
        try await diarize(source: source, speakerCount: .automatic)
    }

    func extractVoiceprint(samples: [Float]) async throws -> VoiceprintEmbedding {
        try VoiceprintQuality.validate(samples: samples)
        try await acquireExclusiveOperation()
        defer { releaseExclusiveOperation() }
        try Task.checkCancellation()
        try await prepareModelsIfNeeded()
        let result = try await engine.extractVoiceprint(samples: samples)
        try Task.checkCancellation()
        return result
    }

    func extractForGrouping(samples: [Float]) async throws -> VoiceprintEmbedding? {
        _ = try VoiceprintQuality.shortSignal(samples)
        try await acquireExclusiveOperation()
        defer { releaseExclusiveOperation() }
        try Task.checkCancellation()
        try await prepareModelsIfNeeded()
        let result = try await engine.extractForGrouping(samples: samples)
        try Task.checkCancellation()
        return result
    }

    func diarize(source: MeetingAudioSource, speakerCount: SpeakerCountConstraint) async throws -> [SpeakerInterval] {
        try await analyze(source: source, speakerCount: speakerCount, reviewSpans: []).intervals
    }

    func analyze(source: MeetingAudioSource, speakerCount: SpeakerCountConstraint,
                 reviewSpans: [SpeakerReviewSpan]) async throws -> SpeakerDiarizationAnalysis {
        guard speakerCount.isValid else { throw SpeakerDiarizationError.invalidSpeakerCount }
        try await acquireExclusiveOperation()
        defer { releaseExclusiveOperation() }
        try Task.checkCancellation()

        try await prepareModelsIfNeeded()

        let timelineAudio: PreparedTimelineAudio
        do {
            timelineAudio = try await makeTimelineAudio(for: source)
        } catch is CancellationError {
            throw CancellationError()
        } catch SpeakerDiarizationError.invalidSource {
            Self.logger.error(
                "stage=source_validation outcome=failed segment_count=\(source.resolvedSegments.count, privacy: .public)"
            )
            throw SpeakerDiarizationError.invalidSource
        } catch SpeakerDiarizationError.timelineAssemblyFailed {
            Self.logger.error(
                "stage=timeline_assembly outcome=failed segment_count=\(source.resolvedSegments.count, privacy: .public)"
            )
            throw SpeakerDiarizationError.timelineAssemblyFailed
        } catch {
            Self.logger.error(
                "stage=timeline_assembly outcome=failed segment_count=\(source.resolvedSegments.count, privacy: .public)"
            )
            throw SpeakerDiarizationError.timelineAssemblyFailed
        }
        defer { timelineAudio.cleanup() }

        let diskSource: DiarizationDiskAudioSource
        let loadDuration: TimeInterval
        do {
            (diskSource, loadDuration) =
                try await makeDiskBackedSource(
                    from: timelineAudio.url
                )
        } catch is CancellationError {
            throw CancellationError()
        } catch SpeakerDiarizationError.conversionFailed {
            Self.logger.error(
                "stage=conversion outcome=failed duration_ms=\(Int(timelineAudio.duration * 1_000), privacy: .public)"
            )
            throw SpeakerDiarizationError.conversionFailed
        } catch {
            Self.logger.error(
                "stage=conversion outcome=failed duration_ms=\(Int(timelineAudio.duration * 1_000), privacy: .public)"
            )
            throw SpeakerDiarizationError.conversionFailed
        }
        defer { diskSource.cleanup() }

        let analysis: SpeakerDiarizationAnalysis
        do {
            analysis = try await engine.analyze(
                audioSource: diskSource,
                audioLoadingSeconds: loadDuration,
                speakerCount: speakerCount,
                reviewSpans: reviewSpans
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch SpeakerDiarizationError.inferenceFailed {
            Self.logger.error(
                "stage=inference outcome=failed sample_count=\(diskSource.sampleCount, privacy: .public)"
            )
            throw SpeakerDiarizationError.inferenceFailed
        } catch {
            Self.logger.error(
                "stage=inference outcome=failed sample_count=\(diskSource.sampleCount, privacy: .public)"
            )
            throw SpeakerDiarizationError.inferenceFailed
        }

        let intervals = analysis.intervals
        do {
            let validated = try validatedIntervals(intervals, timelineDuration: timelineAudio.duration)
            let refinements = try analysis.refinements.map { region in
                try Task.checkCancellation()
                guard region.span.start.isFinite, region.span.end.isFinite,
                      region.span.start >= 0, region.span.end <= timelineAudio.duration + Self.modelFrameEndTolerance,
                      region.span.end > region.span.start, region.span.end - region.span.start <= 20.001 else {
                    throw SpeakerDiarizationError.resultValidationFailed
                }
                return SpeakerRefinedRegion(span: region.span,
                    intervals: try validatedIntervals(region.intervals, timelineDuration: timelineAudio.duration),
                    matches: region.matches)
            }
            return .init(intervals: validated, refinements: refinements)
        } catch is CancellationError {
            throw CancellationError()
        } catch SpeakerDiarizationError.resultValidationFailed {
            Self.logger.error(
                "stage=result_validation outcome=failed interval_count=\(intervals.count, privacy: .public)"
            )
            throw SpeakerDiarizationError.resultValidationFailed
        } catch {
            Self.logger.error(
                "stage=result_validation outcome=failed interval_count=\(intervals.count, privacy: .public)"
            )
            throw SpeakerDiarizationError.resultValidationFailed
        }
    }

    private func acquireExclusiveOperation() async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (
                    continuation:
                        CheckedContinuation<Void, Error>
                ) in
                if Task.isCancelled {
                    continuation.resume(
                        throwing: CancellationError()
                    )
                } else if !operationIsActive {
                    operationIsActive = true
                    continuation.resume()
                } else {
                    operationWaiters.append(
                        OperationWaiter(
                            id: waiterID,
                            continuation: continuation
                        )
                    )
                }
            }
        } onCancel: {
            Task {
                await self.cancelOperationWaiter(id: waiterID)
            }
        }
    }

    private func cancelOperationWaiter(id: UUID) {
        guard let index = operationWaiters.firstIndex(
            where: { $0.id == id }
        ) else {
            return
        }
        operationWaiters.remove(at: index).continuation.resume(
            throwing: CancellationError()
        )
    }

    private func releaseExclusiveOperation() {
        guard !operationWaiters.isEmpty else {
            operationIsActive = false
            return
        }
        operationWaiters.removeFirst().continuation.resume()
    }

    private func prepareModelsIfNeeded() async throws {
        guard !modelsArePrepared else {
            return
        }
        do {
            try Task.checkCancellation()
            try FileManager.default.createDirectory(
                at: modelsDirectory,
                withIntermediateDirectories: true
            )
            try await engine.prepareModels(directory: modelsDirectory)
            try Task.checkCancellation()
            modelsArePrepared = true
        } catch is CancellationError {
            throw CancellationError()
        } catch SpeakerDiarizationError.modelPreparationFailed {
            Self.logger.error(
                "stage=model_preparation outcome=failed"
            )
            throw SpeakerDiarizationError.modelPreparationFailed
        } catch {
            Self.logger.error(
                "stage=model_preparation outcome=failed"
            )
            throw SpeakerDiarizationError.modelPreparationFailed
        }
    }

    private func makeTimelineAudio(
        for source: MeetingAudioSource
    ) async throws -> PreparedTimelineAudio {
        let plan = try makeTimelinePlan(for: source)

        let outputURL = temporaryDirectory.appendingPathComponent(
            "meeting-notes-diarization-\(UUID().uuidString).caf"
        )
        do {
            let format = try requiredSourceFormat()
            let outputFile = try AVAudioFile(
                forWriting: outputURL,
                settings: format.settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            defer { outputFile.close() }

            for segment in plan.segments {
                try Task.checkCancellation()
                try writeSilence(
                    frameCount: segment.gapFrames,
                    format: format,
                    to: outputFile
                )
                try await appendSegment(
                    source: source,
                    segmentIndex: segment.index,
                    expectedFrames: segment.frameCount,
                    expectedFormat: format,
                    to: outputFile
                )
            }
            outputFile.close()
            return PreparedTimelineAudio(
                url: outputURL,
                duration: Double(plan.totalFrames)
                    / Double(Self.sourceSampleRate)
            )
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }
    }

    private func makeTimelinePlan(
        for source: MeetingAudioSource
    ) throws -> DiarizationTimelinePlan {
        let segmentCount = source.resolvedSegments.count
        guard segmentCount > 0,
              source.segmentFrameCounts.count == segmentCount,
              source.segmentStartTimes.count == segmentCount,
              source.sampleRate == Double(Self.sourceSampleRate),
              source.channelCount == 1,
              timelineLimits.maximumTimelineFrames > 0,
              timelineLimits.maximumSingleGapFrames >= 0,
              timelineLimits.maximumSingleGapFrames
                <= timelineLimits.maximumTimelineFrames,
              timelineLimits.maximumTimelineByteCount > 0 else {
            throw SpeakerDiarizationError.invalidSource
        }

        var checkedSourceFrames: Int64 = 0
        for frameCount in source.segmentFrameCounts {
            guard frameCount > 0 else {
                throw SpeakerDiarizationError.invalidSource
            }
            let addition = checkedSourceFrames.addingReportingOverflow(
                frameCount
            )
            guard !addition.overflow,
                  addition.partialValue
                    <= timelineLimits.maximumTimelineFrames else {
                throw SpeakerDiarizationError.invalidSource
            }
            checkedSourceFrames = addition.partialValue
        }
        guard checkedSourceFrames == source.totalFrames else {
            throw SpeakerDiarizationError.invalidSource
        }

        let maximumStartTime =
            Double(timelineLimits.maximumTimelineFrames)
                / Double(Self.sourceSampleRate)
        var outputFrames: Int64 = 0
        var segments: [DiarizationTimelineSegmentPlan] = []
        segments.reserveCapacity(segmentCount)

        for index in 0..<segmentCount {
            let startTime = source.segmentStartTimes[index]
            guard startTime.isFinite,
                  startTime >= 0,
                  startTime <= maximumStartTime else {
                throw SpeakerDiarizationError.invalidSource
            }
            let startFrameValue =
                startTime * Double(Self.sourceSampleRate)
            guard startFrameValue.isFinite,
                  startFrameValue >= 0,
                  startFrameValue
                    <= Double(timelineLimits.maximumTimelineFrames) else {
                throw SpeakerDiarizationError.invalidSource
            }
            let roundedStartFrame = startFrameValue.rounded()
            guard roundedStartFrame >= 0,
                  roundedStartFrame
                    <= Double(timelineLimits.maximumTimelineFrames) else {
                throw SpeakerDiarizationError.invalidSource
            }
            let startFrame = Int64(roundedStartFrame)

            let gap = startFrame.subtractingReportingOverflow(outputFrames)
            guard !gap.overflow,
                  gap.partialValue >= 0,
                  gap.partialValue
                    <= timelineLimits.maximumSingleGapFrames else {
                throw SpeakerDiarizationError.invalidSource
            }

            let frameCount = source.segmentFrameCounts[index]
            let end = startFrame.addingReportingOverflow(frameCount)
            guard !end.overflow,
                  end.partialValue
                    <= timelineLimits.maximumTimelineFrames else {
                throw SpeakerDiarizationError.invalidSource
            }
            let byteCount = end.partialValue
                .multipliedReportingOverflow(
                    by: Int64(MemoryLayout<Float>.stride)
                )
            guard !byteCount.overflow,
                  byteCount.partialValue
                    <= timelineLimits.maximumTimelineByteCount else {
                throw SpeakerDiarizationError.invalidSource
            }

            segments.append(
                DiarizationTimelineSegmentPlan(
                    index: index,
                    gapFrames: gap.partialValue,
                    frameCount: frameCount
                )
            )
            outputFrames = end.partialValue
        }

        return DiarizationTimelinePlan(
            segments: segments,
            totalFrames: outputFrames
        )
    }

    private func appendSegment(
        source: MeetingAudioSource,
        segmentIndex: Int,
        expectedFrames: Int64,
        expectedFormat: AVAudioFormat,
        to outputFile: AVAudioFile
    ) async throws {
        do {
            try await sourceLoader.confirmSegmentIdentity(
                in: source,
                segmentIndex: segmentIndex
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SpeakerDiarizationError.invalidSource
        }
        let inputFile = try AVAudioFile(
            forReading: source.segmentURLs[segmentIndex]
        )
        do {
            try await sourceLoader.confirmSegmentIdentity(
                in: source,
                segmentIndex: segmentIndex
            )
        } catch {
            inputFile.close()
            if error is CancellationError {
                throw CancellationError()
            }
            throw SpeakerDiarizationError.invalidSource
        }
        defer { inputFile.close() }

        let inputFormat = inputFile.processingFormat
        guard inputFormat.sampleRate == expectedFormat.sampleRate,
              inputFormat.channelCount == expectedFormat.channelCount,
              inputFormat.commonFormat == .pcmFormatFloat32,
              inputFile.length <= expectedFrames else {
            throw SpeakerDiarizationError.timelineAssemblyFailed
        }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: expectedFormat,
            frameCapacity: Self.bufferFrameCount
        ) else {
            throw SpeakerDiarizationError.timelineAssemblyFailed
        }

        var progress = try DiarizationSegmentReadProgress(
            expectedFrames: expectedFrames
        )
        while progress.shouldRead {
            try Task.checkCancellation()
            let requested = AVAudioFrameCount(
                min(
                    Int64(Self.bufferFrameCount),
                    progress.remainingFrames
                )
            )
            buffer.frameLength = 0
            let decodedFrames: Int64
            if progress.framesRead > 0,
               inputFile.framePosition >= inputFile.length {
                decodedFrames = 0
            } else {
                try inputFile.read(into: buffer, frameCount: requested)
                decodedFrames = Int64(buffer.frameLength)
            }
            let decision = try progress.recordRead(
                requestedFrames: Int64(requested),
                decodedFrames: decodedFrames
            )
            if decodedFrames > 0 {
                try outputFile.write(from: buffer)
            }
            if decision == .endOfFile {
                break
            }
        }

        let paddingFrames = try progress.paddingFrames(
            maximum: Self.maximumDecodedTailShortfallFrames
        )
        try writeSilence(
            frameCount: paddingFrames,
            format: expectedFormat,
            to: outputFile
        )
        let completedFrames = progress.framesRead.addingReportingOverflow(
            paddingFrames
        )
        guard !completedFrames.overflow,
              completedFrames.partialValue == expectedFrames else {
            throw SpeakerDiarizationError.timelineAssemblyFailed
        }
    }

    private func writeSilence(
        frameCount: Int64,
        format: AVAudioFormat,
        to outputFile: AVAudioFile
    ) throws {
        guard frameCount >= 0 else {
            throw SpeakerDiarizationError.timelineAssemblyFailed
        }
        guard frameCount > 0 else {
            return
        }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: Self.bufferFrameCount
        ), let channel = buffer.floatChannelData?.pointee else {
            throw SpeakerDiarizationError.timelineAssemblyFailed
        }

        var remaining = frameCount
        while remaining > 0 {
            try Task.checkCancellation()
            let count = AVAudioFrameCount(
                min(Int64(Self.bufferFrameCount), remaining)
            )
            buffer.frameLength = count
            channel.update(
                repeating: 0,
                count: Int(count)
            )
            try outputFile.write(from: buffer)
            remaining -= Int64(count)
        }
    }

    private func requiredSourceFormat() throws -> AVAudioFormat {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(Self.sourceSampleRate),
            channels: 1,
            interleaved: false
        ) else {
            throw SpeakerDiarizationError.timelineAssemblyFailed
        }
        return format
    }

    private func makeDiskBackedSource(
        from audioURL: URL
    ) async throws -> (
        source: DiarizationDiskAudioSource,
        loadDuration: TimeInterval
    ) {
        let startedAt = Date()
        let rawURL = temporaryDirectory.appendingPathComponent(
            "meeting-notes-fluidaudio-\(UUID().uuidString).raw"
        )
        do {
            let convertedCount = try await converter.convert(
                inputURL: audioURL,
                rawOutputURL: rawURL,
                targetSampleRate: Self.targetSampleRate
            )
            try Task.checkCancellation()
            let mappedData = try Data(
                contentsOf: rawURL,
                options: [.mappedIfSafe]
            )
            let source = try DiarizationDiskAudioSource(
                mappedData: mappedData,
                fileURL: rawURL
            )
            guard source.sampleCount == convertedCount,
                  source.sampleCount > 0 else {
                throw SpeakerDiarizationError.conversionFailed
            }
            return (
                source,
                Date().timeIntervalSince(startedAt)
            )
        } catch {
            try? FileManager.default.removeItem(at: rawURL)
            throw error
        }
    }

    private func validatedIntervals(
        _ intervals: [SpeakerInterval],
        timelineDuration: TimeInterval
    ) throws -> [SpeakerInterval] {
        return try intervals.map { interval in
            let speakerID = interval.rawSpeakerID
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !speakerID.isEmpty,
                  interval.startTime.isFinite,
                  interval.endTime.isFinite,
                  interval.startTime >= 0,
                  interval.endTime > interval.startTime,
                  interval.endTime
                    <= timelineDuration
                        + Self.modelFrameEndTolerance else {
                throw SpeakerDiarizationError.resultValidationFailed
            }
            let clampedEnd = min(
                interval.endTime,
                timelineDuration
            )
            guard clampedEnd > interval.startTime else {
                throw SpeakerDiarizationError.resultValidationFailed
            }
            return SpeakerInterval(
                rawSpeakerID: speakerID,
                startTime: interval.startTime,
                endTime: clampedEnd
            )
        }
    }
}

struct DiarizationSegmentReadProgress: Sendable {
    enum Decision: Equatable, Sendable {
        case continueReading
        case endOfFile
        case complete
    }

    let expectedFrames: Int64
    private(set) var framesRead: Int64 = 0
    private(set) var reachedEndOfFile = false

    var remainingFrames: Int64 {
        expectedFrames - framesRead
    }

    var shouldRead: Bool {
        !reachedEndOfFile && framesRead < expectedFrames
    }

    init(expectedFrames: Int64) throws {
        guard expectedFrames > 0 else {
            throw SpeakerDiarizationError.timelineAssemblyFailed
        }
        self.expectedFrames = expectedFrames
    }

    mutating func recordRead(
        requestedFrames: Int64,
        decodedFrames: Int64
    ) throws -> Decision {
        guard !reachedEndOfFile,
              framesRead < expectedFrames,
              requestedFrames > 0,
              requestedFrames <= remainingFrames,
              decodedFrames >= 0,
              decodedFrames <= requestedFrames else {
            throw SpeakerDiarizationError.timelineAssemblyFailed
        }
        let updatedFrames = framesRead.addingReportingOverflow(
            decodedFrames
        )
        guard !updatedFrames.overflow,
              updatedFrames.partialValue <= expectedFrames else {
            throw SpeakerDiarizationError.timelineAssemblyFailed
        }
        framesRead = updatedFrames.partialValue
        if decodedFrames == 0 {
            reachedEndOfFile = true
            return .endOfFile
        }
        if framesRead == expectedFrames {
            return .complete
        }
        return .continueReading
    }

    func paddingFrames(maximum: Int64) throws -> Int64 {
        guard framesRead > 0,
              reachedEndOfFile || framesRead == expectedFrames,
              maximum >= 0 else {
            throw SpeakerDiarizationError.timelineAssemblyFailed
        }
        let shortfall = expectedFrames.subtractingReportingOverflow(
            framesRead
        )
        guard !shortfall.overflow,
              shortfall.partialValue >= 0,
              shortfall.partialValue <= maximum else {
            throw SpeakerDiarizationError.timelineAssemblyFailed
        }
        return shortfall.partialValue
    }
}

private struct OperationWaiter {
    let id: UUID
    let continuation: CheckedContinuation<Void, Error>
}

private struct PreparedTimelineAudio: Sendable {
    let url: URL
    let duration: TimeInterval

    func cleanup() {
        try? FileManager.default.removeItem(at: url)
    }
}

private struct DiarizationTimelinePlan: Sendable {
    let segments: [DiarizationTimelineSegmentPlan]
    let totalFrames: Int64
}

private struct DiarizationTimelineSegmentPlan: Sendable {
    let index: Int
    let gapFrames: Int64
    let frameCount: Int64
}

actor OfflineFluidAudioDiarizationEngine: DiarizationEngine {
    static var productionConfig: OfflineDiarizerConfig {
        var config = OfflineDiarizerConfig(clusteringThreshold: 0.7045655)
        // Keep actual overlap evidence instead of trimming one speaker away.
        // Overlap is still excluded from clean speaker embedding extraction.
        config.postProcessing.exclusiveSegments = false
        return config
    }

    static func configuration(for speakerCount: SpeakerCountConstraint) throws -> OfflineDiarizerConfig {
        guard speakerCount.isValid else { throw SpeakerDiarizationError.invalidSpeakerCount }
        switch speakerCount {
        case .automatic: return productionConfig
        case let .exact(count): return productionConfig.withSpeakers(exactly: count)
        case let .range(minimum, maximum): return productionConfig.withSpeakers(min: minimum, max: maximum)
        }
    }

    private var models: OfflineDiarizerModels?

    func extractVoiceprint(samples: [Float]) async throws -> VoiceprintEmbedding {
        try VoiceprintQuality.validate(samples: samples)
        return try await singleSpeakerEmbedding(samples, minimumSpeech: 4)
    }

    func extractForGrouping(samples: [Float]) async throws -> VoiceprintEmbedding? {
        _ = try VoiceprintQuality.shortSignal(samples)
        // Use the SDK's normal segmentation and clean-frame masks on the
        // original signal. Never repeat a word to meet a duration threshold.
        return try await singleSpeakerEmbedding(samples, minimumSpeech: Self.productionConfig.minSegmentDuration)
    }

    private func singleSpeakerEmbedding(_ samples: [Float], minimumSpeech: Double) async throws -> VoiceprintEmbedding {
        try Task.checkCancellation()
        guard let models else { throw SpeakerDiarizationError.modelPreparationFailed }
        // Do not force a single-speaker count: that would conceal mixed speech.
        let manager = OfflineDiarizerManager(config: Self.productionConfig)
        manager.initialize(models: models)
        let result = try await manager.process(audio: samples)
        try Task.checkCancellation()
        let speakers = Set(result.segments.map(\.speakerId))
        guard !speakers.isEmpty else { throw VoiceprintError.poorAudio }
        guard speakers.count == 1 else { throw VoiceprintError.multipleSpeakers }
        let duration = Double(samples.count) / 16_000
        var previousEnd: Double = 0
        var speech: Double = 0
        for segment in result.segments.sorted(by: { $0.startTimeSeconds < $1.startTimeSeconds }) {
            guard segment.startTimeSeconds.isFinite, segment.endTimeSeconds.isFinite,
                  segment.qualityScore.isFinite else { throw VoiceprintError.poorAudio }
            let start = max(0, Double(segment.startTimeSeconds))
            let end = min(duration, Double(segment.endTimeSeconds))
            if segment.qualityScore >= 0.5 { speech += max(0, end - max(start, previousEnd)) }
            previousEnd = max(previousEnd, end)
        }
        guard speech >= max(minimumSpeech, duration * 0.6),
              let id = speakers.first, let embedding = result.speakerDatabase?[id] else {
            throw VoiceprintError.poorAudio
        }
        return VoiceprintEmbedding(values: try VoiceprintQuality.normalized(embedding), speechSeconds: speech)
    }

    func prepareModels(directory: URL) async throws {
        guard models == nil else { return }
        let loaded = try await OfflineDiarizerModels.load(from: directory)
        try Task.checkCancellation()
        models = loaded
    }

    func process(
        audioSource: DiarizationDiskAudioSource,
        audioLoadingSeconds: TimeInterval
    ) async throws -> [SpeakerInterval] {
        try await process(audioSource: audioSource, audioLoadingSeconds: audioLoadingSeconds, speakerCount: .automatic)
    }

    func process(audioSource: DiarizationDiskAudioSource, audioLoadingSeconds: TimeInterval,
                 speakerCount: SpeakerCountConstraint) async throws -> [SpeakerInterval] {
        try await analyze(audioSource: audioSource, audioLoadingSeconds: audioLoadingSeconds,
                          speakerCount: speakerCount, reviewSpans: []).intervals
    }

    func analyze(audioSource: DiarizationDiskAudioSource, audioLoadingSeconds: TimeInterval,
                 speakerCount: SpeakerCountConstraint, reviewSpans: [SpeakerReviewSpan]) async throws -> SpeakerDiarizationAnalysis {
        try Task.checkCancellation()
        guard let models else { throw SpeakerDiarizationError.modelPreparationFailed }
        // A fresh manager owns this request's immutable count constraint;
        // expensive Core ML models are reused, not re-downloaded per meeting.
        let manager = OfflineDiarizerManager(config: try Self.configuration(for: speakerCount))
        manager.initialize(models: models)
        let result = try await manager.process(
            audioSource: audioSource,
            audioLoadingSeconds: audioLoadingSeconds
        )
        try Task.checkCancellation()
        let intervals = result.segments.map {
            SpeakerInterval(
                rawSpeakerID: $0.speakerId,
                startTime: TimeInterval($0.startTimeSeconds),
                endTime: TimeInterval($0.endTimeSeconds)
            )
        }
        guard !reviewSpans.isEmpty else { return .init(intervals: intervals) }
        let eligible = MeetingSpeakerReferencePolicy.eligibleIDs(result.segments.map {
            .init(interval: .init(rawSpeakerID: $0.speakerId, startTime: Double($0.startTimeSeconds),
                                  endTime: Double($0.endTimeSeconds)), quality: $0.qualityScore)
        })
        let references = (result.speakerDatabase ?? [:]).filter { eligible.contains($0.key) }
        guard !references.isEmpty else { return .init(intervals: intervals) }
        let windows = SpeakerReviewWindowPlanner.windows(spans: reviewSpans, intervals: intervals,
                                                         duration: Double(audioSource.sampleCount) / 16_000)
        var refined: [SpeakerRefinedRegion] = []
        for window in windows {
            try Task.checkCancellation()
            let start = Int((window.start * 16_000).rounded(.down))
            let end = min(audioSource.sampleCount, Int((window.end * 16_000).rounded(.down)))
            guard end > start else { continue }
            var samples = [Float](repeating: 0, count: end - start)
            try samples.withUnsafeMutableBufferPointer {
                try audioSource.copySamples(into: $0.baseAddress!, offset: start, count: $0.count)
            }
            guard samples.allSatisfy(\.isFinite) else { continue }
            do {
                // Short windows use automatic speaker count, never the whole
                // meeting's count. They reuse the existing in-memory models.
                let local = OfflineDiarizerManager(config: Self.productionConfig)
                local.initialize(models: models)
                let detail = try await local.process(audio: samples)
                try Task.checkCancellation()
                var matches: [String: SpeakerReferenceMatch] = [:]
                for (id, embedding) in detail.speakerDatabase ?? [:] {
                    matches[id] = MeetingSpeakerReferenceMatcher.match(embedding, against: references)
                }
                let offset = Double(start) / 16_000
                let limit = Double(end) / 16_000
                let localIntervals = detail.segments.compactMap { segment -> SpeakerInterval? in
                    let lower = offset + Double(segment.startTimeSeconds)
                    let upper = min(limit, offset + Double(segment.endTimeSeconds))
                    guard lower.isFinite, upper.isFinite, lower >= offset, upper > lower else { return nil }
                    return .init(rawSpeakerID: segment.speakerId, startTime: lower, endTime: upper)
                }
                if !localIntervals.isEmpty {
                    refined.append(.init(span: .init(start: offset, end: limit), intervals: localIntervals, matches: matches))
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                // Optional refinement must not discard a successful global
                // pass. No raw audio, embeddings or transcripts are logged.
                try Task.checkCancellation()
            }
        }
        return .init(intervals: intervals, refinements: refined)
    }
}

private struct AVAudioDiarizationConverter:
    DiarizationAudioConverting {
    func convert(
        inputURL: URL,
        rawOutputURL: URL,
        targetSampleRate: Int
    ) async throws -> Int {
        try Task.checkCancellation()
        let audioFile = try AVAudioFile(forReading: inputURL)
        defer { audioFile.close() }
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(targetSampleRate),
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(
            from: audioFile.processingFormat,
            to: targetFormat
        ), FileManager.default.createFile(
            atPath: rawOutputURL.path,
            contents: nil
        ) else {
            throw SpeakerDiarizationError.conversionFailed
        }
        let handle = try FileHandle(forWritingTo: rawOutputURL)
        defer { try? handle.close() }
        return try streamConvert(
            audioFile: audioFile,
            converter: converter,
            outputHandle: handle
        )
    }

    private func streamConvert(
        audioFile: AVAudioFile,
        converter: AVAudioConverter,
        outputHandle: FileHandle
    ) throws -> Int {
        let inputCapacity: AVAudioFrameCount = 16_384
        guard let inputBuffer = AVAudioPCMBuffer(
            pcmFormat: audioFile.processingFormat,
            frameCapacity: inputCapacity
        ) else {
            throw SpeakerDiarizationError.conversionFailed
        }
        let estimatedOutputFrames = AVAudioFrameCount(
            (
                Double(inputCapacity)
                    * converter.outputFormat.sampleRate
                    / audioFile.processingFormat.sampleRate
            ).rounded(.up)
        )
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: converter.outputFormat,
            frameCapacity: max(1_024, estimatedOutputFrames)
        ) else {
            throw SpeakerDiarizationError.conversionFailed
        }

        let inputComplete = OSAllocatedUnfairLock(initialState: false)
        let readError = OSAllocatedUnfairLock<Error?>(initialState: nil)
        nonisolated(unsafe) let capturedInputBuffer = inputBuffer
        let inputBlock: AVAudioConverterInputBlock = { _, status in
            if inputComplete.withLock({ $0 }) {
                status.pointee = .endOfStream
                return nil
            }
            do {
                let remaining = AVAudioFrameCount(
                    audioFile.length - audioFile.framePosition
                )
                let requested = min(inputCapacity, remaining)
                if requested > 0 {
                    try audioFile.read(
                        into: capturedInputBuffer,
                        frameCount: requested
                    )
                } else {
                    capturedInputBuffer.frameLength = 0
                }
            } catch {
                readError.withLock { $0 = error }
                capturedInputBuffer.frameLength = 0
            }
            guard capturedInputBuffer.frameLength > 0 else {
                inputComplete.withLock { $0 = true }
                status.pointee = .endOfStream
                return nil
            }
            status.pointee = .haveData
            return capturedInputBuffer
        }

        var totalSamples = 0
        while true {
            try Task.checkCancellation()
            outputBuffer.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(
                to: outputBuffer,
                error: &conversionError,
                withInputFrom: inputBlock
            )
            if conversionError != nil {
                throw SpeakerDiarizationError.conversionFailed
            }
            if readError.withLock({ $0 }) != nil {
                throw SpeakerDiarizationError.conversionFailed
            }
            let producedFrames = Int(outputBuffer.frameLength)
            if producedFrames > 0 {
                guard let samples =
                    outputBuffer.floatChannelData?.pointee else {
                    throw SpeakerDiarizationError.conversionFailed
                }
                try outputHandle.write(
                    contentsOf: Data(
                        bytes: samples,
                        count: producedFrames
                            * MemoryLayout<Float>.stride
                    )
                )
                totalSamples += producedFrames
            }
            if status == .endOfStream {
                return totalSamples
            }
        }
    }
}

/// A mask is local to a single ten-second model invocation. Never compare
/// class numbers across calls. Classes 1...3 are single speakers, 0 is
/// silence and 4...7 indicate concurrent speakers.
protocol VoiceBoundaryExtracting: Sendable {
    func separationMask(_ samples: [Float]) async throws -> [Int]
}

extension FluidAudioSpeakerDiarizer: VoiceBoundaryExtracting {
    func separationMask(_ samples: [Float]) async throws -> [Int] {
        guard let detector = engine as? any VoiceBoundaryExtracting else { throw VoiceprintError.incompatibleModel }
        try await acquireExclusiveOperation()
        defer { releaseExclusiveOperation() }
        try Task.checkCancellation()
        try await prepareModelsIfNeeded()
        return try await detector.separationMask(samples)
    }
}

extension OfflineFluidAudioDiarizationEngine: VoiceBoundaryExtracting {
    func separationMask(_ samples: [Float]) async throws -> [Int] {
        try Task.checkCancellation()
        guard let model = models?.segmentationModel, (1...160_000).contains(samples.count) else {
            throw VoiceprintError.incompatibleModel
        }
        let tensor = try MLMultiArray(shape:[1,1,160_000],dataType:.float32)
        tensor.withUnsafeMutableBytes { raw, _ in
            raw.initializeMemory(as:UInt8.self,repeating:0)
            samples.withUnsafeBytes { raw.copyMemory(from:$0) }
        }
        let provider = try MLDictionaryFeatureProvider(dictionary:["audio":tensor])
        let out = try await model.prediction(from:provider)
        try Task.checkCancellation()
        guard let logits = (out.featureValue(for:"segments") ?? out.featureValue(for:"log_probs"))?.multiArrayValue,
              logits.shape.count >= 2, let classes = logits.shape.last?.intValue, (7...8).contains(classes),
              logits.count == logits.shape[logits.shape.count-2].intValue * classes,
              logits.dataType == .float32, logits.strides.last?.intValue == 1,
              logits.strides[logits.shape.count-2].intValue == classes else {
            throw VoiceprintError.incompatibleModel
        }
        let frames = logits.count / classes
        guard (100...2000).contains(frames) else { throw VoiceprintError.incompatibleModel }
        return logits.withUnsafeBytes { buffer in
            let values = buffer.bindMemory(to:Float.self)
            var mask = [Int]()
            mask.reserveCapacity(frames)
            for offset in stride(from:0,to:logits.count,by:classes) {
                var best = 0
                for c in 1..<classes where values[offset+c] > values[offset+best] { best = c }
                mask.append(values[offset+best].isFinite ? best : 0)
            }
            return mask
        }
    }
}
