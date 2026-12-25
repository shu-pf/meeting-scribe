# アプリケーションライフサイクル

MeetingScribe の起動から録画、文字起こし、要約、ファイル保存までの流れを、実装に基づいてまとめます。

## 全体フロー

```mermaid
flowchart TD
    Launch["アプリ起動<br/>MeetingScribeApp"] --> AppLog["起動情報を診断ログへ記録"]
    AppLog --> MenuBar["MenuBarExtra を表示"]
    AppLog --> Sparkle["Sparkle Updater を開始"]
    MenuBar --> FirstLaunch{"初回起動か"}
    FirstLaunch -- Yes --> Settings["設定ウィンドウと<br/>必須セットアップを表示"]
    FirstLaunch -- No --> Idle["メニューバーで待機"]
    Settings --> SetupOutput["保存先を選択"]
    SetupOutput --> SetupPermissions["必須の画面収録権限と<br/>任意のマイク権限を確認"]
    SetupPermissions --> SetupWhisper["推奨Whisperモデル<br/>large-v3-turboをダウンロード"]
    SetupWhisper --> SetupSummaryChoice{"要約方法の選択"}
    SetupSummaryChoice -- Ollama --> SetupOllama{"Ollamaが起動しているか"}
    SetupOllama -- No --> OllamaGuide["Ollamaのインストール・起動を案内"]
    OllamaGuide --> SetupOllama
    SetupOllama -- Yes --> SetupSummary["Macのメモリに応じたGemma 4を<br/>Ollama APIでダウンロード"]
    SetupSummary --> SetupComplete["設定を保存して<br/>初期設定完了"]
    SetupSummaryChoice -- ACP エージェント --> SetupACP["ACP エージェント・コマンド設定と<br/>任意の接続テスト"]
    SetupACP --> SetupComplete
    SetupSummaryChoice -- 要約なし --> SetupComplete
    SetupComplete --> Idle

    Idle --> OpenMenu["ユーザーがメニューを開く"]
    OpenMenu --> LoadContent["ScreenCaptureKit から<br/>ディスプレイ・ウィンドウ一覧を取得"]
    LoadContent --> SelectTarget["録画対象を選択"]
    LoadContent -. 取得失敗 .-> UIError["エラー表示と診断ログ記録"]

    SelectTarget --> WhisperCheck{"選択済みWhisperモデルの<br/>実ファイルがあるか<br/>(Scribe v2選択時はAPIキーがあるか)"}
    WhisperCheck -- No --> WhisperGuide["録画を無効化し<br/>モデルのダウンロードまたは<br/>APIキー保存を案内"]
    WhisperCheck -- Yes --> SummaryModelCheck{"要約設定が有効か<br/>(Ollamaモデル / ACPコマンド)<br/>または「要約を作成する」がオフか"}
    SummaryModelCheck -- No --> SummaryModelGuide["録画を無効化し<br/>要約モデルまたはACP設定を案内"]
    SummaryModelCheck -- Yes --> MicPreference{"マイク設定"}
    MicPreference -- 毎回確認 --> MicDialog["自分の声を含めるか確認"]
    MicPreference -- 常に含める --> WithMic["マイクあり"]
    MicPreference -- 常に含めない --> WithoutMic["マイクなし"]
    MicDialog -- 含める --> WithMic
    MicDialog -- 含めない --> WithoutMic
    WithMic --> OutputCheck{"出力フォルダ設定済みか"}
    WithoutMic --> OutputCheck
    OutputCheck -- No --> UIError
    OutputCheck -- Yes --> SecurityScope["出力フォルダの<br/>Security-Scoped Access を開始"]
    SecurityScope --> OutputPrepare["保存先がなければ再作成"]
    OutputPrepare --> Permissions{"必要な権限"}
    Permissions -- 画面収録未許可 --> UIError
    Permissions -- マイクあり・マイク未許可 --> MicPermission["マイク権限を要求"]
    MicPermission -- 拒否 --> UIError
    MicPermission -- 許可 --> Staging["Application Support の<br/>InProgress に .partial.mp4 を作成"]
    Permissions -- 画面収録許可・マイクなし --> Staging
    Staging --> CaptureSetup["SCContentFilter / SCStreamConfiguration<br/>AVAssetWriter を構築"]
    CaptureSetup --> Capture["SCStream.startCapture"]
    Capture -. 開始失敗 .-> UIError

    Capture --> Recording["録画中<br/>映像 H.264 / システム音声 AAC<br/>選択時のみマイク音声 AAC"]
    Recording --> WindowPoll["ウィンドウ録画時は<br/>通知欠落対策として2秒ごとに存在確認"]
    WindowPoll --> Recording

    Recording --> ManualStop["ユーザーが録画停止"]
    Recording --> StreamStop["SCStream が予期せず停止"]
    Recording --> WindowGone["対象ウィンドウの閉鎖を検知"]
    Recording --> DurationLimit["5時間の品質保証上限"]

    ManualStop --> StopCapture["SCStream.stopCapture"]
    DurationLimit --> LimitNotify["上限到達をローカル通知"]
    LimitNotify --> StopCapture
    StopCapture --> Drain["映像処理キューをドレイン"]
    StreamStop --> UnexpectedFinalize["予期しない停止としてWriterを確定"]
    WindowGone --> UnexpectedFinalize
    Drain --> Finalize["AVAssetWriterを確定"]
    UnexpectedFinalize --> Finalize
    Finalize -. 確定失敗 .-> UIError

    Finalize --> RecreateOutput["保存先が消えていれば再作成"]
    RecreateOutput --> MoveOutput[".partial.mp4 を保存先へ移動"]
    MoveOutput --> Pipeline["録画後パイプラインをバックグラウンド開始"]
    Pipeline --> PersistJob["ジョブ・モデル・保存先Bookmarkを<br/>Application Supportへ永続化"]
    PersistJob --> Transcribe["音声抽出<br/>Whisper (またはScribe v2) で<br/>日本語文字起こし<br/>（WhisperはVADで無音区間を除外）"]
    Transcribe --> Transcript["文字起こしチェックポイントと<br/>Markdownを保存"]
    Transcript --> SkipCheck{"ジョブまたは最新設定で<br/>「要約を作成する」がオフか"}
    SkipCheck -- オフ --> SaveWithoutSummary["録画・文字起こしを<br/>日時＋ID先頭8桁の名前で保存"]
    SaveWithoutSummary --> Notify
    SkipCheck -- オン --> SummaryBackend{"ジョブの要約エンジン"}
    SummaryBackend -- Ollama --> OllamaReady{"Ollamaが応答するか"}
    OllamaReady -- No --> OllamaWait["最大3分待つ"]
    OllamaWait --> OllamaReady
    OllamaReady -- Yes --> Summarize["Ollamaで日本語要約"]
    Summarize -. 接続切れ .-> OllamaReady
    SummaryBackend -- ACP --> SummarizeACP["ACPエージェント(stdio JSON-RPC)で<br/>日本語要約<br/>(権限要求は自動拒否)"]
    Summarize --> SummaryCheckpoint["要約結果と完成名を<br/>チェックポイント保存"]
    SummarizeACP --> SummaryCheckpoint
    SummaryCheckpoint --> Save["録画を完成名へ移動し<br/>文字起こし・要約を保存"]
    Save --> Notify["完了状態を表示してローカル通知"]
    Transcribe --> SystemSleep["システムスリープ"]
    Summarize --> SystemSleep
    SummarizeACP --> SystemSleep
    SystemSleep --> Waiting["タスクをキャンセルし<br/>再開待ちとして永続化"]
    Waiting --> Wake["復帰・アプリ再起動"]
    Wake --> ResumeCheckpoint{"利用できる<br/>チェックポイント"}
    ResumeCheckpoint -- なし --> Transcribe
    ResumeCheckpoint -- 文字起こし済み --> SummaryBackend
    ResumeCheckpoint -- 要約済み --> Save
    Transcribe -. 失敗 .-> PipelineError["パイプライン失敗を表示・記録"]
    Summarize -. 失敗 .-> PipelineError
    SummarizeACP -. 失敗 .-> PipelineError
    OllamaWait -. 3分応答なし .-> PipelineError
    PipelineError --> Retry["再実行ボタン"]
    Retry --> Waiting
```

## 初回必須セットアップ

`FirstLaunchTriggerView` は、初期設定完了フラグがない場合に設定ウィンドウを開きます。また、メニューバー常駐中にアプリアイコンが再クリック（`open -a` 等）された場合も `AppDelegate.applicationShouldHandleReopen` 経由で設定ウィンドウを前面へ開きます。設定画面は `Window` シーンで1枚だけ生成し、初回案内とメニューバーの「設定を開く」・アプリ再クリックが同時または繰り返し呼ばれても既存ウィンドウを前面へ戻します。`ContentView` は初回未完了時に `FirstLaunchGuidanceView` をルートビューとして直接表示し（モーダルシートで通常終了を阻害せず、⌘Q やウィンドウ閉鎖が可能）、完了時に `hasSeenFirstLaunchGuidance` を保存して `SettingsView` へ切り替えることで最新設定を即座に反映します。`FirstLaunchGuidanceView` と `InitialSetupViewModel` が次の6ステップを順番に表示し、各ステップの必須条件を満たすまで「次へ」を無効にします。現在のステップもUserDefaultsへ保存するため、権限反映のための再起動やウィンドウ閉鎖が発生しても途中から再開できます。また、ステップ1のエラー自動送信トグルは表示時点では Sentry SDK を起動せず、ユーザーが次へ進んだタイミングで選択を反映します。

1. ローカル処理、必要容量、セットアップ内容の説明
2. 録画・文字起こし・要約の完成ファイルを置く保存先の選択
3. 必須の画面収録権限と、任意のマイク権限の確認
4. 推奨文字起こしモデル `large-v3-turbo` のダウンロードと選択
5. 要約方法の選択。「Ollama（ローカル）」「ACP エージェント」「要約なし」の3択から選ぶ。Ollama選択時は起動確認と推奨モデルのダウンロード・選択を行う。ACP選択時はプリセット（Claude Code / Codex / Gemini CLI / OpenCode）またはカスタムコマンドを設定し、その場で接続テストできる。「要約なし」を選ぶと設定の「要約を作成する」をオフ（内部キー `skipsSummary = true`）にして次へ進む
6. 設定内容の確認とセットアップ完了

Whisperモデルは製品版と開発版で共有する `~/Library/Application Support/MeetingScribe/WhisperModels/` 配下へ保存します。要約モデルはOllamaの `POST /api/pull` をストリーミングで呼び出し、進捗を画面へ表示します。Ollamaの起動と導入済みモデルは `GET /api/tags` で確認します。Ollama本体がない場合は公式ダウンロード、Applicationsへの導入、初回起動を番号付きで案内します。インストール済みでAPIが停止している場合は、セットアップ画面からOllamaを起動できます。モデル取得時にOllamaから更新要求が返った場合は、英語のAPIエラーをそのまま表示せず、最新版の導入手順と公式ダウンロードへのリンクを日本語で表示します。

手順の進め方と設定への書き込みの判断は `InitialSetupFlow` に集めています。

- 完了の操作では、保存先フォルダ・画面収録権限・文字起こしモデル・要約モデル（または要約なし）をその場で読み直します。欠けていれば完了せず、欠けている最初のステップへ戻します。途中で再起動して保存済みのステップから再開した場合も、この確認を通ります。
- おすすめの文字起こしモデルのファイルが既にあれば、それを選びます。Debug版と配布版はモデルの置き場所を共有し、設定は共有しないので、ファイルだけ先にあることがあります。
- 「要約なし」を選んだあとでも、おすすめの要約モデルが見つかるか取得できたら、そのモデルを選んで要約をオンに戻します（初回セットアップで明示的に「要約なし」または「ACP」を選択中の背景確認では上書きしません）。
- モデルのダウンロードは `InitialSetupDownloads` がアプリで1つずつ持ちます。設定ウィンドウを閉じても続き、開き直した画面は同じダウンロードの進み具合を表示し、2本目を始めません。終わったときのモデルの選択は、画面が閉じていても反映します。
- ステップの移動は画面上で即座に確定し、UserDefaultsへの書き込みは判断した順に1つずつ反映します。

この設計は `specs/initial_setup.fsl` に FSL で書いています。完了したら録画できる設定がそろっていること、要約モデルが見つかったら要約がオンに戻ること、ダウンロードが同時に1本までであること、表示中のステップが保存されていることは、`fslc verify --engine induction` で証明しています。`specs/conformance/` の照合テストは、`InitialSetupFlow` と `InitialSetupDownloadGate` を仕様どおりに動かし、画面で押せない操作を直接送っても状態が変わらないことも確かめます。

推奨要約モデルはGemma 4です。日本語を含む140以上の言語、長いコンテキスト、要約品質とローカル実行時の容量バランスを理由に、物理メモリ24GB以上では `gemma4:12b`（約7.6GB）、それ未満では量子化された軽量モデル `gemma4:e2b-it-qat`（約4.3GB）を選びます。

## コンポーネント間のシーケンス

```mermaid
sequenceDiagram
    actor User as ユーザー
    participant UI as MenuBarView
    participant VM as MenuBarViewModel
    participant RS as RecordingService
    participant SC as ScreenCaptureKit
    participant AW as AVAssetWriter
    participant PL as RecordingPipeline
    participant WH as Whisper
    participant OL as Ollama / ACPエージェント
    participant FS as ローカルファイル
    participant LOG as DiagnosticLogger

    User->>UI: 録画対象を選択して開始
    UI->>VM: startRecording()
    VM->>VM: マイク設定を確認
    opt 「録画開始前に毎回確認」
        VM-->>UI: 自分の声を含めるか確認
        User->>UI: 含める / 含めない
    end
    VM->>LOG: 録画開始操作とincludeMicrophone
    VM->>VM: Whisper実ファイルと、要約設定（Ollama / ACP）または「要約を作成する」オフを再確認
    VM->>FS: InProgress/<UUID>.partial.mp4 を準備
    VM->>RS: startRecording(stagingURL, includeMicrophone, ...)
    RS->>SC: 共有可能コンテンツ取得・ストリーム開始
    RS->>AW: Writerと映像入力を作成
    SC-->>RS: 映像・システム音声・選択時のみマイク音声サンプル
    RS->>AW: H.264映像 / 1本または2本のAAC音声トラックを追加
    RS-->>VM: 録画開始成功

    alt ユーザーが停止
        User->>UI: 録画を終了
        UI->>VM: stopRecording()
        VM->>RS: stopRecording()
        RS->>SC: stopCapture()
    else 5時間の上限に到達
        RS-->>VM: onMaximumDurationReached
        VM-->>User: 上限到達通知
        RS->>SC: stopCapture()
    else ScreenCaptureKit停止通知
        SC-->>RS: didStopWithError
        RS-->>VM: onStreamStoppedUnexpectedly
        VM->>LOG: 予期しない停止
    else 対象ウィンドウが存在確認から消失
        RS->>SC: 2秒ごとに全Spaceを含めてウィンドウ一覧を取得
        RS-->>VM: onStreamStoppedUnexpectedly
    end

    RS->>AW: endSession / markAsFinished / finishWriting
    AW-->>VM: .partial.mp4 URL
    VM->>FS: 保存先を再確認・再作成
    VM->>FS: .partial.mp4 を設定済み保存先へ移動
    VM->>PL: processRecording(finalizedRecordingURL)
    PL->>WH: 日本語文字起こし（-mc 0、Silero VAD）
    WH-->>PL: 文字起こし本文
    PL->>FS: 文字起こしMarkdownを保存

    alt 「要約を作成する」がオン
        PL->>OL: 日本語要約を要求
        OL-->>PL: 会議タイトル・要約本文
        PL->>FS: 要約Markdownを保存
        PL->>FS: 録画を日時＋会議名の完成名へ移動
    else 「要約を作成する」がオフ
        PL->>FS: 録画・文字起こしを日時＋ID先頭8桁の名前へ移動
    end
    PL-->>VM: PipelineResult
    VM->>LOG: パイプライン完了
    VM-->>User: 完了表示・ローカル通知
```

## 各フェーズの責務

| フェーズ | 主な実装 | 責務 |
|---|---|---|
| 起動 | `MeetingScribeApp`、`FirstLaunchTriggerView` | メニューバー常駐、Sparkle開始、未完了なら初回必須セットアップを表示、通知権限要求 |
| 初回設定 | `FirstLaunchGuidanceView`、`InitialSetupViewModel`、`InitialSetupFlow` | 保存先・必須の画面収録権限・任意のマイク権限を確認し、推奨Whisperモデルと要約設定（OllamaのGemma 4 / ACPエージェント / 要約なし）が整うまで完了を許可しない |
| 対象選択 | `MenuBarViewModel.loadShareableContent()` | 画面・ウィンドウ一覧の取得とUI用モデルへの変換 |
| 録画開始前 | `MenuBarViewModel.startRecording()` | マイク設定を解決し、選択済みWhisperモデルの実ファイル、選択済み要約設定（OllamaモデルまたはACPコマンド。「要約を作成する」がオフなら不要）、保存先、必要な権限を確認して作業ファイルのURLを準備 |
| 録画開始 | `RecordingService.startRecording()` | マイク選択に応じたキャプチャフィルタ、解像度、SCStream、AVAssetWriterの構築 |
| 録画中 | `RecordingStreamOutput` | 映像とシステム音声、選択時のみマイク音声のタイムスタンプ補正、H.264/AAC書き込み |
| ウィンドウ監視 | `RecordingService.pollWindowExistence()` | ScreenCaptureKit終了通知が来ない場合のフォールバックとして、2秒間隔で対象ウィンドウの存在を確認。別Spaceのウィンドウも存在対象に含める |
| 録画時間監視 | `RecordingService.stopAtMaximumDuration()` | 5時間で正常停止し、ユーザーへ品質保証上限の到達を通知 |
| 録画停止 | `RecordingService.stopRecording()` | キャプチャ停止、キューのドレイン、Writerの正常終了 |
| 予期しない停止 | `RecordingStreamDelegate`、`handleStreamStoppedUnexpectedly()` | システム側停止やウィンドウ閉鎖時にも録画ファイルを可能な限り確定 |
| 録画ファイル確定 | `MenuBarViewModel.finalizeRecording()` | 消えた保存先を再作成し、Application Supportの作業ファイルを設定済み保存先へ移動 |
| 後処理 | `RecordingPipeline.processRecording()` | 全音声トラックの合成、Whisper文字起こし、OllamaまたはACPエージェントによる日本語要約（「要約を作成する」がオフなら省略）、チェックポイント、録画・Markdownの完成名への移動・保存 |
| 要約の作成・やり直し | `RecordingPipeline.resummarize()`、`MenuBarViewModel.resummarize()` | 録画履歴の保存済み文字起こしから要約を作成（要約なしの録画）またはやり直し、既存ファイル名の日時部分を保ったまま会議名へ付け替え |
| 後処理の復旧 | `PipelineJobStore`、`PipelineJobCoordinator`、`MenuBarViewModel` | ジョブと保存先Bookmarkを永続化し、スリープ・終了・クラッシュ後に未完了フェーズから再開 |
| 録画履歴 | `RecordingHistoryStore`、`MenuBarViewModel` | 録画ごとの履歴JSONとファイルBookmarkをApplication Supportへ永続化し、保存先変更後も過去の録画を表示 |
| UI状態と通知 | `MenuBarViewModel` | 録画・パイプライン状態、エラー表示、完了通知 |
| 診断 | `DiagnosticLogger`、`DiagnosticLogStore` | OSLogとローカルファイルへ処理状態・エラーを記録 |

## 録画停止の経路

録画終了には4つの経路があります。

1. ユーザーによる手動停止
   - `SCStream.stopCapture()` を呼び、映像処理キューをドレインしてからWriterを確定します。
2. ScreenCaptureKitによる予期しない停止
   - `SCStreamDelegate.stream(_:didStopWithError:)` からWriter確定処理へ進みます。
3. 録画対象ウィンドウの存在確認によるフォールバック停止
   - ウィンドウ閉鎖時に `didStopWithError` が必ず通知されるとは限らないため、ウィンドウ録画時だけ2秒間隔で対象IDを確認します。
   - IDが見つからない場合は、予期しない停止と同じWriter確定処理へ進みます。
   - 一覧取得そのものが失敗した場合は録画を止めず、次回の確認で再試行します。
4. 5時間の品質保証上限による自動停止
   - 通常の `stopRecording()` を使ってファイルを正常終了し、手動停止と同じ後処理へ渡します。
   - 上限到達をユーザーへローカル通知します。

ウィンドウ存在確認は終了判定の主経路ではなく、ScreenCaptureKit終了通知の欠落を補うために残しています。`SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false)` を使用するため、対象が別のSpaceに移動して画面上に見えていないだけの場合は閉鎖として扱いません。終了通知の挙動を再評価するときは、`scripts/check_window_close_signal.swift` で映像フレーム受信後の結果を確認します。

## 録画ファイルの保存場所と確定

録画中のファイルは設定済み保存先へ直接書かず、アプリのApplication Support配下（`AppDataPaths` が解決する可変データ領域）へ一時保存します。

```text
Release: ~/Library/Application Support/MeetingScribe/InProgress/<UUID>.partial.mp4
Debug:   ~/Library/Application Support/MeetingScribe-Dev/InProgress/<UUID>.partial.mp4
```

Writerの正常終了後、設定済み保存先が録画中に削除されていれば同じパスへフォルダを再作成し、作業ファイルを `recording_<日時>.mp4` として移動します。その後、録画後パイプラインが同じ出力フォルダ内で日時と会議名を含む完成名へ移動します。長時間録画を複製しないため、いずれもコピーではなくファイル移動です。

正常に移動できて作業フォルダが空なら `InProgress` を削除します。移動失敗やアプリの異常終了で `.partial.mp4` が残った場合は自動削除せず、復旧可能な状態で保全します。

## 録画履歴

録画履歴は現在の保存先フォルダを表示のたびに走査せず、録画後パイプラインの完了時に録画単位のJSONとして永続化します。

```text
Release: ~/Library/Application Support/MeetingScribe/RecordingHistory/
Debug:   ~/Library/Application Support/MeetingScribe-Dev/RecordingHistory/
├── Records/
│   └── <録画ジョブID>.json
└── legacy-output-folder-import-v1
```

各レコードには安定したUUID、録画日時、会議名、録画・文字起こし・要約のパスとSecurity-Scoped Bookmarkを保存します。新しい保存先を選んだ場合も既存レコードは変更せず、新しい録画だけを新しい保存先へ記録します。そのため、保存先変更前後の録画を同じ履歴に表示できます。

初回移行時だけ、設定中の保存先から完成名の録画と対応するMarkdownを読み取り、履歴レコードへ変換します。移行完了マーカーにより同じフォルダを繰り返し取り込みません。録画ファイルがFinderなどから削除された場合はレコードを自動削除せず「ファイルなし」として表示し、ユーザーが履歴メタデータだけを削除できます。

## 録画後パイプライン

作業ファイルを設定済み保存先へ移動できた時点で、UI上の新しい録画操作を妨げない独立した `Task` による後処理を開始します。録画開始前に選択済みWhisperモデルの実ファイルと、選択済み要約設定（OllamaモデルまたはACPコマンド）を必須とします。設定の「要約を作成する」がオフ（`skipsSummary = true`）の録画だけは要約設定を必須とせず、要約を省略します。存在しない `default` モデルへのフォールバックは行いません。

ジョブは開始前に `PipelineJobStore` へ保存します。保存内容はジョブID、録画パス、録画日時、録画終了時点で選択されていたWhisper/Ollamaモデル、要約方式（Ollama/ACP）とACPコマンド・引数・任意モデルID、要約スキップ設定（`skipsSummary`）、保存先パスとSecurity-Scoped Bookmark、現在フェーズとフェーズ更新時刻です。録画中に「要約を作成する」を切り替えた場合も録画終了時に最新設定を読み取り、文字起こし完了直前や起動時リカバリ・失敗ジョブ再実行でも要約オフ設定を反映します。一方で要約オフで保存されたジョブは、後から要約をオンへ戻して再起動しても要約を実行しません。「要約スキップ」や要約方式の値を持たない旧バージョンのジョブは、現在設定が要約オフでなければOllamaで要約します。

```text
Release: ~/Library/Application Support/MeetingScribe/PipelineJobs/
Debug:   ~/Library/Application Support/MeetingScribe-Dev/PipelineJobs/
├── Manifests/<ジョブID>.json
└── Work/<ジョブID>/
    ├── transcript.txt
    ├── summary.json
    ├── whisper.pid（Whisper実行中のみ）
    ├── acp.pid（ACPエージェント実行中のみ）
    └── acp-cwd-<UUID>/（ACP実行中の一時隔離作業ディレクトリ）
```

1. 出力フォルダへのSecurity-Scoped Accessを取得
2. 録画の全音声トラック（システム音声、選択時のみマイク音声）をモノラルへ合成し、WAVをストリーミング抽出
3. 選択済みモデルでWhisper CLIを `-l ja -mc 0 --vad -vm <同梱のggml-silero-v6.2.0.bin>` として実行し、日本語で文字起こし。無音区間はSilero VADでWhisperへ渡さず、前の区間の文字をプロンプトへ引き継がない
4. 文字起こし本文をチェックポイントへ保存し、固有ジョブID付きの文字起こしMarkdownも先に保存
   - ジョブまたは最新設定で「要約を作成する」がオフなら、録画と文字起こしを `<日時>_<ジョブID先頭8桁>` の名前で保存して10へ進む。要約ファイルは作らない
5. 要約エンジンに応じて要約を実行
   - **Ollama**: `/api/show` からモデル固有のコンテキスト長を取得し、安全な入力長を超える場合は部分要約・段階的統合を経て最終要約
   - **ACP エージェント**: `ACPSummaryService` がログインシェル `PATH`（センチネル抽出）と標準パスからコマンドを解決し、独立プロセスグループと空の隔離一時ディレクトリ（`cwd`）で stdio JSON-RPC 2.0 により `initialize`（`fs`/`terminal` 無効）→ `session/new` →（必要時 `session/set_config_option` / `session/set_model`）→ `session/prompt` を実行。`session/update` の `agent_message_chunk`（text）だけを連結し、`session/request_permission` は `reject_once` / `reject_always`（未提示時のみ `cancelled`）で自動拒否、未対応クライアント要求には `-32601` を返す。通常長は1回で処理し、150KB（UTF-8）超の長文は既存の階層分割・統合へフォールバックする
6. 統合した会議内容を、発言にない決定・担当・期限・次の行動を補完せず、全体概要と話題別の本文に整理する日本語固定プロンプトで最終要約
7. 日時と会議タイトルから重複しない完成ファイル名を生成し、要約結果と一緒にチェックポイントへ保存
8. 録画と文字起こしを完成名へ移動し、要約を出力フォルダへ保存
9. 完了状態をUIへ反映し、ローカル通知を送信
10. 完了後、文字起こし本文と要約本文を含む作業チェックポイントを削除

macOSは蓋を閉じるとシステム自体がスリープするため、閉じている間の処理継続は保証しません。`NSWorkspace.willSleepNotification` を受けるとWhisperプロセス、Ollama通信、ACPエージェント（`session/cancel` 送信後にプロセス終了）をキャンセルし、ジョブを再開待ちとして永続化します。`NSWorkspace.didWakeNotification` ではキャンセル完了を待ってから同じジョブIDを1回だけ再開します。

起動・一時停止・再開してよいかの判断は `PipelineJobCoordinator` に集めています。Swift の `Task` は実行1回分（Run）ごとに `MenuBarViewModel` が持ち、Coordinator が返した Run だけを起動・キャンセルします。

- 同じジョブの Run は同時に1つまでです。登録中のジョブ、一時停止中、再開待ち以外のジョブは起動しません
- スリープの通知は、一時停止中でも毎回処理します。復帰処理がキャンセル完了を待っている間に録画を止めてから再び蓋を閉じても、そのあとに始まったジョブを止めて再開待ちに戻します
- スリープのたびに世代を進めます。復帰処理は開始時の世代を持ち、待ち終えた時点で世代が変わっていれば（待っている間に再びスリープした）一時停止を解かず、次の復帰処理に再開を任せます
- 一時停止中（スリープ中や、復帰処理が待っている間）に録画停止・ストリームの予期しない停止・要約のやり直しで作られたジョブは、保存までは行い、実行せずに再開待ちにします。復帰処理がまとめて再開します

この設計は `specs/pipeline_jobs.fsl` に FSL で書いています。二重実行しないことと、スリープ中にキャンセルされていない Run が走らないことは `fslc verify --engine induction` で証明しています。起きている間に再開待ちのジョブがいずれ起動されることは、深さ10までの有界検査で確かめています。`specs/conformance/` の照合テストは、仕様から生成したテストと、実コードをランダムに動かした軌跡の `fslc replay` で、Coordinator が仕様どおりに動くことを確かめます。

アプリ終了やクラッシュで通知処理を完了できなかった場合も、起動時に `waiting`、`transcribing`、`summarizing`、`saving` のジョブをすべて再開待ちへ正規化します。`transcript.txt` があればWhisperを省略し、`summary.json` があれば要約を省略して保存から再開します。完成ファイル名も要約チェックポイント内で確定済みなので、保存中断後の再実行で別名ファイルや重複ファイルを作りません。

Whisper起動中は `whisper.pid`、ACPエージェント起動中は `acp.pid`（PID・プロセスグループID・プロセス開始時刻・実体バイナリパス）をジョブ作業領域へ記録します。アプリが強制終了すると子プロセスや孫プロセスが残る場合があるため、再開時はWhisperは実行パス照合、ACPは開始時刻（マイクロ秒精度）および初期化後の実体パス照合を行ったうえでプロセスグループごと停止してから再実行します。PIDが別プロセスへ再利用されていた場合は停止しません。

再起動直後はアプリがOllamaより先に起動し、再開したジョブがOllamaの起動前に要約を要求することがあります。`SummaryService` は要約の開始前に `GET /api/tags` が応答するまで最大3分待ち、生成中にOllamaへの接続が切れた場合も応答を待ってから同じ段階を最大3回までやり直します。それでも接続できない場合は、英語の通信エラーではなく、Ollamaの起動を確認して再実行するよう日本語で表示します。

ローカルLLMの負荷で発熱し、macOSが緊急再起動した事例があるため、`num_ctx` はモデルが対応していても32768を上限にします。`num_ctx` はKVキャッシュを最大長で確保するので、131072では12B級モデルでも負荷が過大でした。また、`ProcessInfo.thermalState` が `serious` 以上の間は次の生成を始めず、最大20分まで冷えるのを待ちます。

設定画面では最大コンテキスト長をユーザーに指定させません。`SummaryService` がOllamaの `POST /api/show` からモデル固有のコンテキスト長を取得し、プロンプトと生成出力の予約領域を差し引いた安全なUTF-8バイト数で入力を分割します。各部分は質問と回答、合意、未確定の内容を発言の確度のまま要点化します。その合計がまだ上限を超える場合も同じ制約で再度グループ化・圧縮するため、会議時間や文字起こし量によって入力長超過エラーをユーザーへ返さない構造です。最終結果は会議全体の概要と話題別の番号付き本文へ整理し、発言にない決定事項やアクションを補完しません。ローカルで同一モデルを並列実行するとメモリ競合が起きやすいため、部分要約は順次実行します。

録画停止ごとに `PipelineJob` を追加し、文字起こし・要約・保存の3工程（要約なしのジョブは文字起こし・保存の2工程、要約の作成・やり直しは要約・保存の2工程）、完了済み工程、現在工程の経過時間、失敗の状態をメニューバーの「録画」セクションへ表示します。経過時間は実際の処理割合として扱わず、現在の工程が継続中であることを示します。複数の録画後処理は独立したタスクとして並行実行され、進行中・再開待ち・失敗の項目を録画履歴の上で確認できます。完了ジョブは重複表示せず、永続化された録画履歴へ統合し、録画日時・会議名・文字起こし/要約の有無を表示します。履歴項目からFinderで録画ファイルを開けます。文字起こしが残っている履歴項目からは、要約が無ければ要約を作成し、あればやり直せます。どちらも現在の保存先設定ではなく既存ファイルのある場所で、日時部分を保ったまま会議名へ付け替えます。失敗時は対象ジョブへエラーメッセージと「再実行」ボタンを表示し、診断ログへエラーのdomain、code、descriptionを残します。再実行するとジョブを再開待ちへ戻して同じジョブIDで実行し直し、作業領域に残ったチェックポイントから未完了の工程だけを処理します。

## 診断ログ

診断ログは次の場所に保存されます。

```text
Release: ~/Library/Application Support/MeetingScribe/Logs/com.shu-pf.MeetingScribe.log
Debug:   ~/Library/Application Support/MeetingScribe-Dev/Logs/com.shu-pf.MeetingScribe.dev.log
```

- 保存先ディレクトリは `AppDataPaths` により Release（`MeetingScribe/Logs/`）と Debug（`MeetingScribe-Dev/Logs/`）で分離し、ファイル名も `<bundle-id>.log` とする
- 1ファイル最大5MB
- 3世代のバックアップを保持
- DEBUGレベルは性能への影響を避けるためOSLogのみに出力
- INFO、WARN、ERRORをローカルファイルへ永続保存
- 会議の文字起こし本文や要約本文は記録しない

設定画面は、内容を開く前に推測できるよう「録画」「AIモデル」「起動・更新」「ログ・情報」の4タブに分けます。診断ログは「ログ・情報」タブからログファイルを直接開くか、Finderで表示できます。

## 調査時に確認するログ

録画が突然終了した場合は、該当時刻付近を次の順で確認します。

1. `[MenuBar] 録画開始操作`
2. `[Recording] 録画開始要求`
3. `[MenuBar] 録画中状態へ遷移` の `stagingURL` と `destinationURL`
4. `[Recording] 録画開始成功`
5. 停止理由
   - 手動停止: `[MenuBar] 録画停止操作`
   - ScreenCaptureKit通知: `[Recording] ストリームが停止しました`
   - ウィンドウ存在確認: `[Recording] 録画元ウィンドウが存在しない`
   - 5時間上限: `[Recording] 録画が5時間の品質保証上限に到達`
6. 予期しない停止の場合は `[Recording] handleStreamStoppedUnexpectedly`
7. `[MenuBar] 完成した録画を保存先へ移動`
8. `[Pipeline]` または `[MenuBar] 録画後パイプライン`

エラー行には可能な範囲でNSErrorのdomain、code、descriptionを含めます。
