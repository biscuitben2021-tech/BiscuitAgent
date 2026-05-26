import XCTest
@testable import Biscuits

/// Tests for language detection — extension-based mapping from a file path
/// (or URL) to an `LanguageID`. These are pure functions so the test needs
/// no filesystem, no bridge, and no actor hops.
final class LanguageIDTests: XCTestCase {

    func testPythonExtensions() {
        XCTAssertEqual(LanguageID.from(path: "main.py"), .python)
        XCTAssertEqual(LanguageID.from(path: "types.pyi"), .python)
    }

    func testTypeScriptExtensions() {
        XCTAssertEqual(LanguageID.from(path: "main.ts"), .typescript)
        XCTAssertEqual(LanguageID.from(path: "Component.tsx"), .typescript)
    }

    func testJavaScriptExtensions() {
        XCTAssertEqual(LanguageID.from(path: "index.js"), .javascript)
        XCTAssertEqual(LanguageID.from(path: "app.jsx"), .javascript)
        XCTAssertEqual(LanguageID.from(path: "main.mjs"), .javascript)
        XCTAssertEqual(LanguageID.from(path: "main.cjs"), .javascript)
    }

    func testSystemsLanguages() {
        XCTAssertEqual(LanguageID.from(path: "src/lib.rs"), .rust)
        XCTAssertEqual(LanguageID.from(path: "main.go"), .go)
    }

    func testCAndCPlusPlus() {
        XCTAssertEqual(LanguageID.from(path: "main.c"), .c)
        XCTAssertEqual(LanguageID.from(path: "stdio.h"), .c)
        XCTAssertEqual(LanguageID.from(path: "main.cpp"), .cpp)
        XCTAssertEqual(LanguageID.from(path: "main.cxx"), .cpp)
        XCTAssertEqual(LanguageID.from(path: "main.cc"), .cpp)
        XCTAssertEqual(LanguageID.from(path: "main.hpp"), .cpp)
    }

    func testSwiftExtension() {
        XCTAssertEqual(LanguageID.from(path: "App.swift"), .swift)
    }

    func testUnknownExtension() {
        XCTAssertEqual(LanguageID.from(path: "data.xml"), .unknown)
        XCTAssertEqual(LanguageID.from(path: "noext"), .unknown)
    }

    func testFromURL() {
        let url = URL(fileURLWithPath: "/tmp/a.py")
        XCTAssertEqual(LanguageID.from(uri: url), .python)
    }

    func testCaseInsensitive() {
        // Case-insensitive extension matching — users naming files .PY
        // or .TsX on case-sensitive filesystems still get the right
        // language. Rust convention is lowercase but we tolerate either.
        XCTAssertEqual(LanguageID.from(path: "main.PY"), .python)
        XCTAssertEqual(LanguageID.from(path: "Component.TSX"), .typescript)
    }
}
