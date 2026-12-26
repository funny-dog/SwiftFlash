import Foundation
@preconcurrency import CodeEditTextView

struct EditingPreferences: Codable, Equatable {
    var wrap = false
    var guides = true
    var autoPairs = true
    var smartIndent = true
    var useTabs = false
    var width = 4
    var detectIndent = true
    var crlf = false
    var trim = false
    var finalNewline = true
    var editorConfig = true
    var followFile = true
    var showHidden = true
    var compactFolders = true
    var excluded = ""
    var markdownPreviewSyncScroll = true
    var enablePreviewTabs = true

    init(
        wrap: Bool = false,
        guides: Bool = true,
        autoPairs: Bool = true,
        smartIndent: Bool = true,
        useTabs: Bool = false,
        width: Int = 4,
        detectIndent: Bool = true,
        crlf: Bool = false,
        trim: Bool = false,
        finalNewline: Bool = true,
        editorConfig: Bool = true,
        followFile: Bool = true,
        showHidden: Bool = true,
        compactFolders: Bool = true,
        excluded: String = "",
        markdownPreviewSyncScroll: Bool = true,
        enablePreviewTabs: Bool = true
    ) {
        self.wrap = wrap
        self.guides = guides
        self.autoPairs = autoPairs
        self.smartIndent = smartIndent
        self.useTabs = useTabs
        self.width = width
        self.detectIndent = detectIndent
        self.crlf = crlf
        self.trim = trim
        self.finalNewline = finalNewline
        self.editorConfig = editorConfig
        self.followFile = followFile
        self.showHidden = showHidden
        self.compactFolders = compactFolders
        self.excluded = excluded
        self.markdownPreviewSyncScroll = markdownPreviewSyncScroll
        self.enablePreviewTabs = enablePreviewTabs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        wrap = try c.decodeIfPresent(Bool.self, forKey: .wrap) ?? false
        guides = try c.decodeIfPresent(Bool.self, forKey: .guides) ?? true
        autoPairs = try c.decodeIfPresent(Bool.self, forKey: .autoPairs) ?? true
        smartIndent = try c.decodeIfPresent(Bool.self, forKey: .smartIndent) ?? true
        useTabs = try c.decodeIfPresent(Bool.self, forKey: .useTabs) ?? false
        width = try c.decodeIfPresent(Int.self, forKey: .width) ?? 4
        detectIndent = try c.decodeIfPresent(Bool.self, forKey: .detectIndent) ?? true
        crlf = try c.decodeIfPresent(Bool.self, forKey: .crlf) ?? false
        trim = try c.decodeIfPresent(Bool.self, forKey: .trim) ?? false
        finalNewline = try c.decodeIfPresent(Bool.self, forKey: .finalNewline) ?? true
        editorConfig = try c.decodeIfPresent(Bool.self, forKey: .editorConfig) ?? true
        followFile = try c.decodeIfPresent(Bool.self, forKey: .followFile) ?? true
        showHidden = try c.decodeIfPresent(Bool.self, forKey: .showHidden) ?? true
        compactFolders = try c.decodeIfPresent(Bool.self, forKey: .compactFolders) ?? true
        excluded = try c.decodeIfPresent(String.self, forKey: .excluded) ?? ""
        markdownPreviewSyncScroll = try c.decodeIfPresent(Bool.self, forKey: .markdownPreviewSyncScroll) ?? true
        enablePreviewTabs = try c.decodeIfPresent(Bool.self, forKey: .enablePreviewTabs) ?? true
    }

    var filter: ExplorerFilter { .init(showHidden: showHidden, excluded: excluded) }

    static func load(from defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: "swiftflash.editing"),
              let value = try? JSONDecoder().decode(Self.self, from: data),
              [2,4,8].contains(value.width) else { return .init() }
        return value
    }
}

struct EditorRules {
    var fields: [String: String] = [:]

    func indent(
        for text: String,
        preferences: EditingPreferences,
        projectSettings: ProjectSettings? = nil
    ) -> IndentStyle {
        let baseUseTabs = projectSettings?.useTabs ?? preferences.useTabs
        let baseWidth = projectSettings?.tabWidth ?? preferences.width
        let detected = preferences.detectIndent && projectSettings?.useTabs == nil && projectSettings?.tabWidth == nil
            && String(text.prefix(16384)).range(of: #"(?m)^[ \t]+\S"#, options: .regularExpression) != nil
            ? IndentStyle.detect(in: text) : (baseUseTabs ? .tabs(baseWidth) : .spaces(baseWidth))
        let spaces = fields["indent_style"].flatMap { ["space": true, "tab": false][$0] } ?? detected.insertSpaces
        func width(_ key: String) -> Int? {
            guard let raw = fields[key], let n = Int(raw), (1...32).contains(n) else { return nil }
            return n
        }
        let tab = width("tab_width")
        let size = width("indent_size")
        return spaces ? .spaces(size ?? tab ?? detected.tabWidth) : .tabs(tab ?? size ?? detected.tabWidth)
    }

    var ending: LineEnding? {
        switch fields["end_of_line"] {
        case "lf": return .lineFeed
        case "crlf": return .carriageReturnLineFeed
        case "cr": return .carriageReturn
        default: return nil
        }
    }

    var charset: String.Encoding? {
        switch fields["charset"] {
        case "utf-8": return .utf8
        case "utf-16le": return .utf16LittleEndian
        case "utf-16be": return .utf16BigEndian
        case "latin1": return .isoLatin1
        default: return nil
        }
    }

    func cleaned(
        _ text: String,
        preferences: EditingPreferences,
        markdown: Bool,
        lineEnding: LineEnding,
        manualEnding: Bool,
        projectSettings: ProjectSettings? = nil
    ) -> String {
        let trim = fields["trim_trailing_whitespace"].flatMap(Bool.init)
            ?? projectSettings?.trimTrailingWhitespace
            ?? preferences.trim
        let newline = fields["insert_final_newline"].flatMap(Bool.init)
            ?? projectSettings?.insertFinalNewline
            ?? preferences.finalNewline
        var output = text
        if trim && (!markdown || fields["trim_trailing_whitespace"] == "true") {
            output = output.replacingOccurrences(of: #"(?m)[ \t]+$"#, with: "", options: .regularExpression)
        }
        if let ending, !manualEnding {
            output = output.replacingOccurrences(of: #"\r\n|\r|\n"#, with: ending.rawValue, options: .regularExpression)
        }
        if newline, !output.isEmpty, output.last?.isNewline != true { output += lineEnding.rawValue }
        return output
    }
}

struct EditorConfigCache {
    private struct Config {
        let snapshot: FileDiskSnapshot
        var root = false
        var sections: [(NSRegularExpression, [String: String])] = []
    }
    private var configs: [URL: Config] = [:]

    var hasChanges: Bool {
        configs.contains { FileDiskSnapshot.capture(at: $0.key) != $0.value.snapshot }
    }

    private mutating func read(_ url: URL) -> Config? {
        guard let snapshot = FileDiskSnapshot.capture(at: url), (snapshot.fileSize ?? 0) <= 262144,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            configs[url] = nil
            return nil
        }
        if let cached = configs[url], cached.snapshot == snapshot { return cached }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var config = Config(snapshot: snapshot)
        var current: Int?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") || line.hasPrefix(";") { continue }
            if line.hasPrefix("[") {
                current = nil
                guard line.hasSuffix("]"), line.count < 512 else { continue }
                var glob = String(line.dropFirst().dropLast())
                if glob.hasPrefix("/") { glob.removeFirst() }
                else if !glob.contains("/") { glob = "**/" + glob }
                if let regex = Self.pattern(glob) {
                    current = config.sections.count
                    config.sections.append((regex, [:]))
                }
            } else if let split = line.firstIndex(of: "=") {
                let key = line[..<split].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: split)...].trimmingCharacters(in: .whitespaces).lowercased()
                if let current { config.sections[current].1[key] = value }
                else if key == "root" && config.sections.isEmpty { config.root = value == "true" }
            }
        }
        if configs.count >= 128, let victim = configs.keys.first { configs[victim] = nil }
        configs[url] = config
        return config
    }

    // Only literal brace alternatives are supported, e.g. *.{js,ts}.
    private static func pattern(_ glob: String) -> NSRegularExpression? {
        var rest = glob[...]
        var result = "^"
        while let ch = rest.popFirst() {
            if ch == "*" && rest.first == "*" {
                rest.removeFirst()
                if rest.first == "/" { rest.removeFirst(); result += "(?:.*/)?" }
                else { result += ".*" }
            } else if ch == "*" { result += "[^/]*" }
            else if ch == "?" { result += "[^/]" }
            else if ch == "{", let end = rest.firstIndex(of: "}") {
                let choices = rest[..<end].split(separator: ",").map { NSRegularExpression.escapedPattern(for: String($0)) }
                result += "(?:" + choices.joined(separator: "|") + ")"
                rest = rest[rest.index(after: end)...]
            } else { result += NSRegularExpression.escapedPattern(for: String(ch)) }
        }
        return try? NSRegularExpression(pattern: result + "$")
    }

    mutating func rules(for file: URL) -> EditorRules {
        var directory = file.deletingLastPathComponent()
        var layers: [[String: String]] = []
        for _ in directory.pathComponents {
            if let config = read(directory.appendingPathComponent(".editorconfig")) {
                let relative = String(file.path.dropFirst(directory.path == "/" ? 1 : directory.path.count + 1))
                let range = NSRange(location: 0, length: relative.utf16.count)
                for (pattern, fields) in config.sections.reversed() where pattern.firstMatch(in: relative, range: range) != nil {
                    layers.append(fields)
                }
                if config.root { break }
            }
            if directory.path == "/" { break }
            directory.deleteLastPathComponent()
        }
        var result = EditorRules()
        for layer in layers.reversed() {
            for (key, value) in layer { result.fields[key] = value == "unset" ? nil : value }
        }
        return result
    }
}

extension WorkspaceState {
    var preferences: EditingPreferences {
        isProductionDefaults ? ThemeManager.shared.editing : EditingPreferences.load(from: userDefaults)
    }

    func editingRules(for url: URL?) -> EditorRules {
        guard let url, preferences.editorConfig else { return EditorRules() }
        return configCache.rules(for: url)
    }

    func configureEditor(_ tab: inout EditorTab) {
        guard tab.virtualKey == nil else { return }
        let rules = editingRules(for: tab.url)
        let settings = preferences
        let projSettings = hasWorkspaceOpen ? projectSettings : nil
        if !tab.manualIndent {
            tab.indentStyle = rules.indent(
                for: tab.isLargeFileMode ? "" : tab.content,
                preferences: settings,
                projectSettings: projSettings
            )
        }
        if !tab.manualEnding {
            let detected: LineEnding = settings.crlf && tab.content.rangeOfCharacter(from: .newlines) == nil ? .carriageReturnLineFeed : .detect(in: tab.content)
            tab.lineEnding = rules.ending ?? detected
        }
    }

    func refreshEditingRules() {
        for idx in openTabs.indices {
            var tab = openTabs[idx]
            configureEditor(&tab)
            if tab != openTabs[idx] { openTabs[idx] = tab }
        }
    }
}
