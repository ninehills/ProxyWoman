import Foundation
import Testing
@testable import ProxyWomanCore

var fm: FileManager { .default }
extension Lock where State: Sendable {
  var v: State {
    get { withLock { $0 } }
    nonmutating set { withLock { $0 = newValue } }
  }
}
func box<T: Sendable>(_ v: T) -> Lock<T> { .init(initialState: v) }
func d(_ s: String) -> Data { Data(s.utf8) }
func h(_ n: String, _ v: String) -> Hdr { .init(name: n, value: v) }
func has(_ u: URL) -> Bool { fm.fileExists(atPath: u.path) }
func tmp() -> URL { fm.temporaryDirectory.appending(path: UUID().uuidString) }
func jo(_ b: Data) throws -> Any { try JSONSerialization.jsonObject(with: b) }
func jp(_ x: Any?, _ p: String) -> Any? { p.split(separator: ".").reduce(x) { ($0 as? [String: Any])?[String($1)] } }
func js(_ x: Any?, _ p: String) -> String? { jp(x, p) as? String }
func until(_ ok: @Sendable () -> Bool) async -> Bool {
  for _ in 0..<400 where !ok() { try? await Task.sleep(for: .milliseconds(5)) }
  return ok()
}
final class Env: Sendable {
  let dir = tmp(), s: FlowStore
  init(_ mf: Int = 99, _ mc: Int = 1<<20, _ mr: Int = 1<<20, _ ma: Int = 1<<20) {
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    s = FlowStore(bodyDirectory: dir, maxFlows: mf, maxSpilledBytes: mr, maxCapturedBodyBytes: mc, maxResidentBodyBytes: mr, maxActiveBodyBytes: ma)
  }
  deinit { try? fm.removeItem(at: dir) }
  func f(_ n: String) -> URL { dir.appending(path: n) }
}
func mk(_ id: Int = 1, _ m: String = "GET", _ h: String = "a.t", _ ed: (inout Flow) -> Void = { _ in }) -> Flow {
  var f = Flow(id: id, scheme: "https", method: m, host: h, port: 443, path: "/x", statusCode: 200, state: .completed)
  ed(&f)
  return f
}
func rq(_ b: MsgBound, _ r: BodyRef? = nil, _ st: HTTPBodyState = .complete) -> MsgSnap {
  .init(boundary: b, head: .request(.init(scheme: "https", host: "a.t", port: 443, method: "POST", pathAndQuery: "/"), headers: []), body: r.map { .init(ref: $0, offset: 0, count: $0.size) }, bodyState: st)
}
func rs(_ st: Int, _ hs: [Hdr] = [], _ r: BodyRef) -> MsgSnap {
  .init(boundary: .downstreamResponse, head: .response(status: st, reason: nil, headers: hs), body: .init(ref: r, offset: 0, count: r.size), bodyState: .complete)
}
extension FlowStore {
  @discardableResult func put(_ ed: (inout Flow) -> Void = { _ in }) -> Int { begin { mk($0, "GET", "a.t", ed) } }
  func mb(_ x: String) -> BodyRef { makeManagedBody(d(x)) }
}
func spill(_ e: Env, _ data: Data) throws -> (BodyRef, URL) {
  let c = BodyCapture(directory: e.dir, budget: .init(limit: 0), registry: e.s.bodies)
  c.append(data)
  guard let r = c.finish().body, case .managed(let hd) = r, let u = e.s.bodies.fileURL(for: hd) else { throw BodyError.unreadable }
  return (r, u)
}

@Suite struct FlowCoreAndBodyTests {
  @Test func storeLifecycleAndLimits() async throws {
    let e = Env(), s = e.s, s0 = s.changeStamp, i1 = s.begin(deferringPublication: true) { mk($0) { $0.state = .inProgress } }
    s.publish(i1)
    let i2 = s.begin(deferringPublication: true) { mk($0, "CONNECT", "t.t") { ($0.port, $0.state) = (8443, .inProgress) } }, hid = s.put { $0.isHidden = true }
    var it = s.changes().makeAsyncIterator()
    let rm = box(0), ext = e.f("e")
    try d("ok").write(to: ext)
    s.update(i1) { $0.responseBody = .file(ext, size: 2) }
    #expect(s.update(i2) { $0.state = .completed } && s.flow(i2)?.url == "t.t:8443" && s.visibleFlow(hid) == nil && s.changeStamp != s0)
    #expect((await it.next())?.upserted.map(\.id) == [1, 2, 3] && s.registerFlowRemoval(flowID: i1) { rm.v += 1 })
    s.clear()
    let i4 = s.put(), c2 = await it.next()
    #expect(rm.v == 1 && has(ext) && c2?.cleared == true && c2?.upserted.first?.id == i4)
    let le = Env(2, 100, 8, 4), ls = le.s
    for _ in 0..<3 { ls.put() }
    let m1 = ls.put { $0.requestBody = .memory(d("12345")) }, cap = ls.makeBodyCapture()
    ls.put { $0.responseBody = .memory(d("abcde")) }
    cap.append(d("12345"))
    let lr = try #require(cap.finish().body), lu: URL? = if case .managed(let lh) = lr { ls.bodies.fileURL(for: lh) } else { nil }
    #expect(try ls.flow(1) == nil && ls.flow(m1) == nil && !ls.update(m1) { $0.requestBody = lr } && !has(try #require(lu)))
  }

  @Test func overlayBodiesAndLeases() async throws {
    let e = Env(99, 12, 16, 8), s = e.s, oe = Env(), own = { s.bodyOwnershipSnapshot() }
    let q = rq(.downstreamRequest, s.mb("0123456789")), r = rs(202, [], oe.s.mb("ab"))
    let st = try #require(s.flow(s.put { $0.executeOverlay = .init(request: q, response: r) }))
    #expect(st.executeOverlay?.response?.bodyState == .unavailable && st.viewingExecuteOverlay().statusCode == 202 && own().retainedMemoryBytes == 10)
    s.clear()
    do {
      let c1 = s.makeBodyCapture(), c2 = s.makeBodyCapture()
      c1.append(d("123"))
      c2.append(d("0123456789012"))
      if case .managed(let h1) = c1.finish().body, case .managed(let h2) = c2.finish().body { #expect(!h1.isOnDisk && h2.isOnDisk && h2.size == 12) } else { Issue.record() }
    }
    let (dr, du) = try spill(e, d("dk"))
    s.put { $0.responseBody = dr }
    let dl = try s.acquireBody(dr)
    #expect((try fm.attributesOfItem(atPath: du.path)[.posixPermissions] as? Int) == 0o600 && own().retainedBodies == 1)
    s.clear()
    #expect(has(du))
    #expect(throws: BodyError.revoked) { _ = try dl.readChunkSync(offset: 0, maxBytes: 2) }
    dl.cancel()
    #expect(!has(du) && s.flow(s.put { $0.requestBody = oe.s.mb("x") })?.requestBody == nil && own() == .init())
    let pay = Data(repeating: 7, count: 70_000), (pr, _) = try spill(oe, pay)
    oe.s.put { $0.responseBody = pr }
    let l1 = try pr.openReadLease()
    var got = Data()
    while got.count < l1.size {
      let ch = try await l1.read(offset: got.count, maxBytes: 100_000)
      #expect(ch.count <= BodyLease.maxReadBytes)
      got.append(ch)
    }
    #expect(try got == pay && l1.withMappedBytes(offset: 0, count: 8) { $0.count } == 8)
    #expect(throws: BodyError.invalidRange) { _ = try l1.readChunkSync(offset: -1, maxBytes: 1) }
    l1.cancel()
    #expect(throws: BodyError.cancelled) { _ = try l1.readChunkSync(offset: 0, maxBytes: 1) }
    let sr = s.mb("0123456")
    s.put { $0.responseBody = sr }
    let (sl, o, n) = try HTTPBodySlice(ref: sr, offset: 2, count: 5).openReadLease()
    #expect(try sl.readChunkSync(offset: o, maxBytes: n) == d("23456"))
    sl.cancel()
  }
}
