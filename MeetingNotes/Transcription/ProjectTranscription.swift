import Foundation
import Observation

enum ASRRetry {
    // Require several voiced frames and variation. Avoid decoding long silence
    // or a constant DC offset a second time.
    static func voiced(_ samples: [Float]) -> Bool {
        guard samples.count >= 9_600 else { return false }
        var active = 0
        for i in stride(from: 0, through: samples.count - 320, by: 320) {
            let frame = samples[i..<(i + 320)]
            let mean = frame.reduce(0, +) / 320
            let energy = frame.reduce(Float(0)) { $0 + ($1 - mean) * ($1 - mean) }
            if energy.isFinite && energy > 0.0065 { active += 1 }
            if active >= 12 { return true }
        }
        return false
    }

    static func suspect(_ text: String) -> Bool {
        let chars = Array(text.filter { $0.isLetter || $0.isNumber }.suffix(120))
        guard chars.count >= 16 else { return false }
        for count in 1...min(12, chars.count / 5) {
            let tail = Array(chars.suffix(count * 5))
            if tail.indices.allSatisfy({ tail[$0] == tail[$0 % count] }) { return true }
        }
        return false
    }
}

@MainActor @Observable
final class ASRStatus {
    static let shared = ASRStatus()
    var notice: String?
    var retries = 0
    var recovered = 0
    func reset() { notice = nil; retries = 0; recovered = 0 }
    func retried(recovered success: Bool) { retries += 1; if success { recovered += 1 } }
}

enum RecordingASR: Sendable {
    case local, aliyun, qwen
    @TaskLocal static var current: RecordingASR = .local
}

enum CloudSetupError: Error { case needsConfiguration }

struct ProjectTranscriptionController: TranscriptionModelControlling {
    @TaskLocal static var scope: UUID?
    let local: any TranscriptionModelControlling
    let credentials: any CredentialStore
    func status(for mode: TranscriptionQualityMode) async -> TranscriptionModelStatus { await local.status(for: mode) }
    func prepare(mode: TranscriptionQualityMode) async throws { try await local.prepare(mode: mode) }
    func service(mode: TranscriptionQualityMode) async throws -> any TranscriptionService {
        let terms = await MainActor.run {
            let store = MeetingProjects.shared
            let project = Self.scope.map { store.project(of: $0) } ?? store.active
            return store.terms(in: project).prefix(60).map(\.preferred)
        }
        var cloud: BailianASR?
        if RecordingASR.current != .local {
            if let key = try? credentials.value(for: .bailian),
               let url = BailianASR.endpoint(workspace: UserDefaults.standard.string(forKey: "asr.workspace") ?? "",
                                             region: UserDefaults.standard.string(forKey: "asr.region") ?? "cn-beijing"),
               !key.isEmpty {
                cloud = BailianASR(url: url, key: key, terms: terms, enhanced: RecordingASR.current == .qwen)
            } else {
                throw CloudSetupError.needsConfiguration
            }
        }
        let fallback = cloud == nil ? try await local.service(mode: mode) : nil
        return ProjectASR(controller: local, mode: mode, local: fallback, terms: terms, cloud: cloud)
    }
}

actor ProjectASR: TranscriptionService {
    let controller: any TranscriptionModelControlling
    let mode: TranscriptionQualityMode
    private var local: (any TranscriptionService)?
    private let terms: [String]
    private var cloud: BailianASR?
    init(controller: any TranscriptionModelControlling, mode: TranscriptionQualityMode,
         local: (any TranscriptionService)?, terms: [String], cloud: BailianASR?) {
        self.controller = controller; self.mode = mode; self.local = local
        self.terms = terms; self.cloud = cloud
    }

    func prepare() async throws { try await local?.prepare() }

    func transcribe(samples: [Float], startingAt: TimeInterval) async throws -> [TranscriptDraft] {
        try Task.checkCancellation()
        if let cloud, !samples.isEmpty {
            do {
                let drafts = try await cloud.transcribe(samples, at: startingAt)
                if !drafts.isEmpty || !ASRRetry.voiced(samples) { return drafts }
                await MainActor.run { ASRStatus.shared.notice = "阿里云未返回有效文字，已转本地复核此段。" }
            } catch {
                try Task.checkCancellation()
                self.cloud = nil
                await MainActor.run { ASRStatus.shared.notice = "阿里云转写失败，本次余下音频改用本地模型。请检查密钥、工作空间与网络。" }
            }
        }
        let service: any TranscriptionService
        if let local { service = local }
        else { service = try await controller.service(mode: mode); local = service }
        if let whisper = service as? WhisperKitTranscriptionService {
            return try await whisper.transcribe(samples: samples, startingAt: startingAt, terms: terms)
        }
        return try await service.transcribe(samples: samples, startingAt: startingAt)
    }
}
