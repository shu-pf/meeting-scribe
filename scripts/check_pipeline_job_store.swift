import Foundation

@main
private enum PipelineJobStoreCheck {
    static func main() async {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent(
                "MeetingScribe-pipeline-store-check-\(UUID().uuidString)",
                isDirectory: true
            )
        defer { try? fileManager.removeItem(at: root) }

        do {
            let id = UUID()
            let createdAt = Date(timeIntervalSinceReferenceDate: 100)
            let legacyData = try JSONEncoder().encode(
                LegacyPersistedPipelineJob(
                    id: id,
                    createdAt: createdAt,
                    recordingDate: createdAt,
                    recordingPath: "/tmp/recording.mp4",
                    outputDirectoryPath: "/tmp",
                    outputDirectoryBookmark: nil,
                    whisperModelID: "whisper",
                    summaryModelID: "summary",
                    state: .summarizing,
                    detail: nil
                )
            )
            let decodedLegacy = try JSONDecoder().decode(
                PersistedPipelineJob.self,
                from: legacyData
            )
            try require(
                decodedLegacy.stateUpdatedAt == nil,
                "旧形式のジョブを読み込めませんでした"
            )
            try require(
                decodedLegacy.skipsSummary == nil,
                "旧形式のジョブが要約なしとして読み込まれました"
            )
            try require(
                decodedLegacy.summaryProvider == nil
                    && decodedLegacy.acpCommand == nil
                    && decodedLegacy.acpArguments == nil
                    && decodedLegacy.acpModelID == nil,
                "旧形式のジョブに想定外の ACP 項目が入りました"
            )

            let stateUpdatedAt = Date(timeIntervalSinceReferenceDate: 200)
            var current = decodedLegacy
            current.stateUpdatedAt = stateUpdatedAt
            current.skipsSummary = true
            let store = PipelineJobStore(
                baseDirectory: root,
                fileManager: fileManager
            )
            try await store.upsert(current)

            let acpJobID = UUID()
            let acpJob = PersistedPipelineJob(
                id: acpJobID,
                createdAt: Date(timeIntervalSinceReferenceDate: 300),
                recordingDate: Date(timeIntervalSinceReferenceDate: 300),
                recordingPath: "/tmp/recording_acp.mp4",
                outputDirectoryPath: "/tmp",
                outputDirectoryBookmark: nil,
                whisperModelID: "large-v3-turbo",
                summaryModelID: "",
                state: .summarizing,
                stateUpdatedAt: Date(timeIntervalSinceReferenceDate: 310),
                detail: nil,
                skipsSummary: false,
                summaryProvider: "acp",
                acpCommand: "npx",
                acpArguments: ["-y", "@agentclientprotocol/claude-agent-acp"],
                acpModelID: "claude-sonnet-4-5"
            )
            try await store.upsert(acpJob)

            let loaded = try await store.loadAll()
            try require(loaded.count == 2, "保存したジョブを読み込めませんでした")
            let loadedACP = try requireNonNil(
                loaded.first { $0.id == acpJobID },
                "保存した ACP ジョブを読み込めませんでした"
            )
            try require(
                loadedACP.summaryProvider == "acp"
                    && loadedACP.acpCommand == "npx"
                    && loadedACP.acpArguments == ["-y", "@agentclientprotocol/claude-agent-acp"]
                    && loadedACP.acpModelID == "claude-sonnet-4-5",
                "ACP スナップショット設定が永続化されませんでした"
            )
            let loadedLegacy = try requireNonNil(
                loaded.first { $0.id == id },
                "保存した旧形式ベースのジョブを読み込めませんでした"
            )
            try require(
                loadedLegacy.stateUpdatedAt == stateUpdatedAt,
                "フェーズ更新時刻が永続化されませんでした"
            )
            try require(
                loadedLegacy.skipsSummary == true,
                "要約なしの設定が永続化されませんでした"
            )

            print("PASS: 旧ジョブ互換性とフェーズ更新時刻・要約なし・ACP 設定スナップショットの永続化")
        } catch {
            fputs("FAIL: \(error.localizedDescription)\n", stderr)
            Foundation.exit(1)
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

    private static func requireNonNil<T>(
        _ value: T?,
        _ message: String
    ) throws -> T {
        guard let value else {
            throw CheckError.failed(message)
        }
        return value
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

private struct LegacyPersistedPipelineJob: Codable {
    let id: UUID
    let createdAt: Date
    let recordingDate: Date
    let recordingPath: String
    let outputDirectoryPath: String
    let outputDirectoryBookmark: Data?
    let whisperModelID: String
    let summaryModelID: String
    let state: PersistedPipelineJobState
    let detail: String?
}
