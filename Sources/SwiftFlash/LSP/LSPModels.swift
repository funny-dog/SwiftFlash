import AppKit
import Foundation

// MARK: - LSP Protocol Data Models

struct LSPPosition: Codable, Equatable, Hashable, Sendable {
    let line: Int       // 0-based
    let character: Int  // 0-based UTF-16 offset
}

struct LSPRange: Codable, Equatable, Hashable, Sendable {
    let start: LSPPosition
    let end: LSPPosition
}

struct LSPLocation: Codable, Equatable, Hashable, Sendable {
    let uri: String
    let range: LSPRange
}

struct LSPServerCapabilities: Equatable, Sendable {
    var textDocumentSync: LSPTextDocumentSyncKind = .full
    var completionProvider: Bool = false
    var completionTriggerCharacters: [String] = []
    var completionResolveProvider: Bool = false
    var hoverProvider: Bool = false
    var signatureHelpProvider: Bool = false
    var signatureHelpTriggerCharacters: [String] = []
    var signatureHelpRetriggerCharacters: [String] = []
    var definitionProvider: Bool = false
    var declarationProvider: Bool = false
    var typeDefinitionProvider: Bool = false
    var implementationProvider: Bool = false
    var referencesProvider: Bool = false
    var documentHighlightProvider: Bool = false
    var documentSymbolProvider: Bool = false
    var workspaceSymbolProvider: Bool = false
    var codeActionProvider: Bool = false
    var codeActionResolveProvider: Bool = false
    var documentFormattingProvider: Bool = false
    var documentRangeFormattingProvider: Bool = false
    var renameProvider: Bool = false
    var renamePrepareProvider: Bool = false
    var semanticTokensLegend: LSPSemanticTokensLegend?
    var supportsSemanticTokensRange: Bool = false

    static let empty = LSPServerCapabilities()
}

enum LSPRequestFailure: Equatable, Sendable {
    case unsupported
    case timedOut
    case cancelled
    case serverExited
    case serverError(String)
}

enum LSPRequestOutcome<T: Sendable>: Sendable {
    case success(T)
    case empty
    case failure(LSPRequestFailure)

    var value: T? {
        if case .success(let v) = self { return v }
        return nil
    }
}

struct LSPScopedResult<T: Sendable>: Sendable {
    let workspaceRoot: URL
    let sessionID: UUID
    let documentURI: String
    let documentVersion: Int?
    let outcome: LSPRequestOutcome<T>
}

enum LSPRuntimeState: Equatable, Sendable {
    case notInstalled
    case starting
    case ready
    case disabled
    case failed(String)

    var isReady: Bool {
        if case .ready = self { return true }
        return false
    }
}

enum LSPNavigationKind: String, Equatable, Sendable {
    case definition
    case declaration
    case typeDefinition
    case implementation
}

enum LSPDocumentHighlightKind: Int, Codable, Equatable, Hashable, Sendable {
    case text = 1
    case read = 2
    case write = 3
}

struct LSPDocumentHighlight: Equatable, Hashable, Sendable {
    let range: LSPRange
    let kind: LSPDocumentHighlightKind
}

struct LSPHover: Equatable, Sendable {
    let contents: String
    let range: LSPRange?
}

struct LSPTextEdit: Equatable, Sendable {
    let range: LSPRange
    let newText: String
    let annotationId: String?

    init(range: LSPRange, newText: String, annotationId: String? = nil) {
        self.range = range
        self.newText = newText
        self.annotationId = annotationId
    }
}

enum LSPTextDocumentSyncKind: Int, Equatable, Sendable {
    case none = 0
    case full = 1
    case incremental = 2
}

struct LSPContentChangeEvent: Equatable, Sendable {
    let range: LSPRange?
    let text: String
}

struct LSPChangeAnnotation: Equatable, Sendable {
    let label: String
    let needsConfirmation: Bool?
    let description: String?
}

struct LSPTextDocumentEditOperation: Equatable, Sendable {
    let uri: String
    let version: Int?
    let edits: [LSPTextEdit]
}

struct LSPWorkspaceEdit: Equatable, Sendable {
    let changesByURI: [String: [LSPTextEdit]]
    let orderedOperations: [LSPTextDocumentEditOperation]
    let changeAnnotations: [String: LSPChangeAnnotation]
    let unsupportedOperations: [String]
    let usesOrderedDocumentChanges: Bool

    init(
        changesByURI: [String: [LSPTextEdit]],
        orderedOperations: [LSPTextDocumentEditOperation] = [],
        changeAnnotations: [String: LSPChangeAnnotation] = [:],
        unsupportedOperations: [String] = [],
        usesOrderedDocumentChanges: Bool = false
    ) {
        self.changesByURI = changesByURI
        self.orderedOperations = orderedOperations
        self.changeAnnotations = changeAnnotations
        self.unsupportedOperations = unsupportedOperations
        self.usesOrderedDocumentChanges = usesOrderedDocumentChanges
    }

    var isEmpty: Bool {
        changesByURI.values.allSatisfy(\.isEmpty) && orderedOperations.allSatisfy { $0.edits.isEmpty } && unsupportedOperations.isEmpty
    }

    var hasUnsupportedOperations: Bool {
        !unsupportedOperations.isEmpty
    }

    /// Returns per-URI ordered edit operations preserving `documentChanges` order when present.
    var effectiveOperations: [LSPTextDocumentEditOperation] {
        if usesOrderedDocumentChanges || !orderedOperations.isEmpty {
            return orderedOperations
        }
        return changesByURI.keys.sorted().compactMap { uri in
            guard let edits = changesByURI[uri], !edits.isEmpty else { return nil }
            return LSPTextDocumentEditOperation(uri: uri, version: nil, edits: edits)
        }
    }
}

struct LSPCodeAction: Identifiable, Equatable, Sendable {
    let id: UUID
    let title: String
    let kind: String?
    let isPreferred: Bool
    let edit: LSPWorkspaceEdit?
    let disabledReason: String?
    let commandID: String?
    let commandTitle: String?
    let needsResolve: Bool
    let rawPayload: Data?

    init(
        id: UUID = UUID(),
        title: String,
        kind: String? = nil,
        isPreferred: Bool = false,
        edit: LSPWorkspaceEdit? = nil,
        disabledReason: String? = nil,
        commandID: String? = nil,
        commandTitle: String? = nil,
        needsResolve: Bool = false,
        rawPayload: Data? = nil
    ) {
        self.id = id
        self.title = title
        self.kind = kind
        self.isPreferred = isPreferred
        self.edit = edit
        self.disabledReason = disabledReason
        self.commandID = commandID
        self.commandTitle = commandTitle
        self.needsResolve = needsResolve
        self.rawPayload = rawPayload
    }

    var isDisabled: Bool {
        disabledReason != nil
    }

    var hasUnsupportedCommand: Bool {
        guard let cmd = commandID, !cmd.isEmpty else { return false }
        return edit == nil && !needsResolve
    }

    var categoryOrder: Int {
        guard let kind else { return 4 }
        if kind.hasPrefix("quickfix") { return 0 }
        if kind.hasPrefix("source.fixAll") { return 1 }
        if kind.hasPrefix("source.organizeImports") { return 2 }
        if kind.hasPrefix("refactor") { return 3 }
        return 4
    }
}

struct LSPPrepareRenameResult: Equatable, Sendable {
    let range: LSPRange
    let placeholder: String?
}

struct LSPSemanticTokensLegend: Equatable, Sendable {
    let tokenTypes: [String]
    let tokenModifiers: [String]
}

struct LSPSemanticToken: Equatable, Sendable {
    let line: Int
    let startChar: Int
    let length: Int
    let tokenType: String
}

struct LSPSignatureParameter: Equatable, Sendable {
    let label: String
    let documentation: String?

    init(label: String, documentation: String? = nil) {
        self.label = label
        self.documentation = documentation
    }
}

struct LSPSignatureInformation: Equatable, Sendable {
    let label: String
    let parameters: [LSPSignatureParameter]
    let activeParameter: Int?
    let documentation: String?
}

struct LSPSignatureHelp: Equatable, Sendable {
    let signatures: [LSPSignatureInformation]
    let activeSignature: Int
    let label: String
    let parameters: [LSPSignatureParameter]
    let activeParameter: Int?
    let documentation: String?

    init(
        label: String,
        parameters: [LSPSignatureParameter],
        activeParameter: Int?,
        documentation: String?,
        signatures: [LSPSignatureInformation]? = nil,
        activeSignature: Int = 0
    ) {
        let resolvedSigs = (signatures?.isEmpty == false)
            ? signatures!
            : [LSPSignatureInformation(label: label, parameters: parameters, activeParameter: activeParameter, documentation: documentation)]
        let clampedActive = min(max(0, activeSignature), max(0, resolvedSigs.count - 1))
        self.signatures = resolvedSigs
        self.activeSignature = clampedActive
        let current = resolvedSigs[clampedActive]
        self.label = current.label
        self.parameters = current.parameters
        self.activeParameter = current.activeParameter ?? activeParameter
        self.documentation = current.documentation
    }

    func switchingSignature(delta: Int) -> LSPSignatureHelp {
        guard signatures.count > 1 else { return self }
        let nextIdx = (activeSignature + delta + signatures.count) % signatures.count
        let next = signatures[nextIdx]
        return LSPSignatureHelp(
            label: next.label,
            parameters: next.parameters,
            activeParameter: next.activeParameter,
            documentation: next.documentation,
            signatures: signatures,
            activeSignature: nextIdx
        )
    }

    func formattedDisplayString() -> String {
        let headerPrefix = signatures.count > 1 ? "[\(activeSignature + 1)/\(signatures.count)] " : ""
        guard let activeIdx = activeParameter,
              activeIdx >= 0,
              activeIdx < parameters.count else {
            if let doc = documentation, !doc.isEmpty {
                return "\(headerPrefix)\(label)\n\n\(doc)"
            }
            return "\(headerPrefix)\(label)"
        }
        let paramLabel = parameters[activeIdx].label
        var highlighted = label
        if !paramLabel.isEmpty, let r = highlighted.range(of: paramLabel) {
            highlighted.replaceSubrange(r, with: "«\(paramLabel)»")
        }
        var parts: [String] = ["\(headerPrefix)\(highlighted)"]
        if let paramDoc = parameters[activeIdx].documentation, !paramDoc.isEmpty {
            parts.append(paramDoc)
        }
        if let doc = documentation, !doc.isEmpty {
            parts.append(doc)
        }
        return parts.joined(separator: "\n\n")
    }
}

struct LSPWorkspaceSymbol: Identifiable, Equatable, Sendable {
    var id: String {
        "\(location.uri)::\(location.range.start.line):\(location.range.start.character)::\(name)::\(kind.rawValue)"
    }
    let name: String
    let kind: LSPSymbolKind
    let containerName: String?
    let location: LSPLocation
}

enum LSPSymbolKind: Int, Codable, Equatable, Hashable, Sendable {
    case file = 1
    case module = 2
    case namespace = 3
    case package = 4
    case `class` = 5
    case method = 6
    case property = 7
    case field = 8
    case constructor = 9
    case `enum` = 10
    case interface = 11
    case function = 12
    case variable = 13
    case constant = 14
    case string = 15
    case number = 16
    case boolean = 17
    case array = 18
    case object = 19
    case key = 20
    case null = 21
    case enumMember = 22
    case `struct` = 23
    case event = 24
    case `operator` = 25
    case typeParameter = 26

    var iconName: String {
        switch self {
        case .class, .struct, .interface, .object, .typeParameter:
            return "cube"
        case .method, .function, .constructor:
            return "f.cursive"
        case .property, .field, .variable, .key:
            return "v.square"
        case .enum, .enumMember:
            return "list.bullet.rectangle"
        case .module, .namespace, .package:
            return "shippingbox"
        case .constant, .number:
            return "number.square"
        case .file, .string:
            return "doc.text"
        default:
            return "chevron.left.forwardslash.chevron.right"
        }
    }

    var badgeColorHex: UInt32 {
        switch self {
        case .class, .struct, .interface, .typeParameter:
            return 0xE5C07B
        case .method, .function, .constructor:
            return 0x61AFEF
        case .property, .field, .variable:
            return 0xE06C75
        case .enum, .enumMember, .constant, .module, .namespace, .package:
            return 0x56B6C2
        default:
            return 0xC678DD
        }
    }
}

struct LSPDocumentSymbol: Identifiable, Equatable, Sendable {
    var id: String {
        "\(containerName ?? "")::\(name)::\(kind.rawValue)::\(selectionRange.start.line):\(selectionRange.start.character)"
    }
    let name: String
    let detail: String?
    let kind: LSPSymbolKind
    let range: LSPRange
    let selectionRange: LSPRange
    let containerName: String?
    let depth: Int
}

struct WorkspaceReferenceEntry: Identifiable, Equatable, Sendable {
    var id: String { "\(fileURL.path):\(line):\(column):\(preview)" }
    let fileURL: URL
    let relativePath: String
    let line: Int        // 1-based
    let column: Int      // 1-based
    let preview: String
}

enum LSPDiagnosticSeverity: Int, Codable, Equatable, Hashable, Sendable {
    case error = 1
    case warning = 2
    case information = 3
    case hint = 4

    var iconName: String {
        switch self {
        case .error: return "xmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .information: return "info.circle.fill"
        case .hint: return "lightbulb.fill"
        }
    }

    var colorHex: UInt32 {
        switch self {
        case .error: return 0xE06C75
        case .warning: return 0xE5C07B
        case .information: return 0x61AFEF
        case .hint: return 0x8A9199
        }
    }
}

struct LSPDiagnosticRelatedInformation: Codable, Equatable, Hashable, Sendable {
    let location: LSPLocation
    let message: String
}

struct LSPDiagnostic: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String {
        "\(range.start.line):\(range.start.character)-\(range.end.line):\(range.end.character):\(severity.rawValue):\(code ?? ""):\(source ?? ""):\(message)"
    }
    let range: LSPRange
    let severity: LSPDiagnosticSeverity
    let code: String?
    let source: String?
    let message: String
    let relatedInformation: [LSPDiagnosticRelatedInformation]

    init(
        range: LSPRange,
        severity: LSPDiagnosticSeverity,
        code: String? = nil,
        source: String? = nil,
        message: String,
        relatedInformation: [LSPDiagnosticRelatedInformation] = []
    ) {
        self.range = range
        self.severity = severity
        self.code = code
        self.source = source
        self.message = message
        self.relatedInformation = relatedInformation
    }
}

struct WorkspaceDiagnosticEntry: Identifiable, Equatable, Sendable {
    var id: String { "\(fileURL.path):\(diagnostic.id)" }
    let fileURL: URL
    let relativePath: String
    let diagnostic: LSPDiagnostic
}

enum LSPCompletionKind: Int, Codable, Equatable, Hashable, Sendable {
    case text = 1
    case method = 2
    case function = 3
    case constructor = 4
    case field = 5
    case variable = 6
    case `class` = 7
    case interface = 8
    case module = 9
    case property = 10
    case unit = 11
    case value = 12
    case `enum` = 13
    case keyword = 14
    case snippet = 15
    case color = 16
    case file = 17
    case reference = 18
    case folder = 19
    case enumMember = 20
    case constant = 21
    case `struct` = 22
    case event = 23
    case `operator` = 24
    case typeParameter = 25

    var iconName: String {
        switch self {
        case .method, .function, .constructor:
            return "f.cursive"
        case .field, .property, .variable:
            return "v.square"
        case .class, .struct, .interface, .typeParameter:
            return "cube"
        case .enum, .enumMember:
            return "list.bullet.rectangle"
        case .keyword:
            return "key"
        case .module:
            return "shippingbox"
        case .constant, .value:
            return "number.square"
        case .snippet:
            return "curlybraces"
        default:
            return "text.word.spacing"
        }
    }

    var badgeColorHex: UInt32 {
        switch self {
        case .method, .function, .constructor:
            return 0x61AFEF
        case .class, .struct, .interface, .typeParameter:
            return 0xE5C07B
        case .keyword:
            return 0xC678DD
        case .field, .property, .variable:
            return 0xE06C75
        case .module, .constant, .enum, .enumMember:
            return 0x56B6C2
        default:
            return 0x98C379
        }
    }
}

enum LSPInsertTextFormat: Int, Codable, Equatable, Hashable, Sendable {
    case plainText = 1
    case snippet = 2
}

struct LSPCompletionList: Equatable, Sendable {
    let isIncomplete: Bool
    let items: [LSPCompletionItem]
}

struct LSPCompletionItem: Identifiable, Equatable, Sendable {
    var id: String { "\(label)|\(kind.rawValue)|\(detail ?? "")|\(insertText)|\(sourceLabel ?? "")" }
    let label: String
    let kind: LSPCompletionKind
    let detail: String?
    let documentation: String?
    let insertText: String
    let rawSnippetText: String?
    let insertTextFormat: LSPInsertTextFormat
    let filterText: String
    let sortText: String
    let isLocalFallback: Bool
    let sourceLabel: String?
    let textEditRange: LSPRange?
    let insertReplaceInsertRange: LSPRange?
    let insertReplaceReplaceRange: LSPRange?
    let additionalTextEdits: [LSPTextEdit]
    let deprecated: Bool
    let rawPayload: Data?

    init(
        label: String,
        kind: LSPCompletionKind,
        detail: String?,
        documentation: String?,
        insertText: String,
        filterText: String,
        sortText: String,
        isLocalFallback: Bool,
        textEditRange: LSPRange? = nil,
        rawSnippetText: String? = nil,
        insertTextFormat: LSPInsertTextFormat = .plainText,
        sourceLabel: String? = nil,
        insertReplaceInsertRange: LSPRange? = nil,
        insertReplaceReplaceRange: LSPRange? = nil,
        additionalTextEdits: [LSPTextEdit] = [],
        deprecated: Bool = false,
        rawPayload: Data? = nil
    ) {
        self.label = label
        self.kind = kind
        self.detail = detail
        self.documentation = documentation
        self.insertText = insertText
        self.rawSnippetText = rawSnippetText
        self.insertTextFormat = insertTextFormat
        self.filterText = filterText
        self.sortText = sortText
        self.isLocalFallback = isLocalFallback
        self.sourceLabel = sourceLabel
        self.textEditRange = textEditRange
        self.insertReplaceInsertRange = insertReplaceInsertRange
        self.insertReplaceReplaceRange = insertReplaceReplaceRange
        self.additionalTextEdits = additionalTextEdits
        self.deprecated = deprecated
        self.rawPayload = rawPayload
    }

    var effectiveSnippetText: String? {
        if insertTextFormat == .snippet {
            return rawSnippetText ?? insertText
        }
        return nil
    }

    var displaySourceBadge: String {
        if let sourceLabel, !sourceLabel.isEmpty {
            return sourceLabel
        }
        if kind == .snippet {
            return "Snippet"
        }
        return isLocalFallback ? "Local" : "LSP"
    }
}

// MARK: - Server Catalog & Status

enum LSPInstallStrategy: Equatable, Sendable {
    case systemToolchain(xcrunTool: String)
    case githubGzipBinary(url: String, sha256: String?)
    case githubLatestZipBinary(repo: String, assetPrefix: String, binaryRelativePath: String)
    case npmPackages(packages: [String], binaryName: String)
    case goInstall(packagePath: String, binaryName: String)
}

struct LSPServerDefinition: Identifiable, Equatable, Sendable {
    let id: String
    let displayName: String
    let languageSummary: String
    let executableName: String
    let arguments: [String]
    let installStrategy: LSPInstallStrategy
    let manualInstallHint: String
}

struct LSPInstallProgress: Equatable, Sendable {
    let message: String
    let fraction: Double?
    let detail: String?
}

enum LSPServerStatus: Equatable, Sendable {
    case notInstalled
    case detected(path: String)
    case installed(path: String)
    case installing(LSPInstallProgress)
    case failed(String)

    var executablePath: String? {
        switch self {
        case .detected(let path), .installed(let path):
            return path
        case .notInstalled, .installing, .failed:
            return nil
        }
    }

    var isReady: Bool {
        executablePath != nil
    }
}

enum LSPServerCatalog {
    static let all: [LSPServerDefinition] = [
        LSPServerDefinition(
            id: "sourcekit-lsp",
            displayName: "SourceKit-LSP",
            languageSummary: "Swift / C / Objective-C",
            executableName: "sourcekit-lsp",
            arguments: [],
            installStrategy: .systemToolchain(xcrunTool: "sourcekit-lsp"),
            manualInstallHint: "xcode-select --install"
        ),
        LSPServerDefinition(
            id: "rust-analyzer",
            displayName: "rust-analyzer",
            languageSummary: "Rust",
            executableName: "rust-analyzer",
            arguments: [],
            installStrategy: .githubGzipBinary(
                url: "https://github.com/rust-lang/rust-analyzer/releases/latest/download/rust-analyzer-aarch64-apple-darwin.gz",
                sha256: nil
            ),
            manualInstallHint: "brew install rust-analyzer"
        ),
        LSPServerDefinition(
            id: "clangd",
            displayName: "clangd",
            languageSummary: "C / C++",
            executableName: "clangd",
            arguments: ["--background-index"],
            installStrategy: .githubLatestZipBinary(
                repo: "clangd/clangd",
                assetPrefix: "clangd-mac-",
                binaryRelativePath: "bin/clangd"
            ),
            manualInstallHint: "brew install llvm"
        ),
        LSPServerDefinition(
            id: "typescript-language-server",
            displayName: "TypeScript Language Server",
            languageSummary: "TypeScript / JavaScript",
            executableName: "typescript-language-server",
            arguments: ["--stdio"],
            installStrategy: .npmPackages(
                packages: ["typescript-language-server", "typescript"],
                binaryName: "typescript-language-server"
            ),
            manualInstallHint: "npm install -g typescript-language-server typescript"
        ),
        LSPServerDefinition(
            id: "pyright",
            displayName: "Pyright",
            languageSummary: "Python",
            executableName: "pyright-langserver",
            arguments: ["--stdio"],
            installStrategy: .npmPackages(
                packages: ["pyright"],
                binaryName: "pyright-langserver"
            ),
            manualInstallHint: "npm install -g pyright"
        ),
        LSPServerDefinition(
            id: "gopls",
            displayName: "gopls",
            languageSummary: "Go",
            executableName: "gopls",
            arguments: ["serve"],
            installStrategy: .goInstall(
                packagePath: "golang.org/x/tools/gopls@latest",
                binaryName: "gopls"
            ),
            manualInstallHint: "go install golang.org/x/tools/gopls@latest"
        )
    ]

    static func definition(forID id: String) -> LSPServerDefinition? {
        all.first { $0.id == id } ?? CustomLanguageRegistry.shared.customLSPDefinition(forID: id)
    }
}

// MARK: - User-Defined Languages & External Stdio LSP (~/.config/swiftflash/languages.json)

struct DeclarativeSnippet: Codable, Equatable, Sendable {
    let prefix: String
    let label: String?
    let body: String
    let description: String?
}

struct CustomLanguageLSPConfig: Codable, Equatable, Sendable {
    let id: String?
    let displayName: String?
    let command: String
    let args: [String]?
}

struct CustomLanguageConfig: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let extensions: [String]
    let filenames: [String]?
    let lineComment: String?
    let blockCommentStart: String?
    let blockCommentEnd: String?
    let bracketPairs: [[String]]?
    let keywords: [String]?
    let snippets: [DeclarativeSnippet]?
    let lsp: CustomLanguageLSPConfig?

    init(
        id: String,
        name: String,
        extensions: [String],
        filenames: [String]? = nil,
        lineComment: String? = nil,
        blockCommentStart: String? = nil,
        blockCommentEnd: String? = nil,
        bracketPairs: [[String]]? = nil,
        keywords: [String]? = nil,
        snippets: [DeclarativeSnippet]? = nil,
        lsp: CustomLanguageLSPConfig? = nil
    ) {
        self.id = id
        self.name = name
        self.extensions = extensions
        self.filenames = filenames
        self.lineComment = lineComment
        self.blockCommentStart = blockCommentStart
        self.blockCommentEnd = blockCommentEnd
        self.bracketPairs = bracketPairs
        self.keywords = keywords
        self.snippets = snippets
        self.lsp = lsp
    }

    var normalizedExtensions: Set<String> {
        Set(extensions.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased() }.filter { !$0.isEmpty })
    }

    var normalizedFilenames: Set<String> {
        Set((filenames ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
    }

    var lspServerDefinition: LSPServerDefinition? {
        guard let lsp, !lsp.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let serverID = (lsp.id?.isEmpty == false ? lsp.id! : "custom-\(id)")
        let exeName = (lsp.command as NSString).lastPathComponent
        return LSPServerDefinition(
            id: serverID,
            displayName: lsp.displayName ?? "\(name) LSP (\(exeName))",
            languageSummary: name,
            executableName: lsp.command,
            arguments: lsp.args ?? [],
            installStrategy: .systemToolchain(xcrunTool: exeName),
            manualInstallHint: "Install \(lsp.command) and ensure it is on PATH"
        )
    }
}

struct CustomLanguagesFileSchema: Codable, Equatable, Sendable {
    let languages: [CustomLanguageConfig]
    let snippets: [String: [DeclarativeSnippet]]?

    init(languages: [CustomLanguageConfig], snippets: [String: [DeclarativeSnippet]]? = nil) {
        self.languages = languages
        self.snippets = snippets
    }
}

/// Priority: Built-in < Plugin declarative languages/snippets < User (~/.config/swiftflash/languages.json).
final class CustomLanguageRegistry: @unchecked Sendable {
    static let shared = CustomLanguageRegistry()

    static var defaultConfigURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("swiftflash", isDirectory: true)
            .appendingPathComponent("languages.json")
    }

    private let lock = NSLock()
    private var pluginConfigsList: [CustomLanguageConfig] = []
    private var pluginSnippetsByLanguage: [String: [DeclarativeSnippet]] = [:]
    private var userConfigsList: [CustomLanguageConfig] = []
    private var userSnippetsByLanguage: [String: [DeclarativeSnippet]] = [:]
    private var mergedConfigsByExtension: [String: CustomLanguageConfig] = [:]
    private var mergedConfigsByFilename: [String: CustomLanguageConfig] = [:]
    private var mergedConfigsByID: [String: CustomLanguageConfig] = [:]
    private var mergedConfigsList: [CustomLanguageConfig] = []
    private(set) var lastLoadError: String?

    private init() {
        reload(from: Self.defaultConfigURL)
    }

    private func rebuildMergedLocked() {
        var extMap: [String: CustomLanguageConfig] = [:]
        var nameMap: [String: CustomLanguageConfig] = [:]
        var idMap: [String: CustomLanguageConfig] = [:]

        // Layer 1: plugin declarative languages
        for lang in pluginConfigsList {
            idMap[lang.id.lowercased()] = lang
            for ext in lang.normalizedExtensions { extMap[ext] = lang }
            for fname in lang.normalizedFilenames { nameMap[fname] = lang }
        }
        // Layer 2: user config overrides plugin config
        for lang in userConfigsList {
            idMap[lang.id.lowercased()] = lang
            for ext in lang.normalizedExtensions { extMap[ext] = lang }
            for fname in lang.normalizedFilenames { nameMap[fname] = lang }
        }

        mergedConfigsByExtension = extMap
        mergedConfigsByFilename = nameMap
        mergedConfigsByID = idMap
        mergedConfigsList = Array(idMap.values).sorted { $0.id < $1.id }
    }

    @discardableResult
    func reload(from url: URL = defaultConfigURL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else {
            lock.withLock {
                userConfigsList = []
                userSnippetsByLanguage = [:]
                lastLoadError = nil
                rebuildMergedLocked()
            }
            return false
        }
        do {
            let data = try Data(contentsOf: url)
            let schema = try JSONDecoder().decode(CustomLanguagesFileSchema.self, from: data)
            let validLangs = schema.languages.filter { !$0.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let snips = (schema.snippets ?? [:]).reduce(into: [String: [DeclarativeSnippet]]()) { acc, pair in
                acc[pair.key.lowercased()] = pair.value.filter { !$0.prefix.isEmpty }
            }
            lock.withLock {
                userConfigsList = validLangs
                userSnippetsByLanguage = snips
                lastLoadError = nil
                rebuildMergedLocked()
            }
            return true
        } catch {
            lock.withLock {
                userConfigsList = []
                userSnippetsByLanguage = [:]
                lastLoadError = error.localizedDescription
                rebuildMergedLocked()
            }
            return false
        }
    }

    /// Registers declarative languages and snippets contributed by enabled plugins.
    /// Plugin configs never silently override user config or start arbitrary binaries.
    func setPluginContributions(
        languages: [CustomLanguageConfig],
        snippetsByLanguage: [String: [DeclarativeSnippet]]
    ) {
        lock.withLock {
            // Strip any LSP executable commands from untrusted plugin language declarations (security invariant A.4 & F.3).
            pluginConfigsList = languages.map { lang in
                CustomLanguageConfig(
                    id: lang.id,
                    name: lang.name,
                    extensions: lang.extensions,
                    filenames: lang.filenames,
                    lineComment: lang.lineComment,
                    blockCommentStart: lang.blockCommentStart,
                    blockCommentEnd: lang.blockCommentEnd,
                    bracketPairs: lang.bracketPairs,
                    keywords: lang.keywords,
                    snippets: lang.snippets,
                    lsp: nil
                )
            }
            pluginSnippetsByLanguage = snippetsByLanguage.reduce(into: [String: [DeclarativeSnippet]]()) { acc, pair in
                acc[pair.key.lowercased()] = pair.value.filter { !$0.prefix.isEmpty }
            }
            rebuildMergedLocked()
        }
    }

    func resetToEmpty() {
        lock.withLock {
            pluginConfigsList = []
            pluginSnippetsByLanguage = [:]
            userConfigsList = []
            userSnippetsByLanguage = [:]
            lastLoadError = nil
            rebuildMergedLocked()
        }
    }

    func config(forExtension ext: String) -> CustomLanguageConfig? {
        let key = ext.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
        guard !key.isEmpty else { return nil }
        return lock.withLock { mergedConfigsByExtension[key] }
    }

    func config(forFilename filename: String) -> CustomLanguageConfig? {
        let key = filename.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return nil }
        return lock.withLock { mergedConfigsByFilename[key] }
    }

    func config(forURL url: URL?) -> CustomLanguageConfig? {
        guard let url else { return nil }
        if let byName = config(forFilename: url.lastPathComponent) {
            return byName
        }
        let ext = url.pathExtension
        guard !ext.isEmpty else { return nil }
        return config(forExtension: ext)
    }

    /// Returns declarative snippets merged in override priority: plugin < user (by prefix).
    func snippets(forLanguageID languageID: String, url: URL? = nil) -> [DeclarativeSnippet] {
        let langKey = languageID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lock.withLock {
            var byPrefix: [String: DeclarativeSnippet] = [:]
            let customForURL = url.flatMap { u -> CustomLanguageConfig? in
                let fname = u.lastPathComponent.lowercased()
                if let m = mergedConfigsByFilename[fname] { return m }
                let ext = u.pathExtension.lowercased()
                return ext.isEmpty ? nil : mergedConfigsByExtension[ext]
            }
            let effectiveID = customForURL?.id.lowercased() ?? langKey

            for snip in pluginSnippetsByLanguage[effectiveID] ?? [] {
                byPrefix[snip.prefix] = snip
            }
            for lang in pluginConfigsList where lang.id.lowercased() == effectiveID {
                for snip in lang.snippets ?? [] where !snip.prefix.isEmpty {
                    byPrefix[snip.prefix] = snip
                }
            }
            for snip in userSnippetsByLanguage[effectiveID] ?? [] {
                byPrefix[snip.prefix] = snip
            }
            for lang in userConfigsList where lang.id.lowercased() == effectiveID {
                for snip in lang.snippets ?? [] where !snip.prefix.isEmpty {
                    byPrefix[snip.prefix] = snip
                }
            }
            return byPrefix.values.sorted { $0.prefix < $1.prefix }
        }
    }

    func allCustomLSPDefinitions() -> [LSPServerDefinition] {
        lock.withLock {
            userConfigsList.compactMap(\.lspServerDefinition)
        }
    }

    func customLSPDefinition(forID id: String) -> LSPServerDefinition? {
        lock.withLock {
            userConfigsList.compactMap(\.lspServerDefinition).first { $0.id == id }
        }
    }
}

// MARK: - UTF-16, Path & Log Sanitization Utilities

enum LSPTextUtilities {
    /// Safely parses a `file://` URI into a standardized file `URL`, properly decoding percent escapes
    /// (spaces, CJK characters, `#`, etc.). Returns `nil` for non-file URIs.
    static func fileURL(fromURI uriString: String) -> URL? {
        guard !uriString.contains("%00"), !uriString.utf8.contains(0),
              let url = URL(string: uriString), url.isFileURL,
              (url.host ?? "").isEmpty || url.host?.lowercased() == "localhost",
              url.path.hasPrefix("/"), !url.path.utf8.contains(0) else {
            return nil
        }
        return URL(fileURLWithPath: url.path).standardized
    }

    /// Canonical `file://` URI string for LSP messages.
    static func uriString(for url: URL) -> String {
        url.standardizedFileURL.absoluteString
    }

    /// Builds an array of UTF-16 line start offsets. Recognizes `\r\n`, `\n`, and standalone `\r`.
    static func lineStartsUTF16(in nsText: NSString) -> [Int] {
        let totalLen = nsText.length
        var starts: [Int] = [0]
        var i = 0
        while i < totalLen {
            let ch = nsText.character(at: i)
            if ch == 0x000A {
                starts.append(i + 1)
            } else if ch == 0x000D {
                if i + 1 < totalLen && nsText.character(at: i + 1) == 0x000A {
                    starts.append(i + 2)
                    i += 1
                } else {
                    starts.append(i + 1)
                }
            }
            i += 1
        }
        return starts
    }

    /// Returns the exclusive UTF-16 end offset of `lineIndex` excluding trailing line break characters.
    private static func lineContentEndUTF16(lineIndex: Int, lineStarts: [Int], in nsText: NSString) -> Int {
        let start = lineStarts[lineIndex]
        let rawEnd = (lineIndex + 1 < lineStarts.count) ? lineStarts[lineIndex + 1] : nsText.length
        var end = rawEnd
        while end > start {
            let ch = nsText.character(at: end - 1)
            if ch == 0x000A || ch == 0x000D {
                end -= 1
            } else {
                break
            }
        }
        return max(start, end)
    }

    /// Clamped UTF-16 offset for an `LSPPosition`. Safely handles CRLF, CJK, and emoji surrogate pairs.
    static func clampedUTF16Offset(for pos: LSPPosition, in text: String) -> Int {
        let ns = text as NSString
        let lineStarts = lineStartsUTF16(in: ns)
        guard pos.line >= 0 else { return 0 }
        if pos.line >= lineStarts.count { return ns.length }
        let start = lineStarts[pos.line]
        let end = lineContentEndUTF16(lineIndex: pos.line, lineStarts: lineStarts, in: ns)
        return start + min(max(0, pos.character), end - start)
    }

    /// Strict UTF-16 offset returning `nil` if line/character is out of bounds or negative.
    static func strictUTF16Offset(for pos: LSPPosition, in nsText: NSString, lineStarts: [Int]) -> Int? {
        guard pos.line >= 0, pos.character >= 0, pos.line < lineStarts.count else { return nil }
        let start = lineStarts[pos.line]
        let end = lineContentEndUTF16(lineIndex: pos.line, lineStarts: lineStarts, in: nsText)
        guard pos.character <= end - start else { return nil }
        let candidate = start + pos.character
        // Splitting the UTF-16 pair of an emoji would corrupt both halves.
        if candidate > start, candidate < end,
           (0xDC00...0xDFFF).contains(nsText.character(at: candidate)) { return nil }
        return candidate
    }

    /// Strict UTF-16 `NSRange` for an `LSPRange`, returning `nil` if inverted or out of bounds.
    static func strictNSRange(for range: LSPRange, in text: String) -> NSRange? {
        let ns = text as NSString
        let lineStarts = lineStartsUTF16(in: ns)
        guard let start = strictUTF16Offset(for: range.start, in: ns, lineStarts: lineStarts),
              let end = strictUTF16Offset(for: range.end, in: ns, lineStarts: lineStarts),
              end >= start else {
            return nil
        }
        return NSRange(location: start, length: end - start)
    }

    /// Computes exact UTF-16 `LSPPosition` for a UTF-16 offset.
    static func lspPosition(forUTF16Offset offset: Int, in nsText: NSString) -> LSPPosition {
        let clamped = max(0, min(offset, nsText.length))
        let lineStarts = lineStartsUTF16(in: nsText)
        var lo = 0
        var hi = lineStarts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if lineStarts[mid] <= clamped {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return LSPPosition(line: lo, character: clamped - lineStarts[lo])
    }

    struct ResolvedTextEdit: Equatable, Sendable {
        let range: NSRange
        let newText: String
        let order: Int
    }

    enum TextEditValidationError: LocalizedError, Equatable, Sendable {
        case outOfBounds(index: Int, range: LSPRange)
        case overlapping(firstIndex: Int, secondIndex: Int)

        var errorDescription: String? {
            switch self {
            case .outOfBounds(let idx, let range):
                func position(_ value: Int) -> Int { value == Int.max ? value : value + 1 }
                return "Edit #\(idx + 1) is out of bounds (\(position(range.start.line)):\(position(range.start.character))-\(position(range.end.line)):\(position(range.end.character)))"
            case .overlapping(let a, let b):
                return "Edits #\(a + 1) and #\(b + 1) overlap"
            }
        }
    }

    /// Validates all edits against the exact same text snapshot (bounds + no overlap).
    /// Returns edits sorted bottom-to-top for safe sequential replacement, preserving protocol order
    /// for multiple zero-length insertions at the same offset.
    static func validateAndResolveEdits(
        _ edits: [LSPTextEdit],
        in text: String
    ) -> Result<[ResolvedTextEdit], TextEditValidationError> {
        let ns = text as NSString
        let lineStarts = lineStartsUTF16(in: ns)
        var resolved: [ResolvedTextEdit] = []
        resolved.reserveCapacity(edits.count)

        for (idx, edit) in edits.enumerated() {
            guard let start = strictUTF16Offset(for: edit.range.start, in: ns, lineStarts: lineStarts),
                  let end = strictUTF16Offset(for: edit.range.end, in: ns, lineStarts: lineStarts),
                  end >= start else {
                return .failure(.outOfBounds(index: idx, range: edit.range))
            }
            resolved.append(ResolvedTextEdit(range: NSRange(location: start, length: end - start), newText: edit.newText, order: idx))
        }

        // Check overlap in ascending order. Two zero-length insertions at the same point are allowed (ordered by `order`).
        let ascending = resolved.sorted { lhs, rhs in
            if lhs.range.location != rhs.range.location { return lhs.range.location < rhs.range.location }
            if lhs.range.length != rhs.range.length { return lhs.range.length < rhs.range.length }
            return lhs.order < rhs.order
        }
        for i in ascending.indices.dropFirst() {
            let prev = ascending[i - 1]
            let curr = ascending[i]
            let prevEnd = prev.range.location + prev.range.length
            if curr.range.location < prevEnd {
                return .failure(.overlapping(firstIndex: prev.order, secondIndex: curr.order))
            }
            if prev.range.length > 0 && curr.range.length == 0 && curr.range.location == prev.range.location {
                return .failure(.overlapping(firstIndex: prev.order, secondIndex: curr.order))
            }
        }

        // Return bottom-to-top; for same-point zero-length insertions, higher `order` applies first
        // so that lower `order` ends up before higher `order` (preserving protocol order).
        let bottomToTop = ascending.sorted { lhs, rhs in
            if lhs.range.location != rhs.range.location { return lhs.range.location > rhs.range.location }
            if lhs.range.length != rhs.range.length { return lhs.range.length > rhs.range.length }
            return lhs.order > rhs.order
        }
        return .success(bottomToTop)
    }

    static func applyResolvedEdits(_ resolved: [ResolvedTextEdit], to text: String) -> String {
        guard !resolved.isEmpty else { return text }
        let mutable = NSMutableString(string: text)
        for edit in resolved {
            guard edit.range.location >= 0, edit.range.length >= 0, edit.range.location <= mutable.length - edit.range.length else {
                continue
            }
            mutable.replaceCharacters(in: edit.range, with: edit.newText)
        }
        return mutable as String
    }

    private static let secretPatterns: [NSRegularExpression] = [
        try! NSRegularExpression(pattern: #"(?i)\b(?:authorization\s*[:=]\s*)?(?:bearer|basic)\s+[^\s,;"]+"#),
        try! NSRegularExpression(pattern: #"(?i)(token|api[_-]?key|secret|password|bearer|authorization)\s*[:=]\s*[^\s,;\"']+"#),
        try! NSRegularExpression(pattern: #"ghp_[A-Za-z0-9]{20,}"#),
        try! NSRegularExpression(pattern: #"sk-[A-Za-z0-9_-]{20,}"#)
    ]

    /// Scrubs tokens, credentials, and excessive length from diagnostic log lines.
    static func sanitizeLogMessage(_ raw: String, maxLength: Int = 240) -> String {
        var line = raw.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        for regex in secretPatterns {
            let range = NSRange(location: 0, length: (line as NSString).length)
            line = regex.stringByReplacingMatches(in: line, range: range, withTemplate: "[REDACTED]")
        }
        if line.count > maxLength {
            return String(line.prefix(maxLength)) + "…"
        }
        return line
    }
}
