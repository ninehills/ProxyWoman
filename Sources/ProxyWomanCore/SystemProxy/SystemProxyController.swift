import Foundation

private typealias NSP = NetworkSetupParser
typealias SPSnap = ServiceProxySnapshot
typealias SPEP = ProxyEndpoint
typealias SPCErr = CommandError
enum CommandError: Error, Equatable { case needsAuthorization, userCancelled, launchFailed(executable: String, reason: String), failed(String) }
protocol CommandRunner: Sendable {
  func networksetup(_ args: [String]) throws(SPCErr) -> String
  func networksetupPrivileged(_ commands: [[String]]) throws(SPCErr)
  func networksetupPrivileged(groups: [[[String]]]) throws(SPCErr)
}
extension CommandRunner { func networksetupPrivileged(groups: [[[String]]]) throws(SPCErr) { try networksetupPrivileged(groups.flatMap { $0 }) } }
enum TerminalProxyCommand {
  static func exportLine(host: String, port: Int) -> String { "export " + ["http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY"].map { "\($0)=http://\(host.bracketedHost):\(port)" }.joined(separator: " ") }
  static func shellQuoted(_ text: String) -> String { "'" + text.replacing("'", with: #"'\''"#) + "'" }
}
struct ProcessCommandRunner: CommandRunner {
  static let networksetupPath = "/usr/sbin/networksetup"
  func networksetup(_ args: [String]) throws(SPCErr) -> String {
    let r = try Self.run(Self.networksetupPath, args)
    if let err = Self.classify(status: r.status, stdout: r.stdout, stderr: r.stderr) { throw err }
    return r.stdout
  }
  func networksetupPrivileged(_ cmds: [[String]]) throws(SPCErr) { if !cmds.isEmpty { try runPriv(Self.privilegedScript(for: cmds)) } }
  func networksetupPrivileged(groups: [[[String]]]) throws(SPCErr) {
    let g = groups.filter { !$0.isEmpty }
    try g.count > 1 ? runPriv(Self.privilegedScript(forGroups: g)) : networksetupPrivileged(g.flatMap { $0 })
  }
  private func runPriv(_ s: String) throws(SPCErr) {
    let r = try Self.run("/usr/bin/osascript", ["-e", Self.appleScript(forShellScript: s)])
    if let err = Self.classifyOsascript(status: r.status, output: r.stderr + r.stdout) { throw err }
  }
  static func classify(status: Int32, stdout: String, stderr: String) -> SPCErr? {
    let ps = [stderr, stdout].map(\.trimmed)
    guard status != 0 || ps.contains(where: { $0.hasPrefix("** Error") }) else { return nil }
    let t = ps.filter { !$0.isEmpty }.joined(separator: "\n")
    return t.lwr.contains("admin") ? .needsAuthorization : .failed(t)
  }
  static func classifyOsascript(status: Int32, output: String) -> SPCErr? { status == 0 ? nil : (output.trimmed.contains("(-128)") ? .userCancelled : .failed(output.trimmed)) }
  static func privilegedScript(for cmds: [[String]]) -> String { cmds.map { ([networksetupPath] + $0.map(TerminalProxyCommand.shellQuoted)).joined(separator: " ") }.joined(separator: " && ") }
  static func privilegedScript(forGroups gs: [[[String]]]) -> String { (["fail=0"] + gs.map { "\(privilegedScript(for: $0)) || fail=1" } + ["exit $fail"]).joined(separator: "; ") }
  static func appleScript(forShellScript s: String) -> String { "do shell script \"\(s.replacing("\\", with: "\\\\").replacing("\"", with: "\\\""))\" with administrator privileges" }
  static func run(_ exe: String, _ args: [String]) throws(SPCErr) -> (status: Int32, stdout: String, stderr: String) {
    let p = Process(), out = Pipe(), err = Pipe(), eb = PLock(initialState: Data()), g = DispatchGroup()
    (p.executableURL, p.arguments, p.standardOutput, p.standardError) = (URL(fileURLWithPath: exe), args, out, err)
    do { try p.run() } catch { throw .launchFailed(executable: exe, reason: error.localizedDescription) }
    g.enter()
    DispatchQueue.global().async {
      eb.withLock { $0 = err.fileHandleForReading.readDataToEndOfFile() }
      g.leave()
    }
    let od = out.fileHandleForReading.readDataToEndOfFile()
    g.wait()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: od, as: UTF8.self), String(decoding: eb.withLock { $0 }, as: UTF8.self))
  }
}
enum SystemProxyError: Error, Equatable, Sendable { case invalidPort(Int), invalidBackup }
enum RestoreOutcome: Equatable, Sendable { case nothingToRestore, restored }
struct ProxyEndpoint: Codable, Equatable, Sendable { var enabled: Bool, host: String, port: Int }
struct ServiceProxySnapshot: Codable, Equatable, Sendable { var service: String, web: ProxyEndpoint, secureWeb: ProxyEndpoint, bypassDomains: [String] }
enum NetworkSetupParser {
  static func services(_ s: String) -> [String] { lines(s).dropFirst().filter { !$0.hasPrefix("*") } }
  static func allServices(_ s: String) -> [String] { lines(s).dropFirst().map { $0.hasPrefix("*") ? String($0.dropFirst()) : $0 } }
  static func endpoint(_ s: String) -> SPEP {
    let kv = Dictionary(lines(s).compactMap { l -> (String, String)? in l.firstIndex(of: ":").map { (l[..<$0].trimmed, l[l.index(after: $0)...].trimmed) } }, uniquingKeysWith: { _, b in b })
    return SPEP(enabled: kv["Enabled"]?.lwr == "yes", host: kv["Server"] ?? "", port: kv["Port"].flatMap(Int.init) ?? 0)
  }
  static func bypassDomains(_ s: String) -> [String] { s.contains("aren't any bypass domains") ? [] : lines(s) }
  private static func lines(_ s: String) -> [String] { s.split(whereSeparator: \.isNewline).map(\.trimmed).filter { !$0.isEmpty } }
}
struct ProxyBackup: Equatable, Sendable, Codable {
  static let legacyOwnPorts = Set(9090...9099), loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1"]
  var ownHost: String, ownPorts: Set<Int>, services: [SPSnap], addedBypass: [String] = []
  private struct LegacyRange: Decodable { var lower: Int, upper: Int }
  private enum CodingKeys: String, CodingKey { case ownHost, ownPorts, services, addedBypass }
  init(ownHost: String, ownPorts: Set<Int>, services: [SPSnap], addedBypass: [String] = []) { (self.ownHost, self.ownPorts, self.services, self.addedBypass) = (ownHost, ownPorts, services, addedBypass) }
  init(from dec: any Decoder) throws {
    let v = try dec.container(keyedBy: CodingKeys.self)
    (ownHost, services, addedBypass) = (try v.decode(String.self, forKey: .ownHost), try v.decode([SPSnap].self, forKey: .services), try v.decodeIfPresent([String].self, forKey: .addedBypass) ?? [])
    let ps = (try? v.decode([Int].self, forKey: .ownPorts)) ?? (try? v.decode(LegacyRange.self, forKey: .ownPorts)).map { [$0.lower, $0.upper] } ?? []
    guard !ps.isEmpty, ps.allSatisfy({ (1...65535).contains($0) }) else { throw SystemProxyError.invalidBackup }
    ownPorts = Set(ps)
  }
  func encode(to enc: any Encoder) throws {
    var v = enc.container(keyedBy: CodingKeys.self)
    try v.encode(ownHost, forKey: .ownHost)
    try v.encode(ownPorts.sorted(), forKey: .ownPorts)
    try v.encode(services, forKey: .services)
    if !addedBypass.isEmpty { try v.encode(addedBypass, forKey: .addedBypass) }
  }
  func isOurs(_ e: SPEP) -> Bool { e.enabled && ownPorts.contains(e.port) && (Self.loopbackHosts.contains(e.host.lwr) || e.host.lwr == ownHost.lwr) }
  static func mergedBypass(_ orig: [String], adding add: [String]) -> [String] {
    var seen = Set(orig.map { $0.lwr })
    return orig + add.filter { seen.insert($0.lwr).inserted }
  }
  static func decode(_ data: Data) throws -> ProxyBackup {
    let d = JSONDecoder()
    if let b = try? d.decode(ProxyBackup.self, from: data) { return b }
    guard let s = try? d.decode([SPSnap].self, from: data) else { throw SystemProxyError.invalidBackup }
    return ProxyBackup(ownHost: "127.0.0.1", ownPorts: legacyOwnPorts, services: s)
  }
}
final class SystemProxyController: Sendable {
  private let runner: CommandRunner, backupURL: URL
  init(runner: CommandRunner, backupURL: URL) { (self.runner, self.backupURL) = (runner, backupURL) }
  var isEnabledByUs: Bool { FileManager.default.fileExists(atPath: backupURL.path) }
  private func ns(_ a: [String]) throws(SPCErr) -> String { try runner.networksetup(a) }
  func snapshot() throws -> [SPSnap] {
    try NSP.services(try ns(["-listallnetworkservices"])).map {
      .init(service: $0, web: NSP.endpoint(try ns(["-getwebproxy", $0])),
        secureWeb: NSP.endpoint(try ns(["-getsecurewebproxy", $0])), bypassDomains: NSP.bypassDomains(try ns(["-getproxybypassdomains", $0])))
    }
  }
  func enable(host: String, port: Int, bypass: [String] = []) throws {
    guard (1...65535).contains(port) else { throw SystemProxyError.invalidPort(port) }
    let orig: ProxyBackup, targets: [SPSnap]
    if var ex = try loadBackup() {
      if ex.ownPorts.insert(port).inserted { try writeBackup(ex) }
      (orig, targets) = (ex, onlyExisting(ex.services))
    } else {
      let svcs = try snapshot()
      (orig, targets) = (ProxyBackup(ownHost: host, ownPorts: [port], services: svcs, addedBypass: bypass), svcs)
      try writeBackup(orig)
    }
    let gs = targets.map { s in
      let bp = orig.addedBypass.isEmpty ? [] : [["-setproxybypassdomains", s.service] + ProxyBackup.mergedBypass(s.bypassDomains, adding: orig.addedBypass)]
      return (s.service, [["-setwebproxy", s.service, host, "\(port)"], ["-setsecurewebproxy", s.service, host, "\(port)"]] + bp)
    }
    if let fail = apply(gs, false, true).first {
      do { try restore(orig, false) } catch { if (try? snapshot()) == orig.services { try? FileManager.default.removeItem(at: backupURL) } }
      throw fail.1
    }
  }
  @discardableResult func disable() throws -> RestoreOutcome {
    guard let b = try loadBackup() else { return .nothingToRestore }
    try restore(b, true)
    return .restored
  }
  @discardableResult func recoverIfNeeded() throws -> RestoreOutcome { isEnabledByUs ? try disable() : .nothingToRestore }
  func originalSettings() throws -> [SPSnap] { try loadBackup()?.services ?? snapshot() }
  static func upstream(from snaps: [SPSnap], ownPort: Int) -> (host: String, port: Int, bypass: [String])? { upstream(from: snaps, ownPorts: ownPort...ownPort) }
  static func upstream(from snaps: [SPSnap], ownPorts: ClosedRange<Int>) -> (host: String, port: Int, bypass: [String])? {
    func foreign(_ e: SPEP) -> Bool { e.enabled && !e.host.isEmpty && !(ownPorts.contains(e.port) && ProxyBackup.loopbackHosts.contains(e.host.lwr)) }
    return snaps.first(where: { foreign($0.secureWeb) }).map { ($0.secureWeb.host, $0.secureWeb.port, $0.bypassDomains) } ?? snaps.first(where: { foreign($0.web) }).map { ($0.web.host, $0.web.port, $0.bypassDomains) }
  }
  private static func restoreCmds(_ svc: String, _ k: String, _ ep: SPEP) -> [[String]] { (ep.enabled || !ep.host.isEmpty ? [["-set\(k)", svc, ep.host, "\(ep.port)"]] : []) + (ep.enabled ? [] : [["-set\(k)state", svc, "off"]]) }
  private func apply(_ gs: [(String, [[String]])], _ indep: Bool, _ priv: Bool) -> [(String, SPCErr)] {
    var fails: [(String, SPCErr)] = [], first = true
    for g in gs {
      for cmd in g.1 {
        let isFirst = first
        first = false
        do { _ = try ns(cmd) } catch {
          if isFirst, priv, error == .needsAuthorization {
            do {
              try runner.networksetupPrivileged(groups: gs.map(\.1))
              return []
            } catch { return gs.map { ($0.0, error) } }
          }
          fails.append((g.0, error))
          if !indep { return fails }
          break
        }
      }
    }
    return fails
  }
  private func onlyExisting(_ snaps: [SPSnap]) -> [SPSnap] {
    guard let out = try? ns(["-listallnetworkservices"]) else { return snaps }
    let ex = Set(NSP.allServices(out))
    return snaps.filter { ex.contains($0.service) }
  }
  private func restore(_ b: ProxyBackup, _ priv: Bool) throws {
    let pres = onlyExisting(b.services)
    var fails: [(String, SPCErr)] = [], gs: [(String, [[String]])] = []
    for s in pres {
      do {
        var cmds: [[String]] = []
        if b.isOurs(NSP.endpoint(try ns(["-getwebproxy", s.service]))) { cmds += Self.restoreCmds(s.service, "webproxy", s.web) }
        if b.isOurs(NSP.endpoint(try ns(["-getsecurewebproxy", s.service]))) { cmds += Self.restoreCmds(s.service, "securewebproxy", s.secureWeb) }
        if !b.addedBypass.isEmpty, NSP.bypassDomains(try ns(["-getproxybypassdomains", s.service])) == ProxyBackup.mergedBypass(s.bypassDomains, adding: b.addedBypass) {
          cmds.append(["-setproxybypassdomains", s.service] + (s.bypassDomains.isEmpty ? ["Empty"] : s.bypassDomains))
        }
        if !cmds.isEmpty { gs.append((s.service, cmds)) }
      } catch { fails.append((s.service, error)) }
    }
    fails += apply(gs, true, priv)
    guard let first = fails.first else { return try FileManager.default.removeItem(at: backupURL) }
    var rem = b
    rem.services = pres.filter { Set(fails.map(\.0)).contains($0.service) }
    try? writeBackup(rem)
    throw first.1
  }
  private func loadBackup() throws -> ProxyBackup? {
    guard isEnabledByUs else { return nil }
    do { return try ProxyBackup.decode(Data(contentsOf: backupURL)) } catch { throw SystemProxyError.invalidBackup }
  }
  private func writeBackup(_ b: ProxyBackup) throws {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    try FileManager.default.createDirectory(at: backupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try enc.encode(b).write(to: backupURL, options: .atomic)
  }
}
