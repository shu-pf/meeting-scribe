//
//  ACPSummaryService.swift
//  MeetingScribe
//
//  Agent Client Protocol (ACP) の stdio JSON-RPC 2.0 経由で会議文字起こしを要約する。
//

import Darwin
import Foundation

/// 要約に使用する代表的な ACP エージェントのプリセット。
nonisolated enum ACPAgentPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case claudeCode = "claude_code"
    case codex = "codex"
    case geminiCLI = "gemini_cli"
    case openCode = "opencode"
    case custom = "custom"

    var id: Self { self }

    var displayName: String {
        switch self {
        case .claudeCode:
            "Claude Code"
        case .codex:
            "Codex"
        case .geminiCLI:
            "Gemini CLI"
        case .openCode:
            "OpenCode"
        case .custom:
            "カスタムコマンド"
        }
    }

    var defaultCommand: String {
        switch self {
        case .claudeCode:
            "npx"
        case .codex:
            "npx"
        case .geminiCLI:
            "gemini"
        case .openCode:
            "opencode"
        case .custom:
            ""
        }
    }

    var defaultArguments: [String] {
        switch self {
        case .claudeCode:
            ["-y", "@zed-industries/claude-agent-acp"]
        case .codex:
            ["-y", "@zed-industries/codex-acp"]
        case .geminiCLI:
            ["--experimental-acp"]
        case .openCode:
            ["acp"]
        case .custom:
            []
        }
    }

    var defaultArgumentsString: String {
        ACPSummaryConfiguration.formatArguments(defaultArguments)
    }

    var hint: String {
        switch self {
        case .claudeCode:
            "npx 経由で @zed-industries/claude-agent-acp を起動します。claude-agent-acp を直接導入済みの場合はコマンド欄を変更できます。"
        case .codex:
            "npx 経由で @zed-industries/codex-acp を起動します。codex-acp を直接導入済みの場合はコマンド欄を変更できます。"
        case .geminiCLI:
            "Gemini CLI を ACP モードで起動します（バージョンに応じて --acp へ変更できます）。"
        case .openCode:
            "OpenCode をローカルの ACP モードで起動します。"
        case .custom:
            "ACP（stdio JSON-RPC 2.0）に対応した任意の実行ファイルと引数を指定します。"
        }
    }

    static func matching(command: String, arguments: [String]) -> ACPAgentPreset {
        let trimmedCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        for preset in Self.allCases where preset != .custom {
            if preset.defaultCommand == trimmedCommand && preset.defaultArguments == arguments {
                return preset
            }
        }
        return .custom
    }
}

/// ACP エージェントの起動設定スナップショット。
nonisolated struct ACPSummaryConfiguration: Codable, Equatable, Sendable {
    let command: String
    let arguments: [String]
    let modelID: String?

    init(command: String, arguments: [String] = [], modelID: String? = nil) {
        self.command = command.trimmingCharacters(in: .whitespacesAndNewlines)
        self.arguments = arguments
        let trimmedModel = modelID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.modelID = (trimmedModel?.isEmpty == false) ? trimmedModel : nil
    }

    var isValid: Bool {
        !command.isEmpty
    }

    var displayCommandLine: String {
        guard !command.isEmpty else { return "" }
        let formattedArgs = Self.formatArguments(arguments)
        return formattedArgs.isEmpty ? command : "\(command) \(formattedArgs)"
    }

    /// シェル風の空白・クォート区切りで引数文字列を配列へ分解する。
    static func parseArguments(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inSingleQuote = false
        var inDoubleQuote = false
        var escaping = false
        var hasToken = false

        for character in text {
            if escaping {
                current.append(character)
                escaping = false
                hasToken = true
                continue
            }
            if character == "\\" && !inSingleQuote {
                escaping = true
                hasToken = true
                continue
            }
            if character == "'" && !inDoubleQuote {
                inSingleQuote.toggle()
                hasToken = true
                continue
            }
            if character == "\"" && !inSingleQuote {
                inDoubleQuote.toggle()
                hasToken = true
                continue
            }
            if character.isWhitespace && !inSingleQuote && !inDoubleQuote {
                if hasToken {
                    result.append(current)
                    current = ""
                    hasToken = false
                }
                continue
            }
            current.append(character)
            hasToken = true
        }
        if escaping {
            current.append("\\")
            hasToken = true
        }
        if hasToken {
            result.append(current)
        }
        return result
    }

    /// 引数配列を 1 行の入力文字列へ整形する。
    static func formatArguments(_ arguments: [String]) -> String {
        arguments.map { arg in
            if arg.isEmpty {
                return "\"\""
            }
            let needsQuotes = arg.contains(where: { $0.isWhitespace || $0 == "\"" || $0 == "'" || $0 == "\\" })
            guard needsQuotes else { return arg }
            let escaped = arg
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\""
        }.joined(separator: " ")
    }
}

/// 接続テストの結果。
nonisolated struct ACPConnectionTestResult: Sendable, Equatable {
    let agentName: String?
    let agentVersion: String?
    let resolvedExecutablePath: String

    var displaySummary: String {
        if let agentName, !agentName.isEmpty {
            if let agentVersion, !agentVersion.isEmpty {
                return "接続成功: \(agentName) (\(agentVersion))"
            }
            return "接続成功: \(agentName)"
        }
        return "接続成功"
    }
}

/// GUI アプリ起動時の最小 PATH でもユーザー環境の CLI を解決する。
nonisolated enum ACPExecutableResolver {
    private static let cacheLock = NSLock()
    private static var cachedLoginShellPATH: String?
    private static var hasProbedLoginShell = false

    struct Resolution: Sendable {
        let executableURL: URL
        let pathEnvironment: String
    }

    static func resolve(
        command: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> Resolution {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ACPSummaryError.commandNotConfigured
        }

        let mergedPATH = buildSearchPATH(baseEnvironment: environment)
        let expanded = expandTilde(trimmed)

        if expanded.contains("/") {
            let candidateURL = URL(fileURLWithPath: expanded)
            guard isExecutableFile(at: candidateURL.path) else {
                throw ACPSummaryError.executableNotFound(trimmed)
            }
            return Resolution(
                executableURL: candidateURL,
                pathEnvironment: mergedPATH
            )
        }

        let searchDirs = mergedPATH
            .split(separator: ":")
            .map(String.init)
            .filter { !$0.isEmpty }
        for dir in searchDirs {
            let candidateURL = URL(fileURLWithPath: dir, isDirectory: true)
                .appendingPathComponent(expanded)
            if isExecutableFile(at: candidateURL.path) {
                return Resolution(
                    executableURL: candidateURL,
                    pathEnvironment: mergedPATH
                )
            }
        }

        throw ACPSummaryError.executableNotFound(trimmed)
    }

    static func buildChildEnvironment(
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        pathEnvironment: String
    ) -> [String: String] {
        var env = baseEnvironment
        // 同梱 Whisper 用の動的ライブラリ検索パスは外部 ACP エージェントへ引き継がない。
        env.removeValue(forKey: "DYLD_LIBRARY_PATH")
        env["PATH"] = pathEnvironment
        return env
    }

    static func buildSearchPATH(
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let home = NSHomeDirectory()
        var entries: [String] = []

        func appendComponents(from pathString: String?) {
            guard let pathString, !pathString.isEmpty else { return }
            for raw in pathString.split(separator: ":") {
                let item = String(raw).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !item.isEmpty, !entries.contains(item) else { continue }
                entries.append(item)
            }
        }

        appendComponents(from: baseEnvironment["PATH"])
        appendComponents(from: probeLoginShellPATHIfNeeded(environment: baseEnvironment))

        let standardDirectories = [
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "/usr/local/sbin",
            "\(home)/.local/bin",
            "\(home)/.npm-global/bin",
            "\(home)/.bun/bin",
            "\(home)/.cargo/bin",
            "\(home)/.volta/bin",
            "\(home)/.mise/shims",
            "\(home)/.asdf/shims",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ]
        for dir in standardDirectories where !entries.contains(dir) {
            entries.append(dir)
        }

        return entries.joined(separator: ":")
    }

    private static func probeLoginShellPATHIfNeeded(
        environment: [String: String]
    ) -> String? {
        cacheLock.lock()
        if hasProbedLoginShell {
            let cached = cachedLoginShellPATH
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let probed = runLoginShellPATHProbe(environment: environment)

        cacheLock.lock()
        cachedLoginShellPATH = probed
        hasProbedLoginShell = true
        cacheLock.unlock()
        return probed
    }

    private static func runLoginShellPATHProbe(
        environment: [String: String]
    ) -> String? {
        let shellPath = environment["SHELL"].flatMap { path in
            isExecutableFile(at: path) ? path : nil
        } ?? "/bin/zsh"
        guard isExecutableFile(at: shellPath) else { return nil }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: shellPath)
        process.arguments = ["-l", "-c", "printf '%s' \"$PATH\""]
        var probeEnv = environment
        probeEnv.removeValue(forKey: "DYLD_LIBRARY_PATH")
        process.environment = probeEnv

        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        let doneSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            doneSemaphore.signal()
        }

        do {
            try process.run()
        } catch {
            return nil
        }

        // ユーザーのシェル初期化が重い場合でもアプリを起動不能にしない。
        let waitResult = doneSemaphore.wait(timeout: .now() + .seconds(3))
        if waitResult == .timedOut {
            if process.isRunning {
                process.terminate()
            }
            return nil
        }

        guard process.terminationStatus == 0 else { return nil }
        let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (output?.isEmpty == false) ? output : nil
    }

    private static func expandTilde(_ path: String) -> String {
        if path == "~" {
            return NSHomeDirectory()
        }
        if path.hasPrefix("~/") {
            return NSHomeDirectory() + String(path.dropFirst())
        }
        return path
    }

    private static func isExecutableFile(at path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: path)
    }
}

/// Swift 6 厳格並行性に対応した Sendable JSON 値表現。
nonisolated enum ACPJSONValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([ACPJSONValue])
    case object([String: ACPJSONValue])

    var objectValue: [String: ACPJSONValue]? {
        if case .object(let dict) = self { return dict }
        return nil
    }

    var arrayValue: [ACPJSONValue]? {
        if case .array(let array) = self { return array }
        return nil
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .int(let value):
            Int(value)
        case .double(let value):
            Int(value)
        default:
            nil
        }
    }

    static func decode(from data: Data) throws -> ACPJSONValue {
        let raw = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        return fromFoundation(raw)
    }

    func encodeToData() throws -> Data {
        try JSONSerialization.data(withJSONObject: toFoundation(), options: [])
    }

    private static func fromFoundation(_ value: Any) -> ACPJSONValue {
        switch value {
        case is NSNull:
            return .null
        case let string as String:
            return .string(string)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            let doubleVal = number.doubleValue
            let intVal = number.int64Value
            if Double(intVal) == doubleVal {
                return .int(intVal)
            }
            return .double(doubleVal)
        case let array as [Any]:
            return .array(array.map(fromFoundation))
        case let dict as [String: Any]:
            var result: [String: ACPJSONValue] = [:]
            result.reserveCapacity(dict.count)
            for (key, val) in dict {
                result[key] = fromFoundation(val)
            }
            return .object(result)
        default:
            return .null
        }
    }

    private func toFoundation() -> Any {
        switch self {
        case .null:
            NSNull()
        case .bool(let value):
            value
        case .int(let value):
            NSNumber(value: value)
        case .double(let value):
            NSNumber(value: value)
        case .string(let value):
            value
        case .array(let array):
            array.map { $0.toFoundation() }
        case .object(let dict):
            dict.mapValues { $0.toFoundation() }
        }
    }
}

/// ACP の stdio JSON-RPC 2.0 通信を行う軽量クライアント。
nonisolated final class ACPSummaryService: Sendable {
    /// 通常長の文字起こしは 1 回の session/prompt で処理し、この上限を超える場合だけ分割・統合する。
    static let defaultMaximumSinglePromptUTF8Bytes = 150_000
    /// 接続テストの既定タイムアウト（npx 初回起動も考慮）。
    static let defaultConnectionTestTimeout: Duration = .seconds(30)

    private let maximumSinglePromptUTF8Bytes: Int
    private let diagnosticLog = DiagnosticLogger(category: "ACPSummary")

    init(maximumSinglePromptUTF8Bytes: Int = ACPSummaryService.defaultMaximumSinglePromptUTF8Bytes) {
        self.maximumSinglePromptUTF8Bytes = max(1_024, maximumSinglePromptUTF8Bytes)
    }

    /// 設定画面・初回セットアップから ACP エージェントの起動とハンドシェイクを確認する。
    func testConnection(
        configuration: ACPSummaryConfiguration,
        timeout: Duration = ACPSummaryService.defaultConnectionTestTimeout
    ) async throws -> ACPConnectionTestResult {
        let resolution = try ACPExecutableResolver.resolve(command: configuration.command)
        let isolatedCWD = try makeIsolatedDirectory(under: nil)
        defer { try? FileManager.default.removeItem(at: isolatedCWD) }

        diagnosticLog.info("ACP 接続テスト開始 acpCommand=\(configuration.command)")

        let client = ACPStdioClient(
            executableURL: resolution.executableURL,
            arguments: configuration.arguments,
            environment: ACPExecutableResolver.buildChildEnvironment(
                pathEnvironment: resolution.pathEnvironment
            ),
            workingDirectory: isolatedCWD,
            pidFileURL: nil
        )

        return try await withTimeout(timeout, onTimeout: {
            await client.shutdown(cancelSessionID: nil)
        }) {
            do {
                try await client.start()
                let initInfo = try await client.initialize()
                let sessionInfo = try await client.createSession(cwd: isolatedCWD)
                if let modelID = configuration.modelID {
                    try await client.configureModelIfRequested(
                        sessionID: sessionInfo.sessionID,
                        modelID: modelID,
                        advertisedModelConfigID: sessionInfo.modelConfigID
                    )
                }
                await client.shutdown(cancelSessionID: nil)
                self.diagnosticLog.info("ACP 接続テスト成功")
                return ACPConnectionTestResult(
                    agentName: initInfo.agentName,
                    agentVersion: initInfo.agentVersion,
                    resolvedExecutablePath: resolution.executableURL.path
                )
            } catch {
                await client.shutdown(cancelSessionID: nil)
                throw error
            }
        }
    }

    /// 会議文字起こしを ACP エージェントへ渡し、日本語のタイトルと要約本文を生成する。
    func summarize(
        transcript: String,
        configuration: ACPSummaryConfiguration,
        workingDirectory: URL? = nil
    ) async throws -> SummarizeResult {
        try Task.checkCancellation()
        let resolution = try ACPExecutableResolver.resolve(command: configuration.command)

        let pidFileURL = workingDirectory?.appendingPathComponent("acp.pid")
        if let pidFileURL {
            await Self.terminateStaleACPProcess(
                identifierURL: pidFileURL,
                expectedExecutableURL: resolution.executableURL
            )
        }

        let isolatedCWD = try makeIsolatedDirectory(under: workingDirectory)
        defer {
            try? FileManager.default.removeItem(at: isolatedCWD)
            if let pidFileURL {
                try? FileManager.default.removeItem(at: pidFileURL)
            }
        }

        let chunkBudget = maximumSinglePromptUTF8Bytes
        let transcriptChunks = SummaryPromptBuilder.chunk(
            transcript,
            maximumUTF8Bytes: chunkBudget
        )
        diagnosticLog.info(
            "ACP 要約開始 chunkCount=\(transcriptChunks.count) chunkBudget=\(chunkBudget)"
                + " acpCommand=\(configuration.command)"
        )

        if transcriptChunks.count == 1, let singleChunk = transcriptChunks.first {
            let raw = try await runPromptStage(
                prompt: SummaryPromptBuilder.finalPrompt(for: singleChunk),
                configuration: configuration,
                resolution: resolution,
                isolatedCWD: isolatedCWD,
                pidFileURL: pidFileURL,
                stage: "最終要約"
            )
            return SummaryPromptBuilder.parseSummarizeResult(raw)
        }

        var partialSummaries: [String] = []
        partialSummaries.reserveCapacity(transcriptChunks.count)
        for (index, chunk) in transcriptChunks.enumerated() {
            try Task.checkCancellation()
            let raw = try await runPromptStage(
                prompt: SummaryPromptBuilder.partialPrompt(
                    for: chunk,
                    index: index + 1,
                    total: transcriptChunks.count
                ),
                configuration: configuration,
                resolution: resolution,
                isolatedCWD: isolatedCWD,
                pidFileURL: pidFileURL,
                stage: "部分要約\(index + 1)/\(transcriptChunks.count)"
            )
            partialSummaries.append(
                SummaryPromptBuilder.prefix(
                    raw,
                    maximumUTF8Bytes: max(1_024, chunkBudget / 2)
                )
            )
        }

        let consolidated = try await consolidate(
            partialSummaries,
            configuration: configuration,
            resolution: resolution,
            isolatedCWD: isolatedCWD,
            pidFileURL: pidFileURL,
            inputByteBudget: chunkBudget
        )
        let raw = try await runPromptStage(
            prompt: SummaryPromptBuilder.finalPrompt(for: consolidated),
            configuration: configuration,
            resolution: resolution,
            isolatedCWD: isolatedCWD,
            pidFileURL: pidFileURL,
            stage: "最終要約"
        )
        return SummaryPromptBuilder.parseSummarizeResult(raw)
    }

    private func consolidate(
        _ summaries: [String],
        configuration: ACPSummaryConfiguration,
        resolution: ACPExecutableResolver.Resolution,
        isolatedCWD: URL,
        pidFileURL: URL?,
        inputByteBudget: Int
    ) async throws -> String {
        var current = summaries
        while true {
            try Task.checkCancellation()
            let combined = SummaryPromptBuilder.numberedSections(current)
            if combined.utf8.count <= inputByteBudget {
                return combined
            }
            let groups = SummaryPromptBuilder.chunk(
                combined,
                maximumUTF8Bytes: inputByteBudget
            )
            var next: [String] = []
            next.reserveCapacity(groups.count)
            for (index, group) in groups.enumerated() {
                let raw = try await runPromptStage(
                    prompt: SummaryPromptBuilder.consolidationPrompt(
                        for: group,
                        index: index + 1,
                        total: groups.count
                    ),
                    configuration: configuration,
                    resolution: resolution,
                    isolatedCWD: isolatedCWD,
                    pidFileURL: pidFileURL,
                    stage: "部分要約の統合\(index + 1)/\(groups.count)"
                )
                next.append(
                    SummaryPromptBuilder.prefix(
                        raw,
                        maximumUTF8Bytes: max(1_024, inputByteBudget / 2)
                    )
                )
            }
            current = next
        }
    }

    /// 1 段階分の要約を独立した ACP プロセス・セッションで実行し、コンテキスト混入を防ぐ。
    private func runPromptStage(
        prompt: String,
        configuration: ACPSummaryConfiguration,
        resolution: ACPExecutableResolver.Resolution,
        isolatedCWD: URL,
        pidFileURL: URL?,
        stage: String
    ) async throws -> String {
        try Task.checkCancellation()
        let client = ACPStdioClient(
            executableURL: resolution.executableURL,
            arguments: configuration.arguments,
            environment: ACPExecutableResolver.buildChildEnvironment(
                pathEnvironment: resolution.pathEnvironment
            ),
            workingDirectory: isolatedCWD,
            pidFileURL: pidFileURL
        )

        return try await withTaskCancellationHandler {
            do {
                try await client.start()
                _ = try await client.initialize()
                let sessionInfo = try await client.createSession(cwd: isolatedCWD)
                if let modelID = configuration.modelID {
                    try await client.configureModelIfRequested(
                        sessionID: sessionInfo.sessionID,
                        modelID: modelID,
                        advertisedModelConfigID: sessionInfo.modelConfigID
                    )
                }
                let text = try await client.prompt(
                    sessionID: sessionInfo.sessionID,
                    text: prompt,
                    stage: stage
                )
                await client.shutdown(cancelSessionID: nil)
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                diagnosticLog.info(
                    "ACP 生成応答 stage=\(stage) characterCount=\(trimmed.count)"
                )
                guard !trimmed.isEmpty else {
                    diagnosticLog.error("ACP 生成応答が空でした stage=\(stage)")
                    throw ACPSummaryError.emptyGeneration(stage: stage)
                }
                return trimmed
            } catch is CancellationError {
                await client.cancelAndShutdown()
                throw CancellationError()
            } catch {
                if Task.isCancelled {
                    await client.cancelAndShutdown()
                    throw CancellationError()
                }
                await client.shutdown(cancelSessionID: nil)
                throw error
            }
        } onCancel: {
            Task {
                await client.cancelAndShutdown()
            }
        }
    }

    private func makeIsolatedDirectory(under workingDirectory: URL?) throws -> URL {
        let base = workingDirectory ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent(
            "acp-cwd-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true
        )
        return dir
    }

    private func withTimeout<T: Sendable>(
        _ duration: Duration,
        onTimeout: @escaping @Sendable () async -> Void,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(for: duration)
                await onTimeout()
                throw ACPSummaryError.connectionTimedOut
            }
            guard let first = try await group.next() else {
                throw ACPSummaryError.connectionTimedOut
            }
            group.cancelAll()
            return first
        }
    }

    /// アプリの強制終了後に残った同一実行パスの ACP プロセスだけを停止する。
    private static func terminateStaleACPProcess(
        identifierURL: URL,
        expectedExecutableURL: URL
    ) async {
        guard let content = try? String(contentsOf: identifierURL, encoding: .utf8) else {
            return
        }
        let lines = content.split(separator: "\n").map(String.init)
        guard let pidText = lines.first,
              let pid = Int32(pidText.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 1 else {
            try? FileManager.default.removeItem(at: identifierURL)
            return
        }
        let storedExecutablePath = lines.count > 1 ? lines[1] : expectedExecutableURL.path

        var pathBuffer = [CChar](repeating: 0, count: 4_096)
        let pathLength = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
        guard pathLength > 0 else {
            try? FileManager.default.removeItem(at: identifierURL)
            return
        }
        let runningPath = String(cString: pathBuffer)
        let runningStandardized = URL(fileURLWithPath: runningPath).resolvingSymlinksInPath().standardizedFileURL
        let expectedStandardized = URL(fileURLWithPath: storedExecutablePath).resolvingSymlinksInPath().standardizedFileURL
        guard runningStandardized == expectedStandardized else {
            try? FileManager.default.removeItem(at: identifierURL)
            return
        }

        let logger = DiagnosticLogger(category: "ACPSummary")
        logger.warning("前回終了時に残った ACP プロセスを停止 pid=\(pid)")
        _ = Darwin.kill(pid, SIGTERM)
        for _ in 0..<20 {
            guard Darwin.kill(pid, 0) == 0 else { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        if Darwin.kill(pid, 0) == 0 {
            logger.warning("残留 ACP プロセスが終了しないため強制停止 pid=\(pid)")
            _ = Darwin.kill(pid, SIGKILL)
        }
        try? FileManager.default.removeItem(at: identifierURL)
    }
}

// MARK: - Stdio JSON-RPC 2.0 Client Actor

private actor ACPStdioClient {
    struct InitializeInfo: Sendable {
        let agentName: String?
        let agentVersion: String?
    }

    struct SessionInfo: Sendable {
        let sessionID: String
        let modelConfigID: String?
    }

    private let executableURL: URL
    private let arguments: [String]
    private let environment: [String: String]
    private let workingDirectory: URL
    private let pidFileURL: URL?
    private let diagnosticLog = DiagnosticLogger(category: "ACPSummary")

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var nextRequestID: Int = 1
    private var pendingRequests: [Int: CheckedContinuation<ACPJSONValue, Error>] = [:]
    private var readerTask: Task<Void, Never>?
    private var activeSessionID: String?
    private var collectedChunks: [String] = []
    private let stderrBuffer = LockedStderrBuffer(maximumBytes: 32_768)
    private var isShutDown = false

    init(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL,
        pidFileURL: URL?
    ) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.pidFileURL = pidFileURL
    }

    func start() throws {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = workingDirectory

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        // 子プロセス終了後に stdin へ書き込んでも SIGPIPE でアプリ全体が落ちないようにする。
        _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        do {
            try process.run()
        } catch {
            throw ACPSummaryError.processLaunchFailed(error.localizedDescription)
        }

        self.process = process
        self.stdinHandle = stdinPipe.fileHandleForWriting

        if let pidFileURL {
            let pidRecord = "\(process.processIdentifier)\n\(executableURL.path)"
            try? pidRecord.write(to: pidFileURL, atomically: true, encoding: .utf8)
        }

        // 親側では不要な端を閉じて EOF を正しく検知できるようにする。
        try? stdinPipe.fileHandleForReading.close()
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        let stderrReadHandle = stderrPipe.fileHandleForReading
        let stderrBuffer = self.stderrBuffer
        DispatchQueue.global(qos: .utility).async {
            Self.drainStderr(handle: stderrReadHandle, into: stderrBuffer)
        }

        let stdoutReadHandle = stdoutPipe.fileHandleForReading
        let lineStream = AsyncStream<Data> { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                Self.readLines(from: stdoutReadHandle) { lineData in
                    continuation.yield(lineData)
                }
                continuation.finish()
            }
        }

        self.readerTask = Task { [weak self] in
            for await lineData in lineStream {
                await self?.handleIncomingLine(lineData)
            }
            await self?.handleStdoutEOF()
        }
    }

    func initialize() async throws -> InitializeInfo {
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        let params: ACPJSONValue = .object([
            "protocolVersion": .int(1),
            "clientCapabilities": .object([
                "fs": .object([
                    "readTextFile": .bool(false),
                    "writeTextFile": .bool(false),
                ]),
                "terminal": .bool(false),
            ]),
            "clientInfo": .object([
                "name": .string("MeetingScribe"),
                "version": .string(appVersion),
            ]),
        ])
        let result = try await sendRequest(method: "initialize", params: params)
        let agentInfo = result.objectValue?["agentInfo"]?.objectValue
        return InitializeInfo(
            agentName: agentInfo?["name"]?.stringValue,
            agentVersion: agentInfo?["version"]?.stringValue
        )
    }

    func createSession(cwd: URL) async throws -> SessionInfo {
        let params: ACPJSONValue = .object([
            "cwd": .string(cwd.path),
            "mcpServers": .array([]),
        ])
        let result = try await sendRequest(method: "session/new", params: params)
        guard let sessionID = result.objectValue?["sessionId"]?.stringValue,
              !sessionID.isEmpty else {
            throw ACPSummaryError.invalidProtocolResponse("session/new の応答に sessionId が含まれていません。")
        }

        var modelConfigID: String?
        if let configOptions = result.objectValue?["configOptions"]?.arrayValue {
            for option in configOptions {
                guard let dict = option.objectValue,
                      let id = dict["id"]?.stringValue else { continue }
                if dict["category"]?.stringValue == "model" || id == "model" {
                    modelConfigID = id
                    break
                }
            }
        }

        activeSessionID = sessionID
        return SessionInfo(sessionID: sessionID, modelConfigID: modelConfigID)
    }

    func configureModelIfRequested(
        sessionID: String,
        modelID: String,
        advertisedModelConfigID: String?
    ) async throws {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if let configID = advertisedModelConfigID {
            do {
                _ = try await sendRequest(
                    method: "session/set_config_option",
                    params: .object([
                        "sessionId": .string(sessionID),
                        "configId": .string(configID),
                        "value": .string(trimmed),
                    ])
                )
                return
            } catch let error as ACPSummaryError where error.isMethodNotFound {
                diagnosticLog.warning("session/set_config_option 未対応のため session/set_model を試行します")
            }
        }

        do {
            _ = try await sendRequest(
                method: "session/set_model",
                params: .object([
                    "sessionId": .string(sessionID),
                    "modelId": .string(trimmed),
                ])
            )
            return
        } catch let error as ACPSummaryError where error.isMethodNotFound {
            // 安定版 ACP の session/set_config_option へフォールバックする。
            if advertisedModelConfigID == nil {
                do {
                    _ = try await sendRequest(
                        method: "session/set_config_option",
                        params: .object([
                            "sessionId": .string(sessionID),
                            "configId": .string("model"),
                            "value": .string(trimmed),
                        ])
                    )
                    return
                } catch let fallbackError as ACPSummaryError where fallbackError.isMethodNotFound {
                    diagnosticLog.warning("ACP エージェントがモデル指定メソッドに未対応のため既定モデルで続行します")
                    return
                }
            }
            diagnosticLog.warning("ACP エージェントがモデル指定メソッドに未対応のため既定モデルで続行します")
        }
    }

    func prompt(sessionID: String, text: String, stage: String) async throws -> String {
        activeSessionID = sessionID
        collectedChunks = []

        let params: ACPJSONValue = .object([
            "sessionId": .string(sessionID),
            "prompt": .array([
                .object([
                    "type": .string("text"),
                    "text": .string(text),
                ]),
            ]),
        ])
        let result = try await sendRequest(method: "session/prompt", params: params)
        let stopReason = result.objectValue?["stopReason"]?.stringValue
        if stopReason == "cancelled", Task.isCancelled {
            throw CancellationError()
        }

        let joined = collectedChunks.joined()
        if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return joined
        }

        // 一部実装が session/prompt 応答に補助テキストを含める場合のフォールバック
        if let fallbackText = result.objectValue?["text"]?.stringValue,
           !fallbackText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return fallbackText
        }

        diagnosticLog.warning("ACP session/prompt 応答が空でした stage=\(stage) stopReason=\(stopReason ?? "-")")
        return ""
    }

    func cancelAndShutdown() async {
        await shutdown(cancelSessionID: activeSessionID)
    }

    func shutdown(cancelSessionID: String?) async {
        guard !isShutDown else { return }
        isShutDown = true

        if let sessionID = cancelSessionID, process?.isRunning == true {
            try? writeJSON(.object([
                "jsonrpc": .string("2.0"),
                "method": .string("session/cancel"),
                "params": .object([
                    "sessionId": .string(sessionID),
                ]),
            ]))
            try? await Task.sleep(for: .milliseconds(200))
        }

        if let stdinHandle {
            try? stdinHandle.close()
            self.stdinHandle = nil
        }

        if let process, process.isRunning {
            // stdin クローズ後の自発的な終了を少し待つ
            for _ in 0..<10 {
                guard process.isRunning else { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if process.isRunning {
                process.terminate()
                for _ in 0..<20 {
                    guard process.isRunning else { break }
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
            if process.isRunning {
                _ = Darwin.kill(process.processIdentifier, SIGKILL)
            }
        }

        let pending = pendingRequests
        pendingRequests.removeAll()
        for (_, continuation) in pending {
            continuation.resume(throwing: CancellationError())
        }

        readerTask?.cancel()
        readerTask = nil
        process = nil
        if let pidFileURL {
            try? FileManager.default.removeItem(at: pidFileURL)
        }
    }

    // MARK: - JSON-RPC Framing

    private func sendRequest(method: String, params: ACPJSONValue) async throws -> ACPJSONValue {
        guard !isShutDown, process?.isRunning == true else {
            throw makeUnexpectedExitError()
        }
        let id = nextRequestID
        nextRequestID += 1

        let payload: ACPJSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": .int(Int64(id)),
            "method": .string(method),
            "params": params,
        ])

        return try await withCheckedThrowingContinuation { continuation in
            pendingRequests[id] = continuation
            do {
                try writeJSON(payload)
            } catch {
                if let pending = pendingRequests.removeValue(forKey: id) {
                    pending.resume(throwing: error)
                }
            }
        }
    }

    private func writeJSON(_ value: ACPJSONValue) throws {
        guard let stdinHandle else {
            throw makeUnexpectedExitError()
        }
        var data = try value.encodeToData()
        data.append(0x0A)
        do {
            try stdinHandle.write(contentsOf: data)
        } catch {
            throw makeUnexpectedExitError()
        }
    }

    private func handleIncomingLine(_ lineData: Data) {
        let trimmed = lineData.drop(while: { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D })
        guard !trimmed.isEmpty, trimmed.first == UInt8(ascii: "{") else {
            return
        }
        guard let message = try? ACPJSONValue.decode(from: Data(trimmed)),
              let dict = message.objectValue else {
            return
        }

        let idValue = dict["id"]
        let method = dict["method"]?.stringValue

        // 1. Response (id があり method が無い)
        if let idValue, method == nil {
            guard let id = idValue.intValue,
                  let continuation = pendingRequests.removeValue(forKey: id) else {
                return
            }
            if let errorObj = dict["error"]?.objectValue {
                let code = errorObj["code"]?.intValue ?? -1
                let messageText = errorObj["message"]?.stringValue ?? "不明なエラー"
                continuation.resume(throwing: ACPSummaryError.rpcError(code: code, message: messageText))
            } else {
                continuation.resume(returning: dict["result"] ?? .object([:]))
            }
            return
        }

        // 2. Agent -> Client Request (id と method の両方がある)
        if let idValue, let method {
            handleAgentRequest(id: idValue, method: method)
            return
        }

        // 3. Notification (method のみ)
        if let method {
            handleAgentNotification(method: method, params: dict["params"])
        }
    }

    private func handleAgentRequest(id: ACPJSONValue, method: String) {
        if method == "session/request_permission" {
            diagnosticLog.info("ACP エージェントの権限要求を自動拒否しました")
            try? writeJSON(.object([
                "jsonrpc": .string("2.0"),
                "id": id,
                "result": .object([
                    "outcome": .object([
                        "outcome": .string("cancelled"),
                    ]),
                ]),
            ]))
            return
        }

        diagnosticLog.warning("ACP エージェントからの未対応クライアント要求を拒否 method=\(method)")
        try? writeJSON(.object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "error": .object([
                "code": .int(-32_601),
                "message": .string("Method not supported by MeetingScribe"),
            ]),
        ]))
    }

    private func handleAgentNotification(method: String, params: ACPJSONValue?) {
        guard method == "session/update",
              let paramsDict = params?.objectValue else {
            return
        }
        if let notificationSessionID = paramsDict["sessionId"]?.stringValue,
           let activeSessionID,
           notificationSessionID != activeSessionID {
            return
        }
        guard let update = paramsDict["update"]?.objectValue else {
            return
        }
        let updateKind = update["sessionUpdate"]?.stringValue ?? update["type"]?.stringValue
        guard updateKind == "agent_message_chunk" else {
            return
        }
        guard let content = update["content"]?.objectValue,
              content["type"]?.stringValue == "text",
              let text = content["text"]?.stringValue else {
            return
        }
        collectedChunks.append(text)
    }

    private func handleStdoutEOF() async {
        guard !pendingRequests.isEmpty else { return }
        if let process, process.isRunning {
            for _ in 0..<20 {
                guard process.isRunning else { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
        let error = makeUnexpectedExitError()
        let pending = pendingRequests
        pendingRequests.removeAll()
        for (_, continuation) in pending {
            continuation.resume(throwing: error)
        }
    }

    private func makeUnexpectedExitError() -> Error {
        if Task.isCancelled {
            return CancellationError()
        }
        let exitCode: Int?
        if let process, !process.isRunning {
            exitCode = Int(process.terminationStatus)
        } else {
            exitCode = nil
        }
        let stderr = stderrBuffer.snapshotText()
        return ACPSummaryError.processExitedUnexpectedly(
            exitCode: exitCode,
            stderr: stderr.isEmpty ? nil : stderr
        )
    }

    private nonisolated static func readLines(
        from handle: FileHandle,
        onLine: (Data) -> Void
    ) {
        let fd = handle.fileDescriptor
        var pending = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let bytesRead = Darwin.read(fd, &chunk, chunk.count)
            if bytesRead > 0 {
                pending.append(chunk, count: bytesRead)
                while let newlineIndex = pending.firstIndex(of: 0x0A) {
                    var line = Data(pending[..<newlineIndex])
                    if line.last == 0x0D {
                        line.removeLast()
                    }
                    onLine(line)
                    pending.removeSubrange(...newlineIndex)
                }
            } else if bytesRead == 0 {
                if !pending.isEmpty {
                    onLine(pending)
                }
                break
            } else {
                if errno == EINTR {
                    continue
                }
                break
            }
        }
        try? handle.close()
    }

    private nonisolated static func drainStderr(
        handle: FileHandle,
        into buffer: LockedStderrBuffer
    ) {
        let fd = handle.fileDescriptor
        var chunk = [UInt8](repeating: 0, count: 4_096)
        while true {
            let bytesRead = Darwin.read(fd, &chunk, chunk.count)
            if bytesRead > 0 {
                buffer.append(Data(bytes: chunk, count: bytesRead))
            } else if bytesRead == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                break
            }
        }
        try? handle.close()
    }
}

private nonisolated final class LockedStderrBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let maximumBytes: Int
    private var data = Data()

    init(maximumBytes: Int) {
        self.maximumBytes = maximumBytes
    }

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard data.count < maximumBytes else { return }
        let remaining = maximumBytes - data.count
        data.append(chunk.prefix(remaining))
    }

    func snapshotText() -> String {
        lock.lock()
        let copy = data
        lock.unlock()
        let text = String(data: copy, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return String(text.prefix(400))
    }
}

// MARK: - Errors

nonisolated enum ACPSummaryError: Error, LocalizedError, Equatable {
    case commandNotConfigured
    case executableNotFound(String)
    case processLaunchFailed(String)
    case connectionTimedOut
    case invalidProtocolResponse(String)
    case rpcError(code: Int, message: String)
    case processExitedUnexpectedly(exitCode: Int?, stderr: String?)
    case emptyGeneration(stage: String)

    var isMethodNotFound: Bool {
        if case .rpcError(let code, _) = self {
            return code == -32_601 || code == -32_002
        }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .commandNotConfigured:
            return "ACP エージェントのコマンドが設定されていません。設定の「AIモデル」からコマンドを設定してください。"
        case .executableNotFound(let command):
            return "ACP エージェントのコマンドが見つかりません（\(command)）。インストール状態とコマンドのパスを確認してください。"
        case .processLaunchFailed(let message):
            return "ACP エージェントを起動できませんでした: \(message)"
        case .connectionTimedOut:
            return "ACP エージェントの応答がタイムアウトしました。コマンド設定や認証状態を確認してください。"
        case .invalidProtocolResponse(let detail):
            return "ACP エージェントからの応答形式が不正です（\(detail)）。"
        case .rpcError(let code, let message):
            return "ACP エージェントがエラーを返しました（コード \(code)）: \(message)"
        case .processExitedUnexpectedly(let exitCode, let stderr):
            var text = "ACP エージェントが予期せず終了しました"
            if let exitCode {
                text += "（終了コード \(exitCode)）"
            }
            text += "。"
            if let stderr, !stderr.isEmpty {
                text += " \(stderr)"
            }
            return text
        case .emptyGeneration(let stage):
            return "ACP エージェントが空の応答を返しました（\(stage)）。エージェントの設定や認証状態を確認してからやり直してください。"
        }
    }
}
