import Foundation
public enum WebSocketExportStatus: String, Sendable, Encodable { case complete, partial, cancelled }
public enum WebSocketExportReason: String, Sendable, Encodable {
  case activeAtCutoff, changedAfterCutoff, evicted, payloadUnavailable, unprocessed, cancelled, tokenInvalidated, ordinalExhausted, invalidPolicy, consumerLimit, metadataBudget, io
  var cancels: Bool { self == .cancelled || self == .tokenInvalidated || self == .ordinalExhausted }
}
struct WSExportRange: Equatable, Encodable { var cause: WSReason, firstID, lastID, count: UInt64 }
struct WSExportUnknown: Equatable, Encodable { let cause: WSReason, unknownIDCount: UInt64 }
struct WSExportResult { let status: WebSocketExportStatus, exported, omittedAtCutoff, missing: UInt64, trailerWritten, lowerBound, rangesComplete: Bool, evidence: [WSExportRange], unknown: [WSExportUnknown] }
struct WebSocketExportFailure: Error {
  let reason: WSReason, progress: WSExportResult?, underlying: (any Error)?
  init(_ r: WSReason, _ p: WSExportResult? = nil, _ u: (any Error)? = nil) { (reason, progress, underlying) = (r, p, u) }
}
struct WSSaveResult { let retainedBytes: Int, complete, truncated: Bool }
protocol WSSink: Sendable {
  func write(_ bytes: Data) throws
  func truncate(_ offset: UInt64) throws
  func seek(_ offset: UInt64) throws
  func close() throws
}
struct WSFileSink: WSSink {
  let fh: FileHandle
  init(_ u: URL) throws {
    guard FileManager.default.createFile(atPath: u.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
    fh = try FileHandle(forWritingTo: u)
  }
  func write(_ b: Data) throws { try fh.write(contentsOf: b) }
  func truncate(_ o: UInt64) throws { try fh.truncate(atOffset: o) }
  func seek(_ o: UInt64) throws { try fh.seek(toOffset: o) }
  func close() throws { try fh.close() }
}
enum WSExportStage { case manifest, metadata, application, wirePayload, text, newline, end, read(Int), written(Int) }
typealias WSExportProbe = @Sendable (WSExportStage) -> Void
enum WebSocketJSONLExporter {
  static func export(store s: FlowStore, token t: WSToken, to u: URL) async throws -> WSExportResult { try await WSExporter.run(s, t, nil, u) { try await $0.runJSONL() } }
  static func export(store s: FlowStore, token t: WSToken, sink k: any WSSink, probe p: WSExportProbe? = nil) async throws -> WSExportResult { try await WSExporter.run(s, t, nil, nil, k, p) { try await $0.runJSONL() } }
}
enum WebSocketPayloadExporter {
  static func save(store s: FlowStore, token t: WSToken, eventID e: UInt64, kind k: WSKind, expectedRevision r: UInt64, to u: URL) async throws -> WSSaveResult { try await WSExporter.run(s, t, (e, r, k), u) { try await $0.runRaw() } }
  static func save(store s: FlowStore, token t: WSToken, eventID e: UInt64, kind k: WSKind, expectedRevision r: UInt64, sink sk: any WSSink, probe p: WSExportProbe? = nil) async throws -> WSSaveResult {
    try await WSExporter.run(s, t, (e, r, k), nil, sk, p) { try await $0.runRaw() }
  }
}
final class WSExporter: @unchecked Sendable {
  typealias Row = (ev: WSEvent, avail: UInt8, pc: WSCharge?)
  let st: FlowStore, tok: WSToken, sel: (row: Row, kind: WSKind)?, id = UUID(), gate = NSLock()
  let rev, maxID, elig, omit: UInt64, first: UInt64?, evict: Bool, sum: WSSum, chgs: [WSCharge], enc = isoEnc([.withoutEscapingSlashes])
  var why: WSReason?, comm: UInt64 = 0, exp: UInt64 = 0, iUnk: UInt64 = 0, iEv: [WSExportRange] = [], fEv: [WSExportRange] = [], fUnk: [WSReason: UInt64] = [:]
  var sink: (any WSSink)?, prb: WSExportProbe?, buf = Data(capacity: 32_768), off: UInt64 = 0, l0: UInt64 = 0, row: Row?, trl = false
  var cLim: Int { min(262_144, st.wsLim.readerPayloadBytes) }
  init(_ st: FlowStore, _ tok: WSToken, _ ss: WSSession, _ chg: WSCharge, _ rev: UInt64, _ sel: (row: Row, kind: WSKind)?) {
    let (ret, el): (UInt64, UInt64) = sel != nil ? (1, 1) : (UInt64(ss.ev.rows.count), ss.ev.rows.values.reduce(0) { $0 + ($1.meta.isCaptureTerminal ? 1 : 0) })
    (self.st, self.tok, self.rev, maxID, elig, omit) = (st, tok, rev, sel?.row.ev.meta.id ?? ss.mID, el, ret - el)
    (first, evict, self.sel, sum, chgs) = (sel?.row.ev.meta.id ?? ss.sum.firstAvailableEventID, sel == nil && ss.evM != nil, sel, ss.sum, [chg, ss.hsC, ss.tC] + Array(ss.dC.values))
    guard sel == nil else { return }
    for id in ss.ev.keys where ss.ev[id]?.meta.isCaptureTerminal == false {
      if !Self.addRng(id, .activeAtCutoff, &iEv) {
        iUnk = omit - iEv.reduce(0) { $0 + $1.count }
        break
      }
    }
  }
  static func mkRow(_ ev: WSEvent, _ rev: UInt64, _ pc: WSCharge? = nil) -> Row { (ev, ev.ineligible(rev) == nil ? WSKind.allCases.reduce(0) { $0 | (ev.pRev & $1.bit == 0 && ev.pl[$1]?.cell.isLive == true ? $1.bit : 0) } : 0, pc) }
  static func begin(_ st: FlowStore, _ tok: WSToken, _ selIn: (id: UInt64, rev: UInt64, kind: WSKind)? = nil) throws -> WSExporter {
    guard st.wsLim.pageRows > 0 && st.wsLim.readerPayloadBytes > 0 else { throw WSFail(.invalidPolicy) }
    guard let chg = st.wsMeta(selIn == nil ? 8192 : 8320) else { throw WSFail(.metadataBudget) }
    return try st.ws { w in
      guard w.exp.count < 8 else { throw WSFail(.consumerLimit) }
      guard !w.full, let ss = w.sess(tok) else { throw WSFail(w.full ? .ordinalExhausted : .tokenInvalidated) }
      var sel: (Row, WSKind)?
      if let s = selIn {
        guard let r = ss.ev[s.id] else { throw WSFail(.evicted) }
        if let bad: WSReason = !r.meta.isCaptureTerminal ? .activeAtCutoff : (r.meta.revision != s.rev || !r.eligible(w.rev, s.id)) ? .changedAfterCutoff
          : (r.pRev & s.kind.bit != 0 || r.pl[s.kind]?.cell.isLive != true) ? .payloadUnavailable : nil { throw WSFail(bad) }
        sel = (mkRow(r, w.rev), s.kind)
      } else if ss.ev.rows.values.contains(where: { $0.eligible(w.rev, ss.mID) && $0.pRev != 0 }) { throw WSFail(.payloadUnavailable) }
      let ex = WSExporter(st, tok, ss, chg, w.rev, sel)
      w.exp[ex.id] = ex
      return ex
    }
  }
  static func run<R>(_ st: FlowStore, _ tok: WSToken, _ sel: (UInt64, UInt64, WSKind)? = nil, _ url: URL? = nil, _ sink: (any WSSink)? = nil, _ prb: WSExportProbe? = nil, _ body: (WSExporter) async throws -> R) async throws -> R {
    let ex: WSExporter
    do { ex = try begin(st, tok, sel) } catch {
      try? sink?.close()
      throw error
    }
    ex.prb = prb
    return try await withTaskCancellationHandler {
      defer { ex.finish() }
      do { ex.sink = try sink ?? WSFileSink(url!) } catch { throw WSFail(.io, ex.prog(false, true), error) }
      return try await body(ex)
    } onCancel: { ex.revoke(.cancelled) }
  }
  func has(_ ev: WSEvent) -> Bool { sel.map { ev.meta.id == $0.row.ev.meta.id } ?? (ev.meta.id > comm && ev.eligible(rev, maxID)) }
  func inv(_ next: WSReason, _ id: UInt64? = nil) {
    if why == nil || (next.cancels && why?.cancels != true) { why = next }
    guard let id, !fEv.contains(where: { $0.firstID <= id && id <= $0.lastID }) else { return }
    if !Self.addRng(id, next, &fEv) { fUnk[next, default: 0] += 1 }
  }
  static func addRng(_ id: UInt64, _ cause: WSReason, _ r: inout [WSExportRange]) -> Bool {
    let i = r.firstIndex { $0.firstID > id } ?? r.count
    let l = i > 0 && r[i - 1].cause == cause && r[i - 1].lastID < .max && r[i - 1].lastID + 1 == id
    let rt = i < r.count && r[i].cause == cause && id < .max && id + 1 == r[i].firstID
    if l {
      (r[i - 1].lastID, r[i - 1].count) = (rt ? r[i].lastID : id, r[i - 1].count + 1 + (rt ? r[i].count : 0))
      if rt { r.remove(at: i) }
    } else if rt { (r[i].firstID, r[i].count) = (id, r[i].count + 1) }
    else if r.count < 32 { r.insert(.init(cause: cause, firstID: id, lastID: id, count: 1), at: i) }
    else { return false }
    return true
  }
  func finish() {
    _ = gate.withLock { st.ws {
      inv(.cancelled)
      return $0.exp.removeValue(forKey: id)
    } }
  }
  func revoke(_ r: WSReason) {
    st.ws { _ in inv(r) }
    gate.withLock {}
  }
  func fail(_ r: WSReason) throws -> Never {
    revoke(r)
    throw WSFail(r)
  }
  func valid(_ cm: Bool = false) throws { try st.ws { w in
    guard w.exp[id] === self, let ss = w.sess(tok) else { throw WSFail(.tokenInvalidated) }
    if let r = why { throw WSFail(r) }
    guard let row else { return }
    let rid = row.ev.meta.id, ks = sel.map { [$0.kind] } ?? WSKind.allCases
    let bad: WSReason? = if let cur = ss.ev[rid], cur.eligible(rev, maxID), cur.meta.revision == row.ev.meta.revision, cur.cOrd == row.ev.cOrd, cur.pRev & (sel?.kind.bit ?? 3) == 0 {
      ks.allSatisfy({ cur.pl[$0]?.cell === row.ev.pl[$0]?.cell && (cur.pl[$0]?.cell.isLive == true) == (row.avail & $0.bit != 0) }) ? nil : .payloadUnavailable
    } else { .changedAfterCutoff }
    if let bad {
      inv(bad, rid)
      throw WSFail(bad)
    }
    if cm { (exp, comm) = (exp + 1, rid) }
  } }
  func prog(_ tr: Bool = false, _ io: Bool = false) -> WSExportResult { st.ws { _ in
    let miss = elig - exp, known = fEv.reduce(0) { $0 + $1.count } + fUnk.values.reduce(0, +)
    var ev: [WSExportRange] = [], unk = fUnk
    if iUnk > 0 { unk[.activeAtCutoff] = iUnk }
    if miss > known { unk[.unprocessed] = miss - known }
    for r in iEv + fEv { if ev.count < 32 { ev.append(r) } else { unk[r.cause, default: 0] += r.count } }
    while ev.count + unk.count > 32, let r = ev.popLast() { unk[r.cause, default: 0] += r.count }
    let u = unk.sorted { $0.key.rawValue < $1.key.rawValue }.map { WSExportUnknown(cause: $0.key, unknownIDCount: $0.value) }
    let s: WebSocketExportStatus = why?.cancels == true ? .cancelled : (io || miss > 0 || omit > 0 || evict || why != nil ? .partial : .complete)
    return WSExportResult(status: s, exported: exp, omittedAtCutoff: omit, missing: miss, trailerWritten: tr, lowerBound: false, rangesComplete: u.isEmpty, evidence: ev, unknown: u)
  } }
  func check(_ s: WSExportStage? = nil, _ v: Bool = false) throws {
    if let s { prb?(s) }
    if Task.isCancelled { try fail(.cancelled) }
    if v { try gate.withLock { try valid() } }
  }
  func emit(_ d: Data, _ cm: Bool) throws { try gate.withLock {
    try valid()
    let (next, ov) = off.addingReportingOverflow(UInt64(d.count))
    guard !ov else { throw CocoaError(.fileWriteUnknown) }
    try sink!.write(d)
    off = next
    if cm {
      try valid(row != nil)
      l0 = off
    }
  } }
  func flush(_ nl: Bool = false) throws {
    try check()
    if !buf.isEmpty {
      let n = buf.count
      try emit(buf, false)
      buf.removeAll(keepingCapacity: true)
      try check(.written(n))
    }
    if nl {
      try check(.newline)
      try emit(Data([10]), true)
    }
  }
  func w(_ b: Data) throws {
    var i = b.startIndex
    while i < b.endIndex {
      if buf.count == 32_768 { try flush() }
      let n = min(32_768 - buf.count, b.endIndex - i)
      buf.append(b[i..<(i + n)])
      i += n
    }
  }
  func w(_ s: String) throws { try w(Data(s.utf8)) }
  func wOpen(_ v: some Encodable, _ sfx: String, _ nulls: [(String, Any?)] = []) throws {
    try w(try enc.encode(v).dropLast())
    for (k, val) in nulls where val == nil { try w(",\"\(k)\":null") }
    try w(sfx)
  }
  func read(_ k: WSKind, _ d: Row, _ off: Int) throws -> WSPaySnap {
    try check(nil, true)
    guard let sn = st.wsPayload(tok, d.ev.meta.id, k, off, cLim, d.ev.meta.revision) else { try fail(.payloadUnavailable) }
    try check(.read(sn.bytes.count))
    return sn
  }
  func pay(_ k: WSKind, _ d: Row) throws {
    try check(k == .application ? .application : .wirePayload)
    guard d.avail & k.bit != 0 else { return try w("{\"available\":false,\"unavailableReason\":\"\(d.ev.pl[k] == nil ? "notCaptured" : "unavailableAtBinding")\"}") }
    var p = 0, rem = Data()
    while true {
      let sn = try read(k, d, p)
      if p == 0 { try w("{\"available\":true,\"encoding\":\"base64\",\"retainedBytes\":\(sn.totalRetainedBytes),\"complete\":\(sn.complete),\"truncated\":\(sn.truncated),\"data\":\"") }
      let b = rem.isEmpty ? sn.bytes : (rem + sn.bytes), full = (b.count / 3) * 3
      for o in stride(from: 0, to: full, by: 24_576) { try w(b.slice(o, min(24_576, full - o)).base64EncodedData()) }
      (rem, p) = (b.slice(full, b.count - full), p + sn.bytes.count)
      if p == sn.totalRetainedBytes { break }
    }
    try w(rem.base64EncodedData() + Data("\"}".utf8))
  }
  func closeS() -> (any Error)? {
    do { try gate.withLock { try sink!.close() } } catch { return error }
    return nil
  }
  func abort(_ err: any Error, _ end: Bool, _ cls: Bool) -> (WSReason, (any Error)?) {
    let f = err as? WSFail, r = f?.reason ?? .io
    revoke(r)
    var ioErr: (any Error)? = f == nil || r == .io ? (f?.underlying ?? err) : nil
    buf.removeAll()
    do {
      try gate.withLock {
        try sink!.truncate(l0)
        try sink!.seek(l0)
        off = l0
        guard end else { return }
        let p = prog(), b = Data(("{\"schemaVersion\":1,\"type\":\"end\",\"status\":\"\(p.status.rawValue)\",\"reason\":\"\(r.rawValue)\","
          + "\"exported\":\(p.exported),\"omittedAtCutoff\":\(p.omittedAtCutoff),\"missing\":\(p.missing),\"lowerBound\":\(p.lowerBound),\"rangesUnavailable\":true}\n").utf8)
        precondition(b.count <= 1024)
        try sink!.write(b)
        trl = true
      }
    } catch { ioErr = ioErr ?? error }
    if !cls, let ce = closeS() { ioErr = ioErr ?? ce }
    return (r, ioErr)
  }
  func runJSONL() async throws -> WSExportResult {
    var err: (any Error)?
    do {
      try check(.manifest)
      let s = sum, h = s.handshake, lim = st.wsLim, cap = min(200, lim.pageRows)
      func dir(_ d: WSDirSummary) -> FSJObj { ["capture": d.capture, "wireBytes": d.wireBytes, "applicationBytes": d.applicationBytes,
        "droppedEvents": d.droppedEvents, "completedClose": d.completedClose, "closeCode": jn(d.closeCode), "diagnostics": d.diagnostic.map { [$0] } ?? []] }
      let ses: FSJObj = ["flowID": tok.flowID, "sessionID": tok.sessionID, "generation": tok.generation, "lifecycle": s.lifecycle, "openedAt": jn(s.openedAt),
        "closedAt": jn(s.closedAt), "lowerBound": s.lowerBound, "clientToServer": dir(s.clientToServer), "serverToClient": dir(s.serverToClient), "pausedIntervals": s.pausedIntervals]
      let cut: FSJObj = ["revision": rev, "eventID": maxID, "firstAvailableEventID": jn(first), "retainedAtCutoff": elig + omit, "eligibleAtCutoff": elig, "omittedAtCutoff": omit, "priorEvictionObserved": evict]
      try wOpen(jo(["schemaVersion": 1, "type": "manifest", "session": ses, "cutoff": cut, "omissionPolicy": "activeAtCutoffNeverAdded;missingIsEligibleMinusCommitted;noHistoricalSnapshot",
        "wireByteDomain": wsWireDom, "applicationByteDomain": wsAppDom, "initialOmissions": iEv, "unknownOmittedIDCount": iUnk]), ",\"handshake\":")
      try wOpen(h, "},\"limits\":", [("requestURI", h.requestURI), ("selectedProtocol", h.selectedProtocol)])
      try wOpen(lim, ",\"effectivePageRows\":\(cap),\"effectiveReaderPayloadBytes\":\(cLim),\"writeBytes\":32768}}")
      try flush(true)
      var cur: UInt64?
      while true {
        try check(nil, true)
        guard let pc = st.wsMeta(cap * 128), let rs = st.ws({ w -> [Row]? in !w.full ? w.sess(tok)?.ev.slice(cur, false, cap + 1, maxID).map { Self.mkRow($0, rev, pc) } : nil }) else {
          try check(nil, true)
          throw WSFail(.metadataBudget)
        }
        let page = rs.prefix(cap)
        for d in page {
          guard d.ev.ineligible(rev) != .changedAfterCutoff else { throw WSFail(.changedAfterCutoff) }
          guard d.ev.ineligible(rev) == nil else { continue }
          row = d
          defer { row = nil }
          try check(.metadata, true)
          let v = d.ev.meta
          try wOpen(v, ",\"schemaVersion\":1,\"type\":\"event\",\"application\":", [("completedAt", v.completedAt), ("closeCode", v.closeCode)])
          try pay(.application, d)
          try w(",\"wirePayload\":")
          try pay(.wirePayload, d)
          if v.kind == .text, v.utf8 == .valid, v.isExportComplete, v.decodedBytes <= UInt64(cLim), d.avail & 1 != 0 {
            let sn = try read(.application, d, 0)
            if sn.complete && !sn.truncated && UInt64(sn.totalRetainedBytes) == v.decodedBytes && sn.bytes.count == sn.totalRetainedBytes, let tx = sn.bytes.utf8 {
              try check(.text)
              try w(Data(",\"text\":".utf8) + (try enc.encode(tx)))
            }
          }
          try w("}")
          try flush(true)
        }
        cur = page.last?.ev.meta.id
        if rs.count <= cap { break }
        await Task.yield()
      }
      try check(.end)
      let p = prog()
      try w(try enc.encode(jo(["schemaVersion": 1, "type": "end", "status": p.status, "exported": p.exported, "omittedAtCutoff": p.omittedAtCutoff,
        "missing": p.missing, "lowerBound": p.lowerBound, "rangesComplete": p.rangesComplete, "evidence": p.evidence, "unknown": p.unknown])))
      try flush(true)
      (trl, err) = (true, closeS())
    } catch { err = abort(error, true, false).1 }
    let r = prog(trl, err != nil)
    if let err { throw WSFail(.io, r, err) }
    return r
  }
  func runRaw() async throws -> WSSaveResult {
    let s = sel!, m = s.row.ev.meta
    row = s.row
    var cls = false, p = 0, res: WSSaveResult?
    do {
      while true {
        let ch = try read(s.kind, s.row, p)
        res = res ?? .init(retainedBytes: ch.totalRetainedBytes, complete: ch.complete && !ch.truncated && m.isExportComplete, truncated: ch.truncated || m.integrity == .captureTruncated)
        try w(ch.bytes)
        try flush()
        p += ch.bytes.count
        if p >= ch.totalRetainedBytes { break }
        guard !ch.bytes.isEmpty else { throw WSFail(.payloadUnavailable) }
        await Task.yield()
      }
      try check()
      try gate.withLock {
        try valid(true)
        cls = true
        try sink!.close()
      }
      return res!
    } catch {
      let (r, ioErr) = abort(error, false, cls)
      throw WSFail(ioErr != nil ? .io : r, prog(false, ioErr != nil), ioErr)
    }
  }
}
