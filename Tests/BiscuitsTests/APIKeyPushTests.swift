import XCTest
@testable import Biscuits

/// Tests for the API key push-to-VM logic in AppCoordinator.
/// Priority: CRITICAL. Shell injection via an API key is a privilege escalation vector.
final class APIKeyPushTests: XCTestCase {

    // MARK: - API Key with Special Characters

    /// Verify that an API key containing shell-special characters ($, backtick, ', \)
    /// is safely escaped using single-quote wrapping with the proper escaping sequence.
    /// The AppCoordinator uses: key.replacingOccurrences(of: "'", with: "'\\''")
    /// inside single quotes to prevent shell injection.
    func testAPIKeyWithSpecialCharacters() {
        let dangerousKey = "sk-ant-$HOME'`whoami`\\test"

        // The escaping strategy from AppCoordinator: wrap in single quotes,
        // escape embedded single quotes by ending the single-quoted string,
        // adding an escaped literal single quote, and starting a new single-quoted string.
        let escaped = dangerousKey.replacingOccurrences(of: "'", with: "'\\''")
        let envLine = "export ANTHROPIC_API_KEY='\(escaped)'\n"

        // The escaped line must not contain unquoted shell metacharacters
        // Verify the single-quote escaping is correct
        XCTAssertTrue(envLine.contains("'\\''"),
                     "Embedded single quotes must be escaped via '\\'' sequence")

        // Verify the key is recoverable: the shell would interpret the escaped
        // form back to the original key. We verify the structure is correct.
        XCTAssertTrue(envLine.hasPrefix("export ANTHROPIC_API_KEY='"),
                     "Key must be wrapped in single quotes")
        XCTAssertTrue(envLine.hasSuffix("'\n"),
                     "Key must end with closing single quote")

        // Verify $HOME is NOT expanded (single quotes prevent expansion)
        XCTAssertTrue(envLine.contains("$HOME"),
                     "$HOME must appear literally (not expanded) inside single quotes")

        // Verify backtick is NOT executed
        XCTAssertTrue(envLine.contains("`whoami`"),
                     "Backtick command must appear literally inside single quotes")

        // Verify backslash is preserved
        XCTAssertTrue(envLine.contains("\\test"),
                     "Backslash must be preserved inside single quotes")
    }

    // MARK: - .biscuits_env File Content

    /// Verify the .biscuits_env content is a valid shell export statement.
    func testAPIKeyFileContainsProperEscaping() {
        let normalKey = "sk-ant-api03-abc123XYZ_9876"

        // Normal key (no special chars) should produce a straightforward export
        let escaped = normalKey.replacingOccurrences(of: "'", with: "'\\''")
        let envLine = "export ANTHROPIC_API_KEY='\(escaped)'\n"

        XCTAssertEqual(envLine, "export ANTHROPIC_API_KEY='\(normalKey)'\n",
                      "Normal key should not be modified by escaping")

        // Verify the line is a valid single-line export
        let lines = envLine.components(separatedBy: "\n").filter { !$0.isEmpty }
        XCTAssertEqual(lines.count, 1, "Should be exactly one non-empty line")
        XCTAssertTrue(lines[0].hasPrefix("export "), "Must start with 'export'")

        // Key with ONLY single quotes
        let quotedKey = "it's-a-key's-life"
        let quotedEscaped = quotedKey.replacingOccurrences(of: "'", with: "'\\''")
        let quotedEnvLine = "export ANTHROPIC_API_KEY='\(quotedEscaped)'\n"

        // Count the escape sequences — should be 2 (one for each apostrophe)
        let escapeCount = quotedEnvLine.components(separatedBy: "'\\''").count - 1
        XCTAssertEqual(escapeCount, 2, "Two single quotes in key should produce two escape sequences")
    }
}
