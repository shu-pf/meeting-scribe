//
//  AppDataPaths.swift
//  MeetingScribe
//

import Foundation

/// Application Support や一時領域の保存先パスをビルド構成に応じて解決する。
///
/// - Release ビルド: 従来どおり `MeetingScribe/` 配下を使用する（既存データと完全互換）。
/// - Debug ビルド: 可変ランタイムデータ（`InProgress`, `PipelineJobs`, `RecordingHistory`,
///   `Logs`, `TranscriptionTemp`）を `MeetingScribe-Dev/` 配下へ分離し、製品版データへの
///   干渉を防ぐ。大容量の `WhisperModels/` だけは製品版と共有する。
nonisolated enum AppDataPaths: Sendable {
    enum BuildEnvironment: Sendable, Equatable {
        case release
        case debug

        static var current: Self {
            #if DEBUG
            .debug
            #else
            .release
            #endif
        }
    }

    /// Release と Debug で共有する親ディレクトリ名（WhisperModels 用）。
    static let sharedDirectoryName = "MeetingScribe"

    /// ビルド構成ごとの可変データ用親ディレクトリ名。
    static func runtimeDirectoryName(
        for environment: BuildEnvironment = .current
    ) -> String {
        switch environment {
        case .release:
            "MeetingScribe"
        case .debug:
            "MeetingScribe-Dev"
        }
    }

    static func applicationSupportDirectory(
        fileManager: FileManager = .default
    ) throws -> URL {
        guard let directory = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw CocoaError(.fileNoSuchFile)
        }
        return directory
    }

    static func sharedRootDirectory(in applicationSupportDirectory: URL) -> URL {
        applicationSupportDirectory.appendingPathComponent(
            sharedDirectoryName,
            isDirectory: true
        )
    }

    static func runtimeRootDirectory(
        in baseDirectory: URL,
        environment: BuildEnvironment = .current
    ) -> URL {
        baseDirectory.appendingPathComponent(
            runtimeDirectoryName(for: environment),
            isDirectory: true
        )
    }

    static func runtimeRootDirectory(
        fileManager: FileManager = .default,
        environment: BuildEnvironment = .current
    ) throws -> URL {
        runtimeRootDirectory(
            in: try applicationSupportDirectory(fileManager: fileManager),
            environment: environment
        )
    }

    static func runtimeRootDirectoryOrTemporary(
        fileManager: FileManager = .default,
        environment: BuildEnvironment = .current
    ) -> URL {
        let base = (try? applicationSupportDirectory(fileManager: fileManager))
            ?? fileManager.temporaryDirectory
        return runtimeRootDirectory(in: base, environment: environment)
    }

    // MARK: - Isolated Mutable Runtime Data

    static func inProgressDirectory(
        in baseDirectory: URL,
        environment: BuildEnvironment = .current
    ) -> URL {
        runtimeRootDirectory(in: baseDirectory, environment: environment)
            .appendingPathComponent("InProgress", isDirectory: true)
    }

    static func inProgressDirectory(
        fileManager: FileManager = .default,
        environment: BuildEnvironment = .current
    ) throws -> URL {
        inProgressDirectory(
            in: try applicationSupportDirectory(fileManager: fileManager),
            environment: environment
        )
    }

    static func pipelineJobsDirectory(
        in baseDirectory: URL,
        environment: BuildEnvironment = .current
    ) -> URL {
        runtimeRootDirectory(in: baseDirectory, environment: environment)
            .appendingPathComponent("PipelineJobs", isDirectory: true)
    }

    static func pipelineJobsDirectory(
        fileManager: FileManager = .default,
        environment: BuildEnvironment = .current
    ) throws -> URL {
        pipelineJobsDirectory(
            in: try applicationSupportDirectory(fileManager: fileManager),
            environment: environment
        )
    }

    static func pipelineJobsFallbackDirectory(
        fileManager: FileManager = .default,
        environment: BuildEnvironment = .current
    ) -> URL {
        pipelineJobsDirectory(
            in: fileManager.temporaryDirectory,
            environment: environment
        )
    }

    static func recordingHistoryDirectory(
        in baseDirectory: URL,
        environment: BuildEnvironment = .current
    ) -> URL {
        runtimeRootDirectory(in: baseDirectory, environment: environment)
            .appendingPathComponent("RecordingHistory", isDirectory: true)
    }

    static func recordingHistoryDirectory(
        fileManager: FileManager = .default,
        environment: BuildEnvironment = .current
    ) throws -> URL {
        recordingHistoryDirectory(
            in: try applicationSupportDirectory(fileManager: fileManager),
            environment: environment
        )
    }

    static func recordingHistoryFallbackDirectory(
        fileManager: FileManager = .default,
        environment: BuildEnvironment = .current
    ) -> URL {
        recordingHistoryDirectory(
            in: fileManager.temporaryDirectory,
            environment: environment
        )
    }

    static func logsDirectory(
        in baseDirectory: URL,
        environment: BuildEnvironment = .current
    ) -> URL {
        runtimeRootDirectory(in: baseDirectory, environment: environment)
            .appendingPathComponent("Logs", isDirectory: true)
    }

    static func logsDirectory(
        fileManager: FileManager = .default,
        environment: BuildEnvironment = .current
    ) -> URL {
        runtimeRootDirectoryOrTemporary(
            fileManager: fileManager,
            environment: environment
        )
        .appendingPathComponent("Logs", isDirectory: true)
    }

    static func transcriptionTempDirectory(
        temporaryDirectory: URL = URL(fileURLWithPath: NSTemporaryDirectory()),
        environment: BuildEnvironment = .current
    ) -> URL {
        runtimeRootDirectory(in: temporaryDirectory, environment: environment)
            .appendingPathComponent("TranscriptionTemp", isDirectory: true)
    }

    static func transcriptionCachesDirectory(
        cachesDirectory: URL,
        environment: BuildEnvironment = .current
    ) -> URL {
        runtimeRootDirectory(in: cachesDirectory, environment: environment)
            .appendingPathComponent("TranscriptionTemp", isDirectory: true)
    }

    static func transcriptionCachesDirectory(
        fileManager: FileManager = .default,
        environment: BuildEnvironment = .current
    ) -> URL {
        let base = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return transcriptionCachesDirectory(
            cachesDirectory: base,
            environment: environment
        )
    }

    // MARK: - Shared Assets (Debug & Release)

    /// Whisper モデルは大容量のため Debug / Release で共有する。
    static func whisperModelsDirectory(in applicationSupportDirectory: URL) -> URL {
        sharedRootDirectory(in: applicationSupportDirectory)
            .appendingPathComponent("WhisperModels", isDirectory: true)
    }

    /// Whisper モデルは大容量のため Debug / Release で共有する。
    static func whisperModelsDirectory(
        fileManager: FileManager = .default
    ) throws -> URL {
        whisperModelsDirectory(
            in: try applicationSupportDirectory(fileManager: fileManager)
        )
    }
}
