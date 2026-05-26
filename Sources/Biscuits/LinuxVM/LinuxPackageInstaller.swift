import Foundation

/// Errors surfaced by `LinuxPackageInstaller`. These reach the UI directly
/// so each case carries a user-readable message via `errorDescription`.
public enum LinuxPackageInstallerError: LocalizedError {
    /// The package name failed the allowlist regex. We refuse to run `apk`
    /// with names containing shell metacharacters or oddly long inputs —
    /// the regex is the load-bearing line of defence against argument
    /// injection into the serial-console `apk add <pkg>` command.
    case invalidPackageName(String)
    /// `LinuxVM` is not yet in the `.ready` boot state (or `linuxVM` is nil).
    /// The user gets a "VM is still warming up" message; the UI also disables
    /// its action buttons while the VM is not ready, so this should mostly
    /// be defence-in-depth against races between the UI and a boot failure.
    case vmNotReady
    /// `apk` exited with a non-zero status. The combined stdout+stderr from
    /// the run is included so the user can read the failure message inline
    /// in the UI (typically: package not found, network unreachable, etc.).
    case apkFailed(exitCode: Int, output: String)

    public var errorDescription: String? {
        switch self {
        case .invalidPackageName(let name):
            return "Invalid package name: \"\(name)\". Names must be lowercase letters/digits and \".\", \"_\", \"+\" or \"-\" (max 64 chars)."
        case .vmNotReady:
            return "Linux VM is not ready yet. Wait for the boot pill to disappear and try again."
        case .apkFailed(let exitCode, let output):
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            let firstLine = trimmed.split(separator: "\n", maxSplits: 4, omittingEmptySubsequences: true)
                .prefix(4)
                .joined(separator: "\n")
            return "apk exited with status \(exitCode):\n\(firstLine)"
        }
    }
}

/// `LinuxPackageInstaller` is the host-side service backing the
/// "Linux Packages" Settings panel (Decision E from the 2026-05-13
/// LINUX_VM_GAPS.md locked-decisions block: in-app installer UI for
/// `apk add`/`apk del` so the user can grow the in-VM toolbox beyond
/// the bundled recommended-set).
///
/// All operations run *inside* the Alpine VM via `LinuxVM.runCommand(_:)`
/// over the serial console. Nothing is shelled out on the host Mac. The
/// only host-side responsibility here is package-name validation against
/// the canonical Alpine name shape — anything that doesn't match the
/// regex is rejected before we hand the string off to `apk`.
@MainActor
final class LinuxPackageInstaller: ObservableObject {
    /// Weak reference to the VM state. The boot lifecycle lives on
    /// `VMState.linuxVMBootState` (`LinuxVM` itself doesn't carry one),
    /// and `vmState.linuxVM` is the typed handle we hop through to call
    /// `runCommand`. We keep this weak so the Settings sheet doesn't pin
    /// the singleton alive past app teardown.
    private weak var vmState: VMState?

    /// Regex used to validate a package name BEFORE it reaches `apk`.
    ///
    /// Alpine package names use lowercase letters, digits, `.`, `_`, `+`,
    /// `-`, must start with a letter or digit, and are bounded under 64
    /// characters in practice. The 64-char cap also guards against pathological
    /// inputs producing a multi-kilobyte argv that we then pass through
    /// the serial console. Anything outside this set is treated as injection.
    ///
    /// Equivalent expression (anchored, used at validation time): the full
    /// match must be 1–64 characters from `[a-z0-9._+-]`, with the first
    /// character restricted to `[a-z0-9]`.
    static let packageNameRegex = #"^[a-z0-9][a-z0-9._+-]{0,63}$"#

    /// Default timeout for an `apk` call. Install/uninstall over a fresh
    /// mirror can take 10–20s depending on the package size; 90s leaves
    /// headroom for slow networks without locking the UI on a runaway shell.
    private static let defaultTimeoutSeconds: Int = 90

    init(vmState: VMState?) {
        self.vmState = vmState
    }

    /// Re-points the installer at a new VMState handle. Lets the View
    /// update when the AppCoordinator finishes lazy-initializing the VM.
    func updateVMState(_ vmState: VMState?) {
        self.vmState = vmState
    }

    /// True only when the VM is alive AND has reached the `.ready` boot
    /// state. The UI uses this to gate action buttons + show a "VM warming
    /// up" affordance when false.
    var isReady: Bool {
        guard let state = vmState, state.linuxVM != nil else { return false }
        return state.linuxVMBootState == .ready
    }

    // MARK: - Public API

    /// `apk add <pkg>` inside the VM. Throws on validation failure, VM not
    /// ready, or non-zero apk exit code.
    ///
    /// Bundle-trim coordination (BH3 audit 2026-05-21): the Dockerfile
    /// strips `/var/cache/apk/*` to save ~80 MB, so the apk index is
    /// missing on a fresh boot. `apk update` repopulates the index before
    /// the install. Running `update` every time is the safest path —
    /// Alpine's apk-tools de-dupes if the index is already current.
    func install(_ packageName: String) async throws {
        let name = try validateName(packageName)
        try requireReady()
        // We pass `--no-progress` so the apk progress-bar escape codes
        // don't pollute the captured stdout the user sees if we ever
        // surface raw output to the UI for debugging.
        let result = await runApk("apk update >/dev/null 2>&1 && apk add --no-progress \(name)")
        try assertSuccess(result, package: name)
    }

    /// `apk del <pkg>` inside the VM. Same error semantics as `install`.
    func uninstall(_ packageName: String) async throws {
        let name = try validateName(packageName)
        try requireReady()
        let result = await runApk("apk del --no-progress \(name)")
        try assertSuccess(result, package: name)
    }

    /// `apk info` inside the VM → list of installed package names. The
    /// raw `apk info` output is one package per line, no extra columns
    /// when called without `-v`, so we split on newlines and drop empties.
    func listInstalled() async throws -> [String] {
        try requireReady()
        let result = await runApk("apk info")
        try assertSuccess(result, package: nil)
        return parsePackageList(result.stdout)
    }

    /// `apk search -q <query>` inside the VM → list of matching package
    /// names. `-q` returns names only (no version suffix), one per line.
    /// We still apply `validateName` to the query so a search box can't be
    /// turned into a shell-injection vector either.
    func search(_ query: String) async throws -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let name = try validateName(trimmed)
        try requireReady()
        // Repopulate the apk index if missing (Dockerfile strips
        // /var/cache/apk/*). See `install(_:)` for the same pattern.
        let result = await runApk("apk update >/dev/null 2>&1 && apk search -q \(name)")
        // apk search exits 0 with empty stdout when there are no matches;
        // a non-zero exit only happens for actual errors (no mirror, etc.).
        try assertSuccess(result, package: name)
        return parsePackageList(result.stdout)
    }

    // MARK: - Internals

    /// Validates the candidate name against `packageNameRegex`. Returns the
    /// validated name on success so callers can chain it directly into the
    /// `apk` command without re-quoting; throws `.invalidPackageName` on
    /// any reject.
    private func validateName(_ raw: String) throws -> String {
        let candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty,
              candidate.count <= 64,
              candidate.range(of: Self.packageNameRegex, options: .regularExpression) != nil
        else {
            throw LinuxPackageInstallerError.invalidPackageName(raw)
        }
        return candidate
    }

    /// Gate every command on `.ready` boot state. The UI tries to keep
    /// users out of the not-ready path by disabling its buttons, but a
    /// boot can fail mid-operation (network drop, panic) so we re-check
    /// before each runCommand call.
    private func requireReady() throws {
        guard isReady else {
            throw LinuxPackageInstallerError.vmNotReady
        }
    }

    /// Runs an apk shell command via the VM serial console. We deliberately
    /// keep the wrapper minimal — `LinuxVM.runCommand` already brackets the
    /// command with `<<START>>` / `<<EXIT:$?>>` markers and returns the
    /// merged stdout/stderr stream.
    private func runApk(_ command: String) async -> (stdout: String, exitCode: Int) {
        guard let vm = vmState?.linuxVM else {
            return (stdout: "linuxVM is nil", exitCode: -1)
        }
        BiscuitsLog.vm.info("LinuxPackageInstaller running: \(command, privacy: .public)")
        return await vm.runCommand(command, timeout: Self.defaultTimeoutSeconds)
    }

    /// Normalises a non-zero apk exit code into a typed error so the View
    /// can render it inline. We pass through the captured output verbatim;
    /// `LinuxPackageInstallerError.errorDescription` does the trimming.
    private func assertSuccess(
        _ result: (stdout: String, exitCode: Int),
        package: String?
    ) throws {
        guard result.exitCode == 0 else {
            BiscuitsLog.vm.error(
                "LinuxPackageInstaller apk failed (pkg=\(package ?? "<list>", privacy: .public), exit=\(result.exitCode)): \(result.stdout, privacy: .public)"
            )
            throw LinuxPackageInstallerError.apkFailed(
                exitCode: result.exitCode,
                output: result.stdout
            )
        }
    }

    /// Parses one-package-per-line output from `apk info` / `apk search -q`
    /// into a deduplicated, sorted list. Empty lines and stray whitespace
    /// are dropped; we don't try to filter "apk" status banners because
    /// `apk info` and `apk search -q` don't emit any.
    private func parsePackageList(_ output: String) -> [String] {
        let lines = output
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // Dedupe while preserving the first-seen order, then sort. We sort
        // because the user-facing list looks scattered when apk returns
        // dependencies in install order.
        var seen = Set<String>()
        var unique: [String] = []
        for line in lines where seen.insert(line).inserted {
            unique.append(line)
        }
        return unique.sorted()
    }
}
