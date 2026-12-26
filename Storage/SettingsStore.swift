import AppKit
import Carbon
import Combine
import CoreGraphics
import Foundation
import ServiceManagement

enum CaptureAction: String, CaseIterable, Codable, Identifiable, Sendable {
    case areaCapture
    case windowCapture
    case fullscreenCapture
    case previousAreaCapture
    case ocrCapture
    case recordVideo
    case scrollingCapture

    var id: String { rawValue }

    var title: String {
        switch self {
        case .areaCapture: return "Capture Area"
        case .windowCapture: return "Capture Window"
        case .fullscreenCapture: return "Capture Fullscreen"
        case .previousAreaCapture: return "Capture Previous Area"
        case .ocrCapture: return "Capture Text (OCR)"
        case .recordVideo: return "Record Screen (MP4 / GIF)"
        case .scrollingCapture: return "Scrolling Capture"
        }
    }

    var symbolName: String {
        switch self {
        case .areaCapture: return "viewfinder"
        case .windowCapture: return "macwindow"
        case .fullscreenCapture: return "rectangle.inset.filled"
        case .previousAreaCapture: return "arrow.counterclockwise"
        case .ocrCapture: return "text.viewfinder"
        case .recordVideo: return "record.circle"
        case .scrollingCapture: return "arrow.up.and.down.text.horizontal"
        }
    }

    var hotKeySignatureID: UInt32 {
        switch self {
        case .areaCapture: return 1
        case .windowCapture: return 2
        case .fullscreenCapture: return 3
        case .previousAreaCapture: return 4
        case .ocrCapture: return 5
        case .recordVideo: return 6
        case .scrollingCapture: return 7
        }
    }
}

struct HotkeyShortcut: Codable, Equatable, Sendable {
    /// Carbon virtual key code (e.g. `kVK_ANSI_4`).
    var keyCode: UInt32
    /// Carbon modifier flags (`cmdKey`, `shiftKey`, `optionKey`, `controlKey`).
    var modifiers: UInt32

    /// Default shortcuts intentionally avoid Apple's ⌘⇧3, ⌘⇧4, and ⌘⇧5.
    static func defaultShortcut(for action: CaptureAction) -> HotkeyShortcut {
        let ctrlShift = UInt32(controlKey | shiftKey)
        switch action {
        case .areaCapture:
            return HotkeyShortcut(keyCode: UInt32(kVK_ANSI_4), modifiers: ctrlShift)
        case .windowCapture:
            return HotkeyShortcut(keyCode: UInt32(kVK_ANSI_5), modifiers: ctrlShift)
        case .fullscreenCapture:
            return HotkeyShortcut(keyCode: UInt32(kVK_ANSI_3), modifiers: ctrlShift)
        case .previousAreaCapture:
            return HotkeyShortcut(keyCode: UInt32(kVK_ANSI_6), modifiers: ctrlShift)
        case .ocrCapture:
            return HotkeyShortcut(keyCode: UInt32(kVK_ANSI_O), modifiers: ctrlShift)
        case .recordVideo:
            return HotkeyShortcut(keyCode: UInt32(kVK_ANSI_V), modifiers: ctrlShift)
        case .scrollingCapture:
            return HotkeyShortcut(keyCode: UInt32(kVK_ANSI_S), modifiers: ctrlShift)
        }
    }

    var menuKeyEquivalent: String {
        Self.keyName(for: keyCode).lowercased()
    }

    var menuModifierMask: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers & UInt32(cmdKey) != 0 { flags.insert(.command) }
        if modifiers & UInt32(shiftKey) != 0 { flags.insert(.shift) }
        if modifiers & UInt32(optionKey) != 0 { flags.insert(.option) }
        if modifiers & UInt32(controlKey) != 0 { flags.insert(.control) }
        return flags
    }

    var displayString: String {
        var parts = ""
        if modifiers & UInt32(controlKey) != 0 { parts += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { parts += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { parts += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { parts += "⌘" }
        parts += Self.keyName(for: keyCode)
        return parts
    }

    static func keyName(for keyCode: UInt32) -> String {
        switch Int(keyCode) {
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        case kVK_Space: return "Space"
        case kVK_Return: return "↩"
        default: return "Key(\(keyCode))"
        }
    }
}

enum OverlayCorner: String, CaseIterable, Codable, Identifiable, Sendable {
    case bottomLeft
    case bottomRight

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bottomLeft: return "Bottom Left"
        case .bottomRight: return "Bottom Right"
        }
    }
}

struct PreviousAreaSelection: Codable, Equatable, Sendable {
    let displayID: UInt32
    /// Top-left image pixel rect on that display.
    let pixelRect: CGRect
}

@MainActor
final class SettingsStore: ObservableObject {
    static let shared = SettingsStore()

    private let defaults: UserDefaults

    private enum Keys {
        static let hotkeys = "quickshot.hotkeys"
        static let overlayCorner = "quickshot.overlayCorner"
        static let autoDismissSeconds = "quickshot.autoDismissSeconds"
        static let includeWindowShadow = "quickshot.includeWindowShadow"
        static let previousArea = "quickshot.previousArea"
        static let ocrUsesLanguageCorrection = "quickshot.ocrUsesLanguageCorrection"
        static let historyMaxSizeMB = "quickshot.historyMaxSizeMB"
        static let historyMaxAgeDays = "quickshot.historyMaxAgeDays"
        static let recordSystemAudio = "quickshot.recordSystemAudio"
        static let recordMicrophone = "quickshot.recordMicrophone"
        static let videoCodec = "quickshot.videoCodec"
        static let autoCopyToClipboard = "quickshot.autoCopyToClipboard"
        static let hasShownWelcome = "quickshot.hasShownWelcome"
    }

    @Published var hotkeys: [CaptureAction: HotkeyShortcut] {
        didSet { saveHotkeys() }
    }

    @Published var overlayCorner: OverlayCorner {
        didSet { defaults.set(overlayCorner.rawValue, forKey: Keys.overlayCorner) }
    }

    @Published var autoDismissSeconds: Double {
        didSet { defaults.set(autoDismissSeconds, forKey: Keys.autoDismissSeconds) }
    }

    @Published var includeWindowShadow: Bool {
        didSet { defaults.set(includeWindowShadow, forKey: Keys.includeWindowShadow) }
    }

    @Published var previousArea: PreviousAreaSelection? {
        didSet { savePreviousArea() }
    }

    /// Off by default so code snippets are not altered by language correction.
    @Published var ocrUsesLanguageCorrection: Bool {
        didSet { defaults.set(ocrUsesLanguageCorrection, forKey: Keys.ocrUsesLanguageCorrection) }
    }

    @Published var historyMaxSizeMB: Double {
        didSet { defaults.set(historyMaxSizeMB, forKey: Keys.historyMaxSizeMB) }
    }

    @Published var historyMaxAgeDays: Int {
        didSet { defaults.set(historyMaxAgeDays, forKey: Keys.historyMaxAgeDays) }
    }

    @Published var recordSystemAudio: Bool {
        didSet { defaults.set(recordSystemAudio, forKey: Keys.recordSystemAudio) }
    }

    @Published var recordMicrophone: Bool {
        didSet { defaults.set(recordMicrophone, forKey: Keys.recordMicrophone) }
    }

    @Published var videoCodec: VideoCodecOption {
        didSet { defaults.set(videoCodec.rawValue, forKey: Keys.videoCodec) }
    }

    /// Automatically copies every captured screenshot to the clipboard so snap -> Cmd+V works instantly.
    @Published var autoCopyToClipboard: Bool {
        didSet { defaults.set(autoCopyToClipboard, forKey: Keys.autoCopyToClipboard) }
    }

    @Published var hasShownWelcome: Bool {
        didSet { defaults.set(hasShownWelcome, forKey: Keys.hasShownWelcome) }
    }

    @Published var launchAtLogin: Bool = false

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        }
    }

    func refreshLaunchAtLoginStatus() {
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        if let data = defaults.data(forKey: Keys.hotkeys),
           let decoded = try? JSONDecoder().decode([String: HotkeyShortcut].self, from: data) {
            var map: [CaptureAction: HotkeyShortcut] = [:]
            for action in CaptureAction.allCases {
                map[action] = decoded[action.rawValue] ?? HotkeyShortcut.defaultShortcut(for: action)
            }
            self.hotkeys = map
        } else {
            var map: [CaptureAction: HotkeyShortcut] = [:]
            for action in CaptureAction.allCases {
                map[action] = HotkeyShortcut.defaultShortcut(for: action)
            }
            self.hotkeys = map
        }

        if let rawCorner = defaults.string(forKey: Keys.overlayCorner),
           let corner = OverlayCorner(rawValue: rawCorner) {
            self.overlayCorner = corner
        } else {
            self.overlayCorner = .bottomLeft
        }

        let storedDismiss = defaults.double(forKey: Keys.autoDismissSeconds)
        self.autoDismissSeconds = storedDismiss > 0 ? storedDismiss : 8.0

        if defaults.object(forKey: Keys.includeWindowShadow) != nil {
            self.includeWindowShadow = defaults.bool(forKey: Keys.includeWindowShadow)
        } else {
            self.includeWindowShadow = true
        }

        if let data = defaults.data(forKey: Keys.previousArea),
           let decoded = try? JSONDecoder().decode(PreviousAreaSelection.self, from: data) {
            self.previousArea = decoded
        } else {
            self.previousArea = nil
        }

        if defaults.object(forKey: Keys.ocrUsesLanguageCorrection) != nil {
            self.ocrUsesLanguageCorrection = defaults.bool(forKey: Keys.ocrUsesLanguageCorrection)
        } else {
            self.ocrUsesLanguageCorrection = false
        }

        let storedMaxSize = defaults.double(forKey: Keys.historyMaxSizeMB)
        self.historyMaxSizeMB = storedMaxSize > 0 ? storedMaxSize : 500.0

        let storedMaxAge = defaults.integer(forKey: Keys.historyMaxAgeDays)
        self.historyMaxAgeDays = storedMaxAge > 0 ? storedMaxAge : 30

        if defaults.object(forKey: Keys.recordSystemAudio) != nil {
            self.recordSystemAudio = defaults.bool(forKey: Keys.recordSystemAudio)
        } else {
            self.recordSystemAudio = true
        }

        self.recordMicrophone = defaults.bool(forKey: Keys.recordMicrophone)

        if let rawCodec = defaults.string(forKey: Keys.videoCodec),
           let codec = VideoCodecOption(rawValue: rawCodec) {
            self.videoCodec = codec
        } else {
            self.videoCodec = .h264
        }

        if defaults.object(forKey: Keys.autoCopyToClipboard) != nil {
            self.autoCopyToClipboard = defaults.bool(forKey: Keys.autoCopyToClipboard)
        } else {
            self.autoCopyToClipboard = true
        }

        self.hasShownWelcome = defaults.bool(forKey: Keys.hasShownWelcome)
        self.launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    func shortcut(for action: CaptureAction) -> HotkeyShortcut {
        hotkeys[action] ?? HotkeyShortcut.defaultShortcut(for: action)
    }

    func setShortcut(_ shortcut: HotkeyShortcut, for action: CaptureAction) {
        hotkeys[action] = shortcut
    }

    func resetHotkeysToDefaults() {
        var map: [CaptureAction: HotkeyShortcut] = [:]
        for action in CaptureAction.allCases {
            map[action] = HotkeyShortcut.defaultShortcut(for: action)
        }
        hotkeys = map
    }

    // MARK: - Temporary Drag File Directory

    static var tempDragDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("QuickShotDrag", isDirectory: true)
    }

    /// Cleans up temporary drag PNG files on launch.
    static func cleanupTempDragFiles() {
        let dir = tempDragDirectory
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for file in files {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    private func saveHotkeys() {
        var stringKeyed: [String: HotkeyShortcut] = [:]
        for (action, shortcut) in hotkeys {
            stringKeyed[action.rawValue] = shortcut
        }
        if let data = try? JSONEncoder().encode(stringKeyed) {
            defaults.set(data, forKey: Keys.hotkeys)
        }
    }

    private func savePreviousArea() {
        guard let previousArea else {
            defaults.removeObject(forKey: Keys.previousArea)
            return
        }
        if let data = try? JSONEncoder().encode(previousArea) {
            defaults.set(data, forKey: Keys.previousArea)
        }
    }
}
