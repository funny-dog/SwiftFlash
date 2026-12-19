import Foundation

enum DocumentPolicy {
    // Swift String equality folds canonically equivalent Unicode. A file editor
    // must preserve even edits that only change the scalar representation.
    static func identical(_ a: String, _ b: String) -> Bool {
        a.utf8.count == b.utf8.count && a.utf8.elementsEqual(b.utf8)
    }

    static let byteLimit = 5 * 1024 * 1024
    static let lineLimit = 100_000
    static let longLine = 64 * 1024

    static func requiresReducedMode(_ text: String) -> Bool {
        let size = text.utf8.count
        if size > byteLimit { return true }
        guard size >= longLine else { return false }
        var breaks = 0, width = 0
        var cr = false
        for byte in text.utf8 {
            if byte == 10 || byte == 13 {
                if byte != 10 || !cr { breaks += 1 }
                if breaks >= lineLimit { return true }
                width = 0
            } else {
                width += 1
                if width >= longLine { return true }
            }
            cr = byte == 13
        }
        return false
    }
}
