import AppKit
import Carbon.HIToolbox

extension MenuShortcut {
    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection([.control, .option, .shift, .command])
        guard !flags.isDisjoint(with: [.command, .control, .option]),
              let raw = event.characters(byApplyingModifiers: [])?.uppercased(), raw.count == 1,
              let character = raw.first, character.isLetter || character.isNumber || raw == " ",
              !(flags == .command && "QWZRHVMXCAOSN".contains(character)) else { return nil }
        var label = ""
        if flags.contains(.control) { label += "⌃" }
        if flags.contains(.option) { label += "⌥" }
        if flags.contains(.shift) { label += "⇧" }
        if flags.contains(.command) { label += "⌘" }
        self.init(keyCode: UInt32(event.keyCode), modifiers: flags.rawValue, label: label + (raw == " " ? "Space" : raw))
    }

    var carbonFlags: UInt32 {
        let flags = NSEvent.ModifierFlags(rawValue: modifiers)
        var bits = 0
        if flags.contains(.command) { bits |= cmdKey }
        if flags.contains(.control) { bits |= controlKey }
        if flags.contains(.option) { bits |= optionKey }
        if flags.contains(.shift) { bits |= shiftKey }
        return UInt32(bits)
    }
}

/// Register only the explicit key combination. No global keyboard monitor or
/// Accessibility permission is required. The controller owns this for app life.
@MainActor
final class MemoryShortcut {
    private var handler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?
    private var current: MenuShortcut?
    var toggle: (() -> Void)?

    func install(_ shortcut: MenuShortcut?) -> Bool {
        guard shortcut != current else { return true }
        guard let shortcut else { clear(); return true }
        guard shortcut.carbonFlags != 0 else { return false }
        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
                guard let context, let event else { return OSStatus(eventNotHandledErr) }
                var key = EventHotKeyID()
                let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                               EventParamType(typeEventHotKeyID), nil,
                                               MemoryLayout<EventHotKeyID>.size, nil, &key)
                guard status == noErr, key.signature == 0x486E6368 else { return OSStatus(eventNotHandledErr) }
                let owner = Unmanaged<MemoryShortcut>.fromOpaque(context).takeUnretainedValue()
                MainActor.assumeIsolated { owner.toggle?() }
                return noErr
            }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
            guard result == noErr else { return false }
        }
        var newKey: EventHotKeyRef?
        let key = EventHotKeyID(signature: 0x486E6368, id: 1) // Hnch
        guard RegisterEventHotKey(shortcut.keyCode, shortcut.carbonFlags, key, GetApplicationEventTarget(),
                                  0, &newKey) == noErr else { return false }
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = newKey
        current = shortcut
        return true
    }

    func clear() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
        hotKey = nil
        handler = nil
        current = nil
    }
}
