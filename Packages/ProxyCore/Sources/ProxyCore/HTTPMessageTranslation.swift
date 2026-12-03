import FlowStore
import Foundation
import NIOCore
import NIOHTTP1
import RulesEngine

extension HTTPHeaders {
    var estimatedBytes: Int {
        var total = 0
        for (name, value) in self {
            for v in [32, name.utf8.count, value.utf8.count] {
                let sum = total.addingReportingOverflow(v)
                guard !sum.overflow else { return Int.max }
                total = sum.partialValue
            }
        }
        return total
    }
}

enum HTTPMessageTranslation {
    static func request(
        _ head: HTTPRequestHead, target: RequestTarget, source: HTTPWireVersion,
        destination: HTTPWireVersion, endStream: Bool, bodyLength: UInt64? = nil, framingPlan: FramingPlan? = nil
    ) throws -> HTTPRequestHead {
        var result = head
        (result.version, result.uri) = (version(destination), head.method == .CONNECT ? target.authority : target.originForm)
        if let framingPlan {
            result.headers = try plannedFields(framingPlan, destination: destination)
            ensureHost(&result.headers, target: target, destination: destination)
            return result
        }
        let codings = try prepareCodings(head.headers, hasBodyLength: bodyLength != nil, source: source, destination: destination)
        if !codings.isEmpty, codings.last != "chunked" { throw HTTPTranslationError.unsupportedTransferCoding }
        result.headers = try fields(head.headers, destination: destination, preserveUpgrade: source != .http2 && destination != .http2)
        ensureHost(&result.headers, target: target, destination: destination)
        if let bodyLength {
            let declared = head.headers.contains(name: "content-length") || head.headers.contains(name: "transfer-encoding")
            result.headers.remove(name: "transfer-encoding")
            if bodyLength > 0 || declared { setLength(bodyLength, on: &result.headers, destination: destination) }
            else { result.headers.remove(name: "content-length") }
        } else if destination == .http2 { result.headers.remove(name: "transfer-encoding") }
        else if source == .http2 {
            if endStream { result.headers.replaceOrAdd(name: "Content-Length", value: "0") }
            else if destination == .http1_1 {
                result.headers.remove(name: "content-length")
                result.headers.replaceOrAdd(name: "Transfer-Encoding", value: "chunked")
            } else if !result.headers.contains(name: "content-length") { throw HTTPTranslationError.requestLengthRequired }
        } else if destination == .http1_0 {
            let positive = head.headers[canonicalForm: "content-length"].contains { (UInt64($0) ?? 0) > 0 }
            if !codings.isEmpty || (positive && !result.headers.contains(name: "content-length")) { throw HTTPTranslationError.requestLengthRequired }
            result.headers.remove(name: "transfer-encoding")
        } else if !codings.isEmpty {
            result.headers.remove(name: "content-length")
            setTransferCoding(head.headers, on: &result.headers, codings: codings)
        } else if head.headers.contains(name: "content-length"), !result.headers.contains(name: "content-length") {
            result.headers.add(name: "Transfer-Encoding", value: "chunked")
        }
        if destination == .http1_0 {
            result.headers.remove(name: "trailer")
            if head.isKeepAlive { result.headers.replaceOrAdd(name: "Connection", value: "keep-alive") }
        }
        return result
    }
    static func response(
        _ head: HTTPResponseHead, requestMethod: HTTPMethod, source: HTTPWireVersion,
        destination: HTTPWireVersion, endStream: Bool, bodyLength: UInt64? = nil, framingPlan: FramingPlan? = nil
    ) throws -> HTTPResponseHead {
        var result = head
        result.version = version(destination)
        if let framingPlan {
            result.headers = try plannedFields(framingPlan, destination: destination)
            return result
        }
        let codings = try prepareCodings(head.headers, hasBodyLength: bodyLength != nil, source: source, destination: destination)
        result.headers = try fields(head.headers, destination: destination, preserveUpgrade: head.status == .switchingProtocols && source != .http2 && destination != .http2)
        let bodyAllowed = responseBodyAllowed(requestMethod: requestMethod, status: head.status)
        if let bodyLength {
            result.headers.remove(name: "transfer-encoding")
            if !bodyAllowed { result.headers.remove(name: "trailer") }
            if (100..<200).contains(head.status.code) || head.status == .noContent { result.headers.remove(name: "content-length") }
            else { setLength(bodyLength, on: &result.headers, destination: destination) }
        } else if !bodyAllowed {
            result.headers.remove(name: "transfer-encoding")
            result.headers.remove(name: "trailer")
            if (100..<200).contains(head.status.code) || head.status == .noContent || (requestMethod != .HEAD && head.status != .notModified) { result.headers.remove(name: "content-length") }
        } else if destination == .http2 { result.headers.remove(name: "transfer-encoding") }
        else if source == .http2 && endStream { result.headers.replaceOrAdd(name: "Content-Length", value: "0") }
        else if source == .http2 && destination == .http1_1 {
            result.headers.remove(name: "content-length")
            result.headers.replaceOrAdd(name: "Transfer-Encoding", value: "chunked")
        } else if destination == .http1_0 { result.headers.remove(name: "transfer-encoding") }
        else if !codings.isEmpty {
            result.headers.remove(name: "content-length")
            setTransferCoding(head.headers, on: &result.headers, codings: codings)
        } else if !result.headers.contains(name: "content-length") { result.headers.add(name: "Transfer-Encoding", value: "chunked") }
        if destination != .http2 {
            if destination == .http1_0 { result.headers.remove(name: "trailer") }
            let closeDelimited = bodyAllowed && !result.headers.contains(name: "content-length") && (destination == .http1_0 || (!codings.isEmpty && codings.last != "chunked"))
            if head.status != .switchingProtocols {
                if closeDelimited || !responseIsPersistent(head, requestMethod: requestMethod) { result.headers.replaceOrAdd(name: "Connection", value: "close") }
                else if destination == .http1_0 { result.headers.replaceOrAdd(name: "Connection", value: "keep-alive") }
            }
        }
        return result
    }
    private static func prepareCodings(_ headers: HTTPHeaders, hasBodyLength: Bool, source: HTTPWireVersion, destination: HTTPWireVersion) throws -> [String] {
        if hasBodyLength {
            try validate(headers)
            return []
        }
        return try checkedCodings(headers, source: source, destination: destination)
    }
    static func framingBaseFields(_ headers: HTTPHeaders, destination: HTTPWireVersion) throws -> HTTPHeaders { try fields(headers, destination: destination, preserveUpgrade: false) }
    static func trailers(_ fields: HTTPHeaders, destination: HTTPWireVersion, bodyAllowed: Bool) throws -> HTTPHeaders? {
        try validate(fields)
        guard destination != .http1_0, bodyAllowed else { return nil }
        var result = try self.fields(fields, destination: destination, preserveUpgrade: false)
        for name in ["content-length", "transfer-encoding", "host", "trailer", "te"] { result.remove(name: name) }
        return result.isEmpty ? nil : result
    }
    static func responseBodyAllowed(requestMethod: HTTPMethod, status: HTTPResponseStatus) -> Bool {
        requestMethod != .HEAD && !(100..<200).contains(status.code) && status != .noContent && status != .notModified
    }
    static func responseIsPersistent(_ head: HTTPResponseHead, requestMethod: HTTPMethod) -> Bool {
        if head.version == .http2 { return true }
        if responseBodyAllowed(requestMethod: requestMethod, status: head.status) { return head.isKeepAlive }
        return HTTPResponseHead(version: head.version, status: head.status, headers: HTTPHeaders(head.headers.map { ($0.name, $0.value) })).isKeepAlive
    }
    static func requestEncoder() -> HTTPRequestEncoder {
        var c = HTTPRequestEncoder.Configuration()
        c.automaticallySetFramingHeaders = false
        return HTTPRequestEncoder(configuration: c)
    }
    static func responseEncoder() -> HTTPResponseEncoder {
        var c = HTTPResponseEncoder.Configuration()
        c.automaticallySetFramingHeaders = false
        return HTTPResponseEncoder(configuration: c)
    }
    static func transferCodings(_ headers: HTTPHeaders) throws -> [String] {
        var result: [String] = []
        for value in headers["transfer-encoding"] {
            for item in try codingValues(value) {
                let coding = item.trimmingCharacters(in: .whitespaces)
                let token = coding.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)[0].trimmingCharacters(in: .whitespaces).lowercased()
                guard !token.isEmpty, token.utf8.allSatisfy(WebSocketExtensionParser.isTokenByte), token != "chunked" || coding.lowercased() == "chunked" else { throw HTTPTranslationError.unsupportedTransferCoding }
                result.append(token)
            }
        }
        if let chunk = result.firstIndex(of: "chunked"), chunk != result.count - 1 { throw HTTPTranslationError.unsupportedTransferCoding }
        return result
    }
    static func validate(_ headers: HTTPHeaders) throws {
        for (name, value) in headers {
            guard !name.isEmpty, name.utf8.allSatisfy(WebSocketExtensionParser.isTokenByte), value.utf8.allSatisfy({ $0 == 9 || ($0 >= 32 && $0 != 127) }) else { throw HTTPTranslationError.invalidHeader }
        }
    }
    static func checkedCodings(_ headers: HTTPHeaders, source: HTTPWireVersion, destination: HTTPWireVersion) throws -> [String] {
        try validate(headers)
        let lengths = headers["content-length"].flatMap { $0.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) } }
        for length in lengths {
            guard !length.isEmpty, length.utf8.allSatisfy({ (48...57).contains($0) }), UInt64(length) != nil, length == lengths.first else { throw HTTPTranslationError.invalidContentLength }
        }
        let codings = try transferCodings(headers)
        if !codings.isEmpty && !lengths.isEmpty { throw HTTPTranslationError.invalidFraming }
        if source == .http2 && !codings.isEmpty { throw HTTPTranslationError.unsupportedTransferCoding }
        if destination != .http1_1 && codings.contains(where: { $0 != "chunked" }) { throw HTTPTranslationError.unsupportedTransferCoding }
        return codings
    }
    private static func ensureHost(_ headers: inout HTTPHeaders, target: RequestTarget, destination: HTTPWireVersion) {
        if !headers.contains(name: "host") { headers.add(name: destination == .http2 ? "host" : "Host", value: target.hostHeader) }
    }
    private static func plannedFields(_ plan: FramingPlan, destination: HTTPWireVersion) throws -> HTTPHeaders {
        let original = HTTPHeaders(fields: plan.head.headers)
        var result = try fields(original, destination: destination, preserveUpgrade: false)
        if destination == .http1_1 { for value in original["transfer-encoding"] { result.add(name: "Transfer-Encoding", value: value) } }
        if destination != .http2, plan.closeDelimited || original[canonicalForm: "connection"].contains("close") { result.replaceOrAdd(name: "Connection", value: "close") }
        return result
    }
    private static func codingValues(_ value: String) throws -> [String] {
        var items: [String] = [], item = "", quoted = false, escaped = false
        for ch in value {
            if escaped {
                item.append(ch)
                escaped = false
            } else if quoted && ch == "\\" {
                item.append(ch)
                escaped = true
            } else {
                if ch == "\"" { quoted.toggle() }
                if ch == "," && !quoted {
                    items.append(item)
                    item = ""
                } else { item.append(ch) }
            }
        }
        guard !quoted && !escaped else { throw HTTPTranslationError.unsupportedTransferCoding }
        items.append(item)
        return items
    }
    private static func fields(_ headers: HTTPHeaders, destination: HTTPWireVersion, preserveUpgrade: Bool) throws -> HTTPHeaders {
        try validate(headers)
        let nominated = Set(headers[canonicalForm: "connection"].map { $0.lowercased() })
        guard nominated.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy(WebSocketExtensionParser.isTokenByte) }) else { throw HTTPTranslationError.invalidHeader }
        let upgrade = preserveUpgrade && nominated.contains("upgrade") && headers.contains(name: "upgrade")
        let blocked: Set<String> = ["connection", "proxy-connection", "keep-alive", "transfer-encoding", "upgrade"], cookies = headers["cookie"]
        var result = HTTPHeaders(), wroteCookie = false
        for (name, value) in headers {
            let lower = name.lowercased()
            if blocked.contains(lower) || nominated.contains(lower) { continue }
            if lower == "te" {
                if destination == .http2 {
                    guard value.trimmingCharacters(in: .whitespaces).lowercased() == "trailers" else { throw HTTPTranslationError.invalidHeader }
                    result.add(name: "te", value: "trailers")
                }
                continue
            }
            if lower == "cookie" && destination != .http2 {
                if !wroteCookie {
                    result.add(name: name, value: cookies.joined(separator: "; "))
                    wroteCookie = true
                }
            } else { result.add(name: destination == .http2 ? lower : name, value: value) }
        }
        if upgrade {
            for value in headers["upgrade"] { result.add(name: "Upgrade", value: value) }
            result.add(name: "Connection", value: "Upgrade")
        }
        return result
    }
    private static func setLength(_ length: UInt64, on headers: inout HTTPHeaders, destination: HTTPWireVersion) {
        headers.remove(name: "content-length")
        headers.add(name: destination == .http2 ? "content-length" : "Content-Length", value: String(length))
    }
    private static func setTransferCoding(_ original: HTTPHeaders, on headers: inout HTTPHeaders, codings: [String]) {
        if codings == ["chunked"] { headers.add(name: "Transfer-Encoding", value: "chunked") }
        else { for value in original["transfer-encoding"] { headers.add(name: "Transfer-Encoding", value: value) } }
    }
    private static func version(_ wire: HTTPWireVersion) -> HTTPVersion {
        switch wire {
        case .http1_0: .http1_0
        case .http1_1: .http1_1
        case .http2: .init(major: 2, minor: 0)
        }
    }
}

protocol HTTP1FramingHead: Equatable {
    var version: HTTPVersion { get }
    var headers: HTTPHeaders { get }
    var isInterim: Bool { get }
}
extension HTTPRequestHead: HTTP1FramingHead { var isInterim: Bool { false } }
extension HTTPResponseHead: HTTP1FramingHead { var isInterim: Bool { (100..<200).contains(status.code) && status != .switchingProtocols } }

final class HTTP1TransferCodingFramer<Head: HTTP1FramingHead>: ChannelOutboundHandler, RemovableChannelHandler {
    typealias OutboundIn = HTTPPart<Head, IOData>
    typealias OutboundOut = OutboundIn
    private enum State { case idle, ordinary, compound, failed }
    private var state = State.idle
    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        do {
            switch unwrapOutboundIn(data) {
            case .head(let head):
                guard state == .idle, head.version.major == 1 else { throw HTTPTranslationError.invalidFraming }
                try HTTPMessageTranslation.validate(head.headers)
                let codings = try HTTPMessageTranslation.transferCodings(head.headers)
                state = head.isInterim ? .idle : (codings.count > 1 && codings.last == "chunked" ? .compound : .ordinary)
                context.write(data, promise: promise)
            case .body(let body):
                guard state == .ordinary || state == .compound else { throw HTTPTranslationError.invalidFraming }
                if state == .compound, body.readableBytes > 0 {
                    write([.body(.byteBuffer(ByteBuffer(string: String(body.readableBytes, radix: 16) + "\r\n"))), .body(body), .body(.byteBuffer(ByteBuffer(string: "\r\n")))], context: context, promise: promise)
                } else { context.write(data, promise: promise) }
            case .end(let fields):
                guard state == .ordinary || state == .compound else { throw HTTPTranslationError.invalidFraming }
                let trailers = try fields.flatMap { try HTTPMessageTranslation.trailers($0, destination: .http1_1, bodyAllowed: true) }, compound = state == .compound
                state = .idle
                if compound {
                    var buffer = ByteBuffer(string: "0\r\n")
                    if let trailers { for (name, value) in trailers { buffer.writeString(name + ": " + value + "\r\n") } }
                    buffer.writeString("\r\n")
                    write([.body(.byteBuffer(buffer)), .end(nil)], context: context, promise: promise)
                } else { context.write(wrapOutboundOut(.end(trailers)), promise: promise) }
            }
        } catch {
            state = .failed
            if let promise { promise.fail(error) } else { context.fireErrorCaught(error) }
        }
    }
    private func write(_ parts: [OutboundOut], context: ChannelHandlerContext, promise: EventLoopPromise<Void>?) {
        var result = context.eventLoop.makeSucceededVoidFuture()
        for part in parts {
            if promise != nil {
                let sub = context.eventLoop.makePromise(of: Void.self)
                context.write(wrapOutboundOut(part), promise: sub)
                result = result.and(sub.futureResult).map { _ in () }
            } else { context.write(wrapOutboundOut(part), promise: nil) }
        }
        if let promise { result.cascade(to: promise) }
    }
}

struct FramingPlan { let head: HTTPMessageHead, trailers: [HeaderField], bodyAllowed: Bool, closeDelimited: Bool, outcomes: [RuleOutcomeCode] }

enum BreakpointFraming {
    static func plan(original: HTTPMessageHead, edited: HTTPMessageHead, body: HTTPBodyDescriptor,
                     source: HTTPWireVersion, target: HTTPWireVersion, requestMethod: String, limits: RulesLimits = .init()) throws -> FramingPlan {
        guard body.complete, let length = body.length, length >= 0 else { throw HTTPMutationError(code: .bodyIncomplete, field: .body) }
        try HTTPMutationValidator.validateBodyEdit(original: original, edited: edited, body: body, limits: limits)
        var allowed = true
        if case .response(let status, _, _) = edited {
            allowed = HTTPMessageTranslation.responseBodyAllowed(requestMethod: .init(rawValue: requestMethod), status: .init(statusCode: status))
        }
        var descriptor = body
        if !allowed { (descriptor.changed, descriptor.trailers) = (false, []) }
        let normalized = try HTTPMutationValidator.normalize(head: replacingFraming(edited, with: original.headers), body: descriptor, limits: limits)
        var headers = try HTTPMessageTranslation.framingBaseFields(HTTPHeaders(fields: normalized.head.headers), destination: target)
        let originalHeaders = HTTPHeaders(fields: original.headers)
        let codings = body.changed ? [] : try HTTPMessageTranslation.checkedCodings(originalHeaders, source: source, destination: target)
        let originalChunked = codings.last == "chunked"
        if case .request = edited, !codings.isEmpty, !originalChunked { throw HTTPTranslationError.unsupportedTransferCoding }
        let close = allowed && !body.changed && target != .http2 && ((!codings.isEmpty && !originalChunked)
            || (source == .http1_0 && target == .http1_0 && !originalHeaders.contains(name: "content-length") && !originalChunked))
        var trailers = allowed && !body.changed && target != .http1_0 ? body.trailers : [], outcomes: [RuleOutcomeCode] = []
        if body.changed && !allowed { outcomes.append(.breakpointBodyIgnored) }
        if body.changed && !body.trailers.isEmpty { outcomes.append(.breakpointTrailersDropped) }
        let keepTE = allowed && !body.changed && target == .http1_1 && (!codings.isEmpty || (source == .http2 && !trailers.isEmpty))
        headers.remove(name: "content-length")
        headers.remove(name: "transfer-encoding")
        if !allowed {
            trailers = []
            if case .response(let status, _, _) = edited, status != 204, !(100..<200).contains(status),
               let representation = originalHeaders.first(name: "content-length") {
                headers.add(name: target == .http2 ? "content-length" : "Content-Length", value: representation)
            }
        } else if keepTE {
            if !codings.isEmpty { for value in originalHeaders["transfer-encoding"] { headers.add(name: "Transfer-Encoding", value: value) } }
            else { headers.add(name: "Transfer-Encoding", value: "chunked") }
        } else if !close { headers.add(name: target == .http2 ? "content-length" : "Content-Length", value: String(length)) }
        if trailers.isEmpty { headers.remove(name: "trailer") }
        if target != .http2, close || originalHeaders[canonicalForm: "connection"].contains("close") { headers.replaceOrAdd(name: "Connection", value: "close") }
        if HTTPHeaders(fields: edited.headers)["content-length"] != headers["content-length"] { outcomes.append(.breakpointLengthCorrected) }
        return FramingPlan(head: withHeaders(normalized.head, headers.fields), trailers: trailers, bodyAllowed: allowed, closeDelimited: close, outcomes: outcomes)
    }
    static func withHeaders(_ head: HTTPMessageHead, _ headers: [HeaderField]) -> HTTPMessageHead {
        switch head {
        case .request(let target, _): .request(target, headers: headers)
        case .response(let status, let reason, _): .response(status: status, reason: reason, headers: headers)
        }
    }
    static func replacingFraming(_ head: HTTPMessageHead, with fields: [HeaderField]) -> HTTPMessageHead {
        let names: Set<String> = ["content-length", "transfer-encoding", "trailer"]
        return withHeaders(head, head.headers.filter { !names.contains($0.name.lowercased()) } + fields.filter { names.contains($0.name.lowercased()) })
    }
}

struct RequestReplayBuffer {
    private var head: HTTPRequestHead?, body: ByteBuffer?, trailers: HTTPHeaders?, complete = false, size = 0
    private let limit: Int
    init(head: HTTPRequestHead, limit: Int = 1_048_576) {
        self.limit = max(0, limit)
        guard [.GET, .HEAD, .PUT, .DELETE, .OPTIONS, .TRACE].contains(head.method), !head.headers.contains(name: "upgrade"),
              !head.headers[canonicalForm: "connection"].contains(where: { $0.lowercased() == "upgrade" }),
              account(head.method.rawValue.utf8.count), account(head.uri.utf8.count), account(head.headers.estimatedBytes) else { return }
        self.head = head
    }
    mutating func append(_ part: HTTPClientRequestPart) {
        guard head != nil else { return }
        guard !complete else { return discard() }
        switch part {
        case .head, .body(.fileRegion): discard()
        case .body(.byteBuffer(let bytes)):
            guard account(bytes.readableBytes) else { return discard() }
            if !bytes.readableBytesView.isEmpty {
                if body == nil { body = ByteBuffer() }
                body?.writeBytes(bytes.readableBytesView)
            }
        case .end(let trailers):
            if let trailers, !account(trailers.estimatedBytes) { return discard() }
            (self.trailers, complete) = (trailers, true)
        }
    }
    var replayParts: [HTTPClientRequestPart]? {
        guard let head, complete else { return nil }
        var parts: [HTTPClientRequestPart] = [.head(head)]
        if let body { parts.append(.body(.byteBuffer(body))) }
        parts.append(.end(trailers))
        return parts
    }
    private mutating func account(_ count: Int) -> Bool {
        guard count <= limit - size else { return false }
        size += count
        return true
    }
    private mutating func discard() { (head, body, trailers) = (nil, nil, nil) }
}
