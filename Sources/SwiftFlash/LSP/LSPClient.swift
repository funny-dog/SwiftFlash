import Darwin
import Foundation

// MARK: - JSON-RPC Content-Length Framer

struct LSPMessageFramer: Sendable {
    private static let headerSeparator = Data("\r\n\r\n".utf8)
    static let maxMessageBytes = 64 * 1024 * 1024
    static let maxHeaderBytes = 64 * 1024

    private var buffer = Data()

    mutating func append(_ chunk: Data) -> [Data] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)
        var messages: [Data] = []
        var cursor = buffer.startIndex

        while cursor < buffer.endIndex {
            let maxHeaderEnd = buffer.index(cursor, offsetBy: min(Self.maxHeaderBytes, buffer.distance(from: cursor, to: buffer.endIndex)))
            guard let headerEndRange = buffer.range(of: Self.headerSeparator, in: cursor..<maxHeaderEnd) else {
                if buffer.distance(from: cursor, to: buffer.endIndex) >= Self.maxHeaderBytes {
                    // Non-JSON-RPC spam or unbounded header without terminator; drop buffered garbage.
                    cursor = buffer.endIndex
                }
                break
            }

            let headerData = buffer[cursor..<headerEndRange.lowerBound]
            guard let headerString = String(data: headerData, encoding: .utf8),
                  let contentLength = Self.parseContentLength(from: headerString),
                  contentLength >= 0,
                  contentLength <= Self.maxMessageBytes else {
                // Corrupt or oversized header; drop up to separator so fake lengths cannot wedge the stream forever.
                // Any subsequent oversized JSON body without `\r\n\r\n` is bounded by `maxHeaderBytes`.
                cursor = headerEndRange.upperBound
                continue
            }

            let bodyStart = headerEndRange.upperBound
            let remaining = buffer.distance(from: bodyStart, to: buffer.endIndex)
            guard remaining >= contentLength else {
                break
            }

            let bodyEnd = buffer.index(bodyStart, offsetBy: contentLength)
            messages.append(Data(buffer[bodyStart..<bodyEnd]))
            cursor = bodyEnd
        }

        if cursor > buffer.startIndex {
            if cursor >= buffer.endIndex {
                buffer.removeAll(keepingCapacity: true)
            } else {
                buffer = Data(buffer[cursor..<buffer.endIndex])
            }
        }

        return messages
    }

    static func encode(_ payload: Data) -> Data {
        let header = "Content-Length: \(payload.count)\r\n\r\n"
        var frame = Data(header.utf8)
        frame.append(payload)
        return frame
    }

    static func parseContentLength(from header: String) -> Int? {
        var found: Int?
        for rawLine in header.components(separatedBy: "\r\n") {
            let parts = rawLine.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            if parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                guard let value = Int(parts[1].trimmingCharacters(in: .whitespaces)),
                      value >= 0 else {
                    return nil
                }
                if let existing = found, existing != value {
                    return nil
                }
                found = value
            }
        }
        return found
    }
}

// MARK: - LSP Diagnostics & Response Parsing Helpers

enum LSPPayloadParser {
    private static let placeholderWithDefaultRegex = try! NSRegularExpression(pattern: #"\$\{\d+:([^}]*)\}"#)
    private static let choicePlaceholderRegex = try! NSRegularExpression(pattern: #"\$\{\d+\|([^|,}]*)[^}]*\|\}"#)
    private static let bracedBarePlaceholderRegex = try! NSRegularExpression(pattern: #"\$\{\d+\}"#)
    private static let barePlaceholderRegex = try! NSRegularExpression(pattern: #"\$\d+"#)

    static func parseDiagnostics(from params: [String: Any]) -> (uri: String, diagnostics: [LSPDiagnostic])? {
        guard let uri = params["uri"] as? String,
              let rawDiagnostics = params["diagnostics"] as? [[String: Any]] else {
            return nil
        }

        let parsed: [LSPDiagnostic] = rawDiagnostics.compactMap { dict in
            guard let rangeDict = dict["range"] as? [String: Any],
                  let range = parseRange(rangeDict),
                  let message = dict["message"] as? String else {
                return nil
            }
            let rawSeverity = dict["severity"] as? Int ?? 1
            let severity = LSPDiagnosticSeverity(rawValue: rawSeverity) ?? .error
            let code: String?
            if let strCode = dict["code"] as? String {
                code = strCode
            } else if let intCode = dict["code"] as? Int {
                code = String(intCode)
            } else {
                code = nil
            }
            let source = dict["source"] as? String
            var related: [LSPDiagnosticRelatedInformation] = []
            if let rawRelated = dict["relatedInformation"] as? [[String: Any]] {
                for rItem in rawRelated {
                    guard let locDict = rItem["location"] as? [String: Any],
                          let loc = parseLocation(locDict),
                          let relMsg = rItem["message"] as? String else {
                        continue
                    }
                    related.append(LSPDiagnosticRelatedInformation(location: loc, message: relMsg))
                }
            }
            return LSPDiagnostic(
                range: range,
                severity: severity,
                code: code,
                source: source,
                message: message,
                relatedInformation: related
            )
        }
        return (uri, parsed)
    }

    static func parseCompletionList(from result: Any?) -> LSPCompletionList {
        let rawItems: [[String: Any]]
        let isIncomplete: Bool
        if let listDict = result as? [String: Any], let items = listDict["items"] as? [[String: Any]] {
            rawItems = items
            isIncomplete = (listDict["isIncomplete"] as? Bool) ?? false
        } else if let items = result as? [[String: Any]] {
            rawItems = items
            isIncomplete = false
        } else {
            return LSPCompletionList(isIncomplete: false, items: [])
        }

        let items: [LSPCompletionItem] = rawItems.compactMap { dict in
            parseSingleCompletionItem(dict)
        }
        return LSPCompletionList(isIncomplete: isIncomplete, items: items)
    }

    static func parseSingleCompletionItem(_ dict: [String: Any]) -> LSPCompletionItem? {
        guard let label = dict["label"] as? String, !label.isEmpty else { return nil }
        let rawKind = dict["kind"] as? Int ?? 1
        let kind = LSPCompletionKind(rawValue: rawKind) ?? .text
        let detail = dict["detail"] as? String
        let doc: String?
        if let strDoc = dict["documentation"] as? String {
            doc = strDoc
        } else if let objDoc = dict["documentation"] as? [String: Any] {
            doc = objDoc["value"] as? String
        } else {
            doc = nil
        }

        let rawInsert: String
        var textEditRange: LSPRange?
        var insertReplaceInsert: LSPRange?
        var insertReplaceReplace: LSPRange?
        if let textEdit = dict["textEdit"] as? [String: Any],
           let newText = textEdit["newText"] as? String {
            rawInsert = newText
            if let rangeDict = textEdit["range"] as? [String: Any] {
                textEditRange = parseRange(rangeDict)
            } else {
                if let insDict = textEdit["insert"] as? [String: Any] {
                    insertReplaceInsert = parseRange(insDict)
                }
                if let repDict = textEdit["replace"] as? [String: Any] {
                    insertReplaceReplace = parseRange(repDict)
                }
                textEditRange = insertReplaceReplace ?? insertReplaceInsert
            }
        } else if let insertText = dict["insertText"] as? String, !insertText.isEmpty {
            rawInsert = insertText
        } else {
            rawInsert = label
        }

        let formatRaw = dict["insertTextFormat"] as? Int ?? LSPInsertTextFormat.plainText.rawValue
        let format = LSPInsertTextFormat(rawValue: formatRaw) ?? .plainText
        let sanitizedInsert = sanitizeSnippetPlaceholders(rawInsert)
        let filterText = (dict["filterText"] as? String) ?? label
        let sortText = (dict["sortText"] as? String) ?? label
        let additionalEdits = parseTextEdits(from: dict["additionalTextEdits"])
        let deprecated = (dict["deprecated"] as? Bool) ?? ((dict["tags"] as? [Int])?.contains(1) ?? false)
        let rawPayload = try? JSONSerialization.data(withJSONObject: dict)

        return LSPCompletionItem(
            label: label,
            kind: kind,
            detail: detail,
            documentation: doc,
            insertText: sanitizedInsert,
            filterText: filterText,
            sortText: sortText,
            isLocalFallback: false,
            textEditRange: textEditRange,
            rawSnippetText: format == .snippet ? rawInsert : nil,
            insertTextFormat: format,
            sourceLabel: "LSP",
            insertReplaceInsertRange: insertReplaceInsert,
            insertReplaceReplaceRange: insertReplaceReplace,
            additionalTextEdits: additionalEdits,
            deprecated: deprecated,
            rawPayload: rawPayload
        )
    }

    static func parseCompletionItems(from result: Any?) -> [LSPCompletionItem] {
        parseCompletionList(from: result).items
    }

    static func parseLocations(from result: Any?) -> [LSPLocation] {
        if let single = result as? [String: Any],
           let loc = parseLocation(single) {
            return [loc]
        }
        if let array = result as? [[String: Any]] {
            var locs: [LSPLocation] = []
            for item in array {
                if let loc = parseLocation(item) {
                    locs.append(loc)
                } else if let targetURI = item["targetUri"] as? String,
                          let targetRangeDict = (item["targetSelectionRange"] as? [String: Any]) ?? (item["targetRange"] as? [String: Any]),
                          let targetRange = parseRange(targetRangeDict) {
                    locs.append(LSPLocation(uri: targetURI, range: targetRange))
                }
            }
            return locs
        }
        return []
    }

    static func parseLocation(_ dict: [String: Any]) -> LSPLocation? {
        guard let uri = dict["uri"] as? String,
              let rangeDict = dict["range"] as? [String: Any],
              let range = parseRange(rangeDict) else {
            return nil
        }
        return LSPLocation(uri: uri, range: range)
    }

    static func parseRange(_ dict: [String: Any]) -> LSPRange? {
        guard let startDict = dict["start"] as? [String: Any],
              let endDict = dict["end"] as? [String: Any],
              let startLine = startDict["line"] as? Int,
              let startChar = startDict["character"] as? Int,
              let endLine = endDict["line"] as? Int,
              let endChar = endDict["character"] as? Int else {
            return nil
        }
        return LSPRange(
            start: LSPPosition(line: startLine, character: startChar),
            end: LSPPosition(line: endLine, character: endChar)
        )
    }

    static func parseHover(from result: Any?) -> LSPHover? {
        guard let dict = result as? [String: Any], let rawContents = dict["contents"] else {
            return nil
        }
        let text = extractHoverMarkdown(rawContents).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let range = (dict["range"] as? [String: Any]).flatMap(parseRange)
        return LSPHover(contents: text, range: range)
    }

    private static func extractHoverMarkdown(_ raw: Any) -> String {
        if let str = raw as? String {
            return str
        }
        if let dict = raw as? [String: Any] {
            if let value = dict["value"] as? String {
                if let lang = dict["language"] as? String, !lang.isEmpty {
                    return "```\(lang)\n\(value)\n```"
                }
                return value
            }
        }
        if let list = raw as? [Any] {
            return list
                .map { extractHoverMarkdown($0) }
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: "\n\n")
        }
        return ""
    }

    static func parseTextEdits(from result: Any?) -> [LSPTextEdit] {
        guard let rawEdits = result as? [[String: Any]] else { return [] }
        return rawEdits.compactMap { dict in
            guard let rangeDict = dict["range"] as? [String: Any],
                  let range = parseRange(rangeDict),
                  let newText = dict["newText"] as? String else {
                return nil
            }
            let annotationId = dict["annotationId"] as? String
            return LSPTextEdit(range: range, newText: newText, annotationId: annotationId)
        }
    }

    static func parseDocumentHighlights(from result: Any?) -> [LSPDocumentHighlight] {
        guard let items = result as? [[String: Any]] else { return [] }
        return items.compactMap { dict in
            guard let rangeDict = dict["range"] as? [String: Any],
                  let range = parseRange(rangeDict) else {
                return nil
            }
            let rawKind = dict["kind"] as? Int ?? LSPDocumentHighlightKind.text.rawValue
            let kind = LSPDocumentHighlightKind(rawValue: rawKind) ?? .text
            return LSPDocumentHighlight(range: range, kind: kind)
        }
    }

    static func parseDocumentSymbols(from result: Any?) -> [LSPDocumentSymbol] {
        guard let rawItems = result as? [[String: Any]] else { return [] }
        var flattened: [LSPDocumentSymbol] = []

        func walkDocumentSymbol(_ dict: [String: Any], container: String?, depth: Int) {
            guard let name = dict["name"] as? String, !name.isEmpty else { return }
            let rawKind = dict["kind"] as? Int ?? LSPSymbolKind.function.rawValue
            let kind = LSPSymbolKind(rawValue: rawKind) ?? .function
            let detail = dict["detail"] as? String

            if let rangeDict = dict["range"] as? [String: Any],
               let range = parseRange(rangeDict) {
                let selRange = (dict["selectionRange"] as? [String: Any]).flatMap(parseRange) ?? range
                flattened.append(LSPDocumentSymbol(
                    name: name,
                    detail: detail,
                    kind: kind,
                    range: range,
                    selectionRange: selRange,
                    containerName: container,
                    depth: depth
                ))
                if let children = dict["children"] as? [[String: Any]] {
                    for child in children {
                        walkDocumentSymbol(child, container: name, depth: depth + 1)
                    }
                }
            } else if let locDict = dict["location"] as? [String: Any],
                      let rangeDict = locDict["range"] as? [String: Any],
                      let range = parseRange(rangeDict) {
                let containerName = dict["containerName"] as? String
                flattened.append(LSPDocumentSymbol(
                    name: name,
                    detail: detail,
                    kind: kind,
                    range: range,
                    selectionRange: range,
                    containerName: containerName,
                    depth: (containerName?.isEmpty == false) ? 1 : 0
                ))
            }
        }

        for item in rawItems {
            walkDocumentSymbol(item, container: nil, depth: 0)
        }
        return flattened
    }

    static func applyTextEdits(_ edits: [LSPTextEdit], to text: String) -> String {
        guard !edits.isEmpty else { return text }
        let nsText = text as NSString

        // Build UTF-16 line start table once: O(N)
        var lineStarts: [Int] = [0]
        let totalLen = nsText.length
        var i = 0
        while i < totalLen {
            let ch = nsText.character(at: i)
            if ch == 0x000A {
                lineStarts.append(i + 1)
            }
            i += 1
        }

        func utf16Offset(for pos: LSPPosition) -> Int {
            guard pos.line >= 0 else { return 0 }
            if pos.line >= lineStarts.count {
                return totalLen
            }
            let lineStart = lineStarts[pos.line]
            let lineEnd: Int
            if pos.line + 1 < lineStarts.count {
                var end = lineStarts[pos.line + 1] - 1
                if end > lineStart && nsText.character(at: end - 1) == 0x000D {
                    end -= 1
                }
                lineEnd = max(lineStart, end)
            } else {
                lineEnd = totalLen
            }
            return min(max(lineStart, lineStart + max(0, pos.character)), max(lineEnd, lineStart))
        }

        struct ResolvedEdit {
            let range: NSRange
            let newText: String
            let order: Int
        }

        var resolved: [ResolvedEdit] = []
        resolved.reserveCapacity(edits.count)
        for (idx, edit) in edits.enumerated() {
            let start = utf16Offset(for: edit.range.start)
            let end = max(start, utf16Offset(for: edit.range.end))
            resolved.append(ResolvedEdit(range: NSRange(location: start, length: end - start), newText: edit.newText, order: idx))
        }

        // Apply from bottom-to-top so earlier offsets remain valid.
        resolved.sort { lhs, rhs in
            if lhs.range.location != rhs.range.location {
                return lhs.range.location > rhs.range.location
            }
            if lhs.range.length != rhs.range.length {
                return lhs.range.length > rhs.range.length
            }
            return lhs.order > rhs.order
        }

        let mutable = NSMutableString(string: text)
        for edit in resolved {
            guard edit.range.location >= 0, edit.range.location + edit.range.length <= mutable.length else {
                continue
            }
            mutable.replaceCharacters(in: edit.range, with: edit.newText)
        }
        return mutable as String
    }

    static func sanitizeSnippetPlaceholders(_ text: String) -> String {
        guard text.contains("$") else { return text }
        var output = text
        var range = NSRange(location: 0, length: (output as NSString).length)
        output = choicePlaceholderRegex.stringByReplacingMatches(in: output, range: range, withTemplate: "$1")
        range = NSRange(location: 0, length: (output as NSString).length)
        output = placeholderWithDefaultRegex.stringByReplacingMatches(in: output, range: range, withTemplate: "$1")
        range = NSRange(location: 0, length: (output as NSString).length)
        output = bracedBarePlaceholderRegex.stringByReplacingMatches(in: output, range: range, withTemplate: "")
        range = NSRange(location: 0, length: (output as NSString).length)
        output = barePlaceholderRegex.stringByReplacingMatches(in: output, range: range, withTemplate: "")
        return output
    }

    static func parseTextDocumentSyncKind(from initializeResult: Any?) -> LSPTextDocumentSyncKind {
        guard let dict = initializeResult as? [String: Any],
              let capabilities = dict["capabilities"] as? [String: Any],
              let rawSync = capabilities["textDocumentSync"] else {
            return .full
        }
        if let intVal = rawSync as? Int {
            return LSPTextDocumentSyncKind(rawValue: intVal) ?? .full
        }
        if let syncDict = rawSync as? [String: Any],
           let changeInt = syncDict["change"] as? Int {
            return LSPTextDocumentSyncKind(rawValue: changeInt) ?? .full
        }
        return .full
    }

    static func parseCapabilities(from initializeResult: Any?) -> LSPServerCapabilities {
        guard let dict = initializeResult as? [String: Any],
              let caps = dict["capabilities"] as? [String: Any] else {
            return .empty
        }
        var parsed = LSPServerCapabilities()
        parsed.textDocumentSync = parseTextDocumentSyncKind(from: initializeResult)

        func isSupported(_ key: String) -> Bool {
            guard let raw = caps[key] else { return false }
            if let b = raw as? Bool { return b }
            if raw is [String: Any] { return true }
            return false
        }

        if let comp = caps["completionProvider"] as? [String: Any] {
            parsed.completionProvider = true
            parsed.completionTriggerCharacters = (comp["triggerCharacters"] as? [String]) ?? []
            parsed.completionResolveProvider = (comp["resolveProvider"] as? Bool) ?? false
        } else if let b = caps["completionProvider"] as? Bool {
            parsed.completionProvider = b
        }

        parsed.hoverProvider = isSupported("hoverProvider")

        if let sig = caps["signatureHelpProvider"] as? [String: Any] {
            parsed.signatureHelpProvider = true
            parsed.signatureHelpTriggerCharacters = (sig["triggerCharacters"] as? [String]) ?? []
            parsed.signatureHelpRetriggerCharacters = (sig["retriggerCharacters"] as? [String]) ?? []
        } else if let b = caps["signatureHelpProvider"] as? Bool {
            parsed.signatureHelpProvider = b
        }

        parsed.definitionProvider = isSupported("definitionProvider")
        parsed.declarationProvider = isSupported("declarationProvider")
        parsed.typeDefinitionProvider = isSupported("typeDefinitionProvider")
        parsed.implementationProvider = isSupported("implementationProvider")
        parsed.referencesProvider = isSupported("referencesProvider")
        parsed.documentHighlightProvider = isSupported("documentHighlightProvider")
        parsed.documentSymbolProvider = isSupported("documentSymbolProvider")
        parsed.workspaceSymbolProvider = isSupported("workspaceSymbolProvider")

        if let ca = caps["codeActionProvider"] as? [String: Any] {
            parsed.codeActionProvider = true
            parsed.codeActionResolveProvider = (ca["resolveProvider"] as? Bool) ?? false
        } else if let b = caps["codeActionProvider"] as? Bool {
            parsed.codeActionProvider = b
        }

        parsed.documentFormattingProvider = isSupported("documentFormattingProvider")
        parsed.documentRangeFormattingProvider = isSupported("documentRangeFormattingProvider")

        if let rename = caps["renameProvider"] as? [String: Any] {
            parsed.renameProvider = true
            parsed.renamePrepareProvider = (rename["prepareProvider"] as? Bool) ?? false
        } else if let b = caps["renameProvider"] as? Bool {
            parsed.renameProvider = b
            parsed.renamePrepareProvider = false
        }

        let sem = parseSemanticTokensCapability(from: initializeResult)
        parsed.semanticTokensLegend = sem.legend
        parsed.supportsSemanticTokensRange = sem.supportsRange
        return parsed
    }

    static func parseWorkspaceEdit(from raw: Any?) -> LSPWorkspaceEdit? {
        guard let dict = raw as? [String: Any] else { return nil }
        var byURI: [String: [LSPTextEdit]] = [:]
        var orderedOps: [LSPTextDocumentEditOperation] = []
        var annotations: [String: LSPChangeAnnotation] = [:]
        var unsupportedOps: [String] = []
        var usesDocChanges = false

        if let rawAnnotations = dict["changeAnnotations"] as? [String: [String: Any]] {
            for (annID, annDict) in rawAnnotations {
                guard let label = annDict["label"] as? String else { continue }
                annotations[annID] = LSPChangeAnnotation(
                    label: label,
                    needsConfirmation: annDict["needsConfirmation"] as? Bool,
                    description: annDict["description"] as? String
                )
            }
        }

        if let docChanges = dict["documentChanges"] as? [[String: Any]] {
            usesDocChanges = true
            for item in docChanges {
                if let kind = item["kind"] as? String, ["create", "rename", "delete"].contains(kind) {
                    let target = (item["uri"] as? String) ?? (item["oldUri"] as? String) ?? ""
                    unsupportedOps.append("\(kind):\(target)")
                    continue
                }
                guard let textDoc = item["textDocument"] as? [String: Any],
                      let uri = textDoc["uri"] as? String else {
                    unsupportedOps.append("unknownDocumentChange")
                    continue
                }
                let version = textDoc["version"] as? Int
                let edits = parseTextEdits(from: item["edits"])
                if !edits.isEmpty {
                    orderedOps.append(LSPTextDocumentEditOperation(uri: uri, version: version, edits: edits))
                    byURI[uri, default: []].append(contentsOf: edits)
                }
            }
        } else if let changes = dict["changes"] as? [String: Any] {
            for (uri, rawList) in changes {
                let edits = parseTextEdits(from: rawList)
                if !edits.isEmpty {
                    byURI[uri, default: []].append(contentsOf: edits)
                }
            }
        }

        guard !byURI.isEmpty || !orderedOps.isEmpty || !unsupportedOps.isEmpty else { return nil }
        return LSPWorkspaceEdit(
            changesByURI: byURI,
            orderedOperations: orderedOps,
            changeAnnotations: annotations,
            unsupportedOperations: unsupportedOps,
            usesOrderedDocumentChanges: usesDocChanges
        )
    }

    static func parseCodeActions(from result: Any?) -> [LSPCodeAction] {
        guard let items = result as? [[String: Any]] else { return [] }
        var actions: [LSPCodeAction] = []
        actions.reserveCapacity(items.count)
        for item in items {
            guard let title = item["title"] as? String, !title.isEmpty else { continue }
            // Legacy Command object (no `kind` / `edit` / `disabled`, has top-level `command` string)
            if let cmdString = item["command"] as? String, item["edit"] == nil {
                actions.append(LSPCodeAction(
                    title: title,
                    kind: nil,
                    isPreferred: false,
                    edit: nil,
                    disabledReason: nil,
                    commandID: cmdString,
                    commandTitle: title,
                    needsResolve: false,
                    rawPayload: nil
                ))
                continue
            }

            let kind = item["kind"] as? String
            let isPreferred = (item["isPreferred"] as? Bool) ?? false
            let edit = parseWorkspaceEdit(from: item["edit"])
            let disabledReason = (item["disabled"] as? [String: Any])?["reason"] as? String
            let commandDict = item["command"] as? [String: Any]
            let commandID = commandDict?["command"] as? String
            let commandTitle = commandDict?["title"] as? String
            let hasData = item["data"] != nil
            let needsResolve = (edit == nil && hasData && disabledReason == nil)
            let rawPayload = needsResolve ? (try? JSONSerialization.data(withJSONObject: item)) : nil

            actions.append(LSPCodeAction(
                title: title,
                kind: kind,
                isPreferred: isPreferred,
                edit: edit,
                disabledReason: disabledReason,
                commandID: commandID,
                commandTitle: commandTitle,
                needsResolve: needsResolve,
                rawPayload: rawPayload
            ))
        }
        return actions.sorted { lhs, rhs in
            if lhs.isDisabled != rhs.isDisabled { return !lhs.isDisabled && rhs.isDisabled }
            if lhs.isPreferred != rhs.isPreferred { return lhs.isPreferred && !rhs.isPreferred }
            if lhs.categoryOrder != rhs.categoryOrder { return lhs.categoryOrder < rhs.categoryOrder }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    static func parseSingleCodeAction(from result: Any?) -> LSPCodeAction? {
        guard let item = result as? [String: Any] else { return nil }
        return parseCodeActions(from: [item]).first
    }

    static func parsePrepareRename(from result: Any?) -> LSPPrepareRenameResult? {
        guard let dict = result as? [String: Any] else { return nil }
        if let rangeDict = dict["range"] as? [String: Any],
           let range = parseRange(rangeDict) {
            return LSPPrepareRenameResult(range: range, placeholder: dict["placeholder"] as? String)
        }
        if let range = parseRange(dict) {
            return LSPPrepareRenameResult(range: range, placeholder: nil)
        }
        return nil
    }

    static func serializeRange(_ range: LSPRange) -> [String: Any] {
        [
            "start": ["line": range.start.line, "character": range.start.character],
            "end": ["line": range.end.line, "character": range.end.character]
        ]
    }

    static func serializeDiagnostic(_ d: LSPDiagnostic) -> [String: Any] {
        var obj: [String: Any] = [
            "range": serializeRange(d.range),
            "severity": d.severity.rawValue,
            "message": d.message
        ]
        if let code = d.code {
            obj["code"] = code
        }
        if let source = d.source {
            obj["source"] = source
        }
        return obj
    }

    static func serializeContentChange(_ change: LSPContentChangeEvent) -> [String: Any] {
        if let range = change.range {
            return [
                "range": serializeRange(range),
                "text": change.text
            ]
        }
        return ["text": change.text]
    }

    static func parseSemanticTokensCapability(from initializeResult: Any?) -> (legend: LSPSemanticTokensLegend?, supportsRange: Bool) {
        guard let dict = initializeResult as? [String: Any],
              let capabilities = dict["capabilities"] as? [String: Any],
              let provider = capabilities["semanticTokensProvider"] as? [String: Any],
              let legendDict = provider["legend"] as? [String: Any],
              let tokenTypes = legendDict["tokenTypes"] as? [String] else {
            return (nil, false)
        }
        let tokenModifiers = (legendDict["tokenModifiers"] as? [String]) ?? []
        let legend = LSPSemanticTokensLegend(tokenTypes: tokenTypes, tokenModifiers: tokenModifiers)
        let supportsRange: Bool
        if let rangeBool = provider["range"] as? Bool {
            supportsRange = rangeBool
        } else if provider["range"] is [String: Any] {
            supportsRange = true
        } else {
            supportsRange = false
        }
        return (legend, supportsRange)
    }

    /// Decodes LSP delta-encoded 5-tuple semantic token arrays `[deltaLine, deltaStart, length, typeIdx, modBitset]`.
    static func decodeSemanticTokens(data: [Int], legend: LSPSemanticTokensLegend) -> [LSPSemanticToken] {
        guard data.count >= 5, !legend.tokenTypes.isEmpty else { return [] }
        var result: [LSPSemanticToken] = []
        result.reserveCapacity(data.count / 5)

        var currentLine = 0
        var currentStart = 0
        var i = 0
        while i + 4 < data.count {
            let deltaLine = data[i]
            let deltaStart = data[i + 1]
            let length = data[i + 2]
            let typeIdx = data[i + 3]
            i += 5

            guard deltaLine >= 0, deltaStart >= 0, length > 0 else { continue }
            currentLine += deltaLine
            currentStart = (deltaLine == 0) ? (currentStart + deltaStart) : deltaStart

            if typeIdx >= 0 && typeIdx < legend.tokenTypes.count {
                result.append(LSPSemanticToken(
                    line: currentLine,
                    startChar: currentStart,
                    length: length,
                    tokenType: legend.tokenTypes[typeIdx]
                ))
            }
        }
        return result
    }

    static func parseSignatureHelp(from result: Any?) -> LSPSignatureHelp? {
        guard let dict = result as? [String: Any],
              let signatures = dict["signatures"] as? [[String: Any]],
              !signatures.isEmpty else {
            return nil
        }
        let globalActiveParam = dict["activeParameter"] as? Int
        var parsedSigs: [LSPSignatureInformation] = []
        parsedSigs.reserveCapacity(signatures.count)

        for sig in signatures {
            guard let label = sig["label"] as? String, !label.isEmpty else { continue }
            let rawParams = (sig["parameters"] as? [[String: Any]]) ?? []
            let params: [LSPSignatureParameter] = rawParams.compactMap { p in
                let pDoc: String?
                if let strDoc = p["documentation"] as? String {
                    pDoc = strDoc
                } else if let objDoc = p["documentation"] as? [String: Any] {
                    pDoc = objDoc["value"] as? String
                } else {
                    pDoc = nil
                }
                if let strLabel = p["label"] as? String {
                    return LSPSignatureParameter(label: strLabel, documentation: pDoc?.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                if let offsets = p["label"] as? [Int], offsets.count == 2 {
                    let ns = label as NSString
                    let start = max(0, min(offsets[0], ns.length))
                    let end = max(start, min(offsets[1], ns.length))
                    return LSPSignatureParameter(label: ns.substring(with: NSRange(location: start, length: end - start)), documentation: pDoc?.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                return nil
            }
            let activeParam = (sig["activeParameter"] as? Int) ?? globalActiveParam
            let doc: String?
            if let strDoc = sig["documentation"] as? String {
                doc = strDoc
            } else if let objDoc = sig["documentation"] as? [String: Any] {
                doc = objDoc["value"] as? String
            } else {
                doc = nil
            }
            parsedSigs.append(LSPSignatureInformation(
                label: label,
                parameters: params,
                activeParameter: activeParam,
                documentation: doc?.trimmingCharacters(in: .whitespacesAndNewlines)
            ))
        }
        guard !parsedSigs.isEmpty else { return nil }
        let activeSigIdx = min(max(0, (dict["activeSignature"] as? Int) ?? 0), parsedSigs.count - 1)
        let active = parsedSigs[activeSigIdx]
        return LSPSignatureHelp(
            label: active.label,
            parameters: active.parameters,
            activeParameter: active.activeParameter,
            documentation: active.documentation,
            signatures: parsedSigs,
            activeSignature: activeSigIdx
        )
    }

    static func parseWorkspaceSymbols(from result: Any?) -> [LSPWorkspaceSymbol] {
        guard let rawItems = result as? [[String: Any]] else { return [] }
        var symbols: [LSPWorkspaceSymbol] = []
        symbols.reserveCapacity(rawItems.count)
        for item in rawItems {
            guard let name = item["name"] as? String, !name.isEmpty,
                  let locDict = item["location"] as? [String: Any],
                  let uri = locDict["uri"] as? String else {
                continue
            }
            let range = (locDict["range"] as? [String: Any]).flatMap(parseRange)
                ?? LSPRange(start: LSPPosition(line: 0, character: 0), end: LSPPosition(line: 0, character: 0))
            let rawKind = item["kind"] as? Int ?? LSPSymbolKind.function.rawValue
            let kind = LSPSymbolKind(rawValue: rawKind) ?? .function
            let containerName = item["containerName"] as? String
            symbols.append(LSPWorkspaceSymbol(
                name: name,
                kind: kind,
                containerName: containerName,
                location: LSPLocation(uri: uri, range: range)
            ))
        }
        return symbols
    }
}

// MARK: - LSP Server Connection (Stdio JSON-RPC 2.0)

enum LSPClientError: LocalizedError, Sendable {
    case processNotRunning
    case timeout
    case serverError(String)

    var errorDescription: String? {
        switch self {
        case .processNotRunning: return "Language server is not running"
        case .timeout: return "Language server request timed out"
        case .serverError(let msg): return msg
        }
    }
}

final class LSPServerConnection: @unchecked Sendable {
    let sessionID = UUID()
    let serverID: String
    let workspaceRoot: URL
    let startedAt: Date = Date()
    private let process: Process
    private let stdinHandle: FileHandle
    private let stdoutHandle: FileHandle
    private let stderrHandle: FileHandle

    private let readQueue = DispatchQueue(label: "dev.swiftflash.lsp.read")
    private let writeQueue = DispatchQueue(label: "dev.swiftflash.lsp.write")
    private let stateLock = NSLock()
    private var framer = LSPMessageFramer()
    private var nextRequestID: Int = 1
    private var pendingRequests: [Int: CheckedContinuation<Data, Error>] = [:]
    private var cancelledRequestIDs: Set<Int> = []
    private var isClosedFlag = false
    private var isInitializedFlag = false
    private var capabilitiesValue: LSPServerCapabilities = .empty
    private var textDocumentSyncKindValue: LSPTextDocumentSyncKind = .full
    private var semanticTokensLegendValue: LSPSemanticTokensLegend?
    private var supportsSemanticTokensRangeFlag = false
    private var stderrRingBuffer: [String] = []
    private var stderrLineDecoder = IncrementalLineDecoder()
    private var lastExitCodeValue: Int32?

    private var diagnosticsCallback: (@Sendable (String, [LSPDiagnostic]) -> Void)?
    private var terminatedCallback: (@Sendable () -> Void)?
    private var applyWorkspaceEditCallback: (@Sendable (LSPWorkspaceEdit, String?) -> Void)?

    var isInitialized: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isInitializedFlag && !isClosedFlag && process.isRunning
    }

    var capabilities: LSPServerCapabilities {
        stateLock.lock()
        defer { stateLock.unlock() }
        return capabilitiesValue
    }

    var sanitizedRecentStderr: [String] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stderrRingBuffer
    }

    var lastExitCode: Int32? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return lastExitCodeValue
    }

    var textDocumentSyncKind: LSPTextDocumentSyncKind {
        stateLock.lock()
        defer { stateLock.unlock() }
        return textDocumentSyncKindValue
    }

    var supportsIncrementalSync: Bool {
        textDocumentSyncKind == .incremental
    }

    var supportsSemanticTokensRange: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return supportsSemanticTokensRangeFlag && semanticTokensLegendValue != nil
    }

    var onDiagnostics: (@Sendable (String, [LSPDiagnostic]) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return diagnosticsCallback
        }
        set {
            stateLock.lock()
            diagnosticsCallback = newValue
            stateLock.unlock()
        }
    }

    var onTerminated: (@Sendable () -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return terminatedCallback
        }
        set {
            stateLock.lock()
            terminatedCallback = newValue
            stateLock.unlock()
        }
    }

    var onApplyWorkspaceEdit: (@Sendable (LSPWorkspaceEdit, String?) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return applyWorkspaceEditCallback
        }
        set {
            stateLock.lock()
            applyWorkspaceEditCallback = newValue
            stateLock.unlock()
        }
    }

    init(
        serverID: String,
        executablePath: String,
        arguments: [String],
        workspaceRoot: URL
    ) throws {
        self.serverID = serverID
        self.workspaceRoot = workspaceRoot

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = arguments
        proc.currentDirectoryURL = workspaceRoot
        proc.environment = ToolchainEnvironment.augmentedEnvironment()

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        self.process = proc
        self.stdinHandle = inPipe.fileHandleForWriting
        self.stdoutHandle = outPipe.fileHandleForReading
        self.stderrHandle = errPipe.fileHandleForReading
        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        try proc.run()
        // Close parent copies of child pipe ends so EOF is delivered immediately if the server dies.
        try? inPipe.fileHandleForReading.close()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
        proc.terminationHandler = { [weak self] _ in
            self?.handleEOF()
        }
        startReading()
    }

    deinit {
        // Non-blocking cleanup using stateLock (never calls ioQueue.sync to prevent re-entrancy deadlock).
        shutdownNow()
    }

    private func startReading() {
        stdoutHandle.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                self?.handleEOF()
                return
            }
            guard let client = self else { return }
            client.readQueue.async { [weak client] in
                guard let client, !client.isClosed else { return }
                let payloads = client.framer.append(data)
                for payload in payloads {
                    client.handleIncomingPayload(payload)
                }
            }
        }
        stderrHandle.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let self else { return }
            self.stateLock.lock()
            let lines = self.stderrLineDecoder.append(data)
            for raw in lines {
                let scrubbed = LSPTextUtilities.sanitizeLogMessage(raw.trimmingCharacters(in: .whitespacesAndNewlines))
                guard !scrubbed.isEmpty else { continue }
                self.stderrRingBuffer.append(scrubbed)
                if self.stderrRingBuffer.count > 20 {
                    self.stderrRingBuffer.removeFirst(self.stderrRingBuffer.count - 20)
                }
            }
            self.stateLock.unlock()
        }
    }

    private var isClosed: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isClosedFlag
    }

    private func handleEOF() {
        stateLock.lock()
        guard !isClosedFlag else {
            stateLock.unlock()
            return
        }
        isClosedFlag = true
        if !process.isRunning {
            lastExitCodeValue = process.terminationStatus
        }
        let pending = pendingRequests
        pendingRequests.removeAll()
        cancelledRequestIDs.removeAll()
        let onTerm = terminatedCallback
        stateLock.unlock()

        for (_, cont) in pending {
            cont.resume(throwing: LSPClientError.processNotRunning)
        }
        onTerm?()
    }

    private func handleIncomingPayload(_ payload: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            return
        }

        if let rawID = obj["id"], !(rawID is NSNull) {
            if let method = obj["method"] as? String {
                let reply: [String: Any]
                if method == "workspace/configuration" {
                    let count = ((obj["params"] as? [String: Any])?["items"] as? [Any])?.count ?? 0
                    reply = ["jsonrpc": "2.0", "id": rawID, "result": Array(repeating: NSNull(), count: count)]
                } else if method == "workspace/applyEdit",
                          let params = obj["params"] as? [String: Any],
                          let edit = LSPPayloadParser.parseWorkspaceEdit(from: params["edit"]) {
                    let label = params["label"] as? String
                    let callback = onApplyWorkspaceEdit
                    callback?(edit, label)
                    // Acknowledge receipt without falsely claiming unverified cross-workspace writes succeeded.
                    reply = ["jsonrpc": "2.0", "id": rawID, "result": ["applied": false, "failureReason": "Workspace edit queued for validation"]]
                } else {
                    reply = ["jsonrpc": "2.0", "id": rawID, "result": NSNull()]
                }
                if let replyData = try? JSONSerialization.data(withJSONObject: reply) {
                    enqueueWrite(LSPMessageFramer.encode(replyData))
                }
                return
            }

            // Exclude true JSON booleans (CFBoolean) without filtering out NSNumber(0)/NSNumber(1) request IDs.
            if CFGetTypeID(rawID as AnyObject) != CFBooleanGetTypeID(), let id = rawID as? Int {
                stateLock.lock()
                let cont = pendingRequests.removeValue(forKey: id)
                cancelledRequestIDs.remove(id)
                stateLock.unlock()

                if let cont {
                    if let errorObj = obj["error"] as? [String: Any] {
                        let msg = (errorObj["message"] as? String) ?? "LSP error"
                        cont.resume(throwing: LSPClientError.serverError(msg))
                    } else {
                        cont.resume(returning: payload)
                    }
                }
            }
        } else if let method = obj["method"] as? String {
            if method == "textDocument/publishDiagnostics",
               let params = obj["params"] as? [String: Any],
               let parsed = LSPPayloadParser.parseDiagnostics(from: params) {
                let callback = onDiagnostics
                callback?(parsed.uri, parsed.diagnostics)
            }
        }
    }

    private func enqueueWrite(_ frame: Data) {
        writeQueue.async { [weak self] in
            self?.writeFrameOnWriteQueue(frame)
        }
    }

    private func writeFrameOnWriteQueue(_ frame: Data) {
        guard !isClosed else { return }
        do {
            try stdinHandle.write(contentsOf: frame)
        } catch {
            handleEOF()
        }
    }

    private func encodeMessage(_ dict: [String: Any]) -> Data? {
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
        return LSPMessageFramer.encode(data)
    }

    func sendNotification(method: String, params: [String: Any]) {
        let message: [String: Any] = [
            "jsonrpc": "2.0",
            "method": method,
            "params": params
        ]
        guard let frame = encodeMessage(message) else { return }
        enqueueWrite(frame)
    }

    private func failPendingRequest(id: Int, error: Error, sendCancelNotification: Bool, markPreCancelledIfMissing: Bool = false) {
        stateLock.lock()
        let pending = pendingRequests.removeValue(forKey: id)
        if pending == nil && markPreCancelledIfMissing && !isClosedFlag {
            cancelledRequestIDs.insert(id)
        }
        let shouldSendCancel = (pending != nil) && sendCancelNotification && !isClosedFlag && process.isRunning
        stateLock.unlock()

        guard let pending else { return }
        if shouldSendCancel {
            sendNotification(method: "$/cancelRequest", params: ["id": id])
        }
        pending.resume(throwing: error)
    }

    private func sendRequestPayload(
        method: String,
        params: [String: Any],
        timeoutSeconds: TimeInterval = 5.0
    ) async throws -> Data {
        guard process.isRunning, !isClosed else {
            throw LSPClientError.processNotRunning
        }

        let requestID = stateLock.withLock {
            let id = nextRequestID
            nextRequestID += 1
            return id
        }

        let message: [String: Any] = [
            "jsonrpc": "2.0",
            "id": requestID,
            "method": method,
            "params": params
        ]
        guard let frame = encodeMessage(message) else {
            throw LSPClientError.serverError("Failed to serialize LSP request")
        }

        let timeoutNanos = UInt64(max(0.05, timeoutSeconds) * 1_000_000_000)
        var timeoutTask: Task<Void, Never>?
        defer { timeoutTask?.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                stateLock.lock()
                if isClosedFlag || !process.isRunning {
                    cancelledRequestIDs.remove(requestID)
                    stateLock.unlock()
                    continuation.resume(throwing: LSPClientError.processNotRunning)
                    return
                }
                if cancelledRequestIDs.remove(requestID) != nil || Task.isCancelled {
                    stateLock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pendingRequests[requestID] = continuation
                stateLock.unlock()

                enqueueWrite(frame)

                timeoutTask = Task.detached(priority: .utility) { [weak self] in
                    try? await Task.sleep(nanoseconds: timeoutNanos)
                    guard !Task.isCancelled else { return }
                    self?.failPendingRequest(
                        id: requestID,
                        error: LSPClientError.timeout,
                        sendCancelNotification: true
                    )
                }
            }
        } onCancel: { [weak self] in
            self?.failPendingRequest(
                id: requestID,
                error: CancellationError(),
                sendCancelNotification: true,
                markPreCancelledIfMissing: true
            )
        }
    }

    private static func extractResult(from payload: Data) -> Any? {
        guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            return nil
        }
        return obj["result"]
    }

    static func buildInitializeParams(serverID: String, workspaceRoot: URL) -> [String: Any] {
        let rootURI = workspaceRoot.absoluteString
        var params: [String: Any] = [
            "processId": ProcessInfo.processInfo.processIdentifier,
            "rootUri": rootURI,
            "workspaceFolders": [
                ["uri": rootURI, "name": workspaceRoot.lastPathComponent]
            ],
            "capabilities": [
                "workspace": [
                    "applyEdit": true,
                    "workspaceEdit": [
                        "documentChanges": true
                    ]
                ],
                "textDocument": [
                    "synchronization": [
                        "didSave": true
                    ],
                    "completion": [
                        "completionItem": [
                            "snippetSupport": true,
                            "insertReplaceSupport": true,
                            "deprecatedSupport": true,
                            "documentationFormat": ["plaintext", "markdown"],
                            "resolveSupport": [
                                "properties": ["documentation", "detail", "additionalTextEdits"]
                            ]
                        ]
                    ],
                    "definition": [
                        "linkSupport": true
                    ],
                    "declaration": [
                        "linkSupport": true
                    ],
                    "typeDefinition": [
                        "linkSupport": true
                    ],
                    "implementation": [
                        "linkSupport": true
                    ],
                    "documentHighlight": [:],
                    "hover": [
                        "contentFormat": ["markdown", "plaintext"]
                    ],
                    "signatureHelp": [
                        "contextSupport": true,
                        "signatureInformation": [
                            "documentationFormat": ["markdown", "plaintext"],
                            "parameterInformation": ["labelOffsetSupport": true]
                        ]
                    ],
                    "references": [:],
                    "formatting": [:],
                    "rangeFormatting": [:],
                    "codeAction": [
                        "disabledSupport": true,
                        "resolveSupport": [
                            "properties": ["edit", "command"]
                        ],
                        "codeActionLiteralSupport": [
                            "codeActionKind": [
                                "valueSet": [
                                    "quickfix",
                                    "refactor",
                                    "refactor.extract",
                                    "refactor.inline",
                                    "refactor.rewrite",
                                    "source",
                                    "source.organizeImports",
                                    "source.fixAll"
                                ]
                            ]
                        ]
                    ],
                    "rename": [
                        "prepareSupport": true
                    ],
                    "documentSymbol": [
                        "hierarchicalDocumentSymbolSupport": true
                    ],
                    "semanticTokens": [
                        "requests": [
                            "range": true,
                            "full": false
                        ],
                        "tokenTypes": [
                            "namespace", "type", "class", "enum", "interface", "struct",
                            "typeParameter", "parameter", "variable", "property", "enumMember",
                            "event", "function", "method", "macro", "keyword", "modifier",
                            "comment", "string", "number", "regexp", "operator", "decorator"
                        ],
                        "tokenModifiers": [
                            "declaration", "definition", "readonly", "static", "deprecated", "async"
                        ],
                        "formats": ["relative"]
                    ],
                    "publishDiagnostics": [
                        "relatedInformation": true
                    ]
                ]
            ]
        ]

        if serverID == "sourcekit-lsp" {
            params["initializationOptions"] = [
                "backgroundIndexing": true,
                "backgroundPreparationMode": "build"
            ]
        }
        return params
    }

    func initialize() async throws {
        if isInitialized { return }
        let params = Self.buildInitializeParams(serverID: serverID, workspaceRoot: workspaceRoot)

        let initPayload = try await sendRequestPayload(method: "initialize", params: params, timeoutSeconds: 12.0)
        let initResult = Self.extractResult(from: initPayload)
        let negotiatedCaps = LSPPayloadParser.parseCapabilities(from: initResult)
        stateLock.withLock {
            capabilitiesValue = negotiatedCaps
            textDocumentSyncKindValue = negotiatedCaps.textDocumentSync
            semanticTokensLegendValue = negotiatedCaps.semanticTokensLegend
            supportsSemanticTokensRangeFlag = negotiatedCaps.supportsSemanticTokensRange
            isInitializedFlag = true
        }
        sendNotification(method: "initialized", params: [:])
    }

    func didOpen(url: URL, languageID: String, version: Int, text: String) {
        sendNotification(
            method: "textDocument/didOpen",
            params: [
                "textDocument": [
                    "uri": url.absoluteString,
                    "languageId": languageID,
                    "version": version,
                    "text": text
                ]
            ]
        )
    }

    func didChange(url: URL, version: Int, text: String) {
        sendNotification(
            method: "textDocument/didChange",
            params: [
                "textDocument": [
                    "uri": url.absoluteString,
                    "version": version
                ],
                "contentChanges": [
                    ["text": text]
                ]
            ]
        )
    }

    func didChangeIncremental(url: URL, version: Int, changes: [LSPContentChangeEvent]) {
        guard !changes.isEmpty else { return }
        let serialized = changes.map { LSPPayloadParser.serializeContentChange($0) }
        sendNotification(
            method: "textDocument/didChange",
            params: [
                "textDocument": [
                    "uri": url.absoluteString,
                    "version": version
                ],
                "contentChanges": serialized
            ]
        )
    }

    func didSave(url: URL, text: String) {
        sendNotification(
            method: "textDocument/didSave",
            params: [
                "textDocument": ["uri": url.absoluteString],
                "text": text
            ]
        )
    }

    func didClose(url: URL) {
        sendNotification(
            method: "textDocument/didClose",
            params: [
                "textDocument": ["uri": url.absoluteString]
            ]
        )
    }

    func completion(url: URL, line: Int, character: Int) async throws -> [LSPCompletionItem] {
        try await completionList(url: url, line: line, character: character, triggerCharacter: nil).items
    }

    func completionList(
        url: URL,
        line: Int,
        character: Int,
        triggerCharacter: String? = nil
    ) async throws -> LSPCompletionList {
        var context: [String: Any] = ["triggerKind": triggerCharacter != nil ? 2 : 1]
        if let triggerCharacter {
            context["triggerCharacter"] = triggerCharacter
        }
        let payload = try await sendRequestPayload(
            method: "textDocument/completion",
            params: [
                "textDocument": ["uri": url.absoluteString],
                "position": ["line": line, "character": character],
                "context": context
            ],
            timeoutSeconds: 6.0
        )
        return LSPPayloadParser.parseCompletionList(from: Self.extractResult(from: payload))
    }

    func completionResolve(item: LSPCompletionItem) async throws -> LSPCompletionItem? {
        guard capabilities.completionResolveProvider,
              let raw = item.rawPayload,
              let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            return nil
        }
        let payload = try await sendRequestPayload(
            method: "completionItem/resolve",
            params: obj,
            timeoutSeconds: 3.0
        )
        guard let resolvedDict = Self.extractResult(from: payload) as? [String: Any] else {
            return nil
        }
        return LSPPayloadParser.parseSingleCompletionItem(resolvedDict)
    }

    func definition(url: URL, line: Int, character: Int) async throws -> [LSPLocation] {
        try await navigate(kind: .definition, url: url, line: line, character: character)
    }

    func navigate(kind: LSPNavigationKind, url: URL, line: Int, character: Int) async throws -> [LSPLocation] {
        let method: String
        switch kind {
        case .definition: method = "textDocument/definition"
        case .declaration: method = "textDocument/declaration"
        case .typeDefinition: method = "textDocument/typeDefinition"
        case .implementation: method = "textDocument/implementation"
        }
        let payload = try await sendRequestPayload(
            method: method,
            params: [
                "textDocument": ["uri": url.absoluteString],
                "position": ["line": line, "character": character]
            ],
            timeoutSeconds: 4.0
        )
        return LSPPayloadParser.parseLocations(from: Self.extractResult(from: payload))
    }

    func documentHighlight(url: URL, line: Int, character: Int) async throws -> [LSPDocumentHighlight] {
        guard capabilities.documentHighlightProvider else { return [] }
        let payload = try await sendRequestPayload(
            method: "textDocument/documentHighlight",
            params: [
                "textDocument": ["uri": url.absoluteString],
                "position": ["line": line, "character": character]
            ],
            timeoutSeconds: 3.0
        )
        return LSPPayloadParser.parseDocumentHighlights(from: Self.extractResult(from: payload))
    }

    func hover(url: URL, line: Int, character: Int) async throws -> LSPHover? {
        let payload = try await sendRequestPayload(
            method: "textDocument/hover",
            params: [
                "textDocument": ["uri": url.absoluteString],
                "position": ["line": line, "character": character]
            ],
            timeoutSeconds: 3.5
        )
        return LSPPayloadParser.parseHover(from: Self.extractResult(from: payload))
    }

    func references(url: URL, line: Int, character: Int, includeDeclaration: Bool = true) async throws -> [LSPLocation] {
        let payload = try await sendRequestPayload(
            method: "textDocument/references",
            params: [
                "textDocument": ["uri": url.absoluteString],
                "position": ["line": line, "character": character],
                "context": ["includeDeclaration": includeDeclaration]
            ],
            timeoutSeconds: 6.0
        )
        return LSPPayloadParser.parseLocations(from: Self.extractResult(from: payload))
    }

    func formatting(url: URL, tabSize: Int = 4, insertSpaces: Bool = true) async throws -> [LSPTextEdit] {
        let payload = try await sendRequestPayload(
            method: "textDocument/formatting",
            params: [
                "textDocument": ["uri": url.absoluteString],
                "options": [
                    "tabSize": tabSize,
                    "insertSpaces": insertSpaces,
                    "trimTrailingWhitespace": true,
                    "insertFinalNewline": true
                ]
            ],
            timeoutSeconds: 8.0
        )
        return LSPPayloadParser.parseTextEdits(from: Self.extractResult(from: payload))
    }

    func rangeFormatting(url: URL, range: LSPRange, tabSize: Int = 4, insertSpaces: Bool = true) async throws -> [LSPTextEdit] {
        let payload = try await sendRequestPayload(
            method: "textDocument/rangeFormatting",
            params: [
                "textDocument": ["uri": url.absoluteString],
                "range": LSPPayloadParser.serializeRange(range),
                "options": [
                    "tabSize": tabSize,
                    "insertSpaces": insertSpaces,
                    "trimTrailingWhitespace": true,
                    "insertFinalNewline": true
                ]
            ],
            timeoutSeconds: 8.0
        )
        return LSPPayloadParser.parseTextEdits(from: Self.extractResult(from: payload))
    }

    func codeActionResolve(_ action: LSPCodeAction) async throws -> LSPCodeAction? {
        guard capabilities.codeActionResolveProvider,
              let raw = action.rawPayload,
              let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            return nil
        }
        let payload = try await sendRequestPayload(
            method: "codeAction/resolve",
            params: obj,
            timeoutSeconds: 4.0
        )
        return LSPPayloadParser.parseSingleCodeAction(from: Self.extractResult(from: payload))
    }

    func documentSymbols(url: URL) async throws -> [LSPDocumentSymbol] {
        let payload = try await sendRequestPayload(
            method: "textDocument/documentSymbol",
            params: [
                "textDocument": ["uri": url.absoluteString]
            ],
            timeoutSeconds: 5.0
        )
        return LSPPayloadParser.parseDocumentSymbols(from: Self.extractResult(from: payload))
    }

    func codeAction(url: URL, range: LSPRange, diagnostics: [LSPDiagnostic]) async throws -> [LSPCodeAction] {
        let payload = try await sendRequestPayload(
            method: "textDocument/codeAction",
            params: [
                "textDocument": ["uri": url.absoluteString],
                "range": LSPPayloadParser.serializeRange(range),
                "context": [
                    "diagnostics": diagnostics.map { LSPPayloadParser.serializeDiagnostic($0) }
                ]
            ],
            timeoutSeconds: 5.0
        )
        return LSPPayloadParser.parseCodeActions(from: Self.extractResult(from: payload))
    }

    func prepareRename(url: URL, line: Int, character: Int) async throws -> LSPPrepareRenameResult? {
        let payload = try await sendRequestPayload(
            method: "textDocument/prepareRename",
            params: [
                "textDocument": ["uri": url.absoluteString],
                "position": ["line": line, "character": character]
            ],
            timeoutSeconds: 4.0
        )
        return LSPPayloadParser.parsePrepareRename(from: Self.extractResult(from: payload))
    }

    func rename(url: URL, line: Int, character: Int, newName: String) async throws -> LSPWorkspaceEdit? {
        let payload = try await sendRequestPayload(
            method: "textDocument/rename",
            params: [
                "textDocument": ["uri": url.absoluteString],
                "position": ["line": line, "character": character],
                "newName": newName
            ],
            timeoutSeconds: 6.0
        )
        return LSPPayloadParser.parseWorkspaceEdit(from: Self.extractResult(from: payload))
    }

    func semanticTokensRange(url: URL, range: LSPRange) async throws -> [LSPSemanticToken] {
        let legend: LSPSemanticTokensLegend? = stateLock.withLock {
            supportsSemanticTokensRangeFlag ? semanticTokensLegendValue : nil
        }
        guard let legend else { return [] }
        let payload = try await sendRequestPayload(
            method: "textDocument/semanticTokens/range",
            params: [
                "textDocument": ["uri": url.absoluteString],
                "range": LSPPayloadParser.serializeRange(range)
            ],
            timeoutSeconds: 3.0
        )
        guard let resultDict = Self.extractResult(from: payload) as? [String: Any],
              let rawData = resultDict["data"] as? [Int] else {
            return []
        }
        return LSPPayloadParser.decodeSemanticTokens(data: rawData, legend: legend)
    }

    func signatureHelp(url: URL, line: Int, character: Int) async throws -> LSPSignatureHelp? {
        let payload = try await sendRequestPayload(
            method: "textDocument/signatureHelp",
            params: [
                "textDocument": ["uri": url.absoluteString],
                "position": ["line": line, "character": character]
            ],
            timeoutSeconds: 3.0
        )
        return LSPPayloadParser.parseSignatureHelp(from: Self.extractResult(from: payload))
    }

    func workspaceSymbols(query: String) async throws -> [LSPWorkspaceSymbol] {
        let payload = try await sendRequestPayload(
            method: "workspace/symbol",
            params: ["query": query],
            timeoutSeconds: 4.0
        )
        return LSPPayloadParser.parseWorkspaceSymbols(from: Self.extractResult(from: payload))
    }

    func shutdownNow() {
        stateLock.lock()
        guard !isClosedFlag else {
            stateLock.unlock()
            return
        }
        isClosedFlag = true
        isInitializedFlag = false
        let pending = pendingRequests
        pendingRequests.removeAll()
        cancelledRequestIDs.removeAll()
        diagnosticsCallback = nil
        terminatedCallback = nil
        applyWorkspaceEditCallback = nil
        stateLock.unlock()

        stdoutHandle.readabilityHandler = nil
        stderrHandle.readabilityHandler = nil
        process.terminationHandler = nil
        let handleToClose = stdinHandle
        let outToClose = stdoutHandle
        let errToClose = stderrHandle
        // Close handles outside writeQueue so a blocked stdin write cannot stall shutdownNow().
        DispatchQueue.global(qos: .utility).async {
            try? handleToClose.close()
            try? outToClose.close()
            try? errToClose.close()
        }

        for (_, cont) in pending {
            cont.resume(throwing: LSPClientError.processNotRunning)
        }
        if process.isRunning {
            ProcessRunner.terminateProcessTree(rootPID: process.processIdentifier)
        }
    }
}
