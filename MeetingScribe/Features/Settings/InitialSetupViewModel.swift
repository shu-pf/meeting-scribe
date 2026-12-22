//
//  InitialSetupViewModel.swift
//  MeetingScribe
//
//

import AVFoundation
import AppKit
import CoreGraphics
import Foundation
import Observation

enum InitialSetupSummaryChoice: String, CaseIterable, Identifiable, Sendable {
    case ollama
    case acp
    case skip

    var id: Self { self }

    var title: String {
        switch self {
        case .ollama:
            "Ollama（ローカル）"
        case .acp:
            "ACP エージェント"
        case .skip:
            "要約なし"
        }
    }
}

/// Ollama の導入状態（GUI アプリ版 / CLI 版を区別して検出する）。
nonisolated struct OllamaInstallationStatus: Equatable, Sendable {
    let hasGUIApp: Bool
    let hasCLI: Bool

    var isInstalled: Bool {
        hasGUIApp || hasCLI
    }
}

nonisolated enum OllamaInstallationDetector {
    static let guiBundleIdentifier = "com.electron.ollama"
    static let defaultCLICandidatePaths = [
        "/opt/homebrew/bin/ollama",
        "/usr/local/bin/ollama",
        "/usr/bin/ollama",
    ]

    static func detect(
        hasGUIApp: () -> Bool = {
            NSWorkspace.shared.urlForApplication(
                withBundleIdentifier: guiBundleIdentifier
            ) != nil
        },
        candidateCLIPaths: [String]? = nil,
        environmentPath: String? = ProcessInfo.processInfo.environment["PATH"],
        fileManager: FileManager = .default
    ) -> OllamaInstallationStatus {
        let guiInstalled = hasGUIApp()
        let searchPaths: [String]
        if let candidateCLIPaths {
            searchPaths = candidateCLIPaths
        } else {
            let envPaths = (environmentPath ?? "")
                .split(separator: ":")
                .map { String($0) }
                .filter { !$0.isEmpty }
                .map { URL(fileURLWithPath: $0).appendingPathComponent("ollama").path }
            searchPaths = defaultCLICandidatePaths + envPaths
        }
        let cliInstalled = searchPaths.contains { path in
            var isDirectory: ObjCBool = false
            return fileManager.fileExists(atPath: path, isDirectory: &isDirectory)
                && !isDirectory.boolValue
                && fileManager.isExecutableFile(atPath: path)
        }
        return OllamaInstallationStatus(hasGUIApp: guiInstalled, hasCLI: cliInstalled)
    }
}

struct InitialSetupRecommendation: Sendable {
    static let whisperModelID = "large-v3-turbo"

    let summaryModelID: String
    let summaryModelSize: String

    static var currentMac: Self {
        let memory = ProcessInfo.processInfo.physicalMemory
        if memory >= 24 * 1_024 * 1_024 * 1_024 {
            return Self(summaryModelID: "gemma4:12b", summaryModelSize: "約7.6GB")
        }
        return Self(
            summaryModelID: "gemma4:e2b-it-qat",
            summaryModelSize: "約4.3GB"
        )
    }
}

extension SettingsServiceProtocol {
    func apply(_ effect: InitialSetupEffect) async {
        switch effect {
        case .saveStep(let step):
            await setInitialSetupStepRawValue(step.rawValue)
        case .selectWhisperModel(let id):
            await setSelectedWhisperModelID(id)
        case .selectSummaryModel(let id):
            await setSelectedSummaryModelID(id)
        case .setSkipsSummary(let value):
            await setSkipsSummary(value)
        }
    }
}

/// 初回セットアップの画面。手順と設定への書き込みの判断は InitialSetupFlow に任せ、
/// ここでは権限・ファイル・Ollama・ACP を読み取り、ダウンロードを始め、書き込みを順に反映する。
@MainActor
@Observable
final class InitialSetupViewModel {
    private(set) var flow: InitialSetupFlow
    var outputDirectoryPath = ""
    var hasMicrophonePermission = false
    var isRequestingPermissions = false
    private(set) var isCompleting = false

    var isOllamaAvailable = false
    var isOllamaAppInstalled = false
    var isOllamaCLIInstalled = false
    var isOllamaInstalled: Bool {
        isOllamaAppInstalled || isOllamaCLIInstalled
    }
    var isCheckingOllama = false
    private var ollamaErrorMessage: String?

    var summaryChoice: InitialSetupSummaryChoice = .ollama
    var acpAgentPreset: ACPAgentPreset = .claudeCode
    var acpCommand: String = ACPAgentPreset.claudeCode.defaultCommand
    var acpArguments: String = ACPAgentPreset.claudeCode.defaultArgumentsString
    var acpModelID: String = ""
    var isTestingACPConnection = false
    var acpConnectionTestSuccessMessage: String?
    var acpConnectionTestErrorMessage: String?

    var acpConfiguration: ACPSummaryConfiguration {
        ACPSummaryConfiguration(
            command: acpCommand,
            arguments: ACPSummaryConfiguration.parseArguments(acpArguments),
            modelID: acpModelID
        )
    }

    var summaryCompletionLabel: String {
        switch summaryChoice {
        case .skip:
            "要約: 作成しない（設定から変更できます）"
        case .acp:
            if acpAgentPreset == .custom {
                "要約: ACP（\(acpConfiguration.command)）"
            } else {
                "要約: ACP（\(acpAgentPreset.displayName)）"
            }
        case .ollama:
            "要約: \(recommendation.summaryModelID)"
        }
    }

    let recommendation: InitialSetupRecommendation

    private let settings: SettingsServiceProtocol
    private let whisperStore: WhisperModelStoreProtocol
    private let summaryService: SummaryServiceProtocol
    private let acpSummaryService: ACPSummaryService
    private let downloads: InitialSetupDownloads
    /// 設定への書き込みを、判断した順に 1 つずつ反映する
    @ObservationIgnored private var pendingWrites: Task<Void, Never>?
    @ObservationIgnored private var acpEditGeneration: UInt64 = 0
    @ObservationIgnored private var acpConnectionTestToken: UInt64 = 0
    @ObservationIgnored private var acpConnectionTestTask: Task<Void, Never>?

    convenience init() {
        self.init(
            settings: SettingsService(),
            whisperStore: WhisperModelStore.shared,
            summaryService: SummaryService(),
            acpSummaryService: ACPSummaryService(),
            downloads: .shared,
            recommendation: .currentMac
        )
    }

    init(
        settings: SettingsServiceProtocol,
        whisperStore: WhisperModelStoreProtocol,
        summaryService: SummaryServiceProtocol,
        acpSummaryService: ACPSummaryService = ACPSummaryService(),
        downloads: InitialSetupDownloads,
        recommendation: InitialSetupRecommendation
    ) {
        self.settings = settings
        self.whisperStore = whisperStore
        self.summaryService = summaryService
        self.acpSummaryService = acpSummaryService
        self.downloads = downloads
        self.recommendation = recommendation
        self.flow = InitialSetupFlow(
            whisperModelID: InitialSetupRecommendation.whisperModelID,
            summaryModelID: recommendation.summaryModelID
        )
    }

    var currentStep: InitialSetupStep { flow.step }
    var hasScreenCapturePermission: Bool { flow.hasScreenCapturePermission }
    var isWhisperModelInstalled: Bool { flow.isWhisperModelInstalled }
    var isSummaryModelInstalled: Bool { flow.isSummaryModelInstalled }
    var skipsSummary: Bool { summaryChoice == .skip || flow.skipsSummary }

    var isDownloadingWhisperModel: Bool { downloads.gate.isDownloadingWhisper }
    var whisperDownloadProgress: Double { downloads.whisperProgress }
    var whisperErrorMessage: String? { downloads.whisperErrorMessage }

    var isDownloadingSummaryModel: Bool { downloads.gate.isDownloadingSummary }
    var summaryDownloadProgress: Double? { downloads.summaryProgress }
    var summaryDownloadStatus: String { downloads.summaryStatus }
    var summaryErrorMessage: String? {
        downloads.summaryErrorMessage ?? ollamaErrorMessage
    }
    var requiresOllamaUpdate: Bool { downloads.requiresOllamaUpdate }

    var canMoveForward: Bool {
        if currentStep == .summaryModel {
            switch summaryChoice {
            case .ollama:
                return isSummaryModelInstalled
            case .acp:
                return acpConfiguration.isValid && !isTestingACPConnection
            case .skip:
                return true
            }
        }
        return flow.canMoveForward
    }

    var canMoveBack: Bool {
        currentStep != .welcome
            && !downloads.gate.isDownloading
            && !isTestingACPConnection
            && !isRequestingPermissions
            && !isCompleting
    }

    func load() async {
        flow.restore(savedStepRawValue: await settings.initialSetupStepRawValue)
        if let outputDirectory = await settings.outputDirectoryURL,
           Self.isExistingDirectory(outputDirectory) {
            outputDirectoryPath = outputDirectory.path
            flow.observeOutputDirectory(true)
        } else {
            outputDirectoryPath = ""
            flow.observeOutputDirectory(false)
        }
        let savedSkipsSummary = await settings.skipsSummary
        let savedProvider = await settings.summaryProvider
        acpAgentPreset = await settings.acpAgentPreset
        acpCommand = await settings.acpCommand
        acpArguments = await settings.acpArguments
        acpModelID = await settings.acpModelID
        if savedSkipsSummary {
            summaryChoice = .skip
        } else if savedProvider == .acp {
            summaryChoice = .acp
        } else {
            summaryChoice = .ollama
        }
        syncFlowSummaryState()
        refreshPermissionStatuses()
        await refreshWhisperModelStatus()
        await refreshOllamaStatus()
        followRunningDownloads()
    }

    func moveForward() {
        guard canMoveForward else { return }
        if currentStep == .summaryModel {
            syncFlowSummaryState()
            enqueueSummarySelectionPersistence()
        }
        write(flow.moveForward())
    }

    func moveBack() {
        guard canMoveBack else { return }
        write(flow.moveBack())
    }

    func selectSummaryChoice(_ choice: InitialSetupSummaryChoice) {
        cancelACPConnectionTest()
        summaryChoice = choice
        syncFlowSummaryState()
        enqueueSummarySelectionPersistence()
    }

    func selectACPAgentPreset(_ preset: ACPAgentPreset) {
        acpAgentPreset = preset
        if preset != .custom {
            acpCommand = preset.defaultCommand
            acpArguments = preset.defaultArgumentsString
        }
        acpEditGeneration &+= 1
        cancelACPConnectionTest()
        acpConnectionTestSuccessMessage = nil
        acpConnectionTestErrorMessage = nil
        syncFlowSummaryState()
        // .custom 選択時も含めて現在の command / arguments を明示保存し、UI と UserDefaults を一致させる。
        enqueueACPPersistence()
    }

    func updateACPCommand(_ command: String) {
        guard acpCommand != command else { return }
        acpCommand = command
        syncACPPresetFromCommandAndArguments()
        acpEditGeneration &+= 1
        cancelACPConnectionTest()
        acpConnectionTestSuccessMessage = nil
        acpConnectionTestErrorMessage = nil
        syncFlowSummaryState()
        enqueueACPPersistence()
    }

    func updateACPArguments(_ arguments: String) {
        guard acpArguments != arguments else { return }
        acpArguments = arguments
        syncACPPresetFromCommandAndArguments()
        acpEditGeneration &+= 1
        cancelACPConnectionTest()
        acpConnectionTestSuccessMessage = nil
        acpConnectionTestErrorMessage = nil
        syncFlowSummaryState()
        enqueueACPPersistence()
    }

    func updateACPModelID(_ modelID: String) {
        guard acpModelID != modelID else { return }
        acpModelID = modelID
        acpEditGeneration &+= 1
        cancelACPConnectionTest()
        acpConnectionTestSuccessMessage = nil
        acpConnectionTestErrorMessage = nil
        enqueueACPPersistence()
    }

    func testACPConnection() {
        guard !isTestingACPConnection else { return }
        acpConnectionTestToken &+= 1
        let token = acpConnectionTestToken
        let generation = acpEditGeneration
        let configuration = acpConfiguration
        isTestingACPConnection = true
        acpConnectionTestSuccessMessage = nil
        acpConnectionTestErrorMessage = nil

        acpConnectionTestTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.acpConnectionTestToken == token && self.acpEditGeneration == generation {
                    self.isTestingACPConnection = false
                    self.acpConnectionTestTask = nil
                }
            }
            do {
                let result = try await self.acpSummaryService.testConnection(
                    configuration: configuration
                )
                guard !Task.isCancelled,
                      self.acpConnectionTestToken == token,
                      self.acpEditGeneration == generation else { return }
                self.acpConnectionTestSuccessMessage = result.displaySummary
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled,
                      self.acpConnectionTestToken == token,
                      self.acpEditGeneration == generation else { return }
                self.acpConnectionTestErrorMessage = error.localizedDescription
            }
        }
    }

    func cancelACPConnectionTest() {
        acpConnectionTestToken &+= 1
        acpConnectionTestTask?.cancel()
        acpConnectionTestTask = nil
        isTestingACPConnection = false
    }

    /// 要約モデルを用意せずに、文字起こしだけで使い始める
    func skipSummaryModel() {
        guard !isDownloadingSummaryModel else { return }
        cancelACPConnectionTest()
        summaryChoice = .skip
        syncFlowSummaryState()
        write(flow.skipSummary())
    }

    /// 完了の操作。設定と環境を読み直し、そろっていれば true。
    /// 欠けていれば完了せず、欠けている最初の手順へ戻す。
    func complete() async -> Bool {
        guard currentStep == .complete, !isCompleting else { return false }
        isCompleting = true
        defer { isCompleting = false }

        await pendingWrites?.value
        refreshPermissionStatuses()
        let outputDirectory = await settings.outputDirectoryURL
        let savedSkipsSummary = await settings.skipsSummary
        let savedProvider = await settings.summaryProvider
        let acpConfig = await settings.acpSummaryConfiguration
        let isACPConfigured = (savedProvider == .acp) && acpConfig.isValid
        let installedSummaryModelIDs: [String]?
        if savedSkipsSummary || isACPConfigured {
            installedSummaryModelIDs = nil
        } else {
            installedSummaryModelIDs = try? await summaryService.fetchAvailableModelIDs()
        }
        let snapshot = InitialSetupSnapshot(
            hasOutputDirectory: outputDirectory.map(Self.isExistingDirectory) ?? false,
            hasScreenCapturePermission: CGPreflightScreenCaptureAccess(),
            isWhisperModelInstalled: await whisperStore.localFileURL(
                forModelID: InitialSetupRecommendation.whisperModelID
            ) != nil,
            installedSummaryModelIDs: installedSummaryModelIDs.map(Set.init),
            skipsSummary: savedSkipsSummary,
            isACPSummaryConfigured: isACPConfigured
        )
        outputDirectoryPath = snapshot.hasOutputDirectory ? outputDirectory?.path ?? "" : ""
        if !(savedSkipsSummary || isACPConfigured) {
            isOllamaAvailable = installedSummaryModelIDs != nil
        }
        write(flow.complete(snapshot))
        await pendingWrites?.value
        return flow.isFinished
    }

    func setOutputDirectory(_ url: URL) async {
        await settings.setOutputDirectory(url)
        outputDirectoryPath = url.path
        flow.observeOutputDirectory(true)
    }

    func requestScreenCapturePermission() async {
        isRequestingPermissions = true
        defer { isRequestingPermissions = false }

        if !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
        }
        refreshPermissionStatuses()
    }

    func requestMicrophonePermission() async {
        isRequestingPermissions = true
        defer { isRequestingPermissions = false }

        if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        refreshPermissionStatuses()
    }

    func refreshPermissionStatuses() {
        flow.observeScreenCapturePermission(CGPreflightScreenCaptureAccess())
        hasMicrophonePermission =
            AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    func downloadWhisperModel() async {
        downloads.startWhisperDownload(
            modelID: InitialSetupRecommendation.whisperModelID,
            store: whisperStore,
            settings: settings
        )
        await downloads.waitForWhisperDownload()
        await refreshWhisperModelStatus()
    }

    func cancelWhisperDownload() {
        downloads.cancelWhisperDownload()
    }

    func refreshOllamaStatus() async {
        guard !isCheckingOllama else { return }
        isCheckingOllama = true
        ollamaErrorMessage = nil
        defer { isCheckingOllama = false }

        let installation = OllamaInstallationDetector.detect()
        isOllamaAppInstalled = installation.hasGUIApp
        isOllamaCLIInstalled = installation.hasCLI
        do {
            let modelIDs = try await summaryService.fetchAvailableModelIDs()
            isOllamaAvailable = true
            let effects = flow.observeSummaryModels(Set(modelIDs))
            // ユーザーが明示的に「要約なし」または「ACP」を選んでいる最中は、
            // Ollama の背景チェックで skipsSummary を勝手に上書きしない。
            if summaryChoice == .ollama {
                write(effects)
            } else {
                write(effects.filter {
                    if case .setSkipsSummary = $0 { return false }
                    return true
                })
                syncFlowSummaryState()
            }
        } catch {
            isOllamaAvailable = false
            write(flow.observeSummaryModels(nil))
            syncFlowSummaryState()
            ollamaErrorMessage =
                "Ollamaに接続できません。Ollamaをインストールして起動してから、もう一度確認してください。"
        }
    }

    func launchOllama() async {
        guard let appURL = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: OllamaInstallationDetector.guiBundleIdentifier
        ) else {
            isOllamaAppInstalled = false
            ollamaErrorMessage = isOllamaCLIInstalled
                ? "CLI版Ollamaはターミナルで `ollama serve` または `brew services start ollama` を実行して起動してください。"
                : "Ollamaがまだインストールされていません。公式サイトからインストールしてください。"
            return
        }

        do {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            _ = try await NSWorkspace.shared.openApplication(
                at: appURL,
                configuration: configuration
            )
            try? await Task.sleep(for: .seconds(2))
            await refreshOllamaStatus()
        } catch {
            ollamaErrorMessage =
                "Ollamaを起動できませんでした: \(error.localizedDescription)"
        }
    }

    func downloadSummaryModel() async {
        guard isOllamaAvailable else { return }
        summaryChoice = .ollama
        enqueueSummarySelectionPersistence()
        downloads.startSummaryPull(
            modelID: recommendation.summaryModelID,
            summaryService: summaryService,
            settings: settings
        )
        await downloads.waitForSummaryPull()
        await refreshOllamaStatus()
    }

    private func syncFlowSummaryState() {
        flow.observeSkipsSummary(summaryChoice == .skip)
        flow.observeACPSummaryConfigured(summaryChoice == .acp && acpConfiguration.isValid)
    }

    private func syncACPPresetFromCommandAndArguments() {
        let matched = ACPAgentPreset.matching(
            command: acpCommand,
            arguments: ACPSummaryConfiguration.parseArguments(acpArguments)
        )
        if acpAgentPreset != matched {
            acpAgentPreset = matched
        }
    }

    private func enqueueACPPersistence() {
        let preset = acpAgentPreset
        let command = acpCommand
        let arguments = acpArguments
        let modelID = acpModelID
        enqueueWrite { settings in
            await settings.setACPAgentPreset(preset)
            await settings.setACPCommand(command)
            await settings.setACPArguments(arguments)
            await settings.setACPModelID(modelID)
        }
    }

    private func enqueueSummarySelectionPersistence() {
        let choice = summaryChoice
        let preset = acpAgentPreset
        let command = acpCommand
        let arguments = acpArguments
        let modelID = acpModelID
        enqueueWrite { settings in
            switch choice {
            case .ollama:
                await settings.setSkipsSummary(false)
                await settings.setSummaryProvider(.ollama)
            case .acp:
                await settings.setSkipsSummary(false)
                await settings.setSummaryProvider(.acp)
                await settings.setACPAgentPreset(preset)
                await settings.setACPCommand(command)
                await settings.setACPArguments(arguments)
                await settings.setACPModelID(modelID)
            case .skip:
                await settings.setSkipsSummary(true)
            }
        }
    }

    private func refreshWhisperModelStatus() async {
        let installed = await whisperStore.localFileURL(
            forModelID: InitialSetupRecommendation.whisperModelID
        ) != nil
        write(flow.observeWhisperModel(installed: installed))
    }

    /// 画面を閉じて開き直したとき、裏で続いているダウンロードの終わりを画面に反映する
    private func followRunningDownloads() {
        if downloads.gate.isDownloadingWhisper {
            Task { [weak self] in
                await self?.downloads.waitForWhisperDownload()
                await self?.refreshWhisperModelStatus()
            }
        }
        if downloads.gate.isDownloadingSummary {
            Task { [weak self] in
                await self?.downloads.waitForSummaryPull()
                await self?.refreshOllamaStatus()
            }
        }
    }

    private func write(_ effects: [InitialSetupEffect]) {
        guard !effects.isEmpty else { return }
        enqueueWrite { settings in
            for effect in effects {
                await settings.apply(effect)
            }
        }
    }

    private func enqueueWrite(
        _ operation: @escaping @Sendable (SettingsServiceProtocol) async -> Void
    ) {
        let previous = pendingWrites
        let settings = settings
        pendingWrites = Task {
            await previous?.value
            await operation(settings)
        }
    }

    private static func isExistingDirectory(_ url: URL) -> Bool {
        let isAccessing = url.startAccessingSecurityScopedResource()
        defer {
            if isAccessing { url.stopAccessingSecurityScopedResource() }
        }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }
}

/// オンボーディングのモデルのダウンロード。画面 (ViewModel) を閉じても続くので、
/// アプリで 1 つだけ持ち、開き直した画面が同じダウンロードの進み具合を表示する。
@MainActor
@Observable
final class InitialSetupDownloads {
    static let shared = InitialSetupDownloads()

    private(set) var gate = InitialSetupDownloadGate()
    private(set) var whisperProgress = 0.0
    private(set) var whisperErrorMessage: String?
    private(set) var summaryProgress: Double?
    private(set) var summaryStatus = ""
    private(set) var summaryErrorMessage: String?
    private(set) var requiresOllamaUpdate = false

    private let whisperDownloader = WhisperModelDownloader()
    private var whisperTask: Task<Void, Never>?
    private var summaryTask: Task<Void, Never>?

    func startWhisperDownload(
        modelID: String,
        store: WhisperModelStoreProtocol,
        settings: SettingsServiceProtocol
    ) {
        guard gate.begin(.whisper) else { return }
        whisperProgress = 0
        whisperErrorMessage = nil
        whisperTask = Task { [weak self] in
            guard let self else { return }
            let (progressStream, progressContinuation) = AsyncStream.makeStream(
                of: Double.self
            )
            let progressTask = Task { [weak self] in
                for await progress in progressStream {
                    self?.whisperProgress = progress
                }
            }
            do {
                try await whisperDownloader.download(
                    modelID: modelID,
                    store: store,
                    progressHandler: { progress in
                        progressContinuation.yield(progress)
                    }
                )
                for effect in InitialSetupFlow.whisperModelDownloaded(modelID) {
                    await settings.apply(effect)
                }
                whisperProgress = 1
            } catch let error where Self.isCancellation(error) {
                // キャンセルはエラーとして表示しない
            } catch {
                whisperErrorMessage = error.localizedDescription
            }
            progressContinuation.finish()
            progressTask.cancel()
            gate.end(.whisper)
            whisperTask = nil
        }
    }

    func waitForWhisperDownload() async {
        await whisperTask?.value
    }

    func cancelWhisperDownload() {
        whisperDownloader.cancel()
    }

    func startSummaryPull(
        modelID: String,
        summaryService: SummaryServiceProtocol,
        settings: SettingsServiceProtocol
    ) {
        guard gate.begin(.summary) else { return }
        summaryProgress = nil
        summaryStatus = "ダウンロードを開始しています…"
        summaryErrorMessage = nil
        requiresOllamaUpdate = false
        summaryTask = Task { [weak self] in
            guard let self else { return }
            let (progressStream, progressContinuation) = AsyncStream.makeStream(
                of: OllamaModelPullProgress.self
            )
            let progressTask = Task { [weak self] in
                for await progress in progressStream {
                    self?.summaryStatus = progress.status
                    self?.summaryProgress = progress.fractionCompleted
                }
            }
            do {
                try await summaryService.pullModel(
                    modelID: modelID,
                    progressHandler: { progress in
                        progressContinuation.yield(progress)
                    }
                )
                for effect in InitialSetupFlow.summaryModelPulled(modelID) {
                    await settings.apply(effect)
                }
                await settings.setSummaryProvider(.ollama)
                summaryProgress = 1
                summaryStatus = "ダウンロードが完了しました"
            } catch let error where Self.isCancellation(error) {
                // キャンセルはエラーとして表示しない
            } catch SummaryError.ollamaUpdateRequired {
                requiresOllamaUpdate = true
                summaryErrorMessage = SummaryError
                    .ollamaUpdateRequired
                    .localizedDescription
            } catch {
                summaryErrorMessage = error.localizedDescription
            }
            progressContinuation.finish()
            progressTask.cancel()
            gate.end(.summary)
            summaryTask = nil
        }
    }

    func waitForSummaryPull() async {
        await summaryTask?.value
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }
}
