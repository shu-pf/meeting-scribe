//
//  SettingsViewModel.swift
//  MeetingScribe
//

import Combine
import Foundation
import ServiceManagement
import SwiftUI

@MainActor
final class SettingsViewModel: ObservableObject {
    @Published var outputDirectoryPath: String = ""
    @Published var selectedWhisperModelID: String = ""
    @Published var selectedSummaryModelID: String = ""
    @Published var summaryProvider: SummaryProvider = .ollama
    @Published var acpAgentPreset: ACPAgentPreset = .claudeCode
    @Published var acpCommand: String = ACPAgentPreset.claudeCode.defaultCommand
    @Published var acpArguments: String = ACPAgentPreset.claudeCode.defaultArgumentsString
    @Published var acpModelID: String = ""
    @Published var isTestingACPConnection: Bool = false
    @Published var acpConnectionTestSuccessMessage: String?
    @Published var acpConnectionTestErrorMessage: String?
    @Published var skipsSummary: Bool = false
    @Published var microphoneRecordingPreference: MicrophoneRecordingPreference =
        .askEveryTime
    @Published var launchAtLogin: Bool = false
    @Published var whisperModelIDs: [String] = []
    @Published var summaryModelIDs: [String] = []

    /// Picker 用: 現在選択中のモデルがリストに無い場合でも含める
    var summaryModelPickerIDs: [String] {
        let selected = selectedSummaryModelID
        if selected.isEmpty || summaryModelIDs.contains(selected) {
            return summaryModelIDs
        }
        return [selected] + summaryModelIDs
    }
    @Published var showWhisperModelDownloadSheet: Bool = false
    @Published var hasElevenLabsAPIKey: Bool = false
    @Published var elevenLabsAPIKeyInput: String = ""

    var isCloudTranscriptionSelected: Bool {
        ElevenLabsScribe.isCloudModel(selectedWhisperModelID)
    }

    /// 「要約を作成する」トグル用の肯定表現（保存キー `skipsSummary` の反転）。
    var isSummaryEnabled: Bool {
        !skipsSummary
    }

    var acpConfiguration: ACPSummaryConfiguration {
        ACPSummaryConfiguration(
            command: acpCommand,
            arguments: ACPSummaryConfiguration.parseArguments(acpArguments),
            modelID: acpModelID
        )
    }

    private let settings: SettingsServiceProtocol
    private let whisperModelStore: WhisperModelStoreProtocol
    private let summaryService: SummaryServiceProtocol
    private let acpSummaryService: ACPSummaryService
    private let notificationCenter: NotificationCenter
    private var acpEditGeneration: UInt64 = 0
    private var skipsSummaryEditGeneration: UInt64 = 0
    private var acpConnectionTestToken: UInt64 = 0
    private var acpPersistenceTask: Task<Void, Never>?
    private var skipsSummaryPersistenceTask: Task<Void, Never>?
    private var acpConnectionTestTask: Task<Void, Never>?
    private var settingsObserverCancellable: AnyCancellable?

    init(
        settings: SettingsServiceProtocol? = nil,
        whisperModelStore: WhisperModelStoreProtocol,
        summaryService: SummaryServiceProtocol? = nil,
        acpSummaryService: ACPSummaryService = ACPSummaryService(),
        notificationCenter: NotificationCenter = .default
    ) {
        self.settings = settings ?? SettingsService(notificationCenter: notificationCenter)
        self.whisperModelStore = whisperModelStore
        self.summaryService = summaryService ?? SummaryService()
        self.acpSummaryService = acpSummaryService
        self.notificationCenter = notificationCenter
        self.settingsObserverCancellable = notificationCenter
            .publisher(for: .meetingScribeSettingsDidChange)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    await self?.syncSkipsSummaryFromSettings()
                }
            }
    }

    func load() async {
        let skipsGenerationBeforeLoad = skipsSummaryEditGeneration
        if let url = await settings.outputDirectoryURL {
            outputDirectoryPath = url.path
        } else {
            outputDirectoryPath = ""
        }
        selectedWhisperModelID = await settings.selectedWhisperModelID ?? ""
        selectedSummaryModelID = await settings.selectedSummaryModelID ?? ""
        summaryProvider = await settings.summaryProvider
        acpAgentPreset = await settings.acpAgentPreset
        acpCommand = await settings.acpCommand
        acpArguments = await settings.acpArguments
        acpModelID = await settings.acpModelID
        let loadedSkipsSummary = await settings.skipsSummary
        if skipsSummaryPersistenceTask == nil,
           skipsSummaryEditGeneration == skipsGenerationBeforeLoad {
            skipsSummary = loadedSkipsSummary
        }
        microphoneRecordingPreference =
            await settings.microphoneRecordingPreference
        if #available(macOS 13.0, *) {
            let enabled = SMAppService.mainApp.status == .enabled
            launchAtLogin = enabled
            await settings.setLaunchAtLogin(enabled)
        } else {
            launchAtLogin = await settings.launchAtLogin
        }
        whisperModelIDs = await whisperModelStore.downloadedModelIDs()
        hasElevenLabsAPIKey = ElevenLabsAPIKeyStore.hasKey
        do {
            summaryModelIDs = try await summaryService.fetchAvailableModelIDs()
        } catch {
            summaryModelIDs = []
        }
    }

    /// 文字起こしモデルが未設定のときは true（初回ダイアログ表示用）
    func shouldShowWhisperModelDownloadSheet() async -> Bool {
        guard let selected = await settings.selectedWhisperModelID,
              !selected.isEmpty else {
            return true
        }
        if ElevenLabsScribe.isCloudModel(selected) {
            return false
        }
        return await whisperModelStore.localFileURL(forModelID: selected) == nil
    }

    func saveElevenLabsAPIKey() {
        guard ElevenLabsAPIKeyStore.save(elevenLabsAPIKeyInput) else { return }
        elevenLabsAPIKeyInput = ""
        hasElevenLabsAPIKey = ElevenLabsAPIKeyStore.hasKey
    }

    func deleteElevenLabsAPIKey() {
        ElevenLabsAPIKeyStore.delete()
        hasElevenLabsAPIKey = false
    }

    func setOutputDirectory(_ url: URL) async {
        await settings.setOutputDirectory(url)
        outputDirectoryPath = url.path
    }

    func clearOutputDirectory() async {
        await settings.setOutputDirectory(nil)
        outputDirectoryPath = ""
    }

    func setSelectedWhisperModelID(_ id: String) async {
        await settings.setSelectedWhisperModelID(id.isEmpty ? nil : id)
        selectedWhisperModelID = id
    }

    func setSelectedSummaryModelID(_ id: String) async {
        await settings.setSelectedSummaryModelID(id.isEmpty ? nil : id)
        selectedSummaryModelID = id
    }

    func setSummaryProvider(_ provider: SummaryProvider) async {
        cancelACPConnectionTest()
        await settings.setSummaryProvider(provider)
        summaryProvider = provider
    }

    func selectACPAgentPreset(_ preset: ACPAgentPreset) {
        acpAgentPreset = preset
        if preset != .custom {
            acpCommand = preset.defaultCommand
            acpArguments = preset.defaultArgumentsString
        }
        acpEditGeneration &+= 1
        cancelACPConnectionTest()
        clearACPConnectionTestStatus()
        // .custom 選択時も含めて現在の command / arguments を明示保存し、UI と UserDefaults を一致させる。
        enqueueACPPersistence()
    }

    func updateACPCommand(_ command: String) {
        guard acpCommand != command else { return }
        acpCommand = command
        syncACPPresetFromCommandAndArguments()
        acpEditGeneration &+= 1
        cancelACPConnectionTest()
        clearACPConnectionTestStatus()
        enqueueACPPersistence()
    }

    func updateACPArguments(_ arguments: String) {
        guard acpArguments != arguments else { return }
        acpArguments = arguments
        syncACPPresetFromCommandAndArguments()
        acpEditGeneration &+= 1
        cancelACPConnectionTest()
        clearACPConnectionTestStatus()
        enqueueACPPersistence()
    }

    func updateACPModelID(_ modelID: String) {
        guard acpModelID != modelID else { return }
        acpModelID = modelID
        acpEditGeneration &+= 1
        cancelACPConnectionTest()
        clearACPConnectionTestStatus()
        enqueueACPPersistence()
    }

    func testACPConnection() {
        guard !isTestingACPConnection else { return }
        acpConnectionTestToken &+= 1
        let token = acpConnectionTestToken
        let generation = acpEditGeneration
        let configuration = acpConfiguration
        isTestingACPConnection = true
        clearACPConnectionTestStatus()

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

    private func enqueueACPPersistence() {
        let preset = acpAgentPreset
        let command = acpCommand
        let arguments = acpArguments
        let modelID = acpModelID
        let previous = acpPersistenceTask
        acpPersistenceTask = Task { [settings] in
            await previous?.value
            await settings.setACPAgentPreset(preset)
            await settings.setACPCommand(command)
            await settings.setACPArguments(arguments)
            await settings.setACPModelID(modelID)
        }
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

    private func clearACPConnectionTestStatus() {
        acpConnectionTestSuccessMessage = nil
        acpConnectionTestErrorMessage = nil
    }

    func updateSummaryEnabled(_ enabled: Bool) {
        updateSkipsSummary(!enabled)
    }

    func setSummaryEnabled(_ enabled: Bool) async {
        await setSkipsSummary(!enabled)
    }

    func updateSkipsSummary(_ value: Bool) {
        if value {
            cancelACPConnectionTest()
            clearACPConnectionTestStatus()
        }
        skipsSummary = value
        skipsSummaryEditGeneration &+= 1
        let previous = skipsSummaryPersistenceTask
        let generation = skipsSummaryEditGeneration
        skipsSummaryPersistenceTask = Task { [weak self, settings] in
            await previous?.value
            await settings.setSkipsSummary(value)
            await MainActor.run {
                if self?.skipsSummaryEditGeneration == generation {
                    self?.skipsSummaryPersistenceTask = nil
                }
            }
        }
    }

    func setSkipsSummary(_ value: Bool) async {
        updateSkipsSummary(value)
        await skipsSummaryPersistenceTask?.value
    }

    private func syncSkipsSummaryFromSettings() async {
        guard skipsSummaryPersistenceTask == nil else { return }
        let generationBeforeRead = skipsSummaryEditGeneration
        let latest = await settings.skipsSummary
        guard skipsSummaryEditGeneration == generationBeforeRead,
              skipsSummaryPersistenceTask == nil else { return }
        if skipsSummary != latest {
            skipsSummary = latest
        }
    }

    func setMicrophoneRecordingPreference(
        _ preference: MicrophoneRecordingPreference
    ) async {
        await settings.setMicrophoneRecordingPreference(preference)
        microphoneRecordingPreference = preference
    }

    func setLaunchAtLogin(_ enabled: Bool) async {
        if #available(macOS 13.0, *) {
            if enabled {
                try? SMAppService.mainApp.register()
            } else {
                try? await SMAppService.mainApp.unregister()
            }
        }
        await settings.setLaunchAtLogin(enabled)
        launchAtLogin = enabled
    }
}
