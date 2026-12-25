# MeetingScribe

Mac用のローカル会議議事録作成アプリケーション

## 概要

MeetingScribeは、Macのステータスメニューに常駐し、会議の画面録画から文字起こし、要約までを自動で行うアプリケーションです。すべての処理をローカルで完結させることで、セキュアに会議内容を記録できます。

### 主な特徴

- **ステータスメニュー常駐**: いつでもワンクリックで録画を開始
- **画面録画**: 選択したウィンドウまたは画面全体を録画・録音
- **自動文字起こし**: Whisperを使用したローカル文字起こし
- **自動要約**: ローカルLLM（Ollama等）による会議要約
- **ローカル処理が標準**: クラウド連携なしで完結。精度を優先したいときだけ ElevenLabs Scribe v2 での文字起こしを選べる

## 機能

### 画面録画
- ウィンドウ単位または画面全体の録画に対応
- 音声も同時にキャプチャ
- ステータスメニューから簡単に開始・停止

### 文字起こし（Whisper）
- アプリケーションに組み込み済み
- 初回起動時にモデルを選択してダウンロード
- 録画終了後に自動実行
- 設定の「AIモデル」で ElevenLabs Scribe v2（クラウド、約 $0.22/時間、話者分離つき）も選択可能。API キーは Keychain に保存し、音声だけを ElevenLabs に送る。要約はローカルのまま

### 会議要約（ローカルLLM）
- Ollama等のローカルLLMを利用
- 文字起こし完了後に自動実行
- モデルは設定画面で選択可能

### エラーの自動送信（任意）
- 初回セットアップで選択し、あとから設定の「ログ・情報」で変更できる。アップデートで来た既存のユーザーは、設定でオンにするまで送らない
- 送るのは、クラッシュとエラーの種類・発生箇所（スタックトレース）、直前の処理の経緯、アプリと macOS のバージョン。送信先は [Sentry](https://sentry.io/)
- 録画・文字起こし・要約、会議名、ファイル名、パス、ユーザー名は送らない。送る前にアプリ内で伏せる（`MeetingScribe/Services/PrivacyScrubber.swift`）

## システム要件

- Appleシリコン搭載Mac
- macOS 15.0以上
- 要約機能を使用する場合: Ollama（ローカル LLM）または ACP 対応エージェント（Claude Code / Codex / Gemini CLI / OpenCode 等）。要約なしで文字起こしのみ利用することも可能

## インストール

Homebrewを使う場合:

```sh
brew install --cask shu-pf/tap/meeting-scribe
```

※ Homebrew 7.x 以降の初回インストール時にサードパーティ tap の信頼確認（`Do you want to proceed with the trust change? [y/n]`）が表示された場合は `y` を入力してください。

手動でインストールする場合は、[配布ページ](https://shu-pf.github.io/meeting-scribe/)からDMGをダウンロードしてください。

## 使い方

1. アプリケーションを起動すると、ステータスメニューにアイコンが表示されます
2. 初回起動時は、6ステップのセットアップ画面が開きます（保存先フォルダの選択、画面収録・任意のマイク権限、推奨 Whisper モデル `large-v3-turbo` のダウンロード、要約方法［Ollama での Gemma 4 導入 / ACP エージェント / 要約なし］の選択）
3. ステータスメニューのアイコンをクリックして、録画を開始
4. 録画するウィンドウまたは画面全体を選択
5. 録画を停止すると、自動的に文字起こしと要約が実行されます
6. 結果は設定した出力フォルダに保存されます

## 設定・終了

アプリケーションをクリック（またはステータスメニューから「設定を開く」を選択）すると設定画面が開きます。アプリを終了するときは、ステータスメニューの「MeetingScribeを終了」または設定画面から ⌘Q を使用します。

- **録画**: 出力フォルダ、マイク（自分の声）の録音設定
- **AIモデル**: 文字起こしモデル（Whisper / ElevenLabs Scribe v2）、要約を作成するオン/オフ・要約エンジン（Ollama / ACP エージェント）
- **起動・更新**: ログイン時に起動、自動アップデート確認
- **ログ・情報**: エラーの自動送信、診断ログ、バージョン情報

## アンインストール

Homebrew でインストールした場合（アプリ本体と設定・モデル・キャッシュを一括削除）:

```sh
brew uninstall --cask --zap shu-pf/tap/meeting-scribe
```

手動で完全消去する場合、または `cfprefsd` の設定キャッシュや Keychain も確実に消去したい場合:

```sh
# 1. MeetingScribe を終了（ステータスメニューの「MeetingScribeを終了」）
# 2. アプリ本体とデータ・キャッシュを削除
rm -rf /Applications/MeetingScribe.app
defaults delete com.shu-pf.MeetingScribe 2>/dev/null || true
rm -rf \
  "$HOME/Library/Application Support/MeetingScribe" \
  "$HOME/Library/Caches/com.shu-pf.MeetingScribe" \
  "$HOME/Library/Caches/MeetingScribe" \
  "$HOME/Library/Caches/SentryCrash/MeetingScribe" \
  "$HOME/Library/HTTPStorages/com.shu-pf.MeetingScribe" \
  "$HOME/Library/Saved Application State/com.shu-pf.MeetingScribe.savedState"
# 3. ElevenLabs API キーを保存していた場合は Keychain から削除
security delete-generic-password -s "com.shu-pf.MeetingScribe.elevenlabs" -a "api-key" 2>/dev/null || true
```

※ ユーザーが指定した出力フォルダ（録画・文字起こし・要約の保存先）は削除されません。

## 開発

- [開発者向けドキュメント](./internal-docs/dev.md)
- [アプリケーションライフサイクル](./internal-docs/application-lifecycle.md)
- [要件定義](./internal-docs/要件定義.md)
