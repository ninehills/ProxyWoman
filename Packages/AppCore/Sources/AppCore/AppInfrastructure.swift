import Darwin
import FlowStore
import Foundation
import RulesEngine

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
    var trimmed: String { trimmingCharacters(in: .whitespaces) }
    var trimmedLines: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

extension Sequence where Element == Rule {
    var referencedAssetIDs: Set<UUID> {
        Set(flatMap { $0.actions.compactMap { if case .returnFile(let l) = $0.kind { l.assetID } else { nil } } })
    }
}

extension Sequence where Element == HeaderFieldRow {
    var fields: [HeaderField] { map { HeaderField(name: $0.name, value: $0.value) } }
}

extension Sequence where Element == HeaderField {
    var rows: [HeaderFieldRow] { map { HeaderFieldRow(name: $0.name, value: $0.value) } }
}

func runDetached<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
    let task = Task.detached(priority: .userInitiated) {
        try Task.checkCancellation()
        return try await work()
    }
    return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
}

enum HTTPAuthority {
    static func defaultPort(scheme: String) -> Int { scheme.lowercased() == "https" ? 443 : 80 }
    static func bracketed(_ host: String) -> String { host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host }
    static func origin(scheme: String, host: String, port: Int, lowercasingScheme: Bool = true) -> String {
        let s = lowercasingScheme ? scheme.lowercased() : scheme
        let isDefault = (s.lowercased() == "http" && port == 80) || (s.lowercased() == "https" && port == 443)
        return "\(s)://\(bracketed(host))\(isDefault ? "" : ":\(port)")"
    }
    static func accepts(hostHeader: String, scheme: String, host: String, port: Int) -> Bool {
        let h = bracketed(host).lowercased()
        let isDefault = (scheme.lowercased() == "http" && port == 80) || (scheme.lowercased() == "https" && port == 443)
        let value = hostHeader.trimmed.lowercased()
        return value == "\(h):\(port)" || (isDefault && value == h)
    }
    static func parse(_ authority: Substring, defaultPort: Int, strictPort: Bool) -> (host: String, port: Int)? {
        var host = authority
        var portText: Substring?
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { return nil }
            host = authority[authority.index(after: authority.startIndex)..<close]
            let after = authority[authority.index(after: close)...]
            if !after.isEmpty {
                guard after.hasPrefix(":") else { return nil }
                portText = after.dropFirst()
            }
        } else if let colon = authority.lastIndex(of: ":"), strictPort || authority.firstIndex(of: ":") == colon {
            host = authority[..<colon]
            portText = authority[authority.index(after: colon)...]
        }
        guard !host.isEmpty else { return nil }
        guard let portText else { return (String(host), defaultPort) }
        guard !portText.isEmpty, let port = Int(portText) else { return nil }
        if strictPort, !(portText.allSatisfy { $0.isASCII && $0.isNumber } && (1...65_535).contains(port)) { return nil }
        return (String(host), port)
    }
}

public enum AppBundlePath {
    public static func outermostApp(ofExecutable path: String) -> String? {
        var prefix: [Substring] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: false) {
            prefix.append(component)
            if component.hasSuffix(".app"), component.count > 4 { return prefix.joined(separator: "/") }
        }
        return nil
    }
}

public struct AppStorageLayout: Equatable, Sendable {
    public let applicationSupport, caches: URL
    public var ruleAssets: URL { applicationSupport.appending(path: "RuleAssets", directoryHint: .isDirectory) }
    public var rules: URL { applicationSupport.appending(path: "Rules", directoryHint: .isDirectory) }
    public var certificateAuthority: URL { applicationSupport.appending(path: "CA", directoryHint: .isDirectory) }
    public var proxyBackup: URL { applicationSupport.appending(path: "proxy-backup.json") }
    public var bodies: URL { caches.appending(path: "Bodies", directoryHint: .isDirectory) }
    public var breakpointSpool: URL { caches.appending(path: "BreakpointSpool", directoryHint: .isDirectory) }
    public static func standard(appName: String, applicationSupportBase: URL = .applicationSupportDirectory, cachesBase: URL = .cachesDirectory) -> AppStorageLayout {
        AppStorageLayout(applicationSupport: applicationSupportBase.appending(path: appName, directoryHint: .isDirectory), caches: cachesBase.appending(path: appName, directoryHint: .isDirectory))
    }
    public static func isolated(root: URL, appName: String) -> AppStorageLayout {
        let lib = root.appending(path: "Library", directoryHint: .isDirectory)
        return standard(appName: appName, applicationSupportBase: lib.appending(path: "Application Support", directoryHint: .isDirectory), cachesBase: lib.appending(path: "Caches", directoryHint: .isDirectory))
    }
}

public struct IsolatedLaunch: Equatable, Sendable {
    public static let rootArgument = "-ProxyWomanIsolatedRoot"
    public static let portArgument = "-ProxyWomanIsolatedPort"
    public static let refusalExitCode: Int32 = 64
    public let root: URL
    public let port: Int
    public enum Rejection: String, Error, Sendable, CaseIterable {
        case repeatedArgument, portWithoutRoot, missingRoot, notAbsolute, invalidPort, notADirectory
        case notOwnedByUser, writableByOthers, notInTemporaryDirectory, homeOutsideRoot
        case malformedArgument, officialBundleIdentifier, homeOverriddenWithoutRoot, unofficialBundleWithoutRoot
    }
    public struct Context: Sendable {
        public var arguments: [String]
        public var environment: [String: String]
        public var bundleIdentifier: String?
        public var officialBundleIdentifier: String
        public var temporaryDirectories: [URL]
        public var home: URL
        public var userID: uid_t
        public init(arguments: [String], environment: [String: String], bundleIdentifier: String?, officialBundleIdentifier: String, temporaryDirectories: [URL], home: URL, userID: uid_t = getuid()) {
            self.arguments = arguments
            self.environment = environment
            self.bundleIdentifier = bundleIdentifier
            self.officialBundleIdentifier = officialBundleIdentifier
            self.temporaryDirectories = temporaryDirectories
            self.home = home
            self.userID = userID
        }
    }
    public static func parse(_ context: Context) throws(Rejection) -> IsolatedLaunch? {
        let args = context.arguments
        for arg in args.dropFirst() where arg != rootArgument && arg != portArgument {
            if arg.drop(while: { $0 == "-" }).lowercased().hasPrefix("proxywomanisolated") { throw .malformedArgument }
        }
        let rootIdx = args.indices.filter { args[$0] == rootArgument }
        let portIdx = args.indices.filter { args[$0] == portArgument }
        guard rootIdx.count <= 1, portIdx.count <= 1 else { throw .repeatedArgument }
        let isOfficial = context.bundleIdentifier?.caseInsensitiveCompare(context.officialBundleIdentifier) == .orderedSame
        guard let rIdx = rootIdx.first else {
            if !portIdx.isEmpty { throw .portWithoutRoot }
            if context.environment["CFFIXED_USER_HOME"] != nil { throw .homeOverriddenWithoutRoot }
            if context.bundleIdentifier != nil, !isOfficial { throw .unofficialBundleWithoutRoot }
            return nil
        }
        guard let rootText = value(after: rIdx, in: args) else { throw .missingRoot }
        guard rootText.hasPrefix("/") else { throw .notAbsolute }
        var port = 0
        if let pIdx = portIdx.first {
            guard let text = value(after: pIdx, in: args), text.allSatisfy(\.isASCII), let n = Int(text), (1024...65535).contains(n) else { throw .invalidPort }
            port = n
        }
        guard context.bundleIdentifier != nil, !isOfficial else { throw .officialBundleIdentifier }
        let root = resolved(URL(fileURLWithPath: rootText))
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else { throw .notADirectory }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: root.path), (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == context.userID else { throw .notOwnedByUser }
        guard let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue, perms & 0o022 == 0 else { throw .writableByOthers }
        guard context.temporaryDirectories.contains(where: { isStrictlyInside(root, resolved($0)) }) else { throw .notInTemporaryDirectory }
        let home = resolved(context.home)
        guard home == root || isStrictlyInside(home, root) else { throw .homeOutsideRoot }
        return IsolatedLaunch(root: URL(fileURLWithPath: root.path, isDirectory: true), port: port)
    }
    private static func value(after index: Int, in args: [String]) -> String? {
        let next = args.index(after: index)
        return next < args.endIndex && (!args[next].hasPrefix("-") || Int(args[next]) != nil) ? args[next] : nil
    }
    private static func resolved(_ url: URL) -> URL { URL(fileURLWithPath: url.standardizedFileURL.path).resolvingSymlinksInPath().standardizedFileURL }
    private static func isStrictlyInside(_ url: URL, _ dir: URL) -> Bool {
        let (inner, outer) = (url.pathComponents, dir.pathComponents)
        return inner.count > outer.count && Array(inner.prefix(outer.count)) == outer
    }
}

public struct PortBindRetryPolicy: Sendable, Equatable {
    public static let standard = PortBindRetryPolicy(initialDelay: .seconds(1), maxDelay: .seconds(10), maxTotalDuration: .seconds(600))
    public let initialDelay, maxDelay, maxTotalDuration: Duration
    public init(initialDelay: Duration, maxDelay: Duration, maxTotalDuration: Duration) {
        let initial = max(.zero, initialDelay)
        (self.initialDelay, self.maxDelay, self.maxTotalDuration) = (initial, max(initial, maxDelay), max(.zero, maxTotalDuration))
    }
    public func nextDelay(afterFailures failures: Int, elapsed: Duration) -> Duration? {
        guard failures >= 1, elapsed < maxTotalDuration else { return nil }
        var delay = initialDelay
        if delay > .zero {
            for _ in 0..<(failures - 1) where delay < maxDelay { delay = min(delay + delay, maxDelay) }
        }
        return min(min(delay, maxDelay), maxTotalDuration - elapsed)
    }
    public static func displaySeconds(for delay: Duration) -> Int {
        max(1, Int(delay.components.seconds + (delay.components.attoseconds >= 500_000_000_000_000_000 ? 1 : 0)))
    }
}

public enum ThemeMode: String, Codable, CaseIterable, Sendable { case system, light, dark }
public enum ContentLayout: String, Codable, CaseIterable, Sendable { case vertical, horizontal }
public enum TruncationStyle: String, Codable, CaseIterable, Sendable { case head, middle, tail }
public enum CopyFormat: String, Codable, CaseIterable, Sendable { case curl }
public enum UpstreamMode: String, Codable, CaseIterable, Sendable { case automatic, manual, direct }

public struct ManualUpstream: Codable, Equatable, Sendable {
    public var host = ""
    public var port = 7890
    public var bypass: [String] = []
    public init(host: String = "", port: Int = 7890, bypass: [String] = []) {
        self.host = host
        self.port = port
        self.bypass = bypass
    }
    public var isUsable: Bool { !host.trimmed.isEmpty && (1...65535).contains(port) }
}

public struct Preferences: Codable, Equatable, Sendable {
    public static let fontSizeRange = 10...18
    public static let conditionBodyLimitMiBRange = 1...50
    public static let conditionBodyLimitMiBPresets = [1, 8, 25, 50]
    public static let defaultConditionBodyLimitMiB = 50
    public var theme: ThemeMode = .light
    public var contentLayout: ContentLayout = .horizontal
    public var truncation: TruncationStyle = .tail
    public var upstreamMode: UpstreamMode = .automatic
    public var copyFormat: CopyFormat = .curl
    public var manualUpstream = ManualUpstream()
    public var inspector = InspectorLayout()
    public var systemBypassDomains: [String] = [], pinnedApps: [String] = [], pinnedHosts: [String] = []
    public var showMenuBarIcon = true, autoOverrideSystemProxyAtLaunch = false, autoStartRecordingAtLaunch = true
    public var autoSelectAvailablePort = false, allowLANDevices = false, alertOnQuit = true
    public var monospaced = true, wordWrap = true, showInvisibles = false, zebraRows = true, showResourceUsage = true
    public var use24HourTime = true, fullTimeFormat = false, autoRemoveOldRequests = true
    public var copyAddsProxy = false, copyPreservesOriginalHeaders = false, rulesEnabled = true, showCommentColumn = false
    public var fontSize = 12 { didSet { fontSize = min(max(fontSize, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound) } }
    public var conditionBodyLimitMiB = Preferences.defaultConditionBodyLimitMiB {
        didSet { conditionBodyLimitMiB = Self.clampConditionBodyLimitMiB(conditionBodyLimitMiB) }
    }
    public var conditionBodyBytes: Int { conditionBodyLimitMiB * 1_048_576 }
    public init() {}
    public func isPinned(app name: String) -> Bool { pinnedApps.contains(name) }
    public func isPinned(host: String) -> Bool { pinnedHosts.contains(host) }
    public mutating func setPinned(_ pinned: Bool, app name: String) { Self.set(pinned, name, in: &pinnedApps) }
    public mutating func setPinned(_ pinned: Bool, host: String) { Self.set(pinned, host, in: &pinnedHosts) }
    private static func set(_ pinned: Bool, _ name: String, in list: inout [String]) {
        if pinned { if !list.contains(name) { list.append(name) } } else { list.removeAll { $0 == name } }
    }
    public static func clampConditionBodyLimitMiB(_ value: Int) -> Int {
        min(max(value, conditionBodyLimitMiBRange.lowerBound), conditionBodyLimitMiBRange.upperBound)
    }
    private enum CodingKeys: String, CodingKey {
        case theme, contentLayout, showMenuBarIcon, truncation, autoOverrideSystemProxyAtLaunch
        case autoStartRecordingAtLaunch, autoSelectAvailablePort, alertOnQuit, fontSize, monospaced
        case wordWrap, showInvisibles, zebraRows, showResourceUsage, use24HourTime, fullTimeFormat
        case autoRemoveOldRequests, copyFormat, copyAddsProxy, copyPreservesOriginalHeaders
        case pinnedApps, pinnedHosts, rulesEnabled, showCommentColumn, inspector
        case allowLANDevices, upstreamMode, manualUpstream, systemBypassDomains, conditionBodyLimitMiB
    }
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ pairs: [(CodingKeys, WritableKeyPath<Preferences, T>)]) throws {
            for (k, kp) in pairs { if let v = try c.decodeIfPresent(T.self, forKey: k) { self[keyPath: kp] = v } }
        }
        try read([
            (.showMenuBarIcon, \.showMenuBarIcon), (.autoOverrideSystemProxyAtLaunch, \.autoOverrideSystemProxyAtLaunch),
            (.autoStartRecordingAtLaunch, \.autoStartRecordingAtLaunch), (.autoSelectAvailablePort, \.autoSelectAvailablePort),
            (.alertOnQuit, \.alertOnQuit), (.monospaced, \.monospaced), (.wordWrap, \.wordWrap), (.showInvisibles, \.showInvisibles),
            (.zebraRows, \.zebraRows), (.showResourceUsage, \.showResourceUsage), (.use24HourTime, \.use24HourTime),
            (.fullTimeFormat, \.fullTimeFormat), (.autoRemoveOldRequests, \.autoRemoveOldRequests), (.copyAddsProxy, \.copyAddsProxy),
            (.copyPreservesOriginalHeaders, \.copyPreservesOriginalHeaders), (.rulesEnabled, \.rulesEnabled),
            (.showCommentColumn, \.showCommentColumn), (.allowLANDevices, \.allowLANDevices),
        ])
        try read([(.fontSize, \.fontSize), (.conditionBodyLimitMiB, \.conditionBodyLimitMiB)])
        try read([(.pinnedApps, \.pinnedApps), (.pinnedHosts, \.pinnedHosts), (.systemBypassDomains, \.systemBypassDomains)])
        try read([(.theme, \.theme)])
        try read([(.contentLayout, \.contentLayout)])
        try read([(.truncation, \.truncation)])
        try read([(.copyFormat, \.copyFormat)])
        try read([(.upstreamMode, \.upstreamMode)])
        try read([(.manualUpstream, \.manualUpstream)])
        try read([(.inspector, \.inspector)])
    }
}

public enum ProcessFileDescriptorLimit {
    public static let defaultTarget: rlim_t = 16_384
    static func candidateLimits(current: rlim_t, hard: rlim_t, maxFilesPerProc: rlim_t?, target: rlim_t) -> [rlim_t] {
        let cap = maxFilesPerProc.flatMap { $0 > 0 ? min(hard, $0) : nil } ?? hard
        let clamped = min(target, cap)
        guard current < clamped else { return [] }
        return [clamped, rlim_t(OPEN_MAX), 4_096].reduce(into: []) { acc, v in
            if v <= clamped, v > current, acc.last.map({ v < $0 }) ?? true { acc.append(v) }
        }
    }
    @discardableResult public static func raiseIfNeeded(target: rlim_t = defaultTarget) -> rlim_t {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return 0 }
        var (val, size): (Int32, Int) = (0, MemoryLayout<Int32>.size)
        let maxPerProc = sysctlbyname("kern.maxfilesperproc", &val, &size, nil, 0) == 0 && val > 0 ? rlim_t(val) : nil
        for candidate in candidateLimits(current: limit.rlim_cur, hard: limit.rlim_max, maxFilesPerProc: maxPerProc, target: target) {
            var updated = rlimit(rlim_cur: candidate, rlim_max: limit.rlim_max)
            if setrlimit(RLIMIT_NOFILE, &updated) == 0 { return candidate }
        }
        return limit.rlim_cur
    }
}

public struct SimulatorCertificateInstaller: Sendable {
    public struct Device: Equatable, Sendable { public var udid, name, runtime: String }
    public enum Outcome: Equatable, Sendable { case installed([Device]), noBootedSimulator }
    public struct Failure: Error, Equatable, LocalizedError {
        public var message: String
        public var errorDescription: String? { message }
    }
    public typealias Run = @Sendable (_ arguments: [String]) throws -> (status: Int32, stdout: String, stderr: String)
    private let run: Run
    public init(run: @escaping Run = SimulatorCertificateInstaller.runXcrun) { self.run = run }
    public func install(certificate: URL) throws -> Outcome {
        let devices = try bootedDevices()
        guard !devices.isEmpty else { return .noBootedSimulator }
        for device in devices {
            let res = try run(["simctl", "keychain", device.udid, "add-root-cert", certificate.path])
            guard res.status == 0 else { throw Failure(message: Self.reason(res, device: device.name)) }
        }
        return .installed(devices)
    }
    func bootedDevices() throws -> [Device] {
        let res = try run(["simctl", "list", "devices", "booted", "--json"])
        guard res.status == 0 else { throw Failure(message: Self.reason(res, device: nil)) }
        return Self.parseBooted(Data(res.stdout.utf8))
    }
    static func parseBooted(_ json: Data) -> [Device] {
        struct Entry: Decodable { var udid, name, state: String }
        struct List: Decodable { var devices: [String: [Entry]] }
        guard let list = try? JSONDecoder().decode(List.self, from: json) else { return [] }
        return list.devices.keys.sorted().flatMap { runtime in
            list.devices[runtime, default: []].filter { $0.state == "Booted" }.map { Device(udid: $0.udid, name: $0.name, runtime: runtimeName(runtime)) }
        }
    }
    static func runtimeName(_ identifier: String) -> String {
        let last = identifier.split(separator: ".").last.map(String.init) ?? identifier
        guard let dash = last.firstIndex(of: "-") else { return last }
        return last[..<dash] + " " + last[last.index(after: dash)...].replacingOccurrences(of: "-", with: ".")
    }
    private static func reason(_ res: (status: Int32, stdout: String, stderr: String), device: String?) -> String {
        let text = (res.stderr.isEmpty ? res.stdout : res.stderr).trimmedLines
        let detail = text.isEmpty ? "xcrun exited with status \(res.status)" : text
        return device.map { "\($0): \(detail)" } ?? detail
    }
    public static let runXcrun: Run = { arguments in
        let process = Process()
        let (output, errors) = (Pipe(), Pipe())
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let (stdout, stderr) = (output.fileHandleForReading.readDataToEndOfFile(), errors.fileHandleForReading.readDataToEndOfFile())
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: stdout, as: UTF8.self), String(decoding: stderr, as: UTF8.self))
    }
}

public struct ThroughputMeter: Sendable {
    public struct Rate: Equatable, Sendable {
        public var up, down: Double
        public static let zero = Rate(up: 0, down: 0)
        public init(up: Double, down: Double) { (self.up, self.down) = (up, down) }
    }
    private var last: (up: Int64, down: Int64, time: TimeInterval)?
    public init() {}
    public mutating func sample(up: Int64, down: Int64, at time: TimeInterval) -> Rate {
        defer { last = (up, down, time) }
        guard let last, time > last.time, up >= last.up, down >= last.down else { return .zero }
        let elapsed = time - last.time
        return Rate(up: Double(up - last.up) / elapsed, down: Double(down - last.down) / elapsed)
    }
}
