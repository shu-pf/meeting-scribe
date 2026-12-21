import Darwin
import Foundation

/// ACP（stdio JSON-RPC 2.0）経由の要約処理・権限拒否・キャンセル・タイムアウト・
/// プロセスグループ回収・PATH 解決・長文収束・プライバシー保護を確認する。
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

            // 1. プリセット定義・引数パース・resolvedSummaryTarget の検証
            try require(
                ACPAgentPreset.claudeCode.defaultCommand == "npx"
                    && ACPAgentPreset.claudeCode.defaultArguments == ["-y", "@agentclientprotocol/claude-agent-acp"],
                "Claude Code プリセットが現行公式パッケージではありません"
            )
            try require(
                ACPAgentPreset.codex.defaultCommand == "npx"
                    && ACPAgentPreset.codex.defaultArguments == ["-y", "@agentclientprotocol/codex-acp"],
                "Codex プリセットが現行公式パッケージではありません"
            )
            try require(
                ACPAgentPreset.geminiCLI.defaultCommand == "gemini"
                    && ACPAgentPreset.geminiCLI.defaultArguments == ["--acp"],
                "Gemini CLI プリセットが --acp ではありません"
            )
            try require(
                ACPAgentPreset.openCode.defaultCommand == "opencode"
                    && ACPAgentPreset.openCode.defaultArguments == ["acp"],
                "OpenCode プリセットが opencode acp ではありません"
            )

            let parsedArgs = ACPSummaryConfiguration.parseArguments("-y \"@agentclientprotocol/claude-agent-acp\" '--flag=with space'")
            try require(
                parsedArgs == ["-y", "@agentclientprotocol/claude-agent-acp", "--flag=with space"],
                "引数パースが想定と違います: \(parsedArgs)"
            )
            try require(
                ACPAgentPreset.matching(command: "opencode", arguments: ["acp"]) == .openCode,
                "OpenCode プリセットの逆引きに失敗しました"
            )
            try require(
                ACPAgentPreset.matching(command: "custom-agent", arguments: ["--acp"]) == .custom,
                "カスタムコマンド判定に失敗しました"
            )

            let legacyJob = PersistedPipelineJob(
                id: UUID(),
                createdAt: Date(),
                recordingDate: Date(),
                recordingPath: "/tmp/a.mp4",
                outputDirectoryPath: "/tmp",
                outputDirectoryBookmark: nil,
                whisperModelID: "large-v3-turbo",
                summaryModelID: "gemma4:12b",
                state: .waiting,
                stateUpdatedAt: nil,
                detail: nil,
                skipsSummary: nil
            )
            try require(
                legacyJob.resolvedSummaryTarget == .ollama(modelID: "gemma4:12b"),
                "旧ジョブの resolvedSummaryTarget が Ollama になりませんでした"
            )
            let acpSnapshotJob = PersistedPipelineJob(
                id: UUID(),
                createdAt: Date(),
                recordingDate: Date(),
                recordingPath: "/tmp/b.mp4",
                outputDirectoryPath: "/tmp",
                outputDirectoryBookmark: nil,
                whisperModelID: "large-v3-turbo",
                summaryModelID: "",
                state: .waiting,
                stateUpdatedAt: nil,
                detail: nil,
                skipsSummary: false,
                summaryProvider: SummaryProvider.acp.rawValue,
                acpCommand: "npx",
                acpArguments: ["-y", "@agentclientprotocol/claude-agent-acp"],
                acpModelID: "claude-sonnet-4-5"
            )
            try require(
                acpSnapshotJob.resolvedSummaryTarget == .acp(
                    ACPSummaryConfiguration(
                        command: "npx",
                        arguments: ["-y", "@agentclientprotocol/claude-agent-acp"],
                        modelID: "claude-sonnet-4-5"
                    )
                ),
                "ACP ジョブの resolvedSummaryTarget が一致しません"
            )

            // 2. 診断ログ用エラー文に raw stderr / raw message / raw command が漏れないこと
            let leakyErrors: [(ACPSummaryError, [String])] = [
                (.executableNotFound("/Users/alice/secret-bin"), ["alice", "secret-bin"]),
                (.processLaunchFailed("/Users/alice/private-cmd failed"), ["alice", "private-cmd"]),
                (.rpcError(code: -32000, message: "Bearer secret-token-123"), ["Bearer", "secret-token-123"]),
                (.processExitedUnexpectedly(exitCode: 42, stderr: "API_KEY=topsecret-value"), ["API_KEY", "topsecret-value"]),
            ]
            for (err, forbiddenTokens) in leakyErrors {
                let diag = err.diagnosticDescription
                for token in forbiddenTokens {
                    try require(
                        !diag.contains(token),
                        "diagnosticDescription に機微情報 \"\(token)\" が含まれました: \(diag)"
                    )
                }
            }

            // 3. ACPExecutableResolver のセンチネル抽出・fish 引数・>64KB ノイズ出力耐性
            let noisyOutput = "Welcome banner!\nPATH=/wrong/path\n"
                + ACPExecutableResolver.sentinelStart
                + "/opt/homebrew/bin:/usr/local/bin:/usr/bin"
                + ACPExecutableResolver.sentinelEnd
                + "\nTrailing profile noise\n"
            try require(
                ACPExecutableResolver.parseSentinelPATH(from: noisyOutput) == "/opt/homebrew/bin:/usr/local/bin:/usr/bin",
                "センチネル付き PATH 抽出に失敗しました"
            )
            let fishArgs = ACPExecutableResolver.probeArguments(forShellPath: "/opt/homebrew/bin/fish")
            try require(
                fishArgs.joined(separator: " ").contains("string join : $PATH"),
                "fish 用プローブ引数が正しくありません: \(fishArgs)"
            )
            let noisyShellURL = tempDir.appendingPathComponent("noisy-shell.sh")
            let noisyShellScript = """
            #!/bin/sh
            # 70KB 超のプロファイル出力を出してもパイプ詰まりしないことを検証する
            python3 -c 'import sys; sys.stdout.write("NOISE\\n" * 15000); sys.stdout.flush()'
            printf '%s/custom/probe/bin:/usr/bin%s' '\(ACPExecutableResolver.sentinelStart)' '\(ACPExecutableResolver.sentinelEnd)'
            echo "trailing noise"
            """
            try noisyShellScript.write(to: noisyShellURL, atomically: true, encoding: .utf8)
            try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: noisyShellURL.path)
            let probedPATH = await ACPExecutableResolver.runLoginShellPATHProbe(
                environment: ProcessInfo.processInfo.environment,
                shellOverride: noisyShellURL.path,
                timeout: .seconds(5)
            )
            try require(
                probedPATH == "/custom/probe/bin:/usr/bin",
                "ノイズ出力付きシェルプローブが失敗しました: \(String(describing: probedPATH))"
            )

            // シェル終了後もバックグラウンド子プロセスが stdout を握り続けてもハングせず回収すること
            let bgChildPIDURL = tempDir.appendingPathComponent("probe-bg-pid.txt")
            let leakyShellURL = tempDir.appendingPathComponent("leaky-shell.sh")
            let leakyShellScript = """
            #!/bin/sh
            sleep 60 &
            echo $! > '\(bgChildPIDURL.path)'
            printf '%s/bg/probe/bin:/usr/bin%s' '\(ACPExecutableResolver.sentinelStart)' '\(ACPExecutableResolver.sentinelEnd)'
            exit 0
            """
            try leakyShellScript.write(to: leakyShellURL, atomically: true, encoding: .utf8)
            try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: leakyShellURL.path)
            let leakyStart = Date()
            let leakyPATH = await ACPExecutableResolver.runLoginShellPATHProbe(
                environment: ProcessInfo.processInfo.environment,
                shellOverride: leakyShellURL.path,
                timeout: .seconds(5)
            )
            try require(
                leakyPATH == "/bg/probe/bin:/usr/bin",
                "バックグラウンド子プロセス付きシェルプローブが失敗しました: \(String(describing: leakyPATH))"
            )
            try require(
                Date().timeIntervalSince(leakyStart) < 3.0,
                "バックグラウンド子プロセス保持時にシェルプローブが遅延しました"
            )
            if let bgPID = readPID(from: bgChildPIDURL) {
                try require(!isProcessAlive(bgPID), "シェルプローブのバックグラウンド子プロセス (pid=\(bgPID)) が残っています")
            }

            // 4. 接続テスト（正常系）
            let normalConfig = ACPSummaryConfiguration(
                command: "python3",
                arguments: [fakeAgentPath, "--mode", "normal"]
            )
            let connection = try await service.testConnection(configuration: normalConfig)
            try require(
                connection.agentName == "FakeACPAgent" && connection.agentVersion == "1.2.3",
                "接続テスト結果が想定と違います: \(connection)"
            )

            // 5. testConnection タイムアウト（CancellationError ではなく connectionTimedOut + 子/孫プロセス終了）
            let timeoutPIDURL = tempDir.appendingPathComponent("timeout-pid.txt")
            let timeoutGrandchildPIDURL = tempDir.appendingPathComponent("timeout-grandchild-pid.txt")
            let hangConfig = ACPSummaryConfiguration(
                command: "python3",
                arguments: [
                    fakeAgentPath,
                    "--mode", "hang-init",
                    "--pid-file", timeoutPIDURL.path,
                    "--grandchild-pid-file", timeoutGrandchildPIDURL.path,
                ]
            )
            do {
                _ = try await service.testConnection(configuration: hangConfig, timeout: .milliseconds(350))
                throw CheckError.failed("タイムアウトすべき testConnection が成功しました")
            } catch let error as ACPSummaryError {
                try require(
                    error == .connectionTimedOut,
                    "タイムアウト時のエラーが connectionTimedOut ではありません: \(error)"
                )
            }
            if let childPID = readPID(from: timeoutPIDURL) {
                try require(!isProcessAlive(childPID), "testConnection タイムアウト後に子プロセス (pid=\(childPID)) が残っています")
            }
            if let grandPID = readPID(from: timeoutGrandchildPIDURL) {
                try require(!isProcessAlive(grandPID), "testConnection タイムアウト後に孫プロセス (pid=\(grandPID)) が残っています")
            }

            // 6. testConnection 親タスクキャンセル（即終了・リークなし）
            let cancelConnPIDURL = tempDir.appendingPathComponent("cancel-conn-pid.txt")
            let cancelConnGrandPIDURL = tempDir.appendingPathComponent("cancel-conn-grand-pid.txt")
            let cancelConnConfig = ACPSummaryConfiguration(
                command: "python3",
                arguments: [
                    fakeAgentPath,
                    "--mode", "hang-init",
                    "--pid-file", cancelConnPIDURL.path,
                    "--grandchild-pid-file", cancelConnGrandPIDURL.path,
                ]
            )
            let connTask = Task {
                try await service.testConnection(configuration: cancelConnConfig, timeout: .seconds(30))
            }
            let connChildPID = try await waitForPIDFile(cancelConnPIDURL, label: "testConnection 子プロセス")
            let connGrandPID = try await waitForPIDFile(cancelConnGrandPIDURL, label: "testConnection 孫プロセス")
            let cancelStarted = Date()
            connTask.cancel()
            do {
                _ = try await connTask.value
                throw CheckError.failed("キャンセルした testConnection が成功しました")
            } catch is CancellationError {
                // 期待どおり
            }
            try require(
                Date().timeIntervalSince(cancelStarted) < 5.0,
                "親タスクキャンセル後の testConnection 終了が遅すぎます"
            )
            try require(!isProcessAlive(connChildPID), "testConnection キャンセル後に子プロセスが終了していません")
            try require(!isProcessAlive(connGrandPID), "testConnection キャンセル後に孫プロセスが終了していません")

            // 7. 正常系（複数 agent_message_chunk 結合・タイトル/本文パース・思考チャンク除外）
            let normalResult = try await service.summarize(
                transcript: "参加者A: 来週のリリースに向けて検証スケジュールを確認しました。",
                configuration: normalConfig,
                workingDirectory: tempDir
            )
            try require(normalResult.title == "リリース計画の定例", "タイトルが想定と違います: \(normalResult.title)")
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

            // 8. モデル指定（session/set_model・configOptions 経由の session/set_config_option・-32601 フォールバック・-32002 エラー）
            let modelRecordURL = tempDir.appendingPathComponent("model-record.jsonl")
            let modelConfig = ACPSummaryConfiguration(
                command: "python3",
                arguments: [fakeAgentPath, "--mode", "normal", "--record-file", modelRecordURL.path],
                modelID: "claude-sonnet-4-5"
            )
            _ = try await service.summarize(transcript: "テスト", configuration: modelConfig, workingDirectory: tempDir)
            let modelRecordText = try String(contentsOf: modelRecordURL, encoding: .utf8)
            try require(modelRecordText.contains("claude-sonnet-4-5"), "モデル指定が送信されていません")

            let configOptRecordURL = tempDir.appendingPathComponent("config-opt-record.jsonl")
            let configOptConfig = ACPSummaryConfiguration(
                command: "python3",
                arguments: [fakeAgentPath, "--mode", "config-options", "--record-file", configOptRecordURL.path],
                modelID: "anthropic/claude-sonnet-5"
            )
            _ = try await service.summarize(transcript: "テスト", configuration: configOptConfig, workingDirectory: tempDir)
            let configOptText = try String(contentsOf: configOptRecordURL, encoding: .utf8)
            try require(
                configOptText.contains("session/set_config_option") && configOptText.contains("anthropic/claude-sonnet-5"),
                "configOptions 広告時に session/set_config_option が呼ばれていません: \(configOptText)"
            )

            let unsupportedModelConfig = ACPSummaryConfiguration(
                command: "python3",
                arguments: [fakeAgentPath, "--mode", "model-unsupported"],
                modelID: "some-model"
            )
            let fallbackResult = try await service.summarize(transcript: "テスト", configuration: unsupportedModelConfig, workingDirectory: tempDir)
            try require(!fallbackResult.title.isEmpty, "-32601 未対応時のフォールバックに失敗しました")

            do {
                _ = try await service.summarize(
                    transcript: "テスト",
                    configuration: ACPSummaryConfiguration(
                        command: "python3",
                        arguments: [fakeAgentPath, "--mode", "invalid-model"],
                        modelID: "nonexistent-model"
                    )
                )
                throw CheckError.failed("-32002 不正モデルエラーが握りつぶされました")
            } catch ACPSummaryError.rpcError(let code, _) {
                try require(code == -32002, "期待したエラーコード -32002 と異なります: \(code)")
            }

            // 9. session/request_permission (reject_once / reject_always) & fs/*・terminal/* -32601 応答
            let permissionConfig = ACPSummaryConfiguration(
                command: "python3",
                arguments: [fakeAgentPath, "--mode", "permission-and-fs"]
            )
            let permissionResult = try await service.summarize(
                transcript: "権限要求とファイル要求のテストです。",
                configuration: permissionConfig,
                workingDirectory: tempDir
            )
            try require(permissionResult.title == "リリース計画の定例", "reject_once 拒否後に要約完了できませんでした")

            let rejectAlwaysConfig = ACPSummaryConfiguration(
                command: "python3",
                arguments: [fakeAgentPath, "--mode", "permission-reject-always"]
            )
            let rejectAlwaysResult = try await service.summarize(
                transcript: "reject_always のみの権限要求テストです。",
                configuration: rejectAlwaysConfig,
                workingDirectory: tempDir
            )
            try require(rejectAlwaysResult.title == "リリース計画の定例", "reject_always 拒否後に要約完了できませんでした")

            // 10. Task.isCancelled == false なのに stopReason == "cancelled" なら途中テキストを採用せずエラー
            do {
                _ = try await service.summarize(
                    transcript: "テスト",
                    configuration: ACPSummaryConfiguration(
                        command: "python3",
                        arguments: [fakeAgentPath, "--mode", "unexpected-cancel"]
                    )
                )
                throw CheckError.failed("stopReason == cancelled が正常要約として採用されてしまいました")
            } catch ACPSummaryError.generationCancelledByAgent {
                // 期待どおり
            }

            // 11. initialize 直後 EOF（pendingRequests 空の EOF 後の sendRequest がデッドロックしないこと）
            try await expectJapaneseError(label: "initialize 直後 EOF") {
                try await service.summarize(
                    transcript: "テスト",
                    configuration: ACPSummaryConfiguration(
                        command: "python3",
                        arguments: [fakeAgentPath, "--mode", "eof-after-init"]
                    )
                )
            }

            // 12. 異常系が日本語の分かりやすいエラー文になること
            try await expectJapaneseError(label: "空応答") {
                try await service.summarize(
                    transcript: "テスト",
                    configuration: ACPSummaryConfiguration(command: "python3", arguments: [fakeAgentPath, "--mode", "empty"])
                )
            }
            try await expectJapaneseError(label: "プロセス異常終了") {
                try await service.summarize(
                    transcript: "テスト",
                    configuration: ACPSummaryConfiguration(command: "python3", arguments: [fakeAgentPath, "--mode", "crash"])
                )
            }
            try await expectJapaneseError(label: "コマンド不在") {
                try await service.summarize(
                    transcript: "テスト",
                    configuration: ACPSummaryConfiguration(command: "meeting-scribe-nonexistent-acp-command-xyz")
                )
            }
            try await expectJapaneseError(label: "JSON-RPC エラー") {
                try await service.summarize(
                    transcript: "テスト",
                    configuration: ACPSummaryConfiguration(command: "python3", arguments: [fakeAgentPath, "--mode", "rpc-error"])
                )
            }

            // 13. start() 前キャンセル（子プロセスが一切起動されないこと）
            let preCancelPIDURL = tempDir.appendingPathComponent("pre-cancel-pid.txt")
            let preCancelTask = Task {
                try await Task.sleep(for: .milliseconds(50))
                return try await service.summarize(
                    transcript: "事前キャンセル検証",
                    configuration: ACPSummaryConfiguration(
                        command: "python3",
                        arguments: [fakeAgentPath, "--mode", "slow-cancel", "--pid-file", preCancelPIDURL.path]
                    ),
                    workingDirectory: tempDir
                )
            }
            preCancelTask.cancel()
            do {
                _ = try await preCancelTask.value
                throw CheckError.failed("事前キャンセルしたタスクが成功しました")
            } catch is CancellationError {
                // 期待どおり
            }
            try require(
                !fileManager.fileExists(atPath: preCancelPIDURL.path),
                "start() 前キャンセルなのに子プロセスが起動されました"
            )

            // 14. キャンセル時に session/cancel 送信＋戻った時点で子プロセス・孫プロセス両方終了済みであること
            let cancelMarkerURL = tempDir.appendingPathComponent("cancel-marker.txt")
            let cancelPIDURL = tempDir.appendingPathComponent("cancel-pid.txt")
            let cancelGrandPIDURL = tempDir.appendingPathComponent("cancel-grand-pid.txt")
            let slowConfig = ACPSummaryConfiguration(
                command: "python3",
                arguments: [
                    fakeAgentPath,
                    "--mode", "slow-cancel",
                    "--cancel-marker", cancelMarkerURL.path,
                    "--pid-file", cancelPIDURL.path,
                    "--grandchild-pid-file", cancelGrandPIDURL.path,
                ]
            )
            let cancelTask = Task {
                try await service.summarize(
                    transcript: "キャンセル検証用の文字起こしです。",
                    configuration: slowConfig,
                    workingDirectory: tempDir
                )
            }
            let childPID = try await waitForPIDFile(cancelPIDURL, label: "キャンセル検証子プロセス")
            let grandPID = try await waitForPIDFile(cancelGrandPIDURL, label: "キャンセル検証孫プロセス")
            try await Task.sleep(for: .milliseconds(250))
            cancelTask.cancel()
            do {
                _ = try await cancelTask.value
                throw CheckError.failed("キャンセルしたタスクが成功してしまいました")
            } catch is CancellationError {
                // 期待どおり
            }
            // shutdown 同期化により、戻った直後に子・孫ともに終了済みであることを確認する。
            try require(!isProcessAlive(childPID), "キャンセル完了時点で ACP 子プロセス (pid=\(childPID)) がまだ生存しています")
            try require(!isProcessAlive(grandPID), "キャンセル完了時点で ACP 孫プロセス (pid=\(grandPID)) がまだ生存しています")
            let markerContent = (try? String(contentsOf: cancelMarkerURL, encoding: .utf8)) ?? ""
            try require(markerContent == "cancelled", "キャンセル時に session/cancel 通知が届いていません")

            // 15. 残留プロセス掃除（shebang スクリプト + 孫プロセス + PID 再利用保護）
            let shebangURL = tempDir.appendingPathComponent("stale_shebang_agent.py")
            let staleGrandPIDURL = tempDir.appendingPathComponent("stale-grand-pid.txt")
            let shebangSource = """
            #!/usr/bin/env python3
            import os, subprocess, sys, time
            os.setpgrp()
            grand = subprocess.Popen(["sleep", "60"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            with open(sys.argv[1], "w", encoding="utf-8") as f:
                f.write(str(grand.pid))
            time.sleep(60)
            """
            try shebangSource.write(to: shebangURL, atomically: true, encoding: .utf8)
            try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shebangURL.path)

            let staleProc = Process()
            staleProc.executableURL = shebangURL
            staleProc.arguments = [staleGrandPIDURL.path]
            try staleProc.run()
            let staleLeaderPID = staleProc.processIdentifier
            let staleGrandPID = try await waitForPIDFile(staleGrandPIDURL, label: "残留検証孫プロセス")
            var bsdInfo = proc_bsdinfo()
            let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
            try require(
                proc_pidinfo(staleLeaderPID, PROC_PIDTBSDINFO, 0, &bsdInfo, infoSize) == infoSize,
                "残留プロセスの proc_bsdinfo 取得に失敗しました"
            )
            let stalePIDFileURL = tempDir.appendingPathComponent("stale.pid")
            let staleMetadata = ACPProcessMetadata(
                pid: staleLeaderPID,
                pgid: staleLeaderPID,
                startSeconds: bsdInfo.pbi_start_tvsec,
                startMicroseconds: bsdInfo.pbi_start_tvusec,
                actualExecutablePath: "/usr/bin/env",
                postInitExecutablePath: nil
            )
            try JSONEncoder().encode(staleMetadata).write(to: stalePIDFileURL, options: .atomic)
            await ACPSummaryService.terminateStaleACPProcess(identifierURL: stalePIDFileURL)
            // 親プロセスが reap するのを少し待つ
            staleProc.waitUntilExit()
            try require(!isProcessAlive(staleLeaderPID), "shebang 残留リーダープロセスが停止されませんでした")
            try require(!isProcessAlive(staleGrandPID), "shebang 残留孫プロセスが停止されませんでした")
            try require(!fileManager.fileExists(atPath: stalePIDFileURL.path), "残留 PID ファイルが削除されませんでした")

            // PID 再利用保護: 自分の PID に誤った開始時刻を書いた場合は停止しないこと
            let wrongStartPIDFile = tempDir.appendingPathComponent("wrong-start.pid")
            let wrongMeta = ACPProcessMetadata(
                pid: getpid(),
                pgid: getpgrp(),
                startSeconds: 1,
                startMicroseconds: 1,
                actualExecutablePath: nil,
                postInitExecutablePath: nil
            )
            try JSONEncoder().encode(wrongMeta).write(to: wrongStartPIDFile, options: .atomic)
            await ACPSummaryService.terminateStaleACPProcess(identifierURL: wrongStartPIDFile)

            // 16. 150KB 超の長文で分割・統合フォールバックが動作すること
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
            try require(longRecords.count >= 3, "150KB 超の長文で分割要約が実行されていません (count=\(longRecords.count))")
            try require(
                longRecords.contains { $0.contains("\"stage\": \"partial\"") }
                    && longRecords.contains { $0.contains("\"stage\": \"final\"") },
                "部分要約と最終要約の両方が実行されていません: \(longRecords)"
            )

            // 17. consolidate 非収束防止（極端に冗長な部分要約でも有限回で終了すること）
            let smallBudgetService = ACPSummaryService(maximumSinglePromptUTF8Bytes: 1_024)
            let verboseRecordURL = tempDir.appendingPathComponent("verbose-record.jsonl")
            let verboseConfig = ACPSummaryConfiguration(
                command: "python3",
                arguments: [fakeAgentPath, "--mode", "verbose-partial", "--record-file", verboseRecordURL.path]
            )
            let verboseResult = try await smallBudgetService.summarize(
                transcript: String(repeating: "長い議論が続いています。\n", count: 80),
                configuration: verboseConfig,
                workingDirectory: tempDir
            )
            try require(verboseResult.title == "収束確認の会議", "冗長部分要約の収束保護に失敗しました")

            // 18. RecordingPipeline 経由の ACP 要約 E2E 検証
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

            print("PASS: ACP summary (presets, resolver, connect/timeout/cancel, stream, thought filter, permission reject_once/reject_always, unexpected-cancel, configOptions/-32002, EOF guard, errors, pre-cancel, process-group cancel/stale cleanup, >150KB chunking/convergence, pipeline)")
        } catch {
            fputs("FAIL: \(error.localizedDescription)\n", stderr)
            Foundation.exit(1)
        }
    }

    private static func readPID(from url: URL) -> Int32? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func waitForPIDFile(_ url: URL, label: String) async throws -> Int32 {
        for _ in 0..<80 {
            if let pid = readPID(from: url), pid > 1 {
                return pid
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw CheckError.failed("\(label) が起動しませんでした")
    }

    private static func isProcessAlive(_ pid: Int32) -> Bool {
        if Darwin.kill(pid, 0) == 0 {
            return true
        }
        return errno == EPERM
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
