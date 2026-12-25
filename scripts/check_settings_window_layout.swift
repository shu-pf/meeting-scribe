// 設定ウィンドウの固定サイズ設計・NSWindow スタイル・可視領域補正を検証する。
// Run via: ./scripts/run_checks.sh settings_window_layout

import AppKit
import Foundation

@main
struct CheckSettingsWindowLayout {
    static func main() {
        checkMetrics()
        checkFrameConstraining()
        checkWindowStyle()
        print("OK: settings_window_layout all passed")
    }

    private static func checkMetrics() {
        // 下限・上限のクランプ
        assertEqual(
            SettingsWindowMetrics.clampedSettingsContentHeight(for: 0),
            SettingsWindowMetrics.settingsMinContentHeight,
            "zero height clamps to min"
        )
        assertEqual(
            SettingsWindowMetrics.clampedSettingsContentHeight(for: -50),
            SettingsWindowMetrics.settingsMinContentHeight,
            "negative height clamps to min"
        )
        assertEqual(
            SettingsWindowMetrics.clampedSettingsContentHeight(for: .nan),
            SettingsWindowMetrics.settingsMinContentHeight,
            "NaN height clamps to min"
        )
        assertEqual(
            SettingsWindowMetrics.clampedSettingsContentHeight(for: 120),
            SettingsWindowMetrics.settingsMinContentHeight,
            "small height clamps to min"
        )
        assertEqual(
            SettingsWindowMetrics.clampedSettingsContentHeight(for: 355.2),
            356,
            "normal height rounds up cleanly"
        )
        assertEqual(
            SettingsWindowMetrics.clampedSettingsContentHeight(for: 900),
            SettingsWindowMetrics.settingsMaxContentHeight,
            "large height clamps to max"
        )

        // スクロール有効化判定
        assertTrue(
            !SettingsWindowMetrics.shouldEnableScroll(
                for: SettingsWindowMetrics.settingsMaxContentHeight
            ),
            "scroll disabled at exact max height"
        )
        assertTrue(
            SettingsWindowMetrics.shouldEnableScroll(
                for: SettingsWindowMetrics.settingsMaxContentHeight + 0.1
            ),
            "scroll enabled above max height"
        )
        assertTrue(
            !SettingsWindowMetrics.shouldEnableScroll(for: .nan),
            "scroll disabled for NaN"
        )

        // 13 インチ MacBook の最小想定可視高さ（1280x800 相当の ~710pt）に収まること
        let maxEstimatedTotalHeight = SettingsWindowMetrics.settingsMaxContentHeight + 52
        assertTrue(
            maxEstimatedTotalHeight <= 700,
            "settings max window height fits 13-inch MacBook visible area"
        )
        assertTrue(
            SettingsWindowMetrics.initialSetupSize.height + 32 <= 700,
            "initial setup window height fits 13-inch MacBook visible area"
        )
    }

    private static func checkFrameConstraining() {
        // 13 インチ MacBook の可視領域（AppKit 左下原点: Dock 65pt, MenuBar 25pt）
        let visible = CGRect(x: 0, y: 65, width: 1280, height: 710)

        // すでに収まっている場合は移動しない
        let inside = CGRect(x: 300, y: 200, width: 540, height: 400)
        assertEqual(
            SettingsWindowMetrics.constrainedFrame(inside, within: visible),
            inside,
            "frame inside visible area stays unchanged"
        )

        // 下端が Dock より下へはみ出した場合、サイズを保ったまま持ち上げる
        let belowBottom = CGRect(x: 300, y: -80, width: 540, height: 647)
        let lifted = SettingsWindowMetrics.constrainedFrame(belowBottom, within: visible)
        assertEqual(lifted.size, belowBottom.size, "size preserved when lifting")
        assertEqual(lifted.minY, visible.minY, "minY clamped to visible minY")
        assertTrue(lifted.maxY <= visible.maxY, "maxY stays within visible maxY")

        // 右端が画面外へはみ出した場合、左側へ収める
        let pastRight = CGRect(x: 900, y: 200, width: 680, height: 590)
        let shiftedLeft = SettingsWindowMetrics.constrainedFrame(pastRight, within: visible)
        assertEqual(shiftedLeft.size, pastRight.size, "size preserved when shifting left")
        assertEqual(shiftedLeft.maxX, visible.maxX, "maxX clamped to visible maxX")

        // 上端がメニューバーより上へはみ出した場合、下側へ収める
        let aboveTop = CGRect(x: 300, y: 500, width: 540, height: 400)
        let lowered = SettingsWindowMetrics.constrainedFrame(aboveTop, within: visible)
        assertEqual(lowered.maxY, visible.maxY, "maxY clamped to visible maxY")
    }

    private static func checkWindowStyle() {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 540, height: 400),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: true
        )
        window.collectionBehavior = [.fullScreenPrimary, .fullScreenAllowsTiling]

        SettingsWindowStyle.applyFixedSize(to: window)

        assertTrue(
            !window.styleMask.contains(.resizable),
            "resizable styleMask must be removed"
        )
        assertTrue(
            window.styleMask.contains(.titled)
                && window.styleMask.contains(.closable)
                && window.styleMask.contains(.miniaturizable),
            "titled, closable, miniaturizable must remain intact"
        )
        assertTrue(
            !window.collectionBehavior.contains(.fullScreenPrimary),
            "fullScreenPrimary must be removed"
        )
        assertTrue(
            !window.collectionBehavior.contains(.fullScreenAllowsTiling),
            "fullScreenAllowsTiling must be removed"
        )
        assertTrue(
            window.collectionBehavior.contains(.fullScreenNone),
            "fullScreenNone must be set"
        )
        assertTrue(
            window.standardWindowButton(.zoomButton)?.isEnabled == false,
            "zoom button must be disabled"
        )

        // 冪等性の確認
        SettingsWindowStyle.applyFixedSize(to: window)
        assertTrue(
            !window.styleMask.contains(.resizable)
                && window.standardWindowButton(.zoomButton)?.isEnabled == false,
            "applyFixedSize is idempotent"
        )
    }

    private static func assertTrue(_ condition: Bool, _ message: String) {
        if !condition {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }

    private static func assertEqual<T: Equatable>(
        _ actual: T,
        _ expected: T,
        _ message: String
    ) {
        if actual != expected {
            fputs("FAIL: \(message) (actual=\(actual), expected=\(expected))\n", stderr)
            exit(1)
        }
    }
}
