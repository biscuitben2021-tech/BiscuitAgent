import Foundation

/// Scanner sensitivity. Determines the weight threshold that promotes a
/// scan result from `.none` → `.low` / `.medium` / `.high`.
enum ScannerSensitivity: String, Codable, Sendable, CaseIterable {
    case off
    case lenient
    case normal
    case strict

    var displayName: String {
        switch self {
        case .off:     return "Off"
        case .lenient: return "Lenient"
        case .normal:  return "Normal"
        case .strict:  return "Strict"
        }
    }

    var helpText: String {
        switch self {
        case .off:     return "Scanner disabled. Content is never flagged. Not recommended."
        case .lenient: return "Only high-confidence injection patterns are flagged."
        case .normal:  return "Balanced: flags clear injection patterns, tolerates quoted phrases."
        case .strict:  return "Flags anything resembling injection. May false-positive on docs that discuss prompt injection."
        }
    }
}

/// Read-optimized snapshot of the user's current security settings. Mirrors
/// the `DomainAllowlist.shared` pattern: the settings store updates this on
/// save/load, and callers from any context read without awaiting.
///
/// Keeps hot-path egress recording and injection scanning free of
/// `@MainActor` settings-store dependencies.
// MARK: - Concurrency
// `@unchecked Sendable` is correct because:
//  - All four backing stores (`_egressLoggingEnabled`,
//    `_egressLogRetentionDays`, `_injectionScannerSensitivity`,
//    `_anomalyAlertsEnabled`) are private and only mutated through `update(...)`.
//  - Every read accessor and the `update` writer enter `lock` before
//    touching state and release it on return. There is no path that
//    bypasses the lock.
// All mutation is gated through the private `lock: NSLock`.
// Conversion to `actor` was considered but rejected: PromptInjectionScanner
// and EgressLog both read in synchronous contexts (static funcs and class
// init) that can't `await`; SwiftUI computed properties in EgressLogView
// also rely on synchronous access.
final class SecurityPolicy: @unchecked Sendable {
    static let shared = SecurityPolicy()

    private let lock = NSLock()
    private var _egressLoggingEnabled = true
    private var _egressLogRetentionDays = 30
    private var _injectionScannerSensitivity: ScannerSensitivity = .normal
    private var _anomalyAlertsEnabled = true

    private init() {}

    var egressLoggingEnabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return _egressLoggingEnabled
    }

    var egressLogRetentionDays: Int {
        lock.lock(); defer { lock.unlock() }
        return _egressLogRetentionDays
    }

    var injectionScannerSensitivity: ScannerSensitivity {
        lock.lock(); defer { lock.unlock() }
        return _injectionScannerSensitivity
    }

    var anomalyAlertsEnabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return _anomalyAlertsEnabled
    }

    /// Called by `BiscuitsSettingsStore` on save and load. Arguments are
    /// individual values rather than the whole `BiscuitsSettings` struct so
    /// this file doesn't become a compile-order bottleneck on settings
    /// schema changes.
    func update(
        egressLoggingEnabled: Bool,
        egressLogRetentionDays: Int,
        injectionScannerSensitivity: String,
        anomalyAlertsEnabled: Bool
    ) {
        lock.lock(); defer { lock.unlock() }
        _egressLoggingEnabled = egressLoggingEnabled
        _egressLogRetentionDays = max(0, egressLogRetentionDays)
        _injectionScannerSensitivity = ScannerSensitivity(rawValue: injectionScannerSensitivity) ?? .normal
        _anomalyAlertsEnabled = anomalyAlertsEnabled
    }
}
