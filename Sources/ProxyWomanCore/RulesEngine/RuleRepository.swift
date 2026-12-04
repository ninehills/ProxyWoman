import Darwin
import Foundation
import os

private typealias CfgProb = RuleConfigurationProblem
private typealias RepoErr = RuleRepositoryError
private typealias OF = OwnedFiles
private let repoLog = Logger(subsystem: "ProxyWoman", category: "RulesEngine"), tmpPre = ".rules-", bakPre = "rules.corrupt-"
private func cOk(_ c: Bool, _ e: CfgProb) throws { if !c { throw e } }
private func rOk(_ c: Bool, _ e: RepoErr) throws { if !c { throw e } }
private func stamp() -> String { Date().formatted(Date.ISO8601FormatStyle(dateSeparator: .omitted, timeSeparator: .omitted)) }
enum RStore {
  static let schemaVer = 4, legacySchemas = 1...3
  struct Configuration: Codable, Equatable {
    var schemaVersion = RStore.schemaVer, revision: UInt64, groups: [RGrp] = [], rules: [Rule], assets: [MAsset]
    var templatesInstalled = false, migrationNotice: MigrationNotice? = nil, templatesVersion: Int? = nil, templatesGroupID: UUID? = nil
    init(snapshot s: RSnap, assets: [MAsset]) {
      (revision, groups, rules, self.assets, templatesInstalled, migrationNotice, templatesVersion, templatesGroupID) = (
        s.revision, s.groups, s.rules, assets, s.templatesInstalled, s.migrationNotice, s.templatesVersion, s.templatesGroupID)
    }
    var snapshot: RSnap {
      .init(revision: revision, groups: groups, rules: rules, templatesInstalled: templatesInstalled, migrationNotice: migrationNotice, templatesVersion: templatesVersion, templatesGroupID: templatesGroupID)
    }
  }
  enum Contents { case current(Configuration), migrated(Configuration, encoded: Data, fromSchema: Int) }
  private struct Probe: Decodable { var schemaVersion: Int }
  private struct LegacyCfg: Decodable { var schemaVersion: Int, revision: UInt64, rules: [LegRule], assets: [MAsset] }
  static func read(_ data: Data, _ lim: Lim) throws -> Contents {
    let dec = JSONDecoder()
    guard let pr = try? dec.decode(Probe.self, from: data) else { throw CfgProb.corrupt }
    if pr.schemaVersion == schemaVer {
      guard let cfg = try? dec.decode(Configuration.self, from: data) else { throw CfgProb.unsupportedSchema }
      try checkCfg(cfg, lim)
      return .current(cfg)
    }
    try cOk(legacySchemas.contains(pr.schemaVersion), .unsupportedSchema)
    guard let leg = try? dec.decode(LegacyCfg.self, from: data) else { throw CfgProb.corrupt }
    let rs = leg.rules, as_ = leg.assets, mapped = Set(rs.compactMap { if case .mapLocal(let l) = $0.action { l.assetID } else { nil } })
    try cOk(leg.revision < UInt64.max - 1 && rs.allSatisfy { (try? $0.validate(limits: lim)) != nil }
      && soundAssets(as_, lim) && mapped.isSubset(of: Set(as_.map(\.id))), .corrupt)
    let ord = rs.enumerated().sorted { ($0.element.order, $0.offset) < ($1.element.order, $1.offset) }.map(\.element)
    var sel = PairCap(lim.migrationNoticePairs)
    MigAnalyze.eachPair(in: ord) { sel.add($0) }
    var cfg = Configuration(snapshot: .init(revision: leg.revision + 1, rules: ord.map(Rule.init(migrating:)).mapMut { i, r in r.order = i }), assets: as_)
    try checkCfg(cfg, lim)
    let enc = try fitCfg(&cfg, sel, leg.schemaVersion, lim)
    guard let back = try? dec.decode(Configuration.self, from: enc), (try? checkCfg(back, lim)) != nil else {
      repoLog.error("migrated rules read-back failed")
      throw CfgProb.migrationFailed
    }
    return .migrated(cfg, encoded: enc, fromSchema: leg.schemaVersion)
  }
  static func encode(_ cfg: Configuration) throws -> Data { try toJSON(cfg) }
  static func refAssets(_ rules: [Rule]) -> Set<UUID> {
    Set(rules.flatMap(\.actions).compactMap { if case .returnFile(let f) = $0.kind { f.assetID } else { nil } })
  }
}
private func checkCfg(_ cfg: RStore.Configuration, _ lim: Lim) throws {
  try cOk(cfg.revision < UInt64.max && cfg.rules.allSatisfy { (try? $0.validate(limits: lim)) != nil }
    && (try? cfg.snapshot.chkStruct(lim)) != nil
    && RStore.refAssets(cfg.rules).isSubset(of: Set(cfg.assets.map(\.id)))
    && soundAssets(cfg.assets, lim) && (cfg.migrationNotice?.omittedPairCount ?? 0) >= 0, .corrupt)
}
private func soundAssets(_ a: [MAsset], _ lim: Lim) -> Bool { a.allSatisfy { $0.size >= 0 && $0.displayName.u8n <= lim.fieldBytes } && Set(a.map(\.id)).count == a.count }
private func fitCfg(_ cfg: inout RStore.Configuration, _ sel0: PairCap, _ from: Int, _ lim: Lim) throws -> Data {
  var sel = sel0
  while true {
    cfg.migrationNotice = sel.tot == 0 ? nil : .init(report: .init(pairs: sel.list), migratedFromSchema: from, omittedPairCount: sel.omitted)
    guard let d = try? RStore.encode(cfg) else { throw CfgProb.corrupt }
    if d.count <= lim.configBytes { return d }
    let listed = sel.list
    guard let s0 = listed.first else { throw CfgProb.tooLarge }
    let per = (try? JSONEncoder().encode(s0).count + 1) ?? 1
    sel = sel.cap(max(0, listed.count - max(1, (d.count - lim.configBytes + per - 1) / per)))
  }
}
private struct PairCap {
  private struct K: Hashable { var id: UUID, cls: MigrationChangeClass }
  let lim: Int
  var tot = 0
  private var firsts: [(Int, MigrationPair)] = [], rest: [(Int, MigrationPair)] = [], seen = Set<K>()
  init(_ lim: Int) { self.lim = max(0, lim) }
  mutating func add(_ p: MigrationPair) {
    let seq = tot
    tot += 1
    if seen.insert(.init(id: p.lowerRuleID, cls: p.changeClass)).inserted {
      guard firsts.count < lim else { return }
      firsts.append((seq, p))
      if firsts.count + rest.count > lim { rest.removeLast() }
    } else if firsts.count + rest.count < lim { rest.append((seq, p)) }
  }
  var list: [MigrationPair] { (firsts + rest).sorted { $0.0 < $1.0 }.map(\.1) }
  var omitted: Int { tot - firsts.count - rest.count }
  func cap(_ n: Int) -> Self {
    var nxt = Self(min(lim, n))
    for p in list { nxt.add(p) }
    nxt.tot = tot
    return nxt
  }
}
public enum RuleConfigurationProblem: String, Sendable, Error, Equatable {
  case corrupt, unsupportedSchema, tooLarge, unreadable, migrationFailed
  var allowsReset: Bool { self == .corrupt || self == .tooLarge || self == .unreadable }
}
public enum RuleRepositoryError: Sendable, Error, Equatable {
  case conflict(current: RuleSnapshot), unavailable(RuleConfigurationProblem), notLoaded
  case invalidRule(index: Int, RuleValidationError), unknownAsset(UUID), configurationTooLarge
  case revisionExhausted, storage(OwnedFileError), configurationReadable, backupFailed(OwnedFileError)
}
public struct RuleConfigurationReset: Sendable, Equatable { var snapshot: RSnap, backupName: String? = nil }
public actor RuleRepository {
  enum Stage: Equatable { case write, sync, rename, backup }
  static let fileName = "rules.json"
  nonisolated let provider: RuleSnapshotProvider
  private let dir: URL, assets: ManagedAssetStore, lim: Lim, runner: OFRun, fault: @Sendable (Stage) throws -> Void
  private var cur: RSnap, stored: [MAsset] = [], prob: CfgProb?, loaded = false, busy = false, waiters: [CheckedContinuation<Void, Never>] = []
  init(directory: URL, assets: ManagedAssetStore, limits: Lim, fault: @escaping @Sendable (Stage) throws -> Void = { _ in }) {
    let s0 = RSnap(revision: 0, rules: [])
    (dir, self.assets, lim, self.fault, cur) = (directory, assets, limits, fault, s0)
    (runner, provider) = (OwnedFileRunners.serialQueue(label: "proxywoman.rule-repository"), RuleSnapshotProvider(s0))
  }
  private func serialized<T>(_ body: () async throws -> T) async rethrows -> T {
    if busy { await withCheckedContinuation { waiters.append($0) } } else { busy = true }
    defer { if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() } }
    return try await body()
  }
  func load() async throws -> RSnap {
    try await serialized {
      let found: (RStore.Contents, FileID)?
      do { found = try await OF.run(on: runner) { [dir, lim] in try readCfg(dir, lim.configBytes).map { (try RStore.read($0.0, lim), $0.1) } } }
      catch let p as CfgProb {
        prob = p
        throw RepoErr.unavailable(p)
      }
      guard let (ct, idn) = found else { return await adopt(.init(snapshot: .init(revision: 0, rules: []), assets: [])) }
      switch ct {
      case .current(let cfg): return await adopt(cfg)
      case .migrated(let cfg, let enc, let from):
        do {
          let name = "rules.v\(from)-backup-\(stamp())-\(UUID().uuidString).json"
          try req(try await OF.run(on: runner) { [dir, lim, assets, fault] in try backUp(dir, name, lim.ioChunkBytes, assets.bodyBudgets, idn, fault) }, OFErr(.sourceChanged))
          try await write(enc)
        } catch {
          repoLog.error("rule migration from schema \(from) failed: \(String(describing: error), privacy: .public)")
          prob = .migrationFailed
          throw RepoErr.unavailable(.migrationFailed)
        }
        return await adopt(cfg)
      }
    }
  }
  func save(groups: [RGrp], rules: [Rule], expectedRevision: UInt64) async throws -> RSnap {
    try await serialized {
      try canSave(expectedRevision)
      return try await commit(groups, rules)
    }
  }
  func installDefaultTemplates(_ set: DefaultTemplateSet, legacy: LegacyTemplateTexts? = nil, expectedRevision: UInt64) async throws -> RSnap {
    try await serialized {
      try canSave(expectedRevision)
      if let v = cur.templatesVersion, v >= set.version { return cur }
      let gs = cur.groups, rs = cur.rules
      let rep = legacy.map { Set(TplCatalog.untouchedLegacyGroupIDs(groups: gs, rules: rs, texts: $0)) } ?? []
      let kG = gs.filter { !rep.contains($0.id) }, kR = rs.filter { $0.groupID.map { !rep.contains($0) } ?? true }
      let topMax = (kG.filter { $0.parentID == nil }.map(\.order) + kR.filter { $0.groupID == nil }.map(\.order)).max() ?? -1
      let rOrd = gs.filter { rep.contains($0.id) }.map(\.order).min() ?? (topMax + 1)
      var impIDs: [UUID: UUID] = [:]
      for a in set.assets {
        let d = a.data
        if let imp = try? await assets.importStream(expectedSize: Int64(d.count), displayName: a.displayName, read: { d.subdata(in: Int($0)..<min(d.count, Int($0) + $1)) }) {
          impIDs[a.placeholderID] = imp.id
        }
      }
      let ph = Set(set.assets.map(\.placeholderID))
      let addR: [Rule] = set.rules.compactMap { orig in
        var r = orig
        for i in r.actions.indices {
          if case .returnFile(var f) = r.actions[i].kind, ph.contains(f.assetID) {
            guard let id = impIDs[f.assetID] else { return nil }
            f.assetID = id
            r.actions[i].kind = .returnFile(f)
          }
        }
        return r
      }
      let addG = set.groups.mapMut { _, g in if g.id == set.rootGroupID { (g.parentID, g.order) = (nil, rOrd) } }
      let cand = RSnap(revision: cur.revision, groups: kG + addG, rules: kR + addR), imps = Set(impIDs.values)
      if kR.count + addR.count <= max(lim.ruleCount, rs.count),
        addR.allSatisfy({ (try? $0.validate(limits: lim)) != nil }),
        (try? cand.chkStruct(lim)) != nil
      {
        do { return try await commit(cand.groups, cand.rules, (set.version, set.rootGroupID)) }
        catch RepoErr.configurationTooLarge {}
        catch {
          await assets.discardImports(imps)
          throw error
        }
      }
      await assets.discardImports(imps)
      return try await commit(gs, rs, (set.version, nil))
    }
  }
  func acknowledgeMigrationNotice() async throws -> RSnap {
    try await serialized {
      if let prob { throw RepoErr.unavailable(prob) }
      try rOk(loaded, .notLoaded)
      guard var n = cur.migrationNotice, !n.acknowledged else { return cur }
      n.acknowledged = true
      var nxt = cur
      nxt.migrationNotice = n
      return try await persist(nxt, stored)
    }
  }
  func resetUnreadableConfiguration() async throws -> RuleConfigurationReset {
    try await serialized {
      guard let prob else { throw loaded ? RepoErr.configurationReadable : .notLoaded }
      try rOk(prob.allowsReset, .unavailable(prob))
      try rOk(cur.revision < UInt64.max - 1, .revisionExhausted)
      let bak = bakPre + stamp() + "-" + UUID().uuidString + ".json", ok: Bool
      do { ok = try await OF.run(on: runner) { [dir, lim, assets, fault] in try backUp(dir, bak, lim.ioChunkBytes, assets.bodyBudgets, nil, fault) } }
      catch let e as OFErr { throw RepoErr.backupFailed(e) }
      let nxt = RSnap(revision: cur.revision + 1, rules: [])
      try await write(try RStore.encode(.init(snapshot: nxt, assets: [])))
      await assets.restorePersisted([])
      (self.prob, loaded, cur, stored) = (nil, true, nxt, [])
      provider.publish(nxt)
      return .init(snapshot: nxt, backupName: ok ? bak : nil)
    }
  }
  private func adopt(_ cfg: RStore.Configuration) async -> RSnap {
    await assets.restorePersisted(cfg.assets)
    await assets.sweepOrphans()
    _ = try? await OF.run(on: runner) { [dir] in OF.sweep(dir) { OF.isUUIDName($0, prefix: tmpPre) } }
    (prob, loaded, cur, stored) = (nil, true, cfg.snapshot, cfg.assets)
    provider.publish(cur)
    return cur
  }
  private func canSave(_ exp: UInt64) throws {
    if let prob { throw RepoErr.unavailable(prob) }
    try rOk(loaded, .notLoaded)
    try rOk(exp == cur.revision, .conflict(current: cur))
    try rOk(cur.revision < UInt64.max - 1, .revisionExhausted)
  }
  private func persist(_ nxt: RSnap, _ recs: [MAsset]) async throws -> RSnap {
    let d = try RStore.encode(.init(snapshot: nxt, assets: recs))
    try rOk(d.count <= lim.configBytes, .configurationTooLarge)
    try await write(d)
    (cur, stored) = (nxt, recs)
    provider.publish(nxt)
    return nxt
  }
  private func commit(_ groups: [RGrp], _ rules: [Rule], _ t: (v: Int, gid: UUID?)? = nil) async throws -> RSnap {
    for (i, r) in rules.enumerated() {
      do { try r.validate(limits: lim) } catch let e as ValErr { throw RepoErr.invalidRule(index: i, e) }
    }
    let nxt = RSnap(
      revision: cur.revision + 1, groups: groups, rules: rules,
      templatesInstalled: cur.templatesInstalled || t != nil, migrationNotice: cur.migrationNotice,
      templatesVersion: t?.v ?? cur.templatesVersion, templatesGroupID: t.map(\.gid) ?? cur.templatesGroupID)
    let cap = max(lim.ruleCount, cur.rules.count)
    do { try nxt.chkStruct(lim, rules.count > cap) }
    catch let e as ValErr { throw RepoErr.invalidRule(index: e.code == .tooManyRules ? cap : 0, e) }
    let ref = RStore.refAssets(rules), ids = ref.sorted { $0.uuidString < $1.uuidString }, tok: UUID
    do { tok = try await assets.prepareReferences(ref) } catch {
      for id in ids where await assets.asset(id) == nil { throw RepoErr.unknownAsset(id) }
      throw error
    }
    do {
      var recs: [MAsset] = []
      for id in ids {
        guard let a = await assets.asset(id) else { throw RepoErr.unknownAsset(id) }
        recs.append(a)
      }
      let saved = try await persist(nxt, recs)
      await assets.commitReferences(tok)
      return saved
    } catch {
      await assets.rollbackReferences(tok)
      throw error
    }
  }
  private func write(_ d: Data) async throws {
    let tmp = tmpPre + UUID().uuidString
    do {
      try await OF.run(on: runner) { [dir, fault] in
        try OF.atomicWrite(tmp, Self.fileName, dir, { fd in
          try fault(.write)
          try d.withUnsafeBytes { try OF.writeAll(fd, $0) }
        }, { try fault(.sync) }, { try fault(.rename) })
      }
    } catch let e as OFErr { throw RepoErr.storage(e) }
  }
}
private func readCfg(_ dir: URL, _ lim: Int) throws -> (Data, FileID)? {
  let o: (descriptor: Int32, identity: FileID)
  do { o = try OF.openOwned(RuleRepository.fileName, in: dir) }
  catch let e as OFErr where e.errno == ENOENT { return nil }
  catch { throw CfgProb.unreadable }
  defer { close(o.descriptor) }
  try cOk(o.identity.size <= Int64(lim), .tooLarge)
  var d = Data(count: Int(o.identity.size))
  do { try d.withUnsafeMutableBytes { try OF.preadExact(o.descriptor, $0, 0) } }
  catch { throw CfgProb.unreadable }
  return (d, o.identity)
}
private func backUp(_ dir: URL, _ name: String, _ chunk: Int, _ budgets: OFBud, _ exp: FileID?, _ fault: @Sendable (RuleRepository.Stage) throws -> Void) throws -> Bool {
  let src: (descriptor: Int32, identity: FileID)
  do { src = try OF.openOwned(RuleRepository.fileName, in: dir) }
  catch let e as OFErr where e.errno == ENOENT { return false }
  defer { close(src.descriptor) }
  if let exp { try req(src.identity == exp, OFErr(.sourceChanged)) }
  guard let st = fStat(src.descriptor) else { throw OFErr(.ioFailure, errno: errno) }
  try req(isOwned(st, S_IFREG), OFErr(.notRegularFile))
  let out = try OF.createExclusive(name, in: dir)
  var kept = false
  defer {
    close(out)
    if !kept { OF.unlinkOwned(name, in: dir) }
  }
  try OF.copyContents(src.descriptor, src.identity, out, dir, chunk, budgets)
  try fault(.backup)
  try OF.sync(out, full: true)
  kept = true
  try? OF.syncDir(dir, full: true)
  return true
}
