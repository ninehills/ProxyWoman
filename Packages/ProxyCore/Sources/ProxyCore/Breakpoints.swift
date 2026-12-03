import FlowStore
import Foundation
import NIOCore
import NIOHTTP1
import os
import RulesEngine

public struct BreakpointTicketID: Hashable, Sendable {
    public let raw: UUID
    public init(raw: UUID = UUID()) { self.raw = raw }
}

public struct BreakpointCommandToken: Hashable, Sendable {
    public let ticketID: BreakpointTicketID, generation: UInt64, revision: UInt64
    public init(ticketID: BreakpointTicketID, generation: UInt64, revision: UInt64) {
        (self.ticketID, self.generation, self.revision) = (ticketID, generation, revision)
    }
}

public enum BreakpointTicketState: Sendable { case pausedHeaders, collectingBody, pausedBody, forwarding, cancelled, expired, failed }
public enum BreakpointRouteKind: Sendable { case network, local }
public enum BreakpointBodyUnavailableReason: Sendable { case knownLengthTooLarge }
public enum BreakpointBodyEdit: Sendable { case unchanged, replace(Data), replaceSource(ExactBodySource) }
public enum BreakpointCommandResult: Sendable, Equatable { case accepted, expired, invalid, unsupported }
public enum BreakpointEndReason: Sendable { case cancelled, expired }
public enum ExistingBreakpointPolicy: Sendable { case keep, cancel }
enum BreakpointReservationError: Error { case capacity }

public protocol BreakpointClock: Sendable { var now: NIODeadline { get } }
public struct SystemBreakpointClock: BreakpointClock {
    public init() {}
    public var now: NIODeadline { .now() }
}

public struct BreakpointTicket: Sendable {
    public let token: BreakpointCommandToken, contextID: UUID, flowID: Int?, direction: HTTPMessageDirection, originalHead: HTTPMessageHead
    public var effectiveHead: HTTPMessageHead
    public let routeKind: BreakpointRouteKind, source: FlowProvenance.Source, mode: BreakpointPauseMode
    public var state: BreakpointTicketState
    public let matchedAt: NIODeadline, deadline: NIODeadline, matches: RuleMatchSummary
    public var bodyLength: Int64? = nil, bodyUnavailable: BreakpointBodyUnavailableReason? = nil
}

public struct BreakpointEdit: Sendable {
    public var head: HTTPMessageHead, body: BreakpointBodyEdit?
    var editorReservation: OwnedFileReservation?, editorPin: BreakpointBodyRuntime.Pin?
    public var bodyEncodingChoice: BodyEncodingChoice
    public init(head: HTTPMessageHead, body: BreakpointBodyEdit? = nil, bodyEncodingChoice: BodyEncodingChoice = .unchanged) {
        (self.head, self.body, self.bodyEncodingChoice) = (head, body, bodyEncodingChoice)
    }
}

public enum BreakpointCommand: Sendable {
    case `continue`(token: BreakpointCommandToken, edit: BreakpointEdit)
    case cancel(token: BreakpointCommandToken), collectBody(token: BreakpointCommandToken)
    var token: BreakpointCommandToken {
        switch self { case .continue(let t, _), .cancel(let t), .collectBody(let t): t }
    }
}

protocol ExchangeBodyGate: AnyObject {
    var direction: HTTPMessageDirection? { get }
    var isCollecting: Bool { get }
    var canRead: Bool { get }
    var receivedEnd: Bool { get }
    func start()
    @discardableResult func append(_ bytes: ByteBuffer) -> EventLoopFuture<Void>
    func finishBody(trailers: [HeaderField])
    func failBodyCallback(_ error: Error, operation: UUID?)
    func abandon()
}
extension ExchangeBodyGate { func start() {} }

public final class BreakpointCoordinator: Sendable {
    typealias Reply = @Sendable (BreakpointCommandResult) -> Void
    enum Delivery: Sendable { case command(BreakpointCommand, operation: UUID), end(BreakpointEndReason) }
    private struct Pending: Sendable { let id: UUID, isCancel: Bool, reply: Reply }
    private struct Entry: Sendable {
        var ticket: BreakpointTicket
        let deliver: @Sendable (Delivery) -> Void
        var pending: Pending? = nil, body: ExactBodySource? = nil, io: BodyFileIO? = nil, imported: ExactBodySource? = nil
        func cancelSources() {
            body?.cancel()
            imported?.cancel()
        }
    }
    private struct State: Sendable {
        var entries: [BreakpointTicketID: Entry] = [:], observers: [UUID: AsyncStream<UInt64>.Continuation] = [:]
        var revision: UInt64 = 0, admission = true, stopped = false
        mutating func changed() {
            revision &+= 1
            observers.values.forEach { $0.yield(revision) }
        }
        mutating func remove(_ id: BreakpointTicketID) -> Entry? {
            guard let entry = entries.removeValue(forKey: id) else { return nil }
            changed()
            return entry
        }
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    let clock: any BreakpointClock, limits: RulesLimits
    public init(clock: any BreakpointClock = SystemBreakpointClock(), limits: RulesLimits = RulesLimits()) { (self.clock, self.limits) = (clock, limits) }
    func validatePauseMode(_ mode: BreakpointPauseMode, bodySupported: Bool = false) throws {
        if mode == .fullBody, !bodySupported { try state.withLock { if $0.admission { throw ExchangeRuleFailure.unsupported("fullBodyBreakpoint") } } }
    }
    @discardableResult
    func reserve(_ ticket: BreakpointTicket, deliver: @escaping @Sendable (Delivery) -> Void) throws -> BreakpointCommandToken? {
        try state.withLock { s in
            guard !s.stopped else { throw BreakpointReservationError.capacity }
            guard s.admission else { return nil }
            try HTTPMutationValidator.validateBreakpointHeadBudget(ticket.originalHead, limits: limits)
            try HTTPMutationValidator.validateBreakpointHeadBudget(ticket.effectiveHead, limits: limits)
            guard s.entries[ticket.token.ticketID] == nil, s.entries.count < limits.ticketCount,
                  s.entries.values.filter({ $0.ticket.contextID == ticket.contextID }).count < limits.ticketsPerContext
            else { throw BreakpointReservationError.capacity }
            s.entries[ticket.token.ticketID] = Entry(ticket: ticket, deliver: deliver)
            s.changed()
            return ticket.token
        }
    }
    public func perform(_ command: BreakpointCommand) async -> BreakpointCommandResult {
        await withCheckedContinuation { cont in perform(command) { cont.resume(returning: $0) } }
    }
    func perform(_ command: BreakpointCommand, reply: @escaping Reply) {
        let op = UUID()
        let (entry, immediate, admitted, superseded) = state.withLock { s -> (Entry?, BreakpointCommandResult?, BreakpointCommand?, Pending?) in
            var admitted = command
            guard var entry = s.entries[command.token.ticketID], entry.ticket.token == command.token else { return (nil, .invalid, nil, nil) }
            let isCancel: Bool = if case .cancel = command { true } else { false }
            if clock.now >= entry.ticket.deadline { return (s.remove(command.token.ticketID), .expired, nil, entry.pending) }
            if let pending = entry.pending, !isCancel || pending.isCancel { return (nil, .invalid, nil, nil) }
            switch command {
            case .cancel: break
            case .collectBody: guard entry.ticket.state == .pausedHeaders else { return (nil, .invalid, nil, nil) }
            case .continue: guard entry.ticket.state == .pausedHeaders || entry.ticket.state == .pausedBody else { return (nil, .invalid, nil, nil) }
            }
            if case .continue(let token, var edit) = command, case .replace(let data) = edit.body {
                guard entry.ticket.state == .pausedBody, data.count <= limits.editorBodyBytes, let io = entry.io else { return (nil, .invalid, nil, nil) }
                do {
                    let pin = try io.runtime?.pin()
                    do { (edit.editorReservation, edit.editorPin) = (try io.budgets.reserve(category: .editor, bytes: Int64(data.count)), pin) }
                    catch {
                        pin?.release()
                        throw error
                    }
                } catch { return (nil, .invalid, nil, nil) }
                admitted = .continue(token: token, edit: edit)
            }
            let old = entry.pending
            entry.pending = Pending(id: op, isCancel: isCancel, reply: reply)
            s.entries[command.token.ticketID] = entry
            return (entry, nil, admitted, old)
        }
        if let immediate {
            superseded?.reply(immediate)
            entry?.cancelSources()
            entry?.deliver(.end(.expired))
            reply(immediate)
        } else {
            superseded?.reply(.invalid)
            entry?.deliver(.command(admitted!, operation: op))
        }
    }
    func isPending(_ token: BreakpointCommandToken, operation: UUID) -> Bool {
        state.withLock { $0.entries[token.ticketID]?.ticket.token == token && $0.entries[token.ticketID]?.pending?.id == operation }
    }
    func complete(_ token: BreakpointCommandToken, operation: UUID, result: BreakpointCommandResult, retaining: Bool = false) -> Bool {
        let (expired, pending, finalResult) = state.withLock { s -> (Entry?, Pending?, BreakpointCommandResult) in
            guard var entry = s.entries[token.ticketID], entry.ticket.token == token, let pending = entry.pending, pending.id == operation else {
                return (nil, nil, result)
            }
            if clock.now >= entry.ticket.deadline { return (s.remove(token.ticketID), pending, .expired) }
            if result == .invalid || result == .unsupported || retaining {
                entry.pending = nil
                s.entries[token.ticketID] = entry
            } else { _ = s.remove(token.ticketID) }
            return (nil, pending, result)
        }
        expired?.cancelSources()
        pending?.reply(finalResult)
        expired?.deliver(.end(.expired))
        return pending != nil && expired == nil
    }
    func claimBodyFailure(_ token: BreakpointCommandToken, operation: UUID?) -> BreakpointCommandResult? {
        let claim = state.withLock { s -> (Entry, BreakpointCommandResult)? in
            guard let entry = s.entries[token.ticketID], entry.ticket.token == token else { return nil }
            let expired = clock.now >= entry.ticket.deadline
            if !expired {
                guard entry.pending?.isCancel != true else { return nil }
                if let operation { guard entry.pending?.id == operation else { return nil } }
                else { guard entry.ticket.state == .collectingBody else { return nil } }
            }
            return (s.remove(token.ticketID)!, expired ? .expired : .invalid)
        }
        guard let (entry, result) = claim else { return nil }
        entry.cancelSources()
        entry.pending?.reply(result)
        return result
    }
    func claimExpiry(_ token: BreakpointCommandToken) -> Bool { removeMatching(token, result: .expired) { clock.now >= $0.ticket.deadline } }
    func remove(_ token: BreakpointCommandToken, result: BreakpointCommandResult = .invalid) { _ = removeMatching(token, result: result) { _ in true } }
    private func removeMatching(_ token: BreakpointCommandToken, result: BreakpointCommandResult, where pred: @Sendable (Entry) -> Bool) -> Bool {
        let removed = state.withLock { s -> Entry? in
            guard let entry = s.entries[token.ticketID], entry.ticket.token == token, pred(entry) else { return nil }
            return s.remove(token.ticketID)
        }
        removed?.cancelSources()
        removed?.pending?.reply(result)
        return removed != nil
    }
    private func updateLive(_ token: BreakpointCommandToken, _ mutate: @Sendable (inout Entry) -> Bool) -> Bool {
        state.withLock { s in
            guard var entry = s.entries[token.ticketID], entry.ticket.token == token,
                  entry.pending?.isCancel != true, clock.now < entry.ticket.deadline, mutate(&entry) else { return false }
            s.entries[token.ticketID] = entry
            s.changed()
            return true
        }
    }
    func collecting(_ token: BreakpointCommandToken, io: BodyFileIO) -> Bool {
        updateLive(token) { e in
            (e.ticket.state, e.io) = (.collectingBody, io)
            return true
        }
    }
    func bodyReady(token: BreakpointCommandToken, source: ExactBodySource) -> Bool {
        let ok = updateLive(token) { e in
            guard e.ticket.state == .collectingBody else { return false }
            (e.body, e.ticket.bodyLength, e.ticket.state) = (source, source.size, .pausedBody)
            return true
        }
        if !ok { source.cancel() }
        return ok
    }
    func bodyUnavailable(token: BreakpointCommandToken, reason: BreakpointBodyUnavailableReason) {
        _ = updateLive(token) { e in
            e.ticket.bodyUnavailable = reason
            return true
        }
    }
    public func bodyPreview(token: BreakpointCommandToken, offset: Int64, maxBytes: Int) async throws -> Data {
        guard let source = try pausedBodyEntry(token).body else { throw OwnedFileError(.cancelled) }
        let bytes = try await source.read(offset: offset, maxBytes: min(65_536, max(0, maxBytes)))
        guard state.withLock({ $0.entries[token.ticketID]?.ticket.token == token }) else { throw OwnedFileError(.cancelled) }
        return bytes
    }
    public func replaceBodyFromFile(token: BreakpointCommandToken, url: URL) async throws -> ExactBodySource {
        guard let io = try pausedBodyEntry(token).io else { throw OwnedFileError(.cancelled) }
        let source = try await io.importRegularFile(source: url, limit: Int64(limits.breakpointBodyBytes))
        let (ok, old) = state.withLock { s -> (Bool, ExactBodySource?) in
            guard var entry = s.entries[token.ticketID], entry.ticket.token == token, entry.ticket.state == .pausedBody else { return (false, nil) }
            defer {
                entry.imported = source
                s.entries[token.ticketID] = entry
            }
            return (true, entry.imported)
        }
        old?.cancel()
        guard ok else {
            source.cancel()
            throw OwnedFileError(.cancelled)
        }
        return source
    }
    private func pausedBodyEntry(_ token: BreakpointCommandToken) throws -> Entry {
        try state.withLock { s in
            guard let e = s.entries[token.ticketID], e.ticket.token == token, e.ticket.state == .pausedBody else { throw OwnedFileError(.cancelled) }
            return e
        }
    }
    func releaseImported(_ token: BreakpointCommandToken, preserving id: UUID? = nil) {
        let source = state.withLock { s -> ExactBodySource? in
            guard var entry = s.entries[token.ticketID], entry.ticket.token == token else { return nil }
            defer {
                entry.imported = nil
                s.entries[token.ticketID] = entry
            }
            return entry.imported
        }
        if source?.lease.id != id { source?.cancel() }
    }
    func ownsReplacement(_ source: ExactBodySource, token: BreakpointCommandToken) -> Bool {
        state.withLock { $0.entries[token.ticketID]?.imported?.lease.id == source.lease.id }
    }
    public func snapshot() -> [BreakpointTicket] { state.withLock { $0.entries.values.map(\.ticket) } }
    public func changes() -> AsyncStream<UInt64> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { cont in
            state.withLock { s in
                s.observers[id] = cont
                cont.yield(s.revision)
            }
            cont.onTermination = { [weak self] _ in _ = self?.state.withLock { $0.observers.removeValue(forKey: id) } }
        }
    }
    public func revoke(flowIDs: Set<Int>, reason: BreakpointEndReason) { end(where: { $0.flowID.map(flowIDs.contains) ?? false }, reason: reason) }
    public func setAdmissionEnabled(_ enabled: Bool, existing: ExistingBreakpointPolicy) { end(where: { _ in existing == .cancel }, reason: .cancelled, update: { $0.admission = enabled }) }
    func beginRun() { state.withLock { $0.stopped = false } }
    public func shutdown() { end(where: { _ in true }, reason: .cancelled, update: { $0.stopped = true }) }
    private func end(where predicate: @Sendable (BreakpointTicket) -> Bool, reason: BreakpointEndReason, update: @Sendable (inout State) -> Void = { _ in }) {
        state.withLock { s -> [Entry] in
            update(&s)
            let matched = s.entries.values.filter { predicate($0.ticket) }
            matched.forEach { s.entries.removeValue(forKey: $0.ticket.token.ticketID) }
            if !matched.isEmpty { s.changed() }
            return matched
        }.forEach { e in
            e.cancelSources()
            e.pending?.reply(reason == .expired ? .expired : .invalid)
            e.deliver(.end(reason))
        }
    }
}

final class ExchangeBreakpointGate: ExchangeBodyGate {
    private enum Continuation { case request(ExchangeRuleContinuation), response(HTTPResponseHead, (HTTPResponseHead) -> Void) }
    private struct InvalidEdit: Error {}
    private let loop: EventLoop, coordinator: BreakpointCoordinator, io: BodyFileIO?, sourceVersion: HTTPWireVersion, requestMethod: String
    private let changed: () -> Void, bodyFailure: (Error) -> Void, continueBody: (BreakpointBodyContinuation) -> Void
    private let sendContinue: () -> Void, pauseChanged: (Bool) -> Void, resume: (ExchangeRuleContinuation) -> Void, fail: (BreakpointEndReason) -> Void
    private var paused = false, resolved = false, collecting = false
    private(set) var receivedEnd = false
    private var ticket: BreakpointTicket?, continuation: Continuation?, timer: Scheduled<Void>?
    private let pump = SpoolPump()
    private var cancelReplacement: (() -> Void)?, body: ExactBodySource?, checkingSource: ExactBodySource?, comparison: Task<Void, Never>?
    var direction: HTTPMessageDirection? { ticket?.direction }
    var isCollecting: Bool { collecting && !resolved }
    var canRead: Bool { isCollecting && pump.canRead }
    init(
        loop: EventLoop, coordinator: BreakpointCoordinator, io: BodyFileIO? = nil, sourceVersion: HTTPWireVersion = .http1_1,
        requestMethod: String = "GET", changed: @escaping () -> Void = {}, bodyFailure: @escaping (Error) -> Void = { _ in },
        continueBody: @escaping (BreakpointBodyContinuation) -> Void = { _ in }, sendContinue: @escaping () -> Void = {},
        pauseChanged: @escaping (Bool) -> Void = { _ in }, resume: @escaping (ExchangeRuleContinuation) -> Void, fail: @escaping (BreakpointEndReason) -> Void
    ) {
        (self.loop, self.coordinator, self.io, self.sourceVersion, self.requestMethod) = (loop, coordinator, io, sourceVersion, requestMethod)
        (self.changed, self.bodyFailure, self.continueBody, self.sendContinue, self.pauseChanged, self.resume, self.fail) = (
            changed, bodyFailure, continueBody, sendContinue, pauseChanged, resume, fail)
    }
    @discardableResult func pause(ticket: BreakpointTicket, continuation: ExchangeRuleContinuation) throws -> Bool { try pause(ticket: ticket, continuation: .request(continuation)) }
    func pauseResponse(ticket: BreakpointTicket, head: HTTPResponseHead, resume: @escaping (HTTPResponseHead) -> Void) throws -> Bool { try pause(ticket: ticket, continuation: .response(head, resume)) }
    private func pause(ticket: BreakpointTicket, continuation: Continuation) throws -> Bool {
        loop.preconditionInEventLoop()
        let owner = NIOLoopBound(self, eventLoop: loop)
        guard try coordinator.reserve(ticket, deliver: { [loop] d in loop.execute { owner.value.receive(d) } }) != nil else { return false }
        (self.ticket, self.continuation, paused) = (ticket, continuation, true)
        timer = loop.assumeIsolated().scheduleTask(deadline: ticket.deadline) { [weak self] in self?.requestExpiry() }
        pauseChanged(true)
        if ticket.mode == .fullBody { _ = try startCollection() }
        return true
    }
    private func startCollection() throws -> BreakpointCommandResult {
        guard let ticket, let io else { throw ExchangeRuleFailure.unsupported("fullBodyBreakpoint") }
        let fields = HTTPHeaders(fields: ticket.originalHead.headers), expectations = ticket.direction == .request ? fields["expect"] : []
        guard HTTPExchange.expect100ContinueOnly(expectations) else { throw ExchangeRuleFailure.unsupported("fullBodyExpect") }
        var expected = fields.first(name: "content-length").flatMap(Int64.init)
        if case .response(let status, _, _) = ticket.originalHead,
           !HTTPMessageTranslation.responseBodyAllowed(requestMethod: .init(rawValue: requestMethod), status: .init(statusCode: status)) { expected = 0 }
        if ticket.direction == .request, sourceVersion != .http2, expected == nil, !fields.contains(name: "transfer-encoding") { expected = 0 }
        if let expected, expected > Int64(coordinator.limits.breakpointBodyBytes) {
            coordinator.bodyUnavailable(token: ticket.token, reason: .knownLengthTooLarge)
            return .unsupported
        }
        let spool = try ExactBodySpool(expectedLength: expected, io: io)
        guard coordinator.collecting(ticket.token, io: io) else {
            spool.cancel()
            return .invalid
        }
        (pump.spool, collecting) = (spool, true)
        if !expectations.isEmpty { sendContinue() }
        changed()
        return .accepted
    }
    @discardableResult
    func append(_ bytes: ByteBuffer) -> EventLoopFuture<Void> {
        guard isCollecting, !receivedEnd, let future = pump.append(
            bytes, isActive: { [weak self] in self?.resolved == false },
            onError: { [weak self] in self?.failBodyCallback($0) }, onChanged: { [weak self] in self?.changed() })
        else { return loop.makeFailedFuture(OwnedFileError(.cancelled)) }
        changed()
        return future
    }
    func finishBody(trailers: [HeaderField]) {
        guard isCollecting, !receivedEnd, pump.spool != nil else { return }
        receivedEnd = true
        pump.finish(
            trailers: trailers, isActive: { [weak self] in self?.resolved == false && self?.ticket != nil },
            onError: { [weak self] in self?.failBodyCallback($0) }) { [weak self] source in
            guard let self, let ticket = self.ticket else { return source.cancel() }
            guard self.coordinator.clock.now < ticket.deadline else {
                source.cancel()
                return self.requestExpiry()
            }
            guard self.coordinator.bodyReady(token: ticket.token, source: source) else {
                if self.coordinator.clock.now >= ticket.deadline { self.requestExpiry() }
                return
            }
            (self.body, self.collecting) = (source, false)
            self.changed()
        }
        changed()
    }
    private func receive(_ delivery: BreakpointCoordinator.Delivery) {
        loop.preconditionInEventLoop()
        guard !resolved, let ticket, continuation != nil else { return }
        switch delivery {
        case .end(let reason): applyEnd(reason)
        case .command(let command, let op):
            guard command.token == ticket.token, coordinator.isPending(ticket.token, operation: op) else { return }
            guard coordinator.clock.now < ticket.deadline else { return requestExpiry() }
            switch command {
            case .continue(_, let edit): handleContinue(edit, ticket: ticket, operation: op)
            case .cancel:
                coordinator.releaseImported(ticket.token)
                if coordinator.complete(ticket.token, operation: op, result: .accepted) { applyEnd(.cancelled) }
            case .collectBody:
                do { _ = coordinator.complete(ticket.token, operation: op, result: try startCollection(), retaining: true) }
                catch is ExchangeRuleFailure { _ = coordinator.complete(ticket.token, operation: op, result: .unsupported, retaining: true) }
                catch { failBodyCallback(error, operation: op) }
            }
        }
    }
    private func handleContinue(_ edit: BreakpointEdit, ticket: BreakpointTicket, operation: UUID) {
        do {
            try HTTPMutationValidator.validateBreakpointHeadBudget(edit.head, limits: coordinator.limits)
            guard !collecting else { throw InvalidEdit() }
            guard let body else {
                if let b = edit.body, case .unchanged = b {} else if edit.body != nil { throw InvalidEdit() }
                try HTTPMutationValidator.validateEdit(
                    original: ticket.effectiveHead, edited: edit.head, body: .init(length: nil, complete: false, changed: false),
                    upgradeCandidate: HTTPMutationValidator.isUpgradeCandidate(ticket.originalHead.headers), limits: coordinator.limits)
                return accept(edit: edit, source: nil, descriptor: nil, operation: operation)
            }
            let changed: Bool = if case .replace = edit.body { true } else if case .replaceSource = edit.body { true } else { false }
            if ticket.direction == .request, ticket.routeKind == .local, changed { throw InvalidEdit() }
            var length = body.size
            switch edit.body {
            case .replace(let data):
                guard data.count <= coordinator.limits.editorBodyBytes else { throw InvalidEdit() }
                length = Int64(data.count)
            case .replaceSource(let src):
                guard coordinator.ownsReplacement(src, token: ticket.token), src.size <= Int64(coordinator.limits.breakpointBodyBytes) else { throw InvalidEdit() }
                length = src.size
            default: break
            }
            let descriptor = HTTPBodyDescriptor(length: length, complete: true, changed: changed, encodingChoice: edit.bodyEncodingChoice, trailers: body.trailers)
            let plan = try BreakpointFraming.plan(original: ticket.effectiveHead, edited: edit.head, body: descriptor,
                                                  source: sourceVersion, target: sourceVersion, requestMethod: requestMethod, limits: coordinator.limits)
            if case .replace(let data) = edit.body, plan.bodyAllowed {
                guard let io else { throw InvalidEdit() }
                let (future, cancel) = try io.writeSpool(data: data)
                cancelReplacement = cancel
                future.assumeIsolated().whenComplete { [weak self] result in
                    guard let self, !self.resolved, let cur = self.ticket, self.coordinator.isPending(cur.token, operation: operation) else {
                        if case .success(let source) = result { source.cancel() }
                        return
                    }
                    self.cancelReplacement = nil
                    switch result {
                    case .success(let source): self.accept(edit: edit, source: source, descriptor: descriptor, operation: operation)
                    case .failure(let error): self.failBodyCallback(error, operation: operation)
                    }
                }
            } else {
                let source: ExactBodySource = if case .replaceSource(let rep) = edit.body, plan.bodyAllowed { rep } else { body }
                var selected = descriptor
                if !plan.bodyAllowed { (selected.length, selected.changed) = (source.size, false) }
                accept(edit: edit, source: source, descriptor: selected, operation: operation, ignoredBodyEdit: changed && !plan.bodyAllowed)
            }
        } catch { _ = coordinator.complete(ticket.token, operation: operation, result: .invalid) }
    }
    private func accept(
        edit: BreakpointEdit, source: ExactBodySource?, descriptor: HTTPBodyDescriptor?,
        operation: UUID, bytesChanged: Bool? = nil, ignoredBodyEdit: Bool = false
    ) {
        guard let ticket, let continuation, !resolved, coordinator.isPending(ticket.token, operation: operation) else { return source?.cancel() ?? () }
        guard coordinator.clock.now < ticket.deadline else {
            source?.cancel()
            return requestExpiry()
        }
        if bytesChanged == nil, descriptor?.changed == true, let source, let original = body,
           source.size == original.size, source.lease.id != original.lease.id, let io {
            return compareBytes(original: original, replacement: source, edit: edit, descriptor: descriptor,
                                ticket: ticket, operation: operation, io: io, ignoredBodyEdit: ignoredBodyEdit)
        }
        let release: () -> Void
        do {
            switch continuation {
            case .response(var head, let resumeResponse):
                guard case .response(let status, let reason, let fields) = edit.head else { throw InvalidEdit() }
                (head.status, head.headers) = (HTTPResponseStatus(statusCode: status, reasonPhrase: reason ?? ""), HTTPHeaders(fields: fields))
                release = { resumeResponse(head) }
            case .request(let request):
                guard case .request(let edited, let fields) = edit.head, case .request(let paused, _) = ticket.effectiveHead else { throw InvalidEdit() }
                let next: ExchangeRuleContinuation
                switch request {
                case .local, .localDirectory, .generated, .close:
                    guard edited == paused else { throw InvalidEdit() }
                    next = request
                case .network:
                    let sensitive: Set<String> = ["authorization", "cookie", "origin", "referer"]
                    let explicit = fields.filter { f in
                        sensitive.contains(f.name.lowercased()) && !ticket.effectiveHead.headers.contains { $0.name.lowercased() == f.name.lowercased() && $0.value == f.value }
                    }
                    next = .network(head: .request(edited, headers: EffectiveRequestRoute.sanitizedHeaders(fields, from: paused, to: edited, preserveCredentials: false, explicitCredentialFields: explicit)), body: source)
                }
                release = { self.resume(next) }
            }
        } catch { return _ = coordinator.complete(ticket.token, operation: operation, result: .invalid) }
        guard coordinator.clock.now < ticket.deadline else {
            source?.cancel()
            return requestExpiry()
        }
        guard coordinator.isPending(ticket.token, operation: operation) else { return source?.cancel() ?? () }
        coordinator.releaseImported(ticket.token, preserving: source?.lease.id)
        guard coordinator.complete(ticket.token, operation: operation, result: .accepted) else { return source?.cancel() ?? () }
        if let source, let descriptor {
            continueBody(.init(source: source, original: ticket.effectiveHead, descriptor: descriptor,
                               bytesChanged: descriptor.changed && bytesChanged != false, version: sourceVersion, ignoredBodyEdit: ignoredBodyEdit))
        }
        finish(transferring: source)
        release()
    }
    private func compareBytes(
        original: ExactBodySource, replacement source: ExactBodySource, edit: BreakpointEdit,
        descriptor: HTTPBodyDescriptor?, ticket: BreakpointTicket, operation: UUID, io: BodyFileIO, ignoredBodyEdit: Bool
    ) {
        checkingSource = source
        let promise = loop.makePromise(of: Bool.self)
        comparison = promise.completeWithTask {
            var offset: Int64 = 0
            while offset < source.size {
                try Task.checkCancellation()
                let count = min(65_536, max(1, io.limits.ioChunkBytes), Int(source.size - offset))
                let retained = try io.budgets.reserve(category: .io, bytes: Int64(count) * 2)
                defer { retained.release() }
                let a = try await original.read(offset: offset, maxBytes: count), b = try await source.read(offset: offset, maxBytes: count)
                if a != b { return true }
                guard !a.isEmpty else { throw OwnedFileError(.shortRead) }
                offset += Int64(a.count)
            }
            return false
        }
        promise.futureResult.assumeIsolated().whenComplete { [weak self] result in
            guard let self, !self.resolved else { return source.cancel() }
            (self.checkingSource, self.comparison) = (nil, nil)
            switch result {
            case .failure(let error as OwnedFileError) where error.code == .operationInFlight || error.code == .capacityExceeded:
                if !self.coordinator.ownsReplacement(source, token: ticket.token) { source.cancel() }
                _ = self.coordinator.complete(ticket.token, operation: operation, result: .invalid)
            case .failure(let error):
                source.cancel()
                self.failBodyCallback(error, operation: operation)
            case .success(let changed):
                self.accept(edit: edit, source: source, descriptor: descriptor, operation: operation, bytesChanged: changed, ignoredBodyEdit: ignoredBodyEdit)
            }
        }
    }
    func failBodyCallback(_ error: Error, operation: UUID? = nil) {
        guard !resolved, let ticket, let result = coordinator.claimBodyFailure(ticket.token, operation: operation) else { return }
        if result == .expired { applyEnd(.expired) }
        else {
            finish()
            bodyFailure(error)
        }
    }
    private func requestExpiry() { if !resolved, let ticket, coordinator.claimExpiry(ticket.token) { applyEnd(.expired) } }
    private func applyEnd(_ reason: BreakpointEndReason) {
        guard !resolved, ticket != nil else { return }
        finish()
        fail(reason)
    }
    private func finish(transferring source: ExactBodySource? = nil) {
        resolved = true
        pump.cancel()
        cancelReplacement?()
        comparison?.cancel()
        checkingSource?.cancel()
        if body?.lease.id != source?.lease.id { body?.cancel() }
        timer?.cancel()
        (cancelReplacement, comparison, checkingSource, body, timer, continuation, ticket) = (nil, nil, nil, nil, nil, nil, nil)
        if paused {
            paused = false
            pauseChanged(false)
        }
    }
    func abandon() {
        loop.preconditionInEventLoop()
        guard !resolved else { return }
        if let ticket { coordinator.remove(ticket.token) }
        finish()
    }
}
