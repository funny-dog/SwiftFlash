import Foundation
import XCTest
@testable import SwiftFlash

final class LightweightNavigationTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDownWithError() throws {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
    }

    private func makeWorkspace(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftFlashNavTest-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let canonical = dir.resolvingSymlinksInPath().standardized
        tempDirs.append(canonical)
        return canonical
    }

    @discardableResult
    private func write(_ relPath: String, content: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
        return url
    }

    func testIdentifierAtExtractsFullWordAndSkipsKeywords() {
        let code = "func computeValue(total: Int) -> Int { return total }"
        XCTAssertEqual(LightweightNavigationService.identifierAt(line: 0, character: 9, in: code, language: .swift), "computeValue")
        XCTAssertEqual(LightweightNavigationService.identifierAt(line: 0, character: 18, in: code, language: .swift), "total")
        XCTAssertNil(LightweightNavigationService.identifierAt(line: 0, character: 1, in: code, language: .swift)) // "func" keyword
        XCTAssertNil(LightweightNavigationService.identifierAt(line: 0, character: 41, in: code, language: .swift)) // "return" keyword
    }

    func testSwiftLocalVariableIsolationAndCrossFileDefinition() throws {
        let root = try makeWorkspace("swift")
        let defs = try write("Sources/Models.swift", content: """
        struct TokenCache {
            func lookup(_ key: String) -> Int {
                let count = key.count
                return count + 1
            }
        }
        """, in: root)
        let other = try write("Sources/Worker.swift", content: """
        func runWorker(cache: TokenCache) {
            let count = 99
            let value = cache.lookup("abc")
            print(count + value)
        }
        // TokenCache mentioned in comment should be ignored
        let label = "TokenCache inside string"
        """, in: root)

        let workerContent = try String(contentsOf: other, encoding: .utf8)
        // Local variable `count` at line 3 (0-based) must stay strictly inside `runWorker`.
        let localDefs = LightweightNavigationService.findDefinitions(
            symbol: "count",
            inFileURL: other,
            content: workerContent,
            cursorLine: 3,
            language: .swift,
            workspaceRoot: root
        )
        XCTAssertEqual(localDefs.count, 1)
        XCTAssertTrue(localDefs[0].isLocalScope)
        XCTAssertEqual(localDefs[0].fileURL.standardized, other.standardized)
        XCTAssertEqual(localDefs[0].line, 2)

        let localRefs = LightweightNavigationService.findReferences(
            symbol: "count",
            inFileURL: other,
            content: workerContent,
            cursorLine: 3,
            language: .swift,
            workspaceRoot: root
        )
        XCTAssertEqual(localRefs.count, 2)
        XCTAssertTrue(localRefs.allSatisfy { $0.fileURL.standardized == other.standardized && $0.isLocalScope })

        // Cross-file type `TokenCache` resolves definition in Models.swift.
        let crossDefs = LightweightNavigationService.findDefinitions(
            symbol: "TokenCache",
            inFileURL: other,
            content: workerContent,
            cursorLine: 0,
            language: .swift,
            workspaceRoot: root
        )
        XCTAssertEqual(crossDefs.first?.fileURL.standardized, defs.standardized)
        XCTAssertEqual(crossDefs.first?.line, 1)
        XCTAssertTrue(crossDefs.first?.isDefinition == true)

        // Cross-file usages skip comment & string matches.
        let crossRefs = LightweightNavigationService.findReferences(
            symbol: "TokenCache",
            inFileURL: other,
            content: workerContent,
            cursorLine: 0,
            language: .swift,
            workspaceRoot: root
        )
        XCTAssertEqual(crossRefs.count, 2)
        XCTAssertEqual(crossRefs.first?.fileURL.standardized, defs.standardized)
    }

    func testRustLocalAndCrossFileNavigation() throws {
        let root = try makeWorkspace("rust")
        let lib = try write("src/lib.rs", content: """
        pub fn compute_hash(seed: u64) -> u64 {
            let acc = seed ^ 42;
            acc
        }
        """, in: root)
        let main = try write("src/main.rs", content: """
        fn run() {
            let acc = 10;
            let h = compute_hash(acc);
            println!("{}", h);
        }
        """, in: root)

        let mainText = try String(contentsOf: main, encoding: .utf8)
        let localRefs = LightweightNavigationService.findReferences(
            symbol: "acc",
            inFileURL: main,
            content: mainText,
            cursorLine: 2,
            language: .rust,
            workspaceRoot: root
        )
        XCTAssertEqual(localRefs.count, 2)
        XCTAssertTrue(localRefs.allSatisfy { $0.isLocalScope && $0.fileURL.standardized == main.standardized })

        let crossDef = LightweightNavigationService.findDefinitions(
            symbol: "compute_hash",
            inFileURL: main,
            content: mainText,
            cursorLine: 2,
            language: .rust,
            workspaceRoot: root
        )
        XCTAssertEqual(crossDef.first?.fileURL.standardized, lib.standardized)
        XCTAssertEqual(crossDef.first?.line, 1)
    }

    func testPythonIndentationScopeAndCrossFileNavigation() throws {
        let root = try makeWorkspace("python")
        let helpers = try write("helpers.py", content: """
        def format_label(value):
            result = str(value).strip()
            return result
        """, in: root)
        let app = try write("app.py", content: """
        def process(item):
            result = format_label(item)
            return result

        def other():
            result = "unrelated"
            return result
        """, in: root)

        let appText = try String(contentsOf: app, encoding: .utf8)
        let localRefs = LightweightNavigationService.findReferences(
            symbol: "result",
            inFileURL: app,
            content: appText,
            cursorLine: 2,
            language: .python,
            workspaceRoot: root
        )
        // Must ONLY hit lines 2 and 3 inside `process`, NOT `other` or `helpers.py`.
        XCTAssertEqual(localRefs.map(\.line).sorted(), [2, 3])
        XCTAssertTrue(localRefs.allSatisfy { $0.isLocalScope && $0.fileURL.standardized == app.standardized })

        let crossDef = LightweightNavigationService.findDefinitions(
            symbol: "format_label",
            inFileURL: app,
            content: appText,
            cursorLine: 1,
            language: .python,
            workspaceRoot: root
        )
        XCTAssertEqual(crossDef.first?.fileURL.standardized, helpers.standardized)
        XCTAssertEqual(crossDef.first?.line, 1)
    }

    func testTypeScriptParameterIsolationAndCrossFileNavigation() throws {
        let root = try makeWorkspace("ts")
        let types = try write("src/types.ts", content: """
        export interface UserProfile {
            id: string;
        }
        """, in: root)
        let service = try write("src/service.ts", content: """
        export function loadUser(userId: string): UserProfile {
            const key = userId.trim();
            return { id: key };
        }
        export function dropUser(userId: string) {
            return userId;
        }
        """, in: root)

        let serviceText = try String(contentsOf: service, encoding: .utf8)
        let paramDefs = LightweightNavigationService.findDefinitions(
            symbol: "userId",
            inFileURL: service,
            content: serviceText,
            cursorLine: 1,
            language: .typescript,
            workspaceRoot: root
        )
        XCTAssertEqual(paramDefs.count, 1)
        XCTAssertEqual(paramDefs[0].line, 1)
        XCTAssertTrue(paramDefs[0].isLocalScope)

        let paramRefs = LightweightNavigationService.findReferences(
            symbol: "userId",
            inFileURL: service,
            content: serviceText,
            cursorLine: 1,
            language: .typescript,
            workspaceRoot: root
        )
        XCTAssertEqual(paramRefs.map(\.line).sorted(), [1, 2])

        let typeDefs = LightweightNavigationService.findDefinitions(
            symbol: "UserProfile",
            inFileURL: service,
            content: serviceText,
            cursorLine: 0,
            language: .typescript,
            workspaceRoot: root
        )
        XCTAssertEqual(typeDefs.first?.fileURL.standardized, types.standardized)
        XCTAssertEqual(typeDefs.first?.line, 1)
    }

    func testGoShortVarDeclarationIsolationAndCrossFileNavigation() throws {
        let root = try makeWorkspace("go")
        let server = try write("pkg/server.go", content: """
        package pkg

        func BuildResponse(code int) int {
            resp := code * 2
            return resp
        }
        """, in: root)
        let handler = try write("pkg/handler.go", content: """
        package pkg

        func Handle() int {
            resp := BuildResponse(200)
            return resp
        }
        """, in: root)

        let handlerText = try String(contentsOf: handler, encoding: .utf8)
        let localRefs = LightweightNavigationService.findReferences(
            symbol: "resp",
            inFileURL: handler,
            content: handlerText,
            cursorLine: 4,
            language: .go,
            workspaceRoot: root
        )
        XCTAssertEqual(localRefs.map(\.line).sorted(), [4, 5])
        XCTAssertTrue(localRefs.allSatisfy { $0.isLocalScope && $0.fileURL.standardized == handler.standardized })

        let crossDef = LightweightNavigationService.findDefinitions(
            symbol: "BuildResponse",
            inFileURL: handler,
            content: handlerText,
            cursorLine: 3,
            language: .go,
            workspaceRoot: root
        )
        XCTAssertEqual(crossDef.first?.fileURL.standardized, server.standardized)
        XCTAssertEqual(crossDef.first?.line, 3)
    }
}
