import AppKit
import Carbon.HIToolbox

/// Supported shortcuts deliberately require Control or Command: macOS may reject
/// Option/Shift-only global registrations. They reserve only the selected chord.
enum QuickLookupShortcut: String, CaseIterable, Identifiable, Sendable {
    case controlShiftD
    case controlShiftL
    case controlOptionCommandD
    case disabled

    static let defaultValue: Self = .controlShiftD
    var id: String { rawValue }

    var label: String {
        switch self {
        case .controlShiftD: return "⌃⇧D"
        case .controlShiftL: return "⌃⇧L"
        case .controlOptionCommandD: return "⌃⌥⌘D"
        case .disabled: return "关闭"
        }
    }

    var binding: (keyCode: UInt32, modifiers: UInt32)? {
        switch self {
        case .controlShiftD: return (UInt32(kVK_ANSI_D), UInt32(controlKey | shiftKey))
        case .controlShiftL: return (UInt32(kVK_ANSI_L), UInt32(controlKey | shiftKey))
        case .controlOptionCommandD: return (UInt32(kVK_ANSI_D), UInt32(controlKey | optionKey | cmdKey))
        case .disabled: return nil
        }
    }
}

enum QuickLookupBindingResult: Equatable, Sendable {
    case applied
    case failed(stage: String, status: Int32)
}

/// Injection boundary lets tests cover settings, failure, and lease replacement
/// without registering a real system-wide key or creating a window.
@MainActor
protocol QuickLookupHotKeyBinding: AnyObject {
    func bind(_ shortcut: QuickLookupShortcut,
              onFire: @escaping @MainActor () -> Void) -> QuickLookupBindingResult
    func stop()
}

/// Uses the system's registered-hotkey mechanism, not a global key monitor or event tap.
/// Carbon sends only our registered chord; its release event avoids held-key toggles.
@MainActor
final class CarbonQuickLookupHotKey: QuickLookupHotKeyBinding {
    private var handler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?
    private var activeID: UInt32?
    private var nextID: UInt32 = 0
    private var activeShortcut: QuickLookupShortcut?
    private var onFire: (@MainActor () -> Void)?

    // Fixed vendor signature excludes unrelated application hotkey events.
    nonisolated fileprivate static let signature: OSType = 0x5749434C // WICL

    func bind(_ shortcut: QuickLookupShortcut,
              onFire: @escaping @MainActor () -> Void) -> QuickLookupBindingResult {
        guard let binding = shortcut.binding else {
            if let hotKey {
                let status = UnregisterEventHotKey(hotKey)
                guard status == noErr else { return .failed(stage: "注销", status: status) }
            }
            hotKey = nil
            activeID = nil
            activeShortcut = nil
            self.onFire = nil
            return .applied
        }

        if activeShortcut == shortcut, hotKey != nil {
            self.onFire = onFire
            return .applied
        }

        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                     eventKind: UInt32(kEventHotKeyReleased))
            let status = InstallEventHandler(GetApplicationEventTarget(), quickLookupDispatch,
                                             1, &spec,
                                             Unmanaged.passUnretained(self).toOpaque(),
                                             &handler)
            guard status == noErr, handler != nil else {
                handler = nil
                return .failed(stage: "安装快捷键处理器", status: status == noErr ? Int32(paramErr) : status)
            }
        }

        // Acquire the new chord first. If another app owns it, keep the old one intact.
        nextID &+= 1
        let id = nextID
        var candidate: EventHotKeyRef?
        let status = RegisterEventHotKey(binding.keyCode, binding.modifiers,
                                         EventHotKeyID(signature: Self.signature, id: id),
                                         GetApplicationEventTarget(), 0, &candidate)
        guard status == noErr, let candidate else {
            return .failed(stage: "注册", status: status == noErr ? Int32(paramErr) : status)
        }

        if let old = hotKey {
            let releaseStatus = UnregisterEventHotKey(old)
            guard releaseStatus == noErr else {
                _ = UnregisterEventHotKey(candidate)
                return .failed(stage: "替换原快捷键", status: releaseStatus)
            }
        }
        hotKey = candidate
        activeID = id
        activeShortcut = shortcut
        self.onFire = onFire
        return .applied
    }

    fileprivate func fire(identifier: UInt32) {
        guard activeID == identifier else { return }
        onFire?()
    }

    /// The application owns this service for its lifetime and explicitly stops it
    /// before termination so the C callback's unretained pointer cannot outlive it.
    func stop() {
        if let hotKey { _ = UnregisterEventHotKey(hotKey) }
        if let handler { _ = RemoveEventHandler(handler) }
        hotKey = nil
        handler = nil
        activeID = nil
        activeShortcut = nil
        onFire = nil
    }
}

// The C function carries no actor isolation. Read only Carbon's scalar hotkey ID;
// then hop to the main actor before touching the registration or any AppKit state.
private func quickLookupDispatch(_ next: EventHandlerCallRef?, _ event: EventRef?,
                                 _ userData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }
    var keyID = EventHotKeyID()
    let status = GetEventParameter(event,
                                   EventParamName(kEventParamDirectObject),
                                   EventParamType(typeEventHotKeyID),
                                   nil, ByteCount(MemoryLayout<EventHotKeyID>.size), nil, &keyID)
    guard status == noErr else { return status }
    guard keyID.signature == CarbonQuickLookupHotKey.signature else {
        return OSStatus(eventNotHandledErr)
    }

    let target = Unmanaged<CarbonQuickLookupHotKey>.fromOpaque(userData).takeUnretainedValue()
    let identifier = keyID.id
    Task { @MainActor [weak target] in
        target?.fire(identifier: identifier)
    }
    return noErr
}
