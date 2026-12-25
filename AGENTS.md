# MeetingScribe

Mac用ローカル会議議事録アプリ。メニューバー常駐、画面録画 → Whisper文字起こし → Ollama要約。標準は全処理ローカル完結で、文字起こしだけ設定で ElevenLabs Scribe v2（クラウド）を選べる。

## 作業とリリースの方針

- 開発は Orca ワークツリー上の作業ブランチで行い、`main` 向けの Pull Request を作成する（`main` へ直接コミットしない）
- リリース（`MARKETING_VERSION` の更新および `scripts/release.sh` の実行）は自動で行わず、オーナーの明示承認後に `main` で実施する（詳細は `internal-docs/dev.md` の「配布」）

## Build

```sh
env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild build -project MeetingScribe.xcodeproj -scheme "MeetingScribe - Debug"
```

スキームは `"MeetingScribe - Debug"` / `"MeetingScribe - Release"`(引用符必須)。変更後は必ずビルドを通すこと。

### 言語サーバー

Claude Code はプロジェクト設定 (`.claude/settings.json`) の `swift-lsp` プラグインで SourceKit-LSP を使う。SourceKit-LSP は `.xcodeproj` を直接読めないため、`xcode-build-server` が生成する `buildServer.json` でビルド設定を渡す。`buildServer.json` は端末やワークツリーごとのパスを含むので git に入れない。Orca ワークツリーでは `orca.yaml` の `setup` フック（`scripts/orca_setup.sh`）が自動生成し、アーカイブ時は `archive` フック（`scripts/orca_archive.sh`）が当ワークツリーの DerivedData を片付ける。手動で準備する場合は次を実行してから一度ビルドする。

```sh
brew install xcode-build-server
xcode-build-server config -project MeetingScribe.xcodeproj -scheme "MeetingScribe - Debug"
```

### 複数ワークツリー運用時の注意

- Debug アプリの起動や `scripts/check_update_settings_sync.swift` の実行では、`open -b` や他ワークツリーの DerivedData を拾わないよう、自ワークツリーの `build_root`（`buildServer.json` または `xcodebuild -showBuildSettings` で確認）配下の `Build/Products/Debug/MeetingScribe Dev.app` を明示指定する
- Debug ビルドの可変データ（`PipelineJobs`・`RecordingHistory`・`InProgress`・`Logs`）は `~/Library/Application Support/MeetingScribe-Dev/` へ分離しており、製品版 Release（`~/Library/Application Support/MeetingScribe/`）には干渉しない（一時領域 `TranscriptionTemp` も同様に `MeetingScribe-Dev/` へ分離）。一方、`~/Library/Application Support/MeetingScribe/WhisperModels/`、Keychain（`com.shu-pf.MeetingScribe.elevenlabs`）、ローカル Ollama（`http://localhost:11434`）は Release 版と共有する
- Debug ワークツリー間では `~/Library/Application Support/MeetingScribe-Dev/`、`UserDefaults`（`com.shu-pf.MeetingScribe.dev`）、Keychain（`com.shu-pf.MeetingScribe.elevenlabs`）、`WhisperModels`、ローカル Ollama（`http://localhost:11434`）を共有するため、Debug アプリの起動・GUI 動作確認や実 Ollama を使う検証は複数ワークツリーで同時実行せず直列で行う
- 開発用ワークツリーには誤リリース防止のため `.env` をコピー・リンクしない

### Debug署名

- 実際に起動して動作確認するDebugアプリは、Team `3R3JQ22JJF` の `Apple Development` 証明書で署名する
- `CODE_SIGN_IDENTITY=-` によるアドホック署名は禁止。ビルドごとにDesignated Requirementが変わり、画面収録のTCC権限が失われる
- ビルド後は `scripts/verify_debug_signing.sh <MeetingScribe.appのパス>` を実行し、安定した開発署名であることを確認してから動作確認する
- コード署名証明書を利用できないCI等でコンパイルだけ確認する場合は `CODE_SIGNING_ALLOWED=NO` を使用できるが、その成果物を動作確認には使用しない

### CI

- `.github/workflows/ci.yml` が push（main）と pull request で、`macos-26` 上の Debug ビルド（`CODE_SIGNING_ALLOWED=NO`）と `scripts/run_checks.sh` を実行する
- 確認スクリプト `scripts/check_<名前>.swift` は `./scripts/run_checks.sh <名前> [引数...]` で、必要なアプリのソースとともにビルド・実行する。確認スクリプトを足したら `run_checks.sh` の `CHECK_NAMES` と `sources_for` に登録し、TCC権限・Ollamaを使わないものは引数なしの実行（CI）にも加える

## リリース

```sh
./scripts/release.sh <version> <リリースノート.md>
```

- 事前に main で `MARKETING_VERSION` を上げたコミット（`Bump version to x.y.z`）を push しておく
- Release ビルド、署名・公証・DMG、GitHub Release、`docs/appcast.xml` のコミット・push、Homebrew tap（`shu-pf/homebrew-tap` の `Casks/meeting-scribe.rb`）の更新までを行う。公開の前に確認を求める
- 必要なもの: Xcode、Developer ID Application 証明書（Team `3R3JQ22JJF`）、`.env` の公証用の値、ログインキーチェーンの Sparkle EdDSA 秘密鍵、`create-dmg`、`gh`
- `scripts/notarize_and_dmg.sh` はアプリ本体を `MeetingScribe.entitlements` 付きで署名し直し、`REQUIRED_ENTITLEMENTS` が署名に入っていることを確かめる。entitlements を足したら `REQUIRED_ENTITLEMENTS` にも加える

## 動作確認

- 機能変更後はビルド成功だけで完了とせず、Debugアプリを起動して変更した機能を実際に操作し、期待どおり動作することを確認する
- 変更箇所に応じて正常系に加えて主要な異常系・境界条件も確認する
- TCC権限、外部サービス、実機操作などに阻まれて変更フローを最後まで確認できない場合は、未確認部分と理由を明記し、ユーザーに必要な確認を依頼する。未確認のまま「動作確認済み」と報告しない
- 「自動的にアップデートを確認」と Sparkle の同期（`Services/CheckForUpdatesViewModel.swift`）を変更したときは、Debug ビルドの後に `scripts/check_update_settings_sync.swift` をコンパイル・実行し、Sparkle 側の書き込みでも画面のトグルでも落ちずに同期することを確認する（手順はスクリプト冒頭）。Sparkle は同じ値を書いても変更を通知するので、同じ値は書き戻さない
- 画面収録権限は `scripts/check_screen_capture_permission.swift` をDebugアプリと同じbundle ID・開発証明書で署名して確認する
- ウィンドウ閉鎖時のScreenCaptureKit終了通知を確認するときは、`./scripts/run_checks.sh window_close_signal` を実行し、映像フレーム受信後の結果だけを有効とする
- 録画音声を変更したときは、マイクありの実録画にシステム音声とマイク音声の2トラックがあり両方に実データが入ること、マイクなしではシステム音声の1トラックだけになること、および各録画から文字起こし用WAVを正常に抽出・合成できることを確認する
- Whisperモデル導入フローを変更したときは、アプリからモデルを実際にダウンロードし、録画開始の有効化と文字起こし完了まで確認する
- Whisperの引数・バイナリ・VADモデルを変更したときは、冒頭に30秒以上の無音がある日本語音声で「ご視聴ありがとうございました」などの繰り返しが出ないこと、無音のない音声で文字起こしの量・内容が変わらないことを確認する
- 「要約を作成する」のオン/オフ経路を変更したときは、`./scripts/run_checks.sh skip_summary` を実行し、オフ時に `<日時>_<ID先頭8桁>` の録画・文字起こしだけが保存されること、そこから要約を作成すると日時部分を保ったまま会議名へ付け替わること、録画中の設定変更・失敗ジョブ再実行・起動時リカバリ・即時同期が期待どおり動くことを確認する。アプリではオフ・オンそれぞれで録画から保存まで完了すること、オフで要約モデル未選択・Ollama未起動でも録画できること、オフのジョブが再起動後も要約されないことを確認する
- 初回セットアップまたは要約モデル導入フローを変更したときは、Ollama未起動時に次へ進めないこと、古いOllamaでは日本語の更新手順を表示すること、アプリから推奨モデルを実際にダウンロードできること、完了後に選択状態となることを確認する
- 設定ウィンドウはシングルトンとし、「設定を開く」の連打やアプリ再起動で複数枚に増えないことを確認する
- 長文要約の分割・統合処理を変更したときは、`./scripts/run_checks.sh long_summary_input` を実行し、モデルのコンテキスト長を超える合成文字起こしが入力エラーにならず日本語要約まで完了することを確認する。分割が2チャンク以上になる実際の長さの文字起こしでも、部分要約・最終要約が空にならず本文が出力されることを確認する（要約モデルが思考を生成する場合、思考が出力上限を使い切ると本文が空になる）
- Ollamaとの接続・再試行を変更したときは、`scripts/fake_ollama.py <port> <起動までの秒数> <生成で切断する回数>` を起動してから `./scripts/run_checks.sh ollama_reconnect <port>` を実行する。Ollamaの起動が遅れる場合と生成中に1回切断される場合は要約が完了し、切断が再試行上限に達する場合とOllamaが起動しない場合は日本語の接続エラーになることを確認する
- 失敗ジョブの再実行を変更したときは、Debugアプリで失敗ジョブの「再実行」を押し、文字起こしチェックポイントを再利用して要約から完了し、録画履歴へ追加されることを確認する
- 要約のやり直し経路を変更したときは、`./scripts/run_checks.sh resummarize` を実行し、既存ファイル名の日時部分を保ったまま会議名が付け替わり、やり直し前のファイルが残らないことを確認する。やり直しの出力先は現在の保存先設定ではなく既存ファイルのある場所とする
- 録画後パイプラインの再開処理を変更したときは、文字起こし中と要約中のそれぞれでDebugアプリを終了・再起動し、永続キューとチェックポイントから二重実行せず完了することを確認する。文字起こし中の強制終了では、残留Whisperを実行パス照合後に停止してから1プロセスだけで再開することも確認する。蓋を閉じたスリープは処理継続を保証せず、スリープ前に再開待ちへ戻して復帰後に自動再開する
- 録画後ジョブの起動・一時停止・再開の判断（`PipelineJobCoordinator` とその呼び出し）を変更したときは、同じ変更内で `specs/pipeline_jobs.fsl` を更新する。`fslc verify specs/pipeline_jobs.fsl --depth 10` が verified、`--engine induction` が proved になり、`specs/conformance/regenerate.sh` で再生成した照合テスト（`scripts/run_checks.sh` に含む）と `specs/conformance/replay_random_walks.sh` が通ることを確認する。fslc は 5.x が要る
- 初回セットアップの手順・完了の条件・設定への書き込み・ダウンロードの重複防止（`InitialSetupFlow`、`InitialSetupDownloadGate` とその呼び出し）を変更したときは、同じ変更内で `specs/initial_setup.fsl` を更新する。`fslc verify specs/initial_setup.fsl --depth 16 --engine induction` が proved になり、`specs/conformance/regenerate.sh` で再生成した照合テストと `specs/conformance/replay_random_walks.sh` が通ることを確認する
- 録画中に設定済みの保存先フォルダが削除されても、録画完了時に保存先を再作成して完成ファイルを保存できることを境界条件として確認する
- 録画の品質保証上限は5時間。長時間処理を変更したときは、5時間の音声入力に対して `./scripts/run_checks.sh long_audio_extraction <音声ファイル>` を実行し、WAV抽出がメモリへ全量展開されないことを確認する
- 5時間到達時は録画ファイルを正常終了して後処理へ渡し、ユーザーへローカル通知する。この自動終了経路を変更した場合は、短い上限を注入して境界動作を確認する

## エラーレポート（Sentry）

- `Services/CrashReporter.swift` が、ユーザーが送信を選んだときだけ Sentry を動かす。`DiagnosticLogger` の ERROR はイベント、INFO・WARN は直前の経緯（パンくず）として送る。DSN は `Info.plist` の `SentryDSN`
- 送る文字列は `Services/PrivacyScrubber.swift` でパス・ファイル名・会議名・ユーザー名を伏せる。会議名やファイル名を値に持つログのキーを足したら `PrivacyScrubber.sensitiveKeys` に加え、`scripts/check_privacy_scrubber.swift` に例を足す
- 会議の内容（文字起こし・要約の本文）はログにも書かない
- `scripts/release.sh` は Release の dSYM を `sentry-cli` で送る。事前に `sentry-cli login` が必要

## Architecture

```
App/              メニューバー常駐エントリポイント
Features/MenuBar/ メニューバーUI・録画ウィンドウ選択
Features/Settings/ 設定画面・初回必須セットアップ・モデルダウンロード
Services/         Recording / AudioExtractor / Transcription / Summary / Settings / WhisperModel
Domain/Pipeline/  録画停止後パイプライン(音声抽出→文字起こし→要約→保存)
Resources/        whisperバイナリ・dylib群・Silero VADモデル(build_whisper.sh生成物、手で編集しない)
```

- 録画・停止・後処理・保存場所などのライフサイクルを変更した場合は、実装と `internal-docs/application-lifecycle.md` を照合し、同じ変更内で必ず更新する
- 特に停止経路（手動、ScreenCaptureKit通知、ウィンドウ存在確認、5時間上限）を追加・削除・変更した場合は、フロー図、シーケンス図、「録画停止の経路」を同期する

## 制約

- 議事録生成は**日本語**固定(プロンプト変更時は必ず維持。過去に英語生成バグあり)
- `Resources/` のバイナリとVADモデルは `scripts/build_whisper.sh` の生成物。手で編集しない。whisper.cppの版は同スクリプトの `WHISPER_CPP_VERSION`、VADモデルはSHA256で固定する
- 文字起こしはWhisperを `-mc 0` とSilero VAD（`--vad -vm ggml-silero-v6.2.0.bin`）付きで実行する
- マイク音声（自分の声）は「録画開始前に毎回確認」「常に含める」「常に含めない」の設定に従う。初期値は毎回確認。Teamsなど他アプリのミュート状態には連動しないことを確認画面で明示する
- マイクありではシステム音声とマイク音声を別トラックで保持し、文字起こし時に全音声トラックをモノラルへ合成する。マイクなしではマイク権限を要求せず、システム音声トラックだけを録音・文字起こしする
- 録画開始には、選択済みWhisperモデルの実ファイルと、選択済み要約モデル（またはACPコマンド）が必要。設定の「要約を作成する」がオフ（内部キー `skipsSummary = true`）のときだけ要約設定は不要。未設定時は録画を無効化して設定を案内し、存在しない `default` モデルへのフォールバックを行わない
- 要約のオン/オフ設定（`skipsSummary`）は、設定画面の変更を `MenuBarViewModel` へ即時反映し、録画終了時（手動停止・予期しない停止・5時間上限）および失敗ジョブ再実行時に最新値を参照する。文字起こし中・起動時リカバリでも設定がオフであれば要約を実行しない。オフで保存されたジョブは録画と文字起こしを `<日時>_<ジョブID先頭8桁>` の名前で保存し、要約ファイルを作らず、再起動後に要約がオンへ戻されていても要約しない。要約は録画履歴から既存のやり直し経路で作成する
- 初回起動では、保存先、画面収録権限、推奨Whisperモデル、推奨要約モデルがすべて準備できるまでセットアップを完了させない。要約ステップで「要約を作成せずに文字起こしだけ使う」を選んだ場合だけ、要約モデルなしで完了できる。マイク権限は任意で、自分の声を含める録画の開始時にも要求できる
- 要約時はOllamaからモデル固有のコンテキスト長を取得し、長文を部分要約してから段階的に統合する。ユーザーに最大コンテキスト長を設定させず、入力長超過をユーザー向けエラーにしない
- Application Support の保存先は `Services/AppDataPaths.swift` に集約し、Release は `~/Library/Application Support/MeetingScribe/`、Debug は可変データのみ `~/Library/Application Support/MeetingScribe-Dev/` へ分離する。大容量の `WhisperModels/` だけは Release / Debug 共通で `~/Library/Application Support/MeetingScribe/WhisperModels/` を使用する
- 録画中のファイルは Release では `~/Library/Application Support/MeetingScribe/InProgress/`、Debug では `~/Library/Application Support/MeetingScribe-Dev/InProgress/` に `.partial.mp4` として書き込み、正常終了後に設定済み保存先へ移動する。保存先が録画中に削除された場合は終了時に再作成する
- 録画後処理のジョブ状態と文字起こし・要約チェックポイントは Release では `~/Library/Application Support/MeetingScribe/PipelineJobs/`、Debug では `~/Library/Application Support/MeetingScribe-Dev/PipelineJobs/` に永続化する。スリープ、アプリ終了、クラッシュ後は未完了フェーズから自動再開し、完成後に本文を含むチェックポイントを削除する
- ScreenCaptureKit録画はTCC権限が必要でCIでは実行不可。録画以外の層をテスト対象とする
- Debugは製品名 `MeetingScribe Dev`・bundle ID `com.shu-pf.MeetingScribe.dev`、Releaseは製品名 `MeetingScribe`・bundle ID `com.shu-pf.MeetingScribe`（製品版およびTCC権限表示と区別するため分離）
- SwiftUI + Swift 6 strict concurrency、macOS 15.0以降
