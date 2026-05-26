import XCTest
@testable import Biscuits

@MainActor
final class TerminalAutoFixCommandTests: XCTestCase {

    func testBuildTestAndLintCommandsTriggerAutoFix() {
        let commands = [
            "swift build",
            "swift test --filter ChatTests",
            "cd web && npm run build",
            "pnpm run lint 2>&1",
            "python -m pytest tests",
            "./gradlew test",
            "./build.sh",
            "make",
            "cargo clippy --all-targets"
        ]

        for command in commands {
            XCTAssertTrue(
                AssistantService.isBuildTestOrLintTerminalCommand(command),
                "\(command) should trigger build/test/lint auto-fix"
            )
        }
    }

    func testNonBuildShellCommandsDoNotTriggerAutoFix() {
        let commands = [
            "git status",
            "grep build README.md",
            "npm install",
            "make clean",
            "python script.py",
            "ls -la",
            "cat test-results.txt"
        ]

        for command in commands {
            XCTAssertFalse(
                AssistantService.isBuildTestOrLintTerminalCommand(command),
                "\(command) should not trigger build/test/lint auto-fix"
            )
        }
    }

    func testTerminalCommandNormalizationStripsTrailingRedirection() {
        XCTAssertEqual(
            AssistantService.normalizedTerminalCommand("  PNPM   RUN   LINT   2>&1  "),
            "pnpm run lint"
        )
        XCTAssertEqual(
            AssistantService.normalizedTerminalCommand("swift test > /tmp/test.log"),
            "swift test"
        )
    }
}
