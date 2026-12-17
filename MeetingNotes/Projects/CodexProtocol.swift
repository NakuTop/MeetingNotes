import Foundation

@objc(MNCodexProtocol)
protocol MNCodexProtocol: NSObjectProtocol {
    func request(_ operation: String, prompt: String, modelID: String, effort: String,
                 reply: @escaping (String, String) -> Void)
}

enum CodexCommand {
    static let effortLabels = [
        "none": "关闭", "minimal": "极低", "low": "低", "medium": "中", "high": "高",
        "xhigh": "很高", "max": "最大", "ultra": "超高", "persistent": "持续"
    ]

    static func validID(_ id: String) -> Bool {
        let alphanumeric = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        guard let first = id.unicodeScalars.first, alphanumeric.contains(first), id.utf8.count <= 96 else {
            return false
        }
        let allowed = alphanumeric.union(CharacterSet(charactersIn: "-_."))
        return id.unicodeScalars.allSatisfy(allowed.contains)
    }

    static func timeout(_ operation: String, effort: String) -> Double {
        switch operation {
        case "status": 10
        case "models": 18
        case "ask" where !["none", "minimal", "low", "medium"].contains(effort): 480
        default: 240
        }
    }

    static func arguments(_ operation: String, modelID: String = "", effort: String = "") -> [String]? {
        guard operation == "ask" || (modelID.isEmpty && effort.isEmpty),
              modelID.isEmpty || validID(modelID),
              effort.isEmpty || effortLabels[effort] != nil else { return nil }
        let isolated = ["--disable", "shell_tool", "--disable", "plugins", "--disable", "apps",
                        "--disable", "hooks", "--disable", "multi_agent", "--disable", "in_app_browser",
                        "-c", "web_search=\"disabled\"", "-c", "mcp_servers={}",
                        "-c", "project_doc_max_bytes=0", "-c", "model_provider=\"openai\""]
        switch operation {
        case "status": return ["login", "status"]
        case "login": return ["login"]
        case "models": return ["app-server", "--listen", "stdio://"] + isolated
        case "ask":
            var args = ["exec", "--ignore-user-config", "--ignore-rules", "--ephemeral",
                        "--skip-git-repo-check", "--sandbox", "read-only", "--color", "never"] + isolated
            if !modelID.isEmpty { args += ["--model", modelID] }
            if !effort.isEmpty { args += ["-c", "model_reasoning_effort=\"\(effort)\""] }
            return args + ["-"]
        default: return nil
        }
    }
}

// Only these fields of model/list leave the helper. The CLI's display label
// may differ from the model slug that exec accepts.
struct CodexModelOption: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let displayName: String
    let isDefault: Bool
    let supportedEfforts: [String]
    let defaultEffort: String?

    static func visible(_ rows: [[String: Any]]) -> [Self] {
        var seen = Set<String>()
        return rows.compactMap { row in
            guard row["hidden"] as? Bool != true,
                  (row["inputModalities"] as? [String])?.contains("text") != false,
                  let id = (row["model"] ?? row["id"]) as? String,
                  CodexCommand.validID(id), seen.insert(id).inserted else { return nil }
            let name = (row["displayName"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let safe = !name.isEmpty && name.count <= 72 && name.rangeOfCharacter(from: .controlCharacters) == nil
            let options = row["supportedReasoningEfforts"] as? [[String: Any]] ?? []
            var efforts: [String] = []
            for entry in options {
                if let key = entry["reasoningEffort"] as? String, CodexCommand.effortLabels[key] != nil,
                   !efforts.contains(key) { efforts.append(key) }
            }
            let preferred = row["defaultReasoningEffort"] as? String
            return Self(id: id, displayName: safe ? name : id, isDefault: row["isDefault"] as? Bool == true,
                        supportedEfforts: efforts, defaultEffort: preferred.flatMap { efforts.contains($0) ? $0 : nil })
        }
    }
}
