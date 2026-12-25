//
//  SettingsService.swift
//  MeetingScribe
//

import Foundation

enum MicrophoneRecordingPreference: String, CaseIterable, Identifiable, Sendable {
    case askEveryTime
    case alwaysInclude
    case neverInclude

    var id: Self { self }

    var title: String {
        switch self {
        case .askEveryTime:
            "録画開始前に毎回確認"
        case .alwaysInclude:
            "常に自分の声を含める"
        case .neverInclude:
            "常に自分の声を含めない"
        }
    }

    var explanation: String {
        switch self {
        case .askEveryTime:
            "録画を開始するたびに、マイク音声を含めるか確認します。"
        case .alwaysInclude:
            "Teamsなどのミュート状態に関係なく、Macのマイク音声を録音します。"
        case .neverInclude:
            "システム音声だけを録音し、Macのマイクは使用しません。"
        }
    }
}

protocol SettingsServiceProtocol: Sendable {
    var outputDirectoryURL: URL? { get async }
    func setOutputDirectory(_ url: URL?) async
    var selectedWhisperModelID: String? { get async }
    func setSelectedWhisperModelID(_ id: String?) async
    var selectedSummaryModelID: String? { get async }
    func setSelectedSummaryModelID(_ id: String?) async
    var summaryProvider: SummaryProvider { get async }
    func setSummaryProvider(_ provider: SummaryProvider) async
    var acpAgentPreset: ACPAgentPreset { get async }
    func setACPAgentPreset(_ preset: ACPAgentPreset) async
    var acpCommand: String { get async }
    func setACPCommand(_ command: String) async
    var acpArguments: String { get async }
    func setACPArguments(_ arguments: String) async
    var acpModelID: String { get async }
    func setACPModelID(_ modelID: String) async
    /// オンのとき、録画後の処理を文字起こしまでで終える
    var skipsSummary: Bool { get async }
    func setSkipsSummary(_ value: Bool) async
    var launchAtLogin: Bool { get async }
    func setLaunchAtLogin(_ enabled: Bool) async
    var hasSeenFirstLaunchGuidance: Bool { get async }
    func setHasSeenFirstLaunchGuidance(_ value: Bool) async
    var initialSetupStepRawValue: Int { get async }
    func setInitialSetupStepRawValue(_ value: Int) async
    var microphoneRecordingPreference: MicrophoneRecordingPreference { get async }
    func setMicrophoneRecordingPreference(
        _ preference: MicrophoneRecordingPreference
    ) async
}

extension SettingsServiceProtocol {
    var acpSummaryConfiguration: ACPSummaryConfiguration {
        get async {
            let command = await acpCommand
            let argsText = await acpArguments
            let modelID = await acpModelID
            return ACPSummaryConfiguration(
                command: command,
                arguments: ACPSummaryConfiguration.parseArguments(argsText),
                modelID: modelID
            )
        }
    }
}

extension Notification.Name {
    /// `SettingsService` が設定値を保存したときに送る通知。
    nonisolated static let meetingScribeSettingsDidChange = Notification.Name(
        "com.shu-pf.MeetingScribe.settingsDidChange"
    )
}

final class SettingsService: SettingsServiceProtocol {
    private let defaults: UserDefaults
    private let notificationCenter: NotificationCenter

    init(
        defaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default
    ) {
        self.defaults = defaults
        self.notificationCenter = notificationCenter
    }

    private func notifySettingsChanged() {
        notificationCenter.post(name: .meetingScribeSettingsDidChange, object: nil)
    }

    private enum Keys {
        static let outputDirectoryPath = "outputDirectoryPath"
        static let outputDirectoryBookmark = "outputDirectoryBookmark"
        static let selectedWhisperModelID = "selectedWhisperModelID"
        static let selectedSummaryModelID = "selectedSummaryModelID"
        static let summaryProvider = "summaryProvider"
        static let acpAgentPreset = "acpAgentPreset"
        static let acpCommand = "acpCommand"
        static let acpArguments = "acpArguments"
        static let acpModelID = "acpModelID"
        static let skipsSummary = "skipsSummary"
        static let launchAtLogin = "launchAtLogin"
        static let hasSeenFirstLaunchGuidance = "hasSeenFirstLaunchGuidance"
        static let initialSetupStepRawValue = "initialSetupStepRawValue"
        static let microphoneRecordingPreference = "microphoneRecordingPreference"
    }

    var outputDirectoryURL: URL? {
        get async {
            if let bookmarkData = defaults.data(forKey: Keys.outputDirectoryBookmark) {
                var isStale = false
                do {
                    let url = try URL(
                        resolvingBookmarkData: bookmarkData,
                        options: [.withSecurityScope],
                        relativeTo: nil,
                        bookmarkDataIsStale: &isStale
                    )
                    if isStale {
                        try? persistOutputDirectoryBookmark(url: url)
                    }
                    return url
                } catch {
                    return defaults.string(forKey: Keys.outputDirectoryPath).map { URL(fileURLWithPath: $0) }
                }
            }
            if let path = defaults.string(forKey: Keys.outputDirectoryPath) {
                return URL(fileURLWithPath: path)
            }
            return nil
        }
    }

    func setOutputDirectory(_ url: URL?) async {
        guard let url = url else {
            defaults.removeObject(forKey: Keys.outputDirectoryPath)
            defaults.removeObject(forKey: Keys.outputDirectoryBookmark)
            notifySettingsChanged()
            return
        }
        defaults.set(url.path, forKey: Keys.outputDirectoryPath)
        try? persistOutputDirectoryBookmark(url: url)
        notifySettingsChanged()
    }

    private func persistOutputDirectoryBookmark(url: URL) throws {
        let data = try url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        defaults.set(data, forKey: Keys.outputDirectoryBookmark)
    }

    var selectedWhisperModelID: String? {
        get async { defaults.string(forKey: Keys.selectedWhisperModelID) }
    }

    func setSelectedWhisperModelID(_ id: String?) async {
        if let id = id { defaults.set(id, forKey: Keys.selectedWhisperModelID) }
        else { defaults.removeObject(forKey: Keys.selectedWhisperModelID) }
        notifySettingsChanged()
    }

    var selectedSummaryModelID: String? {
        get async { defaults.string(forKey: Keys.selectedSummaryModelID) }
    }

    func setSelectedSummaryModelID(_ id: String?) async {
        if let id = id { defaults.set(id, forKey: Keys.selectedSummaryModelID) }
        else { defaults.removeObject(forKey: Keys.selectedSummaryModelID) }
        notifySettingsChanged()
    }

    var summaryProvider: SummaryProvider {
        get async {
            guard let rawValue = defaults.string(forKey: Keys.summaryProvider),
                  let provider = SummaryProvider(rawValue: rawValue) else {
                return .ollama
            }
            return provider
        }
    }

    func setSummaryProvider(_ provider: SummaryProvider) async {
        defaults.set(provider.rawValue, forKey: Keys.summaryProvider)
        notifySettingsChanged()
    }

    var acpAgentPreset: ACPAgentPreset {
        get async {
            guard let rawValue = defaults.string(forKey: Keys.acpAgentPreset),
                  let preset = ACPAgentPreset(rawValue: rawValue) else {
                return .claudeCode
            }
            return preset
        }
    }

    func setACPAgentPreset(_ preset: ACPAgentPreset) async {
        defaults.set(preset.rawValue, forKey: Keys.acpAgentPreset)
        notifySettingsChanged()
    }

    var acpCommand: String {
        get async {
            if let stored = defaults.string(forKey: Keys.acpCommand) {
                return stored
            }
            return await acpAgentPreset.defaultCommand
        }
    }

    func setACPCommand(_ command: String) async {
        defaults.set(command, forKey: Keys.acpCommand)
        notifySettingsChanged()
    }

    var acpArguments: String {
        get async {
            if let stored = defaults.string(forKey: Keys.acpArguments) {
                return stored
            }
            return await acpAgentPreset.defaultArgumentsString
        }
    }

    func setACPArguments(_ arguments: String) async {
        defaults.set(arguments, forKey: Keys.acpArguments)
        notifySettingsChanged()
    }

    var acpModelID: String {
        get async {
            defaults.string(forKey: Keys.acpModelID) ?? ""
        }
    }

    func setACPModelID(_ modelID: String) async {
        defaults.set(modelID, forKey: Keys.acpModelID)
        notifySettingsChanged()
    }

    var skipsSummary: Bool {
        get async { defaults.bool(forKey: Keys.skipsSummary) }
    }

    func setSkipsSummary(_ value: Bool) async {
        defaults.set(value, forKey: Keys.skipsSummary)
        notifySettingsChanged()
    }

    var launchAtLogin: Bool {
        get async { defaults.bool(forKey: Keys.launchAtLogin) }
    }

    func setLaunchAtLogin(_ enabled: Bool) async {
        defaults.set(enabled, forKey: Keys.launchAtLogin)
        notifySettingsChanged()
    }

    static var hasSeenFirstLaunchGuidanceSynchronously: Bool {
        UserDefaults.standard.bool(forKey: Keys.hasSeenFirstLaunchGuidance)
    }

    var hasSeenFirstLaunchGuidance: Bool {
        get async { defaults.bool(forKey: Keys.hasSeenFirstLaunchGuidance) }
    }

    func setHasSeenFirstLaunchGuidance(_ value: Bool) async {
        defaults.set(value, forKey: Keys.hasSeenFirstLaunchGuidance)
    }

    var initialSetupStepRawValue: Int {
        get async { defaults.integer(forKey: Keys.initialSetupStepRawValue) }
    }

    func setInitialSetupStepRawValue(_ value: Int) async {
        defaults.set(value, forKey: Keys.initialSetupStepRawValue)
    }

    var microphoneRecordingPreference: MicrophoneRecordingPreference {
        get async {
            guard let rawValue = defaults.string(
                forKey: Keys.microphoneRecordingPreference
            ) else {
                return .askEveryTime
            }
            return MicrophoneRecordingPreference(rawValue: rawValue)
                ?? .askEveryTime
        }
    }

    func setMicrophoneRecordingPreference(
        _ preference: MicrophoneRecordingPreference
    ) async {
        defaults.set(
            preference.rawValue,
            forKey: Keys.microphoneRecordingPreference
        )
        notifySettingsChanged()
    }
}
