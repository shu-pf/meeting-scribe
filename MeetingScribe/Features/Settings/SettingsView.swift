//
//  SettingsView.swift
//  MeetingScribe
//

import SwiftUI
import AppKit

private enum SettingsTab: Hashable {
    case recording
    case models
    case general
    case information

    var fallbackContentHeight: CGFloat {
        switch self {
        case .recording:
            240
        case .models:
            360
        case .general:
            220
        case .information:
            480
        }
    }
}

@MainActor
struct SettingsView: View {
    @StateObject private var viewModel = SettingsViewModel(
        whisperModelStore: WhisperModelStore.shared,
        summaryService: SummaryService()
    )
    @State private var whisperDownloader = WhisperModelDownloader()
    @State private var selectedTab: SettingsTab = .recording
    @State private var tabHeights: [SettingsTab: CGFloat] = [:]
    private let settings = SettingsService()

    private var currentContentHeight: CGFloat {
        let measured = tabHeights[selectedTab] ?? selectedTab.fallbackContentHeight
        return SettingsWindowMetrics.clampedSettingsContentHeight(for: measured)
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("録画", systemImage: "record.circle", value: SettingsTab.recording) {
                RecordingSettingsTab(
                    viewModel: viewModel,
                    isActive: selectedTab == .recording,
                    onHeightChange: { height in
                        tabHeights[.recording] = height
                    }
                )
            }

            Tab("AIモデル", systemImage: "brain", value: SettingsTab.models) {
                ModelSettingsTab(
                    viewModel: viewModel,
                    isActive: selectedTab == .models,
                    onHeightChange: { height in
                        tabHeights[.models] = height
                    }
                )
            }

            Tab("起動・更新", systemImage: "arrow.triangle.2.circlepath", value: SettingsTab.general) {
                GeneralSettingsTab(
                    viewModel: viewModel,
                    isActive: selectedTab == .general,
                    onHeightChange: { height in
                        tabHeights[.general] = height
                    }
                )
            }

            Tab("ログ・情報", systemImage: "doc.text.magnifyingglass", value: SettingsTab.information) {
                InformationSettingsTab(
                    isActive: selectedTab == .information,
                    onHeightChange: { height in
                        tabHeights[.information] = height
                    }
                )
            }
        }
        .frame(
            width: SettingsWindowMetrics.settingsWidth,
            height: currentContentHeight
        )
        .task {
            await viewModel.load()
            if await settings.hasSeenFirstLaunchGuidance,
               await viewModel.shouldShowWhisperModelDownloadSheet() {
                viewModel.showWhisperModelDownloadSheet = true
            }
        }
        .onDisappear {
            viewModel.cancelACPConnectionTest()
        }
        .sheet(isPresented: $viewModel.showWhisperModelDownloadSheet) {
            WhisperModelDownloadView(
                onComplete: { modelID in
                    Task {
                        await viewModel.setSelectedWhisperModelID(modelID)
                        await viewModel.load()
                    }
                },
                store: WhisperModelStore.shared,
                downloader: whisperDownloader
            )
        }
    }
}

@MainActor
private struct SettingsTabForm<Content: View>: View {
    let isActive: Bool
    let onHeightChange: (CGFloat) -> Void
    @ViewBuilder let content: () -> Content
    @State private var measuredHeight: CGFloat = 0

    var body: some View {
        ScrollView {
            Form {
                content()
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { proxy in
                ceil(proxy.size.height)
            } action: { newHeight in
                guard newHeight > 0 else { return }
                measuredHeight = newHeight
                onHeightChange(newHeight)
            }
        }
        .scrollDisabled(!SettingsWindowMetrics.shouldEnableScroll(for: measuredHeight))
        .onChange(of: isActive) { _, active in
            if active, measuredHeight > 0 {
                onHeightChange(measuredHeight)
            }
        }
    }
}

@MainActor
private struct RecordingSettingsTab: View {
    @ObservedObject var viewModel: SettingsViewModel
    let isActive: Bool
    let onHeightChange: (CGFloat) -> Void

    var body: some View {
        SettingsTabForm(isActive: isActive, onHeightChange: onHeightChange) {
            Section("出力") {
                HStack {
                    TextField("出力フォルダ", text: $viewModel.outputDirectoryPath)
                        .disabled(true)
                    Button("選択") {
                        openOutputFolderPicker()
                    }
                    if !viewModel.outputDirectoryPath.isEmpty {
                        Button("クリア") {
                            Task { await viewModel.clearOutputDirectory() }
                        }
                    }
                }
            }

            Section("マイク") {
                Picker(
                    "自分の声",
                    selection: Binding(
                        get: { viewModel.microphoneRecordingPreference },
                        set: { preference in
                            Task {
                                await viewModel.setMicrophoneRecordingPreference(
                                    preference
                                )
                            }
                        }
                    )
                ) {
                    ForEach(MicrophoneRecordingPreference.allCases) { preference in
                        Text(preference.title).tag(preference)
                    }
                }

                Text(viewModel.microphoneRecordingPreference.explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func openOutputFolderPicker() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { await viewModel.setOutputDirectory(url) }
        }
    }
}

@MainActor
private struct ModelSettingsTab: View {
    @ObservedObject var viewModel: SettingsViewModel
    let isActive: Bool
    let onHeightChange: (CGFloat) -> Void

    var body: some View {
        SettingsTabForm(isActive: isActive, onHeightChange: onHeightChange) {
            Section("文字起こし") {
                Picker(
                    "モデル",
                    selection: Binding(
                        get: { viewModel.selectedWhisperModelID },
                        set: { modelID in
                            Task {
                                await viewModel.setSelectedWhisperModelID(modelID)
                            }
                        }
                    )
                ) {
                    Text("未選択").tag("")
                    ForEach(viewModel.whisperModelIDs, id: \.self) { id in
                        Text("Whisper \(id)").tag(id)
                    }
                    Text(ElevenLabsScribe.displayName).tag(ElevenLabsScribe.modelID)
                }
                Button("Whisper モデルを追加") {
                    viewModel.showWhisperModelDownloadSheet = true
                }
            }

            if viewModel.isCloudTranscriptionSelected {
                Section("ElevenLabs Scribe v2") {
                    if viewModel.hasElevenLabsAPIKey {
                        HStack {
                            Label("API キーは Keychain に保存済みです", systemImage: "checkmark.circle")
                            Spacer()
                            Button("削除") {
                                viewModel.deleteElevenLabsAPIKey()
                            }
                        }
                    } else {
                        HStack {
                            SecureField("API キー", text: $viewModel.elevenLabsAPIKeyInput)
                            Button("保存") {
                                viewModel.saveElevenLabsAPIKey()
                            }
                            .disabled(
                                viewModel.elevenLabsAPIKeyInput
                                    .trimmingCharacters(in: .whitespacesAndNewlines)
                                    .isEmpty
                            )
                        }
                    }
                    Text("録音した音声を ElevenLabs に送って文字起こしします（約 $0.22 / 時間）。話者ごとに分けて書き出します。要約はこれまでどおりこの Mac 内で行います。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("要約（LLM）") {
                Toggle(
                    "要約を作成する",
                    isOn: Binding(
                        get: { viewModel.isSummaryEnabled },
                        set: { isEnabled in
                            viewModel.updateSummaryEnabled(isEnabled)
                        }
                    )
                )
                Picker(
                    "要約エンジン",
                    selection: Binding(
                        get: { viewModel.summaryProvider },
                        set: { provider in
                            Task {
                                await viewModel.setSummaryProvider(provider)
                            }
                        }
                    )
                ) {
                    ForEach(SummaryProvider.allCases) { provider in
                        Text(provider.displayName).tag(provider)
                    }
                }
                .disabled(viewModel.skipsSummary || viewModel.isTestingACPConnection)

                if viewModel.summaryProvider == .ollama {
                    Picker(
                        "モデル",
                        selection: Binding(
                            get: { viewModel.selectedSummaryModelID },
                            set: { modelID in
                                Task {
                                    await viewModel.setSelectedSummaryModelID(modelID)
                                }
                            }
                        )
                    ) {
                        Text("未選択").tag("")
                        ForEach(viewModel.summaryModelPickerIDs, id: \.self) { id in
                            Text(id).tag(id)
                        }
                    }
                    .disabled(viewModel.skipsSummary)
                    Text(
                        viewModel.skipsSummary
                            ? "録画と文字起こしだけを保存します。要約は録画履歴から後で作成できます。"
                            : "長い文字起こしは自動的に分割・統合して要約します。"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else {
                    Picker(
                        "エージェント",
                        selection: Binding(
                            get: { viewModel.acpAgentPreset },
                            set: { preset in
                                viewModel.selectACPAgentPreset(preset)
                            }
                        )
                    ) {
                        ForEach(ACPAgentPreset.allCases) { preset in
                            Text(preset.displayName).tag(preset)
                        }
                    }
                    .disabled(viewModel.skipsSummary || viewModel.isTestingACPConnection)

                    Text(viewModel.acpAgentPreset.hint)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    TextField(
                        "コマンド",
                        text: Binding(
                            get: { viewModel.acpCommand },
                            set: { value in
                                viewModel.updateACPCommand(value)
                            }
                        ),
                        prompt: Text("例: npx / gemini / opencode / フルパス")
                    )
                    .font(.body.monospaced())
                    .disabled(viewModel.skipsSummary || viewModel.isTestingACPConnection)

                    TextField(
                        "引数",
                        text: Binding(
                            get: { viewModel.acpArguments },
                            set: { value in
                                viewModel.updateACPArguments(value)
                            }
                        ),
                        prompt: Text("例: -y @agentclientprotocol/claude-agent-acp")
                    )
                    .font(.body.monospaced())
                    .disabled(viewModel.skipsSummary || viewModel.isTestingACPConnection)

                    TextField(
                        "モデル ID（任意）",
                        text: Binding(
                            get: { viewModel.acpModelID },
                            set: { value in
                                viewModel.updateACPModelID(value)
                            }
                        ),
                        prompt: Text("空欄時はエージェント既定モデルを使用")
                    )
                    .font(.body.monospaced())
                    .disabled(viewModel.skipsSummary || viewModel.isTestingACPConnection)

                    if !viewModel.acpConfiguration.displayCommandLine.isEmpty {
                        LabeledContent("実行コマンド") {
                            Text(viewModel.acpConfiguration.displayCommandLine)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }

                    HStack(spacing: 8) {
                        Button("接続テスト") {
                            viewModel.testACPConnection()
                        }
                        .disabled(
                            viewModel.skipsSummary
                                || !viewModel.acpConfiguration.isValid
                                || viewModel.isTestingACPConnection
                        )
                        if viewModel.isTestingACPConnection {
                            ProgressView()
                                .controlSize(.small)
                            Text("接続を確認しています…（npx 初回起動時は数十秒かかる場合があります）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("中止") {
                                viewModel.cancelACPConnectionTest()
                            }
                            .controlSize(.small)
                        }
                    }

                    if let success = viewModel.acpConnectionTestSuccessMessage {
                        Label(success, systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                    if let error = viewModel.acpConnectionTestErrorMessage {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    Text(
                        viewModel.skipsSummary
                            ? "録画と文字起こしだけを保存します。要約は録画履歴から後で作成できます。"
                            : "選択した ACP エージェント経由で、文字起こしが外部クラウド等へ送信される場合があります。ツール実行やファイル操作の権限要求は自動的に拒否し、長い文字起こしは必要に応じて分割・統合して要約します。"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }
}

@MainActor
private struct GeneralSettingsTab: View {
    @EnvironmentObject private var checkForUpdatesViewModel: CheckForUpdatesViewModel
    @ObservedObject var viewModel: SettingsViewModel
    let isActive: Bool
    let onHeightChange: (CGFloat) -> Void

    var body: some View {
        SettingsTabForm(isActive: isActive, onHeightChange: onHeightChange) {
            Section("起動") {
                Toggle(
                    "ログイン時に起動",
                    isOn: Binding(
                        get: { viewModel.launchAtLogin },
                        set: { shouldLaunchAtLogin in
                            Task {
                                await viewModel.setLaunchAtLogin(
                                    shouldLaunchAtLogin
                                )
                            }
                        }
                    )
                )
            }

            Section("アップデート") {
                Toggle(
                    "自動的にアップデートを確認",
                    isOn: $checkForUpdatesViewModel.automaticallyChecksForUpdates
                )
                Button("アップデートを確認…") {
                    checkForUpdatesViewModel.checkForUpdates()
                }
                .disabled(!checkForUpdatesViewModel.canCheckForUpdates)
            }
        }
    }
}

@MainActor
private struct InformationSettingsTab: View {
    @State private var sendsErrorReports = CrashReporter.isEnabled
    let isActive: Bool
    let onHeightChange: (CGFloat) -> Void

    var body: some View {
        SettingsTabForm(isActive: isActive, onHeightChange: onHeightChange) {
            if CrashReporter.isAvailable {
                Section("エラーの自動送信") {
                    Toggle("クラッシュとエラーを開発者に送信", isOn: $sendsErrorReports)
                        .onChange(of: sendsErrorReports) { _, enabled in
                            CrashReporter.setEnabled(enabled)
                        }
                    Text(ErrorReportingDisclosure.text)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Section("診断ログ") {
                Text("録画や文字起こしが失敗したときの調査情報を、このMac内だけに保存します。会議の内容は記録しません。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("ログを開く") {
                        openDiagnosticLog()
                    }
                    Button("Finderで表示") {
                        revealDiagnosticLog()
                    }
                }
                Text(DiagnosticLogStore.currentLogURL.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Section("バージョン情報") {
                LabeledContent("バージョン") {
                    HStack(spacing: 8) {
                        Text(appVersion)
                        DevelopmentBuildBadge()
                    }
                }
                LabeledContent("作成者") {
                    Text("Shugo Furuse")
                }
                LabeledContent("リポジトリ") {
                    Link("GitHub", destination: URL(string: "https://github.com/shu-pf/meeting-scribe")!)
                }
                Text("会議の録画・文字起こし・要約をワンクリックで。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var appVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "-"
        return "\(version) (\(build))"
    }

    private func openDiagnosticLog() {
        DiagnosticLogStore.shared.flush()
        NSWorkspace.shared.open(DiagnosticLogStore.currentLogURL)
    }

    private func revealDiagnosticLog() {
        DiagnosticLogStore.shared.flush()
        NSWorkspace.shared.activateFileViewerSelecting([DiagnosticLogStore.currentLogURL])
    }
}

#Preview {
    SettingsView()
        .frame(width: 450, height: 400)
}
