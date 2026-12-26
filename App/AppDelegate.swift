import AppKit
import Carbon
import SwiftUI

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem?
    private let coordinator = CaptureCoordinator()
    private var settingsWindow: NSWindow?
    private var openRegularWindows: Set<ObjectIdentifier> = []

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupMenuBar()
        coordinator.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // MARK: - Menu Bar

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "QuickShot")
            button.image?.isTemplate = true
        }
        statusItem = item
        rebuildMenu()
    }

    private func rebuildMenu() {
        let menu = NSMenu()

        for action in CaptureAction.allCases {
            let shortcut = coordinator.settings.shortcut(for: action)
            let menuItem = NSMenuItem(
                title: "\(action.title)  (\(shortcut.displayString))",
                action: #selector(handleMenuCaptureAction(_:)),
                keyEquivalent: ""
            )
            menuItem.target = self
            menuItem.representedObject = action.rawValue
            menu.addItem(menuItem)
        }

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit QuickShot", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem?.menu = menu
    }

    @objc private func handleMenuCaptureAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let action = CaptureAction(rawValue: raw) else {
            return
        }
        coordinator.perform(action)
    }

    @objc private func openSettings() {
        if let existing = settingsWindow {
            registerRegularWindow(existing)
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let rootView = SettingsView(
            settings: coordinator.settings,
            hotkeys: coordinator.hotkeys,
            permissions: coordinator.permissions,
            onHotkeysChanged: { [weak self] in
                self?.coordinator.reloadHotkeys()
                self?.rebuildMenu()
            }
        )

        let hostingController = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hostingController)
        window.title = "QuickShot Settings"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 480, height: 460))
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self

        settingsWindow = window
        registerRegularWindow(window)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    // MARK: - Activation Policy Management (.regular while windows open, .accessory otherwise)

    func registerRegularWindow(_ window: NSWindow) {
        openRegularWindows.insert(ObjectIdentifier(window))
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        openRegularWindows.remove(ObjectIdentifier(window))
        if openRegularWindows.isEmpty {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}

// MARK: - SwiftUI Settings View (Milestone 1)

private struct SettingsView: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var hotkeys: HotkeyManager
    @ObservedObject var permissions: PermissionManager
    let onHotkeysChanged: () -> Void

    @State private var recordingAction: CaptureAction?

    var body: some View {
        Form {
            Section("Permissions") {
                HStack {
                    Label(
                        permissions.hasScreenRecordingPermission ? "Screen Recording Granted" : "Screen Recording Denied",
                        systemImage: permissions.hasScreenRecordingPermission ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(permissions.hasScreenRecordingPermission ? .green : .orange)

                    Spacer()

                    Button("Refresh") {
                        permissions.refreshStatus()
                    }

                    Button("Open System Settings") {
                        permissions.openScreenRecordingSettings()
                    }
                }
            }

            Section("Global Hotkeys") {
                ForEach(CaptureAction.allCases) { action in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(action.title)
                            Spacer()
                            HotkeyRecorderButton(
                                shortcut: settings.shortcut(for: action),
                                isRecording: recordingAction == action,
                                onToggleRecording: {
                                    recordingAction = (recordingAction == action) ? nil : action
                                },
                                onCaptured: { newShortcut in
                                    settings.setShortcut(newShortcut, for: action)
                                    recordingAction = nil
                                    onHotkeysChanged()
                                }
                            )
                        }
                        if let status = hotkeys.statuses[action], !status.isRegistered {
                            Text(status.description)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }

                Button("Reset Hotkeys to Defaults") {
                    settings.resetHotkeysToDefaults()
                    onHotkeysChanged()
                }
            }

            Section("Capture & Quick Access") {
                Toggle("Include shadow on window captures", isOn: $settings.includeWindowShadow)

                Picker("Quick Access corner", selection: $settings.overlayCorner) {
                    ForEach(OverlayCorner.allCases) { corner in
                        Text(corner.title).tag(corner)
                    }
                }

                HStack {
                    Text("Auto-close after")
                    Slider(value: $settings.autoDismissSeconds, in: 3...30, step: 1)
                    Text("\(Int(settings.autoDismissSeconds))s")
                        .monospacedDigit()
                        .frame(width: 34, alignment: .trailing)
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear {
            permissions.refreshStatus()
        }
    }
}

private struct HotkeyRecorderButton: View {
    let shortcut: HotkeyShortcut
    let isRecording: Bool
    let onToggleRecording: () -> Void
    let onCaptured: (HotkeyShortcut) -> Void

    var body: some View {
        Button(isRecording ? "Press shortcut…" : shortcut.displayString) {
            onToggleRecording()
        }
        .background(
            HotkeyCaptureRepresentable(
                isRecording: isRecording,
                onCaptured: onCaptured,
                onCancel: onToggleRecording
            )
            .frame(width: 0, height: 0)
        )
    }
}

private struct HotkeyCaptureRepresentable: NSViewRepresentable {
    let isRecording: Bool
    let onCaptured: (HotkeyShortcut) -> Void
    let onCancel: () -> Void

    func makeNSView(context: Context) -> KeyCaptureNSView {
        let view = KeyCaptureNSView()
        view.onCaptured = onCaptured
        view.onCancel = onCancel
        return view
    }

    func updateNSView(_ nsView: KeyCaptureNSView, context: Context) {
        nsView.onCaptured = onCaptured
        nsView.onCancel = onCancel
        nsView.isRecording = isRecording
        if isRecording {
            nsView.window?.makeFirstResponder(nsView)
        }
    }
}

private final class KeyCaptureNSView: NSView {
    var isRecording = false
    var onCaptured: ((HotkeyShortcut) -> Void)?
    var onCancel: (() -> Void)?

    override var acceptsFirstResponder: Bool { isRecording }

    override func keyDown(with event: NSEvent) {
        guard isRecording else {
            super.keyDown(with: event)
            return
        }
        if event.keyCode == 53 { // Esc cancels recording
            onCancel?()
            return
        }

        let mods = carbonModifiers(from: event.modifierFlags)
        guard mods != 0 else { return } // Require at least one modifier key

        onCaptured?(HotkeyShortcut(keyCode: UInt32(event.keyCode), modifiers: mods))
    }

    private func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var result: UInt32 = 0
        if flags.contains(.command) { result |= UInt32(cmdKey) }
        if flags.contains(.shift) { result |= UInt32(shiftKey) }
        if flags.contains(.option) { result |= UInt32(optionKey) }
        if flags.contains(.control) { result |= UInt32(controlKey) }
        return result
    }
}
