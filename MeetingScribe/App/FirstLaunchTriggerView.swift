//
//  FirstLaunchTriggerView.swift
//  MeetingScribe
//

import SwiftUI
import AppKit

/// アプリ起動時に一度だけ表示され、初回なら設定ウィンドウを開く。
/// また、常駐中にアプリアイコン再クリック（`open -a` 等）された際にも設定ウィンドウを前面へ開く。
/// MenuBarExtra の label に仕込むことで、メニューを開かなくても起動時に実行される。
struct FirstLaunchTriggerView: View {
    @Environment(\.openWindow) private var openWindow
    let appDelegate: AppDelegate
    private let settings = SettingsService()

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                appDelegate.onReopen = {
                    openSettingsWindow()
                }
            }
            .task {
                if await !settings.hasSeenFirstLaunchGuidance {
                    openSettingsWindow()
                }
            }
    }

    private func openSettingsWindow() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "settings")
    }
}
