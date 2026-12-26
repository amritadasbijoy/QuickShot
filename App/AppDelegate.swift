import AppKit
import Carbon
import Combine
import SwiftUI

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem?
    private lazy var coordinator = CaptureCoordinator()
    private var isFinishingBeforeQuit = false
    /// Unit tests launch this app as their host; it must not touch the real history or hotkeys then.
    private static let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    private var settingsWindow: NSWindow?
    private var welcomeWindow: NSWindow?
    private var historyPopover: NSPopover?
    private var openRegularWindows: Set<ObjectIdentifier> = []
    private var cancellables: Set<AnyCancellable> = []

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        guard !Self.isRunningTests else { return }
        coordinator.onOpenEditorRequested = { [weak self] item, image in
            guard let self else { return }
            self.coordinator.editorController.openEditor(
                item: item,
                baseImage: image,
                history: self.coordinator.history,
                onOCR: { [weak self] rendered in
                    self?.coordinator.runOCR(on: rendered)
                },
                onRegisterWindow: { [weak self] window in
                    self?.registerRegularWindow(window)
                },
                windowDelegate: self
            )
        }
        coordinator.onOpenRecordingPreviewRequested = { [weak self] recording, savedToHistory in
            guard let self else { return }
            self.coordinator.recordingPreviewController.present(
                result: recording,
                savedToHistory: savedToHistory,
                history: self.coordinator.history,
                settings: self.coordinator.settings,
                onRegisterWindow: { [weak self] window in
                    self?.registerRegularWindow(window)
                },
                windowDelegate: self
            )
        }
        coordinator.onRecordingStateChanged = { [weak self] in
            self?.updateStatusBarAppearance()
            self?.rebuildMenu()
        }
        coordinator.videoRecorder.$elapsedSeconds
            .combineLatest(coordinator.videoRecorder.$isRecording, coordinator.videoRecorder.$isPaused)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _ in
                self?.updateStatusBarAppearance()
            }
            .store(in: &cancellables)
        setupMenuBar()
        coordinator.start()

        if !coordinator.settings.hasShownWelcome {
            openWelcomeWindow()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !Self.isRunningTests, coordinator.videoRecorder.isBusy else { return .terminateNow }
        guard !isFinishingBeforeQuit else { return .terminateLater }
        isFinishingBeforeQuit = true
        Task { @MainActor in
            await coordinator.finishRecordingBeforeQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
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

    private func updateStatusBarAppearance() {
        guard let button = statusItem?.button else { return }
        if coordinator.videoRecorder.isRecording {
            let symbol = coordinator.videoRecorder.isPaused ? "pause.circle.fill" : "record.circle.fill"
            let config = NSImage.SymbolConfiguration(paletteColors: [coordinator.videoRecorder.isPaused ? .systemOrange : .systemRed])
            let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "Recording")?
                .withSymbolConfiguration(config)
            img?.isTemplate = false
            button.image = img
            button.imagePosition = .imageLeading
            let timerText = VideoRecorderEngine.formattedDuration(coordinator.videoRecorder.elapsedSeconds)
            button.attributedTitle = NSAttributedString(
                string: " \(timerText)",
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
                    .foregroundColor: coordinator.videoRecorder.isPaused ? NSColor.systemOrange : NSColor.systemRed
                ]
            )
        } else {
            button.image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "QuickShot")
            button.image?.isTemplate = true
            button.title = ""
            button.attributedTitle = NSAttributedString(string: "")
        }
    }

    private func rebuildMenu() {
        let menu = NSMenu()

        if coordinator.videoRecorder.isRecording {
            let pauseTitle = coordinator.videoRecorder.isPaused ? "Resume Recording" : "Pause Recording"
            let pauseItem = NSMenuItem(title: pauseTitle, action: #selector(handleTogglePauseRecording), keyEquivalent: "")
            pauseItem.image = NSImage(systemSymbolName: coordinator.videoRecorder.isPaused ? "play.fill" : "pause.fill", accessibilityDescription: nil)
            pauseItem.target = self
            menu.addItem(pauseItem)

            let stopItem = NSMenuItem(title: "Stop Recording", action: #selector(handleStopRecording), keyEquivalent: "")
            stopItem.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: nil)
            stopItem.target = self
            menu.addItem(stopItem)
            menu.addItem(.separator())
        }

        // Section 1: Screenshots
        addSectionHeader("Capture", to: menu)
        for action in [CaptureAction.areaCapture, .windowCapture, .fullscreenCapture, .previousAreaCapture, .scrollingCapture] {
            menu.addItem(makeActionMenuItem(for: action))
        }

        menu.addItem(.separator())

        // Section 2: Screen Recording + 1-click audio toggles
        addSectionHeader("Record", to: menu)
        menu.addItem(makeActionMenuItem(for: .recordVideo))

        let fullscreenRec = NSMenuItem(title: "Record Fullscreen", action: #selector(handleRecordFullscreen), keyEquivalent: "")
        fullscreenRec.image = NSImage(systemSymbolName: "display", accessibilityDescription: nil)
        fullscreenRec.target = self
        menu.addItem(fullscreenRec)

        let sysAudioItem = NSMenuItem(title: "Record System Audio", action: #selector(handleToggleSystemAudio), keyEquivalent: "")
        sysAudioItem.state = coordinator.settings.recordSystemAudio ? .on : .off
        sysAudioItem.image = NSImage(systemSymbolName: "speaker.wave.2", accessibilityDescription: nil)
        sysAudioItem.target = self
        menu.addItem(sysAudioItem)

        let micItem = NSMenuItem(title: "Record Microphone", action: #selector(handleToggleMicrophone), keyEquivalent: "")
        micItem.state = coordinator.settings.recordMicrophone ? .on : .off
        micItem.image = NSImage(systemSymbolName: "mic", accessibilityDescription: nil)
        micItem.target = self
        menu.addItem(micItem)

        menu.addItem(.separator())

        // Section 3: Tools
        addSectionHeader("Tools", to: menu)
        menu.addItem(makeActionMenuItem(for: .ocrCapture))

        let historyItem = NSMenuItem(title: "Capture History…", action: #selector(toggleHistoryPopover), keyEquivalent: "")
        historyItem.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: nil)
        historyItem.target = self
        menu.addItem(historyItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        settingsItem.target = self
        menu.addItem(settingsItem)

        let welcomeItem = NSMenuItem(title: "Quick Start Guide…", action: #selector(openWelcomeWindow), keyEquivalent: "")
        welcomeItem.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
        welcomeItem.target = self
        menu.addItem(welcomeItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit QuickShot", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem?.menu = menu
    }

    private func addSectionHeader(_ title: String, to menu: NSMenu) {
        let header = NSMenuItem.sectionHeader(title: title)
        menu.addItem(header)
    }

    private func makeActionMenuItem(for action: CaptureAction) -> NSMenuItem {
        let shortcut = coordinator.settings.shortcut(for: action)
        let item = NSMenuItem(
            title: action.title,
            action: #selector(handleMenuCaptureAction(_:)),
            keyEquivalent: shortcut.menuKeyEquivalent
        )
        item.keyEquivalentModifierMask = shortcut.menuModifierMask
        item.image = NSImage(systemSymbolName: action.symbolName, accessibilityDescription: action.title)
        item.target = self
        item.representedObject = action.rawValue
        return item
    }

    @objc private func handleToggleSystemAudio() {
        coordinator.settings.recordSystemAudio.toggle()
        rebuildMenu()
    }

    @objc private func handleToggleMicrophone() {
        coordinator.settings.recordMicrophone.toggle()
        rebuildMenu()
    }

    @objc private func openWelcomeWindow() {
        if let existing = welcomeWindow {
            registerRegularWindow(existing)
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let view = WelcomeView(
            settings: coordinator.settings,
            permissions: coordinator.permissions,
            onTryCapture: { [weak self] in
                self?.coordinator.settings.hasShownWelcome = true
                self?.welcomeWindow?.close()
                self?.coordinator.perform(.areaCapture)
            },
            onDismiss: { [weak self] in
                self?.coordinator.settings.hasShownWelcome = true
                self?.welcomeWindow?.close()
            }
        )
        let hosting = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: hosting)
        window.title = "Welcome to QuickShot"
        window.styleMask = [.titled, .closable]
        window.setContentSize(NSSize(width: 480, height: 470))
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self

        welcomeWindow = window
        registerRegularWindow(window)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func handleMenuCaptureAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let action = CaptureAction(rawValue: raw) else {
            return
        }
        coordinator.perform(action)
    }

    @objc private func handleTogglePauseRecording() {
        coordinator.togglePauseVideoRecording()
    }

    @objc private func handleStopRecording() {
        coordinator.stopVideoRecording()
    }

    @objc private func handleRecordFullscreen() {
        coordinator.startFullscreenRecording()
    }

    @objc private func toggleHistoryPopover() {
        if let popover = historyPopover, popover.isShown {
            popover.performClose(nil)
            return
        }
        guard let button = statusItem?.button else { return }

        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 340, height: 420)
        popover.contentViewController = NSHostingController(
            rootView: HistoryPopoverView(
                history: coordinator.history,
                onOpen: { [weak self] item in
                    self?.historyPopover?.performClose(nil)
                    self?.coordinator.openHistoryItem(item)
                },
                onCopy: { [weak self] item in
                    self?.coordinator.copyHistoryItem(item)
                },
                onDelete: { [weak self] item in
                    self?.coordinator.history.delete(itemID: item.id)
                }
            )
        )
        historyPopover = popover
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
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
            history: coordinator.history,
            onHotkeysChanged: { [weak self] in
                self?.coordinator.reloadHotkeys()
                self?.rebuildMenu()
            }
        )

        let hostingController = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hostingController)
        window.title = "QuickShot Settings"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 500, height: 580))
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
        coordinator.editorController.handleWindowClosed(window)
        coordinator.recordingPreviewController.handleWindowClosed(window)
        openRegularWindows.remove(ObjectIdentifier(window))
        if openRegularWindows.isEmpty {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}

// MARK: - History Popover View

private struct HistoryPopoverView: View {
    @ObservedObject var history: HistoryStore
    let onOpen: (CaptureItem) -> Void
    let onCopy: (CaptureItem) -> Void
    let onDelete: (CaptureItem) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Capture History")
                    .font(.headline)
                Spacer()
                Text("\(history.items.count) items")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(12)

            Divider()

            if history.items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("No captures yet")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(history.items) { item in
                            HistoryRowView(
                                item: item,
                                thumbnail: history.loadThumbnailNSImage(for: item),
                                onOpen: { onOpen(item) },
                                onCopy: { onCopy(item) },
                                onDelete: { onDelete(item) }
                            )
                        }
                    }
                    .padding(10)
                }
            }
        }
        .frame(width: 340, height: 420)
    }
}

private struct HistoryRowView: View {
    let item: CaptureItem
    let thumbnail: NSImage?
    let onOpen: () -> Void
    let onCopy: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Color.secondary.opacity(0.2)
                        .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
                }
            }
            .frame(width: 68, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 6))

            VStack(alignment: .leading, spacing: 2) {
                Text("\(Int(item.pixelSize.width)) × \(Int(item.pixelSize.height)) • \(item.kind.rawValue.uppercased())")
                    .font(.caption.weight(.semibold))
                Text(item.createdAt, style: .relative)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            HStack(spacing: 4) {
                Button(action: onOpen) {
                    Image(systemName: "arrow.up.forward.square")
                }
                .buttonStyle(.borderless)
                .help("Open")

                Button(action: onCopy) {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("Copy")

                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .foregroundStyle(.red)
                }
                .buttonStyle(.borderless)
                .help("Delete")
            }
        }
        .padding(8)
        .background(Color.primary.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - SwiftUI Settings View

private struct SettingsView: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var hotkeys: HotkeyManager
    @ObservedObject var permissions: PermissionManager
    @ObservedObject var history: HistoryStore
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
                Toggle("Automatically copy screenshots to clipboard", isOn: $settings.autoCopyToClipboard)
                Toggle("Launch QuickShot at login", isOn: Binding(
                    get: { settings.launchAtLogin },
                    set: { settings.setLaunchAtLogin($0) }
                ))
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

            Section("OCR") {
                Toggle("Use language correction (keep off for code)", isOn: $settings.ocrUsesLanguageCorrection)
            }

            Section("Screen Recording") {
                Toggle("Record system audio", isOn: $settings.recordSystemAudio)
                Toggle("Record microphone (mixed into one track)", isOn: $settings.recordMicrophone)
                Picker("Video codec", selection: $settings.videoCodec) {
                    ForEach(VideoCodecOption.allCases) { codec in
                        Text(codec.title).tag(codec)
                    }
                }
            }

            Section("History Limits") {
                HStack {
                    Text("Max total size")
                    Slider(value: $settings.historyMaxSizeMB, in: 50...2000, step: 50)
                    Text("\(Int(settings.historyMaxSizeMB)) MB")
                        .monospacedDigit()
                        .frame(width: 64, alignment: .trailing)
                }
                .onChange(of: settings.historyMaxSizeMB) { _, newValue in
                    history.enforceLimits(maxSizeMB: newValue, maxAgeDays: settings.historyMaxAgeDays)
                }

                Stepper("Max age: \(settings.historyMaxAgeDays) days", value: $settings.historyMaxAgeDays, in: 1...365)
                    .onChange(of: settings.historyMaxAgeDays) { _, newValue in
                        history.enforceLimits(maxSizeMB: settings.historyMaxSizeMB, maxAgeDays: newValue)
                    }
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear {
            permissions.refreshStatus()
            settings.refreshLaunchAtLoginStatus()
        }
    }
}

// MARK: - First-Launch Welcome / Quick Start Guide

private struct WelcomeView: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var permissions: PermissionManager
    let onTryCapture: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(systemName: "camera.viewfinder")
                    .font(.system(size: 38, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 56, height: 56)
                    .background(Color.accentColor.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 14))

                VStack(alignment: .leading, spacing: 4) {
                    Text("Welcome to QuickShot")
                        .font(.title2.bold())
                    Text("Fast, private screenshots, OCR, and screen recording — right from your menu bar.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                WelcomeRow(
                    icon: "menubar.arrow.up.rectangle",
                    title: "Lives in Your Menu Bar",
                    detail: "Click the camera icon at the top-right of your screen anytime, or use global shortcuts."
                )
                WelcomeRow(
                    icon: "keyboard",
                    title: "Essential Shortcuts",
                    detail: "\(settings.shortcut(for: .areaCapture).displayString) Area/Window  •  \(settings.shortcut(for: .recordVideo).displayString) Record Video  •  \(settings.shortcut(for: .ocrCapture).displayString) Copy Text (OCR)"
                )
                WelcomeRow(
                    icon: "hand.draw",
                    title: "Snap, Drag, or Paste Immediately",
                    detail: "Screenshots auto-copy to your clipboard and appear as a floating card you can drag straight into any app."
                )
            }

            GroupBox {
                HStack {
                    Image(systemName: permissions.hasScreenRecordingPermission ? "checkmark.circle.fill" : "exclamationmark.shield.fill")
                        .foregroundStyle(permissions.hasScreenRecordingPermission ? .green : .orange)
                        .font(.title3)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(permissions.hasScreenRecordingPermission ? "Screen Recording Ready" : "Screen Recording Permission Needed")
                            .font(.subheadline.weight(.semibold))
                        Text(permissions.hasScreenRecordingPermission ? "You're all set to capture." : "Grant access once in System Settings.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if !permissions.hasScreenRecordingPermission {
                        Button("Grant Access") {
                            permissions.openScreenRecordingSettings()
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(4)
            }

            Spacer()

            HStack {
                Button("Got It", action: onDismiss)
                Spacer()
                Button("Take Your First Screenshot", action: onTryCapture)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 480, height: 470)
        .onAppear {
            permissions.refreshStatus()
        }
    }
}

private struct WelcomeRow: View {
    let icon: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(Color.accentColor)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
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
        if event.keyCode == 53 {
            onCancel?()
            return
        }

        let mods = carbonModifiers(from: event.modifierFlags)
        guard mods != 0 else { return }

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
