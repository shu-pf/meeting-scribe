#!/usr/bin/env bash
# Orca ワークツリーアーカイブ時に実行するクリーンアップフック。
# このワークツリーの MeetingScribe.xcodeproj に対応する Xcode DerivedData のみを削除し、
# ワークツリー削除後のディスクリークを防ぐ。
set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel)"
TARGET_PROJECT="$REPO_ROOT/MeetingScribe.xcodeproj"
TARGET_WORKSPACE="$TARGET_PROJECT/project.xcworkspace"
DERIVED_DATA_ROOT="${DERIVED_DATA_ROOT:-$HOME/Library/Developer/Xcode/DerivedData}"
DERIVED_DATA_ROOT="${DERIVED_DATA_ROOT%/}"

if [[ ! -d "$DERIVED_DATA_ROOT" ]]; then
  exit 0
fi

# 1. info.plist の WorkspacePath が自ワークツリーと完全一致する DerivedData を削除
for dir in "$DERIVED_DATA_ROOT"/MeetingScribe-*; do
  [[ -d "$dir" && ! -L "$dir" && -f "$dir/info.plist" ]] || continue
  workspace_path="$(/usr/libexec/PlistBuddy -c 'Print :WorkspacePath' "$dir/info.plist" 2>/dev/null || true)"
  if [[ "$workspace_path" == "$TARGET_PROJECT" ]]; then
    echo "Removing DerivedData: $dir"
    rm -rf "$dir"
  fi
done

# 2. setup 直後（xcode-build-server config のみ実行）では info.plist がまだ作られないため、
#    buildServer.json の workspace が自ワークツリーと完全一致し、build_root が
#    DERIVED_DATA_ROOT 直下の MeetingScribe-* である場合のみ削除する
BUILD_SERVER_JSON="$REPO_ROOT/buildServer.json"
if [[ -f "$BUILD_SERVER_JSON" ]]; then
  bs_workspace="$(/usr/bin/plutil -extract workspace raw -o - "$BUILD_SERVER_JSON" 2>/dev/null || true)"
  bs_build_root="$(/usr/bin/plutil -extract build_root raw -o - "$BUILD_SERVER_JSON" 2>/dev/null || true)"
  if [[ -n "$bs_build_root" && "$bs_workspace" == "$TARGET_WORKSPACE" ]]; then
    bs_parent="$(dirname "$bs_build_root")"
    bs_name="$(basename "$bs_build_root")"
    if [[ "$bs_parent" == "$DERIVED_DATA_ROOT" \
       && "$bs_name" == MeetingScribe-* \
       && -d "$bs_build_root" && ! -L "$bs_build_root" ]]; then
      echo "Removing DerivedData (via buildServer.json): $bs_build_root"
      rm -rf "$bs_build_root"
    fi
  fi
fi
