// CryptoUtilities.swift — Project-wide crypto helpers.
//
// Existed only as duplicated per-site copies across DaemonServer, LocalServer,
// and DevicePairingManager until the twelfth scheduled audit flagged the
// recurring drift. Centralising here so any future constant-time compare
// (or related primitive) has a single, reviewed implementation to reach for.

import Foundation

enum CryptoUtilities {

    /// Length-safe, constant-time string compare. Returns true only when the
    /// two strings are byte-for-byte equal.
    ///
    /// The comparison time depends only on the length of the longer input,
    /// never on the position of the first differing byte — neither the length
    /// difference nor the mismatch position leaks through wall-clock timing.
    ///
    /// **Why this matters:** Swift's `==` on `String` (and the hand-rolled
    /// `if a != b { match = false }` loop in some older code paths) exits on
    /// the first mismatching byte. An attacker who controls one side of the
    /// compare and can measure per-call latency can recover a secret byte by
    /// byte. This primitive is a drop-in replacement for those cases.
    ///
    /// **Implementation note:** `truncatingIfNeeded` is required because
    /// `UInt8(ab.count ^ bb.count)` traps if the two strings differ in length
    /// by more than 255 bytes. The length-difference bit is XOR-folded into
    /// the accumulator so a partial-length match (ab is a proper prefix of bb)
    /// still fails. A per-byte zero-pad on the shorter side keeps the loop
    /// length stable at `max(a, b)`.
    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        return constantTimeEquals(ab, bb)
    }

    /// Byte-array overload for callers that already hold raw bytes (HMAC
    /// digests, decoded hex signatures, etc.). Prefer this when the inputs
    /// aren't text — it avoids the UTF-8 re-encode.
    static func constantTimeEquals(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        let len = max(a.count, b.count)
        // Fold EVERY byte of the length-difference XOR into the diff
        // accumulator. The previous implementation only folded the low two
        // bytes (bits 0-15), so a length difference of exactly 0x10000
        // (65536) or any non-zero multiple thereof collapsed both bytes to
        // zero and the length check contributed nothing — an attacker who
        // could pad their input by 64 KiB of zero bytes could bypass the
        // length guard entirely. We now fold all bits of the length XOR
        // into a single byte so any non-zero difference propagates.
        let lenXor = a.count ^ b.count
        var diff: UInt8 = 0
        // Fixed 8-byte fold covers up to 64-bit counts (Int is 64-bit on
        // every Apple platform we target). Loop iteration is independent of
        // the input values so timing is stable.
        for shift in stride(from: 0, through: 56, by: 8) {
            diff |= UInt8(truncatingIfNeeded: lenXor >> shift)
        }
        for i in 0..<len {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            diff |= x ^ y
        }
        return diff == 0
    }
}
