import Foundation

// MARK: - HTTPS-Only Redirect Delegate

final class HTTPSOnlyRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if request.url?.scheme?.lowercased() == "https" {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }
}

// MARK: - Shared ZIP Archive Pre-Extraction Validator

enum ZipArchiveValidationError: LocalizedError, Equatable, Sendable {
    case unsafeArchive(String)

    var errorDescription: String? {
        switch self {
        case .unsafeArchive(let reason):
            return reason
        }
    }
}

enum ZipArchiveValidator {
    /// Inspects archive entries using Python's stdlib `zipfile` before extraction to reject
    /// path traversal, excessive file counts, zip bombs, and (optionally) symlink entries.
    nonisolated static func validate(
        zipURL: URL,
        maxFiles: Int,
        maxBytes: Int64,
        disallowSymlinks: Bool,
        timeoutSeconds: TimeInterval
    ) throws {
        let script = """
        import sys, zipfile
        path, max_files, max_bytes, disallow_symlinks = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4] == "1"
        with zipfile.ZipFile(path) as zf:
            infos = zf.infolist()
            if len(infos) > max_files:
                print("Too many archive entries", file=sys.stderr)
                sys.exit(2)
            total = 0
            for info in infos:
                name = info.filename
                if name.startswith("/") or "\\\\" in name or ".." in name.split("/"):
                    print(f"Unsafe entry path: {name}", file=sys.stderr)
                    sys.exit(3)
                if disallow_symlinks:
                    mode = (info.external_attr >> 16) & 0o170000
                    if mode == 0o120000:
                        print(f"Symlink entry disallowed: {name}", file=sys.stderr)
                        sys.exit(4)
                total += info.file_size
                if total > max_bytes:
                    print("Archive uncompressed size exceeds limit", file=sys.stderr)
                    sys.exit(5)
        """
        let res = ProcessRunner.run(
            executablePath: "/usr/bin/python3",
            arguments: [
                "-c", script,
                zipURL.path,
                "\(maxFiles)",
                "\(maxBytes)",
                disallowSymlinks ? "1" : "0"
            ],
            timeoutSeconds: timeoutSeconds
        )
        guard res.exitCode == 0 else {
            let reason = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ZipArchiveValidationError.unsafeArchive(reason.isEmpty ? "Archive validation failed" : reason)
        }
    }
}
