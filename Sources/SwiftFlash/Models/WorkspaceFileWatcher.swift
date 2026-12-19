import CoreServices
import Foundation

// MARK: - FSEvents Workspace File Watcher

struct WorkspaceFileChangeBatch: Equatable, Sendable {
    var structureChanged: Bool = false
    var gitChanged: Bool = false
    var modifiedFilePaths: Set<String> = []

    var isEmpty: Bool {
        !structureChanged && !gitChanged && modifiedFilePaths.isEmpty
    }
}

final class WorkspaceFileWatcher: @unchecked Sendable {
    private final class CallbackBox {
        weak var watcher: WorkspaceFileWatcher?
        init(_ watcher: WorkspaceFileWatcher) {
            self.watcher = watcher
        }
    }

    private let queue = DispatchQueue(label: "dev.swiftflash.fsevents", qos: .utility)
    private let lock = NSLock()
    private var streamRef: FSEventStreamRef?
    private var watchedRootPath: String = ""
    private var watchedGitDirs: [String] = []
    private var pendingBatch = WorkspaceFileChangeBatch()
    private var debounceWorkItem: DispatchWorkItem?
    private var firstPendingEventTime: CFAbsoluteTime?
    private let debounceInterval: TimeInterval
    private let maxDebounceInterval: TimeInterval = 1.5
    private let onBatch: @Sendable (WorkspaceFileChangeBatch) -> Void

    init(
        debounceInterval: TimeInterval = 0.25,
        onBatch: @escaping @Sendable (WorkspaceFileChangeBatch) -> Void
    ) {
        self.debounceInterval = max(0.05, debounceInterval)
        self.onBatch = onBatch
    }

    deinit {
        stop()
    }

    func start(watching rootURL: URL) {
        stop()

        let resolvedPath = rootURL.resolvingSymlinksInPath().standardized.path
        guard FileManager.default.fileExists(atPath: resolvedPath) else { return }
        let extraGitDirs = Self.resolveGitWatchDirectories(for: URL(fileURLWithPath: resolvedPath))

        lock.lock()
        watchedRootPath = resolvedPath
        watchedGitDirs = extraGitDirs
        pendingBatch = WorkspaceFileChangeBatch()
        firstPendingEventTime = nil
        lock.unlock()

        let box = CallbackBox(self)
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passRetained(box).toOpaque(),
            retain: { ptr in
                guard let ptr else { return nil }
                _ = Unmanaged<CallbackBox>.fromOpaque(ptr).retain()
                return ptr
            },
            release: { ptr in
                guard let ptr else { return }
                Unmanaged<CallbackBox>.fromOpaque(ptr).release()
            },
            copyDescription: nil
        )

        var watchList = [resolvedPath]
        for dir in extraGitDirs where !watchList.contains(dir) {
            watchList.append(dir)
        }
        let pathsToWatch = watchList as CFArray
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
        )

        let createdStream = FSEventStreamCreate(
            kCFAllocatorDefault,
            Self.eventCallback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.12,
            flags
        )
        // Balance the initial passRetained above; the stream retains `box` via context.retain if created.
        Unmanaged.passUnretained(box).release()
        guard let stream = createdStream else {
            return
        }

        lock.lock()
        streamRef = stream
        lock.unlock()

        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
    }

    func stop() {
        lock.lock()
        let stream = streamRef
        streamRef = nil
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        firstPendingEventTime = nil
        watchedGitDirs = []
        pendingBatch = WorkspaceFileChangeBatch()
        lock.unlock()

        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    /// Resolves external `gitdir` and `commondir` directories for linked Git worktrees
    /// where `.git` is a file containing `gitdir: <path>`.
    static func resolveGitWatchDirectories(for rootURL: URL) -> [String] {
        let fm = FileManager.default
        let dotGitURL = rootURL.appendingPathComponent(".git")
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dotGitURL.path, isDirectory: &isDir), !isDir.boolValue else {
            return []
        }
        guard let content = try? String(contentsOf: dotGitURL, encoding: .utf8) else { return [] }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("gitdir:") else { return [] }
        let rawGitDir = trimmed.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawGitDir.isEmpty else { return [] }

        let gitDirURL: URL = rawGitDir.hasPrefix("/")
            ? URL(fileURLWithPath: rawGitDir).resolvingSymlinksInPath().standardized
            : rootURL.appendingPathComponent(rawGitDir).resolvingSymlinksInPath().standardized

        var dirs: [String] = []
        if fm.fileExists(atPath: gitDirURL.path) {
            dirs.append(gitDirURL.path)
        }

        let commonDirFile = gitDirURL.appendingPathComponent("commondir")
        if let rawCommon = try? String(contentsOf: commonDirFile, encoding: .utf8) {
            let trimmedCommon = rawCommon.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedCommon.isEmpty {
                let commonURL: URL = trimmedCommon.hasPrefix("/")
                    ? URL(fileURLWithPath: trimmedCommon).resolvingSymlinksInPath().standardized
                    : gitDirURL.appendingPathComponent(trimmedCommon).resolvingSymlinksInPath().standardized
                if fm.fileExists(atPath: commonURL.path), !dirs.contains(commonURL.path) {
                    dirs.append(commonURL.path)
                }
            }
        }
        return dirs
    }

    /// Pure classifier exposed for deterministic unit testing.
    static func classifyEvent(
        path: String,
        flags: FSEventStreamEventFlags,
        rootPath: String,
        externalGitDirs: [String] = []
    ) -> (structure: Bool, git: Bool, modifiedFilePath: String?) {
        let stdPath = URL(fileURLWithPath: path).standardized.path

        // Check events inside external worktree gitdir / commondir first.
        for gitDir in externalGitDirs {
            if stdPath == gitDir || stdPath.hasPrefix(gitDir + "/") {
                let rel = stdPath == gitDir ? "" : String(stdPath.dropFirst(gitDir.count + 1))
                if rel.isEmpty
                    || rel == "HEAD" || rel.hasPrefix("HEAD")
                    || rel == "index" || rel.hasPrefix("index")
                    || rel.hasPrefix("refs")
                    || rel.hasPrefix("MERGE_HEAD")
                    || rel.hasPrefix("packed-refs") {
                    return (false, true, nil)
                }
                return (false, false, nil)
            }
        }
        let relative: String
        if stdPath == rootPath {
            relative = ""
        } else if stdPath.hasPrefix(rootPath + "/") {
            relative = String(stdPath.dropFirst(rootPath.count + 1))
        } else {
            relative = stdPath
        }

        let components = relative.split(separator: "/").map(String.init)
        if components.contains(".git") {
            // Only care about meaningful git metadata changes, not noisy pack/object writes.
            if relative == ".git"
                || relative.hasPrefix(".git/HEAD")
                || relative.hasPrefix(".git/index")
                || relative.hasPrefix(".git/refs")
                || relative.hasPrefix(".git/MERGE_HEAD")
                || relative.hasPrefix(".git/packed-refs") {
                return (false, true, nil)
            }
            return (false, false, nil)
        }

        for segment in components {
            if FileItem.ignoredNames.contains(segment) {
                return (false, false, nil)
            }
        }

        let rescanFlag = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs
                | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped
                | kFSEventStreamEventFlagRootChanged
        )
        if (flags & rescanFlag) != 0 {
            return (true, true, nil)
        }

        let structureFlags = FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemCreated
                | kFSEventStreamEventFlagItemRemoved
                | kFSEventStreamEventFlagItemRenamed
        )
        let isStructure = (flags & structureFlags) != 0
        let isFile = (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile)) != 0
        let isModified = (flags & FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemModified
                | kFSEventStreamEventFlagItemInodeMetaMod
                | kFSEventStreamEventFlagItemCreated
                | kFSEventStreamEventFlagItemRenamed
        )) != 0

        if isFile && isModified {
            return (isStructure, true, stdPath)
        }
        return (isStructure, isStructure, nil)
    }

    private func handleRawEvents(paths: [String], flags: [FSEventStreamEventFlags]) {
        lock.lock()
        let rootPath = watchedRootPath
        let gitDirs = watchedGitDirs
        var didUpdate = false

        for idx in 0..<min(paths.count, flags.count) {
            let classified = Self.classifyEvent(
                path: paths[idx],
                flags: flags[idx],
                rootPath: rootPath,
                externalGitDirs: gitDirs
            )
            if classified.structure {
                pendingBatch.structureChanged = true
                didUpdate = true
            }
            if classified.git {
                pendingBatch.gitChanged = true
                didUpdate = true
            }
            if let filePath = classified.modifiedFilePath {
                pendingBatch.modifiedFilePaths.insert(filePath)
                didUpdate = true
            }
        }

        guard didUpdate else {
            lock.unlock()
            return
        }

        let now = CFAbsoluteTimeGetCurrent()
        if firstPendingEventTime == nil {
            firstPendingEventTime = now
        }
        let elapsed = now - (firstPendingEventTime ?? now)
        if elapsed >= maxDebounceInterval {
            debounceWorkItem?.cancel()
            debounceWorkItem = nil
            lock.unlock()
            flushPendingBatch()
            return
        }

        debounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.flushPendingBatch()
        }
        debounceWorkItem = work
        let delay = min(debounceInterval, max(0.01, maxDebounceInterval - elapsed))
        lock.unlock()

        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func flushPendingBatch() {
        lock.lock()
        let batch = pendingBatch
        pendingBatch = WorkspaceFileChangeBatch()
        debounceWorkItem = nil
        firstPendingEventTime = nil
        lock.unlock()

        guard !batch.isEmpty else { return }
        onBatch(batch)
    }

    private static let eventCallback: FSEventStreamCallback = { _, clientCallBackInfo, numEvents, eventPaths, eventFlags, _ in
        guard let info = clientCallBackInfo, numEvents > 0 else { return }
        let box = Unmanaged<CallbackBox>.fromOpaque(info).takeUnretainedValue()
        guard let watcher = box.watcher else { return }
        guard let cfArray = unsafeBitCast(eventPaths, to: CFArray?.self) else { return }

        var paths: [String] = []
        paths.reserveCapacity(numEvents)
        var flags: [FSEventStreamEventFlags] = []
        flags.reserveCapacity(numEvents)

        for i in 0..<numEvents {
            if let rawPtr = CFArrayGetValueAtIndex(cfArray, i) {
                let cfStr = unsafeBitCast(rawPtr, to: CFString.self)
                paths.append(cfStr as String)
                flags.append(eventFlags[i])
            }
        }
        watcher.handleRawEvents(paths: paths, flags: flags)
    }
}
