//
//  ErrorReportingDisclosure.swift
//  MeetingScribe
//

import Foundation

/// エラーの自動送信で何を送り、何を送らないかの説明。初回セットアップと設定画面で同じ文を使う。
enum ErrorReportingDisclosure {
    static let text =
        "アプリが落ちたときやエラーが起きたときに、エラーの種類と発生箇所、アプリとmacOSのバージョンを開発者（Sentry）へ送ります。"
        + "会議の録画・文字起こし・要約、会議名、ファイル名は送りません。"
}

/// エラー自動送信の選択状態を扱う純粋ロジック（Sentry SDK 非依存でテスト可能）。
nonisolated enum ErrorReportingPreference {
    static let key = "crashReportingEnabled"

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: key)
    }

    static func hasChosen(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) != nil
    }

    /// 初回セットアップ画面のトグル初期値。
    /// 未選択なら画面上はオンを提示するが、この時点では UserDefaults への書き込みや SDK 起動は行わない。
    static func initialSetupDefaultSelection(
        isAvailable: Bool,
        in defaults: UserDefaults = .standard
    ) -> Bool {
        guard isAvailable else { return false }
        if hasChosen(in: defaults) {
            return isEnabled(in: defaults)
        }
        return true
    }
}
