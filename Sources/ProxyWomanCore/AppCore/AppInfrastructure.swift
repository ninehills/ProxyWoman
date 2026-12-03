import Darwin
import Foundation
import Localization

typealias HdrField = HeaderField
typealias HdrRow = HeaderFieldRow
typealias MsgTarget = HTTPMessageTarget
typealias MsgHead = HTTPMessageHead
typealias MsgDir = HTTPMessageDirection
typealias HTTPBound = HTTPMessageBoundary
typealias ActKind = ActionKind
typealias ActField = ActionField
typealias ActType = ActionType
typealias ActDraft = ActionDraft
typealias RLim = RulesLimits
typealias RAct = RuleAction
typealias DraftIss = RuleDraftIssue
typealias CField = ConditionField
typealias COp = ConditionOperator
typealias CGrp = ConditionGroup
typealias CRow = ConditionRow
typealias CMode = ConditionGroup.Mode
typealias BPTok = BreakpointTicketToken
typealias BPSnap = BreakpointTicketSnapshot
typealias BPEdit = BreakpointEditorModel
typealias BPClient = BreakpointClient
typealias CmpBody = ComposeDraftBody
typealias CmpIss = ComposeDraftIssue
typealias CmpReq = ComposeOutgoingRequest
typealias CmpSnap = ComposeResponseSnapshot
typealias RepOpts = RepeatOptions

func tr(_ k: String) -> String { L10n.string(k) }
func tr(_ k: String, _ a: CVarArg...) -> String { L10n.localizer.format(k, arguments: a) }
func rtr(_ k: String) -> String { L10n.string("rules.\(k)") }
func rtr(_ k: String, _ a: CVarArg...) -> String { L10n.localizer.format("rules.\(k)", arguments: a) }
func eqCI(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
extension String {
  var nilIfEmpty: String? { isEmpty ? nil : self }
  var trimmed: String { trimmingCharacters(in: .whitespaces) }
  var trimmedLines: String { trimmingCharacters(in: .whitespacesAndNewlines) }
  var low: String { lowercased() }
}
extension Sequence where Element == Rule { var referencedAssetIDs: Set<UUID> { Set(flatMap { $0.actions.compactMap { if case .returnFile(let l) = $0.kind { l.assetID } else { nil } } }) } }
extension Sequence where Element == HdrRow { var fields: [HdrField] { map { .init(name: $0.name, value: $0.value) } } }
extension Sequence where Element == HdrField { var rows: [HdrRow] { map { .init(name: $0.name, value: $0.value) } } }
extension Collection where Element: Identifiable {
  func byID(_ id: Element.ID) -> Element? { first { $0.id == id } }
  func idx(_ id: Element.ID) -> Index? { firstIndex { $0.id == id } }
}
func runDetached<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
  let t = Task.detached(priority: .userInitiated) {
    try Task.checkCancellation()
    return try await work()
  }
  return try await withTaskCancellationHandler { try await t.value } onCancel: { t.cancel() }
}
enum HTTPAuthority {
  static func defaultPort(scheme s: String) -> Int { s.low == "https" ? 443 : 80 }
  static func bracketed(_ h: String) -> String { h.contains(":") && !h.hasPrefix("[") ? "[\(h)]" : h }
  static func origin(scheme: String, host: String, port: Int, lowercasingScheme lo: Bool = true) -> String {
    let s = lo ? scheme.low : scheme, l = s.low
    return "\(s)://\(bracketed(host))\(port == defaultPort(scheme: l) && (l == "http" || l == "https") ? "" : ":\(port)")"
  }
  static func accepts(hostHeader: String, scheme: String, host: String, port: Int) -> Bool {
    let h = bracketed(host).low, v = hostHeader.trimmed.low, s = scheme.low
    return v == "\(h):\(port)" || (((s == "http" && port == 80) || (s == "https" && port == 443)) && v == h)
  }
  static func parse(_ auth: Substring, defaultPort dp: Int, strictPort sp: Bool) -> (host: String, port: Int)? {
    var (h, pTxt): (Substring, Substring?) = (auth, nil)
    if auth.hasPrefix("[") {
      guard let cl = auth.firstIndex(of: "]") else { return nil }
      h = auth[auth.index(after: auth.startIndex)..<cl]
      let rest = auth[auth.index(after: cl)...]
      if !rest.isEmpty {
        guard rest.hasPrefix(":") else { return nil }
        pTxt = rest.dropFirst()
      }
    } else if let c = auth.lastIndex(of: ":"), sp || auth.firstIndex(of: ":") == c { (h, pTxt) = (auth[..<c], auth[auth.index(after: c)...]) }
    guard !h.isEmpty else { return nil }
    guard let pTxt else { return (String(h), dp) }
    guard !pTxt.isEmpty, let p = Int(pTxt), !sp || (pTxt.allSatisfy { $0.isASCII && $0.isNumber } && (1...65_535).contains(p)) else { return nil }
    return (String(h), p)
  }
}
enum AppBundlePath {
  static func outermostApp(ofExecutable path: String) -> String? {
    let ps = path.split(separator: "/", omittingEmptySubsequences: false)
    return ps.firstIndex { $0.hasSuffix(".app") && $0.count > 4 }.map { ps[...$0].joined(separator: "/") }
  }
}
struct AppStorageLayout: Equatable {
  let applicationSupport, caches: URL
  static func dir(_ b: URL, _ n: String) -> URL { b.appending(path: n, directoryHint: .isDirectory) }
  var ruleAssets: URL { Self.dir(applicationSupport, "RuleAssets") }
  var rules: URL { Self.dir(applicationSupport, "Rules") }
  var certificateAuthority: URL { Self.dir(applicationSupport, "CA") }
  var proxyBackup: URL { applicationSupport.appending(path: "proxy-backup.json") }
  var bodies: URL { Self.dir(caches, "Bodies") }
  var breakpointSpool: URL { Self.dir(caches, "BreakpointSpool") }
  static func standard(appName n: String, applicationSupportBase a: URL = .applicationSupportDirectory, cachesBase c: URL = .cachesDirectory) -> Self {
    .init(applicationSupport: dir(a, n), caches: dir(c, n))
  }
  static func isolated(root: URL, appName: String) -> Self {
    let lib = dir(root, "Library")
    return standard(appName: appName, applicationSupportBase: dir(lib, "Application Support"), cachesBase: dir(lib, "Caches"))
  }
}
struct IsolatedLaunch: Equatable {
  static let rootArgument = "-ProxyWomanIsolatedRoot", portArgument = "-ProxyWomanIsolatedPort", refusalExitCode: Int32 = 64
  let root: URL, port: Int
  enum Rejection: String, Error, CaseIterable {
    case repeatedArgument, portWithoutRoot, missingRoot, notAbsolute, invalidPort, notADirectory, notOwnedByUser
    case writableByOthers, notInTemporaryDirectory, homeOutsideRoot, malformedArgument, officialBundleIdentifier, homeOverriddenWithoutRoot, unofficialBundleWithoutRoot
  }
  struct Context {
    var arguments: [String], environment: [String: String]
    var bundleIdentifier: String?
    var officialBundleIdentifier: String, temporaryDirectories: [URL], home: URL, userID: uid_t = getuid()
  }
  static func parse(_ c: Context) throws(Rejection) -> Self? {
    let a = c.arguments, fm = FileManager.default
    if a.dropFirst().contains(where: { $0 != rootArgument && $0 != portArgument && $0.drop(while: { $0 == "-" }).lowercased().hasPrefix("proxywomanisolated") }) { throw .malformedArgument }
    let (ri, pi) = (a.indices.filter { a[$0] == rootArgument }, a.indices.filter { a[$0] == portArgument })
    guard ri.count <= 1, pi.count <= 1 else { throw .repeatedArgument }
    let off = c.bundleIdentifier.map { eqCI($0, c.officialBundleIdentifier) } == true
    guard let r0 = ri.first else {
      if !pi.isEmpty { throw .portWithoutRoot }
      if c.environment["CFFIXED_USER_HOME"] != nil { throw .homeOverriddenWithoutRoot }
      if c.bundleIdentifier != nil, !off { throw .unofficialBundleWithoutRoot }
      return nil
    }
    func val(_ i: Int) -> String? { i + 1 < a.count && (!a[i + 1].hasPrefix("-") || Int(a[i + 1]) != nil) ? a[i + 1] : nil }
    func res(_ u: URL) -> URL { URL(fileURLWithPath: u.standardizedFileURL.path).resolvingSymlinksInPath().standardizedFileURL }
    func inside(_ x: URL, _ y: URL) -> Bool { x.pathComponents.count > y.pathComponents.count && x.pathComponents.starts(with: y.pathComponents) }
    guard let rTxt = val(r0) else { throw .missingRoot }
    guard rTxt.hasPrefix("/") else { throw .notAbsolute }
    var port = 0
    if let p0 = pi.first {
      guard let t = val(p0), t.allSatisfy(\.isASCII), let n = Int(t), (1024...65535).contains(n) else { throw .invalidPort }
      port = n
    }
    guard c.bundleIdentifier != nil, !off else { throw .officialBundleIdentifier }
    let root = res(URL(fileURLWithPath: rTxt))
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else { throw .notADirectory }
    guard let at = try? fm.attributesOfItem(atPath: root.path), (at[.ownerAccountID] as? NSNumber)?.uint32Value == c.userID else { throw .notOwnedByUser }
    guard let pm = (at[.posixPermissions] as? NSNumber)?.intValue, pm & 0o022 == 0 else { throw .writableByOthers }
    guard c.temporaryDirectories.contains(where: { inside(root, res($0)) }) else { throw .notInTemporaryDirectory }
    let home = res(c.home)
    guard home == root || inside(home, root) else { throw .homeOutsideRoot }
    return .init(root: URL(fileURLWithPath: root.path, isDirectory: true), port: port)
  }
}
struct PortBindRetryPolicy: Equatable {
  static let standard = Self(initialDelay: .seconds(1), maxDelay: .seconds(10), maxTotalDuration: .seconds(600))
  let initialDelay, maxDelay, maxTotalDuration: Duration
  init(initialDelay: Duration, maxDelay: Duration, maxTotalDuration: Duration) {
    let i = max(.zero, initialDelay)
    (self.initialDelay, self.maxDelay, self.maxTotalDuration) = (i, max(i, maxDelay), max(.zero, maxTotalDuration))
  }
  func nextDelay(afterFailures f: Int, elapsed: Duration) -> Duration? {
    guard f >= 1, elapsed < maxTotalDuration else { return nil }
    var d = initialDelay
    if d > .zero { for _ in 0..<(f - 1) where d < maxDelay { d = min(d + d, maxDelay) } }
    return min(min(d, maxDelay), maxTotalDuration - elapsed)
  }
  static func displaySeconds(for d: Duration) -> Int { max(1, Int(d.components.seconds + (d.components.attoseconds >= 500_000_000_000_000_000 ? 1 : 0))) }
}
enum ThemeMode: String, Codable, CaseIterable { case system, light, dark }
enum ContentLayout: String, Codable, CaseIterable { case vertical, horizontal }
enum TruncationStyle: String, Codable, CaseIterable { case head, middle, tail }
enum CopyFormat: String, Codable, CaseIterable { case curl }
enum UpstreamMode: String, Codable, CaseIterable { case automatic, manual, direct }
struct ManualUpstream: Codable, Equatable {
  var host = "", port = 7890, bypass: [String] = []
  var isUsable: Bool { !host.trimmed.isEmpty && (1...65535).contains(port) }
}
protocol DefVal {
  associatedtype V: Codable & Equatable & Sendable
  static var v: V { get }
  static func norm(_ x: V) -> V
}
extension DefVal { static func norm(_ x: V) -> V { x } }
@propertyWrapper struct Def<P: DefVal>: Codable, Equatable, Sendable {
  var wrappedValue: P.V { didSet { wrappedValue = P.norm(wrappedValue) } }
  init(wrappedValue: P.V = P.v) { self.wrappedValue = P.norm(wrappedValue) }
  init(from d: Decoder) throws { wrappedValue = P.norm(try P.V(from: d)) }
  func encode(to e: Encoder) throws { try wrappedValue.encode(to: e) }
}
extension KeyedDecodingContainer {
  func decode<P: DefVal>(_ t: Def<P>.Type, forKey k: Key) throws -> Def<P> { try decodeIfPresent(t, forKey: k) ?? Def() }
}
struct Preferences: Codable, Equatable {
  enum DT: DefVal { static let v = true }
  enum DF: DefVal { static let v = false }
  enum DS: DefVal { static let v: [String] = [] }
  enum DTheme: DefVal { static let v = ThemeMode.light }
  enum DLayout: DefVal { static let v = ContentLayout.horizontal }
  enum DTrunc: DefVal { static let v = TruncationStyle.tail }
  enum DUp: DefVal { static let v = UpstreamMode.automatic }
  enum DCopy: DefVal { static let v = CopyFormat.curl }
  enum DMan: DefVal { static let v = ManualUpstream() }
  enum DInsp: DefVal { static let v = InspectorLayout() }
  enum DFont: DefVal {
    static let v = 12
    static func norm(_ x: Int) -> Int { min(max(x, 10), 18) }
  }
  enum DLim: DefVal {
    static let v = 50
    static func norm(_ x: Int) -> Int { min(max(x, 1), 50) }
  }
  static let fontSizeRange = 10...18, conditionBodyLimitMiBRange = 1...50, conditionBodyLimitMiBPresets = [1, 8, 25, 50], defaultConditionBodyLimitMiB = 50
  @Def<DTheme> var theme
  @Def<DLayout> var contentLayout
  @Def<DTrunc> var truncation
  @Def<DUp> var upstreamMode
  @Def<DCopy> var copyFormat
  @Def<DMan> var manualUpstream
  @Def<DInsp> var inspector
  @Def<DS> var systemBypassDomains
  @Def<DS> var pinnedApps
  @Def<DS> var pinnedHosts
  @Def<DT> var showMenuBarIcon
  @Def<DF> var autoOverrideSystemProxyAtLaunch
  @Def<DT> var autoStartRecordingAtLaunch
  @Def<DF> var autoSelectAvailablePort
  @Def<DF> var allowLANDevices
  @Def<DT> var alertOnQuit
  @Def<DT> var monospaced
  @Def<DT> var wordWrap
  @Def<DF> var showInvisibles
  @Def<DT> var zebraRows
  @Def<DT> var showResourceUsage
  @Def<DT> var use24HourTime
  @Def<DF> var fullTimeFormat
  @Def<DT> var autoRemoveOldRequests
  @Def<DF> var copyAddsProxy
  @Def<DF> var copyPreservesOriginalHeaders
  @Def<DT> var rulesEnabled
  @Def<DF> var showCommentColumn
  @Def<DFont> var fontSize
  @Def<DLim> var conditionBodyLimitMiB
  var conditionBodyBytes: Int { conditionBodyLimitMiB * 1_048_576 }
  init() {}
  func isPinned(app n: String) -> Bool { pinnedApps.contains(n) }
  func isPinned(host: String) -> Bool { pinnedHosts.contains(host) }
  mutating func setPinned(_ on: Bool, app n: String) { Self.pin(on, n, &pinnedApps) }
  mutating func setPinned(_ on: Bool, host: String) { Self.pin(on, host, &pinnedHosts) }
  static func pin(_ on: Bool, _ n: String, _ ls: inout [String]) { if on { if !ls.contains(n) { ls.append(n) } } else { ls.removeAll { $0 == n } } }
  static func clampConditionBodyLimitMiB(_ v: Int) -> Int { min(max(v, 1), 50) }
}
enum ProcessFileDescriptorLimit {
  static let defaultTarget: rlim_t = 16_384
  static func candidateLimits(current: rlim_t, hard: rlim_t, maxFilesPerProc: rlim_t?, target: rlim_t) -> [rlim_t] {
    let cap = min(target, maxFilesPerProc.flatMap { $0 > 0 ? min(hard, $0) : nil } ?? hard)
    guard current < cap else { return [] }
    return [cap, rlim_t(OPEN_MAX), 4_096].reduce(into: []) { a, v in if v <= cap, v > current, a.last.map({ v < $0 }) ?? true { a.append(v) } }
  }
  @discardableResult static func raiseIfNeeded(target: rlim_t = defaultTarget) -> rlim_t {
    var lim = rlimit(), v: Int32 = 0, sz = MemoryLayout<Int32>.size
    guard getrlimit(RLIMIT_NOFILE, &lim) == 0 else { return 0 }
    let cap = sysctlbyname("kern.maxfilesperproc", &v, &sz, nil, 0) == 0 && v > 0 ? rlim_t(v) : nil
    for c in candidateLimits(current: lim.rlim_cur, hard: lim.rlim_max, maxFilesPerProc: cap, target: target) {
      var u = rlimit(rlim_cur: c, rlim_max: lim.rlim_max)
      if setrlimit(RLIMIT_NOFILE, &u) == 0 { return c }
    }
    return lim.rlim_cur
  }
}
struct SimulatorCertificateInstaller: Sendable {
  struct Device: Equatable { var udid, name, runtime: String }
  enum Outcome: Equatable { case installed([Device]), noBootedSimulator }
  struct Failure: Error, Equatable, LocalizedError {
    var message: String
    var errorDescription: String? { message }
  }
  typealias Run = @Sendable (_ arguments: [String]) throws -> (status: Int32, stdout: String, stderr: String)
  let run: Run
  init(run: @escaping Run = runXcrun) { self.run = run }
  func install(certificate: URL) throws -> Outcome {
    let devs = try bootedDevices()
    guard !devs.isEmpty else { return .noBootedSimulator }
    for d in devs {
      let r = try run(["simctl", "keychain", d.udid, "add-root-cert", certificate.path])
      guard r.status == 0 else { throw Failure(message: Self.reason(r, d.name)) }
    }
    return .installed(devs)
  }
  func bootedDevices() throws -> [Device] {
    let r = try run(["simctl", "list", "devices", "booted", "--json"])
    guard r.status == 0 else { throw Failure(message: Self.reason(r, nil)) }
    return Self.parseBooted(Data(r.stdout.utf8))
  }
  static func parseBooted(_ json: Data) -> [Device] {
    struct E: Decodable { var udid, name, state: String }
    struct L: Decodable { var devices: [String: [E]] }
    guard let l = try? JSONDecoder().decode(L.self, from: json) else { return [] }
    return l.devices.keys.sorted().flatMap { rt in l.devices[rt, default: []].filter { $0.state == "Booted" }.map { .init(udid: $0.udid, name: $0.name, runtime: runtimeName(rt)) } }
  }
  static func runtimeName(_ id: String) -> String {
    let last = id.split(separator: ".").last.map(String.init) ?? id
    return last.firstIndex(of: "-").map { last[..<$0] + " " + last[last.index(after: $0)...].replacingOccurrences(of: "-", with: ".") } ?? last
  }
  static func reason(_ r: (status: Int32, stdout: String, stderr: String), _ dev: String?) -> String {
    let t = (r.stderr.isEmpty ? r.stdout : r.stderr).trimmedLines, d = t.isEmpty ? "xcrun exited with status \(r.status)" : t
    return dev.map { "\($0): \(d)" } ?? d
  }
  static let runXcrun: Run = { args in
    let (p, out, err) = (Process(), Pipe(), Pipe())
    (p.executableURL, p.arguments, p.standardOutput, p.standardError, p.standardInput) = (URL(fileURLWithPath: "/usr/bin/xcrun"), args, out, err, FileHandle.nullDevice)
    try p.run()
    let (so, se) = (out.fileHandleForReading.readDataToEndOfFile(), err.fileHandleForReading.readDataToEndOfFile())
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: so, as: UTF8.self), String(decoding: se, as: UTF8.self))
  }
}
struct ThroughputMeter {
  struct Rate: Equatable {
    var up, down: Double
    static let zero = Self(up: 0, down: 0)
  }
  var last: (up: Int64, down: Int64, t: TimeInterval)?
  init() {}
  mutating func sample(up: Int64, down: Int64, at t: TimeInterval) -> Rate {
    defer { last = (up, down, t) }
    guard let last, t > last.t, up >= last.up, down >= last.down else { return .zero }
    let dt = t - last.t
    return .init(up: Double(up - last.up) / dt, down: Double(down - last.down) / dt)
  }
}
