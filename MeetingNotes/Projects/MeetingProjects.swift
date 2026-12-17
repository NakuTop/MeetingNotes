import CryptoKit
import Foundation
import Observation

enum ProjectHash {
    private static let hex = Array("0123456789abcdef".utf8)
    static func key(_ parts: String...) -> String {
        let data = (try? JSONEncoder().encode(parts)) ?? Data()
        var bytes = [UInt8]()
        bytes.reserveCapacity(24)
        for b in SHA256.hash(data: data).prefix(12) {
            bytes.append(hex[Int(b >> 4)])
            bytes.append(hex[Int(b & 15)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

struct ProjectTerm: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    let preferred: String
    let heard: String
}

struct MeetingProject: Identifiable, Codable, Sendable {
    var id = UUID()
    var name: String
    var folder: Data?
    var folderName: String?
}

struct MeetingCitation: Codable, Equatable, Sendable {
    let item: String
    let sourceID: String
}

extension MeetingTranscriptInput {
    var sourceKey: String {
        "S" + ProjectHash.key(String(startTime), String(endTime), text, speakerLabel ?? "").prefix(16)
    }
}

@MainActor @Observable
final class MeetingProjects {
    static let shared = MeetingProjects(url: URL.applicationSupportDirectory
        .appending(path: "MeetingNotes/Projects/library.json"))
    private struct Library: Codable {
        var projects: [MeetingProject] = []
        var membership: [String: UUID] = [:]
        var vocabulary: [String: [ProjectTerm]] = [:]
        var finished: [String: Set<String>] = [:]
        var citations: [String: [String: String]] = [:]
    }
    private let url: URL
    private var library = Library()
    private var readable = true
    var active: UUID?
    var error: String?
    var projects: [MeetingProject] { library.projects }
    var current: MeetingProject? { projects.first { $0.id == active } }

    init(url: URL) {
        self.url = url
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do { library = try JSONDecoder().decode(Library.self, from: Data(contentsOf: url)) }
        catch {
            readable = false
            self.error = "项目索引读取失败。保留原文件并暂停写入。"
        }
    }

    @discardableResult
    private func change(_ body: (inout Library) -> Void) -> Bool {
        guard readable else { error = "请检查项目索引文件，原数据已保护。"; return false }
        var next = library
        body(&next)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: url, options: .atomic)
            library = next
            error = nil
            return true
        } catch {
            self.error = "未保存项目变更，请检查本机存储空间和文件权限。"
            return false
        }
    }

    func create(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 64, !projects.contains(where: { $0.name == name }) else {
            error = "请输入不重复的 1 到 64 字项目名。"; return
        }
        let project = MeetingProject(name: name)
        if change({ $0.projects.append(project) }) { active = project.id }
    }

    func project(of meeting: UUID) -> UUID? { library.membership[meeting.uuidString] }

    func assign(_ meeting: UUID, to project: UUID?) {
        guard project == nil || projects.contains(where: { $0.id == project }),
              self.project(of: meeting) != project else { return }
        change { $0.membership[meeting.uuidString] = project }
    }

    func forget(_ meeting: UUID) {
        let key = meeting.uuidString
        guard library.membership[key] != nil || library.finished[key] != nil || library.citations[key] != nil else { return }
        change { $0.membership[key] = nil; $0.finished[key] = nil; $0.citations[key] = nil }
    }

    func setFolder(_ folder: URL?) {
        guard let index = projects.firstIndex(where: { $0.id == active }) else { return }
        do {
            let data = try folder?.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                               includingResourceValuesForKeys: nil, relativeTo: nil)
            change { $0.projects[index].folder = data; $0.projects[index].folderName = folder?.lastPathComponent }
        } catch { self.error = "无法保存文件夹的只读授权，请重新选择。" }
    }

    func terms(in project: UUID?) -> [ProjectTerm] { library.vocabulary[project?.uuidString ?? "_"] ?? [] }

    @discardableResult
    func add(preferred: String, heard: String, to project: UUID?) -> Bool {
        let good = preferred.trimmingCharacters(in: .whitespacesAndNewlines)
        let bad = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !good.isEmpty, good != bad, max(good.count, bad.count) <= 64,
              !(good + bad).unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            error = "请填写不同的词条，每项最多 64 个字。"; return false
        }
        var items = terms(in: project)
        items.removeAll { !bad.isEmpty ? $0.heard == bad : $0.preferred == good && $0.heard.isEmpty }
        items.insert(ProjectTerm(preferred: good, heard: bad), at: 0)
        return change { $0.vocabulary[project?.uuidString ?? "_"] = items }
    }

    func remove(_ term: ProjectTerm, from project: UUID?) {
        change { $0.vocabulary[project?.uuidString ?? "_"]?.removeAll { $0.id == term.id } }
    }

    func isDone(_ ref: ProjectSource) -> Bool {
        guard let meeting = ref.meeting else { return false }
        return library.finished[meeting.uuidString]?.contains(ref.id) == true
    }

    func toggle(_ ref: ProjectSource) {
        guard let key = ref.meeting?.uuidString else { return }
        let done = isDone(ref)
        change {
            if done { $0.finished[key]?.remove(ref.id) }
            else { $0.finished[key, default: []].insert(ref.id) }
        }
    }

    func link(meeting: UUID, text: String, source: String?) {
        change { $0.citations[meeting.uuidString, default: [:]][ProjectHash.key(text)] = source }
    }

    func remember(_ references: [MeetingCitation]?, meeting: UUID, items: [String], inputs: [MeetingTranscriptInput]) {
        guard let references, !references.isEmpty else { return }
        let keys = Set(inputs.map(\.sourceKey))
        let allowed = Set(items)
        let valid = references.filter { allowed.contains($0.item) && keys.contains($0.sourceID) }
        guard !valid.isEmpty else { return }
        change {
            for reference in valid {
                $0.citations[meeting.uuidString, default: [:]][ProjectHash.key(reference.item)] = reference.sourceID
            }
        }
    }

    func hasCitations(_ meeting: UUID) -> Bool {
        library.citations[meeting.uuidString]?.isEmpty == false
    }

    func link(meeting: UUID, text: String) -> String? {
        library.citations[meeting.uuidString]?[ProjectHash.key(text)]
    }
}
