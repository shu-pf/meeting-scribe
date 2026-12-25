#!/usr/bin/env bash
# 確認スクリプト scripts/check_<名前>.swift を、必要なアプリのソースとともにビルドして実行する。
# Run from the repository root:
#   ./scripts/run_checks.sh                 TCC 権限と Ollama が要らない確認をまとめて実行する（CI 用）
#   ./scripts/run_checks.sh <名前> [引数...]  1 つの確認を引数付きで実行する（例: resummarize gemma4:12b）
#   ./scripts/run_checks.sh --list          名前の一覧を表示する
# 次の 2 つは対象外。手順は各スクリプトの冒頭と AGENTS.md にある。
#   check_screen_capture_permission.swift: Debug アプリと同じ bundle ID・開発証明書での署名が要る
#   check_update_settings_sync.swift: Debug ビルドの Sparkle.framework とアプリが要る
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/MeetingScribe-checks.XXXXXX")"
trap 'rm -rf "$BUILD_DIR"' EXIT

# Xcode プロジェクトと同じ並行性の設定で型チェックする
BASE_SWIFT_FLAGS=(
  -parse-as-library
  -default-isolation MainActor
  -enable-upcoming-feature NonisolatedNonsendingByDefault
  -enable-upcoming-feature InferIsolatedConformances
  -enable-upcoming-feature MemberImportVisibility
)
# 通常チェックは Debug 相当（-DDEBUG）で実行し、製品版の Application Support を触らない
SWIFT_FLAGS=("${BASE_SWIFT_FLAGS[@]}" -DDEBUG)
SUMMARY_SOURCES=(
  MeetingScribe/Services/AppDataPaths.swift
  MeetingScribe/Services/SummaryService.swift
  MeetingScribe/Services/ACPSummaryService.swift
  MeetingScribe/Services/DiagnosticLogger.swift
)
PIPELINE_SOURCES=(
  MeetingScribe/Services/AppDataPaths.swift
  MeetingScribe/Domain/Pipeline/RecordingPipeline.swift
  MeetingScribe/Domain/Pipeline/PipelineJobStore.swift
  MeetingScribe/Services/SummaryService.swift
  MeetingScribe/Services/ACPSummaryService.swift
  MeetingScribe/Services/TranscriptionService.swift
  MeetingScribe/Services/ElevenLabsScribeService.swift
  MeetingScribe/Services/WhisperModelStore.swift
  MeetingScribe/Services/AudioExtractor.swift
  MeetingScribe/Services/DiagnosticLogger.swift
)

CHECK_NAMES=(
  app_data_paths pipeline_job_store recording_history_store skip_summary summary_toggle_paths privacy_scrubber acp_summary
  initial_setup_helpers settings_window_layout
  resummarize long_summary_input summary_input ollama_reconnect
  video_summary long_audio_extraction window_close_signal
)

# 確認ごとに、一緒にコンパイルするアプリのソースを SOURCES に入れる。
# ソースのファイルを増やしたり名前を変えたりしたら、ここだけ直す。
sources_for() {
  case "$1" in
    app_data_paths)
      SOURCES=(
        MeetingScribe/Services/AppDataPaths.swift
        MeetingScribe/Domain/Pipeline/PipelineJobStore.swift
        MeetingScribe/Domain/History/RecordingHistoryStore.swift
        MeetingScribe/Services/WhisperModelStore.swift
        MeetingScribe/Services/DiagnosticLogger.swift
      )
      ;;
    pipeline_job_store)
      SOURCES=(
        MeetingScribe/Services/AppDataPaths.swift
        MeetingScribe/Domain/Pipeline/PipelineJobStore.swift
      )
      ;;
    recording_history_store)
      SOURCES=(
        MeetingScribe/Services/AppDataPaths.swift
        MeetingScribe/Domain/History/RecordingHistoryStore.swift
      )
      ;;
    privacy_scrubber) SOURCES=(MeetingScribe/Services/PrivacyScrubber.swift) ;;
    settings_window_layout) SOURCES=(MeetingScribe/Features/Settings/SettingsWindowLayout.swift) ;;
    initial_setup_helpers)
      SOURCES=(
        MeetingScribe/Features/Settings/ErrorReportingDisclosure.swift
        MeetingScribe/Features/Settings/InitialSetupFlow.swift
        MeetingScribe/Features/Settings/InitialSetupViewModel.swift
        MeetingScribe/Services/SettingsService.swift
        MeetingScribe/Services/WhisperModelStore.swift
        MeetingScribe/Services/WhisperModelDownloader.swift
        MeetingScribe/Services/SummaryService.swift
        MeetingScribe/Services/ACPSummaryService.swift
        MeetingScribe/Services/AppDataPaths.swift
        MeetingScribe/Services/DiagnosticLogger.swift
      )
      ;;
    skip_summary | resummarize | video_summary | acp_summary) SOURCES=("${PIPELINE_SOURCES[@]}") ;;
    summary_toggle_paths)
      SOURCES=(
        "${PIPELINE_SOURCES[@]}"
        MeetingScribe/Domain/Pipeline/PipelineJobCoordinator.swift
        MeetingScribe/Domain/History/RecordingHistoryStore.swift
        MeetingScribe/Services/RecordingService.swift
        MeetingScribe/Services/SettingsService.swift
        MeetingScribe/Features/Settings/SettingsViewModel.swift
        MeetingScribe/Features/MenuBar/MenuBarViewModel.swift
      )
      ;;
    long_summary_input | summary_input | ollama_reconnect) SOURCES=("${SUMMARY_SOURCES[@]}") ;;
    long_audio_extraction)
      SOURCES=(
        MeetingScribe/Services/AppDataPaths.swift
        MeetingScribe/Services/AudioExtractor.swift
        MeetingScribe/Services/DiagnosticLogger.swift
      )
      ;;
    window_close_signal) SOURCES=() ;;
    *)
      echo "unknown check: $1 (./scripts/run_checks.sh --list で一覧を表示)" >&2
      exit 2
      ;;
  esac
}

run_check() {
  local name="$1"; shift
  sources_for "$name"
  if [[ "$name" == "app_data_paths" ]]; then
    echo "== check_app_data_paths (Debug)"
    xcrun swiftc "${SWIFT_FLAGS[@]}" "scripts/check_$name.swift" "${SOURCES[@]}" -o "$BUILD_DIR/check_${name}_debug"
    "$BUILD_DIR/check_${name}_debug" "$@"
    echo "== check_app_data_paths (Release)"
    xcrun swiftc "${BASE_SWIFT_FLAGS[@]}" "scripts/check_$name.swift" "${SOURCES[@]}" -o "$BUILD_DIR/check_${name}_release"
    "$BUILD_DIR/check_${name}_release" "$@"
    return
  fi
  echo "== check_$name"
  xcrun swiftc "${SWIFT_FLAGS[@]}" "scripts/check_$name.swift" ${SOURCES[@]+"${SOURCES[@]}"} -o "$BUILD_DIR/check_$name"
  "$BUILD_DIR/check_$name" "$@"
}

if [[ $# -gt 0 ]]; then
  if [[ "$1" == "--list" ]]; then
    printf '%s\n' "${CHECK_NAMES[@]}"
  else
    run_check "$@"
  fi
  exit 0
fi

run_check app_data_paths
run_check pipeline_job_store
run_check recording_history_store
run_check skip_summary --no-ollama
run_check summary_toggle_paths
run_check privacy_scrubber
run_check acp_summary
run_check initial_setup_helpers
run_check settings_window_layout

# specs/*.fsl から生成した照合テストを、録画後ジョブの PipelineJobCoordinator と初回セットアップの InitialSetupFlow に対して実行する
echo "== spec_conformance"
swift test --package-path specs/conformance
