import Foundation

enum DocumentPolicy {
    // Swift String equality folds canonically equivalent Unicode. A file editor
    // must preserve even edits that only change the scalar representation.
    static func identical(_ a: String, _ b: String) -> Bool {
        guard a.utf8.count == b.utf8.count else { return false }
        if a.isEmpty { return true }
        let same = a.utf8.withContiguousStorageIfAvailable { left in
            b.utf8.withContiguousStorageIfAvailable { right in
                left.baseAddress == right.baseAddress || memcmp(left.baseAddress!, right.baseAddress!, left.count) == 0
            }
        }
        return same.flatMap { $0 } ?? a.utf8.elementsEqual(b.utf8)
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
