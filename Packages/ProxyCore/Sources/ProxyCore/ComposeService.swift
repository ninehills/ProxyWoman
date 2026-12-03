import FlowStore
import Foundation
import Localization
import NIOCore
import NIOHTTP1
import os
import RulesEngine

public enum ComposeHTTPVersion: Sendable, Equatable { case automatic, http1Only }
public enum ComposeBody: Sendable, Equatable { case none, bytes(Data), asset(UUID) }
public enum ComposeDelivery: Sendable, Equatable { case notSent, unknown, answered }

public struct ComposePolicy: Sendable, Equatable {
    public static let timeoutRange: ClosedRange<Duration> = .seconds(1)...(.seconds(600))
    public var applyRules: Bool, timeout: Duration, httpVersion: ComposeHTTPVersion
    public init(applyRules: Bool = false, timeout: Duration = .seconds(60), httpVersion: ComposeHTTPVersion = .automatic) {
        (self.applyRules, self.timeout, self.httpVersion) = (applyRules, timeout, httpVersion)
    }
}

public struct ComposeRequest: Sendable {
    public var id: UUID, method: String, url: URL, headers: [HeaderField], body: ComposeBody
    public var sourceFlowID: Int?, policy: ComposePolicy, repeatTag: RepeatRunTag?
    public init(id: UUID = UUID(), method: String, url: URL, headers: [HeaderField] = [], body: ComposeBody = .none,
                sourceFlowID: Int? = nil, policy: ComposePolicy = ComposePolicy(), repeatTag: RepeatRunTag? = nil) {
        (self.id, self.method, self.url, self.headers, self.body, self.sourceFlowID, self.policy, self.repeatTag) = (
            id, method, url, headers, body, sourceFlowID, policy, repeatTag)
    }
}

public struct ComposeResponse: Sendable, Equatable {
    public let status: Int, reason: String, headers: [HeaderField], body: Data, bodyBytes: UInt64, truncated: Bool, trailers: [HeaderField]
}

public enum ComposeFailureCode: String, Sendable, CaseIterable {
    case busy = "compose.busy", shutdown = "compose.shutdown", cancelled = "compose.cancelled"
    case invalidRequest = "compose.invalidRequest", bodyUnavailable = "compose.bodyUnavailable"
    case responseIncomplete = "compose.responseIncomplete", timeout = "compose.timeout"
}

public struct ComposeFailure: Error, Sendable, Equatable {
    public let code: String, message: String, detail: String?
    public init(code: String, message: String, detail: String? = nil) { (self.code, self.message, self.detail) = (code, message, detail) }
    init(_ code: ComposeFailureCode, argument: String? = nil, detail: String? = nil) {
        self.init(code: code.rawValue, message: ComposeFailureText.message(code, detail: argument), detail: detail)
    }
    static func invalid(_ detail: String) -> ComposeFailure { ComposeFailure(.invalidRequest, argument: detail, detail: detail) }
}

public struct ComposeResult: Sendable {
    public let flowID: Int?, response: ComposeResponse?, failure: ComposeFailure?, partialResponse: ComposeResponse?, delivery: ComposeDelivery
    init(flowID: Int?, response: ComposeResponse?, failure: ComposeFailure?, partialResponse: ComposeResponse? = nil, delivery: ComposeDelivery = .notSent) {
        (self.flowID, self.response, self.failure, self.partialResponse, self.delivery) = (
            flowID, response, failure, failure == nil ? nil : partialResponse, delivery)
    }
}

enum ComposeFailureText {
    static func message(_ code: ComposeFailureCode, detail: String? = nil, localizer: Localizer = L10n.localizer) -> String {
        switch code {
        case .invalidRequest: localizer.format("compose.failure.invalidRequest", arguments: [detail ?? ""])
        case .timeout: localizer.format("compose.failure.timeout", arguments: [detail ?? "", detail == "1" ? 1 : 2])
        case .busy, .shutdown, .cancelled, .bodyUnavailable, .responseIncomplete:
            localizer.string("compose.failure." + code.rawValue.dropFirst("compose.".count))
        }
    }
    static func seconds(_ duration: Duration) -> String {
        let (s, a) = duration.components
        guard a != 0 else { return String(s) }
        var text = String(format: "%.3f", Double(s) + Double(a) / 1e18)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }
    static func notRunning(localizer: Localizer = L10n.localizer) -> String { localizer.string("compose.notRunning") }
}

public final class ComposeService: Sendable {
    struct Limits: Sendable, Equatable {
        var concurrentSends, queuedSends, responseBodyBytes, requestBodyBytes: Int
        init(concurrentSends: Int = 10, queuedSends: Int = 16, responseBodyBytes: Int = 8_388_608, requestBodyBytes: Int = 536_870_912) {
            (self.concurrentSends, self.queuedSends, self.responseBodyBytes, self.requestBodyBytes) = (
                max(1, concurrentSends), max(0, queuedSends), max(0, responseBodyBytes), max(0, requestBodyBytes))
        }
        init(_ limits: RulesLimits) { self.init(concurrentSends: limits.composeSends, responseBodyBytes: limits.editorBodyBytes, requestBodyBytes: limits.composeBodyBytes) }
    }
    struct Runtime: Sendable { let loops: EventLoopGroup, environment: @Sendable () -> ProxyEnvironment }
    private struct Prepared: Sendable {
        let request: ComposeRequest, scheme: String, method: String, target: RequestTarget, headers: [HeaderField], admission = UUID()
    }
    private struct Active {
        let admission: UUID, continuation: CheckedContinuation<ComposeResult, Never>
        var stop: ComposeFailureCode? = nil, context: NIOLoopBound<OutboundExecutionContext>? = nil
    }
    private struct State {
        var accepting = false, runtime: Runtime? = nil, active: [UUID: Active] = [:]
        var queue: [(prepared: Prepared, continuation: CheckedContinuation<ComposeResult, Never>)] = []
        var drained: [CheckedContinuation<Void, Never>] = []
    }
    private struct ValidationError: Error { let code: String }
    private let limits: Limits, state = OSAllocatedUnfairLock(initialState: State())
    private static let framingNames: Set<String> = ["content-length", "transfer-encoding"]
    init(limits: Limits) { self.limits = limits }
    public func send(_ request: ComposeRequest) async -> ComposeResult {
        let prepared: Prepared
        do { prepared = try prepare(request) } catch {
            return ComposeResult(flowID: nil, response: nil, failure: .invalid((error as? HTTPMutationError)?.code.rawValue ?? (error as? ValidationError)?.code ?? "invalidRequest"))
        }
        let admission = prepared.admission
        return await withTaskCancellationHandler {
            await withCheckedContinuation { admit(prepared, $0) }
        } onCancel: { self.cancel(request.id, admission: admission) }
    }
    @discardableResult public func cancel(_ id: UUID) -> Bool { cancel(id, admission: nil) }
    @discardableResult
    private func cancel(_ id: UUID, admission: UUID?) -> Bool {
        let (found, queuedCont, context) = state.withLock { s -> (Bool, CheckedContinuation<ComposeResult, Never>?, NIOLoopBound<OutboundExecutionContext>?) in
            if let i = s.queue.firstIndex(where: { $0.prepared.request.id == id && (admission == nil || $0.prepared.admission == admission) }) {
                return (true, s.queue.remove(at: i).continuation, nil)
            }
            guard let entry = s.active[id], admission == nil || entry.admission == admission else { return (false, nil, nil) }
            if s.active[id]?.stop == nil { s.active[id]?.stop = .cancelled }
            return (true, nil, s.active[id]?.context)
        }
        queuedCont?.resume(returning: Self.failed(.cancelled))
        if let context { stop(context, .cancelled) }
        return found
    }
    func beginRun(_ runtime: Runtime) { state.withLock { ($0.runtime, $0.accepting) = (runtime, true) } }
    func stopAdmission() { state.withLock { $0.accepting = false } }
    func shutdown() async {
        let (queued, running) = state.withLock { s in
            (s.accepting, s.runtime) = (false, nil)
            let queued = s.queue
            s.queue.removeAll()
            for id in s.active.keys where s.active[id]?.stop == nil { s.active[id]?.stop = .shutdown }
            return (queued, s.active.values.compactMap { $0.stop == .shutdown ? $0.context : nil })
        }
        queued.forEach { $0.continuation.resume(returning: Self.failed(.shutdown)) }
        running.forEach { stop($0, .shutdown) }
        await withCheckedContinuation { cont in
            let idle = state.withLock { s -> Bool in
                if s.active.isEmpty { return true }
                s.drained.append(cont)
                return false
            }
            if idle { cont.resume() }
        }
    }
    private func admit(_ prepared: Prepared, _ continuation: CheckedContinuation<ComposeResult, Never>) {
        let id = prepared.request.id
        enum Decision { case start(Runtime), wait, reject(ComposeResult) }
        let decision = state.withLock { s -> Decision in
            if Task.isCancelled { return .reject(Self.failed(.cancelled)) }
            guard s.accepting, let runtime = s.runtime else { return .reject(Self.notRunning()) }
            guard s.active[id] == nil, !s.queue.contains(where: { $0.prepared.request.id == id }) else {
                return .reject(.init(flowID: nil, response: nil, failure: .invalid("duplicateSend")))
            }
            if s.active.count < limits.concurrentSends {
                s.active[id] = Active(admission: prepared.admission, continuation: continuation)
                return .start(runtime)
            }
            guard s.queue.count < limits.queuedSends else { return .reject(Self.failed(.busy)) }
            s.queue.append((prepared, continuation))
            return .wait
        }
        switch decision {
        case .start(let runtime): start(prepared, runtime)
        case .wait: break
        case .reject(let result): continuation.resume(returning: result)
        }
    }
    private func start(_ prepared: Prepared, _ runtime: Runtime) {
        let loop = runtime.loops.next(), env = runtime.environment(), deadline = NIODeadline.now() + Self.timeAmount(prepared.request.policy.timeout)
        guard case .asset(let assetID) = prepared.request.body else {
            return loop.execute { self.launch(prepared, lease: nil, loop: loop, environment: env, deadline: deadline) }
        }
        Task {
            guard let lease = try? await env.assets?.lease(assetID) else { return self.complete(prepared.request.id, Self.failed(.bodyUnavailable)) }
            guard lease.size <= Int64(self.limits.requestBodyBytes) else {
                lease.cancel()
                return self.complete(prepared.request.id, .init(flowID: nil, response: nil, failure: .invalid("bodyTooLarge")))
            }
            loop.execute { self.launch(prepared, lease: lease, loop: loop, environment: env, deadline: deadline) }
        }
    }
    private func launch(_ prepared: Prepared, lease: OwnedFileLease?, loop: EventLoop, environment: ProxyEnvironment, deadline: NIODeadline) {
        let id = prepared.request.id
        let (body, length): (OutboundRequestBody, Int64) = switch prepared.request.body {
        case .none: (.none, 0)
        case .bytes(let data): (.bytes(data), Int64(data.count))
        case .asset: (.file(lease!), lease!.size)
        }
        let context = OutboundExecutionContext(contextID: id, eventLoop: loop, environment: environment, responseBodyLimit: limits.responseBodyBytes, body: body)
        context.completion.assumeIsolated().whenSuccess { self.complete(id, $0) }
        let bound = NIOLoopBound(context, eventLoop: loop)
        if let stopped = state.withLock({ s -> ComposeFailureCode? in
            guard s.active[id] != nil else { return .cancelled }
            if let stop = s.active[id]?.stop { return stop }
            s.active[id]?.context = bound
            return nil
        }) { return context.cancel(ComposeFailure(stopped)) }
        let req = prepared.request, policy = req.policy
        let head = HTTPRequestHead(version: .http1_1, method: HTTPMethod(rawValue: prepared.method), uri: prepared.target.originForm,
                                   headers: HTTPHeaders(fields: Self.framed(prepared.headers, length: length)))
        context.start(
            head: head, target: prepared.target, scheme: prepared.scheme,
            policy: .init(rulesEnabled: policy.applyRules, retry: .never, rejectsListener: true,
                          recordsWhilePaused: true, virtualClient: true, http1Only: policy.httpVersion == .http1Only),
            provenance: .init(source: .compose(sendID: req.id, sourceFlowID: req.sourceFlowID, sourceBoundary: nil),
                              rulesDisabled: !policy.applyRules, tools: .init(repeatRun: req.repeatTag)),
            deadline: deadline, timeoutFailure: ComposeFailure(.timeout, argument: ComposeFailureText.seconds(policy.timeout)))
    }
    private func stop(_ context: NIOLoopBound<OutboundExecutionContext>, _ code: ComposeFailureCode) {
        context.eventLoop.execute { context.value.cancel(ComposeFailure(code)) }
    }
    private func complete(_ id: UUID, _ result: ComposeResult) {
        let (continuation, next, runtime, drained, stopping) = state.withLock { s in
            let entry = s.active.removeValue(forKey: id), stopping = entry != nil && !s.accepting
            var next: [Prepared] = [], drained: [CheckedContinuation<Void, Never>] = []
            if s.accepting, s.runtime != nil {
                while s.active.count < limits.concurrentSends, !s.queue.isEmpty {
                    let q = s.queue.removeFirst()
                    s.active[q.prepared.request.id] = Active(admission: q.prepared.admission, continuation: q.continuation)
                    next.append(q.prepared)
                }
            }
            if s.active.isEmpty { swap(&drained, &s.drained) }
            return (entry?.continuation, next, s.runtime, drained, stopping)
        }
        let delivered = stopping && result.failure?.code == HTTPLocalFailureCode.breakpointCancelled.rawValue
            ? ComposeResult(flowID: result.flowID, response: nil, failure: ComposeFailure(.shutdown), partialResponse: result.partialResponse, delivery: result.delivery)
            : result
        continuation?.resume(returning: delivered)
        if let runtime { next.forEach { start($0, runtime) } }
        drained.forEach { $0.resume() }
    }
    private func prepare(_ request: ComposeRequest) throws -> Prepared {
        guard let c = URLComponents(url: request.url, resolvingAgainstBaseURL: false),
              let scheme = c.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw HTTPMutationError(code: .invalidScheme, field: .scheme)
        }
        if c.user != nil || c.password != nil { throw HTTPMutationError(code: .userinfoNotAllowed, field: .host) }
        var host = Substring(c.percentEncodedHost ?? "")
        if host.hasPrefix("["), host.hasSuffix("]") { host = host.dropFirst().dropLast() }
        let defaultPort = scheme == "https" ? 443 : 80, port = c.port ?? defaultPort
        let pathAndQuery = (c.percentEncodedPath.isEmpty ? "/" : c.percentEncodedPath) + (c.percentEncodedQuery.map { "?" + $0 } ?? "")
        let headers = request.headers.filter { !Self.framingNames.contains($0.name.lowercased()) }
        let length: Int64? = switch request.body {
        case .none: 0
        case .bytes(let d): Int64(d.count)
        case .asset: nil
        }
        try HTTPMutationValidator.validate(
            head: .request(.init(scheme: scheme, host: String(host), port: port, method: request.method, pathAndQuery: pathAndQuery), headers: headers),
            body: .init(length: length, complete: true, changed: false))
        if HTTPMutationValidator.isUpgradeCandidate(request.headers) { throw ValidationError(code: "upgradeNotSupported") }
        if !ComposePolicy.timeoutRange.contains(request.policy.timeout) { throw ValidationError(code: "timeoutOutOfRange") }
        if let length, length > Int64(limits.requestBodyBytes) { throw ValidationError(code: "bodyTooLarge") }
        return Prepared(request: request, scheme: scheme, method: request.method,
                        target: RequestTarget(host: String(host), port: port, originForm: pathAndQuery, defaultPort: defaultPort), headers: request.headers)
    }
    static func framed(_ headers: [HeaderField], length: Int64) -> [HeaderField] {
        var result: [HeaderField] = [], declared = false
        for f in headers {
            switch f.name.lowercased() {
            case "transfer-encoding": continue
            case "content-length":
                if !declared { result.append(HeaderField(name: f.name, value: String(length))) }
                declared = true
            default: result.append(f)
            }
        }
        if !declared, length > 0 { result.append(HeaderField(name: "Content-Length", value: String(length))) }
        return result
    }
    static func timeAmount(_ duration: Duration) -> TimeAmount {
        let (s, a) = duration.components
        return .nanoseconds(s * 1_000_000_000 + a / 1_000_000_000)
    }
    private static func failed(_ code: ComposeFailureCode) -> ComposeResult { .init(flowID: nil, response: nil, failure: ComposeFailure(code)) }
    private static func notRunning() -> ComposeResult {
        .init(flowID: nil, response: nil, failure: ComposeFailure(
            code: HTTPLocalFailureCode.serviceUnavailable.rawValue,
            message: HTTPLocalFailureText.serviceUnavailable(reason: ComposeFailureText.notRunning())))
    }
}

enum OutboundRequestBody { case none, bytes(Data), file(OwnedFileLease) }

final class OutboundExecutionContext: HTTPOutboundEnvironment, DownstreamResponseWriter {
    private enum Terminal { case finished, aborted }
    let contextID: UUID, environment: ProxyEnvironment, limits: HTTPTransportLimits, upstreamPool: UpstreamSessionPool, eventLoop: EventLoop
    let version: HTTPWireVersion = .http1_1, forwardingAllowed = true
    var knownClient: ClientApp? { nil }
    var isWritable: Bool { terminal == nil }
    var isActive: Bool { terminal == nil }
    var completion: EventLoopFuture<ComposeResult> { promise.futureResult }
    private let responseBodyLimit: Int, promise: EventLoopPromise<ComposeResult>
    private var body: OutboundRequestBody, bodyOffset: Int64 = 0, receivedBytes: UInt64 = 0, timeoutGeneration: UInt64 = 0
    private var bodyEnded = false, reading = false, feeding = false, didStart = false, poolClosed = false
    private var completed = false, truncated = false, ended = false, pendingBytes = 0, breakpointPauses = 0
    private var timeoutDeadline: NIODeadline?, timeoutRemaining: TimeAmount?, timeoutTask: Scheduled<Void>?, readTask: Task<Void, Never>?
    private var exchange: HTTPExchange?, started: HTTPExchange?, terminal: Terminal?
    private var failure: ComposeFailure?, timeoutFailure: ComposeFailure?, head: HTTPResponseHead?, trailers: HTTPHeaders?, collected = ByteBuffer()
    init(contextID: UUID, eventLoop: EventLoop, environment: ProxyEnvironment, limits: HTTPTransportLimits = .init(), responseBodyLimit: Int, body: OutboundRequestBody) {
        (self.contextID, self.eventLoop, self.environment, self.limits, self.responseBodyLimit, self.body) = (
            contextID, eventLoop, environment, limits, max(0, responseBodyLimit), body)
        self.promise = eventLoop.makePromise()
        self.upstreamPool = UpstreamSessionPool(eventLoop: eventLoop, environment: environment, limits: limits)
    }
    func start(head: HTTPRequestHead, target: RequestTarget, scheme: String, policy: HTTPExecutionPolicy,
               provenance: FlowProvenance, deadline: NIODeadline? = nil, timeoutFailure: ComposeFailure? = nil) {
        eventLoop.preconditionInEventLoop()
        precondition(!didStart, "one exchange per virtual client")
        guard terminal == nil else { return }
        if let deadline, let timeoutFailure {
            self.timeoutFailure = timeoutFailure
            armTimeout(deadline)
        }
        let ex = HTTPExchange(requestHead: head, target: target, scheme: scheme, downstream: self, connection: self,
                              transport: HTTPTransportMetadata(), policy: policy, provenance: provenance)
        (didStart, started) = (true, ex)
        guard terminal == nil else { return }
        ex.execute()
        pumpBody()
    }
    func cancel(_ failure: ComposeFailure) {
        eventLoop.preconditionInEventLoop()
        guard terminal == nil else { return }
        if ended, exchange?.disposeUnneededUpload() == true, terminal != nil { return }
        if self.failure == nil { self.failure = failure }
        exchange?.cancel(reason: failure.message)
        if terminal == nil { end(.aborted) }
    }
    private func armTimeout(_ deadline: NIODeadline) {
        timeoutDeadline = deadline
        timeoutGeneration &+= 1
        let gen = timeoutGeneration
        timeoutTask = eventLoop.assumeIsolated().scheduleTask(deadline: deadline) { [weak self] in
            guard let self, self.timeoutGeneration == gen, let failure = self.timeoutFailure else { return }
            self.timeoutTask = nil
            self.cancel(failure)
        }
    }
    func breakpointPauseChanged(_ paused: Bool) {
        eventLoop.preconditionInEventLoop()
        guard terminal == nil else { return }
        if paused {
            breakpointPauses += 1
            guard breakpointPauses == 1, let deadline = timeoutDeadline else { return }
            timeoutTask?.cancel()
            (timeoutTask, timeoutDeadline, timeoutRemaining) = (nil, nil, max(.zero, deadline - .now()))
            timeoutGeneration &+= 1
        } else if breakpointPauses > 0 {
            breakpointPauses -= 1
            guard breakpointPauses == 0, let remaining = timeoutRemaining else { return }
            timeoutRemaining = nil
            armTimeout(.now() + remaining)
        }
    }
    func onClient(_ callback: @escaping (ClientApp) -> Void) {}
    func whenForwardingAllowed(_ callback: @escaping () -> Void) { callback() }
    func flush() {}
    func responseFinished() { end(.finished) }
    func abort(_ error: Error) { end(.aborted) }
    func register(_ exchange: HTTPExchange, streamID: Int?) -> Bool {
        guard terminal == nil, self.exchange == nil, !didStart else { return false }
        self.exchange = exchange
        return true
    }
    func unregister(_ exchange: HTTPExchange) {
        guard self.exchange === exchange else { return }
        self.exchange = nil
        eventLoop.assumeIsolated().execute { if self.terminal == nil { self.end(.aborted) } }
    }
    func reservePendingBytes(_ count: Int) -> Bool {
        guard count <= limits.pendingBytesPerContext - pendingBytes else { return false }
        pendingBytes += count
        return true
    }
    func releasePendingBytes(_ count: Int) {
        pendingBytes -= count
        assert(pendingBytes >= 0)
    }
    func write(_ part: HTTPServerResponsePart) -> EventLoopFuture<Void> {
        guard terminal == nil else { return eventLoop.makeFailedFuture(HTTPTransportError.closed) }
        switch part {
        case .head(let response):
            if !((100..<200).contains(response.status.code) && response.status != .switchingProtocols), head == nil { head = response }
        case .body(.byteBuffer(let bytes)):
            let count = bytes.readableBytes, room = max(0, responseBodyLimit - collected.readableBytes)
            receivedBytes += UInt64(count)
            if room > 0, var slice = bytes.getSlice(at: bytes.readerIndex, length: min(room, count)) { collected.writeBuffer(&slice) }
            if count > room { truncated = true }
        case .body(.fileRegion(let region)):
            receivedBytes += UInt64(region.readableBytes)
            truncated = true
        case .end(let fields):
            (trailers, ended) = (fields, true)
            if !bodyEnded { eventLoop.assumeIsolated().execute { if self.terminal == nil { self.exchange?.disposeUnneededUpload() } } }
        }
        return eventLoop.makeSucceededVoidFuture()
    }
    func setRequestReading(_ enabled: Bool) {
        let resumed = enabled && !reading
        reading = enabled
        if resumed { eventLoop.assumeIsolated().execute { self.pumpBody() } }
    }
    private func pumpBody() {
        guard !feeding else { return }
        feeding = true
        defer { feeding = false }
        while terminal == nil, !ended, let exchange, !bodyEnded, readTask == nil {
            switch body {
            case .none:
                bodyEnded = true
                exchange.receiveRequest(.end(nil))
            case .bytes(let data):
                guard bodyOffset < Int64(data.count) else {
                    bodyEnded = true
                    exchange.receiveRequest(.end(nil))
                    continue
                }
                guard reading else { return }
                let start = data.startIndex + Int(bodyOffset), count = min(65_536, data.endIndex - start)
                bodyOffset += Int64(count)
                exchange.receiveRequest(.body(ByteBuffer(bytes: data[start..<(start + count)])))
            case .file(let lease):
                guard bodyOffset < lease.size else {
                    bodyEnded = true
                    releaseBody()
                    exchange.receiveRequest(.end(nil))
                    continue
                }
                guard reading else { return }
                read(lease)
            }
        }
    }
    private func read(_ lease: OwnedFileLease) {
        let offset = bodyOffset, promise = eventLoop.makePromise(of: Data.self)
        readTask = promise.completeWithTask { try await retryingCapacity { try await lease.read(offset: offset, maxBytes: 65_536) } }
        promise.futureResult.assumeIsolated().whenComplete { result in
            self.readTask = nil
            guard self.terminal == nil, let exchange = self.exchange else {
                self.releaseBody()
                return self.finishIfSettled()
            }
            guard case .success(let data) = result, !data.isEmpty, Int64(data.count) <= lease.size - offset else { return self.cancel(ComposeFailure(.bodyUnavailable)) }
            self.bodyOffset += Int64(data.count)
            exchange.receiveRequest(.body(ByteBuffer(bytes: data)))
            self.pumpBody()
        }
    }
    private func releaseBody() {
        guard readTask == nil, case .file(let lease) = body else { return }
        body = .none
        lease.cancel()
    }
    private func end(_ how: Terminal) {
        guard terminal == nil else { return }
        (terminal, reading) = (how, false)
        readTask?.cancel()
        timeoutTask?.cancel()
        (timeoutTask, timeoutDeadline, timeoutRemaining) = (nil, nil, nil)
        timeoutGeneration &+= 1
        releaseBody()
        upstreamPool.shutdown(error: nil).assumeIsolated().whenComplete { _ in
            self.poolClosed = true
            self.finishIfSettled()
        }
        finishIfSettled()
    }
    private func finishIfSettled() {
        guard let terminal, poolClosed, readTask == nil, !completed else { return }
        completed = true
        let outcome = makeResult(terminal)
        (started, exchange, body, head, trailers, collected) = (nil, nil, .none, nil, nil, ByteBuffer())
        promise.succeed(outcome)
    }
    private func makeResult(_ terminal: Terminal) -> ComposeResult {
        let flowID = started?.flowID, localFailure = started?.localFailure
        let delivery: ComposeDelivery = started?.upstreamFinalHeadReceived == true ? .answered : (started?.upstreamRequestSubmitted == true ? .unknown : .notSent)
        let partial = localFailure == nil ? delivered(complete: false) : nil
        if let failure { return ComposeResult(flowID: flowID, response: nil, failure: failure, partialResponse: partial, delivery: delivery) }
        if let code = localFailure {
            return ComposeResult(flowID: flowID, response: nil, failure: ComposeFailure(code: code.rawValue, message: started?.localFailureMessage ?? ""), delivery: delivery)
        }
        guard terminal == .finished, ended, let response = delivered(complete: true) else {
            return ComposeResult(flowID: flowID, response: nil, failure: ComposeFailure(.responseIncomplete), partialResponse: partial, delivery: delivery)
        }
        return ComposeResult(flowID: flowID, response: response, failure: nil, delivery: delivery)
    }
    private func delivered(complete: Bool) -> ComposeResponse? {
        guard let head, head.status != .switchingProtocols else { return nil }
        return ComposeResponse(
            status: Int(head.status.code), reason: head.status.reasonPhrase,
            headers: head.headers.fields.filter { $0.name.lowercased() != "transfer-encoding" },
            body: Data(collected.readableBytesView), bodyBytes: receivedBytes, truncated: truncated,
            trailers: complete ? trailers?.fields ?? [] : [])
    }
}
