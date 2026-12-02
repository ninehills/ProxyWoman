import Darwin

/// Raises the process soft limit for open file descriptors (`RLIMIT_NOFILE`) on startup.
///
/// macOS GUI applications launched through LaunchServices inherit a soft limit of 256 file
/// descriptors, which a multi-loop SwiftNIO HTTP/HTTPS proxy can exhaust under concurrent
/// long-lived connections. Once `EMFILE` occurs, system frameworks (QuartzCore, RenderBox,
/// FontParser, CFBundle) fail to open system resources such as `default.metallib` and abort.
public enum ProcessFileDescriptorLimit {
    /// Default target soft limit: ample headroom for concurrent proxy sockets while well below
    /// `kern.maxfilesperproc`.
    public static let defaultTarget: rlim_t = 16_384

    /// Candidate soft limits to attempt in descending order, clamped to `hard` and
    /// `kern.maxfilesperproc`. Returns empty when `current` already meets or exceeds the target.
    static func candidateLimits(
        current: rlim_t, hard: rlim_t, maxFilesPerProc: rlim_t?, target: rlim_t
    ) -> [rlim_t] {
        let cap: rlim_t = if let maxFilesPerProc, maxFilesPerProc > 0 {
            min(hard, maxFilesPerProc)
        } else {
            hard
        }
        let clampedTarget = min(target, cap)
        guard current < clampedTarget else { return [] }

        var candidates: [rlim_t] = [clampedTarget]
        // Fallback to classic macOS OPEN_MAX (10240) and 4096 if setrlimit rejects higher values.
        let openMax = rlim_t(OPEN_MAX)
        if openMax < clampedTarget, openMax > current {
            candidates.append(openMax)
        }
        let modest: rlim_t = 4_096
        if modest < clampedTarget, modest < openMax, modest > current {
            candidates.append(modest)
        }
        return candidates
    }

    /// Raises `RLIMIT_NOFILE`'s soft limit (`rlim_cur`) to at least `target`, never lowering an
    /// already-higher soft limit. Returns the resulting soft limit.
    @discardableResult
    public static func raiseIfNeeded(target: rlim_t = defaultTarget) -> rlim_t {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return 0 }
        let maxPerProc = kernelMaxFilesPerProc()
        for candidate in candidateLimits(
            current: limit.rlim_cur, hard: limit.rlim_max, maxFilesPerProc: maxPerProc, target: target)
        {
            var updated = rlimit(rlim_cur: candidate, rlim_max: limit.rlim_max)
            if setrlimit(RLIMIT_NOFILE, &updated) == 0 {
                return candidate
            }
        }
        return limit.rlim_cur
    }

    private static func kernelMaxFilesPerProc() -> rlim_t? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.maxfilesperproc", &value, &size, nil, 0) == 0, value > 0 else {
            return nil
        }
        return rlim_t(value)
    }
}
