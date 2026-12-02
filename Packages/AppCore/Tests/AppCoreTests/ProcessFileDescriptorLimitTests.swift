import Darwin
import Testing

@testable import AppCore

@Suite struct ProcessFileDescriptorLimitTests {
    /// Darwin's `RLIM_INFINITY` (`((__uint64_t)1 << 63) - 1`), which Swift does not import as a macro.
    private static let rlimInfinity: rlim_t = (1 << 63) - 1

    @Test func raisesFromDefaultMacOSGUISoftLimitWithFallbacks() {
        let candidates = ProcessFileDescriptorLimit.candidateLimits(
            current: 256, hard: Self.rlimInfinity, maxFilesPerProc: 122_880, target: 16_384)
        #expect(candidates == [16_384, rlim_t(OPEN_MAX), 4_096])
    }

    @Test func clampsToHardLimitAndKernelMaxFilesPerProc() {
        let hardCapped = ProcessFileDescriptorLimit.candidateLimits(
            current: 256, hard: 8_192, maxFilesPerProc: 122_880, target: 16_384)
        #expect(hardCapped == [8_192, 4_096])

        let kernelCapped = ProcessFileDescriptorLimit.candidateLimits(
            current: 256, hard: Self.rlimInfinity, maxFilesPerProc: 2_048, target: 16_384)
        #expect(kernelCapped == [2_048])
    }

    @Test func neverLowersAnAlreadyHigherSoftLimit() {
        let candidates = ProcessFileDescriptorLimit.candidateLimits(
            current: 65_536, hard: Self.rlimInfinity, maxFilesPerProc: 122_880, target: 16_384)
        #expect(candidates.isEmpty)
    }

    @Test func liveRaiseIfNeededNeverLowersAndMeetsTarget() {
        var before = rlimit()
        #expect(getrlimit(RLIMIT_NOFILE, &before) == 0)
        let result = ProcessFileDescriptorLimit.raiseIfNeeded(target: 16_384)
        var after = rlimit()
        #expect(getrlimit(RLIMIT_NOFILE, &after) == 0)
        #expect(after.rlim_cur == result)
        #expect(after.rlim_cur >= before.rlim_cur)
        #expect(after.rlim_cur >= min(16_384, before.rlim_max))
    }
}
