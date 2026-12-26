import Carbon
import Combine
import Foundation

enum HotkeyRegistrationStatus: Equatable, Sendable {
    case registered
    case failed(OSStatus)

    var isRegistered: Bool {
        if case .registered = self { return true }
        return false
    }

    var description: String {
        switch self {
        case .registered:
            return "Active"
        case .failed(let status):
            return "Could not register (OSStatus \(status)) — may conflict with another shortcut"
        }
    }
}

/// Manages global Carbon hotkeys without requiring Accessibility permission.
@MainActor
final class HotkeyManager: ObservableObject {
    @Published private(set) var statuses: [CaptureAction: HotkeyRegistrationStatus] = [:]

    var onTrigger: ((CaptureAction) -> Void)?

    private nonisolated(unsafe) var eventHandlerRef: EventHandlerRef?
    private nonisolated(unsafe) var hotKeyRefs: [CaptureAction: EventHotKeyRef] = [:]
    private let signature: OSType = 0x51534854 // 'QSHT'

    private static weak var sharedInstance: HotkeyManager?

    init() {
        Self.sharedInstance = self
        installHandler()
    }

    deinit {
        for (_, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
        }
    }

    func registerAll(from settings: SettingsStore) {
        unregisterAll()
        var updatedStatuses: [CaptureAction: HotkeyRegistrationStatus] = [:]

        for action in CaptureAction.allCases {
            let shortcut = settings.shortcut(for: action)
            var ref: EventHotKeyRef?
            let hotKeyID = EventHotKeyID(signature: signature, id: action.hotKeySignatureID)
            let status = RegisterEventHotKey(
                shortcut.keyCode,
                shortcut.modifiers,
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &ref
            )

            if status == noErr, let ref {
                hotKeyRefs[action] = ref
                updatedStatuses[action] = .registered
            } else {
                updatedStatuses[action] = .failed(status)
            }
        }

        statuses = updatedStatuses
    }

    func unregisterAll() {
        for (_, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
    }

    private func installHandler() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, eventRef, _ -> OSStatus in
            guard let eventRef else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr else { return status }

            let actionID = hotKeyID.id
            Task { @MainActor in
                HotkeyManager.sharedInstance?.handleHotKey(id: actionID)
            }
            return noErr
        }

        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )
    }

    private func handleHotKey(id: UInt32) {
        guard let action = CaptureAction.allCases.first(where: { $0.hotKeySignatureID == id }) else {
            return
        }
        onTrigger?(action)
    }
}
