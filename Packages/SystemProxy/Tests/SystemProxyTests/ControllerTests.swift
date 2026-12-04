import Foundation
import Testing
import os
@testable import ProxyWomanCore

private typealias PE = ProxyEndpoint
private typealias NSP = NetworkSetupParser
private typealias PCR = ProcessCommandRunner
private typealias SPC = SystemProxyController

private final class FakeRunner: CommandRunner {
  struct Svc { var w: PE, s: PE, b: [String] = [] }
  private let st: PLock<(ord: [String], dis: Set<String>, svcs: [String: Svc], calls: [[String]], priv: [[[[String]]]])>
  private let fail: @Sendable ([String]) -> CommandError?, privFail: CommandError?, onSet: @Sendable () -> Void
  static let missing = CommandError.failed("** Error: Unable to find item in network database.")

  init(_ svcs: [(String, Svc)], fail: @escaping @Sendable ([String]) -> CommandError? = { _ in nil }, privFail: CommandError? = nil, onSet: @escaping @Sendable () -> Void = {}) {
    (st, self.fail, self.privFail, self.onSet) = (.init(initialState: (svcs.map(\.0), [], Dictionary(uniqueKeysWithValues: svcs), [], [])), fail, privFail, onSet)
  }
  var calls: [[String]] { st.withLock(\.calls) }
  var priv: [[[[String]]]] { st.withLock(\.priv) }
  func svc(_ n: String) -> Svc? { st.withLock { $0.svcs[n] } }
  func disable(_ n: String) { st.withLock { _ = $0.dis.insert(n) } }
  func remove(_ n: String) {
    st.withLock {
      $0.ord.removeAll { $0 == n }
      $0.svcs[n] = nil
    }
  }
  func networksetup(_ a: [String]) throws(CommandError) -> String {
    st.withLock { $0.calls.append(a) }
    if let e = fail(a) { throw e }
    if a[0].hasPrefix("-set") { onSet() }
    return try st.withLock { s -> Result<String, CommandError> in
      if a[0] == "-listallnetworkservices" { return .success("Header\n" + s.ord.map { (s.dis.contains($0) ? "*" : "") + $0 }.joined(separator: "\n") + "\n") }
      guard let v = s.svcs[a[1]] else { return .failure(Self.missing) }
      if a[0] == "-getwebproxy" || a[0] == "-getsecurewebproxy" {
        let e = a[0] == "-getwebproxy" ? v.w : v.s
        return .success("Enabled: \(e.enabled ? "Yes" : "No")\nServer: \(e.host)\nPort: \(e.port)\n")
      }
      if a[0] == "-getproxybypassdomains" { return .success(v.b.isEmpty ? "There aren't any bypass domains set on \(a[1]).\n" : v.b.joined(separator: "\n") + "\n") }
      apply(a, &s.svcs)
      return .success("")
    }.get()
  }
  func networksetupPrivileged(_ cs: [[String]]) throws(CommandError) { try networksetupPrivileged(groups: [cs]) }
  func networksetupPrivileged(groups gs: [[[String]]]) throws(CommandError) {
    st.withLock { $0.priv.append(gs) }
    if let privFail { throw privFail }
    let bad = st.withLock { s -> Bool in
      var miss = false
      for g in gs {
        for c in g {
          if s.svcs[c[1]] == nil {
            miss = true
            break
          }
          apply(c, &s.svcs)
        }
      }
      return miss
    }
    if bad { throw Self.missing }
  }
  private func apply(_ a: [String], _ svcs: inout [String: Svc]) {
    switch a[0] {
    case "-setwebproxy": svcs[a[1]]!.w = .init(enabled: true, host: a[2], port: Int(a[3])!)
    case "-setsecurewebproxy": svcs[a[1]]!.s = .init(enabled: true, host: a[2], port: Int(a[3])!)
    case "-setwebproxystate": svcs[a[1]]!.w.enabled = a[2] == "on"
    case "-setsecurewebproxystate": svcs[a[1]]!.s.enabled = a[2] == "on"
    case "-setproxybypassdomains": svcs[a[1]]!.b = Array(a.dropFirst(2)) == ["Empty"] ? [] : Array(a.dropFirst(2))
    default: break
    }
  }
}

private let lo = "127.0.0.1", defB = [lo, "localhost", "*.local"]
private func pe(_ on: Bool = true, _ h: String = lo, _ p: Int = 9090) -> PE { .init(enabled: on, host: h, port: p) }
private let clash = pe(true, lo, 7897), none = pe(false, "", 0)
private func withBak(
  _ svcs: [(String, FakeRunner.Svc)], fail: @escaping @Sendable ([String]) -> CommandError? = { _ in nil },
  privFail: CommandError? = nil, onSet: @escaping @Sendable (URL) -> Void = { _ in },
  _ body: (URL, FakeRunner, SPC) throws -> Void) throws {
  let d = FileManager.default.temporaryDirectory.appendingPathComponent("sp-\(UUID().uuidString)", isDirectory: true), u = d.appendingPathComponent("b.json")
  defer { try? FileManager.default.removeItem(at: d) }
  let r = FakeRunner(svcs, fail: fail, privFail: privFail, onSet: { onSet(u) })
  try body(u, r, SPC(runner: r, backupURL: u))
}

@Suite struct SystemProxyTests {
  @Test func parserRunnerTerminalAndController() throws {
    let list = "Header\nUSB ACM 2\n*Bluetooth PAN\nWi-Fi\n", run = try PCR.run("/bin/sh", ["-c", "echo out; echo err 1>&2; exit 3"])
    #expect(NSP.services(list) == ["USB ACM 2", "Wi-Fi"] && NSP.allServices(list) == ["USB ACM 2", "Bluetooth PAN", "Wi-Fi"])
    #expect(NSP.endpoint("Enabled: Yes\nServer: \(lo)\nPort: 7897\n") == clash && NSP.endpoint("Enabled: No\nServer: \nPort: 0\n") == none)
    #expect(NSP.bypassDomains("\(lo)\n<local>\n") == [lo, "<local>"] && NSP.bypassDomains("There aren't any bypass domains set on Wi-Fi.\n").isEmpty)
    #expect(PCR.privilegedScript(for: [["-setwebproxy", "Bob's Mac", lo, "9090"]]) == "/usr/sbin/networksetup '-setwebproxy' 'Bob'\\''s Mac' '\(lo)' '9090'")
    #expect(PCR.privilegedScript(forGroups: [[["-setwebproxy", "A", "h", "1"]], [["-setwebproxy", "B", "h", "1"]]])
      == "fail=0; /usr/sbin/networksetup '-setwebproxy' 'A' 'h' '1' || fail=1; /usr/sbin/networksetup '-setwebproxy' 'B' 'h' '1' || fail=1; exit $fail")
    #expect(PCR.appleScript(forShellScript: #"echo "x" \y"#) == #"do shell script "echo \"x\" \\y" with administrator privileges"#)
    for (st, so, se, exp): (Int32, String, String, CommandError?) in [(0, "ok\n", "log", nil), (0, "** Error: bad", "", .failed("** Error: bad")), (1, "Requires Admin", "", .needsAuthorization)] {
      #expect(PCR.classify(status: st, stdout: so, stderr: se) == exp)
    }
    #expect(PCR.classifyOsascript(status: 1, output: "User canceled. (-128)") == .userCancelled && PCR.classifyOsascript(status: 1, output: "code -1280") == .failed("code -1280"))
    #expect(run.status == 3 && run.stdout == "out\n" && run.stderr == "err\n")
    let exp = "export http_proxy=http://\(lo):9091 https_proxy=http://\(lo):9091 HTTP_PROXY=http://\(lo):9091 HTTPS_PROXY=http://\(lo):9091"
    #expect(TerminalProxyCommand.exportLine(host: lo, port: 9091) == exp && TerminalProxyCommand.exportLine(host: "::1", port: 9090).contains("http://[::1]:9090"))
    #expect(TerminalProxyCommand.shellQuoted("/tmp/it's here") == #"'/tmp/it'\''s here'"#)

    let saved = PLock<[Bool]>(initialState: []), off = pe(false, "10.0.0.5", 3128)
    try withBak([("Wi-Fi", .init(w: clash, s: off, b: defB)), ("USB", .init(w: none, s: none))], onSet: { u in saved.withLock { $0.append(FileManager.default.fileExists(atPath: u.path)) } }) { _, r, ctl in
      #expect(try ctl.recoverIfNeeded() == .nothingToRestore && r.calls.isEmpty)
      let before = try ctl.snapshot()
      try ctl.enable(host: lo, port: 9090, bypass: ["*.apple.com", "localhost"])
      #expect(try saved.withLock { !$0.isEmpty && $0.allSatisfy { $0 } } && ctl.originalSettings() == before && ctl.isEnabledByUs)
      #expect(r.svc("Wi-Fi")?.b == defB + ["*.apple.com"] && r.svc("USB")?.b == ["*.apple.com", "localhost"])
      try ctl.enable(host: lo, port: 9190)
      let fg = pe(true, lo, 9150)
      _ = try r.networksetup(["-setwebproxy", "Wi-Fi", fg.host, "\(fg.port)"])
      _ = try r.networksetup(["-setproxybypassdomains", "Wi-Fi", "custom.org"])
      #expect(try ctl.disable() == .restored && !ctl.isEnabledByUs && r.svc("Wi-Fi")?.w == fg && r.svc("Wi-Fi")?.s == off && r.svc("Wi-Fi")?.b == ["custom.org"] && r.svc("USB")?.b == [])
    }

    let pair: [(String, FakeRunner.Svc)] = [("AAA", .init(w: clash, s: clash)), ("BBB", .init(w: none, s: none))]
    try withBak(pair, fail: { $0[0].hasPrefix("-set") ? .needsAuthorization : nil }, privFail: .userCancelled) { _, r, ctl in
      #expect(throws: CommandError.userCancelled) { try ctl.enable(host: lo, port: 9090) }
      #expect(!ctl.isEnabledByUs && r.svc("AAA")?.w == clash)
    }
    let flag = PLock(initialState: false)
    try withBak(pair, fail: { $0[0].hasPrefix("-set") && $0[1] == "AAA" && flag.withLock { $0 } ? .failed("nope") : nil }) { _, r, ctl in
      try ctl.enable(host: lo, port: 9090)
      r.disable("BBB")
      flag.withLock { $0 = true }
      #expect(throws: CommandError.failed("nope")) { try ctl.disable() }
      #expect(r.svc("BBB")?.w.enabled == false && r.svc("AAA")?.w.port == 9090)
      flag.withLock { $0 = false }
      #expect(try ctl.recoverIfNeeded() == .restored && r.svc("AAA")?.w == clash && !ctl.isEnabledByUs)
    }
    try withBak([("AAA", .init(w: clash, s: clash)), ("BBB", .init(w: clash, s: clash))], fail: { $0[0].hasPrefix("-set") && flag.withLock { $0 } ? .needsAuthorization : nil }) { _, r, ctl in
      try ctl.enable(host: lo, port: 9090)
      r.remove("AAA")
      flag.withLock { $0 = true }
      try ctl.disable()
      #expect(r.priv.first?.count == 1 && r.svc("BBB")?.w == clash && !ctl.isEnabledByUs)
    }

    let ours = pe(true, "localhost", 9095)
    try withBak([("Wi-Fi", .init(w: ours, s: ours, b: defB))]) { u, r, ctl in
      try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
      let leg = [ServiceProxySnapshot(service: "Wi-Fi", web: clash, secureWeb: none, bypassDomains: defB)]
      try JSONEncoder().encode(leg).write(to: u)
      #expect(try ctl.originalSettings() == leg && ctl.recoverIfNeeded() == .restored && r.svc("Wi-Fi")?.w == clash && r.svc("Wi-Fi")?.s.enabled == false)
      let rng = try ProxyBackup.decode(Data(#"{"ownHost":"127.0.0.1","ownPorts":{"lower":9090,"upper":9190},"services":[]}"#.utf8))
      #expect(rng.isOurs(pe(true, "::1", 9190)) && !rng.isOurs(pe(true, lo, 9150)))
      try Data("bad".utf8).write(to: u)
      #expect(throws: SystemProxyError.invalidBackup) { try ctl.disable() }
      #expect(throws: SystemProxyError.invalidPort(0)) { try ctl.enable(host: lo, port: 0) }
    }
    let http = pe(true, "10.0.0.1", 8080), own = pe(true, "localhost", 9091)
    for (w, s, r, exp): (PE, PE, ClosedRange<Int>, Int?) in [(http, own, 9090...9099, 8080), (clash, clash, 7898...7898, 7897), (own, own, 9090...9099, nil)] {
      #expect(SPC.upstream(from: [.init(service: "A", web: w, secureWeb: s, bypassDomains: [])], ownPorts: r)?.port == exp)
    }
  }

  @Test(arguments: ["[]", "[0]", "[-1,9090]", "[9090,65536]", "{\"lower\":0,\"upper\":9090}"])
  func invalidBackupPortsRejected(_ ps: String) {
    #expect(throws: SystemProxyError.invalidBackup) { try ProxyBackup.decode(Data("{\"ownHost\":\"\(lo)\",\"ownPorts\":\(ps),\"services\":[]}".utf8)) }
  }
}
