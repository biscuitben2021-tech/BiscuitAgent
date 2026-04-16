import Foundation

// MARK: - Command Category

enum IDECommandCategory: String, CaseIterable {
    case planning, review, testing, refactoring, documentation, navigation

    var title: String { rawValue.capitalized }
}

// MARK: - Command

struct IDECommand {
    let name: String
    let description: String
    let category: IDECommandCategory
    let workflow: String // The structured prompt returned to the agent
}

// MARK: - Command Palette

final class IDECommandPalette {

    private let commands: [IDECommand] = [
        // === Planning ===
        IDECommand(
            name: "plan",
            description: "Create a structured implementation plan before coding",
            category: .planning,
            workflow: """
            ## Implementation Planning Workflow

            Follow these steps to create a solid plan:

            1. **RESTATE** the requirements in your own words
               - What is being asked?
               - What are the acceptance criteria?
               - What are the constraints?

            2. **EXPLORE** the existing codebase
               - Use ide_search to find related code
               - Use ide_symbols to understand the structure
               - Identify files that need changes

            3. **IDENTIFY RISKS**
               - What could go wrong?
               - What assumptions are being made?
               - Are there edge cases?

            4. **BREAK INTO PHASES**
               - Phase 1: Core changes (minimum viable)
               - Phase 2: Edge cases and error handling
               - Phase 3: Tests and documentation
               - Each phase should be independently committable

            5. **PRESENT THE PLAN** to the user
               - List files to modify/create
               - Describe each change
               - Estimate complexity
               - Wait for confirmation before proceeding
            """
        ),

        // === Review ===
        IDECommand(
            name: "review",
            description: "Perform a comprehensive code review on changed files",
            category: .review,
            workflow: """
            ## Code Review Workflow

            Review all changed files systematically:

            1. **GET CONTEXT**
               - Use ide_git_status to see changed files
               - Use ide_git_diff to see all changes
               - Understand the purpose of the changes

            2. **CHECK EACH FILE** for:
               - [ ] Correctness: Does the logic do what it should?
               - [ ] Edge cases: Are boundaries handled?
               - [ ] Error handling: Are errors caught and reported?
               - [ ] Security: Any injection, XSS, or auth issues?
               - [ ] Performance: Any O(n^2) loops, unnecessary allocations?
               - [ ] Naming: Are variables/functions clearly named?
               - [ ] DRY: Any duplicated logic?
               - [ ] Tests: Are changes covered by tests?

            3. **SECURITY CHECKLIST**
               - [ ] No hardcoded secrets or API keys
               - [ ] Input validation on all boundaries
               - [ ] SQL queries use parameterized statements
               - [ ] User input is sanitized before rendering
               - [ ] Auth checks on all protected routes
               - [ ] No path traversal vulnerabilities

            4. **REPORT FINDINGS**
               - Use ide_diagnostic_add for each issue found
               - Categorize as error/warning/info
               - Suggest specific fixes

            5. **SUMMARY**
               - Overall assessment (approve/request changes)
               - List of issues by severity
               - Positive observations
            """
        ),

        // === Testing ===
        IDECommand(
            name: "tdd",
            description: "Test-driven development workflow: test first, then implement",
            category: .testing,
            workflow: """
            ## TDD Workflow

            Follow the Red-Green-Refactor cycle:

            1. **UNDERSTAND THE REQUIREMENT**
               - What behavior needs to be implemented?
               - What are the inputs and expected outputs?
               - What are the edge cases?

            2. **WRITE THE TEST FIRST** (Red)
               - Create test file if it doesn't exist
               - Write a failing test that describes the expected behavior
               - Use ide_create to create the test file
               - Verify the test would fail (no implementation yet)

            3. **IMPLEMENT MINIMUM CODE** (Green)
               - Write just enough code to make the test pass
               - Don't over-engineer — simplest solution first
               - Use ide_edit to modify source files

            4. **REFACTOR** (Refactor)
               - Clean up the implementation
               - Remove duplication
               - Improve naming
               - Ensure tests still pass

            5. **REPEAT** for next requirement
               - Each cycle should take 5-15 minutes
               - Commit after each green phase: ide_git_commit

            6. **COVERAGE CHECK**
               - Target: 80%+ line coverage
               - All public APIs should have tests
               - All error paths should be tested
            """
        ),

        // === Refactoring ===
        IDECommand(
            name: "refactor",
            description: "Systematic refactoring with safety checks",
            category: .refactoring,
            workflow: """
            ## Refactoring Workflow

            Safe, systematic refactoring:

            1. **IDENTIFY THE SMELL**
               - What exactly needs improvement?
               - Long method, large class, duplicate code, feature envy?
               - Use ide_symbols to understand structure

            2. **WRITE CHARACTERIZATION TESTS**
               - Before changing anything, capture current behavior
               - These tests define what must NOT change
               - Use ide_search to find all callers

            3. **MAKE THE CHANGE** (one refactoring at a time)
               - Extract method/class
               - Rename for clarity
               - Move to better location
               - Simplify conditionals
               - Each step should be small and verifiable

            4. **VERIFY**
               - All existing tests still pass
               - No behavior changes (unless intentional)
               - Use ide_git_diff to review changes

            5. **COMMIT**
               - One commit per refactoring step
               - Clear commit message: "refactor: extract X from Y"
               - Use ide_git_commit
            """
        ),

        // === Documentation ===
        IDECommand(
            name: "docs",
            description: "Generate or update documentation for code",
            category: .documentation,
            workflow: """
            ## Documentation Workflow

            1. **SCAN FOR UNDOCUMENTED CODE**
               - Use ide_symbols to list all functions/classes
               - Check each for existing documentation
               - Prioritize public APIs

            2. **FOR EACH UNDOCUMENTED ITEM**:
               - Read the implementation to understand behavior
               - Write a clear description of purpose
               - Document parameters, return values, throws
               - Add usage examples where helpful
               - Use ide_insert to add doc comments

            3. **DOCUMENTATION STYLE**
               - Swift: /// doc comments
               - Python: \"\"\"docstrings\"\"\"
               - JS/TS: /** JSDoc */
               - Go: // Comment above declaration
               - Match existing project style

            4. **UPDATE README** if architecture changed

            5. **COMMIT**: "docs: add documentation for [module]"
            """
        ),

        // === Build Fix ===
        IDECommand(
            name: "build-fix",
            description: "Systematically fix build errors",
            category: .refactoring,
            workflow: """
            ## Build Error Resolution Workflow

            1. **GATHER ERRORS**
               - Use ide_diagnostics to see current problems
               - Run ide_lint on all open files
               - Categorize errors by type

            2. **PRIORITIZE** (fix in this order):
               - Syntax errors (missing brackets, semicolons)
               - Import/dependency errors
               - Type errors
               - Logic errors
               - Warnings

            3. **FIX SYSTEMATICALLY**
               - Fix one error at a time
               - Start with errors that might cause cascading failures
               - After each fix, re-run diagnostics
               - Use ide_edit for targeted fixes

            4. **VERIFY**
               - All diagnostics resolved
               - No new errors introduced
               - Use ide_git_diff to review all changes

            5. **COMMIT**: "fix: resolve build errors in [area]"
            """
        ),

        // === Security ===
        IDECommand(
            name: "security-audit",
            description: "Security audit based on OWASP guidelines",
            category: .review,
            workflow: """
            ## Security Audit Workflow

            Check for OWASP Top 10 and common vulnerabilities:

            1. **INJECTION** (A03:2021)
               - Search for: SQL queries, system commands, LDAP queries
               - Use ide_search query="exec\\|eval\\|system\\|query"
               - Verify all use parameterized/prepared statements

            2. **BROKEN AUTH** (A07:2021)
               - Check session management
               - Verify password hashing (bcrypt/argon2)
               - Check for hardcoded credentials
               - Use ide_search query="password\\|secret\\|token\\|api_key"

            3. **XSS** (A03:2021)
               - Check user input rendering
               - Verify output encoding/escaping
               - Check for innerHTML/dangerouslySetInnerHTML usage

            4. **SENSITIVE DATA**
               - Check .env files are gitignored
               - Verify no secrets in code
               - Check logging doesn't expose PII

            5. **ACCESS CONTROL** (A01:2021)
               - Verify auth checks on all endpoints
               - Check for IDOR vulnerabilities
               - Verify principle of least privilege

            6. **REPORT**
               - Use ide_diagnostic_add for each finding
               - severity=error for critical issues
               - severity=warning for potential issues
               - Include specific remediation steps
            """
        ),

        // === Checkpoint ===
        IDECommand(
            name: "checkpoint",
            description: "Create a checkpoint commit of current progress",
            category: .navigation,
            workflow: """
            ## Checkpoint Workflow

            Create a snapshot of current progress:

            1. **REVIEW CHANGES**
               - Use ide_git_status to see what changed
               - Use ide_git_diff to review changes

            2. **SAVE ALL FILES**
               - Use ide_save_all to persist all open files

            3. **COMMIT**
               - Use ide_git_commit with a descriptive message
               - Format: "checkpoint: [what was accomplished]"

            4. **VERIFY**
               - Use ide_git_log to confirm the commit
               - Continue working from this safe point
            """
        ),
    ]

    // MARK: - Execute

    func execute(name: String, args: String?) -> String? {
        guard let cmd = commands.first(where: { $0.name == name }) else { return nil }
        var result = "# \(cmd.name.uppercased()) - \(cmd.description)\n\n"
        result += cmd.workflow
        if let a = args { result += "\n\n## Arguments\n\(a)" }
        return result
    }

    // MARK: - List

    func list(category: String?) -> String {
        let filtered: [IDECommand]
        if let cat = category, let c = IDECommandCategory(rawValue: cat) {
            filtered = commands.filter { $0.category == c }
        } else {
            filtered = commands
        }

        var lines: [String] = ["Available IDE Commands:\n"]
        var currentCategory: IDECommandCategory?
        for cmd in filtered.sorted(by: { $0.category.rawValue < $1.category.rawValue }) {
            if cmd.category != currentCategory {
                currentCategory = cmd.category
                lines.append("  \(cmd.category.title):")
            }
            lines.append("    /\(cmd.name) — \(cmd.description)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Snippets

    func snippet(name: String, language: String) -> String? {
        let key = "\(name)_\(normalizeLanguage(language))"
        return snippets[key] ?? snippets["\(name)_generic"]
    }

    private func normalizeLanguage(_ lang: String) -> String {
        switch lang.lowercased() {
        case "javascript", "javascriptreact", "js": return "javascript"
        case "typescript", "typescriptreact", "ts": return "typescript"
        case "python", "py": return "python"
        case "swift": return "swift"
        case "go", "golang": return "go"
        case "rust", "rs": return "rust"
        case "java": return "java"
        case "ruby", "rb": return "ruby"
        default: return "generic"
        }
    }

    private let snippets: [String: String] = [
        // === Function ===
        "function_swift": """
        func functionName(param: Type) -> ReturnType {
            // TODO: implement
        }
        """,
        "function_python": """
        def function_name(param: type) -> return_type:
            \"\"\"Description.\"\"\"
            # TODO: implement
            pass
        """,
        "function_typescript": """
        function functionName(param: Type): ReturnType {
          // TODO: implement
        }
        """,
        "function_javascript": """
        function functionName(param) {
          // TODO: implement
        }
        """,
        "function_go": """
        func functionName(param Type) ReturnType {
        \t// TODO: implement
        }
        """,
        "function_rust": """
        fn function_name(param: Type) -> ReturnType {
            // TODO: implement
            todo!()
        }
        """,
        "function_java": """
        public ReturnType functionName(Type param) {
            // TODO: implement
        }
        """,
        "function_generic": """
        function functionName(param) {
          // TODO: implement
        }
        """,

        // === Class ===
        "class_swift": """
        class ClassName {
            // MARK: - Properties

            // MARK: - Init

            init() {
            }

            // MARK: - Methods
        }
        """,
        "class_python": """
        class ClassName:
            \"\"\"Description.\"\"\"

            def __init__(self):
                pass

            def method(self):
                pass
        """,
        "class_typescript": """
        export class ClassName {
          constructor() {
          }
        }
        """,
        "class_java": """
        public class ClassName {
            public ClassName() {
            }
        }
        """,
        "class_generic": """
        class ClassName {
            constructor() {
            }
        }
        """,

        // === Test ===
        "test_swift": """
        import XCTest

        final class FeatureTests: XCTestCase {
            func testExample() throws {
                // Given
                // When
                // Then
                XCTFail("Not implemented")
            }
        }
        """,
        "test_python": """
        import pytest

        class TestFeature:
            def test_example(self):
                # Given
                # When
                # Then
                assert False, "Not implemented"
        """,
        "test_typescript": """
        describe('Feature', () => {
          it('should do something', () => {
            // Given
            // When
            // Then
            expect(true).toBe(false); // Not implemented
          });
        });
        """,
        "test_javascript": """
        describe('Feature', () => {
          it('should do something', () => {
            // Given
            // When
            // Then
            expect(true).toBe(false); // Not implemented
          });
        });
        """,
        "test_go": """
        func TestFeature(t *testing.T) {
        \tt.Run("should do something", func(t *testing.T) {
        \t\t// Given
        \t\t// When
        \t\t// Then
        \t\tt.Fatal("Not implemented")
        \t})
        }
        """,
        "test_rust": """
        #[cfg(test)]
        mod tests {
            use super::*;

            #[test]
            fn test_example() {
                // Given
                // When
                // Then
                todo!("Not implemented")
            }
        }
        """,
        "test_generic": """
        // Test: Feature
        // Given
        // When
        // Then
        // TODO: implement test
        """,

        // === Component ===
        "component_typescript": """
        import React from 'react';

        interface ComponentNameProps {
          title: string;
        }

        export const ComponentName: React.FC<ComponentNameProps> = ({ title }) => {
          return (
            <div>
              <h1>{title}</h1>
            </div>
          );
        };
        """,
        "component_javascript": """
        import React from 'react';

        export function ComponentName({ title }) {
          return (
            <div>
              <h1>{title}</h1>
            </div>
          );
        }
        """,
        "component_swift": """
        import SwiftUI

        struct ComponentName: View {
            let title: String

            var body: some View {
                VStack {
                    Text(title)
                }
            }
        }

        #Preview {
            ComponentName(title: "Preview")
        }
        """,
        "component_generic": """
        // Component: ComponentName
        // Props: title
        // TODO: implement component
        """,

        // === Error Handler ===
        "error-handler_swift": """
        enum AppError: LocalizedError {
            case notFound(String)
            case invalidInput(String)
            case networkError(String)

            var errorDescription: String? {
                switch self {
                case .notFound(let msg): return "Not found: \\(msg)"
                case .invalidInput(let msg): return "Invalid input: \\(msg)"
                case .networkError(let msg): return "Network error: \\(msg)"
                }
            }
        }
        """,
        "error-handler_typescript": """
        export class AppError extends Error {
          constructor(
            message: string,
            public readonly code: string,
            public readonly statusCode: number = 500
          ) {
            super(message);
            this.name = 'AppError';
          }

          static notFound(msg: string) {
            return new AppError(msg, 'NOT_FOUND', 404);
          }

          static badRequest(msg: string) {
            return new AppError(msg, 'BAD_REQUEST', 400);
          }
        }
        """,
        "error-handler_python": """
        class AppError(Exception):
            \"\"\"Base application error.\"\"\"
            def __init__(self, message: str, code: str = "UNKNOWN"):
                super().__init__(message)
                self.code = code

        class NotFoundError(AppError):
            def __init__(self, message: str):
                super().__init__(message, "NOT_FOUND")

        class ValidationError(AppError):
            def __init__(self, message: str):
                super().__init__(message, "VALIDATION")
        """,
        "error-handler_go": """
        type AppError struct {
        \tCode    string
        \tMessage string
        \tErr     error
        }

        func (e *AppError) Error() string {
        \tif e.Err != nil {
        \t\treturn fmt.Sprintf("%s: %s: %v", e.Code, e.Message, e.Err)
        \t}
        \treturn fmt.Sprintf("%s: %s", e.Code, e.Message)
        }

        func NewNotFound(msg string) *AppError {
        \treturn &AppError{Code: "NOT_FOUND", Message: msg}
        }
        """,
        "error-handler_generic": """
        // Error Handler
        // Define error types:
        // - NotFound
        // - InvalidInput
        // - NetworkError
        // TODO: implement for your language
        """,

        // === Module / Interface ===
        "module_typescript": """
        // Module: ModuleName
        export interface ModuleConfig {
          // TODO: define config
        }

        export function createModule(config: ModuleConfig) {
          return {
            // TODO: implement module methods
          };
        }
        """,
        "module_python": """
        \"\"\"Module: module_name\"\"\"

        class ModuleConfig:
            \"\"\"Module configuration.\"\"\"
            pass

        def create_module(config: ModuleConfig):
            \"\"\"Create and return module instance.\"\"\"
            # TODO: implement
            pass
        """,
        "module_generic": """
        // Module: ModuleName
        // Config: {}
        // TODO: implement module
        """,

        "interface_typescript": """
        export interface InterfaceName {
          id: string;
          // TODO: define properties
          method(param: Type): ReturnType;
        }
        """,
        "interface_swift": """
        protocol InterfaceName {
            var id: String { get }
            // TODO: define requirements
            func method(param: Type) -> ReturnType
        }
        """,
        "interface_go": """
        type InterfaceName interface {
        \tMethod(param Type) ReturnType
        }
        """,
        "interface_java": """
        public interface InterfaceName {
            ReturnType method(Type param);
        }
        """,
        "interface_generic": """
        // Interface: InterfaceName
        // Methods:
        //   method(param) -> ReturnType
        // TODO: implement for your language
        """,
    ]
}
