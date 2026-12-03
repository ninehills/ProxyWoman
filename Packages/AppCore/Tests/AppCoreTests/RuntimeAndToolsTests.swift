import AppKit
@testable import ProxyWomanCore
import Foundation
import Localization
import os
import Testing

private final class MockBP: BPClient {
  let st = OSAllocatedUnfairLock(initialState: (list: [BPSnap](), bodies: [UUID: BreakpointBodyPreview](), cancelled: [Set<Int>]()))
  func tickets() async -> [BPSnap] { st.withLock(\.list) }
  func changes() -> AsyncStream<UInt64> { AsyncStream { $0.finish() } }
  func loadBody(_ t: BPTok, maxBytes: Int) async throws -> BreakpointBodyPreview {
    guard let p = st.withLock({ $0.bodies[t.id] }) else { throw CocoaError(.fileNoSuchFile) }
    return p
  }
  func perform(_ c: BreakpointClientCommand) async -> BreakpointClientResult { .accepted }
  func replaceBodyFromFile(_ t: BPTok, url: URL) async throws -> BreakpointImportedBody { .init(id: UUID(), size: 8, fileName: url.lastPathComponent) }
  func setAdmission(enabled: Bool, cancelExisting: Bool) async {}
  func cancelTickets(forFlows ids: Set<Int>) async { st.withLock { $0.cancelled.append(ids) } }
}
private func ticket(_ fid: Int = 1, _ dir: MsgDir = .request, _ ph: BreakpointTicketPhase = .pausedBody, dl: Double = 9e9) -> BPSnap {
  let h: MsgHead = dir == .request
    ? .request(.init(scheme: "https", host: "a.test", port: 443, method: "POST", pathAndQuery: "/i"), headers: [hdr("Content-Type", "text/plain")])
    : .response(status: 200, reason: "OK", headers: [])
  return .init(
    token: .init(id: UUID(), generation: 1, revision: 1), flowID: fid, direction: dir, originalHead: h, effectiveHead: h, isLocalRoute: false, isCompose: false,
    mode: .fullBody, phase: ph, matchedAt: ts(100), deadline: ts(dl), matchedRuleIDs: [], matchedRuleCount: 1, bodyLength: 5, bodyTooLargeToCollect: false)
}
private final class MockCompose: ComposeClient {
  let fail: Bool
  init(fail: Bool = false) { self.fail = fail }
  func send(_ req: CmpReq) async -> ComposeOutcome {
    fail ? .init(flowID: nil, failure: .init(code: "e", message: "boom"), delivery: .notSent)
      : .init(flowID: 1, response: .init(status: 200, reason: "OK", headers: [], body: utf("ok"), bodyBytes: 2, truncated: false, trailers: []), delivery: .answered)
  }
  func cancel(_ id: UUID) {}
}
private final class MockFiles: ComposeBodyFiles {
  let discarded = OSAllocatedUnfairLock(initialState: [UUID]())
  func importFile(_ url: URL, displayName: String) async throws -> ComposeBodyFile { .init(assetID: UUID(), displayName: displayName, size: 10) }
  func importStream(expectedSize: Int64, displayName: String, read: @escaping @Sendable (Int64, Int) async throws -> Data) async throws -> ComposeBodyFile {
    .init(assetID: UUID(), displayName: displayName, size: expectedSize)
  }
  func discard(_ ids: Set<UUID>) async { discarded.withLock { $0.append(contentsOf: ids) } }
}

@MainActor @Suite(.productionChinese) struct RuntimeAndToolsTests {
  @Test func breakpoints() async throws {
    let b = HTTPEditorMemoryBudget(totalBytes: 100, perEditorBytes: 50), r = try #require(b.reserve(bytes: 40))
    #expect(r.grow(by: 60) && !r.grow(by: 1))
    r.shrink(to: 20)
    #expect(b.reservedBytes == 20 && b.peakReservedBytes == 100)
    r.release()
    let tgt = MsgTarget(scheme: "https", host: "::1", port: 8443, method: "GET", pathAndQuery: "/a?b=1")
    #expect(b.reservedBytes == 0 && BreakpointURL.display(tgt) == "https://[::1]:8443/a?b=1" && BreakpointURL.parse("https://[::1]:8443/a?b=1", method: "GET") == tgt)

    let bp = MockBP(), t = ticket()
    bp.st.withLock { $0.bodies[t.id] = .init(data: utf("hello"), totalLength: 5) }
    let ed = BPEdit(ticket: t, client: bp, budget: .init(limits: .init()))
    await ed.loadBodyIfNeeded()
    #expect(ed.body == .text && ed.bodyText == "hello" && !ed.isDirty)
    ed.url = "bad"
    #expect(ed.continueCommand() == nil && ed.fieldErrors[.url] == .invalidURL)
    (ed.url, ed.bodyText) = ("https://a.test/u", "world")
    guard case .continue(_, let edit) = ed.continueCommand() else { return fail("continue") }
    await ed.replaceBody(from: fURL("/tmp/b.bin"), access: okAccess)
    #expect(ed.isDirty && edit.body == .replace(utf("world")) && ed.replacementFile?.fileName == "b.bin")
    ed.revert()
    let resp = BPEdit(ticket: ticket(1, .response, .pausedHeaders), client: bp, budget: .init(limits: .init()))
    resp.status = "999"
    #expect(ed.replacementFile == nil && resp.continueCommand() == nil && resp.fieldErrors[.status] == .invalidStatus)
    ed.close()

    let t1 = ticket(10, .request, .pausedHeaders, dl: 50), t2 = ticket(20, .request, .pausedHeaders)
    bp.st.withLock { $0.list = [t1, t2] }
    let q = BreakpointQueueModel(client: bp, now: { ts(100) })
    await q.refresh()
    q.selectFlow(10)
    q.selectedEditor?.url = "https://a.test/d"
    bp.st.withLock { $0.list = [t2] }
    await q.refresh()
    #expect(q.notice == .ended(draftDiscarded: true) && q.ended(forFlow: 10) == .timedOut)
    await q.setAdmissionEnabled(false)
    #expect(q.isConfirmingAdmissionOff)
    await q.resolveAdmissionOff(cancelExisting: true)
    var cleared = false
    let cf = FlowClearConfirmation(client: bp, clear: { cleared = true })
    await cf.request()
    await cf.confirm()
    #expect(!q.admissionEnabled && cleared && bp.st.withLock(\.cancelled).first == [20] && BreakpointCountdown.isWarning(remainingSeconds: 5))
  }

  @Test func composeRepeatExecuteAndTraffic() async throws {
    var q = EditableQuery(raw: "a=1%2B2&b=hi")
    q.setValue(q.rows[0].id, "1+2x")
    var d = ComposeDraft(method: "POST", url: "https://a.test/v1?a=1#f", headers: [.init(name: "Content-Type", value: "application/json")], body: .text("{bad"))
    #expect(q.rawValue == "a=1%2B2x&b=hi" && d.validate().contains { $0.code == .bodyNotJSON } && d.outgoingRequest(id: UUID())?.url == "https://a.test/v1?a=1")
    d.method = "CONNECT"
    d.setURL("ftp://u@a/")
    let codes = Set(d.validate().map(\.code))
    var hex = ComposeDraft(method: "POST", url: "https://a/", body: .hex("ff fe"))
    #expect(codes.contains(.connectNotAllowed) && codes.contains(.unsupportedScheme) && !hex.canSwitchBody(to: .text) && hex.switchBody(to: .none))
    #expect(ComposeEntry.edit(makeFlow(method: "CONNECT", state: .tunnel)) == .tunnel)

    let cli = MockCompose(), files = MockFiles()
    let blank = ComposeViewModel(draft: ComposeDraft(), client: cli, files: files, access: okAccess)
    #expect(blank.shownIssues.isEmpty)
    blank.setURL("")
    #expect(blank.shownIssues.contains { $0.field == .url })
    let vm = ComposeViewModel(draft: .init(method: "GET", url: "https://a.test/a"), client: cli, files: files, access: okAccess)
    vm.setURL("https://a.test/b")
    #expect(vm.closeAssessment == .confirmDiscard)
    await vm.send()
    await vm.attachFile(fURL("/tmp/a.bin"))
    let a1 = try #require(vm.draft.body.file?.assetID)
    await vm.removeFile()
    let postVM = ComposeViewModel(draft: .init(method: "POST", url: "https://a/"), client: cli)
    await postVM.replayOnOpen()
    let ws = ComposeWorkspaceModel(make: { ComposeViewModel(draft: $0, client: cli) })
    let t1 = ws.newBlankTab(), t2 = ws.open(.init(method: "GET", url: "https://a.test/"))
    await ws.requestClose(t1.id)
    t2.setURL("https://a.test/d")
    await ws.requestClose(t2.id)
    await ws.resolveClose(.saveDraft)
    ws.reopen(ws.parked[0].id)
    #expect(vm.phase == .done && files.discarded.withLock { $0.contains(a1) } && postVM.notice == L10n.format("compose.replay.held", "POST") && ws.tabs.count == 1)

    let rep = RepeatRunModel(draft: .init(method: "POST", url: "https://a/"), client: cli, sleep: { _ in })
    rep.setText("abc", of: .count)
    #expect(rep.requiresConfirmation && rep.issue(of: .count) == .notANumber && !RepOpts(count: 5000, concurrency: 0, intervalMilliseconds: -1).isValid)
    rep.setText("3", of: .count)
    rep.confirmedUnsafe = true
    await rep.start()
    let fRep = RepeatRunModel(draft: .init(method: "GET", url: "https://a/"), client: MockCompose(fail: true), options: .init(count: 25, concurrency: 5), sleep: { _ in })
    await fRep.start()
    #expect(rep.progress.succeeded == 3 && fRep.progress.failed == 25 && fRep.failures.count == RepeatRunModel.failureLimit)

    let store = makeStore(), assets = makeAssets()
    let id1 = store.begin { makeFlow(id: $0, path: "/1", resHeaders: [hdr("Content-Type", "text/plain")], resBody: utf("hello")) }
    let id2 = store.begin { makeFlow(id: $0, path: "/2", state: .inProgress) }
    let snap = RuleSnapshot(revision: 1, groups: [], rules: [makeRule("RW", action: .rewriteBody(direction: .response, .init(find: "hello", replacement: "world")))])
    let run = ExecuteRunner(store: store, snapshot: { snap }, environment: { .init(assets: assets, makeBody: { .memory($0) }) })
    await (try #require(run.runNow(.init(rules: .allEnabled, selectedIDs: [], filteredIDs: [id1, id2]), scope: .filtered))).value
    guard case .finished(let sum) = run.phase else { return fail("finished") }
    let u = try #require(store.flow(id1))
    #expect(sum.modifiedFlows == 1 && sum.skippedInProgress == 1 && ExecuteRunBanner.of(phase: run.phase, canUndo: true, dismissedRunID: sum.runID) == nil)
    #expect(ExecuteNotStartedReason.of(phase: .idle, ruleCount: 0, flowCount: 1) == .noRules && ExecuteDetailBanner.of(u)?.kind == .modified)
    #expect(!ExecuteDiff.compare(u).response.isEmpty && run.undoLastRun() == 1)

    var saved = 0
    let tm = TrafficToolsModel(provider: TrafficPolicyProvider(), initial: .init(), persist: { _ in saved += 1 })
    let al = try tm.addAllow(host: "API.Test", port: nil).get(), bl = try tm.addBlock(host: "ads.t", port: nil, scheme: "https", method: "GET", pathPrefix: "/a").get()
    _ = try tm.addHostCondition(host: "s.t", port: nil, selection: .preset(.wifi)).get()
    tm.setAllowEnabled(true)
    tm.setBlockEnabled(true)
    tm.setNoCaching(true)
    tm.setConditionsEnabled(true)
    #expect(al.matcher.hostPattern == "api.test" && tm.badges.map(\.id) == ["noCaching", "allowList", "blockList", "conditions"])
    tm.setEntriesEnabled([al.id], enabled: false)
    var pv = TrafficToolsProvenance()
    (pv.blockedByEntry, pv.noCaching, pv.networkCondition) = (bl.id, true, "preset.wifi")
    var fired = 0
    let acts = ToolTableActions(new: { fired += 1 }, toggleEnabled: { fired += 10 })
    #expect(tm.allowListIsInertHint && saved > 0)
    #expect(acts.handle(.init(keyCode: 45, characters: "n", modifiers: [.command, .capsLock])) && acts.handle(.init(keyCode: 49, characters: " ", modifiers: [])) && fired == 11)
    #expect(TrafficPresentation.provenanceLines(for: pv).count == 3)
    #expect(NetworkProfileDraft(downloadText: "9999999", uploadText: "", latencyText: "-5", lossText: "150").profile?.downloadKbps == 1_000_000)
    #expect(ToolListFilter(onlyEnabled: true, query: "café").includes(enabled: true, fields: ["Cafe"]))
  }
}
