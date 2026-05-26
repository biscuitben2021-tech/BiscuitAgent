import XCTest
@testable import Biscuits

/// Tests for `CryptoUtilities.constantTimeEquals`, the single source of truth for
/// length-safe constant-time string/byte compares used by the daemon's auth-token
/// check, LocalServer pairing, and DevicePairingManager.
///
/// The recent fix folded ALL eight bytes of the length-difference XOR into the
/// diff accumulator (was only the low two bytes). Without that fold, a length
/// difference of exactly 0x10000 (65536) or any multiple thereof collapsed to
/// zero and the length-guard contributed nothing — an attacker who could pad
/// their input by 64 KiB of zero bytes could bypass the length check entirely.
final class CryptoUtilitiesConstantTimeTests: XCTestCase {

    // MARK: - Correctness (string overload)

    func testReturnsTrueForByteForByteEqualStrings() {
        XCTAssertTrue(CryptoUtilities.constantTimeEquals("hello", "hello"))
        XCTAssertTrue(CryptoUtilities.constantTimeEquals("", ""))
        XCTAssertTrue(CryptoUtilities.constantTimeEquals(
            "a-very-long-auth-token-with-mixed-content-12345!@#$",
            "a-very-long-auth-token-with-mixed-content-12345!@#$"
        ))
    }

    func testReturnsFalseForSingleByteMismatch() {
        XCTAssertFalse(CryptoUtilities.constantTimeEquals("hello", "hellp"))
        XCTAssertFalse(CryptoUtilities.constantTimeEquals("hello", "Hello"))
    }

    func testReturnsFalseWhenOneIsAPrefixOfTheOther() {
        // The fix specifically guards prefix-equality: ab is a proper prefix
        // of bb; the length-difference XOR must still fold into `diff`.
        XCTAssertFalse(CryptoUtilities.constantTimeEquals("hello", "hello-world"))
        XCTAssertFalse(CryptoUtilities.constantTimeEquals("hello-world", "hello"))
        XCTAssertFalse(CryptoUtilities.constantTimeEquals("", "x"))
        XCTAssertFalse(CryptoUtilities.constantTimeEquals("x", ""))
    }

    // MARK: - Byte-array overload

    func testByteArrayOverloadAgrees() {
        XCTAssertTrue(CryptoUtilities.constantTimeEquals([1, 2, 3, 4], [1, 2, 3, 4]))
        XCTAssertFalse(CryptoUtilities.constantTimeEquals([1, 2, 3, 4], [1, 2, 3, 5]))
        XCTAssertFalse(CryptoUtilities.constantTimeEquals([1, 2, 3, 4], [1, 2, 3]))
    }

    // MARK: - The 64 KiB-length-pad bypass guard (recent fix)
    //
    // The previous implementation only folded the low two bytes of
    // `a.count ^ b.count`. A length difference whose low 16 bits were all
    // zero (e.g. exactly 65536) collapsed to zero — and the per-index loop
    // zero-pads the shorter side, so a longer all-zero input could compare
    // equal to a shorter one despite differing length. The fix folds all
    // eight bytes of the XOR.

    func testRefusesEqualityWhenLengthDifferenceIsAMultipleOf65536() {
        // `a` is the shorter "secret", `b` is `a` padded with 65536 zero
        // bytes so the low 16 bits of (a.count ^ b.count) are zero. Under
        // the OLD code, every per-byte XOR in the padded region is 0 (since
        // the shorter side reads as zero past its end), so the only
        // disambiguating signal was the length-XOR fold — which was broken.
        let a: [UInt8] = Array(repeating: 0, count: 16)
        let b: [UInt8] = Array(repeating: 0, count: 16 + 65536)

        // With the fixed code the high bytes of the length XOR propagate
        // into `diff`, so the compare returns false as it must.
        XCTAssertFalse(
            CryptoUtilities.constantTimeEquals(a, b),
            "Length-diff fold must catch a 65536-byte zero-pad bypass."
        )
        XCTAssertFalse(CryptoUtilities.constantTimeEquals(b, a))
    }

    func testAcceptsExactlyEqualLongInputs() {
        // Sanity: the fold doesn't false-positive on equal long inputs.
        let big: [UInt8] = (0..<100_000).map { UInt8($0 % 251) }
        XCTAssertTrue(CryptoUtilities.constantTimeEquals(big, big))
    }

    // MARK: - Empty cases

    func testEmptyVsEmptyIsTrue() {
        XCTAssertTrue(CryptoUtilities.constantTimeEquals([] as [UInt8], [] as [UInt8]))
        XCTAssertTrue(CryptoUtilities.constantTimeEquals("", ""))
    }
}
