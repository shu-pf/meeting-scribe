// 要約オン/オフ設定（skipsSummary / 「要約を作成する」）の全経路を検証する。
// - UserDefaults 後方互換と SettingsViewModel の肯定トグル・並行 load 保護
// - SettingsService -> MenuBarViewModel の即時同期（再起動なし）
// - 録画中の設定変更（手動停止 / 予期しない停止 / オフ→オン）
// - 失敗ジョブ再実行時の最新設定反映
// - 起動時リカバリ（オフ時は要約しない、オフ開始ジョブはオン切替後も要約しない）
// - 録画履歴からの明示的な resummarize は要約オフ設定でも実行可能
// 実行: ./scripts/run_checks.sh summary_toggle_paths

import Foundation

private func fail(_ message: String) -> Never {
    fputs("FAIL: \(message)\n", stderr)
    exit(1)
}

private func assertEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
    guard actual == expected else {
        fail("\(label): expected \(expected), got \(actual)")
    }
}

private func assertTrue(_ condition: @autoclosure () -> Bool, _ label: String) {
    guard condition() else {
        fail("assertion failed: \(label)")
    }
}

private func waitUntil(
    timeoutSeconds: TimeInterval = 5.0,
    _ predicate: @MainActor () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while Date() < deadline {
        if predicate() {
            return true
        }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return predicate()
}

private actor CountingSummaryService: SummaryServiceProtocol {
    var callCount = 0
    var shouldFail = false

    func setShouldFail(_ value: Bool) {
        shouldFail = value
    }

    func reset() {
        callCount = 0
        shouldFail = false
    }

    func summarize(transcript: String, modelID: String) async throws -> SummarizeResult {
        callCount += 1
        if shouldFail {
            throw SummaryError.ollamaUnreachable
        }
        return SummarizeResult(title: "テスト会議", body: "テスト要約本文です。")
    }

    func summarize(
        transcript: String,
        target: SummaryTarget,
        workingDirectory: URL?
    ) async throws -> SummarizeResult {
        callCount += 1
        if shouldFail {
            throw SummaryError.ollamaUnreachable
        }
        return SummarizeResult(title: "テスト会議", body: "テスト要約本文です。")
    }

    func fetchAvailableModelIDs() async throws -> [String] {
        ["gemma4:12b"]
    }

    func pullModel(
        modelID: String,
        progressHandler: @Sendable @escaping (OllamaModelPullProgress) -> Void
    ) async throws {}
}

private struct FixedTranscriptionService: TranscriptionServiceProtocol {
    func transcribe(
        audioOrVideoURL: URL,
        modelID: String,
        workingDirectory: URL?
    ) async throws -> String {
        "参加者A: 要約オフ設定の動作確認を行いました。"
    }
}

private final class StubWhisperModelStore: WhisperModelStoreProtocol {
    let downloadableModelIDs: [String] = ["large-v3-turbo"]
    private let dummyURL: URL

    init(dummyURL: URL) {
        self.dummyURL = dummyURL
    }

    func modelsDirectoryURL() throws -> URL { dummyURL.deletingLastPathComponent() }
    func downloadedModelIDs() async -> [String] { ["large-v3-turbo"] }
    func downloadURL(forModelID modelID: String) -> URL? { nil }
    func localFileURL(forModelID modelID: String) async -> URL? {
        modelID == "large-v3-turbo" ? dummyURL : nil
    }
}

private actor FakeRecordingService: RecordingServiceProtocol {
    private var currentOutputURL: URL?
    private var unexpectedStopHandler: (@Sendable (Result<URL, Error>) -> Void)?
    private var recording = false

    var isRecording: Bool { recording }

    func startRecording(
        displayID: UInt32?,
        windowID: UInt32?,
        outputURL: URL,
        includeMicrophone: Bool,
        onStreamStoppedUnexpectedly: (@Sendable (Result<URL, Error>) -> Void)?,
        onMaximumDurationReached: (@Sendable () -> Void)?
    ) async throws {
        try Data("fake mp4".utf8).write(to: outputURL)
        currentOutputURL = outputURL
        unexpectedStopHandler = onStreamStoppedUnexpectedly
        recording = true
    }

    func stopRecording() async throws -> URL {
        guard recording, let url = currentOutputURL else {
            throw RecordingError.notRecording
        }
        recording = false
        currentOutputURL = nil
        unexpectedStopHandler = nil
        return url
    }

    func simulateUnexpectedStop() throws {
        guard recording, let url = currentOutputURL, let handler = unexpectedStopHandler else {
            throw RecordingError.notRecording
        }
        recording = false
        currentOutputURL = nil
        unexpectedStopHandler = nil
        handler(.success(url))
    }
}

@main
struct SummaryTogglePathsCheck {
    @MainActor
    static func main() async {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory
            .appendingPathComponent("MeetingScribe-summary-toggle-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "com.shu-pf.MeetingScribe.test.summary-toggle.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            fail("Failed to create isolated UserDefaults suite")
        }
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? fm.removeItem(at: tempRoot)
        }

        do {
            try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
            let whisperDummy = tempRoot.appendingPathComponent("ggml-large-v3-turbo.bin")
            try Data("whisper".utf8).write(to: whisperDummy)
            let whisperStore = StubWhisperModelStore(dummyURL: whisperDummy)

            await testSettingsViewModelAndBackwardCompatibility(
                defaults: defaults,
                whisperStore: whisperStore
            )
            await testImmediateSyncToMenuBar(
                tempRoot: tempRoot,
                defaults: defaults,
                whisperStore: whisperStore
            )
            try await testToggleOffDuringRecordingManualStop(
                tempRoot: tempRoot,
                defaults: defaults,
                whisperStore: whisperStore
            )
            try await testToggleOffDuringRecordingUnexpectedStop(
                tempRoot: tempRoot,
                defaults: defaults,
                whisperStore: whisperStore
            )
            try await testToggleOnDuringRecording(
                tempRoot: tempRoot,
                defaults: defaults,
                whisperStore: whisperStore
            )
            try await testRetryRespectsCurrentSummaryOff(
                tempRoot: tempRoot,
                defaults: defaults,
                whisperStore: whisperStore
            )
            try await testStartupRecoveryAndExplicitResummarize(
                tempRoot: tempRoot,
                defaults: defaults,
                whisperStore: whisperStore
            )

            print("PASS: summary_toggle_paths all passed")
        } catch {
            fail("Unexpected error: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func testSettingsViewModelAndBackwardCompatibility(
        defaults: UserDefaults,
        whisperStore: StubWhisperModelStore
    ) async {
        let center = NotificationCenter()
        let settings = SettingsService(defaults: defaults, notificationCenter: center)
        let summaryService = CountingSummaryService()
        let vm = SettingsViewModel(
            settings: settings,
            whisperModelStore: whisperStore,
            summaryService: summaryService,
            notificationCenter: center
        )

        // 1. 未設定（既存キー無し）は skipsSummary=false -> 「要約を作成する」ON
        await vm.load()
        assertEqual(vm.skipsSummary, false, "default skipsSummary")
        assertEqual(vm.isSummaryEnabled, true, "default isSummaryEnabled")

        // 2. 肯定トグルを OFF にすると即時に UI 反映され、UserDefaults の skipsSummary=true が保存される
        vm.updateSummaryEnabled(false)
        assertEqual(vm.isSummaryEnabled, false, "immediate UI isSummaryEnabled=false")
        assertEqual(vm.skipsSummary, true, "immediate UI skipsSummary=true")
        let persistedOff = await waitUntil { defaults.bool(forKey: "skipsSummary") == true }
        assertTrue(persistedOff, "UserDefaults skipsSummary persisted as true")

        // 3. 既存の skipsSummary=true を別 ViewModel で読み込んでも「要約を作成する」OFF として互換維持
        let vm2 = SettingsViewModel(
            settings: settings,
            whisperModelStore: whisperStore,
            summaryService: summaryService,
            notificationCenter: center
        )
        await vm2.load()
        assertEqual(vm2.skipsSummary, true, "loaded legacy skipsSummary=true")
        assertEqual(vm2.isSummaryEnabled, false, "loaded legacy isSummaryEnabled=false")

        // 4. 並行 load() が進行中でもユーザー操作を古い値で上書きしない
        await settings.setSkipsSummary(false)
        let loadTask = Task { await vm2.load() }
        vm2.updateSummaryEnabled(false)
        await loadTask.value
        assertEqual(vm2.isSummaryEnabled, false, "concurrent load did not clobber toggle")
        assertEqual(vm2.skipsSummary, true, "concurrent load did not clobber skipsSummary")
        let settled = await waitUntil { defaults.bool(forKey: "skipsSummary") == true }
        assertTrue(settled, "skipsSummary settled to true after concurrent load")
        print("  OK: SettingsViewModel positive toggle & backward compatibility")
    }

    @MainActor
    private static func testImmediateSyncToMenuBar(
        tempRoot: URL,
        defaults: UserDefaults,
        whisperStore: StubWhisperModelStore
    ) async {
        let center = NotificationCenter()
        let settings = SettingsService(defaults: defaults, notificationCenter: center)
        let outDir = tempRoot.appendingPathComponent("sync-out", isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        await settings.setOutputDirectory(outDir)
        await settings.setSelectedWhisperModelID("large-v3-turbo")
        await settings.setSummaryProvider(.ollama)
        await settings.setSelectedSummaryModelID(nil)
        await settings.setSkipsSummary(false)

        let summaryService = CountingSummaryService()
        let menuBarVM = MenuBarViewModel(
            recording: FakeRecordingService(),
            settings: settings,
            pipeline: RecordingPipeline(
                transcription: FixedTranscriptionService(),
                summary: summaryService
            ),
            whisperModelStore: whisperStore,
            pipelineJobStore: PipelineJobStore(
                baseDirectory: tempRoot.appendingPathComponent("sync-jobs", isDirectory: true)
            ),
            recordingHistoryStore: RecordingHistoryStore(
                baseDirectory: tempRoot.appendingPathComponent("sync-history", isDirectory: true)
            ),
            notificationCenter: center
        )
        await menuBarVM.refreshSettingsState()
        assertEqual(menuBarVM.skipsSummary, false, "initial menuBar skipsSummary")
        assertEqual(menuBarVM.canStartRecording, false, "cannot start without summary model when summary ON")

        // SettingsViewModel 側で要約をオフ -> 再起動・メニュー再読込なしで MenuBarViewModel が即時同期
        let settingsVM = SettingsViewModel(
            settings: settings,
            whisperModelStore: whisperStore,
            summaryService: summaryService,
            notificationCenter: center
        )
        await settingsVM.setSummaryEnabled(false)
        let syncedOff = await waitUntil {
            menuBarVM.skipsSummary == true && menuBarVM.canStartRecording == true
        }
        assertTrue(syncedOff, "MenuBarViewModel synced immediately to skipsSummary=true")

        // オンへ戻すと即座に録画不可へ戻る
        await settingsVM.setSummaryEnabled(true)
        let syncedOn = await waitUntil {
            menuBarVM.skipsSummary == false && menuBarVM.canStartRecording == false
        }
        assertTrue(syncedOn, "MenuBarViewModel synced immediately back to skipsSummary=false")
        print("  OK: Immediate settings sync to MenuBarViewModel")
    }

    @MainActor
    private static func testToggleOffDuringRecordingManualStop(
        tempRoot: URL,
        defaults: UserDefaults,
        whisperStore: StubWhisperModelStore
    ) async throws {
        let center = NotificationCenter()
        let settings = SettingsService(defaults: defaults, notificationCenter: center)
        let outDir = tempRoot.appendingPathComponent("manual-stop-out", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        await settings.setOutputDirectory(outDir)
        await settings.setSelectedWhisperModelID("large-v3-turbo")
        await settings.setSummaryProvider(.ollama)
        await settings.setSelectedSummaryModelID("gemma4:12b")
        await settings.setMicrophoneRecordingPreference(.neverInclude)
        await settings.setSkipsSummary(false)

        let fakeRecording = FakeRecordingService()
        let summaryService = CountingSummaryService()
        let menuBarVM = MenuBarViewModel(
            recording: fakeRecording,
            settings: settings,
            pipeline: RecordingPipeline(
                transcription: FixedTranscriptionService(),
                summary: summaryService
            ),
            whisperModelStore: whisperStore,
            pipelineJobStore: PipelineJobStore(
                baseDirectory: tempRoot.appendingPathComponent("manual-stop-jobs", isDirectory: true)
            ),
            recordingHistoryStore: RecordingHistoryStore(
                baseDirectory: tempRoot.appendingPathComponent("manual-stop-history", isDirectory: true)
            ),
            notificationCenter: center
        )

        menuBarVM.startRecording()
        let started = await waitUntil { menuBarVM.isRecording }
        assertTrue(started, "recording started")

        // 録画中に要約をオフへ変更
        await settings.setSkipsSummary(true)

        menuBarVM.stopRecording()
        let completed = await waitUntil {
            if let job = menuBarVM.pipelineJobs.first, case .completed = job.status {
                return true
            }
            return false
        }
        assertTrue(completed, "manual stop pipeline completed")
        assertEqual(await summaryService.callCount, 0, "summary NOT called when turned off during recording")
        let files = try FileManager.default.contentsOfDirectory(atPath: outDir.path)
        assertTrue(files.contains { $0.hasSuffix(".mp4") }, "mp4 saved")
        assertTrue(files.contains { $0.hasSuffix("_transcript.md") }, "transcript saved")
        assertTrue(!files.contains { $0.hasSuffix("_summary.md") }, "no summary file created")
        print("  OK: Toggle summary OFF during recording (manual stop)")
    }

    @MainActor
    private static func testToggleOffDuringRecordingUnexpectedStop(
        tempRoot: URL,
        defaults: UserDefaults,
        whisperStore: StubWhisperModelStore
    ) async throws {
        let center = NotificationCenter()
        let settings = SettingsService(defaults: defaults, notificationCenter: center)
        let outDir = tempRoot.appendingPathComponent("unexpected-stop-out", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        await settings.setOutputDirectory(outDir)
        await settings.setSelectedWhisperModelID("large-v3-turbo")
        await settings.setSummaryProvider(.acp)
        await settings.setACPCommand("/usr/bin/false")
        await settings.setACPArguments("")
        await settings.setMicrophoneRecordingPreference(.neverInclude)
        await settings.setSkipsSummary(false)

        let fakeRecording = FakeRecordingService()
        let summaryService = CountingSummaryService()
        let menuBarVM = MenuBarViewModel(
            recording: fakeRecording,
            settings: settings,
            pipeline: RecordingPipeline(
                transcription: FixedTranscriptionService(),
                summary: summaryService
            ),
            whisperModelStore: whisperStore,
            pipelineJobStore: PipelineJobStore(
                baseDirectory: tempRoot.appendingPathComponent("unexpected-stop-jobs", isDirectory: true)
            ),
            recordingHistoryStore: RecordingHistoryStore(
                baseDirectory: tempRoot.appendingPathComponent("unexpected-stop-history", isDirectory: true)
            ),
            notificationCenter: center
        )

        menuBarVM.startRecording()
        let started = await waitUntil { menuBarVM.isRecording }
        assertTrue(started, "ACP recording started")

        // 録画中に要約をオフへ変更し、予期しない停止（ウィンドウ閉鎖等）を発生させる
        await settings.setSkipsSummary(true)
        try await fakeRecording.simulateUnexpectedStop()

        let completed = await waitUntil {
            if let job = menuBarVM.pipelineJobs.first, case .completed = job.status {
                return true
            }
            return false
        }
        assertTrue(completed, "unexpected stop pipeline completed")
        assertEqual(await summaryService.callCount, 0, "ACP summary NOT called on unexpected stop")
        let files = try FileManager.default.contentsOfDirectory(atPath: outDir.path)
        assertTrue(!files.contains { $0.hasSuffix("_summary.md") }, "no summary file created on unexpected stop")
        print("  OK: Toggle summary OFF during recording (unexpected stop / ACP)")
    }

    @MainActor
    private static func testToggleOnDuringRecording(
        tempRoot: URL,
        defaults: UserDefaults,
        whisperStore: StubWhisperModelStore
    ) async throws {
        let center = NotificationCenter()
        let settings = SettingsService(defaults: defaults, notificationCenter: center)
        let outDir = tempRoot.appendingPathComponent("toggle-on-out", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        await settings.setOutputDirectory(outDir)
        await settings.setSelectedWhisperModelID("large-v3-turbo")
        await settings.setSummaryProvider(.ollama)
        await settings.setSelectedSummaryModelID("gemma4:12b")
        await settings.setMicrophoneRecordingPreference(.neverInclude)
        await settings.setSkipsSummary(true)

        let fakeRecording = FakeRecordingService()
        let summaryService = CountingSummaryService()
        let menuBarVM = MenuBarViewModel(
            recording: fakeRecording,
            settings: settings,
            pipeline: RecordingPipeline(
                transcription: FixedTranscriptionService(),
                summary: summaryService
            ),
            whisperModelStore: whisperStore,
            pipelineJobStore: PipelineJobStore(
                baseDirectory: tempRoot.appendingPathComponent("toggle-on-jobs", isDirectory: true)
            ),
            recordingHistoryStore: RecordingHistoryStore(
                baseDirectory: tempRoot.appendingPathComponent("toggle-on-history", isDirectory: true)
            ),
            notificationCenter: center
        )

        menuBarVM.startRecording()
        let started = await waitUntil { menuBarVM.isRecording }
        assertTrue(started, "recording started with summary OFF")

        // 録画中に要約をオンへ変更
        await settings.setSkipsSummary(false)
        menuBarVM.stopRecording()

        let completed = await waitUntil {
            if let job = menuBarVM.pipelineJobs.first, case .completed = job.status {
                return true
            }
            return false
        }
        assertTrue(completed, "toggle-on pipeline completed")
        assertEqual(await summaryService.callCount, 1, "summary called once after toggling ON during recording")
        let files = try FileManager.default.contentsOfDirectory(atPath: outDir.path)
        assertTrue(files.contains { $0.hasSuffix("_summary.md") }, "summary file created")
        print("  OK: Toggle summary ON during recording")
    }

    @MainActor
    private static func testRetryRespectsCurrentSummaryOff(
        tempRoot: URL,
        defaults: UserDefaults,
        whisperStore: StubWhisperModelStore
    ) async throws {
        let center = NotificationCenter()
        let settings = SettingsService(defaults: defaults, notificationCenter: center)
        let outDir = tempRoot.appendingPathComponent("retry-out", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        await settings.setOutputDirectory(outDir)
        await settings.setSelectedWhisperModelID("large-v3-turbo")
        await settings.setSummaryProvider(.ollama)
        await settings.setSelectedSummaryModelID("gemma4:12b")
        await settings.setMicrophoneRecordingPreference(.neverInclude)
        await settings.setSkipsSummary(false)

        let fakeRecording = FakeRecordingService()
        let summaryService = CountingSummaryService()
        await summaryService.setShouldFail(true)

        let menuBarVM = MenuBarViewModel(
            recording: fakeRecording,
            settings: settings,
            pipeline: RecordingPipeline(
                transcription: FixedTranscriptionService(),
                summary: summaryService
            ),
            whisperModelStore: whisperStore,
            pipelineJobStore: PipelineJobStore(
                baseDirectory: tempRoot.appendingPathComponent("retry-jobs", isDirectory: true)
            ),
            recordingHistoryStore: RecordingHistoryStore(
                baseDirectory: tempRoot.appendingPathComponent("retry-history", isDirectory: true)
            ),
            notificationCenter: center
        )

        menuBarVM.startRecording()
        let started = await waitUntil { menuBarVM.isRecording }
        assertTrue(started, "retry test recording started")
        menuBarVM.stopRecording()

        let failed = await waitUntil {
            if let job = menuBarVM.pipelineJobs.first, case .failed = job.status {
                return true
            }
            return false
        }
        assertTrue(failed, "job failed on summary error")
        assertEqual(await summaryService.callCount, 1, "summary attempted once before failure")
        guard let failedJobID = menuBarVM.pipelineJobs.first?.id else {
            fail("missing failed job ID")
        }

        // 要約をオフにしてから失敗ジョブを再実行
        await settings.setSkipsSummary(true)
        menuBarVM.retryPipelineJob(id: failedJobID)

        let recovered = await waitUntil {
            if let job = menuBarVM.pipelineJobs.first(where: { $0.id == failedJobID }),
               case .completed = job.status {
                return true
            }
            return false
        }
        assertTrue(recovered, "retried job completed without summary")
        assertEqual(await summaryService.callCount, 1, "summary NOT called again on retry when summary OFF")
        let files = try FileManager.default.contentsOfDirectory(atPath: outDir.path)
        assertTrue(!files.contains { $0.hasSuffix("_summary.md") }, "no summary file after skip retry")
        print("  OK: Retry failed job respects current summary OFF setting")
    }

    @MainActor
    private static func testStartupRecoveryAndExplicitResummarize(
        tempRoot: URL,
        defaults: UserDefaults,
        whisperStore: StubWhisperModelStore
    ) async throws {
        let center = NotificationCenter()
        let settings = SettingsService(defaults: defaults, notificationCenter: center)
        let outDirA = tempRoot.appendingPathComponent("recovery-a-out", isDirectory: true)
        let outDirB = tempRoot.appendingPathComponent("recovery-b-out", isDirectory: true)
        try FileManager.default.createDirectory(at: outDirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outDirB, withIntermediateDirectories: true)

        // Case 7a: 永続ジョブ skipsSummary=false & nil、起動時の現在設定 skipsSummary=true -> 要約しない
        let rec1 = outDirA.appendingPathComponent("rec1.mp4")
        let rec2 = outDirA.appendingPathComponent("rec2.mp4")
        try Data("r1".utf8).write(to: rec1)
        try Data("r2".utf8).write(to: rec2)

        let jobStoreA = PipelineJobStore(
            baseDirectory: tempRoot.appendingPathComponent("recovery-a-jobs", isDirectory: true)
        )
        let historyStoreA = RecordingHistoryStore(
            baseDirectory: tempRoot.appendingPathComponent("recovery-a-history", isDirectory: true)
        )
        let job1 = PersistedPipelineJob(
            id: UUID(),
            createdAt: Date(),
            recordingDate: Date(),
            recordingPath: rec1.path,
            outputDirectoryPath: outDirA.path,
            outputDirectoryBookmark: nil,
            whisperModelID: "large-v3-turbo",
            summaryModelID: "gemma4:12b",
            state: .transcribing,
            stateUpdatedAt: Date(),
            detail: nil,
            skipsSummary: false
        )
        let job2 = PersistedPipelineJob(
            id: UUID(),
            createdAt: Date().addingTimeInterval(-10),
            recordingDate: Date().addingTimeInterval(-10),
            recordingPath: rec2.path,
            outputDirectoryPath: outDirA.path,
            outputDirectoryBookmark: nil,
            whisperModelID: "large-v3-turbo",
            summaryModelID: "gemma4:12b",
            state: .summarizing,
            stateUpdatedAt: Date(),
            detail: nil,
            skipsSummary: nil
        )
        try await jobStoreA.upsert(job1)
        try await jobStoreA.upsert(job2)

        await settings.setOutputDirectory(outDirA)
        await settings.setSelectedWhisperModelID("large-v3-turbo")
        await settings.setSummaryProvider(.ollama)
        await settings.setSelectedSummaryModelID("gemma4:12b")
        await settings.setSkipsSummary(true)

        let summaryServiceA = CountingSummaryService()
        let menuBarVMA = MenuBarViewModel(
            recording: FakeRecordingService(),
            settings: settings,
            pipeline: RecordingPipeline(
                transcription: FixedTranscriptionService(),
                summary: summaryServiceA
            ),
            whisperModelStore: whisperStore,
            pipelineJobStore: jobStoreA,
            recordingHistoryStore: historyStoreA,
            notificationCenter: center
        )
        menuBarVMA.restorePipelineJobsIfNeeded()

        let bothDone = await waitUntil {
            menuBarVMA.pipelineJobs.count == 2
                && menuBarVMA.pipelineJobs.allSatisfy {
                    if case .completed = $0.status { return true }
                    return false
                }
        }
        assertTrue(bothDone, "recovery A completed both jobs")
        assertEqual(await summaryServiceA.callCount, 0, "recovery A did not call summary when skipsSummary=true")
        let filesA = try FileManager.default.contentsOfDirectory(atPath: outDirA.path)
        assertTrue(!filesA.contains { $0.hasSuffix("_summary.md") }, "recovery A created no summary files")

        // Case 8: 要約オフのまま録画履歴から明示的に resummarize すると要約が作成される
        let historyLoaded = await waitUntil { !menuBarVMA.recordingHistory.isEmpty }
        assertTrue(historyLoaded, "recording history populated after recovery A")
        guard let itemToSummarize = menuBarVMA.recordingHistory.first else {
            fail("expected a recording history item")
        }
        assertEqual(itemToSummarize.hasSummary, false, "skipped recording has no summary yet")
        menuBarVMA.resummarize(itemToSummarize)

        let resummarized = await waitUntil {
            menuBarVMA.recordingHistory.first(where: { $0.id == itemToSummarize.id })?.hasSummary == true
        }
        assertTrue(resummarized, "explicit resummarize succeeded even while skipsSummary=true")
        assertEqual(await summaryServiceA.callCount, 1, "explicit resummarize called summary once")

        // Case 7b: skipsSummary=true で保存されたジョブは、再起動時に設定が skipsSummary=false でも要約しない
        let rec3 = outDirB.appendingPathComponent("rec3.mp4")
        try Data("r3".utf8).write(to: rec3)
        let jobStoreB = PipelineJobStore(
            baseDirectory: tempRoot.appendingPathComponent("recovery-b-jobs", isDirectory: true)
        )
        let job3 = PersistedPipelineJob(
            id: UUID(),
            createdAt: Date(),
            recordingDate: Date(),
            recordingPath: rec3.path,
            outputDirectoryPath: outDirB.path,
            outputDirectoryBookmark: nil,
            whisperModelID: "large-v3-turbo",
            summaryModelID: "gemma4:12b",
            state: .transcribing,
            stateUpdatedAt: Date(),
            detail: nil,
            skipsSummary: true
        )
        try await jobStoreB.upsert(job3)

        await settings.setSkipsSummary(false)
        let summaryServiceB = CountingSummaryService()
        let menuBarVMB = MenuBarViewModel(
            recording: FakeRecordingService(),
            settings: settings,
            pipeline: RecordingPipeline(
                transcription: FixedTranscriptionService(),
                summary: summaryServiceB
            ),
            whisperModelStore: whisperStore,
            pipelineJobStore: jobStoreB,
            recordingHistoryStore: RecordingHistoryStore(
                baseDirectory: tempRoot.appendingPathComponent("recovery-b-history", isDirectory: true)
            ),
            notificationCenter: center
        )
        menuBarVMB.restorePipelineJobsIfNeeded()

        let doneB = await waitUntil {
            if let job = menuBarVMB.pipelineJobs.first, case .completed = job.status {
                return true
            }
            return false
        }
        assertTrue(doneB, "recovery B completed")
        assertEqual(await summaryServiceB.callCount, 0, "persisted skipsSummary=true job still skips summary after restart")
        print("  OK: Startup recovery (both directions) & explicit resummarize")
    }
}
