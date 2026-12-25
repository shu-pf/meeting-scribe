//
//  MenuBarViewModel.swift
//  MeetingScribe
//

import Combine
import CoreGraphics
import Foundation
import ScreenCaptureKit
import SwiftUI
import UserNotifications

/// 録画対象として表示するディスプレイの表示用モデル
struct DisplayItem: Identifiable {
    let id: UInt32
    let displayID: UInt32
    let label: String
}

/// 録画対象として表示するウィンドウの表示用モデル
struct WindowItem: Identifiable {
    let id: UInt32
    let windowID: UInt32
    let label: String
}

/// 録画終了後に実行される1件分の処理状態
enum PipelineJobStatus: Equatable {
    case waiting
    case transcribing
    case summarizing
    case saving
    case completed(String)
    case failed(String)

    var isActive: Bool {
        switch self {
        case .waiting, .transcribing, .summarizing, .saving:
            true
        case .completed, .failed:
            false
        }
    }
}

/// メニューバーに表示する録画後処理ジョブ
struct PipelineJob: Identifiable, Equatable {
    let id: UUID
    let createdAt: Date
    var status: PipelineJobStatus
    var statusUpdatedAt: Date
    /// 保存済みの文字起こしから要約だけをやり直すジョブか
    var isResummarize: Bool = false
    /// 要約を作らず、文字起こしまでで終えるジョブか
    var skipsSummary: Bool = false
}

/// 永続ストアから復元した録画履歴
struct RecordingHistoryItem: Identifiable, Equatable {
    let id: UUID
    let recordingURL: URL
    let title: String
    let recordedAt: Date
    let hasTranscript: Bool
    let hasSummary: Bool
    let isRecordingAvailable: Bool
    let transcriptURL: URL?
    let summaryURL: URL?

    /// 保存済みの文字起こしが残っていれば、要約だけをやり直せる（要約が無ければ作成できる）
    var canResummarize: Bool {
        hasTranscript && transcriptURL != nil
    }
}

private enum OutputDirectoryPreparationError: LocalizedError {
    case pathIsNotDirectory(String)
    case creationFailed(String, Error)
    case destinationUnavailable
    case finalizationFailed(String, String, Error)

    var errorDescription: String? {
        switch self {
        case .pathIsNotDirectory(let path):
            "保存先がフォルダではありません: \(path)"
        case .creationFailed(let path, let error):
            "保存先フォルダを作成できませんでした: \(path)（\(error.localizedDescription)）"
        case .destinationUnavailable:
            "完成した録画の保存先を確認できませんでした。"
        case .finalizationFailed(let source, let destination, let error):
            "完成した録画を保存先へ移動できませんでした: \(source) → \(destination)（\(error.localizedDescription)）"
        }
    }
}

@MainActor
final class MenuBarViewModel: ObservableObject {
    @Published var isRecording = false
    @Published var selectedDisplayID: UInt32?
    @Published var selectedWindowID: UInt32?
    @Published var errorMessage: String?
    @Published var displayItems: [DisplayItem] = []
    @Published var windowItems: [WindowItem] = []
    @Published var isLoadingContent = false
    @Published private(set) var pipelineJobs: [PipelineJob] = []
    @Published private(set) var recordingHistory: [RecordingHistoryItem] = []
    @Published private(set) var isLoadingRecordingHistory = false
    /// 要約のやり直しが進行中（再開待ちを含む）の履歴ID
    @Published private(set) var resummarizingHistoryIDs: Set<UUID> = []
    /// 出力フォルダが設定済みか（未設定の場合は録画開始不可）
    @Published var isOutputDirectorySet = false
    /// 選択済みWhisperモデルの実ファイルが利用可能か
    @Published private(set) var isWhisperModelReady = false
    @Published private(set) var isCloudTranscriptionSelected = false
    /// 要約設定（Ollama モデルまたは ACP コマンド）が利用可能か
    @Published private(set) var isSummaryModelSet = false
    /// 選択中の要約エンジン
    @Published private(set) var summaryProvider: SummaryProvider = .ollama
    /// 設定の「要約を作成する」がオフ（要約をスキップ）か
    @Published private(set) var skipsSummary = false
    @Published var isShowingMicrophoneChoice = false
    @Published private(set) var isPreparingRecording = false

    private let recording: RecordingServiceProtocol
    private let settings: SettingsServiceProtocol
    private let pipeline: RecordingPipelineProtocol
    private let pipelineJobStore: PipelineJobStore
    private let recordingHistoryStore: RecordingHistoryStore
    private let whisperModelStore: WhisperModelStoreProtocol
    private let notificationCenter: NotificationCenter
    private let diagnosticLog = DiagnosticLogger(category: "MenuBar")
    /// 録画用のセキュリティスコープ付き出力フォルダ
    private var recordingSecurityScopedDirectory: URL?
    /// 録画完了後に作業領域から移動する最終保存先
    private var recordingDestinationURL: URL?
    /// 録画後ジョブの起動・一時停止・再開の判断。設計は specs/pipeline_jobs.fsl
    private var jobCoordinator = PipelineJobCoordinator<PersistedPipelineJob>()
    /// 実行 1 回分 (Run) ごとの Task
    private var pipelineTasks: [PipelineJobCoordinator<PersistedPipelineJob>.RunID: Task<Void, Never>] = [:]
    /// 再実行時に最新設定へ更新したジョブ設定の保持（完了までスリープ復帰でも引き継ぐ）
    private var retriedJobOverrides: [UUID: PersistedPipelineJob] = [:]
    private var settingsObserverCancellables: Set<AnyCancellable> = []
    private var hasRestoredPipelineJobs = false
    var activePipelineJobCount: Int {
        pipelineJobs.count { job in
            switch job.status {
            case .transcribing, .summarizing, .saving:
                true
            case .waiting, .completed, .failed:
                false
            }
        }
    }

    var waitingPipelineJobCount: Int {
        pipelineJobs.count { $0.status == .waiting }
    }

    var canStartRecording: Bool {
        isOutputDirectorySet
            && isWhisperModelReady
            && (isSummaryModelSet || skipsSummary)
            && !isPreparingRecording
    }

    init(
        recording: RecordingServiceProtocol? = nil,
        settings: SettingsServiceProtocol? = nil,
        pipeline: RecordingPipelineProtocol? = nil,
        whisperModelStore: WhisperModelStoreProtocol? = nil,
        pipelineJobStore: PipelineJobStore? = nil,
        recordingHistoryStore: RecordingHistoryStore? = nil,
        notificationCenter: NotificationCenter = .default
    ) {
        let settingsInstance = settings ?? SettingsService(
            notificationCenter: notificationCenter
        )
        self.recording = recording ?? RecordingService()
        self.settings = settingsInstance
        self.whisperModelStore = whisperModelStore ?? WhisperModelStore.shared
        self.pipelineJobStore = pipelineJobStore ?? PipelineJobStore()
        self.recordingHistoryStore = recordingHistoryStore
            ?? RecordingHistoryStore()
        self.notificationCenter = notificationCenter
        self.pipeline = pipeline ?? RecordingPipeline(
            transcription: TranscriptionService(),
            summary: SummaryService()
        )
        observeSettingsChanges()
        Task { [weak self] in
            await self?.refreshSettingsState()
        }
    }

    private func observeSettingsChanges() {
        notificationCenter
            .publisher(for: .meetingScribeSettingsDidChange)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    await self?.refreshSettingsState()
                }
            }
            .store(in: &settingsObserverCancellables)

        if notificationCenter === NotificationCenter.default {
            NotificationCenter.default
                .publisher(for: UserDefaults.didChangeNotification)
                .sink { [weak self] _ in
                    Task { @MainActor [weak self] in
                        await self?.refreshSettingsState()
                    }
                }
                .store(in: &settingsObserverCancellables)
        }
    }

    func startRecording() {
        guard !isRecording, !isPreparingRecording else { return }
        isPreparingRecording = true
        Task {
            let preference = await settings.microphoneRecordingPreference
            switch preference {
            case .askEveryTime:
                isPreparingRecording = false
                isShowingMicrophoneChoice = true
            case .alwaysInclude:
                await startRecording(includeMicrophone: true)
            case .neverInclude:
                await startRecording(includeMicrophone: false)
            }
        }
    }

    func confirmRecordingStart(includeMicrophone: Bool) {
        isShowingMicrophoneChoice = false
        guard !isRecording, !isPreparingRecording else { return }
        isPreparingRecording = true
        Task {
            await startRecording(includeMicrophone: includeMicrophone)
        }
    }

    func cancelRecordingStart() {
        isShowingMicrophoneChoice = false
    }

    private func startRecording(includeMicrophone: Bool) async {
        defer {
            if !isRecording {
                isPreparingRecording = false
            }
        }
        diagnosticLog.info(
            "録画開始操作 displayID=\(String(describing: selectedDisplayID)) windowID=\(String(describing: selectedWindowID)) includeMicrophone=\(includeMicrophone)"
        )
        do {
                await refreshWhisperModelAvailability()
                guard isWhisperModelReady else {
                    errorMessage = isCloudTranscriptionSelected
                        ? "設定で ElevenLabs の API キーを保存してください。"
                        : "文字起こしモデルをダウンロードしてください。"
                    diagnosticLog.warning("録画開始を中断: 文字起こしモデル未設定")
                    return
                }
                await refreshSummaryModelSelection()
                guard isSummaryModelSet || skipsSummary else {
                    errorMessage = summaryProvider == .acp
                        ? "ACP エージェントのコマンドを設定してください。"
                        : "要約モデルを設定してください。"
                    diagnosticLog.warning("録画開始を中断: 要約設定未完了 provider=\(summaryProvider.rawValue)")
                    return
                }
                guard let settingsDir = await settings.outputDirectoryURL else {
                    diagnosticLog.error("録画開始失敗: 出力フォルダ未設定")
                    errorMessage = "出力フォルダが未設定です。設定から出力フォルダを選択してください。"
                    return
                }
                let isAccessing = settingsDir.startAccessingSecurityScopedResource()
                if isAccessing {
                    recordingSecurityScopedDirectory = settingsDir
                }
                try prepareOutputDirectory(settingsDir)
                let name = "recording_\(ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")).mp4"
                let destinationURL = settingsDir.appendingPathComponent(name)
                let stagingDirectory = try prepareRecordingStagingDirectory()
                let stagingURL = stagingDirectory
                    .appendingPathComponent(UUID().uuidString)
                    .appendingPathExtension("partial.mp4")
                recordingDestinationURL = destinationURL
                try await recording.startRecording(
                    displayID: selectedDisplayID,
                    windowID: selectedWindowID,
                    outputURL: stagingURL,
                    includeMicrophone: includeMicrophone,
                    onStreamStoppedUnexpectedly: { [weak self] result in
                        guard let self else { return }
                        Task { @MainActor in
                            self.handleStreamStoppedUnexpectedly(result: result)
                        }
                    },
                    onMaximumDurationReached: { [weak self] in
                        guard let self else { return }
                        Task { @MainActor in
                            self.sendMaximumDurationNotification()
                        }
                    }
                )
                isRecording = true
                isPreparingRecording = false
                errorMessage = nil
                diagnosticLog.info(
                    "録画中状態へ遷移 stagingURL=\(stagingURL.path) destinationURL=\(destinationURL.path) skipsSummary=\(skipsSummary)"
                )
            } catch {
                recordingDestinationURL = nil
                releaseRecordingSecurityScopedDirectory()
                errorMessage = error.localizedDescription
                diagnosticLog.error("録画開始失敗 error=\(Self.describeError(error))")
            }
    }

    func stopRecording() {
        diagnosticLog.info("録画停止操作")
        Task {
            do {
                let stagingURL = try await recording.stopRecording()
                let fileURL = try finalizeRecording(at: stagingURL)
                isRecording = false
                errorMessage = nil
                // 録画用のセキュリティスコープを解放し、パイプライン専用に新たに取得する
                releaseRecordingSecurityScopedDirectory()
                runPipelineInBackground(fileURL: fileURL)
                diagnosticLog.info("録画停止成功 fileURL=\(fileURL.path)")
            } catch {
                isRecording = false
                recordingDestinationURL = nil
                errorMessage = error.localizedDescription
                releaseRecordingSecurityScopedDirectory()
                diagnosticLog.error("録画停止失敗 error=\(Self.describeError(error))")
            }
        }
    }

    private func prepareOutputDirectory(_ directory: URL) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(
            atPath: directory.path,
            isDirectory: &isDirectory
        ) {
            guard isDirectory.boolValue else {
                throw OutputDirectoryPreparationError.pathIsNotDirectory(directory.path)
            }
            return
        }

        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            diagnosticLog.info("存在しない出力フォルダを作成 path=\(directory.path)")
        } catch {
            throw OutputDirectoryPreparationError.creationFailed(directory.path, error)
        }
    }

    private func prepareRecordingStagingDirectory() throws -> URL {
        let stagingDirectory: URL
        do {
            stagingDirectory = try AppDataPaths.inProgressDirectory()
        } catch {
            throw OutputDirectoryPreparationError.destinationUnavailable
        }
        try prepareOutputDirectory(stagingDirectory)
        return stagingDirectory
    }

    private func finalizeRecording(at stagingURL: URL) throws -> URL {
        guard let destinationURL = recordingDestinationURL else {
            throw OutputDirectoryPreparationError.destinationUnavailable
        }
        defer { recordingDestinationURL = nil }

        try prepareOutputDirectory(destinationURL.deletingLastPathComponent())
        do {
            try FileManager.default.moveItem(
                at: stagingURL,
                to: destinationURL
            )
            // 空なら隠し作業フォルダも片付ける。クラッシュ時の未完了ファイルが
            // 残っている場合は削除に失敗するため、そのまま保全される。
            try? FileManager.default.removeItem(
                at: stagingURL.deletingLastPathComponent()
            )
            diagnosticLog.info(
                "完成した録画を保存先へ移動 source=\(stagingURL.path) destination=\(destinationURL.path)"
            )
            return destinationURL
        } catch {
            throw OutputDirectoryPreparationError.finalizationFailed(
                stagingURL.path,
                destinationURL.path,
                error
            )
        }
    }

    /// ストリームが予期せず停止したとき（例: 録画元ウィンドウが閉じられたとき）にコールバックから呼ばれる。録画終了と同様にパイプラインを実行する。
    private func handleStreamStoppedUnexpectedly(result: Result<URL, Error>) {
        isRecording = false
        defer { releaseRecordingSecurityScopedDirectory() }
        switch result {
        case .success(let stagingURL):
            do {
                let fileURL = try finalizeRecording(at: stagingURL)
                errorMessage = nil
                diagnosticLog.warning(
                    "録画ストリームが予期せず停止 fileURL=\(fileURL.path)"
                )
                runPipelineInBackground(fileURL: fileURL)
            } catch {
                recordingDestinationURL = nil
                errorMessage = error.localizedDescription
                diagnosticLog.error(
                    "予期しない停止後の録画保存に失敗 error=\(Self.describeError(error))"
                )
            }
        case .failure(let error):
            recordingDestinationURL = nil
            errorMessage = error.localizedDescription
            diagnosticLog.error(
                "録画ストリームの予期しない停止処理に失敗 error=\(Self.describeError(error))"
            )
        }
    }

    private static var canUseUserNotifications: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    /// 通知の送信権限をリクエストする（アプリ起動時に呼ぶ）
    func requestNotificationPermission() {
        guard Self.canUseUserNotifications else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// 要約完了時にローカル通知を送信する
    private func sendCompletionNotification(title: String, hasSummary: Bool) {
        guard Self.canUseUserNotifications else { return }
        let content = UNMutableNotificationContent()
        if hasSummary {
            content.title = "会議の要約が完了しました"
            content.body = title
        } else {
            content.title = "会議の文字起こしが完了しました"
            content.body = "録画履歴から要約を作成できます。"
        }
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    private func sendMaximumDurationNotification() {
        guard Self.canUseUserNotifications else { return }
        Task {
            let currentSkipsSummary = await settings.skipsSummary
            let content = UNMutableNotificationContent()
            content.title = "5時間の上限に達しました"
            content.body = currentSkipsSummary
                ? "録画を自動終了しています。完了後に文字起こしを開始します。"
                : "録画を自動終了しています。完了後に文字起こしと要約を開始します。"
            content.sound = .default
            let request = UNNotificationRequest(
                identifier: UUID().uuidString,
                content: content,
                trigger: nil
            )
            try? await UNUserNotificationCenter.current().add(request)
        }
    }

    /// パイプライン処理をバックグラウンドで実行する。新しい録画の開始に影響されない独立した Task として動かす。
    private func runPipelineInBackground(fileURL: URL) {
        let jobID = UUID()
        let createdAt = Date()
        let job = PipelineJob(
            id: jobID,
            createdAt: createdAt,
            status: .waiting,
            statusUpdatedAt: createdAt,
            skipsSummary: skipsSummary
        )
        pipelineJobs.insert(job, at: 0)
        trimFinishedPipelineJobs()
        let runID = jobCoordinator.beginNewJob(id: jobID)
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let currentSkipsSummary = await settings.skipsSummary
                skipsSummary = currentSkipsSummary
                updatePipelineJobSkipsSummary(
                    id: jobID,
                    skipsSummary: currentSkipsSummary
                )
                diagnosticLog.info(
                    "録画後パイプライン開始 fileURL=\(fileURL.path) skipsSummary=\(currentSkipsSummary)"
                )
                guard let outputDirectory = await settings.outputDirectoryURL,
                      let whisperModelID = await settings.selectedWhisperModelID else {
                    throw PipelineJobPreparationError.settingsUnavailable
                }
                let summaryProvider = await settings.summaryProvider
                let summaryModelID = await settings.selectedSummaryModelID ?? ""
                let acpConfig = await settings.acpSummaryConfiguration
                if !currentSkipsSummary {
                    switch summaryProvider {
                    case .ollama:
                        if summaryModelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            throw PipelineJobPreparationError.settingsUnavailable
                        }
                    case .acp:
                        if !acpConfig.isValid {
                            throw PipelineJobPreparationError.settingsUnavailable
                        }
                    }
                }
                let recordingDate =
                    (try? FileManager.default.attributesOfItem(
                        atPath: fileURL.path
                    )[.creationDate] as? Date) ?? createdAt
                let bookmark = try? outputDirectory.bookmarkData(
                    options: .withSecurityScope,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
                let persistedJob = PersistedPipelineJob(
                    id: jobID,
                    createdAt: createdAt,
                    recordingDate: recordingDate,
                    recordingPath: fileURL.path,
                    outputDirectoryPath: outputDirectory.path,
                    outputDirectoryBookmark: bookmark,
                    whisperModelID: whisperModelID,
                    summaryModelID: summaryModelID,
                    state: .waiting,
                    stateUpdatedAt: createdAt,
                    detail: nil,
                    skipsSummary: currentSkipsSummary,
                    summaryProvider: summaryProvider.rawValue,
                    acpCommand: summaryProvider == .acp ? acpConfig.command : nil,
                    acpArguments: summaryProvider == .acp ? acpConfig.arguments : nil,
                    acpModelID: summaryProvider == .acp ? acpConfig.modelID : nil
                )
                try await pipelineJobStore.upsert(persistedJob)
                await executePreparedPipelineJob(persistedJob, run: runID)
            } catch {
                jobCoordinator.preparationFailed(run: runID)
                updatePipelineJob(
                    id: jobID,
                    status: .failed(error.localizedDescription)
                )
                diagnosticLog.error(
                    "録画後パイプライン準備失敗 error=\(Self.describeError(error))"
                )
            }
            pipelineTasks[runID] = nil
        }
        pipelineTasks[runID] = task
    }

    /// 保存済みの文字起こしを使って要約だけをやり直す（要約が無い録画では作成する）。会議名でファイル名も付け替える。
    func resummarize(_ item: RecordingHistoryItem) {
        guard let transcriptURL = item.transcriptURL, item.canResummarize else {
            errorMessage = "文字起こしファイルが見つからないため、要約をやり直せません。"
            return
        }
        guard !resummarizingHistoryIDs.contains(item.id) else { return }
        resummarizingHistoryIDs.insert(item.id)

        let jobID = UUID()
        let createdAt = Date()
        pipelineJobs.insert(
            PipelineJob(
                id: jobID,
                createdAt: createdAt,
                status: .waiting,
                statusUpdatedAt: createdAt,
                isResummarize: true
            ),
            at: 0
        )
        trimFinishedPipelineJobs()
        diagnosticLog.info(
            "要約やり直しを開始 historyID=\(item.id.uuidString) jobID=\(jobID.uuidString)"
        )
        let runID = jobCoordinator.beginNewJob(id: jobID)
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let summaryProvider = await settings.summaryProvider
                let summaryModelID: String
                let acpConfig: ACPSummaryConfiguration?
                switch summaryProvider {
                case .ollama:
                    guard let selected = await settings.selectedSummaryModelID,
                          !selected.trimmingCharacters(
                              in: .whitespacesAndNewlines
                          ).isEmpty else {
                        throw PipelineJobPreparationError.summaryModelUnavailable
                    }
                    summaryModelID = selected
                    acpConfig = nil
                case .acp:
                    let config = await settings.acpSummaryConfiguration
                    guard config.isValid else {
                        throw PipelineJobPreparationError.acpCommandUnavailable
                    }
                    summaryModelID = ""
                    acpConfig = config
                }
                // 現在の保存先ではなく、既存ファイルがある場所でそのまま付け替える。
                // 保存先を変更したあとに古い履歴をやり直しても、ファイルは移動しない。
                let targetDirectory = item.recordingURL.deletingLastPathComponent()
                let bookmark = try? targetDirectory.bookmarkData(
                    options: .withSecurityScope,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
                let persistedJob = PersistedPipelineJob(
                    id: jobID,
                    createdAt: createdAt,
                    recordingDate: item.recordedAt,
                    recordingPath: item.recordingURL.path,
                    outputDirectoryPath: targetDirectory.path,
                    outputDirectoryBookmark: bookmark,
                    // やり直しでは文字起こしを再実行しないため使わない
                    whisperModelID: "",
                    summaryModelID: summaryModelID,
                    state: .waiting,
                    stateUpdatedAt: createdAt,
                    detail: nil,
                    resummarizeTranscriptPath: transcriptURL.path,
                    resummarizePreviousSummaryPath: item.summaryURL?.path,
                    historyItemID: item.id,
                    summaryProvider: summaryProvider.rawValue,
                    acpCommand: acpConfig?.command,
                    acpArguments: acpConfig?.arguments,
                    acpModelID: acpConfig?.modelID
                )
                try await pipelineJobStore.upsert(persistedJob)
                await executePreparedPipelineJob(persistedJob, run: runID)
            } catch {
                jobCoordinator.preparationFailed(run: runID)
                resummarizingHistoryIDs.remove(item.id)
                updatePipelineJob(
                    id: jobID,
                    status: .failed(error.localizedDescription)
                )
                diagnosticLog.error(
                    "要約やり直しの準備失敗 error=\(Self.describeError(error))"
                )
            }
            pipelineTasks[runID] = nil
        }
        pipelineTasks[runID] = task
    }

    /// 失敗したジョブを再開待ちへ戻して実行し直す。
    /// 作業領域のチェックポイントが残っていれば、完了済みの文字起こしは再利用して未完了の工程から続ける。
    /// 通常録画ジョブでは現在の要約設定を反映する。
    func retryPipelineJob(id: UUID) {
        guard var job = jobCoordinator.retry(id: id) else { return }
        if let historyItemID = job.historyItemID {
            resummarizingHistoryIDs.insert(historyItemID)
        }
        updatePipelineJob(id: id, status: .waiting)
        diagnosticLog.info("失敗した録画後ジョブを再実行 jobID=\(id.uuidString)")
        Task {
            if !job.isResummarize {
                let currentSkipsSummary = await settings.skipsSummary
                if currentSkipsSummary {
                    job.skipsSummary = true
                } else {
                    let provider = await settings.summaryProvider
                    let summaryModelID = await settings.selectedSummaryModelID ?? ""
                    let acpConfig = await settings.acpSummaryConfiguration
                    job = PersistedPipelineJob(
                        id: job.id,
                        createdAt: job.createdAt,
                        recordingDate: job.recordingDate,
                        recordingPath: job.recordingPath,
                        outputDirectoryPath: job.outputDirectoryPath,
                        outputDirectoryBookmark: job.outputDirectoryBookmark,
                        whisperModelID: job.whisperModelID,
                        summaryModelID: summaryModelID,
                        state: job.state,
                        stateUpdatedAt: job.stateUpdatedAt,
                        detail: job.detail,
                        resummarizeTranscriptPath: job.resummarizeTranscriptPath,
                        resummarizePreviousSummaryPath: job.resummarizePreviousSummaryPath,
                        historyItemID: job.historyItemID,
                        skipsSummary: false,
                        summaryProvider: provider.rawValue,
                        acpCommand: provider == .acp ? acpConfig.command : nil,
                        acpArguments: provider == .acp ? acpConfig.arguments : nil,
                        acpModelID: provider == .acp ? acpConfig.modelID : nil
                    )
                }
                retriedJobOverrides[job.id] = job
                updatePipelineJobSkipsSummary(
                    id: job.id,
                    skipsSummary: currentSkipsSummary
                )
            }
            try? await pipelineJobStore.upsert(job)
            startPersistedPipelineJob(id: job.id)
        }
    }

    /// 永続化された未完了ジョブを起動時に復元する。
    func restorePipelineJobsIfNeeded() {
        guard !hasRestoredPipelineJobs else { return }
        hasRestoredPipelineJobs = true
        Task {
            do {
                let currentSkipsSummary = await settings.skipsSummary
                var restored = try await pipelineJobStore.loadAll()
                for index in restored.indices where restored[index].state.isActive {
                    restored[index].state = .waiting
                    restored[index].stateUpdatedAt = Date()
                    restored[index].detail = nil
                    if !restored[index].isResummarize, currentSkipsSummary {
                        restored[index].skipsSummary = true
                    }
                    try await pipelineJobStore.upsert(restored[index])
                }
                jobCoordinator.restore(restored)
                resummarizingHistoryIDs = Set(
                    restored
                        .filter { $0.state.isActive }
                        .compactMap(\.historyItemID)
                )
                pipelineJobs = restored.map(Self.makePipelineJob)
                trimFinishedPipelineJobs()
                for job in restored where job.state == .waiting {
                    startPersistedPipelineJob(id: job.id)
                }
                diagnosticLog.info(
                    "永続化された録画後ジョブを復元 count=\(restored.count)"
                )
            } catch {
                diagnosticLog.error(
                    "録画後ジョブの復元失敗 error=\(Self.describeError(error))"
                )
            }
        }
    }

    /// 蓋を閉じる前に外部プロセスと通信を止め、永続キューを再開待ちへ戻す。
    /// 復帰処理がまだ待っている間に再びスリープしても、そのあとに始まったジョブを止める。
    func pausePipelineJobsForSystemSleep() {
        let preparation = jobCoordinator.prepareForSleep()
        diagnosticLog.info(
            "システムスリープに備えて録画後処理を一時停止 cancel=\(preparation.cancelledRuns.count)"
        )
        for runID in preparation.cancelledRuns {
            pipelineTasks[runID]?.cancel()
        }
        for job in preparation.waitingJobs {
            updatePipelineJob(id: job.id, status: .waiting)
            Task {
                try? await pipelineJobStore.upsert(job)
            }
        }
    }

    /// 復帰時にキャンセル完了を待ってから、未完了ジョブを重複なく再開する。
    /// 待っている間に再びスリープしたら、この復帰処理では再開しない（次の復帰処理が再開する）。
    func resumePipelineJobsAfterSystemWake() {
        guard let token = jobCoordinator.wakeToken() else { return }
        Task {
            let tasks = jobCoordinator.runsToAwait().compactMap { pipelineTasks[$0] }
            for task in tasks {
                await task.value
            }
            let started = jobCoordinator.finishWake(token: token)
            for (job, runID) in started {
                launchPipelineRun(job, run: runID)
            }
            diagnosticLog.info(
                "システム復帰後に録画後処理を再開 token=\(token) count=\(started.count)"
            )
        }
    }

    private func startPersistedPipelineJob(id: UUID) {
        guard let runID = jobCoordinator.startPersistedJob(id: id),
              let job = jobCoordinator.jobs[id] else {
            return
        }
        launchPipelineRun(job, run: runID)
    }

    private func launchPipelineRun(
        _ job: PersistedPipelineJob,
        run runID: PipelineJobCoordinator<PersistedPipelineJob>.RunID
    ) {
        let task = Task { [weak self] in
            guard let self else { return }
            await executePipelineJob(job, run: runID)
            pipelineTasks[runID] = nil
        }
        pipelineTasks[runID] = task
    }

    /// 準備を終えた新しいジョブを実行する。スリープ中や復帰の待ち合わせ中なら実行せず、復帰後の再開を待つ。
    private func executePreparedPipelineJob(
        _ job: PersistedPipelineJob,
        run runID: PipelineJobCoordinator<PersistedPipelineJob>.RunID
    ) async {
        guard jobCoordinator.jobPrepared(job, run: runID) else {
            updatePipelineJob(id: job.id, status: .waiting)
            diagnosticLog.info("一時停止中のため録画後パイプラインを再開待ちに変更 jobID=\(job.id.uuidString)")
            return
        }
        await executePipelineJob(job, run: runID)
    }

    private func executePipelineJob(
        _ persistedJob: PersistedPipelineJob,
        run runID: PipelineJobCoordinator<PersistedPipelineJob>.RunID
    ) async {
        let job = retriedJobOverrides[persistedJob.id] ?? persistedJob
        let outputDirectory = job.resolveOutputDirectoryURL()
        let isAccessing = outputDirectory.startAccessingSecurityScopedResource()
        defer {
            if isAccessing {
                outputDirectory.stopAccessingSecurityScopedResource()
            }
        }
        do {
            let result: PipelineResult
            if let transcriptPath = job.resummarizeTranscriptPath {
                let request = ResummarizeRequest(
                    id: job.id,
                    recordingURL: job.recordingURL,
                    transcriptURL: URL(fileURLWithPath: transcriptPath),
                    existingSummaryURL: job.resummarizePreviousSummaryPath.map {
                        URL(fileURLWithPath: $0)
                    },
                    outputDirectoryURL: outputDirectory,
                    recordingDate: job.recordingDate,
                    summaryModelID: job.summaryModelID,
                    summaryTarget: job.resolvedSummaryTarget
                )
                result = try await pipeline.resummarize(
                    request: request
                ) { [weak self] progress in
                    await self?.updatePipelineJob(id: job.id, progress: progress)
                }
            } else {
                let currentSkipsSummary = await settings.skipsSummary
                let effectiveSkipsSummary = (job.skipsSummary ?? false) || currentSkipsSummary
                if effectiveSkipsSummary {
                    updatePipelineJobSkipsSummary(id: job.id, skipsSummary: true)
                }
                let request = PipelineRequest(
                    id: job.id,
                    fileURL: job.recordingURL,
                    outputDirectoryURL: outputDirectory,
                    recordingDate: job.recordingDate,
                    whisperModelID: job.whisperModelID,
                    summaryModelID: job.summaryModelID,
                    skipsSummary: effectiveSkipsSummary,
                    summaryTarget: job.resolvedSummaryTarget,
                    shouldSkipSummary: { [settings] in
                        await settings.skipsSummary
                    }
                )
                result = try await pipeline.processRecording(
                    request: request
                ) { [weak self] progress in
                    guard let self else { return }
                    if case .saving = progress, await self.settings.skipsSummary {
                        await self.updatePipelineJobSkipsSummary(id: job.id, skipsSummary: true)
                    }
                    await self.updatePipelineJob(id: job.id, progress: progress)
                }
            }
            await persistRecordingHistory(job: job, result: result)
            if let historyItemID = job.historyItemID {
                resummarizingHistoryIDs.remove(historyItemID)
            }
            retriedJobOverrides[job.id] = nil
            if var finishedJob = jobCoordinator.runFinished(
                runID,
                outcome: .succeeded(detail: result.meetingTitle)
            ) {
                if !job.isResummarize {
                    finishedJob.skipsSummary = result.summaryURL == nil
                }
                try? await pipelineJobStore.upsert(finishedJob)
            }
            updatePipelineJob(
                id: job.id,
                status: .completed(result.meetingTitle)
            )
            await pipelineJobStore.removeWorkDirectory(for: job.id)
            try? await pipelineJobStore.trimFinishedJobs(keeping: 5)
            diagnosticLog.info(
                "録画後パイプライン完了 title=\(result.meetingTitle)"
            )
            await refreshRecordingHistory()
            sendCompletionNotification(
                title: result.meetingTitle,
                hasSummary: result.summaryURL != nil
            )
        } catch {
            let finishedJob = jobCoordinator.runFinished(
                runID,
                outcome: .failed(detail: error.localizedDescription)
            )
            if let finishedJob {
                try? await pipelineJobStore.upsert(finishedJob)
            }
            if finishedJob?.state == .waiting {
                // スリープでキャンセルされた。復帰後に再開する
                updatePipelineJob(id: job.id, status: .waiting)
                diagnosticLog.info("録画後パイプラインを再開待ちに変更")
            } else {
                if let historyItemID = job.historyItemID {
                    resummarizingHistoryIDs.remove(historyItemID)
                }
                updatePipelineJob(
                    id: job.id,
                    status: .failed(error.localizedDescription)
                )
                diagnosticLog.error(
                    "録画後パイプライン失敗 error=\(Self.describeError(error))"
                )
            }
        }
    }

    private func updatePipelineJob(
        id: PipelineJob.ID,
        progress: PipelineProgress
    ) async {
        let status: PipelineJobStatus = switch progress {
        case .transcribing: .transcribing
        case .summarizing: .summarizing
        case .saving: .saving
        }
        let state: PersistedPipelineJobState = switch progress {
        case .transcribing: .transcribing
        case .summarizing: .summarizing
        case .saving: .saving
        }
        if let job = jobCoordinator.updateProgress(jobID: id, state: state) {
            try? await pipelineJobStore.upsert(job)
        }
        updatePipelineJob(id: id, status: status)
    }

    private func updatePipelineJob(id: PipelineJob.ID, status: PipelineJobStatus) {
        guard let index = pipelineJobs.firstIndex(where: { $0.id == id }) else { return }
        pipelineJobs[index].status = status
        pipelineJobs[index].statusUpdatedAt = Date()
        trimFinishedPipelineJobs()
    }

    private func updatePipelineJobSkipsSummary(
        id: PipelineJob.ID,
        skipsSummary: Bool
    ) {
        guard let index = pipelineJobs.firstIndex(where: { $0.id == id }) else { return }
        pipelineJobs[index].skipsSummary = skipsSummary
    }

    private static func makePipelineJob(
        _ persisted: PersistedPipelineJob
    ) -> PipelineJob {
        let status: PipelineJobStatus = switch persisted.state {
        case .waiting:
            .waiting
        case .transcribing:
            .transcribing
        case .summarizing:
            .summarizing
        case .saving:
            .saving
        case .completed:
            .completed(persisted.detail ?? "無題")
        case .failed:
            .failed(persisted.detail ?? "不明なエラー")
        }
        return PipelineJob(
            id: persisted.id,
            createdAt: persisted.createdAt,
            status: status,
            statusUpdatedAt: persisted.stateUpdatedAt ?? persisted.createdAt,
            isResummarize: persisted.isResummarize,
            skipsSummary: persisted.skipsSummary ?? false
        )
    }

    /// 実行中の項目は残し、完了・失敗した履歴は直近5件まで表示する。
    private func trimFinishedPipelineJobs() {
        var finishedCount = 0
        pipelineJobs.removeAll { job in
            guard !job.status.isActive else { return false }
            finishedCount += 1
            return finishedCount > 5
        }
    }

    private func releaseRecordingSecurityScopedDirectory() {
        if let url = recordingSecurityScopedDirectory {
            url.stopAccessingSecurityScopedResource()
            recordingSecurityScopedDirectory = nil
        }
    }

    private func refreshWhisperModelAvailability() async {
        guard let modelID = await settings.selectedWhisperModelID,
              !modelID.isEmpty else {
            isWhisperModelReady = false
            isCloudTranscriptionSelected = false
            return
        }
        isCloudTranscriptionSelected = ElevenLabsScribe.isCloudModel(modelID)
        if isCloudTranscriptionSelected {
            isWhisperModelReady = ElevenLabsAPIKeyStore.hasKey
            return
        }
        isWhisperModelReady = await whisperModelStore.localFileURL(
            forModelID: modelID
        ) != nil
    }

    private func refreshSummaryModelSelection() async {
        skipsSummary = await settings.skipsSummary
        summaryProvider = await settings.summaryProvider
        switch summaryProvider {
        case .ollama:
            guard let modelID = await settings.selectedSummaryModelID else {
                isSummaryModelSet = false
                return
            }
            isSummaryModelSet = !modelID.trimmingCharacters(
                in: .whitespacesAndNewlines
            ).isEmpty
        case .acp:
            isSummaryModelSet = await settings.acpSummaryConfiguration.isValid
        }
    }

    func refreshSettingsState() async {
        isOutputDirectorySet = await settings.outputDirectoryURL != nil
        await refreshWhisperModelAvailability()
        await refreshSummaryModelSelection()
    }

    /// ステータスメニュー表示時に、録画対象のディスプレイ・ウィンドウ一覧を取得する
    func loadShareableContent() {
        Task {
            isLoadingContent = true
            defer { isLoadingContent = false }
            await refreshSettingsState()
            loadRecordingHistory()

            guard CGPreflightScreenCaptureAccess() else {
                _ = CGRequestScreenCaptureAccess()
                let appName = Bundle.main.object(
                    forInfoDictionaryKey: "CFBundleDisplayName"
                ) as? String ?? "MeetingScribe"
                errorMessage = "画面収録の許可が必要です。システム設定で\(appName)を許可し、アプリを再起動してください。"
                displayItems = []
                windowItems = []
                diagnosticLog.warning("画面収録権限が未許可のため録画対象を取得できません")
                return
            }

            do {
                let content = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<SCShareableContent, Error>) in
                    SCShareableContent.getExcludingDesktopWindows(
                        false,
                        onScreenWindowsOnly: true
                    ) { content, error in
                        if let error {
                            continuation.resume(throwing: error)
                            return
                        }
                        guard let content else {
                            continuation.resume(throwing: ShareableContentError.unavailable)
                            return
                        }
                        continuation.resume(returning: content)
                    }
                }
                displayItems = content.displays.map { display in
                    DisplayItem(
                        id: display.displayID,
                        displayID: display.displayID,
                        label: "ディスプレイ \(display.displayID)"
                    )
                }
                windowItems = content.windows
                    .filter { $0.isOnScreen }
                    .filter { !($0.owningApplication?.applicationName ?? "").hasPrefix("Control Center") }
                    .map { window in
                        let appName = window.owningApplication?.applicationName ?? "アプリ"
                        let title = window.title?.isEmpty == false ? window.title! : "（無題）"
                        return WindowItem(
                            id: window.windowID,
                            windowID: window.windowID,
                            label: "\(appName) - \(title)"
                        )
                    }
            } catch {
                errorMessage = "録画対象の取得に失敗しました"
                displayItems = []
                windowItems = []
                diagnosticLog.error("録画対象取得失敗 error=\(Self.describeError(error))")
            }
        }
    }

    /// 永続ストアから録画履歴を読み込み、初回だけ従来の保存先から移行する。
    func loadRecordingHistory() {
        Task {
            await refreshRecordingHistory()
        }
    }

    func revealRecordingInFinder(_ item: RecordingHistoryItem) {
        guard item.isRecordingAvailable else { return }
        NSWorkspace.shared.activateFileViewerSelecting([item.recordingURL])
    }

    func removeRecordingHistory(_ item: RecordingHistoryItem) {
        Task {
            do {
                try await recordingHistoryStore.remove(id: item.id)
                recordingHistory.removeAll { $0.id == item.id }
                diagnosticLog.info("録画履歴を削除 id=\(item.id.uuidString)")
            } catch {
                diagnosticLog.error(
                    "録画履歴の削除に失敗 error=\(Self.describeError(error))"
                )
            }
        }
    }

    private func persistRecordingHistory(
        job: PersistedPipelineJob,
        result: PipelineResult
    ) async {
        let item = PersistedRecordingHistoryItem(
            // やり直しでは新しい履歴を作らず、元の履歴を更新する
            id: job.historyItemID ?? job.id,
            recordedAt: job.recordingDate,
            title: result.meetingTitle,
            recordingURL: result.recordingURL,
            transcriptURL: result.transcriptURL,
            summaryURL: result.summaryURL
        )
        do {
            try await recordingHistoryStore.upsert(item)
            diagnosticLog.info("録画履歴を保存 id=\(job.id.uuidString)")
        } catch {
            diagnosticLog.error(
                "録画履歴の保存に失敗 error=\(Self.describeError(error))"
            )
        }
    }

    private func refreshRecordingHistory() async {
        isLoadingRecordingHistory = true
        defer { isLoadingRecordingHistory = false }

        do {
            if let outputDirectory = await settings.outputDirectoryURL {
                let isAccessing =
                    outputDirectory.startAccessingSecurityScopedResource()
                defer {
                    if isAccessing {
                        outputDirectory.stopAccessingSecurityScopedResource()
                    }
                }
                let importedCount = try await recordingHistoryStore
                    .importLegacyRecordingsIfNeeded(from: outputDirectory)
                if importedCount > 0 {
                    diagnosticLog.info(
                        "従来の録画履歴を移行 count=\(importedCount)"
                    )
                }
            }

            let persistedItems = try await recordingHistoryStore.loadAll()
            recordingHistory = persistedItems.map(Self.makeRecordingHistoryItem)
            diagnosticLog.info("録画履歴を読込 count=\(recordingHistory.count)")
        } catch {
            recordingHistory = []
            diagnosticLog.error(
                "録画履歴の取得に失敗 error=\(Self.describeError(error))"
            )
        }
    }

    private static func makeRecordingHistoryItem(
        _ persisted: PersistedRecordingHistoryItem
    ) -> RecordingHistoryItem {
        let recordingURL = persisted.recordingURL
        let transcriptURL = persisted.transcriptURL
        let summaryURL = persisted.summaryURL
        let fileManager = FileManager.default
        return RecordingHistoryItem(
            id: persisted.id,
            recordingURL: recordingURL,
            title: persisted.title,
            recordedAt: persisted.recordedAt,
            hasTranscript: transcriptURL.map {
                fileManager.fileExists(atPath: $0.path)
            } ?? false,
            hasSummary: summaryURL.map {
                fileManager.fileExists(atPath: $0.path)
            } ?? false,
            isRecordingAvailable: fileManager.fileExists(
                atPath: recordingURL.path
            ),
            transcriptURL: transcriptURL,
            summaryURL: summaryURL
        )
    }

    private nonisolated static func describeError(_ error: Error) -> String {
        if let acpError = error as? ACPSummaryError {
            return "domain=ACPSummaryError description=\(acpError.diagnosticDescription)"
        }
        let nsError = error as NSError
        return "domain=\(nsError.domain) code=\(nsError.code) description=\(nsError.localizedDescription)"
    }
}

private enum ShareableContentError: Error {
    case unavailable
}

private enum PipelineJobPreparationError: LocalizedError {
    case settingsUnavailable
    case summaryModelUnavailable
    case acpCommandUnavailable

    var errorDescription: String? {
        switch self {
        case .settingsUnavailable:
            "録画後処理に必要な保存先またはモデル設定を確認できませんでした。"
        case .summaryModelUnavailable:
            "要約モデルが選択されていません。設定から要約モデルを選択してください。"
        case .acpCommandUnavailable:
            "ACP エージェントのコマンドが設定されていません。設定の「AIモデル」から設定してください。"
        }
    }
}
