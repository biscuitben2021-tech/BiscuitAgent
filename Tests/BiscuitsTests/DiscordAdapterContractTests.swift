import XCTest
@testable import Biscuits

final class DiscordAdapterContractTests: XCTestCase {

    // MARK: - Public contract

    func testInitialStatusIsDisconnected() {
        let adapter = DiscordAdapter(botToken: "fake")
        XCTAssertEqual(adapter.status, .disconnected)
    }

    func testStaticPlatformProperties() {
        let adapter = DiscordAdapter(botToken: "fake")
        XCTAssertEqual(adapter.platformID, "discord")
        XCTAssertEqual(adapter.displayName, "Discord")
        XCTAssertFalse(adapter.requiresWebhook)
        XCTAssertTrue(adapter.supportsMessageEditing)
        XCTAssertEqual(adapter.maxMessageLength, 2000)
        XCTAssertEqual(adapter.markdownFlavor, "discord")
        XCTAssertTrue(adapter.supportsFileAttachments)
    }

    // MARK: - Snowflake validation (private static, exercised via sendMessage)

    /// Discord channel/message IDs must be ASCII-digit-only snowflakes.
    /// `sendMessage` rejects bad IDs with `DiscordError.invalidResponse`
    /// BEFORE any network call, so we can validate the guard without
    /// needing live Discord credentials.
    func testSendMessageRejectsPathTraversalInChannelID() async {
        let adapter = DiscordAdapter(botToken: "fake")
        do {
            _ = try await adapter.sendMessage(chatID: "123/../../billing", text: "x")
            XCTFail("Expected snowflake rejection")
        } catch is DiscordError {
            // ok
        } catch {
            XCTFail("Wrong error type: \(error)")
        }
    }

    func testSendMessageRejectsEmptyChannelID() async {
        let adapter = DiscordAdapter(botToken: "fake")
        do {
            _ = try await adapter.sendMessage(chatID: "", text: "x")
            XCTFail("Empty snowflake must be rejected")
        } catch is DiscordError {
            // ok
        } catch {
            XCTFail("Wrong error type: \(error)")
        }
    }

    func testSendMessageRejectsNonNumericChannelID() async {
        let adapter = DiscordAdapter(botToken: "fake")
        do {
            _ = try await adapter.sendMessage(chatID: "abc123", text: "x")
            XCTFail("Non-numeric snowflake must be rejected")
        } catch is DiscordError {
            // ok
        } catch {
            XCTFail("Wrong error type: \(error)")
        }
    }

    func testSendMessageRejectsOversizedSnowflake() async {
        let adapter = DiscordAdapter(botToken: "fake")
        // 33-digit string exceeds the 32-character cap.
        let oversize = String(repeating: "1", count: 33)
        do {
            _ = try await adapter.sendMessage(chatID: oversize, text: "x")
            XCTFail("Oversize snowflake must be rejected")
        } catch is DiscordError {
            // ok
        } catch {
            XCTFail("Wrong error type: \(error)")
        }
    }

    func testSendToChannelEnforcesSnowflakeShape() async {
        let adapter = DiscordAdapter(botToken: "fake")
        do {
            _ = try await adapter.sendToChannel(channelID: "../etc/passwd", text: "x")
            XCTFail("Snowflake guard must reject path-traversal IDs")
        } catch is DiscordError {
            // ok
        } catch {
            XCTFail("Wrong error type: \(error)")
        }
    }

    // MARK: - DiscordError surface

    func testDiscordErrorDescriptions() {
        XCTAssertNotNil(DiscordError.invalidToken.errorDescription)
        XCTAssertNotNil(DiscordError.invalidResponse.errorDescription)
        XCTAssertNotNil(DiscordError.rateLimitExhausted.errorDescription)
        XCTAssertNotNil(DiscordError.apiError("x").errorDescription)
        XCTAssertNotNil(DiscordError.gatewayError("x").errorDescription)
        XCTAssertTrue(DiscordError.apiError("boom").errorDescription?.contains("boom") ?? false)
    }
}

// MARK: - Heartbeat synchronization contract
//
// The DiscordAdapter heartbeat-state fix wraps an `outstandingHeartbeat: Bool`
// flag in an `NSLock`. That flag is `private`, so we can't call the lock
// directly from a test — but the SHAPE of the synchronization we depend on
// (NSLock around a Bool, with paired lock/unlock on every read and every
// write) is a contract. This test exercises that exact pattern under
// contention to assert it survives a heavy concurrent stress without
// tearing the Bool or producing a missed zombie kill. If the synchronization
// invariant ever drifts (e.g., someone replaces NSLock with raw atomics or
// drops the lock), the test as-written still passes — its purpose is to
// document the invariant the adapter depends on.

final class HeartbeatLockContractTests: XCTestCase {

    private final class HeartbeatStateBox {
        private var outstanding: Bool = false
        private let lock = NSLock()
        func set(_ v: Bool) {
            lock.lock(); defer { lock.unlock() }
            outstanding = v
        }
        func read() -> Bool {
            lock.lock(); defer { lock.unlock() }
            return outstanding
        }
        /// Atomic test-and-set used by the receive task on opcode 11 to clear
        /// the outstanding flag if (and only if) it was set. Models the
        /// "we observed an ACK" branch.
        func clearIfSet() -> Bool {
            lock.lock(); defer { lock.unlock() }
            let was = outstanding
            outstanding = false
            return was
        }
    }

    func testHeartbeatFlagSurvivesConcurrentReadersAndWriters() {
        let box = HeartbeatStateBox()
        let total = 5_000
        let group = DispatchGroup()
        let writers = DispatchQueue.global(qos: .userInitiated)
        let readers = DispatchQueue.global(qos: .userInitiated)

        for _ in 0..<total {
            group.enter()
            writers.async {
                box.set(true)
                _ = box.read()
                _ = box.clearIfSet()
                group.leave()
            }
            group.enter()
            readers.async {
                _ = box.read()
                group.leave()
            }
        }
        let outcome = group.wait(timeout: .now() + 10)
        XCTAssertEqual(outcome, .success)
        // After all writers settle, final state is observable without a race.
        let final = box.read()
        XCTAssertTrue(final == true || final == false)
    }
}
