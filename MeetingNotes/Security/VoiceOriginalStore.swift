import CryptoKit
import Foundation

/// Published only inside the existing encrypted profile archive. Every clip
/// has its own random key. The application never writes a plaintext audio file.
struct VoiceOriginal: Codable, Sendable {
    let id: UUID
    let source: VoiceSampleSource
    let frames: Int
    let quality: Double
    let saved: Date
    let key: Data
    var primaryModel = VoiceprintEmbedding.currentModelID
    var secondModel = VoiceprintEmbedding.verifierID
    var rebuilt: RebuiltVoice?

    var info: VoiceSampleInfo {
        .init(id: id, source: source, learned: saved, enhanced: true,
              seconds: Double(frames) / 16_000, quality: quality)
    }
    func authenticatedData(owner: UUID) -> Data {
        Data("original-v1|\(owner)|\(id)|\(source.meetingKey)|\(source.track.rawValue)|\(source.startMS)|\(source.endMS)|\(frames)".utf8)
    }
}

struct RebuiltVoice: Codable, Sendable {
    let model: String
    let verifier: String
    let primary: [Float]
    let secondary: [Float]
    let speech: Double
    var current: Bool { model == VoiceprintEmbedding.currentModelID && verifier == VoiceprintEmbedding.verifierID }
}

struct VoiceOriginalStore: Sendable {
    let directory: URL
    private var folder: URL { directory.appendingPathComponent("Originals", isDirectory: true) }
    private func location(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".gcm") }

    private func checkDirectory(create: Bool) throws {
        let files = FileManager.default
        if create {
            try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        for path in [directory, folder] {
            let flags = try path.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard flags.isDirectory == true, flags.isSymbolicLink != true else { throw VoiceprintError.storageUnavailable }
        }
        if create {
            var url = folder
            var attrs = URLResourceValues()
            attrs.isExcludedFromBackup = true
            try url.setResourceValues(attrs)
        }
    }

    func seal(_ samples: [Float], owner: UUID, source: VoiceSampleSource, quality: Double) throws -> VoiceOriginal {
        _ = try VoiceprintQuality.validate(samples: samples)
        guard source.startMS >= 0, source.endMS > source.startMS,
              (5000...20000).contains(source.endMS - source.startMS),
              abs(samples.count - (source.endMS - source.startMS) * 16) <= 32,
              quality.isFinite, (0...1).contains(quality) else { throw VoiceprintError.poorAudio }
        let key = SymmetricKey(size: .bits256)
        let clip = VoiceOriginal(id: UUID(), source: source, frames: samples.count, quality: quality,
                                 saved: .now, key: key.withUnsafeBytes { Data($0) })
        try checkDirectory(create: true)
        let bytes = samples.withUnsafeBytes { Data($0) }
        let box = try AES.GCM.seal(bytes, using: key, authenticating: clip.authenticatedData(owner: owner))
        guard let data = box.combined else { throw VoiceprintError.storageUnavailable }
        let file = location(clip.id)
        try data.write(to: file, options: .withoutOverwriting)
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            guard try read(clip, owner: owner) == samples else { throw VoiceprintError.storageUnavailable }
            return clip
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    func read(_ clip: VoiceOriginal, owner: UUID) throws -> [Float] {
        try checkDirectory(create: false)
        let url = location(clip.id)
        let flags = try url.resourceValues(forKeys: [.isSymbolicLinkKey,.isRegularFileKey,.fileSizeKey])
        guard flags.isRegularFile == true, flags.isSymbolicLink != true, clip.key.count == 32,
              (80_000...320_000).contains(clip.frames), flags.fileSize == clip.frames * 4 + 28 else {
            throw VoiceprintError.storageUnavailable
        }
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: url))
        let bytes = try AES.GCM.open(box, using: SymmetricKey(data: clip.key),
                                     authenticating: clip.authenticatedData(owner: owner))
        guard bytes.count == clip.frames * 4 else { throw VoiceprintError.storageUnavailable }
        var result = [Float](repeating: 0, count: clip.frames)
        _ = result.withUnsafeMutableBytes { bytes.copyBytes(to: $0) }
        _ = try VoiceprintQuality.validate(samples: result)
        return result
    }

    // Unlinked keys are already gone when this runs. Only remove files our
    // successful transaction superseded. Never sweep a different writer's files.
    func discard(_ clips: [VoiceOriginal]) {
        guard !clips.isEmpty, (try? checkDirectory(create: false)) != nil else { return }
        for clip in clips { try? FileManager.default.removeItem(at: location(clip.id)) }
    }
}

extension LocalVoiceprintProfile {
    /// Keep existing enrollment intact. Use regenerated features as a derived
    /// view, avoiding duplicate votes for an already registered time span.
    var recognitionView: Self {
        let fresh = (originals ?? []).filter { $0.rebuilt?.current == true }
        guard !fresh.isEmpty else { return self }
        var result = self
        var rows = modelID == VoiceprintEmbedding.currentModelID ? records ?? [] : []
        var embeddings = rows.isEmpty ? [] : vectors
        for clip in fresh {
            guard let item = clip.rebuilt else { continue }
            let existing = rows.firstIndex { $0.source?.sameClip(as: clip.source) == true }
            let row = VoiceSampleRecord(id: existing.map { rows[$0].id } ?? clip.id, source: clip.source,
                learned: clip.saved, seconds: item.speech, verifierID: item.verifier,
                verification: item.secondary, quality: clip.quality)
            if let existing {
                rows[existing] = row
                embeddings[existing] = item.primary
            } else {
                rows.append(row)
                embeddings.append(item.primary)
            }
        }
        guard let first = embeddings.first else { return self }
        result.modelID = VoiceprintEmbedding.currentModelID
        result.embedding = first
        result.additionalEmbeddings = Array(embeddings.dropFirst())
        result.records = rows
        result.speechSeconds = rows[0].seconds
        result.originals = nil
        return result
    }
}
