import AppKit
import Darwin
import FlowStore
import Foundation
import Localization
import MCPKit
import os
import ProxyCore
import RulesEngine
import SystemProxy
import Testing
@testable import AppCore
@testable import ProxyWoman

private func dirTree(_ dir: URL) -> [String] {
    (FileManager.default.enumerator(atPath: dir.resolvingSymlinksInPath().path)?.compactMap { $0 as? String } ?? []).sorted()
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)), .productionChinese) struct IsolatedRuntimeTests {
    @Test func normalRefusedAndIsolatedEndToEnd() async throws {
        let runner = RecordingCommandRunner(), trust = TrustRecorder(), stdFlag = OSAllocatedUnfairLock(initialState: false)
        let normal = try AppRuntime.resolve(arguments: ["/app", "-port", "9091"], environment: ["HOME": "/Users/u"], bundleIdentifier: "dev.pwapp.mac", temporaryDirectories: [], home: URL(fileURLWithPath: "/no"), commandRunner: runner, trust: trust.operations)
        #expect(normal.isolated == nil && normal.listenPort == nil && (normal.systemProxyRunner as? RecordingCommandRunner) === runner && ObjectIdentifier(normal.settingsStorage) == ObjectIdentifier(UserDefaults.standard))
        #expect(throws: IsolatedLaunch.Rejection.notAbsolute) {
            _ = try AppRuntime.resolve(arguments: ["/app", IsolatedLaunch.rootArgument, "rel"], environment: [:], bundleIdentifier: "dev.pwapp.mac.t",
                                       temporaryDirectories: [], home: URL(fileURLWithPath: "/no"),
                                       standardLayout: { stdFlag.withLock { $0 = true }
                                           return .standard(appName: "ProxyWoman") }, commandRunner: runner, trust: trust.operations)
        }
        if case .run(let rt) = AppRuntime.startup(arguments: ["/app"], environment: [:], bundleIdentifier: "dev.pwapp.mac", temporaryDirectories: [], home: URL(fileURLWithPath: "/no"), commandRunner: runner, trust: trust.operations) { #expect(rt.isolated == nil) } else { Issue.record("refused") }

        let base = FileManager.default.temporaryDirectory.appendingPathComponent("iso-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("root", isDirectory: true), home = root.appendingPathComponent("home", isDirectory: true), fake = base.appendingPathComponent("real", isDirectory: true)
        for d in [home, fake.appendingPathComponent("Library/Application Support"), fake.appendingPathComponent("Library/Caches")] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        defer { try? FileManager.default.removeItem(at: base) }
        let cp = "dev.pwapp.mac.t12a-copy", off = "dev.pwapp.mac", fx = ["CFFIXED_USER_HOME": home.path]
        for (a, e, b, c) in [
            (["-ProxyWomanIsolatedRot", root.path], fx, cp, IsolatedLaunch.Rejection.malformedArgument), (["--ProxyWomanIsolatedRoot", root.path], fx, cp, .malformedArgument),
            (["-ProxyWomanIsolatedRoot=" + root.path], fx, cp, .malformedArgument), ([IsolatedLaunch.rootArgument], fx, cp, .missingRoot),
            (["-port", "9091"], fx, off, .homeOverriddenWithoutRoot), (["-port", "9091"], [:], cp, .unofficialBundleWithoutRoot),
            ([IsolatedLaunch.rootArgument, root.path], fx, off, .officialBundleIdentifier), ([IsolatedLaunch.rootArgument, root.path], fx, nil, .officialBundleIdentifier),
        ] as [([String], [String: String], String?, IsolatedLaunch.Rejection)] {
            if case .refuse(let r) = AppRuntime.startup(arguments: ["/app"] + a, environment: e, bundleIdentifier: b, temporaryDirectories: [base], home: home, commandRunner: runner, trust: trust.operations) {
                #expect(r.exitCode == 64 && r.rejection == c && r.message == L10n.format("isolatedMode.rejected", c.rawValue))
            } else { Issue.record("not refused: \(c)") }
        }

        let fakeBefore = dirTree(fake), rt = try makeIsolatedRuntime(in: base, runner: runner, trust: trust), origin = try await LoopbackOrigin(), m = AppModel(runtime: rt)
        await m.launch()
        let port = try #require(m.listeningPort)
        #expect(m.mcp.status == .off && m.listenHost == "127.0.0.1" && m.upstreamProxyDescription == L10n.string("appModel.direct"))
        #expect(String(decoding: try await sendRawHTTP(port: port, "GET http://127.0.0.1:\(origin.port)/iso HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\nConnection: close\r\n\r\n"), as: UTF8.self).hasSuffix("origin-ok"))
        try await pollUntil("iso") { m.store.allFlows().contains { $0.path == "/iso" } }
        let src = base.appendingPathComponent("a.txt")
        try Data("isolated-local".utf8).write(to: src)
        let asset = try await m.managedAssets.importFile(src, displayName: "iso")
        _ = try await m.rulesRepository.save(groups: [], rules: [Rule(id: UUID(), name: "l", enabled: true, order: 0, matcher: RuleMatcher(path: .exact("/local")), action: .mapLocal(MapLocalAction(assetID: asset.id, headers: [])))], expectedRevision: m.rulesRepository.provider.current().revision)
        #expect(String(decoding: try await sendRawHTTP(port: port, "GET http://127.0.0.1:\(origin.port)/local HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\nConnection: close\r\n\r\n"), as: UTF8.self).hasSuffix("isolated-local") && origin.requests.count == 1)
        m.settings.port = 23_456
        #expect(rt.settingsStorage.integer(forKey: "port") == 23_456 && !m.requestSystemProxy(true) && m.lastError == L10n.string("isolatedMode.systemProxyUnavailable"))
        await m.installCertificate()
        #expect(m.lastError == L10n.string("isolatedMode.trustUnavailable") && !m.isCATrusted)
        let next = try freeLoopbackPort()
        await m.setPort(next)
        #expect(m.listeningPort == next)
        m.shutdown()
        await origin.stop()
        let written = dirTree(root)
        #expect(runner.calls.isEmpty && trust.calls == 0 && !stdFlag.withLock { $0 } && dirTree(fake) == fakeBefore && written.contains("Library/Application Support/ProxyWoman/CA/root-ca.pem") && !written.contains { $0.contains("mcp") })
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)), .productionChinese) struct LanguageRestartTests {
    @Test func resumeMarkRestartSequenceAndScript() async throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000), st = InMemorySettingsStorage(), s = AppSettings(defaults: st)
        s.markResumeSystemProxyAfterRestart(true, now: t0)
        #expect(st.data(forKey: "preferences") == nil && s.takeResumeSystemProxyAfterRestart(now: t0 + 3) && !s.takeResumeSystemProxyAfterRestart(now: t0 + 4))
        s.markResumeSystemProxyAfterRestart(true, now: t0)
        #expect(!s.takeResumeSystemProxyAfterRestart(now: t0 + AppSettings.restartResumeWindow + 1) && st.integer(forKey: "resumeSystemProxyAfterRestart") == 0)
        for (a, r, l, e, exp) in [(false, false, true, false, false), (true, false, true, false, true), (false, true, true, false, true), (false, true, false, false, false), (false, true, true, true, false)] {
            #expect(AppModel.shouldEnableSystemProxyAtLaunch(autoOverride: a, resumeAfterRestart: r, isListening: l, isEnabled: e) == exp)
        }
        try await withIsolatedModel { m, _, base in
            let del = AppDelegate(model: m, flowList: FlowListModel(store: m.store, breakpoints: m.breakpointClient))
            var ev: [String] = []
            m.restart(using: AppRelauncher { ev.append("r")
                return { ev.append("c") } }) { ev.append("t")
                #expect(m.isRestarting && del.applicationShouldTerminate(NSApplication.shared) == .terminateNow) }
            #expect(ev == ["r", "t"] && !m.isRestarting && !m.takeRestartForTermination())
            ev = []
            m.settings.markResumeSystemProxyAfterRestart(true)
            m.restart(using: AppRelauncher { ev.append("r")
                return { ev.append("c") } }) { ev.append("t") }
            #expect(ev == ["r", "t", "c"] && !m.settings.takeResumeSystemProxyAfterRestart())
            m.restart(using: AppRelauncher { throw AppRelauncher.Failure.notAnAppBundle(path: "/x") }) {}
            #expect(m.lastError == "无法重新启动：当前不是从应用程序包运行（位置：/x）")
            let marker = base.appendingPathComponent("opened"), sh = AppRelauncher.script.replacingOccurrences(of: "/usr/bin/open", with: "/usr/bin/touch").replacingOccurrences(of: "-gt 3000", with: "-gt 2")
            func run(_ pid: Int32) throws { let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/sh")
                p.arguments = ["-c", sh, "sh", "\(pid)", marker.path]
                try p.run()
                p.waitUntilExit() }
            try run(ProcessInfo.processInfo.processIdentifier)
            #expect(!FileManager.default.fileExists(atPath: marker.path))
            let tr = Process()
            tr.executableURL = URL(fileURLWithPath: "/usr/bin/true")
            try tr.run()
            tr.waitUntilExit()
            try run(tr.processIdentifier)
            #expect(FileManager.default.fileExists(atPath: marker.path))
        }
        let hostile = "a'b\"; touch /tmp/pwned #$(id)`id`"
        #expect(AppRelauncher.openArguments(bundlePath: "/A.app", environment: ["CFFIXED_USER_HOME": "/r/h"], launchArguments: ["-x"]) == ["-n", "--env", "CFFIXED_USER_HOME=/r/h", "/A.app", "--args", "-x"])
        let hArgs = AppRelauncher.helperArguments(pid: 42, openArguments: AppRelauncher.openArguments(bundlePath: "/x/\(hostile).app", environment: ["CFFIXED_USER_HOME": hostile], launchArguments: [hostile]))
        #expect(AppRelauncher.maximumWait == 600 && !AppRelauncher.script.contains(hostile) && hArgs.dropFirst(4).joined(separator: "\n").contains(hostile))
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)), .productionChinese) struct PortBindRetryTests {
    @Test func messagesLiveRetryTimeoutAndSwitchPort() async throws {
        let msgs: [(AppModel.RetryableStartFailure, ClosedRange<Int>, Duration?, Bool, String)] = [
            (.portUnavailable, 9090...9090, nil, false, "端口 9090 已被占用，代理未能启动。"), (.portUnavailable, 9090...9090, .seconds(4), false, "端口 9090 已被占用，4 秒后重试…"),
            (.portUnavailable, 9090...9090, nil, true, "端口 9090 持续被占用（已重试 10 分钟），已放弃启动。"), (.portUnavailable, 9090...9099, .seconds(10), false, "端口 9090–9099 均已被占用，10 秒后重试…"),
            (.spoolBusy, 9090...9090, .seconds(2), false, "另一个实例尚未退出，2 秒后重试…"), (.spoolBusy, 9090...9090, nil, true, "另一个实例持续占用缓存锁（已重试 10 分钟），已放弃启动。"),
        ]
        for (f, r, d, t, exp) in msgs { #expect(AppModel.startFailureMessage(f, ports: r, retryingIn: d, timedOut: t) == exp) }
        #expect(AppModel.retryableStartFailure(ProxyServerError.portUnavailable) == .portUnavailable && AppModel.retryableStartFailure(OwnedFileError(.ioFailure, errno: EWOULDBLOCK)) == .spoolBusy && AppModel.retryableStartFailure(OwnedFileError(.ioFailure, errno: EACCES)) == nil)

        let (fd1, p1) = try bindLoopbackSocket(), (fd2, p2) = try bindLoopbackSocket()
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("pr-\(UUID().uuidString)", isDirectory: true)
        defer { Darwin.close(fd2)
            try? FileManager.default.removeItem(at: base) }
        func model(_ tag: String, _ port: Int, _ pol: PortBindRetryPolicy) throws -> AppModel {
            AppModel(runtime: try makeIsolatedRuntime(in: base.appendingPathComponent(tag), extraArgs: [IsolatedLaunch.portArgument, "\(port)"]), portBindRetryPolicy: pol)
        }
        let m1 = try model("1", p1, .init(initialDelay: .milliseconds(30), maxDelay: .milliseconds(80), maxTotalDuration: .seconds(5)))
        await m1.launch()
        #expect(m1.listeningPort == nil && m1.isRetryingPortBind && m1.portError?.contains("端口 \(p1) 已被占用") == true)
        Darwin.close(fd1)
        try await pollUntil("free") { m1.listeningPort == p1 && !m1.isRetryingPortBind }
        #expect(m1.portError == nil)
        m1.shutdown()

        let m2 = try model("2", p2, .init(initialDelay: .milliseconds(25), maxDelay: .milliseconds(50), maxTotalDuration: .milliseconds(100)))
        await m2.launch()
        try await pollUntil("giveup") { !m2.isRetryingPortBind }
        #expect(m2.listeningPort == nil && m2.portError == "端口 \(p2) 持续被占用（已重试 10 分钟），已放弃启动。")
        m2.shutdown()
        let m3 = try model("3", p2, .init(initialDelay: .seconds(5), maxDelay: .seconds(10), maxTotalDuration: .seconds(60))), fp = try freeLoopbackPort()
        await m3.launch()
        await m3.setPort(fp)
        #expect(m3.listeningPort == fp && !m3.isRetryingPortBind)
        m3.shutdown()
    }
}

@MainActor @Suite(.productionChinese) struct TrafficSettingsTests {
    @Test func trafficPolicyExtendedMCPAndUpstream() throws {
        var sample = TrafficPolicy()
        sample.allowEnabled = true
        sample.allowEntries = [TrafficFilterEntry(matcher: RuleMatcher(hostPattern: "a.com", port: 443))]
        sample.blockMode = .hide
        sample.conditions.global = .preset(.lte)
        var adv = sample
        adv.blockEntries = [TrafficFilterEntry(matcher: RuleMatcher(hostPattern: #"ads\..*"#, hostSyntax: .regex))]
        let st = InMemorySettingsStorage(), s = AppSettings(defaults: st)
        s.trafficPolicy = sample
        #expect(st.data(forKey: "trafficPolicy.extended") == nil && AppSettings(defaults: st).trafficPolicy == sample)
        s.trafficPolicy = adv
        #expect(!String(decoding: try #require(st.data(forKey: "trafficPolicy")), as: UTF8.self).contains("hostSyntax") && AppSettings(defaults: st).trafficPolicy == adv)
        st.set(try JSONEncoder().encode(TrafficPolicy()), forKey: "trafficPolicy")
        #expect(AppSettings(defaults: st).trafficPolicy == adv)
        s.trafficPolicy = sample
        #expect(st.data(forKey: "trafficPolicy.extended") == nil)
        for bad in ["not json", #"{"blockMode":"sideways"}"#, "[]"] {
            let t = InMemorySettingsStorage()
            t.set(Data(bad.utf8), forKey: "trafficPolicy")
            #expect(AppSettings(defaults: t).trafficPolicy == TrafficPolicy())
        }
        let newer = Data(#"{"schemaVersion":3,"policy":{"future":true}}"#.utf8), fst = InMemorySettingsStorage()
        fst.set(newer, forKey: "trafficPolicy.extended")
        fst.set(try JSONEncoder().encode(sample), forKey: "trafficPolicy")
        let fs = AppSettings(defaults: fst)
        fs.trafficPolicy = adv
        #expect(fst.data(forKey: "trafficPolicy.extended") == newer)

        var mcp = MCPSettings()
        mcp.enabled = true
        mcp.writeTools = [.createRule, .setRecording]
        mcp.redaction = MCPRedactionSettings(enabled: false, extraNames: ["otp"])
        s.mcp = mcp
        #expect(AppSettings(defaults: st).mcp == mcp)
        st.set(Data(#"{"enabled":true,"writeTools":["create_rule","bad"]}"#.utf8), forKey: "mcp")
        #expect(AppSettings(defaults: st).mcp.writeTools == [.createRule])
        st.set(Data("[]".utf8), forKey: "mcp")
        #expect(AppSettings(defaults: st).mcp == MCPSettings())

        let clash = ProxyEndpoint(enabled: true, host: "127.0.0.1", port: 7897), orig = [ServiceProxySnapshot(service: "Wi-Fi", web: clash, secureWeb: clash, bypassDomains: ["*.local"])]
        #expect(AppModel.upstreamProxy(for: Preferences(), original: orig, ownPorts: 9090...9090) == UpstreamProxy(host: "127.0.0.1", port: 7897, bypass: ["*.local"]))
        var p = Preferences()
        p.upstreamMode = .manual
        p.manualUpstream = ManualUpstream(host: " 10.0.0.2 ", port: 3128, bypass: ["i.test"])
        let man = AppModel.upstreamProxy(for: p, original: orig, ownPorts: 9090...9090)
        #expect(man == UpstreamProxy(host: "10.0.0.2", port: 3128, bypass: ["i.test"]) && AppModel.upstreamDescription(man, preferences: p, originalKnown: true) == "10.0.0.2:3128（手动设置）")
        p.manualUpstream = ManualUpstream(host: "", port: 3128)
        #expect(AppModel.upstreamDescription(nil, preferences: p, originalKnown: true) == "手动上游代理未填写完整，当前直连")
        p.upstreamMode = .direct
        let decPref = try JSONDecoder().decode(Preferences.self, from: Data(#"{"theme":"dark"}"#.utf8))
        #expect(AppModel.upstreamProxy(for: p, original: orig, ownPorts: 9090...9090) == nil && decPref.upstreamMode == .automatic)
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)), .productionChinese) struct ConditionBodyLimitTests {
    @Test func persistedClampingAndLiveExecute() async throws {
        try await withIsolatedModel { _, rt, base in
            var saved = Preferences()
            saved.conditionBodyLimitMiB = 8
            rt.settingsStorage.set(try JSONEncoder().encode(saved), forKey: "preferences")
            let m = AppModel(runtime: rt)
            defer { m.shutdown() }
            #expect(m.currentRulesLimits.conditionBodyBytes == 8 * 1_048_576)
            m.setConditionBodyLimitMiB(25)
            #expect(m.currentRulesLimits.conditionBodyBytes == 25 * 1_048_576)
            m.setConditionBodyLimitMiB(999)
            #expect(m.settings.preferences.conditionBodyLimitMiB == 50)
            m.setConditionBodyLimitMiB(0)
            #expect(m.settings.preferences.conditionBodyLimitMiB == 1)
            await m.rulesEditor.load()
            let rule = Rule(name: "B", conditions: ConditionGroup(mode: .all, rows: [ConditionRow(field: .responseBody, op: .contains, value: "magic-needle")]), actions: [RuleAction(.comment(CommentAction(mode: .set, text: "hit")))])
            #expect(await m.rulesEditor.commitNewRule(rule, inParent: nil))
            let url = base.appendingPathComponent("2m.txt"), payload = Data(repeating: 97, count: 2 * 1_048_576 - 12) + Data("magic-needle".utf8)
            try payload.write(to: url)
            let fid = m.store.begin { id in
                var f = Flow(id: id, startedAt: .now, scheme: "https", method: "GET", host: "a.test", port: 443, path: "/big")
                f.state = .completed
                f.statusCode = 200
                f.responseBody = .file(url, size: payload.count)
                let tgt = HTTPMessageTarget(scheme: "https", host: "a.test", port: 443, method: "GET", pathAndQuery: "/big")
                f.messages = [
                    .downstreamRequest: HTTPMessageSnapshot(boundary: .downstreamRequest, head: .request(tgt, headers: []), body: nil, bodyState: .complete, observedBytes: 0, transferState: .finished),
                    .upstreamResponse: HTTPMessageSnapshot(boundary: .upstreamResponse, head: .response(status: 200, reason: nil, headers: [HeaderField(name: "Content-Type", value: "text/plain")]),
                                                           body: HTTPBodySlice(ref: .file(url, size: payload.count), offset: 0, count: payload.count), bodyState: .complete, observedBytes: UInt64(payload.count), transferState: .finished),
                ]
                return f
            }
            let req = ExecuteRequest(rules: .allEnabled, selectedIDs: [fid], filteredIDs: [fid])
            m.setConditionBodyLimitMiB(1)
            let r1 = try #require(m.executeRunner.runNow(req, scope: .selected))
            await r1.value
            #expect(m.store.flow(fid)?.comment == nil)
            m.setConditionBodyLimitMiB(8)
            let r2 = try #require(m.executeRunner.runNow(req, scope: .selected))
            await r2.value
            #expect(m.store.flow(fid)?.comment == "hit")
        }
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)), .productionChinese) struct RulesUpgradeBannerSettingTests {
    private struct Stored: Encodable { var schemaVersion = 4, revision: UInt64 = 3, groups: [RuleGroup] = [], rules: [Rule], assets: [ManagedAsset] = [], templatesInstalled = false, migrationNotice: MigrationNotice? }
    @Test func persistenceAndBannerStates() async throws {
        let suite = "pw-b-\(UUID().uuidString)", defs = try #require(UserDefaults(suiteName: suite))
        defer { defs.removePersistentDomain(forName: suite) }
        AppSettings(defaults: defs).rulesUpgradeBannerDismissed = true
        #expect(AppSettings(defaults: defs).rulesUpgradeBannerDismissed)
        func run(_ notice: MigrationNotice?, _ fn: (AppModel, AppRuntime) async throws -> Void) async throws {
            try await withIsolatedModel { _, rt, _ in
                try FileManager.default.createDirectory(at: rt.layout.rules, withIntermediateDirectories: true)
                let rs = [Rule(id: UUID(), name: "A", enabled: true, order: 0, matcher: RuleMatcher(hostPattern: "a.test"), action: .rewriteStatus(RewriteStatusAction(status: 500)))]
                try JSONEncoder().encode(Stored(rules: rs, migrationNotice: notice)).write(to: rt.layout.rules.appendingPathComponent("rules.json"))
                let m = AppModel(runtime: rt)
                defer { m.shutdown() }
                await m.rulesEditor.load()
                try await fn(m, rt)
            }
        }
        func n(_ ack: Bool = false) -> MigrationNotice { MigrationNotice(report: MigrationReport(pairs: [MigrationPair(changeClass: .finalAction, higherRuleID: UUID(), lowerRuleID: UUID())]), migratedFromSchema: 3, acknowledged: ack) }
        try await run(nil) { m, _ in #expect(!m.showsRulesUpgradeBanner) }
        try await run(n(true)) { m, _ in #expect(!m.showsRulesUpgradeBanner) }
        try await run(n()) { m, rt in
            #expect(m.showsRulesUpgradeBanner)
            m.dismissRulesUpgradeBanner()
            #expect(!m.showsRulesUpgradeBanner && rt.settingsStorage.bool(forKey: "rulesUpgradeBannerDismissed") && m.rulesEditor.hasUnreadUpgradeNotice)
        }
        try await run(n()) { m, rt in
            await m.rulesEditor.acknowledgeUpgradeNotice()
            m.rulesEditor.reopenUpgradeNotice()
            #expect(!m.showsRulesUpgradeBanner && !rt.settingsStorage.bool(forKey: "rulesUpgradeBannerDismissed") && m.rulesEditor.showsUpgradeNotice)
        }
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)), .productionChinese) struct RepeatLaunchTests {
    @Test func eligibilityConfirmationAndMockChecks() async throws {
        func flow(_ m: String, path: String = "/i?a=1") -> Flow {
            var f = Flow(id: 11, scheme: "https", method: m, host: "api.test", port: 8443, path: path, requestHeaders: [HeaderField(name: "Accept", value: "*/*")])
            f.state = .completed
            return f
        }
        try await withIsolatedModel { m, _, _ in
            let post = flow("POST"), get = flow("GET"), tun = flow("CONNECT", path: "")
            var trunc = flow("POST"), wip = flow("GET")
            trunc.requestBodyTruncated = true
            wip.state = .inProgress
            for bad in [tun, trunc, wip] { #expect(!m.canRepeat(flow: bad))
                m.beginRepeat(flow: bad)
                #expect(m.pendingRepeat == nil) }
            m.beginRepeat(flow: post)
            let p = try #require(m.pendingRepeat)
            #expect(p.model.draft.method == "POST" && p.model.requiresConfirmation && !p.model.canStart)
            m.beginRepeat(flow: get)
            let g = try #require(m.pendingRepeat)
            #expect(g.id != p.id && !g.model.requiresConfirmation && g.model.canStart)
            var wr = get
            let tgt = HTTPMessageTarget(scheme: "https", host: "api.test", port: 8443, method: "GET", pathAndQuery: "/i?a=1")
            wr.messages = [.downstreamRequest: HTTPMessageSnapshot(boundary: .downstreamRequest, head: .request(tgt, headers: []), bodyState: .complete, transferState: .finished),
                           .downstreamResponse: HTTPMessageSnapshot(boundary: .downstreamResponse, head: .response(status: 200, reason: nil, headers: []), bodyState: .complete, transferState: .finished)]
            await m.rulesEditor.load()
            #expect(!m.canSaveResponseAsMock(flow: nil) && !m.canSaveResponseAsMock(flow: get) && m.canSaveResponseAsMock(flow: wr) && m.responseMockBlockReason(flow: tun) != nil)
        }
    }
}
