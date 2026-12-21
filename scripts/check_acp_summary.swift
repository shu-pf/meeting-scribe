import Darwin
import Foundation

/// ACP（stdio JSON-RPC 2.0）経由の要約処理・権限拒否・キャンセル・エラー処理・長文分割を確認する。
@main
private enum ACPSummaryCheck {
    static func main() async {
        let fileManager = FileManager.default
        let repoRoot = URL(fileURLWithPath: fileManager.currentDirectoryPath)
        let fakeAgentPath = repoRoot
            .appendingPathComponent("scripts/fake_acp_agent.py")
            .path

        let tempDir = fileManager.temporaryDirectory
            .appendingPathComponent("MeetingScribe-acp-check-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: tempDir) }

        do {
            try fileManager.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let service = ACPSummaryService()

            // 1. 引数パース・プリセット一致の検証
            let parsedArgs = ACPSummaryConfiguration.parseArguments("-y \"@zed-industries/claude-agent-acp\" '--flag=with space'")
            try require(
                parsedArgs == ["-y", "@zed-industries/claude-agent-acp", "--flag=with space"],
                "引数パースが想定と違います: \(parsedArgs)"
            )
            try require(
                ACPAgentPreset.matching(
                    command: "opencode",
                    arguments: ["acp"]
                ) == .openCode,
                "OpenCode プリセットの逆引きに失敗しました"
            )
            try require(
                ACPAgentPreset.matching(
                    command: "custom-agent",
                    arguments: ["--acp"]
                ) == .custom,
                "カスタムコマンド判定に失敗しました"
            )

            // 2. 接続テスト
            let normalConfig = ACPSummaryConfiguration(
                command: "python3",
                arguments: [fakeAgentPath, "--mode", "normal"]
            )
            let connection = try await service.testConnection(configuration: normalConfig)
            try require(
                connection.agentName == "FakeACPAgent" && connection.agentVersion == "1.2.3",
                "接続テスト結果が想定と違います: \(connection)"
            )

            // 3. 正常系（複数 agent_message_chunk 結合・タイトル/本文パース・思考チャンク除外）
            let normalResult = try await service.summarize(
                transcript: "参加者A: 来週のリリースに向けて検証スケジュールを確認しました。",
                configuration: normalConfig,
                workingDirectory: tempDir
            )
            try require(
                normalResult.title == "リリース計画の定例",
                "タイトルが想定と違います: \(normalResult.title)"
            )
            try require(
                normalResult.body.contains("来週のリリースに向けた確認事項")
                    && normalResult.body.contains("金曜日までに検証を完了"),
                "複数チャンクが正しく結合されていません: \(normalResult.body)"
            )
            try require(
                !normalResult.body.contains("LEAKED_THOUGHT")
                    && !normalResult.body.contains("LEAKED_TOOL_CALL")
                    && !normalResult.title.contains("LEAKED_THOUGHT"),
                "agent_thought_chunk または tool_call が要約本文へ混入しました"
            )

            // 4. モデル指定（対応エージェント＆未対応エージェントへのグレースフルフォールバック）
            let modelRecordURL = tempDir.appendingPathComponent("model-record.jsonl")
            let modelConfig = ACPSummaryConfiguration(
                command: "python3",
                arguments: [fakeAgentPath, "--mode", "normal", "--record-file", modelRecordURL.path],
                modelID: "claude-sonnet-4-5"
            )
            _ = try await service.summarize(
                transcript: "参加者A: モデル指定のテストです。",
                configuration: modelConfig,
                workingDirectory: tempDir
            )
            let modelRecordText = try String(contentsOf: modelRecordURL, encoding: .utf8)
            try require(
                modelRecordText.contains("claude-sonnet-4-5"),
                "モデル指定リクエストが送信されていません: \(modelRecordText)"
            )

            let unsupportedModelConfig = ACPSummaryConfiguration(
                command: "python3",
                arguments: [fakeAgentPath, "--mode", "model-unsupported"],
                modelID: "some-model"
            )
            let fallbackResult = try await service.summarize(
                transcript: "参加者A: モデル指定未対応エージェントのテストです。",
                configuration: unsupportedModelConfig,
                workingDirectory: tempDir
            )
            try require(!fallbackResult.title.isEmpty, "モデル指定未対応時のフォールバックに失敗しました")

            // 5. session/request_permission 自動拒否 & fs/*・terminal/* への -32601 応答
            let permissionConfig = ACPSummaryConfiguration(
                command: "python3",
                arguments: [fakeAgentPath, "--mode", "permission-and-fs"]
            )
            let permissionResult = try await service.summarize(
                transcript: "参加者A: 権限要求とファイル要求のテストです。",
                configuration: permissionConfig,
                workingDirectory: tempDir
            )
            try require(
                permissionResult.title == "リリース計画の定例",
                "権限要求・fs要求の拒否後に要約を完了できませんでした"
            )

            // 6. エラー系が日本語の分かりやすいエラー文になること
            try await expectJapaneseError(label: "空応答") {
                try await service.summarize(
                    transcript: "テスト",
                    configuration: ACPSummaryConfiguration(
                        command: "python3",
                        arguments: [fakeAgentPath, "--mode", "empty"]
                    )
                )
            }
            try await expectJapaneseError(label: "プロセス異常終了") {
                try await service.summarize(
                    transcript: "テスト",
                    configuration: ACPSummaryConfiguration(
                        command: "python3",
                        arguments: [fakeAgentPath, "--mode", "crash"]
                    )
                )
            }
            try await expectJapaneseError(label: "コマンド不在") {
                try await service.summarize(
                    transcript: "テスト",
                    configuration: ACPSummaryConfiguration(
                        command: "meeting-scribe-nonexistent-acp-command-xyz"
                    )
                )
            }
            try await expectJapaneseError(label: "JSON-RPC エラー") {
                try await service.summarize(
                    transcript: "テスト",
                    configuration: ACPSummaryConfiguration(
                        command: "python3",
                        arguments: [fakeAgentPath, "--mode", "rpc-error"]
                    )
                )
            }

            // 7. キャンセル時に session/cancel 送信＋子プロセス終了
            let cancelMarkerURL = tempDir.appendingPathComponent("cancel-marker.txt")
            let cancelPIDURL = tempDir.appendingPathComponent("cancel-pid.txt")
            let slowConfig = ACPSummaryConfiguration(
                command: "python3",
                arguments: [
                    fakeAgentPath,
                    "--mode", "slow-cancel",
                    "--cancel-marker", cancelMarkerURL.path,
                    "--pid-file", cancelPIDURL.path,
                ]
            )
            let cancelTask = Task {
                try await service.summarize(
                    transcript: "キャンセル検証用の文字起こしです。",
                    configuration: slowConfig,
                    workingDirectory: tempDir
                )
            }
            // 子プロセス起動を待つ
            var childPID: Int32?
            for _ in 0..<60 {
                if let pidText = try? String(contentsOf: cancelPIDURL, encoding: .utf8),
                   let parsed = Int32(pidText.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    childPID = parsed
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard let childPID else {
                throw CheckError.failed("キャンセル検証用の子プロセスが起動しませんでした")
            }
            // session/prompt へ入るのを少し待ってからキャンセルする
            try await Task.sleep(for: .milliseconds(250))
            cancelTask.cancel()
            do {
                _ = try await cancelTask.value
                throw CheckError.failed("キャンセルしたタスクが成功してしまいました")
            } catch is CancellationError {
                // 期待どおり
            }

            var processExited = false
            for _ in 0..<60 {
                if Darwin.kill(childPID, 0) != 0 {
                    processExited = true
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            try require(processExited, "キャンセル後に ACP 子プロセス (pid=\(childPID)) が終了していません")
            let markerContent = (try? String(contentsOf: cancelMarkerURL, encoding: .utf8)) ?? ""
            try require(
                markerContent == "cancelled",
                "キャンセル時に session/cancel 通知がエージェントへ届いていません"
            )

            // 8. 150KB 超の長文で分割・統合フォールバックが動作すること
            let longRecordURL = tempDir.appendingPathComponent("long-record.jsonl")
            let longConfig = ACPSummaryConfiguration(
                command: "python3",
                arguments: [
                    fakeAgentPath,
                    "--mode", "record-prompts",
                    "--record-file", longRecordURL.path,
                ]
            )
            let paragraph = "参加者A: プロジェクトの進捗と来月のリリース計画について詳細に議論しました。課題一覧と担当者ごとの対応状況を確認しています。\n"
            var longTranscript = ""
            while longTranscript.utf8.count <= ACPSummaryService.defaultMaximumSinglePromptUTF8Bytes + 40_000 {
                longTranscript += paragraph
            }
            let longResult = try await service.summarize(
                transcript: longTranscript,
                configuration: longConfig,
                workingDirectory: tempDir
            )
            try require(
                longResult.title == "長時間会議の定例報告" && !longResult.body.isEmpty,
                "長文分割後の最終要約が不正です: \(longResult)"
            )
            let longRecords = try String(contentsOf: longRecordURL, encoding: .utf8)
                .split(separator: "\n")
                .map(String.init)
            try require(
                longRecords.count >= 3,
                "150KB 超の長文で分割要約が実行されていません (count=\(longRecords.count))"
            )
            let hasPartial = longRecords.contains { $0.contains("\"stage\": \"partial\"") }
            let hasFinal = longRecords.contains { $0.contains("\"stage\": \"final\"") }
            try require(
                hasPartial && hasFinal,
                "部分要約と最終要約の両方が実行されていません: \(longRecords)"
            )

            // 9. RecordingPipeline 経由の ACP 要約 E2E 検証
            let pipelineOutputDir = tempDir.appendingPathComponent("pipeline-out", isDirectory: true)
            try fileManager.createDirectory(at: pipelineOutputDir, withIntermediateDirectories: true)
            let dummyRecordingURL = pipelineOutputDir.appendingPathComponent("recording_acp.mp4")
            try Data("dummy".utf8).write(to: dummyRecordingURL)
            let pipelineJobID = UUID()
            defer {
                if let workDir = try? PipelineWorkspace.workDirectory(for: pipelineJobID) {
                    try? fileManager.removeItem(at: workDir)
                }
            }
            let pipeline = RecordingPipeline(
                transcription: FixedACPTestTranscriptionService(),
                summary: SummaryService()
            )
            let pipelineResult = try await pipeline.processRecording(
                request: PipelineRequest(
                    id: pipelineJobID,
                    fileURL: dummyRecordingURL,
                    outputDirectoryURL: pipelineOutputDir,
                    recordingDate: Date(timeIntervalSince1970: 1_793_235_600),
                    whisperModelID: "unused",
                    summaryModelID: "",
                    skipsSummary: false,
                    summaryTarget: .acp(normalConfig)
                )
            ) { _ in }
            try require(
                pipelineResult.meetingTitle == "リリース計画の定例" && pipelineResult.summaryURL != nil,
                "RecordingPipeline 経由の ACP 要約が失敗しました"
            )

            print("PASS: ACP summary (connect, stream, thought filter, permission/fs reject, errors, cancel, >150KB chunking, pipeline)")
        } catch {
            fputs("FAIL: \(error.localizedDescription)\n", stderr)
            Foundation.exit(1)
        }
    }

    private static func expectJapaneseError(
        label: String,
        operation: () async throws -> SummarizeResult
    ) async throws {
        do {
            _ = try await operation()
            throw CheckError.failed("\(label): エラーになるはずが成功しました")
        } catch let error as ACPSummaryError {
            let description = error.localizedDescription
            let hasJapanese = description.unicodeScalars.contains { scalar in
                (0x3040...0x30FF).contains(scalar.value) || (0x4E00...0x9FFF).contains(scalar.value)
            }
            try require(
                !description.isEmpty && hasJapanese,
                "\(label): 日本語のエラー文ではありません: \(description)"
            )
        } catch {
            throw CheckError.failed("\(label): 想定外のエラー型です: \(error)")
        }
    }

    private static func require(
        _ condition: @autoclosure () -> Bool,
        _ message: String
    ) throws {
        guard condition() else {
            throw CheckError.failed(message)
        }
    }

    private enum CheckError: LocalizedError {
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .failed(let message):
                message
            }
        }
    }
}

private struct FixedACPTestTranscriptionService: TranscriptionServiceProtocol {
    func transcribe(
        audioOrVideoURL: URL,
        modelID: String,
        workingDirectory: URL?
    ) async throws -> String {
        "参加者A: 来週のリリースに向けて検証スケジュールを確認しました。"
    }
}
