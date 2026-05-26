import XCTest
@testable import Biscuits

/// Tests for the pure-function symbol/reference extractors that back
/// `CodebaseIndexer`. These exercise the regex-based language pattern walker
/// across the supported language set, the comment-collection helper, and the
/// reference extractor's stop-word filter.
///
/// The indexer itself depends on a live LinuxBridge for file I/O and a
/// `MemoryVectorStore` for embeddings; full integration coverage of
/// `reindexAll / reindexFile` lives in the eval suite. The DispatchSource
/// hop-to-MainActor fix (lines 478-483 of CodebaseIndexer.swift) is a
/// concurrency-isolation change — Swift 6's `@MainActor` checker would
/// reject the file at compile time if it regressed, so the build itself is
/// the test. No XCTest case needed for that path.
final class CodebaseIndexerExtractorTests: XCTestCase {

    // MARK: - Swift extractor

    func testSwiftFunctionDeclarationDetected() {
        let src = """
        public func computeHash(_ input: String) -> String {
            return input
        }
        """
        let syms = SymbolExtractor.extract(content: src, language: "swift", file: "Foo.swift")
        XCTAssertTrue(syms.contains { $0.name == "computeHash" && $0.kind == "function" })
    }

    func testSwiftClassDetectedWithParent() {
        let src = """
        public class Outer {
            func inner() {
                return
            }
        }
        """
        let syms = SymbolExtractor.extract(content: src, language: "swift", file: "Outer.swift")
        let cls = syms.first { $0.name == "Outer" }
        XCTAssertEqual(cls?.kind, "class")
        let inner = syms.first { $0.name == "inner" }
        XCTAssertEqual(inner?.parent, "Outer")
    }

    func testSwiftStructEnumProtocolExtension() {
        let src = """
        struct Point {}
        enum Color { case red }
        protocol Drawable {}
        extension Point {}
        """
        let syms = SymbolExtractor.extract(content: src, language: "swift", file: "Geo.swift")
        XCTAssertTrue(syms.contains { $0.name == "Point" && $0.kind == "struct" })
        XCTAssertTrue(syms.contains { $0.name == "Color" && $0.kind == "enum" })
        XCTAssertTrue(syms.contains { $0.name == "Drawable" && $0.kind == "protocol" })
        XCTAssertTrue(syms.contains { $0.name == "Point" && $0.kind == "extension" })
    }

    func testSwiftPrecedingDocCommentCollected() {
        let src = """
        /// Computes a deterministic SHA-256 of the input.
        /// Empty strings hash to the canonical empty digest.
        public func hash(_ s: String) -> String { return s }
        """
        let syms = SymbolExtractor.extract(content: src, language: "swift", file: "Hash.swift")
        let hash = syms.first { $0.name == "hash" }
        XCTAssertNotNil(hash?.comments)
        XCTAssertTrue(hash?.comments?.contains("SHA-256") ?? false)
    }

    // MARK: - Python extractor

    func testPythonFunctionAndClass() {
        let src = """
        def greet(name):
            return f"hi {name}"

        class Greeter:
            def hello(self):
                pass
        """
        let syms = SymbolExtractor.extract(content: src, language: "python", file: "g.py")
        XCTAssertTrue(syms.contains { $0.name == "greet" && $0.kind == "function" })
        XCTAssertTrue(syms.contains { $0.name == "Greeter" && $0.kind == "class" })
        XCTAssertTrue(syms.contains { $0.name == "hello" && $0.kind == "function" })
    }

    func testPythonAsyncDef() {
        let src = """
        async def fetch_user(uid):
            return None
        """
        let syms = SymbolExtractor.extract(content: src, language: "python", file: "u.py")
        XCTAssertTrue(syms.contains { $0.name == "fetch_user" && $0.kind == "function" })
    }

    // MARK: - JS/TS extractor

    func testJavaScriptArrowFunction() {
        let src = """
        export const compute = (x) => x + 1;
        """
        let syms = SymbolExtractor.extract(content: src, language: "javascript", file: "math.js")
        XCTAssertTrue(syms.contains { $0.name == "compute" && $0.kind == "function" })
    }

    func testTypescriptInterfaceAndType() {
        let src = """
        export interface User { id: string }
        export type ID = string
        """
        let syms = SymbolExtractor.extract(content: src, language: "typescript", file: "u.ts")
        XCTAssertTrue(syms.contains { $0.name == "User" && $0.kind == "protocol" })
        XCTAssertTrue(syms.contains { $0.name == "ID" && $0.kind == "typealias" })
    }

    // MARK: - Go / Rust extractor

    func testGoStructAndInterface() {
        let src = """
        type Point struct {
            X int
        }
        type Drawable interface {
            Draw()
        }
        """
        let syms = SymbolExtractor.extract(content: src, language: "go", file: "g.go")
        XCTAssertTrue(syms.contains { $0.name == "Point" && $0.kind == "struct" })
        XCTAssertTrue(syms.contains { $0.name == "Drawable" && $0.kind == "protocol" })
    }

    func testRustTrait() {
        let src = """
        pub trait Drawable {
            fn draw(&self);
        }

        pub fn render() {}
        """
        let syms = SymbolExtractor.extract(content: src, language: "rust", file: "r.rs")
        XCTAssertTrue(syms.contains { $0.name == "Drawable" && $0.kind == "protocol" })
        XCTAssertTrue(syms.contains { $0.name == "render" && $0.kind == "function" })
    }

    // MARK: - Unknown language falls through to generic

    func testUnknownLanguageUsesGenericPatterns() {
        let src = """
        function plain() {}
        class Plain {}
        """
        let syms = SymbolExtractor.extract(content: src, language: "weirdlang", file: "x.???")
        XCTAssertTrue(syms.contains { $0.name == "plain" && $0.kind == "function" })
        XCTAssertTrue(syms.contains { $0.name == "Plain" && $0.kind == "class" })
    }

    // MARK: - Line numbers and signatures

    func testLineNumbersAreOneIndexed() {
        let src = """
        // line 1 comment
        // line 2 comment
        func atLine3() {}
        """
        let syms = SymbolExtractor.extract(content: src, language: "swift", file: "L.swift")
        let atL3 = syms.first { $0.name == "atLine3" }
        XCTAssertEqual(atL3?.line, 3)
    }

    func testSignatureIsTrimmedAndCapped() {
        let longParams = String(repeating: "a", count: 500)
        let src = "func bigOne(\(longParams)) {}"
        let syms = SymbolExtractor.extract(content: src, language: "swift", file: "B.swift")
        let big = syms.first { $0.name == "bigOne" }
        XCTAssertNotNil(big)
        XCTAssertLessThanOrEqual(big?.signature.count ?? Int.max, 200)
    }

    // MARK: - Reference extractor

    func testReferenceExtractorFindsCallSites() {
        let src = """
        // call doSomething inside a function
        func caller() {
            doSomething()
            helperFunc()
        }
        """
        let refs = ReferenceExtractor.extract(content: src, file: "c.swift")
        XCTAssertTrue(refs.contains { $0.symbolName == "doSomething" })
        XCTAssertTrue(refs.contains { $0.symbolName == "helperFunc" })
    }

    func testReferenceExtractorSkipsLanguageKeywords() {
        let src = """
        func k() {
            if (true) {
                while (false) {
                    return
                }
            }
            for x in [1, 2] { print(x) }
        }
        """
        let refs = ReferenceExtractor.extract(content: src, file: "k.swift")
        // None of the loop / control flow keywords should appear as references.
        // `print` is also stop-listed because it's so noisy.
        for forbidden in ["if", "for", "while", "return", "print", "func"] {
            XCTAssertFalse(
                refs.contains { $0.symbolName == forbidden },
                "should not collect language keyword: \(forbidden)"
            )
        }
    }

    func testReferenceExtractorSkipsCommentLines() {
        let src = """
        // doSomething() -- a comment, not a call site
        func real() {
            doSomething()
        }
        """
        let refs = ReferenceExtractor.extract(content: src, file: "c.swift")
        let doRefs = refs.filter { $0.symbolName == "doSomething" }
        // Only the real call site, not the one in the comment.
        XCTAssertEqual(doRefs.count, 1)
    }

    func testReferenceExtractorCarriesLineNumbers() {
        let src = """
        line0_blank
        line1_blank

        callMe()
        """
        let refs = ReferenceExtractor.extract(content: src, file: "n.swift")
        let callMe = refs.first { $0.symbolName == "callMe" }
        XCTAssertEqual(callMe?.line, 4)
    }
}

// MARK: - CallGraphEdge value type

final class CallGraphEdgeTests: XCTestCase {

    func testCallGraphEdgeEquatable() {
        let a = CallGraphEdge(caller: "f", callee: "g", file: "x.swift", line: 10)
        let b = CallGraphEdge(caller: "f", callee: "g", file: "x.swift", line: 10)
        XCTAssertEqual(a, b)
        let c = CallGraphEdge(caller: "f", callee: "g", file: "x.swift", line: 11)
        XCTAssertNotEqual(a, c)
    }

    func testCallGraphEdgeRoundTripsThroughJSON() throws {
        let edge = CallGraphEdge(caller: "main", callee: "helper", file: "src/a.rs", line: 42)
        let data = try JSONEncoder().encode(edge)
        let decoded = try JSONDecoder().decode(CallGraphEdge.self, from: data)
        XCTAssertEqual(edge, decoded)
    }
}

// MARK: - IndexedSymbol / SymbolReference Codable

final class IndexedSymbolCodableTests: XCTestCase {

    func testIndexedSymbolRoundTrip() throws {
        let symbol = IndexedSymbol(
            id: "h1:Foo.swift:10:bar",
            name: "bar",
            kind: "function",
            file: "Foo.swift",
            line: 10,
            signature: "func bar()",
            comments: "/// nope",
            language: "swift",
            parent: "Foo"
        )
        let data = try JSONEncoder().encode(symbol)
        let decoded = try JSONDecoder().decode(IndexedSymbol.self, from: data)
        XCTAssertEqual(symbol, decoded)
    }

    func testSymbolReferenceRoundTrip() throws {
        let ref = SymbolReference(symbolName: "foo", file: "x.swift", line: 5, context: "foo()")
        let data = try JSONEncoder().encode(ref)
        let decoded = try JSONDecoder().decode(SymbolReference.self, from: data)
        XCTAssertEqual(ref, decoded)
    }
}
