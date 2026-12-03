import Foundation
import os

public enum CommandError: Error, Equatable { case needsAuthorization, userCancelled, launchFailed(executable: String, reason: String), failed(String) }
public protocol CommandRunner: Sendable {
    func networksetup(_ args: [String]) throws(CommandError) -> String
    func networksetupPrivileged(_ commands: [[String]]) throws(CommandError)
    func networksetupPrivileged(groups: [[[String]]]) throws(CommandError)
}
extension CommandRunner {
    public func networksetupPrivileged(groups: [[[String]]]) throws(CommandError) { try networksetupPrivileged(groups.flatMap { $0 }) }
}

public enum TerminalProxyCommand {
    public static func exportLine(host: String, port: Int) -> String {
        let url = "http://\(host.contains(":") ? "[\(host)]" : host):\(port)"
        return "export " + ["http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY"].map { "\($0)=\(url)" }.joined(separator: " ")
    }
    public static func shellQuoted(_ text: String) -> String { "'" + text.replacing("'", with: #"'\''"#) + "'" }
}

public struct ProcessCommandRunner: CommandRunner {
    static let networksetupPath = "/usr/sbin/networksetup"
    public init() {}
    public func networksetup(_ args: [String]) throws(CommandError) -> String {
        let r = try Self.run(Self.networksetupPath, args)
        if let err = Self.classify(status: r.status, stdout: r.stdout, stderr: r.stderr) { throw err }
        return r.stdout
    }
    public func networksetupPrivileged(_ commands: [[String]]) throws(CommandError) {
        if !commands.isEmpty { try runPrivileged(script: Self.privilegedScript(for: commands)) }
    }
    public func networksetupPrivileged(groups: [[[String]]]) throws(CommandError) {
        let nonEmpty = groups.filter { !$0.isEmpty }
        guard nonEmpty.count > 1 else { return try networksetupPrivileged(nonEmpty.flatMap { $0 }) }
        try runPrivileged(script: Self.privilegedScript(forGroups: nonEmpty))
    }
    private func runPrivileged(script: String) throws(CommandError) {
        let r = try Self.run("/usr/bin/osascript", ["-e", Self.appleScript(forShellScript: script)])
        if let err = Self.classifyOsascript(status: r.status, output: r.stderr + r.stdout) { throw err }
    }
    static func classify(status: Int32, stdout: String, stderr: String) -> CommandError? {
        let trimmed = [stderr, stdout].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard status != 0 || trimmed.contains(where: { $0.hasPrefix("** Error") }) else { return nil }
        let text = trimmed.filter { !$0.isEmpty }.joined(separator: "\n")
        return text.lowercased().contains("admin") ? .needsAuthorization : .failed(text)
    }
    static func classifyOsascript(status: Int32, output: String) -> CommandError? {
        guard status != 0 else { return nil }
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.contains("(-128)") ? .userCancelled : .failed(text)
    }
    static func privilegedScript(for commands: [[String]]) -> String { commands.map { ([networksetupPath] + $0.map(shellQuote)).joined(separator: " ") }.joined(separator: " && ") }
    static func privilegedScript(forGroups groups: [[[String]]]) -> String { (["fail=0"] + groups.map { "\(privilegedScript(for: $0)) || fail=1" } + ["exit $fail"]).joined(separator: "; ") }
    static func shellQuote(_ arg: String) -> String { TerminalProxyCommand.shellQuoted(arg) }
    static func appleScriptLiteral(_ text: String) -> String { text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
    static func appleScript(forShellScript script: String) -> String { "do shell script \"\(appleScriptLiteral(script))\" with administrator privileges" }
    static func run(_ executable: String, _ args: [String]) throws(CommandError) -> (status: Int32, stdout: String, stderr: String) {
        let process = Process(), outPipe = Pipe(), errPipe = Pipe()
        (process.executableURL, process.arguments, process.standardOutput, process.standardError) = (URL(fileURLWithPath: executable), args, outPipe, errPipe)
        do { try process.run() } catch { throw .launchFailed(executable: executable, reason: error.localizedDescription) }
        let errData = OSAllocatedUnfairLock(initialState: Data()), errDone = DispatchGroup()
        errDone.enter()
        DispatchQueue.global().async {
            let data = errPipe.fileHandleForReading.readDataToEndOfFile()
            errData.withLock { $0 = data }
            errDone.leave()
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        errDone.wait()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: outData, as: UTF8.self), String(decoding: errData.withLock { $0 }, as: UTF8.self))
    }
}

public enum SystemProxyError: Error, Equatable, Sendable { case invalidPort(Int), invalidBackup }
public enum RestoreOutcome: Equatable, Sendable { case nothingToRestore, restored }
public struct ProxyEndpoint: Codable, Equatable, Sendable {
    public var enabled: Bool, host: String, port: Int
    public init(enabled: Bool, host: String, port: Int) { (self.enabled, self.host, self.port) = (enabled, host, port) }
}
public struct ServiceProxySnapshot: Codable, Equatable, Sendable {
    public var service: String, web: ProxyEndpoint, secureWeb: ProxyEndpoint, bypassDomains: [String]
    public init(service: String, web: ProxyEndpoint, secureWeb: ProxyEndpoint, bypassDomains: [String]) {
        (self.service, self.web, self.secureWeb, self.bypassDomains) = (service, web, secureWeb, bypassDomains)
    }
}

enum NetworkSetupParser {
    static func services(_ output: String) -> [String] { lines(output).dropFirst().filter { !$0.hasPrefix("*") } }
    static func allServices(_ output: String) -> [String] { lines(output).dropFirst().map { $0.hasPrefix("*") ? String($0.dropFirst()) : $0 } }
    static func endpoint(_ output: String) -> ProxyEndpoint {
        var r = ProxyEndpoint(enabled: false, host: "", port: 0)
        for line in lines(output) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces), val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "Enabled": r.enabled = val.lowercased() == "yes"
            case "Server": r.host = val
            case "Port": r.port = Int(val) ?? 0
            default: break
            }
        }
        return r
    }
    static func bypassDomains(_ output: String) -> [String] { output.contains("aren't any bypass domains") ? [] : lines(output) }
    private static func lines(_ output: String) -> [String] { output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
}

struct ProxyBackup: Codable, Equatable, Sendable {
    private struct LegacyPortRange: Decodable { var lower: Int, upper: Int }
    static let legacyOwnPorts = Set(9090...9099), loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1"]
    var ownHost: String, ownPorts: Set<Int>, services: [ServiceProxySnapshot], addedBypass: [String] = []
    private enum CodingKeys: String, CodingKey { case ownHost, ownPorts, services, addedBypass }
    init(ownHost: String, ownPorts: Set<Int>, services: [ServiceProxySnapshot], addedBypass: [String] = []) {
        (self.ownHost, self.ownPorts, self.services, self.addedBypass) = (ownHost, ownPorts, services, addedBypass)
    }
    init(from decoder: any Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        (ownHost, services, addedBypass) = (
            try v.decode(String.self, forKey: .ownHost), try v.decode([ServiceProxySnapshot].self, forKey: .services),
            try v.decodeIfPresent([String].self, forKey: .addedBypass) ?? [])
        let ports: [Int]
        if let exact = try? v.decode([Int].self, forKey: .ownPorts) { ports = exact }
        else {
            let old = try v.decode(LegacyPortRange.self, forKey: .ownPorts)
            ports = [old.lower, old.upper]
        }
        guard !ports.isEmpty, ports.allSatisfy({ (1...65535).contains($0) }) else { throw SystemProxyError.invalidBackup }
        ownPorts = Set(ports)
    }
    func encode(to encoder: any Encoder) throws {
        var v = encoder.container(keyedBy: CodingKeys.self)
        try v.encode(ownHost, forKey: .ownHost)
        try v.encode(ownPorts.sorted(), forKey: .ownPorts)
        try v.encode(services, forKey: .services)
        if !addedBypass.isEmpty { try v.encode(addedBypass, forKey: .addedBypass) }
    }
    func isOurs(_ e: ProxyEndpoint) -> Bool {
        e.enabled && ownPorts.contains(e.port) && (Self.loopbackHosts.contains(e.host.lowercased()) || e.host.lowercased() == ownHost.lowercased())
    }
    static func mergedBypass(_ original: [String], adding added: [String]) -> [String] {
        var seen = Set(original.map { $0.lowercased() }), result = original
        for host in added where seen.insert(host.lowercased()).inserted { result.append(host) }
        return result
    }
    static func decode(_ data: Data) throws -> ProxyBackup {
        let dec = JSONDecoder()
        if let backup = try? dec.decode(ProxyBackup.self, from: data) { return backup }
        guard let services = try? dec.decode([ServiceProxySnapshot].self, from: data) else { throw SystemProxyError.invalidBackup }
        return ProxyBackup(ownHost: "127.0.0.1", ownPorts: legacyOwnPorts, services: services)
    }
}

public final class SystemProxyController: Sendable {
    private let runner: CommandRunner, backupURL: URL
    public init(runner: CommandRunner, backupURL: URL) { (self.runner, self.backupURL) = (runner, backupURL) }
    public var isEnabledByUs: Bool { FileManager.default.fileExists(atPath: backupURL.path) }
    public func snapshot() throws -> [ServiceProxySnapshot] {
        try NetworkSetupParser.services(try runner.networksetup(["-listallnetworkservices"])).map { s in
            ServiceProxySnapshot(
                service: s, web: NetworkSetupParser.endpoint(try runner.networksetup(["-getwebproxy", s])),
                secureWeb: NetworkSetupParser.endpoint(try runner.networksetup(["-getsecurewebproxy", s])),
                bypassDomains: NetworkSetupParser.bypassDomains(try runner.networksetup(["-getproxybypassdomains", s])))
        }
    }
    public func enable(host: String, port: Int, bypass: [String] = []) throws {
        guard (1...65535).contains(port) else { throw SystemProxyError.invalidPort(port) }
        let original: ProxyBackup, targets: [ServiceProxySnapshot]
        if let loaded = try loadBackup() {
            var existing = loaded
            existing.ownPorts.insert(port)
            if existing != loaded { try writeBackup(existing) }
            (original, targets) = (existing, onlyExisting(existing.services))
        } else {
            let services = try snapshot()
            (original, targets) = (ProxyBackup(ownHost: host, ownPorts: [port], services: services, addedBypass: bypass), services)
            try writeBackup(original)
        }
        let groups: [(service: String, commands: [[String]])] = targets.map { snap in
            var cmds = [["-setwebproxy", snap.service, host, String(port)], ["-setsecurewebproxy", snap.service, host, String(port)]]
            if !original.addedBypass.isEmpty { cmds.append(["-setproxybypassdomains", snap.service] + ProxyBackup.mergedBypass(snap.bypassDomains, adding: original.addedBypass)) }
            return (snap.service, cmds)
        }
        if let failure = apply(groups, independent: false, allowPrivileged: true).first {
            rollback(to: original)
            throw failure.error
        }
    }
    @discardableResult public func disable() throws -> RestoreOutcome {
        guard let backup = try loadBackup() else { return .nothingToRestore }
        try restore(backup, allowPrivileged: true)
        return .restored
    }
    @discardableResult public func recoverIfNeeded() throws -> RestoreOutcome { isEnabledByUs ? try disable() : .nothingToRestore }
    public func originalSettings() throws -> [ServiceProxySnapshot] { try loadBackup()?.services ?? snapshot() }
    public static func upstream(from snapshots: [ServiceProxySnapshot], ownPort: Int) -> (host: String, port: Int, bypass: [String])? { upstream(from: snapshots, ownPorts: ownPort...ownPort) }
    public static func upstream(from snapshots: [ServiceProxySnapshot], ownPorts: ClosedRange<Int>) -> (host: String, port: Int, bypass: [String])? {
        func isForeign(_ e: ProxyEndpoint) -> Bool { e.enabled && !e.host.isEmpty && !(ownPorts.contains(e.port) && ProxyBackup.loopbackHosts.contains(e.host.lowercased())) }
        if let s = snapshots.first(where: { isForeign($0.secureWeb) }) { return (s.secureWeb.host, s.secureWeb.port, s.bypassDomains) }
        if let s = snapshots.first(where: { isForeign($0.web) }) { return (s.web.host, s.web.port, s.bypassDomains) }
        return nil
    }
    private static func restoreCommands(service: String, kind: String, endpoint: ProxyEndpoint) -> [[String]] {
        var cmds: [[String]] = []
        if endpoint.enabled || !endpoint.host.isEmpty { cmds.append(["-set\(kind)", service, endpoint.host, String(endpoint.port)]) }
        if !endpoint.enabled { cmds.append(["-set\(kind)state", service, "off"]) }
        return cmds
    }
    private func apply(_ groups: [(service: String, commands: [[String]])], independent: Bool, allowPrivileged: Bool) -> [(service: String, error: CommandError)] {
        var failures: [(service: String, error: CommandError)] = [], isFirst = true
        for group in groups {
            for command in group.commands {
                let wasFirst = isFirst
                isFirst = false
                do { _ = try runner.networksetup(command) } catch {
                    if wasFirst, allowPrivileged, error == .needsAuthorization {
                        do {
                            try runner.networksetupPrivileged(groups: groups.map(\.commands))
                            return []
                        } catch { return groups.map { ($0.service, error) } }
                    }
                    failures.append((group.service, error))
                    if !independent { return failures }
                    break
                }
            }
        }
        return failures
    }
    private func onlyExisting(_ snapshots: [ServiceProxySnapshot]) -> [ServiceProxySnapshot] {
        guard let output = try? runner.networksetup(["-listallnetworkservices"]) else { return snapshots }
        let existing = Set(NetworkSetupParser.allServices(output))
        return snapshots.filter { existing.contains($0.service) }
    }
    private func restore(_ backup: ProxyBackup, allowPrivileged: Bool) throws {
        let present = onlyExisting(backup.services)
        var failures: [(service: String, error: CommandError)] = [], groups: [(service: String, commands: [[String]])] = []
        for snap in present {
            do {
                let web = NetworkSetupParser.endpoint(try runner.networksetup(["-getwebproxy", snap.service]))
                let secure = NetworkSetupParser.endpoint(try runner.networksetup(["-getsecurewebproxy", snap.service]))
                var cmds: [[String]] = []
                if backup.isOurs(web) { cmds += Self.restoreCommands(service: snap.service, kind: "webproxy", endpoint: snap.web) }
                if backup.isOurs(secure) { cmds += Self.restoreCommands(service: snap.service, kind: "securewebproxy", endpoint: snap.secureWeb) }
                if !backup.addedBypass.isEmpty {
                    let cur = NetworkSetupParser.bypassDomains(try runner.networksetup(["-getproxybypassdomains", snap.service]))
                    if cur == ProxyBackup.mergedBypass(snap.bypassDomains, adding: backup.addedBypass) {
                        cmds.append(["-setproxybypassdomains", snap.service] + (snap.bypassDomains.isEmpty ? ["Empty"] : snap.bypassDomains))
                    }
                }
                if !cmds.isEmpty { groups.append((snap.service, cmds)) }
            } catch { failures.append((snap.service, error)) }
        }
        failures += apply(groups, independent: true, allowPrivileged: allowPrivileged)
        guard let first = failures.first else { return try FileManager.default.removeItem(at: backupURL) }
        let failed = Set(failures.map(\.service))
        var remaining = backup
        remaining.services = present.filter { failed.contains($0.service) }
        try? writeBackup(remaining)
        throw first.error
    }
    private func rollback(to original: ProxyBackup) {
        do { try restore(original, allowPrivileged: false) }
        catch { if let cur = try? snapshot(), cur == original.services { try? FileManager.default.removeItem(at: backupURL) } }
    }
    private func loadBackup() throws -> ProxyBackup? {
        guard isEnabledByUs else { return nil }
        do { return try ProxyBackup.decode(Data(contentsOf: backupURL)) } catch { throw SystemProxyError.invalidBackup }
    }
    private func writeBackup(_ backup: ProxyBackup) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: backupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(backup).write(to: backupURL, options: .atomic)
    }
}
