import FlowStore
import Foundation
import Localization
import RulesEngine
import Testing
@testable import AppCore

private actor MockComposeClient: ComposeClient {
    var sent: [ComposeOutgoingRequest] = []
    var cancelled: [UUID] = []
    var handler: (@Sendable (ComposeOutgoingRequest) async -> ComposeOutcome)?

    func setHandler(_ h: @escaping @Sendable (ComposeOutgoingRequest) async -> ComposeOutcome) { handler = h }
    func send(_ request: ComposeOutgoingRequest) async -> ComposeOutcome {
        sent.append(request)
        if let handler { return await handler(request) }
        return ComposeOutcome(flowID: sent.count, response: ComposeResponseSnapshot(status: 200, reason: "OK", headers: [], body: Data("ok".utf8), bodyBytes: 2, truncated: false, trailers: []), delivery: .answered)
    }
    nonisolated func cancel(_ id: UUID) { Task { await self.recordCancel(id) } }
    private func recordCancel(_ id: UUID) { cancelled.append(id) }
}

private actor MockBodyFiles: ComposeBodyFiles {
    var imported: [UUID] = []
    var discarded: [UUID] = []
    var shouldFail = false
    func setFail(_ f: Bool) { shouldFail = f }
    func importFile(_ url: URL, displayName: String) async throws -> ComposeBodyFile {
        if shouldFail { throw CocoaError(.fileReadUnknown) }
        let file = ComposeBodyFile(assetID: UUID(), displayName: displayName, size: 10)
        imported.append(file.assetID)
        return file
    }
    func importStream(expectedSize: Int64, displayName: String, read: @escaping @Sendable (Int64, Int) async throws -> Data) async throws -> ComposeBodyFile {
        if shouldFail { throw CocoaError(.fileReadUnknown) }
        var total: Int64 = 0
        while total < expectedSize {
            let chunk = try await read(total, 1024)
            if chunk.isEmpty { break }
            total += Int64(chunk.count)
        }
        let file = ComposeBodyFile(assetID: UUID(), displayName: displayName, size: total)
        imported.append(file.assetID)
        return file
    }
    func discard(_ ids: Set<UUID>) async { discarded.append(contentsOf: ids) }
}

@MainActor @Suite(.productionChinese) struct ComposeAndRepeatTests {
    @Test func editableQueryDraftValidationAndVariants() {
        var q = EditableQuery(raw: "a=1%2B2&b=hello%20world")
        #expect(q.rawValue == "a=1%2B2&b=hello%20world" && q.rows.count == 2)
        q.setValue(q.rows[0].id, "1+2x")
        #expect(q.rawValue == "a=1%2B2x&b=hello%20world")
        q.setValue(q.rows[0].id, "1+2")
        #expect(q.rawValue == "a=1%2B2&b=hello%20world")

        var draft = ComposeDraft(method: "POST", url: "https://api.test/v1?a=1%2B2#frag", headers: [HeaderFieldRow(name: "Content-Type", value: "application/json")], body: .text("{bad"))
        let issues = draft.validate()
        #expect(issues.contains { $0.code == .bodyNotJSON && $0.severity == .warning })
        let req = draft.outgoingRequest(id: UUID())
        #expect(req?.url == "https://api.test/v1?a=1%2B2")

        draft.setURL("ftp://bad.test")
        #expect(draft.validate().contains { $0.code == .unsupportedScheme && $0.severity == .error })
        draft.setURL("https://user@api.test/")
        #expect(draft.validate().contains { $0.code == .userinfoNotAllowed })
        draft.method = "CONNECT"
        #expect(draft.validate().contains { $0.code == .connectNotAllowed })

        var hexDraft = ComposeDraft(method: "POST", url: "https://api.test/", body: .hex("ff fe"))
        #expect(!hexDraft.canSwitchBody(to: .text) && hexDraft.switchBody(to: .none) && hexDraft.body == .none)

        var flow = makeFlow(headers: [HeaderField(name: "X-A", value: "1"), HeaderField(name: "Host", value: "api.example.com"), HeaderField(name: "Content-Length", value: "2")], body: Data("hi".utf8))
        let upTarget = HTTPMessageTarget(scheme: "https", host: "origin.test", port: 443, method: "POST", pathAndQuery: "/eff")
        flow.messages[.upstreamRequest] = HTTPMessageSnapshot(
            boundary: .upstreamRequest,
            head: .request(upTarget, headers: [HeaderField(name: "Host", value: "origin.test"), HeaderField(name: "X-Eff", value: "2"), HeaderField(name: "Connection", value: "keep-alive")]),
            body: HTTPBodySlice(ref: .memory(Data("hi".utf8)), offset: 0, count: 2),
            bodyState: .complete, observedBytes: 2, transferState: .finished)
        #expect(ComposeEntry.effectiveAvailable(flow))
        let eff = ComposeDraft(from: flow, variant: .effective)
        #expect(eff.method == "POST" && eff.url == "https://origin.test/eff" && eff.headers.map(\.name) == ["X-Eff"])
        #expect(ComposeEntry.edit(makeFlow(method: "CONNECT", state: .tunnel)) == .tunnel)
        #expect(ComposeEntry.edit(makeFlow(headers: [HeaderField(name: "Connection", value: "upgrade"), HeaderField(name: "Upgrade", value: "websocket")])) == .upgrade)
    }

    @Test func viewModelFilesCapturedBodyAndWorkspace() async {
        let client = MockComposeClient()
        let files = MockBodyFiles()
        let access = ScopedFileAccess(start: { _ in true }, stop: { _ in })
        let draft = ComposeDraft(method: "GET", url: "https://api.test/a")
        let vm = ComposeViewModel(draft: draft, client: client, files: files, access: access)
        #expect(vm.closeAssessment == .none)
        vm.setURL("https://api.test/b")
        #expect(vm.closeAssessment == .confirmDiscard)
        await vm.send()
        #expect(vm.phase == .done && vm.closeAssessment == .none && vm.result?.response?.status == 200)

        await vm.attachFile(URL(fileURLWithPath: "/tmp/a.bin"))
        let firstAsset = try! #require(vm.draft.body.file?.assetID)
        #expect(vm.closeAssessment == .confirmDiscard)
        await vm.attachFile(URL(fileURLWithPath: "/tmp/b.bin"))
        #expect(await files.discarded.contains(firstAsset))
        await vm.removeFile()
        #expect(vm.draft.body == .none)

        let postVM = ComposeViewModel(draft: ComposeDraft(method: "POST", url: "https://api.test/"), client: client)
        await postVM.replayOnOpen()
        #expect(postVM.notice == ComposeReplay.heldNotice(method: "POST") && postVM.phase == .idle)

        let payload = Data(repeating: 0x41, count: 4096)
        let pending = ComposeDraft(method: "POST", url: "https://api.test/", body: .pending(CapturedBodyImport(slice: HTTPBodySlice(ref: .memory(payload), offset: 0, count: payload.count), displayName: "req.bin", size: Int64(payload.count))))
        let capVM = ComposeViewModel(draft: pending, client: client, files: files, access: access, acquireBody: { makeMemoryLease(try $0.load()) })
        #expect(!capVM.canSend)
        await capVM.importCapturedBody()
        #expect(capVM.draft.body.file?.size == 4096 && capVM.canSend)
        await capVM.close()

        let ws = ComposeWorkspaceModel(make: { ComposeViewModel(draft: $0, client: client) })
        let t1 = ws.newBlankTab()
        let t2 = ws.open(ComposeDraft(method: "GET", url: "https://api.test/"))
        #expect(ComposeWorkspaceModel.title(of: t2).contains("api.test"))
        await ws.requestClose(t1.id)
        #expect(ws.tabs.count == 1)
        t2.setURL("https://api.test/dirty")
        await ws.requestClose(t2.id)
        #expect(ws.pendingClose == t2.id)
        await ws.resolveClose(.saveDraft)
        #expect(ws.tabs.isEmpty && ws.parked.count == 1)
        ws.reopen(ws.parked[0].id)
        #expect(ws.tabs.count == 1 && ws.parked.isEmpty)
    }

    @Test func repeatRunOptionsConcurrencyFailuresAndCancel() async {
        var opts = RepeatOptions()
        opts.count = 5000
        opts.concurrency = 0
        opts.intervalMilliseconds = -5
        #expect(!opts.isValid && opts.clamped().count == 1000 && opts.clamped().concurrency == 1 && opts.clamped().intervalMilliseconds == 0)

        let client = MockComposeClient()
        let model = RepeatRunModel(draft: ComposeDraft(method: "POST", url: "https://api.test/"), client: client, options: RepeatOptions(), sleep: { _ in })
        #expect(model.requiresConfirmation && !model.canStart)
        model.setText("abc", of: .count)
        #expect(model.issue(of: .count) == .notANumber && model.message(of: .count) != nil)
        model.setText("4", of: .count)
        model.setText("2", of: .concurrency)
        model.confirmedUnsafe = true
        #expect(model.canStart)
        await model.start()
        #expect(model.phase == .finished && model.progress.succeeded == 4 && model.flowIDs.count == 4)

        let failClient = MockComposeClient()
        await failClient.setHandler { _ in ComposeOutcome(flowID: nil, failure: ComposeOutcomeFailure(code: "err", message: "boom"), delivery: .notSent) }
        var failOpts = RepeatOptions()
        failOpts.count = 25
        failOpts.concurrency = 5
        let failModel = RepeatRunModel(draft: ComposeDraft(method: "GET", url: "https://api.test/"), client: failClient, options: failOpts, sleep: { _ in })
        await failModel.start()
        #expect(failModel.progress.failed == 25 && failModel.failures.count == RepeatRunModel.failureLimit)
    }
}
