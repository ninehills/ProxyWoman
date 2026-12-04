import Foundation
import Testing
@testable import ProxyWomanCore

@Suite struct StorageExecuteAndPolicyTests {
  @Test func executeSourcesRemainOfflineAndHitCounterFree() throws {
    let root = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { u, _ in u.deletingLastPathComponent() }
    let exDir = "Sources/ProxyWomanCore/RulesEngine/Execute"
    var files: [(String, String)] = []
    for (i, rel) in [exDir, "Sources/ProxyWomanCore/AppCore/Execute"].enumerated() {
      let u = root.sub(rel)
      if i == 1, !fm.fileExists(atPath: u.path) { continue }
      for case let n as String in try #require(fm.enumerator(atPath: u.path)) where n.hasSuffix(".swift") {
        files.append((rel + "/" + n, try String(contentsOf: u.sub(n), encoding: .utf8)))
      }
    }
    #expect(files.contains { $0.0.hasPrefix(exDir + "/") && $0.0.hasSuffix("ExecuteEngine.swift") })
    var calls = 0
    for (p, txt) in files {
      #expect(!txt.contains(/NWConnection|URLSession|NIO|ProxyCore|ProxyServer|UpstreamConnector|Socket/), "\(p)")
      #expect(!txt.contains("RuleHitCounter") && !txt.contains("recordHit"), "\(p)")
      for m in txt.matches(of: /RuleEvaluator\s*\.\s*(?:connect|request|response|completion)\s*\(/) {
        calls += 1
        var depth = 1, idx = m.range.upperBound
        let st = idx
        while idx < txt.endIndex, depth > 0 {
          if txt[idx] == "(" { depth += 1 } else if txt[idx] == ")" { depth -= 1 }
          if depth > 0 { idx = txt.index(after: idx) }
        }
        #expect(txt[st..<idx].contains("hits: nil"), "\(p)")
      }
    }
    #expect(calls >= 4)
  }

  @Test func executeEngineAndLiveMatcher() async throws {
    let dir = try tmpD("exec")
    defer { rm(dir) }
    let lim = Lim(), env = ExecuteEnvironment(assets: assets(dir, lim), limits: lim, makeBody: BodyRef.memory)
    let r1 = rule(name: "rw", rows: [row(.host, .equals, tHost)], acts: [
      setH(.request, "X-Ex", "yes"), .rewriteStatus(.init(status: 201)),
      .rewriteBody(direction: .response, BAct(find: "old", replacement: "new")),
      .mark(.init(background: "#22AA44")), .comment(.init(mode: .append, text: "exec")),
      .breakpoint(direction: .request, mode: .headers),
    ])
    let snap = sn([r1])
    func runE(_ f: Flow) async throws -> ExecuteFlowResult { try await ExecuteEngine.run(f, snapshot: snap, environment: env) }
    #expect(ExecuteRuleSet.ruleCount(in: snap, scope: .allEnabled) == 1 && ExecuteRuleSet.snapshot(from: snap, scope: .items([r1.id])).rules.count == 1)
    var fl = flow(resH: [ct("text/plain")], resB: d("old payload"))
    let r = try await runE(fl)
    #expect(r.skipped == nil && r.notApplicableActions == 1 && r.overlay?.response?.status == 201 && r.overlay?.request?.headers.vs("X-Ex") == ["yes"])
    let runID = UUID()
    ExecuteWriter.apply(r, runID: runID, to: &fl)
    #expect(fl.executeOverlay?.response?.status == 201 && fl.comment == "exec" && fl.ruleMark?.background == "#22AA44")
    #expect(ExecuteWriter.undo(&fl, onlyRun: runID) && fl.executeOverlay == nil && fl.comment == nil && fl.ruleMark == nil)
    #expect(try await runE(flow(id: 2, st: .inProgress)).skipped == .inProgress)
    let sp = dir.sub("b.gz"), gz = gzip(d("pre-secret-token-suf"))
    try wr(gz, sp)
    let f1 = flow(id: 10, resH: [ct("text/plain"), HF("Content-Encoding", "gzip")], resRef: .file(sp, size: gz.count))
    let rep = await LiveMatcher.evaluateConcurrent(RCG(rows: [row(.responseBody, .contains, "secret-token")]), over: [f1, flow(id: 11, st: .inProgress, code: nil)])
    #expect(rep.matchedIDs == [10] && rep.scanned == 2 && rep.skippedLargeBodies == 0)
  }

  @Test func storageAssetsRepoAndPack() async throws {
    let root = try tmpD("store")
    defer { rm(root) }
    let lim = mkLim { ($0.ioChunkBytes, $0.assetFileBytes, $0.assetStoreBytes) = (64, 1024, 2048) }, bgt = bud(lim)
    let r1 = try bgt.reserve(category: .io, bytes: 100)
    try r1.extend(by: 50)
    #expect(r1.bytes == 150)
    r1.release()
    #expect(bgt.snapshot().reservedBytes == 0)
    let store = assets(root.sub("a"), lim, bgt), src = root.sub("s.txt")
    try wr(d(String(repeating: "abcdef", count: 30)), src)
    let a1 = try await store.importFile(src, displayName: "s.txt"), lease = try await store.lease(a1.id)
    #expect(try await lease.read(offset: 0, maxBytes: 12) == d("abcdefabcdef"))
    lease.cancel()
    let a2 = try await store.importStream(expectedSize: 10, displayName: "s.bin") { off, maxB in Data(repeating: 122, count: min(maxB, Int(10 - off))) }
    await store.commitReferences(try await store.prepareReferences([a1.id]))
    await store.discardImports([a2.id])
    #expect(await store.asset(a1.id) != nil)
    #expect(await store.asset(a2.id) == nil)
    func dp(_ s: String) -> DirSubpath { DirSubpath.resolve(pathAndQuery: s, prefix: "/static") }
    #expect(dp("/static/a/b.js?v=1") == .safe(["a", "b.js"]) && dp("/static/%2e%2e/sec") == .unsafe && dp("/static/.env") == .unsafe)
    let site = root.sub("site"), resv = store.directoryResolver()
    try wr(d("<h1>ok</h1>"), site.sub("index.html"))
    try fm.createSymbolicLink(at: site.sub("link.txt"), withDestinationURL: src)
    func rsv(_ p: [String], _ m: String = "GET", _ idx: Bool = false) async -> DirRes { await resv.resolve(root: site, subpath: .safe(p), method: m, servesIndex: idx) }
    if case .file(let l, let ct) = await rsv([], "GET", true) {
      #expect(ct == "text/html; charset=utf-8" && l.size == 11)
      l.cancel()
    } else { fail() }
    if case .notFound = await rsv(["link.txt"]) {} else { fail() }
    if case .methodNotAllowed = await rsv(["index.html"], "POST") {} else { fail() }
    func repoErr(_ f: () async throws -> Void) async -> RuleRepositoryError? {
      do { try await f() } catch let e as RuleRepositoryError { return e } catch { fail() }
      return nil
    }
    let dLim = Lim(), rp = repo(root.sub("r"), dLim)
    #expect(try await rp.load().revision == 0)
    let s1 = try await rp.save(groups: [], rules: [rule(name: "r1", acts: [.hide])], expectedRevision: 0)
    #expect(s1.revision == 1 && s1.rules.count == 1)
    if case .conflict(let cur) = await repoErr({ _ = try await rp.save(groups: [], rules: [], expectedRevision: 0) }) { #expect(cur.revision == 1) } else { fail() }
    let s2 = try await rp.installDefaultTemplates(dSet(), expectedRevision: 1)
    #expect(s2.groups.count == 9 && s2.rules.count == 29)
    let badDir = root.sub("bad")
    try wr(d("{bad"), badDir.sub("rules.json"))
    let badRp = repo(badDir, dLim)
    if case .unavailable(.corrupt) = await repoErr({ _ = try await badRp.load() }) {} else { fail() }
    let rst = try await badRp.resetUnreadableConfiguration()
    #expect(rst.backupName != nil && rst.snapshot.rules.isEmpty)
    let migDir = root.sub("mig"), id1 = UUID(), id2 = UUID(), aid = UUID()
    let v1 = """
    {"schemaVersion":1,"revision":1,"rules":[\
    {"id":"\(id1)","name":"1","enabled":true,"order":0,"matcher":{"hostPattern":"\(tWild)","path":{"any":{}}},"action":{"mapLocal":{"_0":{"assetID":"\(aid)","status":200,"headers":[]}}}},\
    {"id":"\(id2)","name":"2","enabled":true,"order":1,"matcher":{"hostPattern":"\(tHost)","path":{"any":{}}},"action":{"editHeaders":{"direction":"request","operations":[{"set":{"name":"X-A","value":"1"}}]}}}\
    ],"assets":[{"id":"\(aid)","size":0,"displayName":"a","importedAt":0}]}
    """
    try wr(d(v1), migDir.sub("rules.json"))
    let migRp = repo(migDir, dLim), migSnap = try await migRp.load()
    #expect(migSnap.migrationNotice != nil && migSnap.rules.count == 2)
    #expect((try await migRp.acknowledgeMigrationNotice()).migrationNotice?.acknowledged == true)
    let arch = try ZipArchive.open(try ZipArchive.write([("a.txt", d("hi")), ("d/b.txt", d("ok"))]), limits: dLim) { _ in 64_000 }
    #expect(try arch.contents(of: "a.txt") == d("hi") && arch.contents(of: "d/b.txt") == d("ok"))
    var badC = ZipE("c", d("abc")), sym = ZipE("s", d("t")), enc = ZipE("e", d("x"))
    (badC.crc, sym.by, sym.ext, enc.fl) = (0x12345678, 3 << 8, 0o120777 << 16, 1)
    let hostile = [
      mkZip([.init("../x", d("x"))]), mkZip([.init("d", d("1")), .init("d", d("2"))]), mkZip([badC]), mkZip([sym]), mkZip([enc]),
      mkZip([.init("b", Data(repeating: 0, count: 200_000), m: 8)]), (try ZipArchive.write([("a", d("x"))])) + d("ex"),
    ]
    let sLim = mkLim { ($0.packFileBytes, $0.packExpandedBytes, $0.packAssetBytes, $0.packEntries) = (1_000_000, 64_000, 32_000, 10) }
    for zBytes in hostile {
      do {
        let z = try ZipArchive.open(zBytes, limits: sLim) { _ in 32_000 }
        for e in z.entries { _ = try z.contents(of: e.name) }
        fail()
      } catch is ZipError {}
    }
    let pA = assets(root.sub("pa"), dLim), asset = try await pA.importStream(expectedSize: 4, displayName: "a.txt") { _, _ in d("test") }
    let g = RGrp(name: "T")
    let exp = try await RulePackExporter.export(groups: [g], rules: [
      rule(name: "f", gid: g.id, ord: 0, acts: [.returnFile(.init(assetID: asset.id, headers: []))]),
      rule(name: "bp", gid: g.id, ord: 1, acts: [.breakpoint(direction: .request, mode: .headers)]),
      rule(name: "dir", gid: g.id, ord: 2, acts: [.returnDirectory(.init(bookmark: Data([1]), displayName: "s"), pathPrefix: "/s")]),
    ], selection: [g.id], assets: pA, limits: dLim, appVersion: "1", now: t0)
    #expect(exp.ruleCount == 2 && exp.groupCount == 1 && exp.skipped.count == 1 && exp.skipped[0].reason == .directoryMapping)
    let pv = try RulePackReader.inspect(exp.data, limits: dLim)
    #expect(pv.rules.count == 2 && pv.assets.count == 1)
    #expect(try pv.assetData(pv.assets[0]) == d("test"))
    let plan = try RulePackTransform.plan(pv, into: sn([], rev: 0), wrapperName: "I", limits: dLim, breakpointsLive: false)
    #expect(plan.importedRuleCount == 2 && plan.breakpointRuleCount == 1 && plan.rules.first { $0.name == "bp" }?.enabled == false)
  }

  @Test func templatesAndTrafficPolicy() throws {
    let lim = Lim(), set = dSet(), dt = DefaultTemplateCatalog.self
    #expect(set.groups.count == 9 && set.rules.count == 28 && set.rootGroupID == UUID(uuidString: "E5D57F79-22A5-43CF-810D-B25D57CA71A6"))
    #expect(set.assets.count == 1 && set.assets[0].displayName == "example.dat")
    for r in set.rules {
      try r.validate()
      #expect(try JSONDecoder().decode(Rule.self, from: toJSON(r)) == r)
    }
    try sn(set.rules, set.groups).validateStructure(limits: lim)
    let ex = try dt.exampleResponse.parse().get()
    #expect(ex.response.status == 200 && ex.warnings.isEmpty && dt.logoDataURI.hasPrefix("data:image/svg+xml,") && RuleTpl.allCases.count == 15)
    for t in RuleTpl.allCases { try TplCatalog.rule(t, name: t.rawValue, note: "").validate() }
    func fe(_ h: String) -> TrafficFilterEntry { .init(matcher: RMat(hostPattern: h)) }
    let ad = "ad.ex.test", blk = fe(ad)
    let pol = TPol(allowEnabled: true, allowEntries: [fe(tWild)], blockEnabled: true, blockMode: .hide, blockEntries: [blk])
    try pol.validate()
    func adm(_ h: String, _ ex: Bool = false) -> TrafficAdmission { pol.admission(request: tgt(h), explicitSend: ex) }
    #expect(adm(ad) == .init(action: .block(entryID: blk.id), records: false, appliesRules: false, appliesNoCaching: false))
    #expect(adm(tHost).records && !adm("o.org").records && adm("o.org", true).records && pol.admission(connectHost: ad, port: 443).action == .block(entryID: blk.id))
    let enc = TrafficPolicyStorage.encode(pol), loaded = TrafficPolicyStorage.load(legacy: enc.legacy, extended: enc.extended)
    #expect(loaded.policy == pol && !loaded.keepsExtended && TrafficPolicyProvider(loaded.policy).current() == pol)
    for p in NetworkPreset.allCases { #expect(p.profile.problem == nil) }
    let net = NetworkConditions(enabled: true, global: .preset(.threeG), hostRules: [.init(hostPattern: "*.slow.test", port: 443, selection: .preset(.edge))])
    func nr(_ h: String) -> NetworkSelection? { net.resolve(host: h, port: 443)?.selection }
    #expect(nr("a.slow.test") == .preset(.edge) && nr("o.test") == .preset(.threeG))
    func shDelay(_ bps: Int?, _ loss: Double, _ draw: Double) -> Duration {
      var sh = TrafficShaper(.init(bytesPerSecond: bps, latency: .milliseconds(10), lossPercent: loss))
      return sh.delay(forChunkOf: 100, at: .zero, lossDraw: draw)
    }
    #expect(shDelay(1000, 0, 0.5) == .milliseconds(110) && shDelay(nil, 100, 0) >= .milliseconds(210))
  }
}
