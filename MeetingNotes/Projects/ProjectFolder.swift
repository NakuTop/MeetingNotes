import Foundation

enum ProjectFolder {
    enum Issue: Error { case expired, unsupported }
    static func files(_ bookmark: Data) throws -> [String] {
        try access(bookmark) { root in
            try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                                       options: [.skipsHiddenFiles])
                .filter { eligible($0) }.map(\.lastPathComponent).sorted().prefix(200).map { $0 }
        }
    }

    static func load(_ bookmark: Data, selection: Set<String>) throws -> [ProjectSource] {
        try access(bookmark) { root in
            var result: [ProjectSource] = []
            for name in selection.sorted().prefix(5) {
                try Task.checkCancellation()
                let url = root.appendingPathComponent(name)
                guard url.lastPathComponent == name, eligible(url) else { throw Issue.unsupported }
                let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                guard fd >= 0 else { throw Issue.unsupported }
                let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? file.close() }
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                      let bytes = try file.read(upToCount: 262145), bytes.count <= 262144,
                      let text = String(data: bytes, encoding: .utf8) else { throw Issue.unsupported }
                result += split(text, name: name)
            }
            return result
        }
    }
    static func split(_ text: String, name: String) -> [ProjectSource] {
        let chars = Array(text)
        return stride(from: 0, to: chars.count, by: 800).map { i in
            .init(kind: .file, title: "\(name) · 第 \(i / 800 + 1) 段",
                  text: String(chars[i..<min(chars.count,i+800)]))
        }
    }
    private static func eligible(_ url: URL) -> Bool {
        guard ["md","txt","markdown"].contains(url.pathExtension.lowercased()), !url.lastPathComponent.hasPrefix("."),
              let v = try? url.resourceValues(forKeys: [.isSymbolicLinkKey,.isRegularFileKey,.fileSizeKey]),
              v.isSymbolicLink != true, v.isRegularFile == true, let size = v.fileSize,
              size > 0, size <= 262144 else { return false }
        return true
    }

    private static func access<T>(_ bookmark: Data, body: (URL) throws -> T) throws -> T {
        var stale = false
        let folder = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                             relativeTo: nil, bookmarkDataIsStale: &stale)
        guard !stale, folder.startAccessingSecurityScopedResource() else { throw Issue.expired }
        defer { folder.stopAccessingSecurityScopedResource() }
        return try body(folder)
    }
}
