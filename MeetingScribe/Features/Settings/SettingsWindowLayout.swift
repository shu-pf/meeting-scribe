//
//  SettingsWindowLayout.swift
//  MeetingScribe
//

import AppKit
import SwiftUI

/// 設定ウィンドウおよび初回セットアップ画面の固定サイズ設計。
nonisolated enum SettingsWindowMetrics {
    /// 設定画面の固定横幅。4 タブのツールバーと入力欄が窮屈にならず、余白が間延びしない幅。
    static let settingsWidth: CGFloat = 540
    /// 設定画面のコンテンツ高さ下限。
    static let settingsMinContentHeight: CGFloat = 200
    /// 設定画面のコンテンツ高さ上限（ツールバーを含めても 13 インチ MacBook の表示領域内に収まる高さ）。
    static let settingsMaxContentHeight: CGFloat = 620
    /// 初回セットアップ画面の固定サイズ（内部 ScrollView で全ステップを収める）。
    static let initialSetupSize = CGSize(width: 680, height: 590)

    /// 計測したコンテンツ高さを設定ウィンドウの許容範囲へ丸める。
    static func clampedSettingsContentHeight(for measuredHeight: CGFloat) -> CGFloat {
        guard measuredHeight.isFinite, measuredHeight > 0 else {
            return settingsMinContentHeight
        }
        return min(
            max(ceil(measuredHeight), settingsMinContentHeight),
            settingsMaxContentHeight
        )
    }

    /// 計測したコンテンツ高さが上限を超える場合のみ縦スクロールを有効化する。
    static func shouldEnableScroll(for measuredHeight: CGFloat) -> Bool {
        measuredHeight.isFinite && ceil(measuredHeight) > settingsMaxContentHeight
    }

    /// ウィンドウサイズ変化時に画面の可視領域外へはみ出した場合、サイズを保ったまま可視領域内へ収めるフレームを返す（AppKit 左下原点座標）。
    static func constrainedFrame(
        _ frame: CGRect,
        within visibleFrame: CGRect
    ) -> CGRect {
        var result = frame
        if result.width <= visibleFrame.width {
            if result.maxX > visibleFrame.maxX {
                result.origin.x = visibleFrame.maxX - result.width
            }
            if result.minX < visibleFrame.minX {
                result.origin.x = visibleFrame.minX
            }
        } else {
            result.origin.x = visibleFrame.minX
        }

        if result.height <= visibleFrame.height {
            if result.minY < visibleFrame.minY {
                result.origin.y = visibleFrame.minY
            }
            if result.maxY > visibleFrame.maxY {
                result.origin.y = visibleFrame.maxY - result.height
            }
        } else {
            result.origin.y = visibleFrame.maxY - result.height
        }
        return result
    }
}

/// 設定ウィンドウをユーザーリサイズ不可・ズーム／フルスクリーン無効の固定ウィンドウへ整える。
@MainActor
enum SettingsWindowStyle {
    static func applyFixedSize(to window: NSWindow) {
        if window.styleMask.contains(.resizable) {
            window.styleMask.remove(.resizable)
        }
        var behavior = window.collectionBehavior
        behavior.remove(.fullScreenPrimary)
        behavior.remove(.fullScreenAllowsTiling)
        behavior.insert(.fullScreenNone)
        if window.collectionBehavior != behavior {
            window.collectionBehavior = behavior
        }
        if let zoomButton = window.standardWindowButton(.zoomButton), zoomButton.isEnabled {
            zoomButton.isEnabled = false
        }
    }

    static func constrainToVisibleFrame(_ window: NSWindow) {
        guard let screen = window.screen ?? NSScreen.main else { return }
        let current = window.frame
        let target = SettingsWindowMetrics.constrainedFrame(
            current,
            within: screen.visibleFrame
        )
        if abs(target.origin.x - current.origin.x) > 0.5
            || abs(target.origin.y - current.origin.y) > 0.5 {
            window.setFrameOrigin(target.origin)
        }
    }
}

/// SwiftUI の Window に紐づく NSWindow へ固定サイズ・ズーム無効設定を継続適用するビュー。
struct FixedSizeWindowConfigurator: NSViewRepresentable {
    var contentSignature: AnyHashable

    func makeNSView(context: Context) -> WindowObserverView {
        WindowObserverView()
    }

    func updateNSView(_ nsView: WindowObserverView, context: Context) {
        nsView.reapplyIfNeeded()
    }

    final class WindowObserverView: NSView {
        private weak var observedWindow: NSWindow?
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attach(to: window)
        }

        deinit {
            let center = NotificationCenter.default
            for observer in observers {
                center.removeObserver(observer)
            }
        }

        func reapplyIfNeeded() {
            guard let window else { return }
            if observedWindow !== window {
                attach(to: window)
            } else {
                SettingsWindowStyle.applyFixedSize(to: window)
                DispatchQueue.main.async { [weak window] in
                    guard let window else { return }
                    SettingsWindowStyle.applyFixedSize(to: window)
                    SettingsWindowStyle.constrainToVisibleFrame(window)
                }
            }
        }

        private func attach(to newWindow: NSWindow?) {
            let center = NotificationCenter.default
            for observer in observers {
                center.removeObserver(observer)
            }
            observers.removeAll()
            observedWindow = newWindow

            guard let newWindow else { return }
            SettingsWindowStyle.applyFixedSize(to: newWindow)

            // SwiftUI がウィンドウ初期化やレイアウト更新の直後に styleMask や位置を変えるケースを抑止する。
            DispatchQueue.main.async { [weak newWindow] in
                guard let newWindow else { return }
                SettingsWindowStyle.applyFixedSize(to: newWindow)
                SettingsWindowStyle.constrainToVisibleFrame(newWindow)
            }

            let names: [NSNotification.Name] = [
                NSWindow.didBecomeKeyNotification,
                NSWindow.didResizeNotification,
            ]
            for name in names {
                let token = center.addObserver(
                    forName: name,
                    object: newWindow,
                    queue: .main
                ) { [weak newWindow] _ in
                    MainActor.assumeIsolated {
                        guard let newWindow else { return }
                        SettingsWindowStyle.applyFixedSize(to: newWindow)
                        SettingsWindowStyle.constrainToVisibleFrame(newWindow)
                    }
                }
                observers.append(token)
            }
        }
    }
}
