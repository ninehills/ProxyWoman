import Foundation
import Testing
import os
@testable import ProxyWomanCore

private final class FakeRunner: CommandRunner {
    struct ServiceState {
        var web: ProxyEndpoint
        var secure: ProxyEndpoint
        var bypass: [String]
    }
    struct State {
        var order: [String]
        var disabled: Set<String> = []
        var services: [String: ServiceState]
        var calls: [[String]] = []
        var privilegedGroups: [[[[String]]]] = []
    }

    private let state: OSAllocatedUnfairLock<State>
    private let failure: @Sendable ([String]) -> CommandError?
    private let privilegedFailure: CommandError?
    private let onSet: @Sendable () -> Void

    static let missing = CommandError.failed("** Error: Unable to find item in network database.")

    init(
        services: [(String, ServiceState)],
        failure: @escaping @Sendable ([String]) -> CommandError? = { _ in nil },
        privilegedFailure: CommandError? = nil,
        onSet: @escaping @Sendable () -> Void = {}
    ) {
        state = OSAllocatedUnfairLock(initialState: State(order: services.map(\.0), services: Dictionary(uniqueKeysWithValues: services)))
        self.failure = failure
        self.privilegedFailure = privilegedFailure
        self.onSet = onSet
    }

    var calls: [[String]] { state.withLock { $0.calls } }
    var setCalls: [[String]] { calls.filter { $0[0].hasPrefix("-set") } }
    var privilegedGroups: [[[[String]]]] { state.withLock { $0.privilegedGroups } }
    func service(_ name: String) -> ServiceState? { state.withLock { $0.services[name] } }
    func resetCalls() {
        state.withLock {
            $0.calls = []
            $0.privilegedGroups = []
        }
    }
    func removeService(_ name: String) {
        state.withLock {
            $0.order.removeAll { $0 == name }
            $0.services[name] = nil
        }
    }
    func disableInList(_ name: String) { state.withLock { _ = $0.disabled.insert(name) } }

    func networksetup(_ args: [String]) throws(CommandError) -> String {
        state.withLock { $0.calls.append(args) }
        if let err = failure(args) { throw err }
        if args[0].hasPrefix("-set") { onSet() }
        let res: Result<String, CommandError> = state.withLock { st in
            if args[0] == "-listallnetworkservices" {
                let rows = st.order.map { (st.disabled.contains($0) ? "*" : "") + $0 }.joined(separator: "\n")
                return .success("An asterisk (*) denotes that a network service is disabled.\n\(rows)\n")
            }
            guard let svc = st.services[args[1]] else { return .failure(Self.missing) }
            switch args[0] {
            case "-getwebproxy": return .success("Enabled: \(svc.web.enabled ? "Yes" : "No")\nServer: \(svc.web.host)\nPort: \(svc.web.port)\n")
            case "-getsecurewebproxy": return .success("Enabled: \(svc.secure.enabled ? "Yes" : "No")\nServer: \(svc.secure.host)\nPort: \(svc.secure.port)\n")
            case "-getproxybypassdomains":
                return .success(svc.bypass.isEmpty ? "There aren't any bypass domains set on \(args[1]).\n" : svc.bypass.joined(separator: "\n") + "\n")
            default:
                apply(args, to: &st)
                return .success("")
            }
        }
        return try res.get()
    }

    func networksetupPrivileged(_ commands: [[String]]) throws(CommandError) {
        try networksetupPrivileged(groups: [commands])
    }

    func networksetupPrivileged(groups: [[[String]]]) throws(CommandError) {
        state.withLock { $0.privilegedGroups.append(groups) }
        if let privilegedFailure { throw privilegedFailure }
        let failed = state.withLock { st -> Bool in
            var any = false
            for g in groups {
                for c in g {
                    guard st.services[c[1]] != nil else {
                        any = true
                        break
                    }
                    apply(c, to: &st)
                }
            }
            return any
        }
        if failed { throw Self.missing }
    }

    private func apply(_ args: [String], to st: inout State) {
        switch args[0] {
        case "-setwebproxy": st.services[args[1]]!.web = ProxyEndpoint(enabled: true, host: args[2], port: Int(args[3])!)
        case "-setsecurewebproxy": st.services[args[1]]!.secure = ProxyEndpoint(enabled: true, host: args[2], port: Int(args[3])!)
        case "-setwebproxystate": st.services[args[1]]!.web.enabled = args[2] == "on"
        case "-setsecurewebproxystate": st.services[args[1]]!.secure.enabled = args[2] == "on"
        case "-setproxybypassdomains":
            let domains = Array(args.dropFirst(2))
            st.services[args[1]]!.bypass = domains == ["Empty"] ? [] : domains
        default: break
        }
    }
}

private let clash = ProxyEndpoint(enabled: true, host: "127.0.0.1", port: 7897)
private let none = ProxyEndpoint(enabled: false, host: "", port: 0)
private let defaultBypass = ["127.0.0.1", "localhost", "*.local"]

private func withTempBackup(_ body: (URL) throws -> Void) throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sysproxy-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try body(dir.appendingPathComponent("backup.json"))
}

@Suite struct SystemProxyTests {
    @Test func parserCommandRunnerAndTerminalCommand() throws {
        let list = "An asterisk (*) denotes...\nUSB ACM 2\n*Bluetooth PAN\nWi-Fi\n"
        #expect(NetworkSetupParser.services(list) == ["USB ACM 2", "Wi-Fi"])
        #expect(NetworkSetupParser.allServices(list) == ["USB ACM 2", "Bluetooth PAN", "Wi-Fi"])
        #expect(NetworkSetupParser.endpoint("Enabled: Yes\nServer: 127.0.0.1\nPort: 7897\n") == clash)
        #expect(NetworkSetupParser.endpoint("Enabled: No\nServer: \nPort: 0\n") == none)
        #expect(NetworkSetupParser.bypassDomains("127.0.0.1\n<local>\n") == ["127.0.0.1", "<local>"])
        #expect(NetworkSetupParser.bypassDomains("There aren't any bypass domains set on Wi-Fi.\n").isEmpty)

        #expect(ProcessCommandRunner.privilegedScript(for: [["-setwebproxy", "Bob's Mac", "127.0.0.1", "9090"]])
            == "/usr/sbin/networksetup '-setwebproxy' 'Bob'\\''s Mac' '127.0.0.1' '9090'")
        #expect(ProcessCommandRunner.privilegedScript(forGroups: [[["-setwebproxy", "A", "h", "1"]], [["-setwebproxy", "B", "h", "1"]]])
            == "fail=0; /usr/sbin/networksetup '-setwebproxy' 'A' 'h' '1' || fail=1; /usr/sbin/networksetup '-setwebproxy' 'B' 'h' '1' || fail=1; exit $fail")
        #expect(ProcessCommandRunner.appleScript(forShellScript: #"echo "x" \y"#) == #"do shell script "echo \"x\" \\y" with administrator privileges"#)
        #expect(ProcessCommandRunner.classify(status: 0, stdout: "ok\n", stderr: "log") == nil)
        #expect(ProcessCommandRunner.classify(status: 0, stdout: "** Error: bad", stderr: "") == .failed("** Error: bad"))
        #expect(ProcessCommandRunner.classify(status: 1, stdout: "Requires Admin", stderr: "") == .needsAuthorization)
        #expect(ProcessCommandRunner.classifyOsascript(status: 1, output: "User canceled. (-128)") == .userCancelled)
        #expect(ProcessCommandRunner.classifyOsascript(status: 1, output: "code -1280") == .failed("code -1280"))
        let run = try ProcessCommandRunner.run("/bin/sh", ["-c", "echo out; echo err 1>&2; exit 3"])
        #expect(run.status == 3 && run.stdout == "out\n" && run.stderr == "err\n")

        #expect(TerminalProxyCommand.exportLine(host: "127.0.0.1", port: 9091)
            == "export http_proxy=http://127.0.0.1:9091 https_proxy=http://127.0.0.1:9091 HTTP_PROXY=http://127.0.0.1:9091 HTTPS_PROXY=http://127.0.0.1:9091")
        #expect(TerminalProxyCommand.exportLine(host: "::1", port: 9090).contains("http://[::1]:9090"))
        #expect(TerminalProxyCommand.shellQuoted("/tmp/it's here") == #"'/tmp/it'\''s here'"#)
    }

    @Test func enableDisableBypassRecoveryAndOwnership() throws {
        try withTempBackup { url in
            let savedBeforeSet = OSAllocatedUnfairLock<[Bool]>(initialState: [])
            let off = ProxyEndpoint(enabled: false, host: "10.0.0.5", port: 3128)
            let runner = FakeRunner(
                services: [
                    ("Wi-Fi", .init(web: clash, secure: off, bypass: defaultBypass)),
                    ("USB", .init(web: none, secure: none, bypass: [])),
                ],
                onSet: { savedBeforeSet.withLock { $0.append(FileManager.default.fileExists(atPath: url.path)) } })
            let ctl = SystemProxyController(runner: runner, backupURL: url)
            #expect(try ctl.recoverIfNeeded() == .nothingToRestore && runner.calls.isEmpty)

            let before = try ctl.snapshot()
            try ctl.enable(host: "127.0.0.1", port: 9090, bypass: ["*.apple.com", "localhost"])
            #expect(savedBeforeSet.withLock { !$0.isEmpty && $0.allSatisfy { $0 } })
            #expect(try ctl.originalSettings() == before && ctl.isEnabledByUs)
            #expect(runner.service("Wi-Fi")?.bypass == defaultBypass + ["*.apple.com"])
            #expect(runner.service("USB")?.bypass == ["*.apple.com", "localhost"])

            try ctl.enable(host: "127.0.0.1", port: 9190)
            let foreign = ProxyEndpoint(enabled: true, host: "127.0.0.1", port: 9150)
            _ = try runner.networksetup(["-setwebproxy", "Wi-Fi", foreign.host, String(foreign.port)])
            _ = try runner.networksetup(["-setproxybypassdomains", "Wi-Fi", "custom.org"])
            #expect(try ctl.disable() == .restored && !ctl.isEnabledByUs)
            #expect(runner.service("Wi-Fi")?.web == foreign)
            #expect(runner.service("Wi-Fi")?.secure == off)
            #expect(runner.service("Wi-Fi")?.bypass == ["custom.org"])
            #expect(runner.service("USB")?.bypass == [])
        }
    }

    @Test func privilegedFallbackRollbackPartialAndMissingServices() throws {
        try withTempBackup { url in
            let runner = FakeRunner(
                services: [("AAA", .init(web: clash, secure: clash, bypass: [])), ("BBB", .init(web: none, secure: none, bypass: []))],
                failure: { $0[0].hasPrefix("-set") ? .needsAuthorization : nil },
                privilegedFailure: .userCancelled)
            let ctl = SystemProxyController(runner: runner, backupURL: url)
            #expect(throws: CommandError.userCancelled) { try ctl.enable(host: "127.0.0.1", port: 9090) }
            #expect(!ctl.isEnabledByUs && runner.service("AAA")?.web == clash)
        }

        try withTempBackup { url in
            let failAAA = OSAllocatedUnfairLock(initialState: false)
            let runner = FakeRunner(
                services: [("AAA", .init(web: clash, secure: clash, bypass: [])), ("BBB", .init(web: none, secure: none, bypass: []))],
                failure: { args in args[0].hasPrefix("-set") && args[1] == "AAA" && failAAA.withLock { $0 } ? .failed("nope") : nil })
            let ctl = SystemProxyController(runner: runner, backupURL: url)
            try ctl.enable(host: "127.0.0.1", port: 9090)
            runner.disableInList("BBB")
            failAAA.withLock { $0 = true }
            #expect(throws: CommandError.failed("nope")) { try ctl.disable() }
            #expect(runner.service("BBB")?.web.enabled == false && runner.service("AAA")?.web.port == 9090)
            failAAA.withLock { $0 = false }
            #expect(try ctl.recoverIfNeeded() == .restored && runner.service("AAA")?.web == clash && !ctl.isEnabledByUs)
        }

        try withTempBackup { url in
            let deny = OSAllocatedUnfairLock(initialState: false)
            let runner = FakeRunner(
                services: [("AAA", .init(web: clash, secure: clash, bypass: [])), ("BBB", .init(web: clash, secure: clash, bypass: []))],
                failure: { args in args[0].hasPrefix("-set") && deny.withLock { $0 } ? .needsAuthorization : nil })
            let ctl = SystemProxyController(runner: runner, backupURL: url)
            try ctl.enable(host: "127.0.0.1", port: 9090)
            runner.removeService("AAA")
            deny.withLock { $0 = true }
            try ctl.disable()
            #expect(runner.privilegedGroups.first?.count == 1 && runner.service("BBB")?.web == clash && !ctl.isEnabledByUs)
        }
    }

    @Test func legacyAndCorruptBackupsAndUpstreamSelection() throws {
        try withTempBackup { url in
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let legacy = [ServiceProxySnapshot(service: "Wi-Fi", web: clash, secureWeb: none, bypassDomains: defaultBypass)]
            try JSONEncoder().encode(legacy).write(to: url)
            let ours = ProxyEndpoint(enabled: true, host: "localhost", port: 9095)
            let runner = FakeRunner(services: [("Wi-Fi", .init(web: ours, secure: ours, bypass: defaultBypass))])
            let ctl = SystemProxyController(runner: runner, backupURL: url)
            #expect(try ctl.originalSettings() == legacy && ctl.recoverIfNeeded() == .restored)
            #expect(runner.service("Wi-Fi")?.web == clash && runner.service("Wi-Fi")?.secure.enabled == false)

            let range = try ProxyBackup.decode(Data(#"{"ownHost":"127.0.0.1","ownPorts":{"lower":9090,"upper":9190},"services":[]}"#.utf8))
            #expect(range.isOurs(.init(enabled: true, host: "::1", port: 9190)))
            #expect(!range.isOurs(.init(enabled: true, host: "127.0.0.1", port: 9150)))

            try Data("not JSON".utf8).write(to: url)
            #expect(throws: SystemProxyError.invalidBackup) { try ctl.disable() }
            #expect(throws: SystemProxyError.invalidPort(0)) { try ctl.enable(host: "127.0.0.1", port: 0) }
        }

        let http = ProxyEndpoint(enabled: true, host: "10.0.0.1", port: 8080)
        let own = ProxyEndpoint(enabled: true, host: "localhost", port: 9091)
        let snaps = [ServiceProxySnapshot(service: "A", web: http, secureWeb: own, bypassDomains: ["localhost"])]
        #expect(SystemProxyController.upstream(from: snaps, ownPorts: 9090...9099)?.port == 8080)
        #expect(SystemProxyController.upstream(from: [.init(service: "A", web: clash, secureWeb: clash, bypassDomains: [])], ownPorts: 7898...7898)?.port == 7897)
        #expect(SystemProxyController.upstream(from: [.init(service: "A", web: own, secureWeb: own, bypassDomains: [])], ownPorts: 9090...9099) == nil)
    }

    @Test(arguments: ["[]", "[0]", "[-1,9090]", "[9090,65536]", "{\"lower\":0,\"upper\":9090}"])
    func invalidBackupPortsRejected(_ ports: String) {
        let data = Data("{\"ownHost\":\"127.0.0.1\",\"ownPorts\":\(ports),\"services\":[]}".utf8)
        #expect(throws: SystemProxyError.invalidBackup) { try ProxyBackup.decode(data) }
    }
}
