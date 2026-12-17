import CoreML
import Foundation

/// FluidAudio remains the only segmenter and checks for multiple speakers
/// before the independent, fixed-length ReDimNet verification pass.
struct DualVoiceprintExtractor: VoiceprintExtracting {
    let primary: any VoiceprintExtracting
    private let verifier = ReDimNetVerifier()
    init(primary: any VoiceprintExtracting) { self.primary = primary }

    func verifyPhraseWindow(_ samples: [Float]) async throws -> [Float]? {
        guard samples.count == 96_000 else { return nil }
        return try await verifier.embedding(samples)
    }

    func extractForGrouping(samples: [Float]) async throws -> VoiceprintEmbedding? {
        // ReDimNet requires six seconds. A short turn is only evidence for
        // grouping, so keep the primary model's real speech duration.
        try await primary.extractForGrouping(samples: samples)
    }

    func extractVoiceprint(samples: [Float]) async throws -> VoiceprintEmbedding {
        var result = try await primary.extractVoiceprint(samples: samples)
        try Task.checkCancellation()
        result.verification = try await verifier.embedding(samples)
        try Task.checkCancellation()
        return result
    }
}

actor ReDimNetVerifier {
    private var cached: MLModel?
    private static let frames = 96_000

    // Pick the six-second window with the most active 20ms frames. Capping
    // frame energy prevents an isolated spike from attracting the window.
    static func window(_ samples: [Float]) throws -> [Float] {
        try VoiceprintQuality.validate(samples: samples)
        if samples.count == frames { return samples }
        if samples.count < frames { return samples + samples.prefix(frames - samples.count) }
        let step = 320, width = frames / 320
        var weights = [Double]()
        for i in stride(from: 0, through: samples.count - step, by: step) {
            let power = samples[i..<(i+step)].reduce(Float(0)) { $0 + $1 * $1 }
            weights.append(min(1, Double(power) / 0.128))
        }
        var score = weights.prefix(width).reduce(0,+), best = score, start = 0
        for i in width..<weights.count {
            score += weights[i] - weights[i-width]
            if score > best { best = score; start = (i-width+1)*step }
        }
        return Array(samples[start..<(start+frames)])
    }

    func embedding(_ samples: [Float]) throws -> [Float] {
        try Task.checkCancellation()
        let signal = try Self.window(samples)
        if cached == nil {
            guard let url = Bundle.main.url(forResource: "MNVerify192", withExtension: "mlmodelc") else {
                throw VoiceprintError.incompatibleModel
            }
            let config = MLModelConfiguration()
            config.computeUnits = .cpuOnly
            cached = try MLModel(contentsOf: url, configuration: config)
        }
        guard let model = cached else { throw VoiceprintError.incompatibleModel }
        let input = try MLMultiArray(shape: [1,96_000], dataType: .float32)
        input.withUnsafeMutableBytes { raw, _ in
            signal.withUnsafeBytes { raw.copyMemory(from: $0) }
        }
        try Task.checkCancellation()
        let features = try MLDictionaryFeatureProvider(dictionary: ["audio": input])
        let prediction = try model.prediction(from: features)
        guard let values = prediction.featureValue(for: "voice")?.multiArrayValue, values.count == 192 else {
            throw VoiceprintError.invalidEmbedding
        }
        return try VoiceprintQuality.normalized((0..<192).map { values[$0].floatValue }, dimensions: 192)
    }
}

extension DualVoiceprintExtractor: VoiceBoundaryExtracting {
    func separationMask(_ samples: [Float]) async throws -> [Int] {
        guard let detector = primary as? any VoiceBoundaryExtracting else { throw VoiceprintError.incompatibleModel }
        return try await detector.separationMask(samples)
    }
}
