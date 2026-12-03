import AppKit
import FlowStore
import Foundation
import Localization
import os
import RulesEngine
import Testing
@testable import AppCore

@MainActor @Suite(.productionChinese) struct ShellAndUtilitiesTests {
    private func publishWS(_ store: FlowStore, _ token: WebSocketSessionToken, _ id: UInt64, kind: WebSocketEventKind = .text, bytes: Data? = nil) throws {
        let stamp = try #require(store.webSocketCaptureStamp(token: token))
        var row = WebSocketEventMetadata(id: id, order: .init(ingressSequence: stamp.ingressSequence, offset: 0), direction: .clientToServer, kind: kind)
        row.completedAt = Date()
        row.utf8 = .valid
        let data = bytes ?? Data(String(id).utf8)
        row.decodedBytes = UInt64(data.count)
        let cell = try #require(store.makeWebSocketAccumulator(token: token, eventID: id, epoch: stamp.epoch, kind: .application))
        #expect(cell.append(data, expectedEpoch: stamp.epoch))
        #expect(store.publishWebSocket(.init(metadata: row, stamp: stamp, application: cell.take(kind: .application, complete: true, truncated: false)), token: token, captureEpoch: stamp.epoch) == .accepted)
    }

    @Test func webSocketViewModelHubAndSlot() async throws {
        let store = FlowStore(bodyDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let flowID = store.begin { Flow(id: $0, scheme: "http", method: "GET", host: "ws.test", port: 80, path: "/ws") }
        let token = try #require(store.beginWebSocket(flowID: flowID, handshake: .init()))
        for id in 1...250 { try publishWS(store, token, UInt64(id), kind: id == 240 ? .ping : .text) }

        let hub = WebSocketInvalidationHub(store: store)
        defer { hub.stop() }
        let slot = WebSocketDetailModelSlot()
        let model = slot.activate(store: store, hub: hub, token: token)
        #expect(slot.activate(store: store, hub: hub, token: token) === model)
        #expect(hub.sourceSubscriptionCount == 1)

        await model.load(after: nil)
        #expect(model.page.count == 200 && model.page.last?.id == 250)
        model.select(eventID: 250)
        await model.waitForPreparation()
        #expect(model.prepared?.text == "250" && model.validatedPreview() != nil)

        model.userDidScroll()
        #expect(!model.autoFollow)
        model.setFilters(directions: [.clientToServer, .serverToClient], kinds: [.ping])
        await model.load(after: nil)
        #expect(model.page.map(\.id) == [240] && model.prepared == nil)

        store.clear()
        await model.load(after: nil)
        #expect(model.unavailable && model.page.isEmpty)
        slot.deactivate()
        #expect(slot.model == nil)
        #expect(WebSocketDetailModelSlot.observesInvalidations(makeFlow(status: 101)))
        #expect(!WebSocketDetailModelSlot.observesInvalidations(makeFlow(status: 200)))
    }

    @Test func appInfrastructurePreferencesIsolatedLaunchAndTools() throws {
        #expect(AppBundlePath.outermostApp(ofExecutable: "/Apps/Foo.app/Contents/Helpers/Bar.app/Contents/MacOS/Bar") == "/Apps/Foo.app")
        #expect(AppBundlePath.outermostApp(ofExecutable: "/usr/bin/curl") == nil)

        let tmp = FileManager.default.temporaryDirectory
        let root = tmp.appendingPathComponent("pw-iso-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let okCtx = IsolatedLaunch.Context(
            arguments: ["PW", IsolatedLaunch.rootArgument, root.path, IsolatedLaunch.portArgument, "18080"],
            environment: [:], bundleIdentifier: "com.test.pw.iso", officialBundleIdentifier: "com.pw.app",
            temporaryDirectories: [tmp], home: root)
        let parsed = try IsolatedLaunch.parse(okCtx)
        #expect(parsed?.port == 18080)
        let isoLayout = AppStorageLayout.isolated(root: root, appName: "PW")
        #expect(isoLayout.rules.path.hasPrefix(root.path))

        var badOfficial = okCtx
        badOfficial.bundleIdentifier = "com.pw.app"
        #expect(throws: IsolatedLaunch.Rejection.officialBundleIdentifier) { _ = try IsolatedLaunch.parse(badOfficial) }
        var normalCtx = okCtx
        normalCtx.arguments = ["PW"]
        normalCtx.bundleIdentifier = "com.pw.app"
        #expect(try IsolatedLaunch.parse(normalCtx) == nil)
        var nearMiss = normalCtx
        nearMiss.arguments = ["PW", "-ProxyWomanIsolatedFoo"]
        #expect(throws: IsolatedLaunch.Rejection.malformedArgument) { _ = try IsolatedLaunch.parse(nearMiss) }

        #expect(PortBindRetryPolicy.standard.nextDelay(afterFailures: 1, elapsed: .zero) == .seconds(1))
        #expect(PortBindRetryPolicy.standard.nextDelay(afterFailures: 5, elapsed: .zero) == .seconds(10))
        #expect(PortBindRetryPolicy.standard.nextDelay(afterFailures: 1, elapsed: .seconds(600)) == nil)
        #expect(PortBindRetryPolicy.displaySeconds(for: .milliseconds(200)) == 1)

        var prefs = Preferences()
        prefs.fontSize = 99
        prefs.conditionBodyLimitMiB = 999
        prefs.setPinned(true, app: "Safari")
        prefs.setPinned(true, app: "Safari")
        prefs.setPinned(true, host: "a.test")
        #expect(prefs.fontSize == 18 && prefs.conditionBodyLimitMiB == 50 && prefs.pinnedApps == ["Safari"] && prefs.isPinned(host: "a.test"))
        let encoded = try JSONEncoder().encode(prefs)
        #expect(try JSONDecoder().decode(Preferences.self, from: encoded) == prefs)
        let partial = try JSONDecoder().decode(Preferences.self, from: Data("{\"fontSize\":2,\"inspector\":{\"width\":9999,\"tab\":\"unknown\"}}".utf8))
        #expect(partial.fontSize == 10 && partial.inspector.width == 760 && partial.inspector.tab == .requestDetails)

        #expect(!ProcessFileDescriptorLimit.candidateLimits(current: 256, hard: 16_384, maxFilesPerProc: 12_000, target: 16_384).isEmpty)
        #expect(ProcessFileDescriptorLimit.candidateLimits(current: 16_384, hard: 16_384, maxFilesPerProc: nil, target: 16_384).isEmpty)

        let simJSON = "{\"devices\":{\"com.apple.CoreSimulator.SimRuntime.iOS-18-2\":[{\"udid\":\"U1\",\"name\":\"iPhone\",\"state\":\"Booted\"}]}}"
        let calls = OSAllocatedUnfairLock<[[String]]>(initialState: [])
        let installer = SimulatorCertificateInstaller(run: { args in
            calls.withLock { $0.append(args) }
            return args[1] == "list" ? (0, simJSON, "") : (0, "", "")
        })
        if case .installed(let devs) = try installer.install(certificate: URL(fileURLWithPath: "/tmp/ca.pem")) {
            #expect(devs.count == 1 && devs[0].runtime == "iOS 18.2" && calls.withLock { $0.count } == 2)
        } else { Issue.record("expected installed") }

        var meter = ThroughputMeter()
        #expect(meter.sample(up: 100, down: 200, at: 1) == .zero)
        #expect(meter.sample(up: 300, down: 600, at: 3) == ThroughputMeter.Rate(up: 100, down: 200))
        #expect(meter.sample(up: 100, down: 600, at: 4) == .zero)
    }

    @Test func flowHelpersFormattingQuickFilterRawMessageAndReplay() {
        let store = makeStore()
        let fid = store.begin { makeFlow(id: $0, headers: [HeaderField(name: "Content-Type", value: "text/plain")], body: Data("hi".utf8), responseBody: Data("ok".utf8)) }
        let flow = store.flow(fid)!
        let cmds = FlowAnnotationCommands(store: store)
        cmds.mark(MarkPalette.presets[0], flowID: fid)
        #expect(cmds.markCustom(hex: "#112233", flowID: fid) && !cmds.markCustom(hex: "bad", flowID: fid))
        cmds.setComment("note", flowID: fid)
        let marked = store.flow(fid)!
        #expect(FlowAnnotationPresentation.tooltip(for: marked)?.contains("note") == true)
        cmds.clearMark(flowID: fid)

        var failed = makeFlow(id: 2, status: nil, state: .failed("reset"))
        failed.note = "reset"
        let diag = FlowDiagnostics(flow: failed)
        #expect(diag.failure == "reset" && diag.note == nil)
        #expect(FlowIndicators.ssl(of: makeFlow(method: "CONNECT", state: .tunnel)) == .tunnel)
        #expect(FlowIndicators.ssl(of: makeFlow(scheme: "https")) == .decrypted)
        #expect(FlowTableLayout.urlWidth(viewport: 1000, fixedColumns: 400, spacing: 20) == 580)

        let date = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(Formatting.time(date, use24Hour: true, full: false, timeZone: TimeZone(secondsFromGMT: 0)!).contains(":"))
        #expect(Formatting.size(nil) == "–" && Formatting.size(2048).contains("2"))
        #expect(Formatting.duration(0.25) == "250 ms" && Formatting.rate(0) == "0 KB/s")

        var tr = HTTPTransportMetadata()
        tr.downstreamRequest = .http2
        tr.downstreamResponse = .http2
        tr.downstreamStreamID = 3
        #expect(HTTPTransportPresentation.summary(tr).contains("HTTP/2"))

        var filter = FlowFilter()
        let sel = QuickFilter.toggling(.json, in: QuickFilter.toggling(.https, in: [.all]))
        QuickFilter.apply(sel, to: &filter)
        #expect(QuickFilter.selection(from: filter) == [.https, .json])
        QuickFilter.apply([.all], to: &filter)
        #expect(filter.protocols.isEmpty && filter.contentKinds.isEmpty)

        var h2Flow = makeFlow(headers: [HeaderField(name: "X-A", value: "1")], body: Data("abc".utf8), responseBody: Data([0x00, 0x01, 0xFF]))
        h2Flow.transport.downstreamRequest = .http2
        h2Flow.requestTrailers = [HeaderField(name: "X-T", value: "9")]
        let rawReq = RawMessage.request(h2Flow)
        #expect(rawReq.contains("X-A: 1") && rawReq.contains("X-T: 9"))
        #expect(!RawMessage.response(h2Flow).isEmpty)
        #expect(RawMessagePresentationKey(flow: h2Flow, isRequest: true) == RawMessagePresentationKey(flow: h2Flow, isRequest: true))

        #expect((try? ReplayEligibility.evaluate(flow: flow).get()) != nil)
        let big = makeFlow(body: Data(repeating: 0x41, count: 2 * 1024 * 1024))
        if case .failure(.bodyTooLarge) = ReplayEligibility.evaluate(flow: big) {} else { Issue.record("expected bodyTooLarge") }
        if case .importable = ComposeImportEligibility.evaluate(flow: big, boundary: .downstreamRequest) {} else { Issue.record("expected importable") }
    }

    @Test func shellStyleNavigationSourceBarAndMetrics() {
        let f1 = makeFlow(id: 1)
        let f2 = makeFlow(id: 2)
        let f3 = makeFlow(id: 3)
        #expect(FlowDisplayOrder.pausedFirst([f1, f2, f3], paused: [3, 1, 3]).map(\.id) == [3, 1, 2])
        #expect(FlowOverviewPresentation.sections(for: f1, ruleName: { _ in nil }).count == 4)

        var persisted: [InspectorLayout] = []
        let shell = MainShellModel(inspector: InspectorLayout(), persist: { persisted.append($0) })
        shell.selectTab(.overview)
        shell.setWidth(500)
        shell.toggleCollapsed()
        shell.setSourceBarVisible(false)
        #expect(shell.inspector.tab == .overview && shell.inspector.width == 500 && shell.inspector.isCollapsed && !shell.inspector.sourceBarVisible && persisted.count == 4)
        shell.showRules()
        #expect(shell.page == .traffic && shell.inspector.tab == .rules && !shell.inspector.isCollapsed)
        #expect(InspectorTabStripPolicy.showsTitle(selected: true) && !InspectorTabStripPolicy.showsTitle(selected: false))

        let shortcuts = ShellCommand.allCases.compactMap(ShellShortcuts.shortcut(for:))
        #expect(shortcuts.count == ShellCommand.allCases.count && Set(shortcuts).count == shortcuts.count)
        #expect(SettingsPage.trafficControl.matches("允许") || SettingsPage.https.matches("SSL"))

        var filter = FlowFilter()
        SourceBarItem.undecryptedHost("a.test").apply(to: &filter)
        #expect(SourceBarItem.item(for: filter) == .undecryptedHost("a.test"))
        var tally = SourceBarTally()
        let connect = makeFlow(id: 9, method: "CONNECT", host: "t.test", state: .tunnel)
        tally.apply(FlowChange(cleared: false, removed: [], upserted: [f1, connect]), previous: { _ in nil })
        #expect(tally.allCount == 2 && tally.undecryptedCount == 1 && tally.undecryptedHosts.first?.name == "t.test")

        let navRows = [
            SidebarNavigationRow(id: "g", canExpand: true, isExpanded: false),
            SidebarNavigationRow(id: "c", parent: "g"),
        ]
        #expect(SidebarNavigation.action(.right, selected: "g", rows: navRows) == .expand("g", true))
        #expect(SidebarNavigation.action(.down, selected: "g", rows: navRows) == .select("c"))

        #expect(StatusBadge.of(makeFlow(status: 204)).tone == .success)
        #expect(StatusBadge.of(makeFlow(status: 500)).tone == .failure)
        #expect(StatusBadge.of(makeFlow(status: nil, state: .inProgress)).tone == .pending)
        #expect(StatusClass.failed.title() == L10n.string("statusBadge.failed"))

        for token in ShellStyle.Token.allCases { _ = ShellStyle.nsColor(token) }
        #expect(MarkPalette.presets.count == 8 && MarkPalette.preset(forHex: "#ff3b30")?.name == .red)
        #expect(MarkPalette.darkHex(forLightHex: "#123456").hasPrefix("#"))
        #expect(RuleBuilderMetrics.fieldColumnWidth() >= RuleBuilderMetrics.fieldColumnMinimum)
        #expect(SettingsMetrics.sidebarWidth() >= SettingsMetrics.sidebarMinimum)
        #expect(TableHeaderMetrics.columnWidth(minimum: 60, title: "Status") >= 60)
    }
}
