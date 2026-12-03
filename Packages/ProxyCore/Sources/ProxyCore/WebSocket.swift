import Crypto
import CWebSocketZlib
import Darwin
import FlowStore
import Foundation
import NIOCore
import NIOHTTP1
import os

struct WebSocketCompressionParameters: Sendable, Equatable { var windowBits = 15, noContextTakeover = false }
struct WebSocketCompression: Sendable, Equatable {
    var client = WebSocketCompressionParameters(), server = WebSocketCompressionParameters()
    func parameters(for direction: WebSocketDirection) -> WebSocketCompressionParameters { direction == .clientToServer ? client : server }
}
enum WebSocketObservationMode: Sendable, Equatable { case messages(WebSocketCompression?), opaqueFrames, disabled }
struct WebSocketObservationClock: Sendable {
    let wallNow: @Sendable () -> Date, monotonicNow: @Sendable () -> UInt64
    static let live = Self(wallNow: { Date() }, monotonicNow: { DispatchTime.now().uptimeNanoseconds })
}

enum WebSocketExtensionParser {
    enum ParseError: Error { case invalidSyntax }
    typealias Offer = (name: String, params: [(name: String, value: String?)])
    static func parse(_ fields: [String]) throws -> [Offer] {
        var result: [Offer] = []
        for field in fields {
            let bytes = Array(field.utf8)
            var i = 0
            func ows() { while i < bytes.count && (bytes[i] == 32 || bytes[i] == 9) { i += 1 } }
            func take(_ b: UInt8) -> Bool {
                guard i < bytes.count, bytes[i] == b else { return false }
                i += 1
                return true
            }
            func token() throws -> String {
                let s = i
                while i < bytes.count && isTokenByte(bytes[i]) { i += 1 }
                guard i > s else { throw ParseError.invalidSyntax }
                return String(decoding: bytes[s..<i], as: UTF8.self)
            }
            func value() throws -> String {
                guard take(34) else { return try token() }
                var out: [UInt8] = []
                while i < bytes.count {
                    if take(34) {
                        guard !out.isEmpty, out.allSatisfy(isTokenByte) else { throw ParseError.invalidSyntax }
                        return String(decoding: out, as: UTF8.self)
                    }
                    let esc = take(92)
                    guard i < bytes.count else { throw ParseError.invalidSyntax }
                    let b = bytes[i]
                    i += 1
                    guard esc ? (b == 9 || (b >= 32 && b != 127)) : (b == 9 || b == 32 || b == 33 || (b >= 35 && b != 92 && b != 127)) else { throw ParseError.invalidSyntax }
                    out.append(b)
                }
                throw ParseError.invalidSyntax
            }
            ows()
            guard i < bytes.count else { throw ParseError.invalidSyntax }
            while true {
                let name = try token()
                var params: [(String, String?)] = []
                ows()
                while take(59) {
                    ows()
                    let p = try token()
                    ows()
                    var v: String?
                    if take(61) {
                        ows()
                        v = try value()
                        ows()
                    }
                    params.append((p, v))
                }
                result.append((name, params))
                if i == bytes.count { break }
                guard take(44) else { throw ParseError.invalidSyntax }
                ows()
                guard i < bytes.count else { throw ParseError.invalidSyntax }
            }
        }
        return result
    }
    static func isTokenByte(_ b: UInt8) -> Bool {
        (48...57).contains(b) || (65...90).contains(b) || (97...122).contains(b) || [33, 35, 36, 37, 38, 39, 42, 43, 45, 46, 94, 95, 96, 124, 126].contains(b)
    }
}

struct WebSocketHandshakeAssessment: Sendable, Equatable {
    let handshake: WebSocketHandshake, mode: WebSocketObservationMode
    static func evaluate(request: HTTPRequestHead, response: HTTPResponseHead) -> Self {
        let offeredExt = request.headers["Sec-WebSocket-Extensions"], selectedExt = response.headers["Sec-WebSocket-Extensions"]
        let protos = tokenList(request.headers["Sec-WebSocket-Protocol"]), selProtos = tokenList(response.headers["Sec-WebSocket-Protocol"])
        var handshake = WebSocketHandshake(
            requestMethod: request.method.rawValue, version: "HTTP/\(request.version.major).\(request.version.minor)",
            requestHeaders: request.headers.fields, responseHeaders: response.headers.fields, responseStatus: Int(response.status.code),
            offeredProtocols: protos ?? [], selectedProtocol: selProtos?.first, offeredExtensions: offeredExt, selectedExtensions: selectedExt, requestURI: request.uri)
        func finish(_ status: WebSocketHandshakeStatus, _ mode: WebSocketObservationMode, _ code: String? = nil) -> Self {
            (handshake.assessment, handshake.diagnostics) = (status, code.map { [WebSocketDiagnostic(code: $0)] } ?? [])
            return Self(handshake: handshake, mode: mode)
        }
        guard request.method == .GET, request.version == .http1_1, response.version == .http1_1,
              let host = single(request.headers, "Host"), !host.isEmpty, single(request.headers, "Sec-WebSocket-Version") == "13",
              let key = single(request.headers, "Sec-WebSocket-Key"), Data(base64Encoded: key)?.count == 16,
              hasToken(request.headers, "Connection", "upgrade"), hasToken(request.headers, "Upgrade", "websocket"),
              response.status.code == 101, hasToken(response.headers, "Connection", "upgrade"), hasToken(response.headers, "Upgrade", "websocket")
        else { return finish(.invalid, .disabled, "invalidHandshake") }
        let expected = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
        guard single(response.headers, "Sec-WebSocket-Accept") == expected, let protos, Set(protos).count == protos.count,
              let selProtos, selProtos.count <= 1, response.headers["Sec-WebSocket-Protocol"].count <= 1, selProtos.allSatisfy(protos.contains)
        else { return finish(.invalid, .disabled, "invalidAcceptOrProtocol") }
        guard let offered = try? WebSocketExtensionParser.parse(offeredExt), let selected = try? WebSocketExtensionParser.parse(selectedExt)
        else { return finish(.negotiationUnverified, .disabled, "invalidExtensionGrammar") }
        if selected.isEmpty { return finish(.verified, .messages(nil)) }
        var compression: WebSocketCompression?
        for sel in selected {
            let candidates = offered.filter { $0.name == sel.name }
            guard !candidates.isEmpty else { return finish(.negotiationUnverified, .disabled, "unofferedExtension") }
            if sel.name == "permessage-deflate" {
                guard compression == nil, let resp = DeflateParameters(sel, response: true),
                      candidates.contains(where: { DeflateParameters($0, response: false).map(resp.matches) == true })
                else { return finish(.negotiationUnverified, .disabled, "invalidDeflateNegotiation") }
                compression = resp.compression
            }
        }
        guard selected.count == 1, selected[0].name == "permessage-deflate" else { return finish(.opaqueExtension, .opaqueFrames, "opaqueExtension") }
        return finish(.verified, .messages(compression))
    }
    private static let ows = CharacterSet(charactersIn: " \t")
    private static func single(_ headers: HTTPHeaders, _ name: String) -> String? {
        let v = headers[name]
        return v.count == 1 ? v[0].trimmingCharacters(in: ows) : nil
    }
    private static func tokenList(_ fields: [String]) -> [String]? {
        var out: [String] = []
        for field in fields {
            for part in field.split(separator: ",", omittingEmptySubsequences: false) {
                let t = part.trimmingCharacters(in: ows)
                guard !t.isEmpty, t.utf8.allSatisfy(WebSocketExtensionParser.isTokenByte) else { return nil }
                out.append(t)
            }
        }
        return out
    }
    private static func hasToken(_ headers: HTTPHeaders, _ name: String, _ token: String) -> Bool { tokenList(headers[name])?.contains { $0.lowercased() == token } == true }
    private struct DeflateParameters {
        var serverNo = false, clientNo = false, hasClientWindow = false, serverWindow: Int?, clientWindow: Int?
        init?(_ offer: WebSocketExtensionParser.Offer, response: Bool) {
            var seen: Set<String> = []
            for (name, value) in offer.params {
                guard seen.insert(name).inserted else { return nil }
                switch name {
                case "server_no_context_takeover":
                    guard value == nil else { return nil }
                    serverNo = true
                case "client_no_context_takeover":
                    guard value == nil else { return nil }
                    clientNo = true
                case "server_max_window_bits", "client_max_window_bits":
                    let isClient = name == "client_max_window_bits"
                    if isClient { hasClientWindow = true }
                    if let value {
                        guard let bits = Int(value), (8...15).contains(bits), String(bits) == value else { return nil }
                        if isClient { clientWindow = bits } else { serverWindow = bits }
                    } else if response || !isClient { return nil }
                default: return nil
                }
            }
        }
        func matches(_ offer: Self) -> Bool {
            (!offer.serverNo || serverNo) && (offer.serverWindow.map { b in serverWindow.map { $0 <= b } ?? false } ?? true) && (!hasClientWindow || offer.hasClientWindow)
        }
        var compression: WebSocketCompression {
            .init(client: .init(windowBits: clientWindow ?? 15, noContextTakeover: clientNo), server: .init(windowBits: serverWindow ?? 15, noContextTakeover: serverNo))
        }
    }
}

struct WebSocketUTF8Validator {
    private var remaining = 0, lower: UInt8 = 0x80, upper: UInt8 = 0xBF, valid = true
    mutating func feed(_ bytes: Data) -> Bool {
        for b in bytes {
            guard valid else { return false }
            if remaining > 0 {
                guard b >= lower && b <= upper else {
                    valid = false
                    return false
                }
                (remaining, lower, upper) = (remaining - 1, 0x80, 0xBF)
            } else {
                switch b {
                case 0...0x7F: break
                case 0xC2...0xDF: remaining = 1
                case 0xE0: (remaining, lower) = (2, 0xA0)
                case 0xE1...0xEC, 0xEE...0xEF: remaining = 2
                case 0xED: (remaining, upper) = (2, 0x9F)
                case 0xF0: (remaining, lower) = (3, 0x90)
                case 0xF1...0xF3: remaining = 3
                case 0xF4: (remaining, upper) = (3, 0x8F)
                default: valid = false
                }
            }
        }
        return valid
    }
    func finish() -> Bool { valid && remaining == 0 }
}

struct WebSocketPendingHandshake: ~Copyable {
    private let request: HTTPRequestHead, requestCharge: WebSocketReservation, budget: WebSocketMemoryBudget
    private var response: HTTPResponseHead?, responseCharge: WebSocketReservation?
    init?(request: HTTPRequestHead, budget: WebSocketMemoryBudget) {
        guard request.headers.contains(name: "upgrade"),
              let charge = Self.reserve(request: request, response: nil, budget: budget, staging: false) else { return nil }
        self.init(request: request, budget: budget, charge: charge)
    }
    private init(request: HTTPRequestHead, budget: WebSocketMemoryBudget, charge: consuming WebSocketReservation) {
        self.request = request
        self.response = nil
        self.requestCharge = charge
        self.responseCharge = nil
        self.budget = budget
    }
    mutating func captureResponse(_ response: HTTPResponseHead) {
        guard self.response == nil, response.status == .switchingProtocols,
              let charge = Self.reserve(request: nil, response: response, budget: budget, staging: false) else { return }
        responseCharge = consume charge
        self.response = response
    }
    consuming func begin(flowID: Int, coordinator: WebSocketCaptureCoordinator, eventLoop: EventLoop) -> ObservationHandle? {
        response.flatMap { coordinator.begin(flowID: flowID, request: request, response: $0, eventLoop: eventLoop) }
    }
    static func reserve(request: HTTPRequestHead?, response: HTTPResponseHead?, budget: WebSocketMemoryBudget, staging: Bool) -> WebSocketReservation? {
        var bytes = 0, fields = 0, neg = 0
        func scan(_ headers: HTTPHeaders) {
            for (k, v) in headers {
                (fields, bytes) = (fields + 1, bytes + k.utf8.count + v.utf8.count)
                let l = k.lowercased()
                if l == "sec-websocket-extensions" || l == "sec-websocket-protocol" { neg += v.utf8.count }
            }
        }
        if let request {
            bytes += request.uri.utf8.count + request.method.rawValue.utf8.count + 32
            scan(request.headers)
        }
        if let response {
            bytes += 32
            scan(response.headers)
        }
        return staging
            ? budget.reserveHandshakeMetadata(headCount: 2, headerFieldCount: fields, scalarStringCount: neg * 8 + 16, containerCount: neg * 4 + 8, utf8Bytes: bytes * 4 + 4096)
            : budget.reserveHandshakeMetadata(headCount: 1, headerFieldCount: fields, scalarStringCount: 4, containerCount: 2, utf8Bytes: bytes)
    }
}

enum WebSocketWorkDecision: Sendable, Equatable { case allowed, stopSession, stopDirection }

final class WebSocketWorkLimiter: Sendable {
    let limits: WebSocketLimits
    private let budget: WebSocketMemoryBudget, now: @Sendable () -> UInt64, state: OSAllocatedUnfairLock<State>
    private struct Bucket: Sendable {
        let rate: Int
        var tokens: Int, last: UInt64, rem: UInt64 = 0
        init(_ rate: Int, _ t: UInt64) { (self.rate, self.tokens, self.last) = (max(0, rate), max(0, rate), t) }
        mutating func refill(_ t: UInt64) {
            guard t > last else { return }
            let dt = t - last
            last = t
            if dt >= 1_000_000_000 {
                (tokens, rem) = (rate, 0)
                return
            }
            let q = UInt64(1_000_000_000).dividingFullWidth(UInt64(rate).multipliedFullWidth(by: dt)), total = q.remainder + rem
            let added = Int(q.quotient + total / 1_000_000_000)
            rem = total % 1_000_000_000
            if added >= rate - tokens { (tokens, rem) = (rate, 0) } else { tokens += added }
        }
    }
    private final class Entry: @unchecked Sendable {
        let metadata: WebSocketReservation
        var frames: Bucket, expanded: Bucket, native: Bucket
        init(_ r: consuming WebSocketReservation, _ limits: WebSocketLimits, _ t: UInt64) {
            self.metadata = r
            (frames, expanded, native) = (Bucket(limits.sessionFramesPerSecond, t), Bucket(limits.sessionExpandedPerSecond, t), Bucket(limits.sessionNativePerSecond, t))
        }
    }
    private struct State: Sendable { var entries: [UUID: Entry] = [:], expanded: Bucket, native: Bucket }
    init(limits: WebSocketLimits, budget: WebSocketMemoryBudget, now: @escaping @Sendable () -> UInt64) {
        (self.limits, self.budget, self.now) = (limits, budget, now)
        let t = now()
        state = .init(initialState: State(expanded: Bucket(limits.storeExpandedPerSecond, t), native: Bucket(limits.storeNativePerSecond, t)))
    }
    func admit(session: UUID, frames: Int, expandedBytes: Int, nativeOperations: Int) -> WebSocketWorkDecision {
        guard frames >= 0, expandedBytes >= 0, nativeOperations >= 0 else { return .stopSession }
        let t = now()
        let candidate: Entry? = if state.withLock({ $0.entries[session] == nil }), let res = budget.reserve(category: .metadata, bytes: 512) { Entry(res, limits, t) } else { nil }
        return withExtendedLifetime(candidate) {
            state.withLock { s in
                if s.entries[session] == nil {
                    guard s.entries.count < max(0, limits.observingSessions), let candidate else { return .stopSession }
                    s.entries[session] = candidate
                }
                let e = s.entries[session]!
                e.frames.refill(t)
                e.expanded.refill(t)
                e.native.refill(t)
                s.expanded.refill(t)
                s.native.refill(t)
                guard frames <= e.frames.tokens else { return .stopSession }
                guard expandedBytes <= e.expanded.tokens, expandedBytes <= s.expanded.tokens,
                      nativeOperations <= e.native.tokens, nativeOperations <= s.native.tokens else { return .stopDirection }
                (e.frames.tokens, e.expanded.tokens, e.native.tokens) = (e.frames.tokens - frames, e.expanded.tokens - expandedBytes, e.native.tokens - nativeOperations)
                (s.expanded.tokens, s.native.tokens) = (s.expanded.tokens - expandedBytes, s.native.tokens - nativeOperations)
                return .allowed
            }
        }
    }
    func remove(session: UUID) { withExtendedLifetime(state.withLock { $0.entries.removeValue(forKey: session) }) {} }
}

enum WebSocketInflateStatus: Sendable, Equatable { case needsInput, yield, messageComplete, opaqueCompression, stopped(WebSocketDiagnostic) }

final class WebSocketInflater {
    enum InitializationError: Error { case nativeMemory, workLimit, nativeFailure }
    private final class AllocBox {
        let reservation: WebSocketReservation
        init(_ r: consuming WebSocketReservation) { reservation = r }
    }
    private final class Allocator {
        let budget: WebSocketMemoryBudget
        var blocks: [UnsafeMutableRawPointer: AllocBox] = [:]
        init(_ b: WebSocketMemoryBudget) { budget = b }
        func allocate(_ n: Int) -> UnsafeMutableRawPointer? {
            guard let res = budget.reserve(category: .native, bytes: n), let ptr = malloc(n) else { return nil }
            blocks[ptr] = AllocBox(res)
            return ptr
        }
        func release(_ ptr: UnsafeMutableRawPointer, _ n: Int) {
            let box = blocks.removeValue(forKey: ptr)
            precondition(box != nil && box!.reservation.bytes == n)
            free(ptr)
            withExtendedLifetime(box) {}
        }
    }
    private let parameters: WebSocketCompressionParameters, budget: WebSocketMemoryBudget, limiter: WebSocketWorkLimiter, sessionID: UUID, allocator: Allocator
    private var native: OpaquePointer?, terminal: WebSocketInflateStatus?
    private var recovery = false, finishing = false, feeding = false, tailOffset = 0, messageExpanded = 0
    private static let tail = Data([0, 0, 255, 255])
    init(parameters: WebSocketCompressionParameters, budget: WebSocketMemoryBudget, limiter: WebSocketWorkLimiter, sessionID: UUID) throws {
        (self.parameters, self.budget, self.limiter, self.sessionID, self.allocator) = (parameters, budget, limiter, sessionID, Allocator(budget))
        guard (8...15).contains(parameters.windowBits) else {
            terminal = .opaqueCompression
            return
        }
        guard limiter.admit(session: sessionID, frames: 0, expandedBytes: 0, nativeOperations: 1) == .allowed else { throw InitializationError.workLimit }
        var result: Int32 = Z_OK
        native = pwws_create(
            Int32(parameters.windowBits), Unmanaged.passUnretained(allocator).toOpaque(),
            { ctx, count in ctx.flatMap { count >= 0 ? Unmanaged<Allocator>.fromOpaque($0).takeUnretainedValue().allocate(count) : nil } },
            { ctx, ptr, count in if let ctx, let ptr { Unmanaged<Allocator>.fromOpaque(ctx).takeUnretainedValue().release(ptr, count) } }, &result)
        if native == nil {
            if result == Z_MEM_ERROR { throw InitializationError.nativeMemory }
            if result == Z_STREAM_ERROR || result == Z_VERSION_ERROR { terminal = .opaqueCompression } else { throw InitializationError.nativeFailure }
        }
    }
    func feed(_ input: Data, final: Bool, scratch: UnsafeMutableRawBufferPointer?, emit: (Data) -> Void) -> (consumed: Int, produced: Int, status: WebSocketInflateStatus) {
        var consumed = 0, produced = 0, ops = 0, inWork = 0
        func res(_ s: WebSocketInflateStatus) -> (Int, Int, WebSocketInflateStatus) { (consumed, produced, s) }
        func charge(_ n: Int) -> Bool { limiter.admit(session: sessionID, frames: 0, expandedBytes: 0, nativeOperations: n) == .allowed }
        if let terminal { return res(terminal) }
        guard !feeding else { return res(stop("inflateReentered")) }
        feeding = true
        defer { feeding = false }
        let limits = limiter.limits
        guard limits.quantumBytes > 0, limits.quantumNativeOperations > 0, limits.messageExpandedBytes >= 0 else { return res(stop("invalidInflateLimits")) }
        guard !finishing || input.isEmpty else { return res(stop("inflateInputAfterFinal")) }
        while true {
            if let terminal { return res(terminal) }
            guard let native else { return res(stop("inflateClosed")) }
            if recovery {
                guard limits.quantumNativeOperations >= 4 else { return res(stop("invalidRecoveryQuantum")) }
                guard ops <= limits.quantumNativeOperations - 4 else { return res(.yield) }
                guard charge(4) else { return res(stop("inflateWorkLimit")) }
                ops += 4
                guard let base = scratch?.baseAddress else { return res(stop("inflateClosed")) }
                var count = 0
                let ptr = base.assumingMemoryBound(to: UInt8.self)
                guard pwws_get_dictionary(native, ptr, scratch!.count, &count) == Z_OK, pwws_reset(native) == Z_OK,
                      pwws_set_dictionary(native, ptr, count) == Z_OK else { return res(stop("inflateRecoveryFailed")) }
                recovery = false
            }
            if consumed == input.count, final, !finishing { (finishing, tailOffset) = (true, 0) }
            if finishing && tailOffset == Self.tail.count {
                guard pwws_at_block_boundary(native) != 0 else { return res(stop("inflateIncompleteFinal")) }
                if parameters.noContextTakeover {
                    guard ops < limits.quantumNativeOperations else { return res(.yield) }
                    guard charge(1) else { return res(stop("inflateWorkLimit")) }
                    ops += 1
                    guard pwws_reset(native) == Z_OK else { return res(stop("inflateResetFailed")) }
                }
                (finishing, tailOffset, messageExpanded) = (false, 0, 0)
                return res(.messageComplete)
            }
            guard inWork < limits.quantumBytes, produced < limits.quantumBytes, ops < limits.quantumNativeOperations else { return res(.yield) }
            let src = finishing ? Self.tail : input, off = finishing ? tailOffset : consumed
            let count = min(src.count - off, limits.quantumBytes - inWork)
            let cap = min(32_768, limits.quantumBytes - produced, messageExpanded < limits.messageExpandedBytes ? limits.messageExpandedBytes - messageExpanded : 1)
            guard let reservation = budget.reserve(category: .working, bytes: cap), let ptr = malloc(cap) else { return res(stop("inflateWorkingMemory")) }
            var output = Data(bytesNoCopy: ptr, count: cap, deallocator: .free), read = 0, written = 0
            guard charge(1) else { return res(stop("inflateWorkLimit")) }
            ops += 1
            let status = src.withUnsafeBytes { s in
                output.withUnsafeMutableBytes { d in
                    pwws_inflate(native, s.baseAddress?.advanced(by: off).assumingMemoryBound(to: UInt8.self), count, &read,
                                 d.baseAddress!.assumingMemoryBound(to: UInt8.self), cap, &written)
                }
            }
            inWork += read
            if finishing { tailOffset += read } else { consumed += read }
            produced += written
            guard written <= limits.messageExpandedBytes - messageExpanded else { return res(stop("inflateExpandedLimit")) }
            guard limiter.admit(session: sessionID, frames: 0, expandedBytes: written, nativeOperations: 0) == .allowed else { return res(stop("inflateWorkLimit")) }
            messageExpanded += written
            guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR else {
                return res(stop(status == Z_MEM_ERROR ? "inflateNativeMemory" : "inflateInvalidData"))
            }
            output.count = written
            if written > 0 { emit(output) }
            withExtendedLifetime(reservation) {}
            if let terminal { return res(terminal) }
            if status == Z_STREAM_END {
                recovery = true
                continue
            }
            if read == 0 && written == 0 { return finishing ? res(stop("inflateIncompleteFinal")) : res(.needsInput) }
        }
    }
    private func destroyNative() {
        if let native {
            pwws_destroy(native)
            self.native = nil
        }
    }
    @discardableResult private func stop(_ code: String) -> WebSocketInflateStatus {
        let s = WebSocketInflateStatus.stopped(WebSocketDiagnostic(code: code))
        terminal = s
        destroyNative()
        return s
    }
    func close() {
        if terminal == nil { terminal = .stopped(WebSocketDiagnostic(code: "inflateClosed")) }
        destroyNative()
    }
    deinit { destroyNative() }
}

final class WebSocketRecordingController: Sendable {
    private struct Weak: @unchecked Sendable { weak var value: ObservationHandle? }
    private let state = OSAllocatedUnfairLock(initialState: (revision: UInt64(0), handles: [UUID: Weak]()))
    private let store: FlowStore
    init(store: FlowStore) { self.store = store }
    func setEnabled(_ enabled: Bool, revision: UInt64) {
        guard state.withLock({ s -> Bool in
            guard revision > s.revision else { return false }
            s.revision = revision
            return true
        }) else { return }
        store.setWebSocketRecording(enabled: enabled, revision: revision)
        let handles = state.withLock { Array($0.handles.values) }, epoch = store.webSocketRecordingState().epoch
        handles.forEach { $0.value?.recordingChanged(epoch: epoch) }
    }
    func register(_ handle: ObservationHandle) {
        state.withLock { $0.handles[handle.token.sessionID] = Weak(value: handle) }
        handle.recordingChanged(epoch: store.webSocketRecordingState().epoch)
    }
    func unregister(_ token: WebSocketSessionToken) { _ = state.withLock { $0.handles.removeValue(forKey: token.sessionID) } }
}

final class ObservationHandle: Sendable {
    final class Chunk: Sendable {
        let bytes: Data, payload: WebSocketReservation, metadata: WebSocketReservation
        let stamp: WebSocketCaptureStamp, direction: WebSocketDirection, observedAt: Date, monotonic: UInt64
        init(bytes: Data, payload: consuming WebSocketReservation, metadata: consuming WebSocketReservation,
             stamp: WebSocketCaptureStamp, direction: WebSocketDirection, observedAt: Date, monotonic: UInt64) {
            (self.bytes, self.stamp, self.direction, self.observedAt, self.monotonic) = (bytes, stamp, direction, observedAt, monotonic)
            self.payload = payload
            self.metadata = metadata
        }
    }
    enum Input: Sendable { case chunk(Chunk), eof(WebSocketTransportEnd), recordingChanged }
    private struct State: Sendable {
        var active: Bool, cancelled = false, bytes = 0, clientEnded = false, serverEnded = false, pendingEnds: [WebSocketTransportEnd] = []
    }
    let token: WebSocketSessionToken, stream: AsyncStream<Input>?
    private let continuation: AsyncStream<Input>.Continuation?, store: FlowStore, limit: Int
    private let state: OSAllocatedUnfairLock<State>, charge: WebSocketReservation, envelope: WebSocketReservation?
    private let clock: WebSocketObservationClock, opaque: Bool
    init(token: WebSocketSessionToken, store: FlowStore, observed: Bool, charge: consuming WebSocketReservation,
         envelope: consuming WebSocketReservation?, clock: WebSocketObservationClock, opaque: Bool) {
        (self.token, self.store, self.clock, self.opaque, self.limit) = (token, store, clock, opaque, max(0, store.webSocketLimits.sessionMailboxBytes))
        self.charge = charge
        self.envelope = envelope
        self.state = .init(initialState: State(active: observed))
        if observed {
            let (s, c) = AsyncStream<Input>.makeStream(bufferingPolicy: .unbounded)
            (stream, continuation) = (s, c)
        } else { (stream, continuation) = (nil, nil) }
    }
    var isCancelled: Bool { state.withLock { $0.cancelled } }
    func offer(_ buffer: ByteBuffer, direction: WebSocketDirection) {
        let count = buffer.readableBytes
        guard count > 0 else { return }
        let d: (ended: Bool, queueable: Bool, overflow: Bool) = state.withLock { s in
            if direction == .clientToServer ? s.clientEnded : s.serverEnded { return (true, false, false) }
            guard s.active, !s.cancelled else { return (false, false, false) }
            guard UInt32(exactly: count) != nil, count <= limit - s.bytes else {
                s.cancelled = true
                return (false, false, true)
            }
            s.bytes += count
            return (false, true, false)
        }
        guard !d.ended else { return }
        store.recordWebSocketState(.observedBytes(direction: direction, wire: UInt64(count), application: 0, lowerBound: opaque || !d.queueable), token: token)
        if d.overflow { return cancel() }
        guard d.queueable else { return }
        guard let meta = store.webSocketBudget.reserve(category: .metadata, bytes: 512),
              let payload = store.webSocketBudget.reserve(category: .mailbox, bytes: count),
              let stamp = store.webSocketCaptureStamp(token: token) else {
            state.withLock { $0.bytes -= count }
            return cancel()
        }
        let chunk = Chunk(bytes: Data(buffer.readableBytesView), payload: payload, metadata: meta,
                          stamp: stamp, direction: direction, observedAt: clock.wallNow(), monotonic: clock.monotonicNow())
        if case .terminated = continuation?.yield(.chunk(chunk)) { state.withLock { $0.bytes -= count } }
    }
    func finishChunk(bytes: Int) { state.withLock { $0.bytes = max(0, $0.bytes - bytes) } }
    func markEndDelivered(_ direction: WebSocketDirection) { state.withLock { $0.pendingEnds.removeAll { $0.direction == direction } } }
    func recordingChanged(epoch: UInt64) { _ = continuation?.yield(.recordingChanged) }
    func transportEnded(direction: WebSocketDirection) {
        let end = WebSocketTransportEnd(direction: direction, at: clock.wallNow(), monotonic: clock.monotonicNow())
        let mode: (recorded: Bool, active: Bool) = state.withLock { s in
            if direction == .clientToServer {
                guard !s.clientEnded else { return (false, false) }
                s.clientEnded = true
            } else {
                guard !s.serverEnded else { return (false, false) }
                s.serverEnded = true
            }
            if s.active { s.pendingEnds.append(end) }
            return (true, s.active)
        }
        guard mode.recorded else { return }
        if mode.active { continuation?.yield(.eof(end)) } else { store.endWebSocket(token: token, transport: end) }
    }
    func cancel() {
        let markLower = state.withLock { s -> Bool in
            s.cancelled = true
            return !(s.clientEnded && s.serverEnded && s.pendingEnds.isEmpty)
        }
        continuation?.finish()
        guard markLower else { return }
        for dir in [WebSocketDirection.clientToServer, .serverToClient] {
            store.recordWebSocketState(.observedBytes(direction: dir, wire: 0, application: 0, lowerBound: true), token: token)
        }
    }
    func relayFailed() {
        for dir in [WebSocketDirection.clientToServer, .serverToClient] {
            store.recordWebSocketState(.capture(direction: dir, state: .contentStoppedUntilReconnect,
                                                diagnostic: dir == .clientToServer ? WebSocketDiagnostic(code: "relayNotAttached") : nil), token: token)
            transportEnded(direction: dir)
        }
        cancel()
    }
    func joined() {
        let remaining = state.withLock { s -> [WebSocketTransportEnd] in
            s.active = false
            defer { s.pendingEnds.removeAll() }
            return s.pendingEnds
        }
        continuation?.finish()
        remaining.forEach { store.endWebSocket(token: token, transport: $0) }
    }
}

actor WebSocketObservation {
    private final class Message {
        var metadata: WebSocketEventMetadata
        let stamp: WebSocketCaptureStamp
        var capturing: Bool, isData: Bool, final = false, compressed = false
        var application: WebSocketPayloadAccumulator?, wire: WebSocketPayloadAccumulator?
        var utf8 = WebSocketUTF8Validator(), closeUTF8 = WebSocketUTF8Validator(), closeCount = 0, code: UInt16 = 0
        var charge: WebSocketReservation?
        init(metadata: WebSocketEventMetadata, stamp: WebSocketCaptureStamp, capturing: Bool, isData: Bool, charge: consuming WebSocketReservation?) {
            (self.metadata, self.stamp, self.capturing, self.isData) = (metadata, stamp, capturing, isData)
            self.charge = charge
        }
    }
    private final class Direction {
        let value: WebSocketDirection
        var header: [UInt8] = [], mask: [UInt8] = []
        var firstByte: UInt8 = 0, firstStamp: WebSocketCaptureStamp?, firstOrder: WebSocketOrder?, firstAt = Date()
        var firstMono: UInt64 = 0, remaining: UInt64 = 0, messageBytes: UInt64 = 0
        var inPayload = false, activeMessage = false, messageCompressed = false, stopped = false, ended = false
        var maskOffset = 0, messageFrames = 0
        var inflater: WebSocketInflater?, data: Message?, current: Message?
        init(_ value: WebSocketDirection) { self.value = value }
        func resetFrame() {
            header.removeAll(keepingCapacity: true)
            mask.removeAll(keepingCapacity: true)
            firstStamp = nil
        }
        func closeState() {
            stopped = true
            resetFrame()
            (remaining, inPayload, activeMessage, current, data) = (0, false, false, nil, nil)
            inflater?.close()
            inflater = nil
        }
        var uniqueMessages: [Message] {
            if let data, let current, data === current { return [data] }
            return [data, current].compactMap { $0 }
        }
    }
    private final class Scratch {
        let ptr: UnsafeMutableRawPointer, reservation: WebSocketReservation
        init?(reservation: consuming WebSocketReservation) {
            guard reservation.category == .working, reservation.bytes == 32_768, let ptr = malloc(32_768) else { return nil }
            self.ptr = ptr
            self.reservation = reservation
        }
        var buffer: UnsafeMutableRawBufferPointer { UnsafeMutableRawBufferPointer(start: ptr, count: 32_768) }
        deinit { free(ptr) }
    }
    private let token: WebSocketSessionToken, store: FlowStore, mode: WebSocketObservationMode, handle: ObservationHandle
    private let limiter: WebSocketWorkLimiter, limits: WebSocketLimits
    private var scratch: Scratch?, nextID: UInt64 = 0
    private let client = Direction(.clientToServer), server = Direction(.serverToClient)
    private func side(_ d: WebSocketDirection) -> Direction { d == .clientToServer ? client : server }
    init(token: WebSocketSessionToken, store: FlowStore, assessment: WebSocketHandshakeAssessment, handle: ObservationHandle, limiter: WebSocketWorkLimiter) {
        (self.token, self.store, self.mode, self.handle, self.limiter) = (token, store, assessment.mode, handle, limiter)
        var l = store.webSocketLimits
        (l.quantumBytes, l.quantumFrames) = (min(l.quantumBytes, 32_768), min(l.quantumFrames, 64))
        limits = l
    }
    func drain() async {
        if let res = store.takeWebSocketScratchReservation(token: token) { scratch = Scratch(reservation: res) }
        if scratch == nil { handle.cancel() }
        if case .messages(let compression?) = mode, scratch != nil {
            for dir in [client, server] {
                do { dir.inflater = try WebSocketInflater(parameters: compression.parameters(for: dir.value), budget: store.webSocketBudget, limiter: limiter, sessionID: token.sessionID) }
                catch { stop(dir, code: "inflateInitialization") }
            }
        }
        if let stream = handle.stream {
            for await input in stream {
                refreshEpoch()
                if handle.isCancelled || store.webSocketSummary(token: token) == nil { break }
                switch input {
                case .chunk(let chunk):
                    await process(chunk)
                    handle.finishChunk(bytes: chunk.bytes.count)
                case .eof(let end): transportEnded(end)
                case .recordingChanged: break
                }
                if handle.isCancelled || (client.ended && server.ended) { break }
            }
        }
        if !client.ended { stop(client, code: "observationStopped") }
        if !server.ended { stop(server, code: "observationStopped") }
        handle.cancel()
        scratch = nil
    }
    private func process(_ chunk: ObservationHandle.Chunk) async {
        let dir = side(chunk.direction)
        guard !dir.stopped, !handle.isCancelled else { return }
        guard limits.quantumBytes > 0, limits.quantumFrames > 0 else { return stop(dir, code: "invalidParserQuantum") }
        let bytes = chunk.bytes
        var cursor = 0
        while cursor < bytes.count && !dir.stopped && !handle.isCancelled {
            refreshEpoch()
            guard let payloadCharge = store.webSocketBudget.reserve(category: .working, bytes: 65_536),
                  let eventCharge = store.webSocketBudget.reserve(category: .metadata, bytes: 132_096) else { return stop(dir, code: "observationWorkingMemory") }
            var consumed = 0, frames = 0
            let byteBudget = min(bytes.count - cursor, limits.quantumBytes)
            while !dir.stopped && !handle.isCancelled && consumed < byteBudget && frames < limits.quantumFrames {
                if dir.inPayload {
                    let count = Int(min(dir.remaining, UInt64(min(32_768, byteBudget - consumed))))
                    let start = bytes.index(bytes.startIndex, offsetBy: cursor + consumed)
                    var part = Data(bytes[start..<bytes.index(start, offsetBy: count)])
                    if !dir.mask.isEmpty {
                        for idx in part.indices {
                            part[idx] ^= dir.mask[dir.maskOffset]
                            dir.maskOffset = (dir.maskOffset + 1) & 3
                        }
                    }
                    (consumed, dir.remaining) = (consumed + count, dir.remaining - UInt64(count))
                    await handlePayload(part, dir: dir, at: chunk.observedAt, mono: chunk.monotonic)
                    guard !dir.stopped && !handle.isCancelled else { break }
                    if dir.remaining == 0 {
                        (dir.inPayload, frames) = (false, frames + 1)
                        await handleFrameEnd(dir: dir, at: chunk.observedAt, mono: chunk.monotonic)
                        dir.resetFrame()
                    }
                    continue
                }
                let byte = bytes[bytes.index(bytes.startIndex, offsetBy: cursor + consumed)]
                if dir.header.isEmpty {
                    guard let offset = UInt32(exactly: cursor + consumed) else {
                        failParse(dir, code: "orderOffsetOverflow")
                        break
                    }
                    (dir.firstByte, dir.firstStamp, dir.firstOrder, dir.firstAt, dir.firstMono) = (
                        byte, chunk.stamp, WebSocketOrder(ingressSequence: chunk.stamp.ingressSequence, offset: offset), chunk.observedAt, chunk.monotonic)
                    dir.header.append(byte)
                    consumed += 1
                    handleHeaderStart(dir: dir, at: chunk.observedAt, mono: chunk.monotonic)
                    continue
                }
                dir.header.append(byte)
                consumed += 1
                guard dir.header.count >= 2 else { continue }
                let lenCode = dir.header[1] & 0x7F, ext = lenCode == 126 ? 2 : (lenCode == 127 ? 8 : 0), masked = dir.header[1] & 0x80 != 0
                guard dir.header.count == 2 + ext + (masked ? 4 : 0) else { continue }
                guard validateAndStartFrame(dir: dir, extended: ext, masked: masked, at: chunk.observedAt, mono: chunk.monotonic) else { break }
                if dir.remaining == 0 {
                    frames += 1
                    await handleFrameEnd(dir: dir, at: chunk.observedAt, mono: chunk.monotonic)
                    dir.resetFrame()
                } else { dir.inPayload = true }
            }
            if consumed > 0, let msg = dir.current { (msg.metadata.lastObservedAt, msg.metadata.monotonicEnd) = (chunk.observedAt, chunk.monotonic) }
            payloadCharge.release()
            eventCharge.release()
            cursor += consumed
            if dir.stopped || consumed == 0 { break }
            await Task.yield()
        }
    }
    private func handleHeaderStart(dir: Direction, at: Date, mono: UInt64) {
        let opcode = dir.firstByte & 15
        if mode != .opaqueFrames && opcode == 0, let active = dir.data {
            dir.current = active
            (active.metadata.lastObservedAt, active.metadata.monotonicEnd) = (at, mono)
            return
        }
        guard let stamp = dir.firstStamp, let order = dir.firstOrder else { return }
        guard nextID < .max else { return stop(dir, code: "eventIDExhausted") }
        nextID += 1
        let kind: WebSocketEventKind = mode == .opaqueFrames ? .opaqueFrame : ([1: .text, 2: .binary, 8: .close, 9: .ping, 10: .pong][Int(opcode)] ?? .diagnostic)
        var metadata = WebSocketEventMetadata(id: nextID, order: order, direction: dir.value, kind: kind)
        (metadata.opcode, metadata.firstObservedAt, metadata.lastObservedAt, metadata.monotonicStart, metadata.monotonicEnd) = (
            opcode, dir.firstAt, dir.firstAt, dir.firstMono, dir.firstMono)
        if mode == .opaqueFrames { (metadata.integrity, metadata.lowerBound) = (.opaque, true) }
        let rec = store.webSocketRecordingState()
        let capState = store.webSocketSummary(token: token).map { dir.value == .clientToServer ? $0.clientToServer.capture : $0.serverToClient.capture }
        var capturing = stamp.enabled && rec.enabled && rec.epoch == stamp.epoch && capState != .opaquePausedUntilReconnect
        let descLimit = max(0, min(64, store.webSocketLimits.fragmentDescriptors))
        guard let charge = store.webSocketBudget.reserve(category: .metadata, bytes: 1152 + (capturing ? 64 * descLimit : 0)) else { return stop(dir, code: "eventMetadataLimit") }
        if capturing {
            let result = store.publishWebSocket(.init(metadata: metadata, stamp: stamp), token: token, captureEpoch: stamp.epoch)
            capturing = result == .accepted
            if result == .captureBudgetExhausted { return stop(dir, code: "eventAdmissionLimit") }
        } else { store.recordWebSocketState(.droppedEvents(direction: dir.value, count: 1), token: token) }
        dir.current = Message(metadata: metadata, stamp: stamp, capturing: capturing, isData: mode != .opaqueFrames && (opcode == 1 || opcode == 2), charge: charge)
    }
    private func validateAndStartFrame(dir: Direction, extended: Int, masked: Bool, at: Date, mono: UInt64) -> Bool {
        guard masked == (dir.value == .clientToServer) else { return failParse(dir, code: "invalidMask") }
        var length = UInt64(dir.header[1] & 0x7F)
        if extended > 0 {
            if extended == 8 && dir.header[2] & 0x80 != 0 { return failParse(dir, code: "invalidLengthHighBit") }
            length = dir.header[2..<(2 + extended)].reduce(0) { ($0 << 8) | UInt64($1) }
            if (extended == 2 && length < 126) || (extended == 8 && length < 65_536) { return failParse(dir, code: "nonMinimalLength") }
        }
        let opcode = dir.header[0] & 0x0F, fin = dir.header[0] & 0x80 != 0, rsv = (dir.header[0] >> 4) & 7
        let wireLimit = UInt64(max(0, limits.messageWireBytes))
        var messageStart = false, messageEnd = false, compressed = false
        guard length <= wireLimit else { return failParse(dir, code: "messageWireLimit") }
        if case .messages(let compression) = mode {
            guard [UInt8(0), 1, 2, 8, 9, 10].contains(opcode) else { return failParse(dir, code: "invalidOpcode") }
            guard rsv & 3 == 0, rsv & 4 == 0 || (compression != nil && (opcode == 1 || opcode == 2)) else { return failParse(dir, code: "invalidRSV") }
            if opcode >= 8 { guard fin, length <= 125 else { return failParse(dir, code: "invalidControlFrame") } }
            else {
                if opcode == 0 { guard dir.activeMessage else { return failParse(dir, code: "unexpectedContinuation") } }
                else {
                    guard !dir.activeMessage else { return failParse(dir, code: "overlappingDataMessage") }
                    (messageStart, dir.messageBytes, dir.messageFrames, dir.messageCompressed) = (true, 0, 0, rsv & 4 != 0)
                }
                guard dir.messageFrames < max(0, limits.messageFrames), length <= wireLimit - dir.messageBytes else { return failParse(dir, code: "messageLimit") }
                (dir.messageFrames, dir.messageBytes) = (dir.messageFrames + 1, dir.messageBytes + length)
                (compressed, messageEnd, dir.activeMessage) = (dir.messageCompressed, fin, !fin)
            }
        }
        switch limiter.admit(session: token.sessionID, frames: 1, expandedBytes: 0, nativeOperations: 0) {
        case .allowed: break
        case .stopSession:
            handle.cancel()
            return false
        case .stopDirection:
            stop(dir, code: "frameWorkLimit")
            return false
        }
        guard let message = dir.current else {
            stop(dir, code: "missingFrameStart")
            return false
        }
        (message.metadata.lastObservedAt, message.metadata.monotonicEnd) = (at, mono)
        if messageStart { dir.data = message }
        message.metadata.fragmentCount += 1
        let limit = max(0, min(64, store.webSocketLimits.fragmentDescriptors))
        if message.capturing && message.metadata.fragments.count < limit {
            message.metadata.fragments.append(.init(opcode: opcode, fin: fin, rsv: rsv, masked: masked, length: length, observedAt: dir.firstAt))
        } else if message.metadata.fragmentCount > UInt64(limit) { message.metadata.descriptorTruncated = true }
        (message.metadata.compressed, message.compressed, message.final) = (compressed, compressed, mode == .opaqueFrames || opcode >= 8 || messageEnd)
        (dir.remaining, dir.mask, dir.maskOffset) = (length, masked ? Array(dir.header.suffix(4)) : [], 0)
        return true
    }
    private func handlePayload(_ bytes: Data, dir: Direction, at: Date, mono: UInt64) async {
        guard let message = dir.current else { return }
        (message.metadata.lastObservedAt, message.metadata.monotonicEnd) = (at, mono)
        message.metadata.wirePayloadBytes += UInt64(bytes.count)
        append(bytes, to: message, kind: .wirePayload, dir: dir)
        if mode == .opaqueFrames { return }
        if message.compressed { return await inflate(bytes, final: false, message: message, dir: dir) }
        if message.isData {
            guard limiter.admit(session: token.sessionID, frames: 0, expandedBytes: bytes.count, nativeOperations: 0) == .allowed else { return stop(dir, code: "expandedWorkLimit") }
            store.recordWebSocketState(.observedBytes(direction: dir.value, wire: 0, application: UInt64(bytes.count), lowerBound: false), token: token)
        }
        decoded(bytes, message: message, dir: dir)
    }
    private func handleFrameEnd(dir: Direction, at: Date, mono: UInt64) async {
        guard let message = dir.current else { return }
        (message.metadata.lastObservedAt, message.metadata.monotonicEnd) = (at, mono)
        if message.final {
            if message.compressed { await inflate(Data(), final: true, message: message, dir: dir) }
            guard !dir.stopped else { return }
            if message.metadata.kind == .text {
                message.metadata.utf8 = message.utf8.finish() ? .valid : .invalid
                if message.metadata.utf8 == .invalid { return failMessage(message, dir: dir, code: "invalidTextUTF8") }
            }
            if message.metadata.kind == .close {
                let okCode = message.closeCount == 0 || ((1000...1014).contains(message.code) && ![1004, 1005, 1006].contains(message.code)) || (3000...4999).contains(message.code)
                guard message.closeCount != 1, okCode, message.closeUTF8.finish() else { return failMessage(message, dir: dir, code: "invalidClosePayload") }
                message.metadata.closeCode = message.closeCount == 0 ? nil : message.code
                store.recordWebSocketState(.closeFrame(direction: dir.value, code: message.metadata.closeCode), token: token)
            }
            finish(message, completed: true)
            if message.isData { dir.data = nil }
        }
        dir.current = nil
    }
    @discardableResult private func failParse(_ dir: Direction, code: String) -> Bool {
        dir.uniqueMessages.forEach { $0.metadata.integrity = .invalid }
        stop(dir, code: code)
        return false
    }
    private func failMessage(_ message: Message, dir: Direction, code: String) {
        (message.metadata.integrity, message.metadata.diagnostics) = (.invalid, [.init(code: code)])
        finish(message, completed: true)
        stop(dir, code: code)
    }
    private func refreshEpoch() {
        let rec = store.webSocketRecordingState()
        for dir in [client, server] {
            for m in dir.uniqueMessages where !rec.enabled || rec.epoch != m.stamp.epoch {
                m.capturing = false
                m.application?.revoke()
                m.wire?.revoke()
                (m.application, m.wire) = (nil, nil)
            }
        }
    }
    private func append(_ bytes: Data, to message: Message, kind: WebSocketPayloadKind, dir: Direction) {
        guard message.capturing else { return }
        if (kind == .application ? message.application : message.wire) == nil {
            let acc = store.makeWebSocketAccumulator(token: token, eventID: message.metadata.id, epoch: message.stamp.epoch, kind: kind)
            if kind == .application { message.application = acc } else { message.wire = acc }
        }
        if (kind == .application ? message.application : message.wire)?.append(bytes, expectedEpoch: message.stamp.epoch) != true {
            let rec = store.webSocketRecordingState()
            if !rec.enabled || rec.epoch != message.stamp.epoch { message.capturing = false } else { stop(dir, code: "prefixWorkingLimit") }
        }
    }
    private func decoded(_ bytes: Data, message: Message, dir: Direction) {
        message.metadata.decodedBytes += UInt64(bytes.count)
        if message.isData && message.metadata.decodedBytes > UInt64(max(0, store.webSocketLimits.messageExpandedBytes)) { return stop(dir, code: "messageExpandedLimit") }
        if message.metadata.kind == .text { _ = message.utf8.feed(bytes) }
        if message.metadata.kind == .close {
            var idx = bytes.startIndex
            for b in bytes where message.closeCount < 2 { (message.code, message.closeCount, idx) = ((message.code << 8) | UInt16(b), message.closeCount + 1, idx + 1) }
            if idx < bytes.endIndex {
                _ = message.closeUTF8.feed(Data(bytes[idx...]))
                message.closeCount += bytes.endIndex - idx
            }
        }
        append(bytes, to: message, kind: .application, dir: dir)
    }
    private func inflate(_ bytes: Data, final: Bool, message: Message, dir: Direction) async {
        guard let inflater = dir.inflater else { return stop(dir, code: "inflateUnavailable") }
        var cursor = 0
        while !handle.isCancelled && !dir.stopped {
            refreshEpoch()
            guard let outputCharge = store.webSocketBudget.reserve(category: .working, bytes: 65_536) else { return stop(dir, code: "inflateOutputWorkingMemory") }
            var output = Data(count: 32_768), count = 0
            let progress = inflater.feed(Data(bytes.dropFirst(cursor)), final: final, scratch: scratch?.buffer) { part in
                precondition(part.count <= 32_768 - count)
                output.withUnsafeMutableBytes { dst in
                    part.withUnsafeBytes { dst.baseAddress!.advanced(by: count).copyMemory(from: $0.baseAddress!, byteCount: part.count) }
                }
                count += part.count
            }
            output.count = count
            refreshEpoch()
            if !handle.isCancelled && !dir.stopped { decoded(output, message: message, dir: dir) }
            outputCharge.release()
            store.recordWebSocketState(.observedBytes(direction: dir.value, wire: 0, application: UInt64(progress.produced), lowerBound: false), token: token)
            cursor += progress.consumed
            switch progress.status {
            case .yield: await Task.yield()
            case .needsInput, .messageComplete: return
            case .stopped(let diagnostic): return stop(dir, diagnostic: diagnostic)
            case .opaqueCompression: return stop(dir, code: "opaqueCompression")
            }
        }
    }
    private func finish(_ message: Message, completed: Bool) {
        guard message.capturing else {
            message.application?.revoke()
            return message.wire?.revoke() ?? ()
        }
        let dir = side(message.metadata.direction)
        if mode != .opaqueFrames && message.application == nil { append(Data(), to: message, kind: .application, dir: dir) }
        if message.wire == nil { append(Data(), to: message, kind: .wirePayload, dir: dir) }
        guard message.capturing else { return }
        message.metadata.completedAt = completed ? message.metadata.lastObservedAt : nil
        let appTrunc = message.metadata.decodedBytes > UInt64(max(0, store.webSocketLimits.decodedPrefixBytes))
        let wireTrunc = message.metadata.wirePayloadBytes > UInt64(max(0, store.webSocketLimits.wirePrefixBytes))
        if (appTrunc || wireTrunc) && message.metadata.integrity == .transportComplete { message.metadata.integrity = .captureTruncated }
        let app = message.application?.take(kind: .application, complete: completed, truncated: appTrunc)
        let wire = message.wire?.take(kind: .wirePayload, complete: completed, truncated: wireTrunc)
        let result = store.publishWebSocket(.init(metadata: message.metadata, stamp: message.stamp, application: app, wirePayload: wire), token: token, captureEpoch: message.stamp.epoch)
        (message.capturing, message.application, message.wire) = (false, nil, nil)
        if result == .captureBudgetExhausted { stop(dir, code: "eventPublishLimit") }
    }
    private func stop(_ dir: Direction, code: String) { stop(dir, diagnostic: .init(code: code)) }
    private func stop(_ dir: Direction, diagnostic: WebSocketDiagnostic) {
        guard !dir.stopped else { return }
        for m in dir.uniqueMessages {
            if m.metadata.integrity == .transportComplete || m.metadata.integrity == .captureTruncated { m.metadata.integrity = .observationStopped }
            m.metadata.captureAbandoned = true
            if m.metadata.diagnostics.isEmpty { m.metadata.diagnostics = [diagnostic] }
            finish(m, completed: false)
        }
        dir.closeState()
        store.recordWebSocketState(.capture(direction: dir.value, state: .contentStoppedUntilReconnect, diagnostic: diagnostic), token: token)
        store.recordWebSocketState(.observedBytes(direction: dir.value, wire: 0, application: 0, lowerBound: true), token: token)
        if client.stopped && server.stopped { handle.cancel() }
    }
    private func transportEnded(_ end: WebSocketTransportEnd) {
        let dir = side(end.direction)
        guard !dir.ended else { return }
        dir.ended = true
        if !dir.stopped && (!dir.header.isEmpty || dir.inPayload || dir.activeMessage) {
            for m in dir.uniqueMessages {
                (m.metadata.integrity, m.metadata.captureAbandoned) = (.incompleteTransport, true)
                finish(m, completed: false)
            }
        }
        dir.closeState()
        handle.markEndDelivered(end.direction)
        store.endWebSocket(token: token, transport: end)
    }
}

final class WebSocketCaptureCoordinator: Sendable {
    private struct Slot: Sendable { var handle: ObservationHandle? = nil, task: Task<Void, Never>? = nil, done = false }
    private struct State: Sendable {
        var accepting = true, begins = 0, slots: [UUID: Slot] = [:], waiters: [CheckedContinuation<Void, Never>] = []
        mutating func drainWaiters() -> [CheckedContinuation<Void, Never>] {
            guard begins == 0 && slots.isEmpty else { return [] }
            defer { waiters.removeAll() }
            return waiters
        }
    }
    private let store: FlowStore, clock: WebSocketObservationClock, limiter: WebSocketWorkLimiter, controller: WebSocketRecordingController?
    private let state = OSAllocatedUnfairLock(initialState: State())
    init(store: FlowStore, clock: WebSocketObservationClock = .live, controller: WebSocketRecordingController? = nil) {
        (self.store, self.clock, self.controller) = (store, clock, controller)
        var limits = store.webSocketLimits
        (limits.quantumBytes, limits.quantumNativeOperations) = (min(limits.quantumBytes, 32_768), min(limits.quantumNativeOperations, 64))
        self.limiter = WebSocketWorkLimiter(limits: limits, budget: store.webSocketBudget, now: clock.monotonicNow)
    }
    func begin(flowID: Int, request: HTTPRequestHead, response: HTTPResponseHead, eventLoop: EventLoop) -> ObservationHandle? {
        guard state.withLock({ s -> Bool in
            guard s.accepting else { return false }
            s.begins += 1
            return true
        }) else { return nil }
        defer {
            state.withLock { s in
                s.begins -= 1
                return s.drainWaiters()
            }.forEach { $0.resume() }
        }
        guard let staging = WebSocketPendingHandshake.reserve(request: request, response: response, budget: store.webSocketBudget, staging: true),
              let handleCharge = store.webSocketBudget.reserve(category: .metadata, bytes: 512) else { return nil }
        defer { _ = staging.bytes }
        guard request.headers[canonicalForm: "upgrade"].contains(where: { $0.lowercased() == "websocket" })
            || response.headers[canonicalForm: "upgrade"].contains(where: { $0.lowercased() == "websocket" }) else { return nil }
        let assessment = WebSocketHandshakeAssessment.evaluate(request: request, response: response), slotID = UUID()
        let hasSlot = state.withLock { s -> Bool in
            guard s.accepting, assessment.mode != .disabled, s.slots.count < max(0, store.webSocketLimits.observingSessions) else { return false }
            s.slots[slotID] = Slot()
            return true
        }
        var published = false
        defer { if hasSlot && !published { withExtendedLifetime(state.withLock { $0.slots.removeValue(forKey: slotID) }) {} } }
        guard let token = store.beginWebSocket(flowID: flowID, handshake: assessment.handshake, contentAllowed: hasSlot) else { return nil }
        guard hasSlot, let summary = store.webSocketSummary(token: token), summary.clientToServer.capture != .metadataOnly,
              let jobCharge = store.webSocketBudget.reserve(category: .metadata, bytes: 2048) else {
            store.releaseWebSocketObservation(token: token)
            store.recordWebSocketState(.observedBytes(direction: .clientToServer, wire: 0, application: 0, lowerBound: true), token: token)
            return ObservationHandle(token: token, store: store, observed: false, charge: handleCharge, envelope: nil, clock: clock, opaque: true)
        }
        let handle = ObservationHandle(token: token, store: store, observed: true, charge: handleCharge, envelope: jobCharge, clock: clock, opaque: assessment.mode == .opaqueFrames)
        let observer = WebSocketObservation(token: token, store: store, assessment: assessment, handle: handle, limiter: limiter)
        _ = store.registerWebSocketCancellation(token: token) { [weak handle] in handle?.cancel() }
        controller?.register(handle)
        let stateBox = state, storeRef = store, limiterRef = limiter, controllerRef = controller
        let worker = Task {
            await observer.drain()
            handle.joined()
            storeRef.releaseWebSocketObservation(token: token)
            limiterRef.remove(session: token.sessionID)
            controllerRef?.unregister(token)
            let (removed, waiters) = stateBox.withLock { s -> (Slot?, [CheckedContinuation<Void, Never>]) in
                let removed: Slot?
                if s.slots[slotID]?.task != nil { removed = s.slots.removeValue(forKey: slotID) }
                else {
                    s.slots[slotID]?.done = true
                    removed = nil
                }
                return (removed, s.drainWaiters())
            }
            withExtendedLifetime(removed) {}
            waiters.forEach { $0.resume() }
        }
        let stopping = state.withLock { s -> Bool in
            if s.slots[slotID]?.done == true { s.slots.removeValue(forKey: slotID) } else { s.slots[slotID] = Slot(handle: handle, task: worker) }
            return !s.accepting
        }
        published = true
        if stopping { handle.cancel() }
        return handle
    }
    func stopAdmission() { state.withLock { $0.accepting = false } }
    func shutdown() async {
        while true {
            let (handles, tasks, done) = state.withLock { s -> ([ObservationHandle], [Task<Void, Never>], Bool) in
                s.accepting = false
                return (s.slots.values.compactMap(\.handle), s.slots.values.compactMap(\.task), s.begins == 0 && s.slots.isEmpty)
            }
            handles.forEach { $0.cancel() }
            if done { return }
            if !tasks.isEmpty { for task in tasks { await task.value } }
            else {
                await withCheckedContinuation { cont in
                    let ready = state.withLock { s -> Bool in
                        if s.begins == 0 && s.slots.isEmpty { return true }
                        s.waiters.append(cont)
                        return false
                    }
                    if ready { cont.resume() }
                }
            }
        }
    }
}
