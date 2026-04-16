import XCTest
@testable import Biscuits

/// Tests for VMTerminalApp command blocklist — defense-in-depth filtering
/// of obviously destructive commands before they reach the VM.
@MainActor
final class VMTerminalCommandTests: XCTestCase {

    // MARK: - Blocked Commands

    func testBlocksRmRfRoot() {
        XCTAssertNotNil(VMTerminalApp.validateCommand("rm -rf /"))
        XCTAssertNotNil(VMTerminalApp.validateCommand("rm -rf / "))
    }

    func testBlocksRmFrRoot() {
        XCTAssertNotNil(VMTerminalApp.validateCommand("rm -fr /"))
    }

    func testBlocksMkfs() {
        XCTAssertNotNil(VMTerminalApp.validateCommand("mkfs.ext4 /dev/sda"))
        XCTAssertNotNil(VMTerminalApp.validateCommand("mkfs.xfs /dev/vda1"))
    }

    func testBlocksDdZeroToDisk() {
        XCTAssertNotNil(VMTerminalApp.validateCommand("dd if=/dev/zero of=/dev/sda bs=1M"))
        XCTAssertNotNil(VMTerminalApp.validateCommand("dd if=/dev/zero of=/dev/vda"))
    }

    func testBlocksWriteToBlockDevice() {
        XCTAssertNotNil(VMTerminalApp.validateCommand("echo bad > /dev/sda"))
    }

    func testBlocksChmod777Root() {
        XCTAssertNotNil(VMTerminalApp.validateCommand("chmod -R 777 /"))
    }

    func testBlocksChownRoot() {
        XCTAssertNotNil(VMTerminalApp.validateCommand("chown -R nobody:nobody /"))
    }

    // MARK: - Allowed Commands

    func testAllowsLs() {
        XCTAssertNil(VMTerminalApp.validateCommand("ls -la"))
    }

    func testAllowsPython() {
        XCTAssertNil(VMTerminalApp.validateCommand("python3 script.py"))
    }

    func testAllowsAptInstall() {
        XCTAssertNil(VMTerminalApp.validateCommand("apt install curl"))
    }

    func testAllowsRmRfSubdirectory() {
        XCTAssertNil(VMTerminalApp.validateCommand("rm -rf /tmp/build"))
        XCTAssertNil(VMTerminalApp.validateCommand("rm -rf ./build"))
        XCTAssertNil(VMTerminalApp.validateCommand("rm -rf /home/user/project"))
    }

    func testAllowsCatPasswd() {
        // Reading files is fine — the VM is the sandbox
        XCTAssertNil(VMTerminalApp.validateCommand("cat /etc/passwd"))
    }

    func testAllowsGitCommands() {
        XCTAssertNil(VMTerminalApp.validateCommand("git clone https://github.com/user/repo"))
        XCTAssertNil(VMTerminalApp.validateCommand("git push origin main"))
    }

    func testAllowsDdToFile() {
        // dd to a regular file (not a block device) is fine
        XCTAssertNil(VMTerminalApp.validateCommand("dd if=/dev/zero of=testfile bs=1M count=10"))
    }

    func testAllowsEmptyCommand() {
        XCTAssertNil(VMTerminalApp.validateCommand(""))
    }
}
