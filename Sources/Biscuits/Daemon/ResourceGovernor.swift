import Foundation
import Darwin

// MARK: - Resource Governor
//
// Caps how much CPU and memory the daemon process can consume so a runaway
// autonomous task doesn't hog the user's machine. Two layers:
//
// 1. **Hard limits** via `setrlimit(RLIMIT_AS)` for address space (memory)
//    and `setpriority()` to drop the daemon's scheduling priority. Set once
//    at daemon startup; the kernel enforces them after that.
//
// 2. **Soft monitoring** via `task_info(TASK_BASIC_INFO)` polling. The
//    daemon samples CPU/memory every few seconds and:
//    - Reports the current values via `snapshot()` for the menu bar
//    - Logs a warning when CPU stays above the cap for too long
//    - Calls `pauseHandler` if memory crosses the absolute cap
//
// The hard caps default to 50% CPU priority (soft) and 4 GB address space,
// matching the spec.

final class ResourceGovernor {
    /// Soft cap on CPU percent over a 5-second window. Above this, the
    /// governor logs a warning and (if a pause handler is wired) requests
    /// pause-on-idle. Range 0–100.
    let cpuSoftCapPercent: Double

    /// Hard cap on resident set size in megabytes. Crossing this drops a
    /// log line and calls `pauseHandler` so the host can defer new task
    /// spawns. We don't kill running tasks — that would lose work — but we
    /// stop accepting more.
    let memoryHardCapMB: Double

    /// Optional callback the host wires up. Invoked on the MainActor when
    /// the soft caps are crossed for several samples in a row.
    var pauseHandler: (() -> Void)?

    /// Latest sample. -1 in either field means we haven't sampled yet.
    private var lastSnapshot = Snapshot(cpuPercent: -1, memoryMB: -1)
    private let sampleQueue = DispatchQueue(label: "biscuits.daemon.governor", qos: .utility)
    private var sampleTimer: DispatchSourceTimer?

    /// Tracks consecutive samples over the cap so we don't pause on a single
    /// transient spike.
    private var consecutiveOverCPU = 0
    private let consecutiveOverCPUTrigger = 4   // 4 × 5s = 20s sustained

    /// BUG FIX: memory pause was firing every sample (5s) while we stayed
    /// over the cap, which spammed `pauseHandler` and bounced tasks in/out
    /// of the paused state. Latch the trigger so we fire once per crossing
    /// and only re-arm after a sample comes back UNDER the cap.
    private var memoryPauseLatched = false

    /// Snapshot returned to clients via `DaemonStatus.cpuPercent / memoryMB`.
    struct Snapshot {
        let cpuPercent: Double
        let memoryMB: Double
    }

    init(cpuSoftCapPercent: Double = 50, memoryHardCapMB: Double = 4096) {
        self.cpuSoftCapPercent = cpuSoftCapPercent
        self.memoryHardCapMB = memoryHardCapMB
    }

    deinit { stop() }

    /// Apply the hard limits and start the monitoring loop. Call once at
    /// daemon startup before any task is submitted.
    func install() {
        applyHardLimits()
        startSampling()
    }

    /// Stop the monitoring loop. Hard limits stay in effect for the
    /// process lifetime since `setrlimit` can't be undone safely.
    func stop() {
        sampleTimer?.cancel()
        sampleTimer = nil
    }

    /// Latest snapshot, safe to call from any thread.
    func snapshot() -> Snapshot {
        sampleQueue.sync { lastSnapshot }
    }

    // MARK: - Hard limits

    private func applyHardLimits() {
        // Drop scheduling priority. PRIO_PROCESS / 0 / +10 = "nicer"; the
        // kernel deprioritizes us against foreground apps. We don't go to
        // PRIO_MAX (+20) because some autonomous tasks are user-visible
        // and going maximally nice would make them feel sluggish.
        let nicePriority: Int32 = 10
        let result = setpriority(PRIO_PROCESS, 0, nicePriority)
        if result != 0 {
            BiscuitsLog.assistant.warning("ResourceGovernor: setpriority failed: \(String(cString: strerror(errno)))")
        }

        // Memory cap via RLIMIT_AS (address space). Setting RLIMIT_AS too
        // tight can crash Swift's runtime allocator on aggressive growth, so
        // we set it as a *generous* upper bound (memoryHardCapMB × 2) and
        // rely on soft monitoring for the warning band.
        var lim = rlimit()
        getrlimit(RLIMIT_AS, &lim)
        let hardCap = rlim_t(memoryHardCapMB * 1024 * 1024 * 2)
        // BUG FIX: the inherited cap is "no limit" via RLIM_INFINITY
        // (= (rlim_t)-1), not 0. Treat both RLIM_INFINITY and "looser than
        // our hardCap" as "tighten me". The previous `== 0` check meant
        // we never tightened in the typical case (inherited RLIM_INFINITY
        // is the largest possible rlim_t, so `> hardCap` did fire — but
        // the explicit `== 0` branch was dead code that obscured intent).
        // RLIM_INFINITY is the Darwin C macro (rlim_t)-1; SDK 26 stopped
        // exposing it as a Swift constant, so compute it inline.
        // Darwin RLIM_INFINITY = ((rlim_t)(((__uint64_t)1 << 63) - 1)) = INT64_MAX,
        // NOT UInt64.max. Using rlim_t.max would make this branch unreachable.
        let rlimInfinity = rlim_t(Int64.max)
        if lim.rlim_max == rlimInfinity || lim.rlim_max > hardCap {
            lim.rlim_cur = hardCap
            lim.rlim_max = hardCap
            if setrlimit(RLIMIT_AS, &lim) != 0 {
                BiscuitsLog.assistant.warning("ResourceGovernor: setrlimit(RLIMIT_AS) failed: \(String(cString: strerror(errno)))")
            }
        }

        BiscuitsLog.assistant.info("ResourceGovernor: hard limits applied (nice=\(nicePriority), memCap=\(self.memoryHardCapMB)MB)")
    }

    // MARK: - Sampling

    private func startSampling() {
        let timer = DispatchSource.makeTimerSource(queue: sampleQueue)
        timer.schedule(deadline: .now() + .seconds(2), repeating: .seconds(5))
        timer.setEventHandler { [weak self] in
            self?.sample()
        }
        timer.resume()
        sampleTimer = timer
    }

    private func sample() {
        let mem = currentResidentMemoryMB()
        let cpu = currentCPUPercent()
        lastSnapshot = Snapshot(cpuPercent: cpu, memoryMB: mem)

        if cpu > cpuSoftCapPercent {
            consecutiveOverCPU += 1
            if consecutiveOverCPU >= consecutiveOverCPUTrigger {
                BiscuitsLog.assistant.warning(
                    "ResourceGovernor: CPU sustained \(String(format: "%.1f", cpu))% > \(self.cpuSoftCapPercent)% — requesting pause"
                )
                consecutiveOverCPU = 0
                DispatchQueue.main.async { [weak self] in
                    self?.pauseHandler?()
                }
            }
        } else {
            consecutiveOverCPU = 0
        }

        if mem > memoryHardCapMB {
            if !memoryPauseLatched {
                memoryPauseLatched = true
                BiscuitsLog.assistant.error(
                    "ResourceGovernor: memory \(String(format: "%.0f", mem))MB > cap \(self.memoryHardCapMB)MB — requesting pause"
                )
                DispatchQueue.main.async { [weak self] in
                    self?.pauseHandler?()
                }
            }
        } else {
            // Re-arm once we drop back under the cap so a subsequent
            // genuine over-cap event triggers a new pause.
            memoryPauseLatched = false
        }
    }

    // MARK: - Mach task introspection

    /// Resident set size in MB via `task_info(TASK_BASIC_INFO)`.
    private func currentResidentMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let kerr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        if kerr != KERN_SUCCESS { return -1 }
        return Double(info.resident_size) / 1024.0 / 1024.0
    }

    /// CPU percent over the interval since the last sample. Returns 0 the
    /// first time it's called (no baseline yet).
    private var lastCPUSample: (totalTime: UInt64, wall: TimeInterval)?

    private func currentCPUPercent() -> Double {
        // Sum CPU time across all live threads of this task.
        var threadList: thread_act_array_t?
        var threadCount: mach_msg_type_number_t = 0
        let listResult = task_threads(mach_task_self_, &threadList, &threadCount)
        if listResult != KERN_SUCCESS { return -1 }

        var totalCPUTimeNS: UInt64 = 0
        // The C macro `THREAD_BASIC_INFO_COUNT` (= sizeof(thread_basic_info_data_t)
        // / sizeof(natural_t)) isn't re-exported by Swift's Darwin overlay, so
        // compute it directly from MemoryLayout. Equivalent to the macro defined
        // in <mach/thread_info.h>.
        let threadBasicInfoCount = mach_msg_type_number_t(
            MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        if let threads = threadList {
            for i in 0..<Int(threadCount) {
                var info = thread_basic_info()
                var infoCount = threadBasicInfoCount
                let res = withUnsafeMutablePointer(to: &info) {
                    $0.withMemoryRebound(to: integer_t.self, capacity: Int(infoCount)) {
                        thread_info(threads[i], thread_flavor_t(THREAD_BASIC_INFO), $0, &infoCount)
                    }
                }
                if res == KERN_SUCCESS && (info.flags & TH_FLAGS_IDLE) == 0 {
                    let userNS = UInt64(info.user_time.seconds) * 1_000_000_000 + UInt64(info.user_time.microseconds) * 1_000
                    let sysNS = UInt64(info.system_time.seconds) * 1_000_000_000 + UInt64(info.system_time.microseconds) * 1_000
                    totalCPUTimeNS += userNS + sysNS
                }
            }
            // Deallocate each thread send right, then free the array.
            // task_threads() hands us send rights that must be individually
            // released via mach_port_deallocate — without this, every sample
            // leaks threadCount send rights (~one per live thread).
            for i in 0..<Int(threadCount) {
                mach_port_deallocate(mach_task_self_, threads[i])
            }
            vm_deallocate(
                mach_task_self_,
                vm_address_t(UInt(bitPattern: threads)),
                vm_size_t(Int(threadCount) * MemoryLayout<thread_t>.size)
            )
        }

        let now = Date().timeIntervalSince1970
        if let last = lastCPUSample {
            // `totalCPUTimeNS` is a sum over *currently live* threads. When a
            // thread exits between samples, its accumulated CPU time drops out
            // of the sum — so this value is NOT monotonic. `UInt64` subtraction
            // traps in debug and wraps in release; guard explicitly.
            guard totalCPUTimeNS >= last.totalTime else {
                lastCPUSample = (totalCPUTimeNS, now)
                return 0
            }
            let dtNS = Double(totalCPUTimeNS - last.totalTime)
            let dtWallNS = (now - last.wall) * 1_000_000_000
            lastCPUSample = (totalCPUTimeNS, now)
            guard dtWallNS > 0 else { return 0 }
            return min(100.0 * dtNS / dtWallNS, 100.0 * Double(ProcessInfo.processInfo.activeProcessorCount))
        } else {
            lastCPUSample = (totalCPUTimeNS, now)
            return 0
        }
    }
}
