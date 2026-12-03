import FlowStore
import Foundation
import RulesEngine
import Testing
@testable import AppCore

private actor MockBreakpointClient: BreakpointClient {
    var list: [BreakpointTicketSnapshot] = []
    var bodies: [UUID: BreakpointBodyPreview] = [:]
    var commands: [BreakpointClientCommand] = []
    var nextResult: BreakpointClientResult = .accepted
    var admissionCalls: [(Bool, Bool)] = []
    var cancelledFlows: [Set<Int>] = []
    private var cont: AsyncStream<UInt64>.Continuation?
    private var seq: UInt64 = 0

    func setTickets(_ next: [BreakpointTicketSnapshot]) {
        list = next
        seq += 1
        cont?.yield(seq)
    }
    func setBody(_ id: UUID, _ preview: BreakpointBodyPreview) { bodies[id] = preview }
    func setResult(_ result: BreakpointClientResult) { nextResult = result }
    func tickets() async -> [BreakpointTicketSnapshot] { list }
    nonisolated func changes() -> AsyncStream<UInt64> {
        AsyncStream { c in Task { await self.attach(c) } }
    }
    private func attach(_ c: AsyncStream<UInt64>.Continuation) { cont = c }
    func loadBody(_ token: BreakpointTicketToken, maxBytes: Int) async throws -> BreakpointBodyPreview {
        guard let p = bodies[token.id] else { throw CocoaError(.fileNoSuchFile) }
        return p
    }
    func perform(_ command: BreakpointClientCommand) async -> BreakpointClientResult {
        commands.append(command)
        return nextResult
    }
    func replaceBodyFromFile(_ token: BreakpointTicketToken, url: URL) async throws -> BreakpointImportedBody {
        BreakpointImportedBody(id: UUID(), size: 8, fileName: url.lastPathComponent)
    }
    func setAdmission(enabled: Bool, cancelExisting: Bool) async { admissionCalls.append((enabled, cancelExisting)) }
    func cancelTickets(forFlows flowIDs: Set<Int>) async { cancelledFlows.append(flowIDs) }
}

private func makeTicket(
    id: UUID = UUID(), flowID: Int? = 1, direction: HTTPMessageDirection = .request,
    phase: BreakpointTicketPhase = .pausedBody, isLocalRoute: Bool = false,
    headers: [HeaderField] = [], status: Int = 200, matchedAt: Date = Date(timeIntervalSince1970: 100),
    deadline: Date = Date().addingTimeInterval(60), bodyLength: Int64 = 5
) -> BreakpointTicketSnapshot {
    let head: HTTPMessageHead = direction == .request
        ? .request(HTTPMessageTarget(scheme: "https", host: "api.test", port: 443, method: "POST", pathAndQuery: "/items"), headers: headers)
        : .response(status: status, reason: "OK", headers: headers)
    return BreakpointTicketSnapshot(
        token: BreakpointTicketToken(id: id, generation: 1, revision: 1), flowID: flowID, direction: direction,
        originalHead: head, effectiveHead: head, isLocalRoute: isLocalRoute, isCompose: false,
        mode: .fullBody, phase: phase, matchedAt: matchedAt, deadline: deadline,
        matchedRuleIDs: [], matchedRuleCount: 1, bodyLength: bodyLength, bodyTooLargeToCollect: false)
}

@MainActor @Suite(.productionChinese) struct BreakpointTests {
    @Test func budgetURLAndEditorEditing() async throws {
        let budget = HTTPEditorMemoryBudget(totalBytes: 100, perEditorBytes: 50)
        let res = try #require(budget.reserve(bytes: 40))
        #expect(budget.reservedBytes == 40 && res.grow(by: 60) && !res.grow(by: 1))
        res.shrink(to: 20)
        #expect(budget.reservedBytes == 20 && budget.peakReservedBytes == 100)
        res.release()
        #expect(budget.reservedBytes == 0)

        let target = HTTPMessageTarget(scheme: "https", host: "::1", port: 8443, method: "GET", pathAndQuery: "/a?b=1")
        #expect(BreakpointURL.display(target) == "https://[::1]:8443/a?b=1")
        #expect(BreakpointURL.parse("https://[::1]:8443/a?b=1", method: "GET") == target)
        #expect(BreakpointURL.parse("invalid", method: "GET") == nil)

        let client = MockBreakpointClient()
        let t = makeTicket(headers: [HeaderField(name: "Content-Type", value: "text/plain")])
        await client.setBody(t.id, BreakpointBodyPreview(data: Data("hello".utf8), totalLength: 5))
        let editor = BreakpointEditorModel(ticket: t, client: client, budget: HTTPEditorMemoryBudget(limits: RulesLimits()))
        await editor.loadBodyIfNeeded()
        #expect(editor.body == .text && editor.bodyText == "hello" && !editor.isDirty)

        editor.url = "not-a-url"
        #expect(editor.continueCommand() == nil && editor.fieldErrors[.url] == .invalidURL)
        editor.url = "https://api.test/updated"
        editor.bodyText = "world"
        #expect(editor.isDirty)
        guard case .continue(_, let edit) = editor.continueCommand() else {
            Issue.record("expected continue command")
            return
        }
        #expect(edit.body == .replace(Data("world".utf8)))

        let access = ScopedFileAccess(start: { _ in true }, stop: { _ in })
        await editor.replaceBody(from: URL(fileURLWithPath: "/tmp/body.bin"), access: access)
        #expect(editor.replacementFile?.fileName == "body.bin")
        editor.revert()
        #expect(editor.replacementFile == nil)

        let respT = makeTicket(direction: .response, phase: .pausedHeaders, status: 200)
        let respEd = BreakpointEditorModel(ticket: respT, client: client, budget: HTTPEditorMemoryBudget(limits: RulesLimits()))
        respEd.status = "999"
        #expect(respEd.continueCommand() == nil && respEd.fieldErrors[.status] == .invalidStatus)
        respEd.status = "201"
        #expect(respEd.continueCommand() != nil)

        let localT = makeTicket(isLocalRoute: true)
        let localEd = BreakpointEditorModel(ticket: localT, client: client, budget: HTTPEditorMemoryBudget(limits: RulesLimits()))
        #expect(!localEd.canEditTarget && !localEd.canReplaceBodyFromFile)
        editor.close()
    }

    @Test func queueSelectionEndedNoticesAdmissionAndClearConfirmation() async {
        let client = MockBreakpointClient()
        let past = Date(timeIntervalSince1970: 50)
        let t1 = makeTicket(flowID: 10, phase: .pausedHeaders, matchedAt: Date(timeIntervalSince1970: 100), deadline: past)
        let t2 = makeTicket(flowID: 20, phase: .pausedHeaders, matchedAt: Date(timeIntervalSince1970: 101))
        await client.setTickets([t1, t2])
        let queue = BreakpointQueueModel(client: client, now: { Date(timeIntervalSince1970: 100) })
        await queue.refresh()
        #expect(queue.pausedFlowIDs == [10, 20] && queue.pendingCount == 2)

        queue.selectFlow(10)
        #expect(queue.selectedID == t1.id)
        queue.selectedEditor?.url = "https://api.test/dirty"
        queue.selectFlow(20)
        #expect(queue.selectedID == t2.id && queue.editor(for: t1.id)?.isDirty == true)

        await client.setTickets([t2])
        await queue.refresh()
        #expect(queue.notice == .ended(draftDiscarded: true) && queue.ended(forFlow: 10) == .timedOut)
        queue.acknowledgeEnded(forFlow: 10)
        #expect(queue.ended(forFlow: 10) == nil)
        queue.dismissNotice()

        await queue.continueSelected()
        #expect(queue.selectedID == nil && queue.notice == nil)

        await client.setTickets([t2])
        await queue.refresh()
        await queue.setAdmissionEnabled(false)
        #expect(queue.isConfirmingAdmissionOff)
        await queue.resolveAdmissionOff(cancelExisting: true)
        #expect(!queue.admissionEnabled && !queue.isConfirmingAdmissionOff)

        var cleared = false
        let confirm = FlowClearConfirmation(client: client, clear: { cleared = true })
        await confirm.request()
        #expect(confirm.pausedTicketCount == 1 && !cleared)
        await confirm.confirm()
        let cancelledFlows = await client.cancelledFlows
        #expect(cleared && confirm.pausedTicketCount == nil && cancelledFlows.first == [20])
        #expect(BreakpointCountdown.remainingSeconds(until: Date(timeIntervalSince1970: 105), now: Date(timeIntervalSince1970: 100)) == 5)
        #expect(BreakpointCountdown.isWarning(remainingSeconds: 5))
    }
}
