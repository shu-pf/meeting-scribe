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
            ["-y", "@agentclientprotocol/claude-agent-acp"]
        case .codex:
            ["-y", "@agentclientprotocol/codex-acp"]
        case .geminiCLI:
            ["--acp"]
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
            "npx 経由で @agentclientprotocol/claude-agent-acp を起動します（初回起動時は取得に時間がかかる場合があります。claude-agent-acp を導入済みの場合はコマンド欄を変更できます）。"
        case .codex:
            "npx 経由で @agentclientprotocol/codex-acp を起動します（初回起動時は取得に時間がかかる場合があります。codex-acp を導入済みの場合はコマンド欄を変更できます）。"
        case .geminiCLI:
            "Gemini CLI を ACP モード（--acp）で起動します（旧版では --experimental-acp へ変更できます）。"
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

// MARK: - Process Group Spawning & Identity Metadata

/// 残留プロセス掃除時に PID 再利用や shim/shebang を安全に識別するためのメタデータ。
nonisolated struct ACPProcessMetadata: Codable, Equatable, Sendable {
    let pid: Int32
    let pgid: Int32
    let startSeconds: UInt64
    let startMicroseconds: UInt64
    let actualExecutablePath: String?
    /// initialize 応答後に確定した実体バイナリパス（/usr/bin/env や shim の exec 後）。
    let postInitExecutablePath: String?

    init(
        pid: Int32,
        pgid: Int32,
        startSeconds: UInt64,
        startMicroseconds: UInt64,
        actualExecutablePath: String?,
        postInitExecutablePath: String? = nil
    ) {
        self.pid = pid
        self.pgid = pgid
        self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds
        self.actualExecutablePath = actualExecutablePath
        self.postInitExecutablePath = postInitExecutablePath
    }
}

/// 独立したプロセスグループ（`POSIX_SPAWN_SETPGROUP`）で子プロセスを起動し、
/// 孫プロセスごと確実に終了できるラッパー。
private nonisolated final class ACPChildProcess: @unchecked Sendable {
    let pid: Int32
    let pgid: Int32
    let stdinWriteHandle: FileHandle
    let stdoutReadHandle: FileHandle
    let stderrReadHandle: FileHandle

    private let stateLock = NSLock()
    private var reaped = false
    private var exitStatusValue: Int32?
    private var exitWaiters: [UUID: CheckedContinuation<Int32?, Never>] = [:]

    var isRunning: Bool {
        stateLock.lock()
        let running = !reaped
        stateLock.unlock()
        return running
    }

    var terminationStatus: Int32? {
        stateLock.lock()
        let status = exitStatusValue
        stateLock.unlock()
        return status
    }

    private init(
        pid: Int32,
        stdinWriteHandle: FileHandle,
        stdoutReadHandle: FileHandle,
        stderrReadHandle: FileHandle
    ) {
        self.pid = pid
        self.pgid = pid
        self.stdinWriteHandle = stdinWriteHandle
        self.stdoutReadHandle = stdoutReadHandle
        self.stderrReadHandle = stderrReadHandle

        DispatchQueue.global(qos: .utility).async { [weak self] in
            var rawStatus: Int32 = 0
            while true {
                let waited = waitpid(pid, &rawStatus, 0)
                if waited == -1 && errno == EINTR {
                    continue
                }
                break
            }
            let code = Self.decodeExitCode(rawStatus)
            self?.markReaped(exitCode: code)
        }
    }

    static func spawn(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL
    ) throws -> ACPChildProcess {
        var stdinFDs: [Int32] = [-1, -1]
        var stdoutFDs: [Int32] = [-1, -1]
        var stderrFDs: [Int32] = [-1, -1]

        guard Darwin.pipe(&stdinFDs) == 0 else {
            throw ACPSummaryError.processLaunchFailed("pipe(stdin) failed: errno=\(errno)")
        }
        guard Darwin.pipe(&stdoutFDs) == 0 else {
            Darwin.close(stdinFDs[0]); Darwin.close(stdinFDs[1])
            throw ACPSummaryError.processLaunchFailed("pipe(stdout) failed: errno=\(errno)")
        }
        guard Darwin.pipe(&stderrFDs) == 0 else {
            Darwin.close(stdinFDs[0]); Darwin.close(stdinFDs[1])
            Darwin.close(stdoutFDs[0]); Darwin.close(stdoutFDs[1])
            throw ACPSummaryError.processLaunchFailed("pipe(stderr) failed: errno=\(errno)")
        }

        for fd in [stdinFDs[0], stdinFDs[1], stdoutFDs[0], stdoutFDs[1], stderrFDs[0], stderrFDs[1]] {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }
        // 子プロセス終了後に stdin へ書き込んでも SIGPIPE でアプリ全体が落ちないようにする。
        _ = fcntl(stdinFDs[1], F_SETNOSIGPIPE, 1)

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        posix_spawn_file_actions_adddup2(&fileActions, stdinFDs[0], STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, stdoutFDs[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, stderrFDs[1], STDERR_FILENO)
        if #available(macOS 26.0, *) {
            posix_spawn_file_actions_addchdir(&fileActions, workingDirectory.path)
        } else {
            posix_spawn_file_actions_addchdir_np(&fileActions, workingDirectory.path)
        }

        var spawnAttr: posix_spawnattr_t?
        posix_spawnattr_init(&spawnAttr)
        defer { posix_spawnattr_destroy(&spawnAttr) }

        posix_spawnattr_setflags(&spawnAttr, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&spawnAttr, 0)

        let argvStrings = [executableURL.path] + arguments
        let envStrings = environment.map { "\($0.key)=\($0.value)" }
        let cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        let cEnvp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer {
            for ptr in cArgv { free(ptr) }
            for ptr in cEnvp { free(ptr) }
        }

        var childPID: pid_t = 0
        let spawnResult = posix_spawn(
            &childPID,
            executableURL.path,
            &fileActions,
            &spawnAttr,
            cArgv,
            cEnvp
        )

        // 子側の端は親では即座に閉じる。
        Darwin.close(stdinFDs[0])
        Darwin.close(stdoutFDs[1])
        Darwin.close(stderrFDs[1])

        guard spawnResult == 0 else {
            Darwin.close(stdinFDs[1])
            Darwin.close(stdoutFDs[0])
            Darwin.close(stderrFDs[0])
            throw ACPSummaryError.processLaunchFailed("posix_spawn failed: errno=\(spawnResult)")
        }

        return ACPChildProcess(
            pid: childPID,
            stdinWriteHandle: FileHandle(fileDescriptor: stdinFDs[1], closeOnDealloc: true),
            stdoutReadHandle: FileHandle(fileDescriptor: stdoutFDs[0], closeOnDealloc: true),
            stderrReadHandle: FileHandle(fileDescriptor: stderrFDs[0], closeOnDealloc: true)
        )
    }

    func captureMetadata(postInit: Bool = false) -> ACPProcessMetadata {
        let start = Self.processStartTime(pid: pid)
        let actualPath = Self.processExecutablePath(pid: pid)
        return ACPProcessMetadata(
            pid: pid,
            pgid: pgid,
            startSeconds: start?.seconds ?? 0,
            startMicroseconds: start?.microseconds ?? 0,
            actualExecutablePath: actualPath,
            postInitExecutablePath: postInit ? actualPath : nil
        )
    }

    func waitForExit(timeout: Duration) async -> Int32? {
        if let existing = terminationStatus {
            return existing
        }
        let waiterID = UUID()
        let timeoutBox = LockedTaskBox()
        defer { timeoutBox.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                stateLock.lock()
                if reaped, let status = exitStatusValue {
                    stateLock.unlock()
                    continuation.resume(returning: status)
                    return
                }
                if Task.isCancelled {
                    stateLock.unlock()
                    continuation.resume(returning: nil)
                    return
                }
                exitWaiters[waiterID] = continuation
                stateLock.unlock()

                // 登録後にタイマーを起動することで、登録前の先行発火による競合を防ぐ。
                timeoutBox.set(Task.detached(priority: .utility) { [weak self] in
                    try? await Task.sleep(for: timeout)
                    self?.cancelExitWaiter(id: waiterID)
                })
            }
        } onCancel: {
            timeoutBox.cancel()
            self.cancelExitWaiter(id: waiterID)
        }
    }

    func terminateProcessGroup(gracePeriod: Duration = .milliseconds(800)) async {
        // リーダーが終了済みでも孫プロセスがグループに残っていることがあるため、
        // グループ単位の生存確認とシグナル送信を行う。
        guard isRunning || isProcessGroupAlive else { return }

        _ = Darwin.kill(-pgid, SIGTERM)
        let pollStep: Duration = .milliseconds(40)
        let maxPolls = max(1, Int(gracePeriod / pollStep))
        for _ in 0..<maxPolls {
            if !isRunning && !isProcessGroupAlive {
                return
            }
            try? await Task.sleep(for: pollStep)
        }

        if isRunning || isProcessGroupAlive {
            _ = Darwin.kill(-pgid, SIGKILL)
            for _ in 0..<25 {
                if !isRunning && !isProcessGroupAlive {
                    return
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
    }

    var isProcessGroupAlive: Bool {
        if Darwin.kill(-pgid, 0) == 0 {
            return true
        }
        return errno == EPERM
    }

    static func processStartTime(pid: Int32) -> (seconds: UInt64, microseconds: UInt64)? {
        var bsdInfo = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let result = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, size)
        guard result == size else { return nil }
        return (bsdInfo.pbi_start_tvsec, bsdInfo.pbi_start_tvusec)
    }

    static func processExecutablePath(pid: Int32) -> String? {
        var pathBuffer = [CChar](repeating: 0, count: 4_096)
        let length = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
        guard length > 0 else { return nil }
        return String(cString: pathBuffer)
    }

    private func cancelExitWaiter(id: UUID) {
        stateLock.lock()
        let waiter = exitWaiters.removeValue(forKey: id)
        stateLock.unlock()
        waiter?.resume(returning: nil)
    }

    private func markReaped(exitCode: Int32) {
        stateLock.lock()
        reaped = true
        exitStatusValue = exitCode
        let waiters = Array(exitWaiters.values)
        exitWaiters.removeAll()
        stateLock.unlock()
        for waiter in waiters {
            waiter.resume(returning: exitCode)
        }
    }

    private static func decodeExitCode(_ rawStatus: Int32) -> Int32 {
        // WIFEXITED(status): (status & 0x7f) == 0 -> (status >> 8) & 0xff
        if (rawStatus & 0x7f) == 0 {
            return (rawStatus >> 8) & 0xff
        }
        // WIFSIGNALED: 128 + signal
        return 128 + (rawStatus & 0x7f)
    }
}

// MARK: - Login Shell PATH Resolution

private actor ACPLoginShellPATHCache {
    static let shared = ACPLoginShellPATHCache()

    private var cachedPATH: String?
    private var inFlightTask: Task<String?, Never>?

    func resolve(
        environment: [String: String],
        shellOverride: String? = nil
    ) async -> String? {
        if shellOverride == nil, let cachedPATH {
            return cachedPATH
        }
        if shellOverride == nil, let inFlightTask {
            return await inFlightTask.value
        }

        let task = Task<String?, Never> {
            await ACPExecutableResolver.runLoginShellPATHProbe(
                environment: environment,
                shellOverride: shellOverride
            )
        }
        if shellOverride == nil {
            inFlightTask = task
        }
        let result = await task.value
        if shellOverride == nil {
            inFlightTask = nil
            // 失敗結果（nil）はキャッシュせず、次回再試行できるようにする。
            if let result, !result.isEmpty {
                cachedPATH = result
            }
        }
        return result
    }
}

/// GUI アプリ起動時の最小 PATH でもユーザー環境の CLI を解決する。
nonisolated enum ACPExecutableResolver {
    static let sentinelStart = "__MEETINGSCRIBE_PATH_START__"
    static let sentinelEnd = "__MEETINGSCRIBE_PATH_END__"

    struct Resolution: Sendable {
        let executableURL: URL
        let pathEnvironment: String
    }

    static func resolve(
        command: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws -> Resolution {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ACPSummaryError.commandNotConfigured
        }

        let mergedPATH = await buildSearchPATH(baseEnvironment: environment)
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
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        shellOverride: String? = nil
    ) async -> String {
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
        let probed = await ACPLoginShellPATHCache.shared.resolve(
            environment: baseEnvironment,
            shellOverride: shellOverride
        )
        appendComponents(from: probed)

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

    /// プロファイル出力ノイズが前後に混じっても、センチネル間の PATH だけを安全に抽出する。
    static func parseSentinelPATH(from output: String) -> String? {
        guard let endRange = output.range(of: sentinelEnd, options: .backwards),
              let startRange = output.range(
                  of: sentinelStart,
                  options: .backwards,
                  range: output.startIndex..<endRange.lowerBound
              ) else {
            return nil
        }
        let extracted = String(output[startRange.upperBound..<endRange.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return extracted.isEmpty ? nil : extracted
    }

    static func probeArguments(forShellPath shellPath: String) -> [String] {
        let name = URL(fileURLWithPath: shellPath).lastPathComponent.lowercased()
        if name == "fish" {
            return [
                "-l",
                "-c",
                "printf '\(sentinelStart)%s\(sentinelEnd)' (string join : $PATH)",
            ]
        }
        return [
            "-l",
            "-c",
            "printf '\(sentinelStart)%s\(sentinelEnd)' \"$PATH\"",
        ]
    }

    static func runLoginShellPATHProbe(
        environment: [String: String],
        shellOverride: String? = nil,
        timeout: Duration = .seconds(3)
    ) async -> String? {
        let shellPath: String
        if let shellOverride, isExecutableFile(at: shellOverride) {
            shellPath = shellOverride
        } else if let envShell = environment["SHELL"], isExecutableFile(at: envShell) {
            shellPath = envShell
        } else {
            shellPath = "/bin/zsh"
        }
        guard isExecutableFile(at: shellPath) else { return nil }

        var probeEnv = environment
        probeEnv.removeValue(forKey: "DYLD_LIBRARY_PATH")

        let child: ACPChildProcess
        do {
            child = try ACPChildProcess.spawn(
                executableURL: URL(fileURLWithPath: shellPath),
                arguments: probeArguments(forShellPath: shellPath),
                environment: probeEnv,
                workingDirectory: FileManager.default.temporaryDirectory
            )
        } catch {
            return nil
        }

        // stdin をすぐ閉じて対話プロンプトで詰まらないようにする。
        try? child.stdinWriteHandle.close()

        // 64KB を超えるプロファイル出力でも詰まらないよう、stdout / stderr を並行ドレインする。
        let stdoutBox = LockedCappedDataBuffer(maximumBytes: 256 * 1_024)
        let stderrBox = LockedCappedDataBuffer(maximumBytes: 16 * 1_024)
        let drainGroup = DispatchGroup()

        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            Self.drainHandle(child.stdoutReadHandle, into: stdoutBox)
            drainGroup.leave()
        }
        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            Self.drainHandle(child.stderrReadHandle, into: stderrBox)
            drainGroup.leave()
        }

        let exitCode = await child.waitForExit(timeout: timeout)
        if exitCode == nil {
            await child.terminateProcessGroup(gracePeriod: .milliseconds(200))
            return nil
        }

        // シェル終了後にバックグラウンド子プロセスが stdout/stderr を握り続けても
        // 永久ハングしないよう短い上限で待ち、超過時はプロセスグループを片付ける。
        let drained = await waitForDispatchGroup(drainGroup, timeoutMilliseconds: 300)
        if !drained {
            await child.terminateProcessGroup(gracePeriod: .milliseconds(200))
        }

        guard exitCode == 0 else { return nil }
        guard let output = String(data: stdoutBox.snapshotData(), encoding: .utf8) else {
            return nil
        }
        return parseSentinelPATH(from: output)
    }

    private static func waitForDispatchGroup(
        _ group: DispatchGroup,
        timeoutMilliseconds: Int
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            let once = LockedOnceFlag()
            @Sendable func finish(_ value: Bool) {
                guard once.tryClaim() else { return }
                continuation.resume(returning: value)
            }
            group.notify(queue: .global(qos: .utility)) {
                finish(true)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + .milliseconds(timeoutMilliseconds)
            ) {
                finish(false)
            }
        }
    }

    private static func drainHandle(_ handle: FileHandle, into buffer: LockedCappedDataBuffer) {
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
    /// 接続テストの既定タイムアウト（npx -y の初回パッケージ取得も考慮して 90 秒）。
    static let defaultConnectionTestTimeout: Duration = .seconds(90)
    /// 階層統合の非収束（無限ループ）を防ぐ最大ラウンド数。
    static let maximumConsolidationRounds = 8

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
        try Task.checkCancellation()
        let resolution = try await ACPExecutableResolver.resolve(command: configuration.command)
        let isolatedCWD = try makeIsolatedDirectory(under: nil)
        defer { try? FileManager.default.removeItem(at: isolatedCWD) }

        diagnosticLog.info(
            "ACP 接続テスト開始 argumentCount=\(configuration.arguments.count)"
                + " hasModelID=\(configuration.modelID != nil)"
        )

        let client = ACPStdioClient(
            executableURL: resolution.executableURL,
            arguments: configuration.arguments,
            environment: ACPExecutableResolver.buildChildEnvironment(
                pathEnvironment: resolution.pathEnvironment
            ),
            workingDirectory: isolatedCWD,
            pidFileURL: nil
        )

        return try await withTaskCancellationHandler {
            do {
                let result = try await withTimeout(timeout, onTimeout: {
                    await client.shutdown(
                        cancelSessionID: true,
                        pendingRequestError: ACPSummaryError.connectionTimedOut
                    )
                }) {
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
                    await client.shutdown(cancelSessionID: false)
                    self.diagnosticLog.info("ACP 接続テスト成功")
                    return ACPConnectionTestResult(
                        agentName: initInfo.agentName,
                        agentVersion: initInfo.agentVersion,
                        resolvedExecutablePath: resolution.executableURL.path
                    )
                }
                await client.shutdown(cancelSessionID: false)
                return result
            } catch {
                await client.shutdown(cancelSessionID: Task.isCancelled)
                if Task.isCancelled, !(error is ACPSummaryError) {
                    throw CancellationError()
                }
                throw error
            }
        } onCancel: {
            Task.detached(priority: .userInitiated) {
                await client.shutdown(
                    cancelSessionID: true,
                    pendingRequestError: CancellationError()
                )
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
        let resolution = try await ACPExecutableResolver.resolve(command: configuration.command)

        let pidFileURL = workingDirectory?.appendingPathComponent("acp.pid")
        if let pidFileURL {
            await Self.terminateStaleACPProcess(identifierURL: pidFileURL)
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
                + " hasModelID=\(configuration.modelID != nil)"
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

        let partialCap = Self.consolidatedItemByteCap(for: chunkBudget)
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
                SummaryPromptBuilder.prefix(raw, maximumUTF8Bytes: partialCap)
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

    /// 統合後の 1 要素あたり上限。見出しオーバーヘッドを差し引いても確実に収束する値に抑える。
    static func consolidatedItemByteCap(for inputByteBudget: Int) -> Int {
        let usable = max(256, inputByteBudget - 128)
        return max(128, min(usable / 3, inputByteBudget / 3))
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
        let itemCap = Self.consolidatedItemByteCap(for: inputByteBudget)
        var round = 0

        while true {
            try Task.checkCancellation()
            let combined = SummaryPromptBuilder.numberedSections(current)
            if combined.utf8.count <= inputByteBudget {
                return combined
            }
            if round >= Self.maximumConsolidationRounds {
                diagnosticLog.warning(
                    "ACP 部分要約の統合が上限ラウンドに到達したため上限バイト数で確定します round=\(round)"
                )
                return SummaryPromptBuilder.prefix(combined, maximumUTF8Bytes: inputByteBudget)
            }
            round += 1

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
                    SummaryPromptBuilder.prefix(raw, maximumUTF8Bytes: itemCap)
                )
            }

            let nextCombined = SummaryPromptBuilder.numberedSections(next)
            if nextCombined.utf8.count >= combined.utf8.count {
                diagnosticLog.warning(
                    "ACP 部分要約の統合で入力サイズが縮小しなかったため上限バイト数で確定します round=\(round)"
                )
                return SummaryPromptBuilder.prefix(nextCombined, maximumUTF8Bytes: inputByteBudget)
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
                await client.shutdown(cancelSessionID: false)
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                diagnosticLog.info(
                    "ACP 生成応答 stage=\(stage) characterCount=\(trimmed.count)"
                )
                guard !trimmed.isEmpty else {
                    diagnosticLog.error("ACP 生成応答が空でした stage=\(stage)")
                    throw ACPSummaryError.emptyGeneration(stage: stage)
                }
                return trimmed
            } catch {
                await client.shutdown(cancelSessionID: Task.isCancelled)
                if Task.isCancelled, !(error is ACPSummaryError) {
                    throw CancellationError()
                }
                throw error
            }
        } onCancel: {
            Task.detached(priority: .userInitiated) {
                await client.shutdown(
                    cancelSessionID: true,
                    pendingRequestError: CancellationError()
                )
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
            do {
                guard let first = try await group.next() else {
                    throw ACPSummaryError.connectionTimedOut
                }
                group.cancelAll()
                return first
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    /// アプリの強制終了後に残った ACP プロセスグループを開始時刻・実体パス照合のうえで安全に停止する。
    static func terminateStaleACPProcess(identifierURL: URL) async {
        guard let data = try? Data(contentsOf: identifierURL) else {
            return
        }
        defer { try? FileManager.default.removeItem(at: identifierURL) }

        guard let metadata = try? JSONDecoder().decode(ACPProcessMetadata.self, from: data),
              metadata.pid > 1,
              metadata.pgid > 1 else {
            return
        }

        // プロセス開始時刻（マイクロ秒精度）を照合し、OS に再利用された別プロセスを誤爆しないようにする。
        // execve を挟む shebang（#!/usr/bin/env python3）や shim でも同一プロセスは開始時刻を保持する。
        guard let currentStart = ACPChildProcess.processStartTime(pid: metadata.pid),
              currentStart.seconds == metadata.startSeconds,
              currentStart.microseconds == metadata.startMicroseconds else {
            return
        }

        // initialize 完了後に記録した実体バイナリパスがある場合はそれも一致確認する。
        if let expectedPath = metadata.postInitExecutablePath,
           let runningPath = ACPChildProcess.processExecutablePath(pid: metadata.pid) {
            let expectedStd = URL(fileURLWithPath: expectedPath).resolvingSymlinksInPath().standardizedFileURL
            let runningStd = URL(fileURLWithPath: runningPath).resolvingSymlinksInPath().standardizedFileURL
            guard expectedStd == runningStd else {
                return
            }
        }

        let logger = DiagnosticLogger(category: "ACPSummary")
        logger.warning("前回終了時に残った ACP プロセスグループを停止 pid=\(metadata.pid)")
        _ = Darwin.kill(-metadata.pgid, SIGTERM)
        for _ in 0..<20 {
            if Darwin.kill(-metadata.pgid, 0) != 0 && errno != EPERM {
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        if Darwin.kill(-metadata.pgid, 0) == 0 || errno == EPERM {
            logger.warning("残留 ACP プロセスグループが終了しないため強制停止 pid=\(metadata.pid)")
            _ = Darwin.kill(-metadata.pgid, SIGKILL)
            for _ in 0..<10 {
                if Darwin.kill(-metadata.pgid, 0) != 0 && errno != EPERM {
                    break
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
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

    private var childProcess: ACPChildProcess?
    private var stdinHandle: FileHandle?
    private var nextRequestID: Int = 1
    private var pendingRequests: [Int: CheckedContinuation<ACPJSONValue, Error>] = [:]
    private var readerTask: Task<Void, Never>?
    private var activeSessionID: String?
    private var collectedChunks: [String] = []
    private let stderrBuffer = LockedCappedDataBuffer(maximumBytes: 32_768)
    private var stderrDone = false
    private var stderrWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var hasStdoutEnded = false
    private var isShutDown = false
    private var shutdownError: Error = CancellationError()
    private var shutdownTask: Task<Void, Never>?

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
        // onCancel 等による先行 shutdown 後に起動してリークする競合を確実に防ぐ。
        guard !isShutDown else {
            throw shutdownError
        }
        try Task.checkCancellation()

        let child = try ACPChildProcess.spawn(
            executableURL: executableURL,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectory
        )

        self.childProcess = child
        self.stdinHandle = child.stdinWriteHandle

        if let pidFileURL {
            let metadata = child.captureMetadata()
            if let encoded = try? JSONEncoder().encode(metadata) {
                try? encoded.write(to: pidFileURL, options: .atomic)
            }
        }

        let stderrReadHandle = child.stderrReadHandle
        let stderrBuffer = self.stderrBuffer
        DispatchQueue.global(qos: .utility).async { [weak self] in
            Self.drainStderr(handle: stderrReadHandle, into: stderrBuffer)
            Task.detached(priority: .utility) {
                await self?.markStderrEnded()
            }
        }

        let stdoutReadHandle = child.stdoutReadHandle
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
        // env/shim の exec 完了後の実体バイナリパスで PID メタデータを更新しておく。
        if let pidFileURL, let childProcess {
            let metadata = childProcess.captureMetadata(postInit: true)
            if let encoded = try? JSONEncoder().encode(metadata) {
                try? encoded.write(to: pidFileURL, options: .atomic)
            }
        }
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
        if stopReason == "cancelled" {
            if Task.isCancelled {
                throw CancellationError()
            }
            diagnosticLog.error("ACP エージェントが要求外に要約生成を中断しました stage=\(stage)")
            throw ACPSummaryError.generationCancelledByAgent(stage: stage)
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

    /// 何度呼ばれても単一の非キャンセル Task へ集約し、全呼び出し元がプロセスグループ終了完了まで必ず待機する。
    func shutdown(
        cancelSessionID: Bool,
        pendingRequestError: Error = CancellationError()
    ) async {
        if let existingTask = shutdownTask {
            await existingTask.value
            return
        }

        isShutDown = true
        shutdownError = pendingRequestError

        let pending = pendingRequests
        pendingRequests.removeAll()
        for (_, continuation) in pending {
            continuation.resume(throwing: pendingRequestError)
        }

        let sessionToCancel = cancelSessionID ? activeSessionID : nil
        let handleToClose = stdinHandle
        stdinHandle = nil
        let childToStop = childProcess
        childProcess = nil
        let readerToCancel = readerTask
        readerTask = nil
        let pidURL = pidFileURL

        let task = Task.detached(priority: .userInitiated) {
            if let sessionID = sessionToCancel,
               let handle = handleToClose,
               childToStop?.isRunning == true {
                let cancelPayload: ACPJSONValue = .object([
                    "jsonrpc": .string("2.0"),
                    "method": .string("session/cancel"),
                    "params": .object([
                        "sessionId": .string(sessionID),
                    ]),
                ])
                if var data = try? cancelPayload.encodeToData() {
                    data.append(0x0A)
                    try? handle.write(contentsOf: data)
                }
                try? await Task.sleep(for: .milliseconds(200))
            }

            if let handle = handleToClose {
                try? handle.close()
            }

            if let child = childToStop {
                // stdin クローズ後の自発的終了を少し待ち、残っていればプロセスグループごと停止する。
                _ = await child.waitForExit(timeout: .milliseconds(400))
                await child.terminateProcessGroup(gracePeriod: .milliseconds(800))
            }

            readerToCancel?.cancel()
            if let pidURL {
                try? FileManager.default.removeItem(at: pidURL)
            }
        }
        shutdownTask = task
        await task.value
    }

    // MARK: - JSON-RPC Framing

    private func sendRequest(method: String, params: ACPJSONValue) async throws -> ACPJSONValue {
        if isShutDown {
            throw shutdownError
        }
        guard !hasStdoutEnded, childProcess?.isRunning == true else {
            throw await makeUnexpectedExitError()
        }
        let id = nextRequestID
        nextRequestID += 1

        let payload: ACPJSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": .int(Int64(id)),
            "method": .string(method),
            "params": params,
        ])

        do {
            try writeJSON(payload)
        } catch {
            throw await makeUnexpectedExitError()
        }

        return try await withCheckedThrowingContinuation { continuation in
            if isShutDown {
                continuation.resume(throwing: shutdownError)
                return
            }
            if hasStdoutEnded {
                continuation.resume(throwing: ACPSummaryError.processExitedUnexpectedly(exitCode: nil, stderr: nil))
                return
            }
            pendingRequests[id] = continuation
        }
    }

    private func writeJSON(_ value: ACPJSONValue) throws {
        guard let stdinHandle else {
            throw ACPSummaryError.processExitedUnexpectedly(exitCode: nil, stderr: nil)
        }
        var data = try value.encodeToData()
        data.append(0x0A)
        try stdinHandle.write(contentsOf: data)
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
            handleAgentRequest(id: idValue, method: method, params: dict["params"])
            return
        }

        // 3. Notification (method のみ)
        if let method {
            handleAgentNotification(method: method, params: dict["params"])
        }
    }

    private func handleAgentRequest(id: ACPJSONValue, method: String, params: ACPJSONValue?) {
        if method == "session/request_permission" {
            let outcome: ACPJSONValue
            if let optionID = Self.selectRejectOptionID(from: params) {
                diagnosticLog.info("ACP エージェントの権限要求を reject オプションで自動拒否しました")
                outcome = .object([
                    "outcome": .string("selected"),
                    "optionId": .string(optionID),
                ])
            } else {
                diagnosticLog.info("ACP エージェントの権限要求を cancelled で自動拒否しました")
                outcome = .object([
                    "outcome": .string("cancelled"),
                ])
            }
            try? writeJSON(.object([
                "jsonrpc": .string("2.0"),
                "id": id,
                "result": .object([
                    "outcome": outcome,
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

    private static func selectRejectOptionID(from params: ACPJSONValue?) -> String? {
        guard let options = params?.objectValue?["options"]?.arrayValue else {
            return nil
        }
        var rejectAlwaysID: String?
        for option in options {
            guard let dict = option.objectValue,
                  let kind = dict["kind"]?.stringValue,
                  let optionID = dict["optionId"]?.stringValue,
                  !optionID.isEmpty else {
                continue
            }
            if kind == "reject_once" {
                return optionID
            }
            if kind == "reject_always", rejectAlwaysID == nil {
                rejectAlwaysID = optionID
            }
        }
        return rejectAlwaysID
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
        // pendingRequests が空でも EOF 発生を必ず記録し、後続の sendRequest がデッドロックしないようにする。
        hasStdoutEnded = true
        guard !pendingRequests.isEmpty else { return }
        if let childProcess {
            _ = await childProcess.waitForExit(timeout: .milliseconds(500))
        }
        await waitForStderrEOF(timeout: .milliseconds(200))
        let error = await makeUnexpectedExitError()
        let pending = pendingRequests
        pendingRequests.removeAll()
        for (_, continuation) in pending {
            continuation.resume(throwing: error)
        }
    }

    private func markStderrEnded() {
        stderrDone = true
        let waiters = Array(stderrWaiters.values)
        stderrWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func cancelStderrWaiter(id: UUID) {
        if let waiter = stderrWaiters.removeValue(forKey: id) {
            waiter.resume()
        }
    }

    private func waitForStderrEOF(timeout: Duration) async {
        guard !stderrDone else { return }
        let waiterID = UUID()
        let timeoutBox = LockedTaskBox()
        defer { timeoutBox.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if stderrDone || Task.isCancelled {
                    continuation.resume()
                    return
                }
                stderrWaiters[waiterID] = continuation
                // 登録後にタイマーを起動することで、登録前の先行発火による競合を防ぐ。
                timeoutBox.set(Task.detached(priority: .utility) { [weak self] in
                    try? await Task.sleep(for: timeout)
                    await self?.cancelStderrWaiter(id: waiterID)
                })
            }
        } onCancel: {
            timeoutBox.cancel()
            Task.detached(priority: .utility) { [weak self] in
                await self?.cancelStderrWaiter(id: waiterID)
            }
        }
    }

    private func makeUnexpectedExitError() async -> Error {
        if isShutDown {
            return shutdownError
        }
        if Task.isCancelled {
            return CancellationError()
        }
        let exitCode: Int?
        if let childProcess {
            if let status = childProcess.terminationStatus {
                exitCode = Int(status)
            } else if let status = await childProcess.waitForExit(timeout: .milliseconds(200)) {
                exitCode = Int(status)
            } else {
                exitCode = nil
            }
        } else {
            exitCode = nil
        }
        await waitForStderrEOF(timeout: .milliseconds(200))
        let stderr = stderrBuffer.snapshotUTF8Prefix(400)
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
        into buffer: LockedCappedDataBuffer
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

private nonisolated final class LockedOnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func tryClaim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }
}

private nonisolated final class LockedTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var cancelled = false

    func set(_ newTask: Task<Void, Never>) {
        lock.lock()
        let shouldCancel = cancelled
        if !shouldCancel {
            task = newTask
        }
        lock.unlock()
        if shouldCancel {
            newTask.cancel()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let current = task
        task = nil
        lock.unlock()
        current?.cancel()
    }
}

private nonisolated final class LockedCappedDataBuffer: @unchecked Sendable {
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

    func snapshotData() -> Data {
        lock.lock()
        let copy = data
        lock.unlock()
        return copy
    }

    func snapshotUTF8Prefix(_ maxCharacters: Int) -> String {
        let copy = snapshotData()
        let text = String(data: copy, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return String(text.prefix(maxCharacters))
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
    case generationCancelledByAgent(stage: String)

    /// JSON-RPC 標準の Method not found (-32601) のみをメソッド未対応とみなす。
    var isMethodNotFound: Bool {
        if case .rpcError(let code, _) = self {
            return code == -32_601
        }
        return false
    }

    /// 診断ログ・Sentry 送信用。raw stderr / raw RPC message / raw command を含めない。
    var diagnosticDescription: String {
        switch self {
        case .commandNotConfigured:
            "ACPSummaryError.commandNotConfigured"
        case .executableNotFound:
            "ACPSummaryError.executableNotFound"
        case .processLaunchFailed:
            "ACPSummaryError.processLaunchFailed"
        case .connectionTimedOut:
            "ACPSummaryError.connectionTimedOut"
        case .invalidProtocolResponse:
            "ACPSummaryError.invalidProtocolResponse"
        case .rpcError(let code, _):
            "ACPSummaryError.rpcError(code=\(code))"
        case .processExitedUnexpectedly(let exitCode, _):
            "ACPSummaryError.processExitedUnexpectedly(exitCode=\(exitCode.map(String.init) ?? "nil"))"
        case .emptyGeneration(let stage):
            "ACPSummaryError.emptyGeneration(stage=\(stage))"
        case .generationCancelledByAgent(let stage):
            "ACPSummaryError.generationCancelledByAgent(stage=\(stage))"
        }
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
        case .generationCancelledByAgent(let stage):
            return "ACP エージェントが要約生成を中断しました（\(stage)）。権限設定やエージェントの状態を確認してからやり直してください。"
        }
    }
}
