import Crypto
import FlowStore
import Foundation
import NIOCore
import NIOHTTP1
@testable import ProxyCore
import Testing

@Suite struct WebSocketTests {
    private static func handshakePair(
        method: HTTPMethod = .GET, key: String = "dGhlIHNhbXBsZSBub25jZQ==", accept: String? = nil,
        reqProto: String? = nil, resProto: String? = nil, reqExt: String? = nil, resExt: String? = nil
    ) -> (HTTPRequestHead, HTTPResponseHead) {
        var reqH = HTTPHeaders([("Host", "ws.test"), ("Upgrade", "websocket"), ("Connection", "Upgrade"), ("Sec-WebSocket-Key", key), ("Sec-WebSocket-Version", "13")])
        if let reqProto { reqH.add(name: "Sec-WebSocket-Protocol", value: reqProto) }
        if let reqExt { reqH.add(name: "Sec-WebSocket-Extensions", value: reqExt) }
        let computed = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
        var resH = HTTPHeaders([("Upgrade", "websocket"), ("Connection", "Upgrade"), ("Sec-WebSocket-Accept", accept ?? computed)])
        if let resProto { resH.add(name: "Sec-WebSocket-Protocol", value: resProto) }
        if let resExt { resH.add(name: "Sec-WebSocket-Extensions", value: resExt) }
        return (HTTPRequestHead(version: .http1_1, method: method, uri: "/ws", headers: reqH), HTTPResponseHead(version: .http1_1, status: .switchingProtocols, headers: resH))
    }

    @Test func handshakeAssessmentUTF8LimiterAndInflater() throws {
        let (rq1, rs1) = Self.handshakePair(reqProto: "chat, superchat", resProto: "chat")
        let ok = WebSocketHandshakeAssessment.evaluate(request: rq1, response: rs1)
        #expect(ok.handshake.assessment == .verified && ok.mode == .messages(nil) && ok.handshake.selectedProtocol == "chat")

        let (rqBad, rsBad) = Self.handshakePair(accept: "wrong")
        #expect(WebSocketHandshakeAssessment.evaluate(request: rqBad, response: rsBad).mode == .disabled)
        let (rqPost, rsPost) = Self.handshakePair(method: .POST)
        #expect(WebSocketHandshakeAssessment.evaluate(request: rqPost, response: rsPost).mode == .disabled)
        let (rqProto, rsProto) = Self.handshakePair(reqProto: "a", resProto: "b")
        #expect(WebSocketHandshakeAssessment.evaluate(request: rqProto, response: rsProto).mode == .disabled)

        let (rqDef, rsDef) = Self.handshakePair(reqExt: "permessage-deflate; client_max_window_bits; server_max_window_bits=12", resExt: "permessage-deflate; client_no_context_takeover; server_max_window_bits=10")
        let def = WebSocketHandshakeAssessment.evaluate(request: rqDef, response: rsDef)
        #expect(def.handshake.assessment == .verified)
        if case .messages(let comp?) = def.mode { #expect(comp.client.noContextTakeover && comp.server.windowBits == 10) } else { Issue.record("expected deflate") }

        let (rqOpq, rsOpq) = Self.handshakePair(reqExt: "x-custom; mode=\"fast\"", resExt: "x-custom")
        #expect(WebSocketHandshakeAssessment.evaluate(request: rqOpq, response: rsOpq).mode == .opaqueFrames)
        let (rqUnoff, rsUnoff) = Self.handshakePair(reqExt: nil, resExt: "permessage-deflate")
        #expect(WebSocketHandshakeAssessment.evaluate(request: rqUnoff, response: rsUnoff).mode == .disabled)
        #expect(throws: WebSocketExtensionParser.ParseError.invalidSyntax) { _ = try WebSocketExtensionParser.parse(["bad; x=\"unterminated"]) }

        var u = WebSocketUTF8Validator()
        let ok1 = u.feed(Data([0xE4, 0xB8])), ok2 = u.feed(Data([0xAD]))
        #expect(ok1 && ok2 && u.finish())
        var badU = WebSocketUTF8Validator()
        let badOK = badU.feed(Data([0xC0, 0x80]))
        #expect(!badOK)

        let budget = WebSocketMemoryBudget(), limiter = WebSocketWorkLimiter(limits: WebSocketLimits(), budget: budget, now: { 1_000_000_000 })
        let sid = UUID()
        #expect(limiter.admit(session: sid, frames: 1, expandedBytes: 64, nativeOperations: 1) == .allowed)
        #expect(limiter.admit(session: sid, frames: Int.max, expandedBytes: 0, nativeOperations: 0) == .stopSession)
        limiter.remove(session: sid)

        let deflater = try WebSocketDeflater(windowBits: 15)
        let inflater = try WebSocketInflater(parameters: .init(windowBits: 15, noContextTakeover: false), budget: budget, limiter: limiter, sessionID: UUID())
        let compressed = try deflater.message(Data("hello compressed websocket".utf8))
        var out = Data()
        let step = inflater.feed(compressed, final: true, scratch: nil) { out.append($0) }
        #expect(step.status == .messageComplete && String(decoding: out, as: UTF8.self) == "hello compressed websocket")
        inflater.close()
    }

    @Test func endToEndProxiedWebSocketUncompressedCompressedAndPauseEpoch() async throws {
        let deflater = try WebSocketDeflater(windowBits: 15)
        let compressedHello = try deflater.message(Data("zlib-msg".utf8))
        let origin = try await TestOrigin.start { head, _, _ in
            if head.uri == "/ws-deflate" { return OriginReply(status: .switchingProtocols, wsExtensions: "permessage-deflate") }
            return OriginReply(status: .switchingProtocols, wsProtocol: "chat")
        }
        let proxy = try await TestProxy.start()
        defer {
            Task {
                await proxy.stop()
                await origin.stop()
            }
        }

        // 1) Uncompressed text, fragmented continuation, ping, close
        let c1 = try await RawClient.connect(port: proxy.port)
        try await c1.send("GET http://127.0.0.1:\(origin.port)/ws HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: chat\r\n\r\n")
        #expect((try await c1.receive(until: "\r\n\r\n")).contains("101 Switching Protocols"))
        let f1 = WSWire.frame(opcode: 1, fin: false, payload: Data("hel".utf8))
        let f2 = WSWire.frame(opcode: 0, fin: true, payload: Data("lo".utf8))
        let ping = WSWire.frame(opcode: 9, fin: true, payload: Data("p".utf8))
        let close = WSWire.frame(opcode: 8, fin: true, payload: Data([0x03, 0xE8]) + Data("bye".utf8))
        try await c1.send(bytes: f1 + f2 + ping + close)
        _ = try await c1.receive(count: f1.count + f2.count + ping.count + close.count)
        await c1.close()

        var token1: WebSocketSessionToken?
        try await waitUntil("ws1 events") {
            guard let id = proxy.store.allFlows().first(where: { $0.path == "/ws" })?.id, let tok = proxy.store.webSocketToken(flowID: id),
                  let page = proxy.store.webSocketPage(token: tok, after: nil, limit: 20) else { return false }
            token1 = tok
            return page.rows.contains { $0.kind == .text && $0.direction == .clientToServer && $0.fragmentCount == 2 }
                && page.rows.contains { $0.kind == .ping }
                && page.rows.contains { $0.kind == .close && $0.closeCode == 1000 }
        }
        let textEvent = try #require(proxy.store.webSocketPage(token: token1!, after: nil, limit: 20)?.rows.first { $0.kind == .text })
        let payload = proxy.store.webSocketPayload(token: token1!, eventID: textEvent.id, kind: .application, maxBytes: 64)
        #expect(payload.map { String(decoding: $0.bytes, as: UTF8.self) } == "hello")

        // 2) Compressed permessage-deflate + recording pause epoch
        let c2 = try await RawClient.connect(port: proxy.port)
        try await c2.send("GET http://127.0.0.1:\(origin.port)/ws-deflate HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Extensions: permessage-deflate\r\n\r\n")
        #expect((try await c2.receive(until: "\r\n\r\n")).contains("101 Switching Protocols"))
        let compFrame = WSWire.frame(opcode: 1, fin: true, rsv1: true, payload: compressedHello)
        try await c2.send(bytes: compFrame)
        _ = try await c2.receive(count: compFrame.count)
        try await waitUntil("compressed ws event") {
            guard let id = proxy.store.allFlows().first(where: { $0.path == "/ws-deflate" })?.id, let tok = proxy.store.webSocketToken(flowID: id),
                  let ev = proxy.store.webSocketPage(token: tok, after: nil, limit: 10)?.rows.first(where: { $0.compressed }) else { return false }
            return proxy.store.webSocketPayload(token: tok, eventID: ev.id, kind: .application, maxBytes: 64).map { String(decoding: $0.bytes, as: UTF8.self) } == "zlib-msg"
        }
        proxy.server.updateConfiguration { $0.recordingEnabled = false }
        let paused = WSWire.frame(opcode: 1, fin: true, payload: Data("skip".utf8))
        try await c2.send(bytes: paused)
        _ = try await c2.receive(count: paused.count)
        await c2.close()
    }
}
