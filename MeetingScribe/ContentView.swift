//
//  ContentView.swift
//  MeetingScribe
//
//  Created by Furuse Shugo on 2026/03/07.
//

import SwiftUI

/// 設定ウィンドウのルート。初回起動時は必須セットアップを直接表示し、
/// 完了後に設定画面へ切り替えることで、セットアップ中の通常終了（⌘Q）と完了直後の最新設定表示を両立する。
struct ContentView: View {
    private enum Mode: Hashable {
        case initialSetup
        case settings
    }

    @State private var mode: Mode = SettingsService.hasSeenFirstLaunchGuidanceSynchronously
        ? .settings
        : .initialSetup
    private let settings = SettingsService()

    var body: some View {
        Group {
            switch mode {
            case .initialSetup:
                FirstLaunchGuidanceView {
                    Task {
                        await settings.setHasSeenFirstLaunchGuidance(true)
                        await settings.setInitialSetupStepRawValue(0)
                        mode = .settings
                    }
                }
            case .settings:
                SettingsView()
            }
        }
        .background(FixedSizeWindowConfigurator(contentSignature: mode))
        .onAppear {
            NSApp.setActivationPolicy(.regular)
        }
        .onDisappear {
            NSApp.setActivationPolicy(.accessory)
        }
        .task {
            let hasCompleted = await settings.hasSeenFirstLaunchGuidance
            mode = hasCompleted ? .settings : .initialSetup
        }
    }
}

#Preview {
    ContentView()
        .frame(width: 480, height: 400)
}
