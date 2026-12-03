import Compression
import Darwin
import FlowStore
import Foundation
import os
import Testing

@testable import RulesEngine

enum TestSupport {
    static func makeTempDir(_ prefix: String = "pw-rules") throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func removeTree(_ url: URL) { try? FileManager.default.removeItem(at: url) }

    static func writeFile(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    static func ampleBudgets(limits: RulesLimits = RulesLimits(), freeBytes: Int64 = 1 << 40) -> OwnedFileBudgets {
        OwnedFileBudgets(limits: limits, freeDiskBytes: { _ in freeBytes })
    }

    static func target(
        scheme: String = "https", host: String = "api.example.com", port: Int = 443,
        method: String = "GET", path: String = "/v1/items"
    ) -> HTTPMessageTarget {
        HTTPMessageTarget(scheme: scheme, host: host, port: port, method: method, pathAndQuery: path)
    }

    static func requestHead(
        scheme: String = "https", host: String = "api.example.com", port: Int = 443,
        method: String = "GET", path: String = "/v1/items", headers: [HeaderField] = []
    ) -> HTTPMessageHead {
        .request(target(scheme: scheme, host: host, port: port, method: method, path: path), headers: headers)
    }

    static func responseHead(status: Int = 200, reason: String? = "OK", headers: [HeaderField] = []) -> HTTPMessageHead {
        .response(status: status, reason: reason, headers: headers)
    }

    static func makeRule(
        id: UUID = UUID(), name: String = "r", enabled: Bool = true, groupID: UUID? = nil, order: Int = 0,
        mode: ConditionGroup.Mode = .all, occurrence: Occurrence = .any,
        rows: [ConditionRow] = [ConditionRow(field: .allSessions, op: .equals, value: "")],
        actions: [RuleAction]
    ) -> Rule {
        Rule(id: id, name: name, enabled: enabled, groupID: groupID, order: order,
            conditions: ConditionGroup(mode: mode, occurrence: occurrence, rows: rows), actions: actions)
    }

    static func makeFlow(
        id: Int = 1, scheme: String = "https", host: String = "api.example.com", port: Int = 443,
        method: String = "GET", path: String = "/v1/items", state: FlowState = .completed,
        requestHeaders: [HeaderField] = [], requestBody: Data = Data(),
        status: Int? = 200, responseHeaders: [HeaderField] = [], responseBody: Data = Data(),
        duration: TimeInterval = 0.05
    ) -> Flow {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let reqRef = requestBody.isEmpty ? nil : BodyRef.memory(requestBody)
        let resRef = responseBody.isEmpty ? nil : BodyRef.memory(responseBody)
        let reqSlice = reqRef.map { HTTPBodySlice(ref: $0, offset: 0, count: $0.size) }
        let resSlice = resRef.map { HTTPBodySlice(ref: $0, offset: 0, count: $0.size) }
        let reqSnap = HTTPMessageSnapshot(
            boundary: .downstreamRequest,
            head: .request(target(scheme: scheme, host: host, port: port, method: method, path: path), headers: requestHeaders),
            body: reqSlice, bodyState: .complete, observedBytes: UInt64(requestBody.count), transferState: .finished)
        var msgs: [HTTPMessageBoundary: HTTPMessageSnapshot] = [.downstreamRequest: reqSnap]
        if let status {
            let resHead = HTTPMessageHead.response(status: status, reason: "OK", headers: responseHeaders)
            msgs[.upstreamResponse] = HTTPMessageSnapshot(
                boundary: .upstreamResponse, head: resHead,
                body: resSlice, bodyState: .complete, observedBytes: UInt64(responseBody.count), transferState: .finished)
            msgs[.downstreamResponse] = HTTPMessageSnapshot(
                boundary: .downstreamResponse, head: resHead,
                body: resSlice, bodyState: .complete, observedBytes: UInt64(responseBody.count), transferState: .finished)
        }
        var flow = Flow(id: id, startedAt: start, scheme: scheme, method: method, host: host, port: port, path: path, requestHeaders: requestHeaders)
        flow.completedAt = state == .inProgress ? nil : start.addingTimeInterval(duration)
        flow.statusCode = status
        flow.state = state
        flow.responseHeaders = responseHeaders
        flow.requestBody = reqRef
        flow.responseBody = resRef
        flow.bytesSent = requestBody.count
        flow.bytesReceived = responseBody.count
        flow.messages = msgs
        return flow
    }

    static func gzip(_ data: Data) -> Data {
        let raw = rawDeflate(data)
        var out = Data([0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0xFF])
        out.append(raw)
        var crc = ZipFormat.crc32(data).littleEndian
        var len = UInt32(truncatingIfNeeded: data.count).littleEndian
        withUnsafeBytes(of: &crc) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        return out
    }

    static func rawDeflate(_ data: Data) -> Data {
        let cap = max(data.count + 1024, 1024)
        var buf = [UInt8](repeating: 0, count: cap)
        let n = data.withUnsafeBytes { src in
            let p = src.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer<UInt8>(bitPattern: 1)!
            return buf.withUnsafeMutableBufferPointer { dst in
                compression_encode_buffer(dst.baseAddress!, cap, p, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        return Data(buf[0..<n])
    }

    static func brotli(_ data: Data) -> Data {
        let cap = max(data.count + 1024, 1024)
        var buf = [UInt8](repeating: 0, count: cap)
        let n = data.withUnsafeBytes { src in
            let p = src.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer<UInt8>(bitPattern: 1)!
            return buf.withUnsafeMutableBufferPointer { dst in
                compression_encode_buffer(dst.baseAddress!, cap, p, data.count, nil, COMPRESSION_BROTLI)
            }
        }
        return Data(buf[0..<n])
    }
}

final class StepClock: Sendable {
    private let current = OSAllocatedUnfairLock(initialState: Duration.zero)
    func now() -> Duration { current.withLock { $0 } }
    func advance(by d: Duration) { current.withLock { $0 += d } }
}

struct ZipBuilder {
    struct Entry {
        var name: [UInt8]
        var data: Data
        var method: UInt16 = 0
        var payload: Data?
        var flags: UInt16 = 0
        var crc: UInt32?
        var csize: UInt32?
        var size: UInt32?
        var extAttr: UInt32 = 0
        var madeBy: UInt16 = 20
        var localName: [UInt8]?
        var localOffset: UInt32?
        var centralExtra = Data()
        init(_ name: String, _ data: Data, method: UInt16 = 0) { (self.name, self.data, self.method) = (Array(name.utf8), data, method) }
        init(raw: [UInt8], _ data: Data) { (self.name, self.data) = (raw, data) }
    }

    var entries: [Entry]
    var prefix = Data()
    var trailing = Data()
    var declaredCount: UInt16?
    var diskNumber: UInt16 = 0

    func build() -> Data {
        var out = prefix
        var central = Data()
        var locals: [UInt32] = []
        for e in entries {
            locals.append(UInt32(out.count))
            let payload = e.payload ?? (e.method == 8 ? TestSupport.rawDeflate(e.data) : e.data)
            let crc = e.crc ?? ZipFormat.crc32(e.data)
            let cs = e.csize ?? UInt32(payload.count)
            let sz = e.size ?? UInt32(e.data.count)
            let lName = e.localName ?? e.name
            let def = (e.flags & 8) != 0
            appendLE(&out, ZipFormat.localSignature, UInt16(20), e.flags, e.method, ZipFormat.dosTime, ZipFormat.dosDate)
            appendLE(&out, def ? UInt32(0) : crc, def ? UInt32(0) : cs, def ? UInt32(0) : sz, UInt16(lName.count), UInt16(0))
            out.append(contentsOf: lName)
            out.append(payload)
            appendLE(&central, ZipFormat.centralSignature, e.madeBy, UInt16(20), e.flags, e.method, ZipFormat.dosTime, ZipFormat.dosDate)
            appendLE(&central, crc, cs, sz, UInt16(e.name.count), UInt16(e.centralExtra.count), UInt16(0), UInt16(0), UInt16(0), e.extAttr, e.localOffset ?? locals.last!)
            central.append(contentsOf: e.name)
            central.append(e.centralExtra)
        }
        let cdOff = UInt32(out.count)
        out.append(central)
        let cnt = declaredCount ?? UInt16(entries.count)
        appendLE(&out, ZipFormat.endSignature, diskNumber, UInt16(0), cnt, cnt, UInt32(central.count), cdOff, UInt16(0))
        out.append(trailing)
        return out
    }

    private func appendLE(_ out: inout Data, _ values: any FixedWidthInteger...) {
        for v in values {
            switch v {
            case let x as UInt16:
                var le = x.littleEndian
                withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
            case let x as UInt32:
                var le = x.littleEndian
                withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
            default: break
            }
        }
    }
}
