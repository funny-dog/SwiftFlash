import Foundation

/// Pure UTF-16 / Unicode-boundary-safe diff helper for syncing external buffer changes
/// into an active editor without splitting surrogate pairs, grapheme/combining clusters,
/// ZWJ sequences, or CRLF line breaks.
enum ExternalBufferSyncDiff {
    struct Patch: Equatable, Sendable {
        /// UTF-16 range in the old text to replace.
        let replaceRange: NSRange
        /// Valid Swift string to insert in place of `replaceRange`.
        let replacement: String
        /// True when the patch replaces the entire old document.
        let isFullDocumentFallback: Bool
    }

    static func compute(from oldText: String, to newText: String) -> Patch? {
        guard !DocumentPolicy.identical(oldText, newText) else { return nil }

        let oldNS = oldText as NSString
        let newNS = newText as NSString
        let oldLen = oldNS.length
        let newLen = newNS.length
        let minLen = min(oldLen, newLen)

        var prefix = 0
        while prefix < minLen && oldNS.character(at: prefix) == newNS.character(at: prefix) {
            prefix += 1
        }

        var suffix = 0
        while suffix < (minLen - prefix)
            && oldNS.character(at: oldLen - 1 - suffix) == newNS.character(at: newLen - 1 - suffix) {
            suffix += 1
        }

        // Expand prefix backwards until it sits on a safe Unicode boundary in both strings.
        while prefix > 0 {
            let oldSafe = isSafeBoundary(prefix, in: oldNS)
            let newSafe = isSafeBoundary(prefix, in: newNS)
            if oldSafe && newSafe { break }
            var nextPrefix = prefix
            if !oldSafe {
                nextPrefix = min(nextPrefix, safeBoundaryAtOrBefore(prefix, in: oldNS))
            }
            if !newSafe {
                nextPrefix = min(nextPrefix, safeBoundaryAtOrBefore(prefix, in: newNS))
            }
            if nextPrefix >= prefix {
                nextPrefix = prefix - 1
            }
            prefix = max(0, nextPrefix)
        }

        // Shrink suffix (advancing oldEnd & newEnd) until both end offsets are safe boundaries.
        while suffix > 0 {
            let oldEnd = oldLen - suffix
            let newEnd = newLen - suffix
            let oldSafe = isSafeBoundary(oldEnd, in: oldNS)
            let newSafe = isSafeBoundary(newEnd, in: newNS)
            if oldSafe && newSafe { break }
            var nextSuffix = suffix
            if !oldSafe {
                let nextOldEnd = safeBoundaryAtOrAfter(oldEnd, in: oldNS)
                nextSuffix = min(nextSuffix, oldLen - nextOldEnd)
            }
            if !newSafe {
                let nextNewEnd = safeBoundaryAtOrAfter(newEnd, in: newNS)
                nextSuffix = min(nextSuffix, newLen - nextNewEnd)
            }
            if nextSuffix >= suffix {
                nextSuffix = suffix - 1
            }
            suffix = max(0, nextSuffix)
        }

        let oldEnd = oldLen - suffix
        let newEnd = newLen - suffix
        guard prefix <= oldEnd, prefix <= newEnd else {
            return fullFallback(oldLen: oldLen, newText: newText)
        }

        let replaceRange = NSRange(location: prefix, length: oldEnd - prefix)
        let insertRange = NSRange(location: prefix, length: newEnd - prefix)

        guard replaceRange.length > 0 || insertRange.length > 0,
              isSafeBoundary(replaceRange.location, in: oldNS),
              isSafeBoundary(NSMaxRange(replaceRange), in: oldNS),
              isSafeBoundary(insertRange.location, in: newNS),
              isSafeBoundary(NSMaxRange(insertRange), in: newNS),
              let replacement = safeSubstring(of: newNS, utf16Range: insertRange) else {
            return fullFallback(oldLen: oldLen, newText: newText)
        }

        let isFull = (replaceRange.location == 0 && replaceRange.length == oldLen)
        return Patch(replaceRange: replaceRange, replacement: replacement, isFullDocumentFallback: isFull)
    }

    /// Clamps and snaps an existing UTF-16 selection range onto safe Unicode boundaries in `text`.
    static func safeSelectionRange(_ selection: NSRange, in text: String) -> NSRange {
        let ns = text as NSString
        let len = ns.length
        let clampedStart = max(0, min(selection.location, len))
        let clampedEnd = max(clampedStart, min(selection.location + selection.length, len))
        let safeStart = safeBoundaryAtOrBefore(clampedStart, in: ns)
        if clampedEnd == clampedStart {
            return NSRange(location: safeStart, length: 0)
        }
        let safeEnd = safeBoundaryAtOrAfter(clampedEnd, in: ns)
        return NSRange(location: safeStart, length: max(0, safeEnd - safeStart))
    }

    static func isSafeBoundary(_ offset: Int, in ns: NSString) -> Bool {
        let len = ns.length
        if offset == 0 || offset == len { return true }
        guard offset > 0 && offset < len else { return false }

        let prev = ns.character(at: offset - 1)
        let curr = ns.character(at: offset)

        // Never split UTF-16 surrogate pairs (or adjacent unpaired surrogate units).
        if isHighSurrogate(prev) || isLowSurrogate(curr) {
            return false
        }
        // Never split CRLF (\r\n).
        if prev == 0x000D && curr == 0x000A {
            return false
        }
        // Never split across Zero-Width Joiner (U+200D) or Variation Selectors (U+FE00..U+FE0F).
        if prev == 0x200D || curr == 0x200D || (0xFE00...0xFE0F).contains(curr) {
            return false
        }
        // Never split an extended grapheme cluster / composed character sequence.
        let currCluster = ns.rangeOfComposedCharacterSequence(at: offset)
        if currCluster.location != offset {
            return false
        }
        let prevCluster = ns.rangeOfComposedCharacterSequence(at: offset - 1)
        if NSMaxRange(prevCluster) != offset {
            return false
        }
        return true
    }

    static func safeBoundaryAtOrBefore(_ offset: Int, in ns: NSString) -> Int {
        let len = ns.length
        var pos = max(0, min(offset, len))
        while pos > 0 && !isSafeBoundary(pos, in: ns) {
            let cluster = ns.rangeOfComposedCharacterSequence(at: pos - 1)
            if cluster.location < pos {
                pos = cluster.location
            } else {
                pos -= 1
            }
        }
        return pos
    }

    static func safeBoundaryAtOrAfter(_ offset: Int, in ns: NSString) -> Int {
        let len = ns.length
        var pos = max(0, min(offset, len))
        while pos < len && !isSafeBoundary(pos, in: ns) {
            let cluster = ns.rangeOfComposedCharacterSequence(at: pos)
            let clusterEnd = NSMaxRange(cluster)
            if clusterEnd > pos {
                pos = min(len, clusterEnd)
            } else {
                pos += 1
            }
        }
        return pos
    }

    private static func safeSubstring(of ns: NSString, utf16Range: NSRange) -> String? {
        guard utf16Range.location >= 0, NSMaxRange(utf16Range) <= ns.length else { return nil }
        if utf16Range.length == 0 { return "" }
        if isLowSurrogate(ns.character(at: utf16Range.location)) { return nil }
        if isHighSurrogate(ns.character(at: NSMaxRange(utf16Range) - 1)) { return nil }
        let slice = ns.substring(with: utf16Range)
        guard (slice as NSString).length == utf16Range.length else { return nil }
        return slice
    }

    private static func fullFallback(oldLen: Int, newText: String) -> Patch {
        Patch(
            replaceRange: NSRange(location: 0, length: oldLen),
            replacement: newText,
            isFullDocumentFallback: true
        )
    }

    private static func isHighSurrogate(_ unit: unichar) -> Bool {
        (0xD800...0xDBFF).contains(unit)
    }

    private static func isLowSurrogate(_ unit: unichar) -> Bool {
        (0xDC00...0xDFFF).contains(unit)
    }
}
