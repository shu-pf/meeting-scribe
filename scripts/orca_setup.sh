#!/usr/bin/env bash
# Orca ワークツリー作成時に実行するセットアップフック。
# - SourceKit-LSP (swift-lsp) 用の buildServer.json をこのワークツリー向けに生成する
# - ローカルに FSL スキルがあれば .claude/skills/ へシンボリックリンクを張る
# - 誤リリース防止のため .env はコピー・リンクしない
# 高速・オフライン動作・冪等であることを前提とする。
set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "$REPO_ROOT"

if [[ -d /opt/homebrew/bin && ":$PATH:" != *":/opt/homebrew/bin:"* ]]; then
  export PATH="$PATH:/opt/homebrew/bin"
fi

if command -v xcode-build-server >/dev/null 2>&1; then
  DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}" \
    xcode-build-server config \
      -project MeetingScribe.xcodeproj \
      -scheme "MeetingScribe - Debug" >/dev/null
fi

FSL_SKILLS_DIR="$HOME/.local/share/fsl/current/skills"
if [[ -d "$FSL_SKILLS_DIR" ]]; then
  mkdir -p .claude/skills
  for skill in "$FSL_SKILLS_DIR"/fsl*; do
    [[ -e "$skill" ]] || continue
    ln -sfn "$skill" ".claude/skills/$(basename "$skill")"
  done
fi
