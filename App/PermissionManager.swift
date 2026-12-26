import AppKit
import AVFoundation
import Combine
import CoreGraphics
import Foundation
import ScreenCaptureKit

@MainActor
final class PermissionManager: ObservableObject {
    static let shared = PermissionManager()

    @Published private(set) var hasScreenRecordingPermission: Bool = false

    private let firstLaunchAskedKey = "quickshot.screenRecordingFirstLaunchAsked"

    private init() {
        refreshStatus()
    }

    func refreshStatus() {
        hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
    }

    /// Ask for Screen Recording permission on first launch only.
    func requestScreenRecordingOnFirstLaunchIfNeeded() {
        refreshStatus()
        guard !hasScreenRecordingPermission else { return }

        if !UserDefaults.standard.bool(forKey: firstLaunchAskedKey) {
            UserDefaults.standard.set(true, forKey: firstLaunchAskedKey)
            _ = CGRequestScreenCaptureAccess()
            refreshStatus()
        }
    }

    /// Checks Screen Recording permission before capture.
    /// If denied, presents a clear alert with a direct button to System Settings.
    func ensureScreenRecordingPermission() -> Bool {
        refreshStatus()
        if hasScreenRecordingPermission {
            return true
        }
        presentScreenRecordingDeniedAlert(wasRevokedWhileRunning: false)
        return false
    }

    /// Called if ScreenCaptureKit fails due to revoked or expired Screen Recording authorization
    /// while QuickShot is already running.
    func handleScreenRecordingPermissionLost() {
        refreshStatus()
        presentScreenRecordingDeniedAlert(wasRevokedWhileRunning: true)
    }

    func isPermissionError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain {
            return nsError.code == SCStreamError.userDeclined.rawValue
        }
        return !CGPreflightScreenCaptureAccess()
    }

    func openScreenRecordingSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Microphone Permission (asked only when mic is turned on)

    func ensureMicrophonePermission() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            if !granted {
                presentPermissionAlert(
                    title: "Microphone Permission Needed",
                    message: "QuickShot needs Microphone access to record voiceover audio. Enable QuickShot in System Settings → Privacy & Security → Microphone.",
                    settingsURLString: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
                )
            }
            return granted
        default:
            presentPermissionAlert(
                title: "Microphone Permission Denied",
                message: "Enable QuickShot in System Settings → Privacy & Security → Microphone to record voiceover audio.",
                settingsURLString: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
            )
            return false
        }
    }

    // MARK: - Accessibility Permission (asked only on first use of Auto-Scroll)

    func ensureAccessibilityPermission() -> Bool {
        if AXIsProcessTrusted() {
            return true
        }
        presentPermissionAlert(
            title: "Accessibility Permission Needed for Auto-Scroll",
            message: "Auto-scroll sends scroll events to capture long pages. Enable QuickShot in System Settings → Privacy & Security → Accessibility (or use Manual scrolling capture).",
            settingsURLString: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        )
        return false
    }

    private func presentPermissionAlert(title: String, message: String, settingsURLString: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")

        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: settingsURLString) {
            NSWorkspace.shared.open(url)
        }
    }

    private func presentScreenRecordingDeniedAlert(wasRevokedWhileRunning: Bool) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = wasRevokedWhileRunning
            ? "Screen Recording Permission Required Again"
            : "Screen Recording Permission Needed"
        alert.informativeText = wasRevokedWhileRunning
            ? "macOS revoked or refreshed Screen Recording permission for QuickShot. Re-enable QuickShot in System Settings → Privacy & Security → Screen & System Audio Recording, then retry."
            : "QuickShot needs Screen Recording permission to capture your screen. Enable QuickShot in System Settings → Privacy & Security → Screen & System Audio Recording."
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            openScreenRecordingSettings()
        }
    }
}
