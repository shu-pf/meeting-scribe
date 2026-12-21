// Debug / Release の Application Support・キャッシュパス分離と
// WhisperModels 共有を確認する。
// 実行: ./scripts/run_checks.sh app_data_paths

import Foundation

@main
private enum AppDataPathsCheck {
    static func main() {
        do {
            try verifyPureResolution()
            try verifyCurrentBuildConfiguration()
            let label = AppDataPaths.BuildEnvironment.current == .debug ? "Debug" : "Release"
            print("PASS: AppDataPaths (\(label))")
        } catch {
            fputs("FAIL: \(error.localizedDescription)\n", stderr)
            Foundation.exit(1)
        }
    }

    /// 任意のベース URL に対して、Release / Debug のパス規則と WhisperModels 共有を確認する。
    private static func verifyPureResolution() throws {
        let appSupport = URL(
            fileURLWithPath: "/Synthetic/Library/Application Support",
            isDirectory: true
        )
        let tempDir = URL(fileURLWithPath: "/Synthetic/tmp", isDirectory: true)
        let cachesDir = URL(fileURLWithPath: "/Synthetic/Library/Caches", isDirectory: true)

        // Release: 既存パスから 1 バイトも変わらないこと
        try requireEqual(
            AppDataPaths.inProgressDirectory(in: appSupport, environment: .release).path,
            "/Synthetic/Library/Application Support/MeetingScribe/InProgress",
            "Release InProgress"
        )
        try requireEqual(
            AppDataPaths.pipelineJobsDirectory(in: appSupport, environment: .release).path,
            "/Synthetic/Library/Application Support/MeetingScribe/PipelineJobs",
            "Release PipelineJobs"
        )
        try requireEqual(
            AppDataPaths.recordingHistoryDirectory(in: appSupport, environment: .release).path,
            "/Synthetic/Library/Application Support/MeetingScribe/RecordingHistory",
            "Release RecordingHistory"
        )
        try requireEqual(
            AppDataPaths.logsDirectory(in: appSupport, environment: .release).path,
            "/Synthetic/Library/Application Support/MeetingScribe/Logs",
            "Release Logs"
        )
        try requireEqual(
            AppDataPaths.transcriptionTempDirectory(temporaryDirectory: tempDir, environment: .release).path,
            "/Synthetic/tmp/MeetingScribe/TranscriptionTemp",
            "Release TranscriptionTemp (tmp)"
        )
        try requireEqual(
            AppDataPaths.transcriptionCachesDirectory(cachesDirectory: cachesDir, environment: .release).path,
            "/Synthetic/Library/Caches/MeetingScribe/TranscriptionTemp",
            "Release TranscriptionTemp (caches)"
        )

        // Debug: 可変データは MeetingScribe-Dev 配下へ分離されること
        try requireEqual(
            AppDataPaths.inProgressDirectory(in: appSupport, environment: .debug).path,
            "/Synthetic/Library/Application Support/MeetingScribe-Dev/InProgress",
            "Debug InProgress"
        )
        try requireEqual(
            AppDataPaths.pipelineJobsDirectory(in: appSupport, environment: .debug).path,
            "/Synthetic/Library/Application Support/MeetingScribe-Dev/PipelineJobs",
            "Debug PipelineJobs"
        )
        try requireEqual(
            AppDataPaths.recordingHistoryDirectory(in: appSupport, environment: .debug).path,
            "/Synthetic/Library/Application Support/MeetingScribe-Dev/RecordingHistory",
            "Debug RecordingHistory"
        )
        try requireEqual(
            AppDataPaths.logsDirectory(in: appSupport, environment: .debug).path,
            "/Synthetic/Library/Application Support/MeetingScribe-Dev/Logs",
            "Debug Logs"
        )
        try requireEqual(
            AppDataPaths.transcriptionTempDirectory(temporaryDirectory: tempDir, environment: .debug).path,
            "/Synthetic/tmp/MeetingScribe-Dev/TranscriptionTemp",
            "Debug TranscriptionTemp (tmp)"
        )
        try requireEqual(
            AppDataPaths.transcriptionCachesDirectory(cachesDirectory: cachesDir, environment: .debug).path,
            "/Synthetic/Library/Caches/MeetingScribe-Dev/TranscriptionTemp",
            "Debug TranscriptionTemp (caches)"
        )

        // Release と Debug で可変ランタイムルートが重複しないこと
        try require(
            AppDataPaths.runtimeRootDirectory(in: appSupport, environment: .debug)
                != AppDataPaths.runtimeRootDirectory(in: appSupport, environment: .release),
            "Debug と Release のランタイムルートが同じになっています"
        )

        // WhisperModels は常に共有パス（MeetingScribe/WhisperModels）であること
        try requireEqual(
            AppDataPaths.whisperModelsDirectory(in: appSupport).path,
            "/Synthetic/Library/Application Support/MeetingScribe/WhisperModels",
            "WhisperModels 共有パス"
        )
    }

    /// 現在のビルド構成（#if DEBUG / Release）で各ストア・ロガーのデフォルトパスが期待どおりであることを確認する。
    /// 実ファイルシステムへディレクトリやファイルを作成しない。
    private static func verifyCurrentBuildConfiguration() throws {
        let appSupport = try AppDataPaths.applicationSupportDirectory()
        let tempRoot = FileManager.default.temporaryDirectory
        let cachesRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? tempRoot

        #if DEBUG
        let expectedEnvironment: AppDataPaths.BuildEnvironment = .debug
        let expectedRuntimeDir = "MeetingScribe-Dev"
        let sampleBundleID = "com.shu-pf.MeetingScribe.dev"
        #else
        let expectedEnvironment: AppDataPaths.BuildEnvironment = .release
        let expectedRuntimeDir = "MeetingScribe"
        let sampleBundleID = "com.shu-pf.MeetingScribe"
        #endif

        try require(
            AppDataPaths.BuildEnvironment.current == expectedEnvironment,
            "BuildEnvironment.current がビルド構成と一致しません"
        )

        let expectedRuntimeBase = appSupport.appendingPathComponent(
            expectedRuntimeDir,
            isDirectory: true
        )
        let expectedSharedBase = appSupport.appendingPathComponent(
            "MeetingScribe",
            isDirectory: true
        )

        // InProgress
        try requireEqual(
            try AppDataPaths.inProgressDirectory().standardizedFileURL.path,
            expectedRuntimeBase.appendingPathComponent("InProgress", isDirectory: true)
                .standardizedFileURL.path,
            "InProgress デフォルトパス"
        )

        // PipelineWorkspace
        let jobID = UUID()
        try requireEqual(
            try PipelineWorkspace.rootDirectory().standardizedFileURL.path,
            expectedRuntimeBase.appendingPathComponent("PipelineJobs", isDirectory: true)
                .standardizedFileURL.path,
            "PipelineWorkspace.rootDirectory"
        )
        try requireEqual(
            try PipelineWorkspace.workDirectory(for: jobID).standardizedFileURL.path,
            expectedRuntimeBase
                .appendingPathComponent("PipelineJobs/Work/\(jobID.uuidString)", isDirectory: true)
                .standardizedFileURL.path,
            "PipelineWorkspace.workDirectory"
        )
        try requireEqual(
            AppDataPaths.pipelineJobsFallbackDirectory().standardizedFileURL.path,
            tempRoot
                .appendingPathComponent("\(expectedRuntimeDir)/PipelineJobs", isDirectory: true)
                .standardizedFileURL.path,
            "PipelineJobs フォールバックパス"
        )

        // RecordingHistoryWorkspace
        try requireEqual(
            try RecordingHistoryWorkspace.rootDirectory().standardizedFileURL.path,
            expectedRuntimeBase.appendingPathComponent("RecordingHistory", isDirectory: true)
                .standardizedFileURL.path,
            "RecordingHistoryWorkspace.rootDirectory"
        )
        try requireEqual(
            AppDataPaths.recordingHistoryFallbackDirectory().standardizedFileURL.path,
            tempRoot
                .appendingPathComponent("\(expectedRuntimeDir)/RecordingHistory", isDirectory: true)
                .standardizedFileURL.path,
            "RecordingHistory フォールバックパス"
        )

        // DiagnosticLogStore（shared を触らず URL 解決ロジックのみ検証）
        try requireEqual(
            DiagnosticLogStore.resolveLogDirectoryURL().standardizedFileURL.path,
            expectedRuntimeBase.appendingPathComponent("Logs", isDirectory: true)
                .standardizedFileURL.path,
            "DiagnosticLogStore.resolveLogDirectoryURL"
        )
        try requireEqual(
            DiagnosticLogStore.resolveLogFileURL(bundleIdentifier: sampleBundleID)
                .standardizedFileURL.path,
            expectedRuntimeBase
                .appendingPathComponent("Logs/\(sampleBundleID).log", isDirectory: false)
                .standardizedFileURL.path,
            "DiagnosticLogStore.resolveLogFileURL"
        )

        // TranscriptionTemp (tmp / caches)
        try requireEqual(
            AppDataPaths.transcriptionTempDirectory().standardizedFileURL.path,
            URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("\(expectedRuntimeDir)/TranscriptionTemp", isDirectory: true)
                .standardizedFileURL.path,
            "TranscriptionTemp (tmp)"
        )
        try requireEqual(
            AppDataPaths.transcriptionCachesDirectory().standardizedFileURL.path,
            cachesRoot
                .appendingPathComponent("\(expectedRuntimeDir)/TranscriptionTemp", isDirectory: true)
                .standardizedFileURL.path,
            "TranscriptionTemp (caches)"
        )

        // WhisperModelStore: Debug でも Release でも常に MeetingScribe/WhisperModels を共有すること
        try requireEqual(
            try WhisperModelStore.defaultModelsDirectoryURL().standardizedFileURL.path,
            expectedSharedBase.appendingPathComponent("WhisperModels", isDirectory: true)
                .standardizedFileURL.path,
            "WhisperModelStore.defaultModelsDirectoryURL（Release/Debug 共有）"
        )
    }

    private static func requireEqual(
        _ actual: String,
        _ expected: String,
        _ label: String
    ) throws {
        guard actual == expected else {
            throw CheckError.mismatch(label: label, expected: expected, actual: actual)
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
        case mismatch(label: String, expected: String, actual: String)

        var errorDescription: String? {
            switch self {
            case .failed(let message):
                message
            case .mismatch(let label, let expected, let actual):
                "\(label)\n  expected: \(expected)\n  actual:   \(actual)"
            }
        }
    }
}
