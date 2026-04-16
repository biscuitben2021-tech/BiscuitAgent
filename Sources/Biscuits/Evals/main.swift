import Foundation
import SwiftUI

// MARK: - Process Entry Point
//
// Replaces the old `@main` on `BiscuitsApp` so the same binary can also act as
// the `biscuits-eval` CLI and the BiscuitsDaemon background process without a
// second executable target. The dispatch is pure prefix-matching:
//
//   Biscuits                  → launch the SwiftUI app (normal path)
//   Biscuits --eval           → run the agent eval suite, then exit
//   Biscuits --eval --filter X
//   Biscuits --daemon         → run the headless background daemon (launchd)
//
// All non-special flags fall through to the SwiftUI app launcher (which
// ignores CLI args). Argv parsing for `--eval` lives in `EvalCLI.swift`; the
// `--daemon` path lives in `Daemon/BiscuitsDaemon.swift`.

// Install crash handler as early as possible so signal/exception handlers are
// active before any framework or subsystem initialisation that might fault.
CrashHandler.install()

let cliArgs = Array(CommandLine.arguments.dropFirst())

if cliArgs.contains("--daemon") {
    // BiscuitsDaemon.runForever() builds the task host + IPC server on the
    // MainActor and then spins RunLoop.main forever. Never returns.
    BiscuitsDaemon.runForever()
}

if cliArgs.contains("--eval") {
    // EvalCLI.runAndExit is @MainActor — bridge from sync top-level code via a
    // semaphore so the SwiftUI app's runloop never starts. runAndExit calls
    // exit() so the semaphore is only signaled if the task fails to launch.
    let semaphore = DispatchSemaphore(value: 0)
    Task { @MainActor in
        EvalCLI.runAndExit(args: cliArgs)
    }
    semaphore.wait()
    exit(0)
}

// Default path: hand control to SwiftUI's `App` lifecycle.
BiscuitsApp.main()
