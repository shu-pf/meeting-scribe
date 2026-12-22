// 初回セットアップの補助ロジック（Sentry 遅延初期化ポリシー、Ollama GUI/CLI 検出、
// 保存先フォルダの存在確認付き読み込み）を検証する。
// 実行: ./scripts/run_checks.sh initial_setup_helpers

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

private actor StubSettingsService: SettingsServiceProtocol {
    var outputDirectoryURL: URL?
    var selectedWhisperModelID: String?
    var selectedSummaryModelID: String?
    var summaryProvider: SummaryProvider = .ollama
    var acpAgentPreset: ACPAgentPreset = .claudeCode
    var acpCommand: String = ACPAgentPreset.claudeCode.defaultCommand
    var acpArguments: String = ACPAgentPreset.claudeCode.defaultArgumentsString
    var acpModelID: String = ""
    var skipsSummary: Bool = false
    var launchAtLogin: Bool = false
    var hasSeenFirstLaunchGuidance: Bool = false
    var initialSetupStepRawValue: Int = 0
    var microphoneRecordingPreference: MicrophoneRecordingPreference = .askEveryTime

    func setOutputDirectory(_ url: URL?) async { outputDirectoryURL = url }
    func setSelectedWhisperModelID(_ id: String?) async { selectedWhisperModelID = id }
    func setSelectedSummaryModelID(_ id: String?) async { selectedSummaryModelID = id }
    func setSummaryProvider(_ provider: SummaryProvider) async { summaryProvider = provider }
    func setACPAgentPreset(_ preset: ACPAgentPreset) async { acpAgentPreset = preset }
    func setACPCommand(_ command: String) async { acpCommand = command }
    func setACPArguments(_ arguments: String) async { acpArguments = arguments }
    func setACPModelID(_ modelID: String) async { acpModelID = modelID }
    func setSkipsSummary(_ value: Bool) async { skipsSummary = value }
    func setLaunchAtLogin(_ enabled: Bool) async { launchAtLogin = enabled }
    func setHasSeenFirstLaunchGuidance(_ value: Bool) async { hasSeenFirstLaunchGuidance = value }
    func setInitialSetupStepRawValue(_ value: Int) async { initialSetupStepRawValue = value }
    func setMicrophoneRecordingPreference(_ preference: MicrophoneRecordingPreference) async {
        microphoneRecordingPreference = preference
    }
}

private final class StubWhisperModelStore: WhisperModelStoreProtocol {
    let downloadableModelIDs: [String] = ["large-v3-turbo"]
    func modelsDirectoryURL() throws -> URL { FileManager.default.temporaryDirectory }
    func downloadedModelIDs() async -> [String] { [] }
    func downloadURL(forModelID modelID: String) -> URL? { nil }
    func localFileURL(forModelID modelID: String) async -> URL? { nil }
}

private struct StubSummaryService: SummaryServiceProtocol {
    func fetchAvailableModelIDs() async throws -> [String] {
        throw URLError(.cannotConnectToHost)
    }
    func pullModel(
        modelID: String,
        progressHandler: @Sendable @escaping (OllamaModelPullProgress) -> Void
    ) async throws {}
    func summarize(transcript: String, modelID: String) async throws -> SummarizeResult {
        SummarizeResult(title: "", body: "")
    }
}

@main
struct InitialSetupHelpersCheck {
    @MainActor
    static func main() async {
        testErrorReportingPreference()
        testOllamaInstallationDetector()
        await testInitialSetupLoadChecksExistingOutputDirectory()
        print("OK: initial_setup_helpers all passed")
    }

    private static func testErrorReportingPreference() {
        let suiteName = "com.shu-pf.MeetingScribe.test.error-reporting.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            fail("Failed to create isolated UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 未選択時: 利用可能なら UI 初期値は true だが、defaults には書き込まない
        assertEqual(ErrorReportingPreference.hasChosen(in: defaults), false, "unchosen hasChosen")
        assertEqual(ErrorReportingPreference.isEnabled(in: defaults), false, "unchosen isEnabled")
        assertEqual(
            ErrorReportingPreference.initialSetupDefaultSelection(isAvailable: true, in: defaults),
            true,
            "unchosen default selection when available"
        )
        assertEqual(
            ErrorReportingPreference.hasChosen(in: defaults),
            false,
            "reading default selection must not persist choice"
        )

        // DSN 非設定時: false を返す
        assertEqual(
            ErrorReportingPreference.initialSetupDefaultSelection(isAvailable: false, in: defaults),
            false,
            "unavailable default selection"
        )

        // 明示的にオフを選んだ場合: false を維持
        defaults.set(false, forKey: ErrorReportingPreference.key)
        assertEqual(ErrorReportingPreference.hasChosen(in: defaults), true, "explicit false hasChosen")
        assertEqual(
            ErrorReportingPreference.initialSetupDefaultSelection(isAvailable: true, in: defaults),
            false,
            "explicit false selection"
        )

        // 明示的にオンを選んだ場合: true を維持
        defaults.set(true, forKey: ErrorReportingPreference.key)
        assertEqual(
            ErrorReportingPreference.initialSetupDefaultSelection(isAvailable: true, in: defaults),
            true,
            "explicit true selection"
        )
    }

    private static func testOllamaInstallationDetector() {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
            .appendingPathComponent("MeetingScribe-ollama-detect-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } catch {
            fail("Failed to create temp dir: \(error)")
        }
        defer { try? fm.removeItem(at: tempDir) }

        let execURL = tempDir.appendingPathComponent("ollama")
        let nonExecURL = tempDir.appendingPathComponent("ollama-nonexec")
        fm.createFile(
            atPath: execURL.path,
            contents: Data("#!/bin/sh\n".utf8),
            attributes: [.posixPermissions: 0o755]
        )
        fm.createFile(
            atPath: nonExecURL.path,
            contents: Data("not executable".utf8),
            attributes: [.posixPermissions: 0o644]
        )

        // 未導入
        let noneStatus = OllamaInstallationDetector.detect(
            hasGUIApp: { false },
            candidateCLIPaths: [tempDir.appendingPathComponent("missing").path, nonExecURL.path],
            fileManager: fm
        )
        assertEqual(noneStatus, OllamaInstallationStatus(hasGUIApp: false, hasCLI: false), "none installed")
        assertEqual(noneStatus.isInstalled, false, "none isInstalled")

        // CLI のみ導入（Homebrew CLI 版）
        let cliOnly = OllamaInstallationDetector.detect(
            hasGUIApp: { false },
            candidateCLIPaths: [execURL.path],
            fileManager: fm
        )
        assertEqual(cliOnly, OllamaInstallationStatus(hasGUIApp: false, hasCLI: true), "cli only")
        assertEqual(cliOnly.isInstalled, true, "cli only isInstalled")

        // GUI のみ導入
        let guiOnly = OllamaInstallationDetector.detect(
            hasGUIApp: { true },
            candidateCLIPaths: [tempDir.appendingPathComponent("missing").path],
            fileManager: fm
        )
        assertEqual(guiOnly, OllamaInstallationStatus(hasGUIApp: true, hasCLI: false), "gui only")
        assertEqual(guiOnly.isInstalled, true, "gui only isInstalled")

        // 環境変数 PATH からの検出
        let viaPath = OllamaInstallationDetector.detect(
            hasGUIApp: { false },
            candidateCLIPaths: nil,
            environmentPath: tempDir.path,
            fileManager: fm
        )
        assertEqual(viaPath.hasCLI, true, "detect CLI from PATH")
    }

    @MainActor
    private static func testInitialSetupLoadChecksExistingOutputDirectory() async {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
            .appendingPathComponent("MeetingScribe-setup-dir-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } catch {
            fail("Failed to create temp dir: \(error)")
        }
        defer { try? fm.removeItem(at: tempDir) }

        // 1. 存在するディレクトリが設定されている場合は有効として読み込む
        let existingSettings = StubSettingsService()
        await existingSettings.setInitialSetupStepRawValue(InitialSetupStep.outputDirectory.rawValue)
        await existingSettings.setOutputDirectory(tempDir)
        let vmExisting = InitialSetupViewModel(
            settings: existingSettings,
            whisperStore: StubWhisperModelStore(),
            summaryService: StubSummaryService(),
            downloads: InitialSetupDownloads(),
            recommendation: InitialSetupRecommendation(
                summaryModelID: "gemma4:12b",
                summaryModelSize: "約7.6GB"
            )
        )
        await vmExisting.load()
        assertEqual(vmExisting.currentStep, .outputDirectory, "existing dir step")
        assertEqual(vmExisting.outputDirectoryPath, tempDir.path, "existing dir path")
        assertEqual(vmExisting.canMoveForward, true, "existing dir canMoveForward")

        // 2. 削除済みディレクトリが設定に残っている場合は無効として読み込み、「次へ」を無効化する
        let deletedDir = tempDir.appendingPathComponent("deleted-folder", isDirectory: true)
        let deletedSettings = StubSettingsService()
        await deletedSettings.setInitialSetupStepRawValue(InitialSetupStep.outputDirectory.rawValue)
        await deletedSettings.setOutputDirectory(deletedDir)
        let vmDeleted = InitialSetupViewModel(
            settings: deletedSettings,
            whisperStore: StubWhisperModelStore(),
            summaryService: StubSummaryService(),
            downloads: InitialSetupDownloads(),
            recommendation: InitialSetupRecommendation(
                summaryModelID: "gemma4:12b",
                summaryModelSize: "約7.6GB"
            )
        )
        await vmDeleted.load()
        assertEqual(vmDeleted.currentStep, .outputDirectory, "deleted dir step")
        assertEqual(vmDeleted.outputDirectoryPath, "", "deleted dir path must be cleared")
        assertEqual(vmDeleted.canMoveForward, false, "deleted dir must block moving forward")
    }
}
