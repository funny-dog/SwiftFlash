import Foundation
import os

// MARK: - Sparse Line-Offset Checkpoint Streaming Reader for Oversized Files

struct SparseLineCheckpoint: Equatable, Sendable {
    /// 0-based line index.
    let lineIndex: Int
    /// Exact byte offset in the file where `lineIndex` begins.
    let byteOffset: UInt64
}

struct SparseFileIndexSnapshot: Equatable, Sendable {
    let fileSizeBytes: UInt64
    let checkpoints: [SparseLineCheckpoint]
    let totalLineCount: Int
    let indexedBytes: UInt64
    let isComplete: Bool

    var progress: Double {
        guard fileSizeBytes > 0 else { return 1.0 }
        return min(1.0, Double(indexedBytes) / Double(fileSizeBytes))
    }
}

final class SparseFileReader: @unchecked Sendable {
    static let lineCheckpointStride = 64
    static let byteCheckpointStride: UInt64 = 64 * 1024
    static let scanChunkSize = 256 * 1024
    static let defaultMaxLineBytes = 8 * 1024
    private static let maxCachedPages = 16
    private static let pageSizeLines = 64

    let url: URL
    let fileSizeBytes: UInt64

    private struct CacheEntry {
        let lines: [String]
        var lastUsed: UInt64
    }

    private struct State {
        var checkpoints: [SparseLineCheckpoint] = [SparseLineCheckpoint(lineIndex: 0, byteOffset: 0)]
        var totalLineCount: Int = 1
        var indexedBytes: UInt64 = 0
        var isComplete: Bool = false
        var pageCache: [Int: CacheEntry] = [:]
        var accessCounter: UInt64 = 0
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    init(url: URL, knownFileSize: UInt64? = nil) {
        self.url = url.standardized
        if let knownFileSize {
            self.fileSizeBytes = knownFileSize
        } else {
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            self.fileSizeBytes = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
        }
        if self.fileSizeBytes == 0 {
            lock.withLock { $0.isComplete = true; $0.totalLineCount = 0 }
        }
    }

    func snapshot() -> SparseFileIndexSnapshot {
        lock.withLock { state in
            SparseFileIndexSnapshot(
                fileSizeBytes: fileSizeBytes,
                checkpoints: state.checkpoints,
                totalLineCount: state.totalLineCount,
                indexedBytes: state.indexedBytes,
                isComplete: state.isComplete
            )
        }
    }

    /// Streams the file in chunks and populates sparse checkpoints every 64 lines or 64 KiB.
    /// Calls `onProgress` periodically so the UI can render immediately as the index grows.
    func buildIndex(
        isCancelled: @Sendable () -> Bool = { false },
        onProgress: (@Sendable (SparseFileIndexSnapshot) -> Void)? = nil
    ) throws {
        guard fileSizeBytes > 0 else {
            onProgress?(snapshot())
            return
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var checkpoints: [SparseLineCheckpoint] = [SparseLineCheckpoint(lineIndex: 0, byteOffset: 0)]
        var currentOffset: UInt64 = 0
        var lastCheckpointOffset: UInt64 = 0
        var lastCheckpointLine = 0
        var lineIndex = 0
        var lastByteWasNewline = true
        var lastReportedBytes: UInt64 = 0

        while !isCancelled() {
            let data = try handle.read(upToCount: Self.scanChunkSize) ?? Data()
            if data.isEmpty { break }

            data.withUnsafeBytes { raw in
                guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                let count = raw.count
                for i in 0..<count {
                    let b = ptr[i]
                    if b == 0x0A { // '\n'
                        lineIndex += 1
                        let nextOffset = currentOffset + UInt64(i) + 1
                        if nextOffset < fileSizeBytes {
                            let linesSince = lineIndex - lastCheckpointLine
                            let bytesSince = nextOffset - lastCheckpointOffset
                            if linesSince >= Self.lineCheckpointStride || bytesSince >= Self.byteCheckpointStride {
                                checkpoints.append(SparseLineCheckpoint(lineIndex: lineIndex, byteOffset: nextOffset))
                                lastCheckpointLine = lineIndex
                                lastCheckpointOffset = nextOffset
                            }
                        }
                        lastByteWasNewline = true
                    } else {
                        lastByteWasNewline = false
                    }
                }
            }

            currentOffset += UInt64(data.count)
            let totalLines = lastByteWasNewline ? max(1, lineIndex) : (lineIndex + 1)
            if currentOffset - lastReportedBytes >= (1024 * 1024) || currentOffset >= fileSizeBytes {
                let checkpointsSnap = checkpoints
                let offsetSnap = currentOffset
                let isDone = offsetSnap >= fileSizeBytes
                let snap = lock.withLock { state -> SparseFileIndexSnapshot in
                    state.checkpoints = checkpointsSnap
                    state.totalLineCount = totalLines
                    state.indexedBytes = offsetSnap
                    state.isComplete = isDone
                    return SparseFileIndexSnapshot(
                        fileSizeBytes: fileSizeBytes,
                        checkpoints: checkpointsSnap,
                        totalLineCount: totalLines,
                        indexedBytes: offsetSnap,
                        isComplete: isDone
                    )
                }
                lastReportedBytes = currentOffset
                onProgress?(snap)
            }
        }

        if !isCancelled() {
            let finalLines = lastByteWasNewline ? max(1, lineIndex) : (lineIndex + 1)
            let checkpointsSnap = checkpoints
            let offsetSnap = currentOffset
            let snap = lock.withLock { state -> SparseFileIndexSnapshot in
                state.checkpoints = checkpointsSnap
                state.totalLineCount = finalLines
                state.indexedBytes = offsetSnap
                state.isComplete = true
                return SparseFileIndexSnapshot(
                    fileSizeBytes: fileSizeBytes,
                    checkpoints: checkpointsSnap,
                    totalLineCount: finalLines,
                    indexedBytes: offsetSnap,
                    isComplete: true
                )
            }
            onProgress?(snap)
        }
    }

    /// Returns the nearest sparse checkpoint whose `lineIndex <= targetLine`.
    static func nearestCheckpoint(forLine targetLine: Int, in checkpoints: [SparseLineCheckpoint]) -> SparseLineCheckpoint {
        guard !checkpoints.isEmpty else { return SparseLineCheckpoint(lineIndex: 0, byteOffset: 0) }
        var lo = 0
        var hi = checkpoints.count - 1
        var best = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            if checkpoints[mid].lineIndex <= targetLine {
                best = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return checkpoints[best]
    }

    /// Fetches a single 0-based line using the page cache + sparse checkpoint seek.
    func readLine(at index: Int, maxLineBytes: Int = defaultMaxLineBytes) -> String {
        guard index >= 0 else { return "" }
        if maxLineBytes != Self.defaultMaxLineBytes {
            return readLines(range: index..<(index + 1), maxLineBytes: maxLineBytes).first ?? ""
        }
        let pageIdx = index / Self.pageSizeLines
        let localIdx = index % Self.pageSizeLines
        let pageLines = readPage(pageIdx, maxLineBytes: maxLineBytes)
        return localIdx < pageLines.count ? pageLines[localIdx] : ""
    }

    /// Reads a contiguous range of 0-based lines directly by seeking to the nearest sparse checkpoint.
    func readLines(range: Range<Int>, maxLineBytes: Int = defaultMaxLineBytes) -> [String] {
        guard range.lowerBound < range.upperBound, range.lowerBound >= 0 else { return [] }
        let snap = snapshot()
        let startLine = range.lowerBound
        let neededCount = range.count
        let anchor = Self.nearestCheckpoint(forLine: startLine, in: snap.checkpoints)

        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: anchor.byteOffset)
        } catch {
            return []
        }

        var results: [String] = []
        results.reserveCapacity(neededCount)
        var currentLine = anchor.lineIndex
        var lineBuffer = Data()
        lineBuffer.reserveCapacity(512)
        var truncatedCurrentLine = false
        let readChunk = 64 * 1024

        func emitLine() {
            if currentLine >= startLine {
                var slice = lineBuffer
                if slice.last == 0x0D { slice.removeLast() }
                var text = String(decoding: slice, as: UTF8.self)
                if truncatedCurrentLine {
                    text.append(" …")
                }
                results.append(text)
            }
            currentLine += 1
            lineBuffer.removeAll(keepingCapacity: true)
            truncatedCurrentLine = false
        }

        while results.count < neededCount {
            let chunk = (try? handle.read(upToCount: readChunk)) ?? Data()
            if chunk.isEmpty {
                if !lineBuffer.isEmpty || (currentLine >= startLine && results.count < neededCount) {
                    emitLine()
                }
                break
            }
            for byte in chunk {
                if byte == 0x0A {
                    emitLine()
                    if results.count >= neededCount { break }
                } else if currentLine >= startLine {
                    if lineBuffer.count < maxLineBytes {
                        lineBuffer.append(byte)
                    } else {
                        truncatedCurrentLine = true
                    }
                }
            }
        }
        return results
    }

    private func readPage(_ pageIndex: Int, maxLineBytes: Int) -> [String] {
        if let cached = lock.withLock({ state -> [String]? in
            guard var entry = state.pageCache[pageIndex] else { return nil }
            state.accessCounter &+= 1
            entry.lastUsed = state.accessCounter
            state.pageCache[pageIndex] = entry
            return entry.lines
        }) {
            return cached
        }

        let start = pageIndex * Self.pageSizeLines
        let lines = readLines(range: start..<(start + Self.pageSizeLines), maxLineBytes: maxLineBytes)
        lock.withLock { state in
            state.accessCounter &+= 1
            if state.pageCache.count >= Self.maxCachedPages,
               let victim = state.pageCache.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
                state.pageCache.removeValue(forKey: victim)
            }
            state.pageCache[pageIndex] = CacheEntry(lines: lines, lastUsed: state.accessCounter)
        }
        return lines
    }
}
