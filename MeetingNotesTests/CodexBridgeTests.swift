import XCTest
@testable import MeetingNotes

@MainActor
final class CodexBridgeTests: XCTestCase {
    func testNoArbitraryCommand() {
        XCTAssertNil(CodexCommand.arguments("exec"))
        XCTAssertNil(CodexCommand.arguments("run"))
        let args = CodexCommand.arguments("ask") ?? []
        XCTAssertTrue(args.contains("read-only"))
        XCTAssertTrue(args.contains("--ignore-user-config"))
        XCTAssertEqual(args.last, "-")
    }

    func testBundledStatusBridgeWhenCLIInstalled() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")
        else { throw XCTSkip("本机没有配套的 Codex CLI") }
        let value = try await CodexClient.run("status")
        XCTAssertTrue(value.contains("ChatGPT"))
        if value.contains("已连接") { print("CODEX_STATUS_CHECK_OK") }
    }
}

private actor CatalogProbe {
    var requests = 0
    func fetch() async throws -> [CodexModelOption] {
        requests += 1
        guard requests == 1 else { throw CodexFailure(message: "请重新登录") }
        return [CodexModelOption(id: "sample", displayName: "Sample", isDefault: true,
                                 supportedEfforts: ["low"], defaultEffort: "low")]
    }
}

extension CodexBridgeTests {
    func testSummaryArgumentsAreScopedAndUseSeparateValidatedValues() throws {
        let auto = try XCTUnwrap(CodexCommand.arguments("ask"))
        XCTAssertFalse(auto.contains("--model"))
        XCTAssertFalse(auto.contains { $0.hasPrefix("model_reasoning_effort=") })
        let args = try XCTUnwrap(CodexCommand.arguments("ask", modelID: "sample-1.2_a", effort: "medium"))
        let index = try XCTUnwrap(args.firstIndex(of: "--model"))
        XCTAssertEqual(args[index + 1], "sample-1.2_a")
        XCTAssertEqual(args.suffix(3), ["-c", "model_reasoning_effort=\"medium\"", "-"])
        for flag in ["--ignore-rules", "read-only", "--ephemeral", "shell_tool", "mcp_servers={}"] {
            XCTAssertTrue(args.contains(flag))
        }
        let models = try XCTUnwrap(CodexCommand.arguments("models"))
        XCTAssertEqual(models.prefix(3), ["app-server", "--listen", "stdio://"])
        XCTAssertFalse(models.contains("exec"))
    }

    func testBridgeRejectsInvalidModelIDsAndOverridesForOtherOperations() {
        for bad in ["-c", "--model", "../model", "gpt test", "x\ny", "模型", String(repeating: "x", count: 97)] {
            XCTAssertNil(CodexCommand.arguments("ask", modelID: bad))
        }
        for operation in ["models", "status", "login"] {
            XCTAssertNil(CodexCommand.arguments(operation, modelID: "sample"))
            XCTAssertNil(CodexCommand.arguments(operation, effort: "low"))
        }
        XCTAssertNil(CodexCommand.arguments("ask", modelID: "sample", effort: "high\";"))
        XCTAssertNil(CodexSelection(generationModel: "Codex · sample · custom"))
        XCTAssertNil(CodexSelection(generationModel: "Codex · --flag"))
        XCTAssertNil(CodexSelection(generationModel: "DeepSeek · sample"))
        XCTAssertEqual(CodexSelection(generationModel: CodexClient.model), .automatic)
    }

    func testCatalogKeepsOnlyVisibleTextModelsAndAdvertisedKnownEfforts() throws {
        let entries = CodexModelOption.visible([
            ["id": "shown", "model": "sample", "displayName": "Sample", "isDefault": true,
             "inputModalities": ["text", "image"], "defaultReasoningEffort": "medium",
             "supportedReasoningEfforts": ["low", "medium", "medium", "future"].map { ["reasoningEffort": $0] }],
            ["id": "sample"], ["id": "hidden", "hidden": true], ["id": "other", "inputModalities": ["image"]],
            ["id": "-bad"], ["id": "another", "displayName": "invalid\nname"]
        ])
        XCTAssertEqual(entries.map(\.id), ["sample", "another"])
        let model = try XCTUnwrap(entries.first)
        XCTAssertTrue(model.isDefault)
        XCTAssertEqual(model.defaultEffort, "medium")
        XCTAssertEqual(model.supportedEfforts, ["low", "medium"])
        XCTAssertEqual(entries.last?.displayName, "another")
        XCTAssertNotNil(CodexSelection(modelID: "sample", effort: "high").problem(in: entries))
        XCTAssertNotNil(CodexSelection(modelID: "old").problem(in: entries))
        XCTAssertNil(CodexSelection(modelID: "sample").problem(in: entries))
    }

    func testConcurrentCatalogRefreshSharesWorkAndFailureCannotSilentlyChangeModels() async throws {
        let probe = CatalogProbe()
        let directory = CodexModelDirectory { try await probe.fetch() }
        let selection = CodexSelection(modelID: "sample", effort: "low")
        async let first: Void = directory.refresh()
        async let second: Void = directory.validate(selection)
        _ = try await (first, second)
        try await directory.validate(selection)
        let count = await probe.requests
        XCTAssertEqual(count, 1)
        await directory.refresh(force: true)
        XCTAssertTrue(directory.models.isEmpty)
        do {
            try await directory.validate(selection)
            XCTFail("The saved choice should fail without sending a document")
        } catch let failure as CodexFailure {
            XCTAssertEqual(failure.message, "请重新登录")
        }
        try await directory.validate(.automatic)
        let finalCount = await probe.requests
        XCTAssertEqual(finalCount, 2)
    }
}
