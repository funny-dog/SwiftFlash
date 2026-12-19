import AppKit
import SwiftUI

struct KeyBinding: Codable, Hashable {
    let key: String
    let mask: UInt
    var flags: NSEvent.ModifierFlags { .init(rawValue: mask) }

    init(_ key: String, _ flags: NSEvent.ModifierFlags) {
        self.key = key.lowercased()
        var modifiers = flags.intersection([.command, .shift, .control, .option])
        if key.first?.isUppercase == true { modifiers.insert(.shift) }
        mask = key.isEmpty ? 0 : modifiers.rawValue
    }

    var label: String {
        guard !key.isEmpty else { return "" }
        var result = ""
        if flags.contains(.control) { result += "⌃" }
        if flags.contains(.option) { result += "⌥" }
        if flags.contains(.shift) { result += "⇧" }
        if flags.contains(.command) { result += "⌘" }
        if let n = key.unicodeScalars.first?.value, (0xf704...0xf71b).contains(n) {
            return result + "F\(n - 0xf703)"
        }
        return result + (["\r": "↵", " ": "Space", "=": "+"][key] ?? key.uppercased())
    }

    var recordable: Bool {
        guard key.count == 1, let scalar = key.unicodeScalars.first else { return false }
        if (0xf704...0xf71b).contains(scalar.value) { return true }
        guard !flags.intersection([.command, .control, .option]).isEmpty,
              scalar.isASCII && scalar.value >= 32 && scalar.value < 127 else { return false }
        if flags.contains(.command) && ["q","h","m"," ","\t","\u{60}"].contains(key) { return false }
        return true
    }
}

@MainActor
final class ShortcutStore: ObservableObject {
    static let shared = ShortcutStore()
    struct Entry: Identifiable {
        let id: String
        let title: String
        let original: KeyBinding
        let item: NSMenuItem
    }

    private let defaults: UserDefaults
    private let storageKey = "swiftflash.shortcuts"
    @Published private(set) var entries: [Entry] = []
    @Published private(set) var recording: String?
    @Published private(set) var error = ""
    @Published private var changes: [String: KeyBinding] = [:]
    private var reserved = Set<KeyBinding>()
    private weak var recordingWindow: NSWindow?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: storageKey),
           let saved = try? JSONDecoder().decode([String: KeyBinding].self, from: data) {
            changes = saved.filter { $0.value.key.isEmpty || $0.value.recordable }
        }
    }

    func install(in menu: NSMenu) {
        let functions: [String: KeyBinding] = [
            "goToDefinitionAction:": .init("\u{f70f}", []), "findReferencesAction:": .init("\u{f70f}", .shift),
            "renameSymbolAction:": .init("\u{f705}", []), "nextDiagnosticAction:": .init("\u{f70b}", []),
            "previousDiagnosticAction:": .init("\u{f70b}", .shift)
        ]
        var list: [Entry] = []
        reserved = [.init("=", [.command, .shift]), .init("[", [.command, .option]), .init("]", [.command, .option])]
        for item in menu.items.flatMap({ $0.submenu?.items ?? [] }) {
            guard let action = item.action else { continue }
            let name = NSStringFromSelector(action)
            let binding = functions[name] ?? KeyBinding(item.keyEquivalent, item.keyEquivalentModifierMask)
            guard name.hasSuffix("Action:"), !item.isHidden, name != "runUserScriptMenuAction:" else {
                if !binding.key.isEmpty { reserved.insert(binding) }
                continue
            }
            let id = (item.representedObject as? EditorCommand)?.key ?? name
            item.identifier = .init(id)
            list.append(Entry(id: id, title: item.title, original: binding, item: item))
        }
        entries = list
        apply()
    }

    func current(_ entry: Entry) -> KeyBinding { changes[entry.id] ?? entry.original }
    func isCustomized(_ id: String) -> Bool { changes[id] != nil }
    func display(forTitle title: String) -> String? {
        entries.first { $0.title == title }.map { current($0).label }
    }

    func begin(_ entry: Entry) {
        recordingWindow = NSApp.keyWindow
        recording = entry.id
        error = ""
    }

    func cancelRecording() {
        recording = nil
        recordingWindow = nil
        error = ""
    }

    func capture(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard window === recordingWindow, let recording, let entry = entries.first(where: { $0.id == recording }) else { return false }
        if event.keyCode == 53 { cancelRecording(); return true }
        let key = event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers ?? ""
        let binding = KeyBinding(key, event.modifierFlags)
        guard binding.recordable else { error = L10n("keys.invalid"); return true }
        set(binding, for: entry)
        return true
    }

    func set(_ value: KeyBinding?, for entry: Entry) {
        let binding = value ?? entry.original
        if !binding.key.isEmpty {
            if reserved.contains(binding) { error = L10n("keys.invalid"); return }
            if let other = entries.first(where: { $0.id != entry.id && current($0) == binding }) {
                error = L10n("keys.conflict", other.title)
                return
            }
        }
        changes[entry.id] = value == entry.original ? nil : value
        save()
    }

    func resetAll() { changes = [:]; save() }

    private func save() {
        cancelRecording()
        defaults.set(try? JSONEncoder().encode(changes), forKey: storageKey)
        apply()
    }

    private func apply() {
        for entry in entries {
            let binding = current(entry)
            entry.item.keyEquivalent = binding.key
            entry.item.keyEquivalentModifierMask = binding.flags
        }
    }
}

struct ShortcutSettingsView: View {
    @ObservedObject private var store = ShortcutStore.shared
    @State private var query = ""

    var body: some View {
        SettingsPage(title: L10n("keys.title"), subtitle: L10n("keys.note")) {
            HStack {
                TextField(L10n("keys.search"), text: $query)
                Button(L10n("keys.resetAll")) { store.resetAll() }
            }
            if !store.error.isEmpty { Text(store.error).foregroundStyle(.orange) }
            SettingsCard {
                ForEach(store.entries.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }) { entry in
                    SettingsRow(entry.title) {
                        let label = store.current(entry).label
                        Button(store.recording == entry.id ? L10n("keys.recording") : (label.isEmpty ? L10n("keys.record") : label)) {
                            store.begin(entry)
                        }
                        Button(L10n("keys.clear")) { store.set(.init("", []), for: entry) }
                        Button(L10n("common.reset")) { store.set(nil, for: entry) }
                            .disabled(!store.isCustomized(entry.id))
                    }
                    SettingsDivider()
                }
            }
        }
        .onDisappear { store.cancelRecording() }
    }
}
