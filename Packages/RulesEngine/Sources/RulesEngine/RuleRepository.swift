import Darwin
import Foundation
import os

enum RuleStorage {
    static let currentSchema = 4, legacySchemas: ClosedRange<Int> = 1...3
    private static let log = Logger(subsystem: "ProxyWoman", category: "RulesEngine")

    struct Configuration: Codable, Equatable, Sendable {
        var schemaVersion: Int
        var revision: UInt64
        var groups: [RuleGroup]
        var rules: [Rule]
        var assets: [ManagedAsset]
        var templatesInstalled: Bool
        var migrationNotice: MigrationNotice?
        var templatesVersion: Int?
        var templatesGroupID: UUID?

        init(snapshot: RuleSnapshot, assets: [ManagedAsset]) {
            (schemaVersion, revision, groups, rules, self.assets, templatesInstalled, migrationNotice, templatesVersion, templatesGroupID) = (
                RuleStorage.currentSchema, snapshot.revision, snapshot.groups, snapshot.rules, assets,
                snapshot.templatesInstalled, snapshot.migrationNotice, snapshot.templatesVersion, snapshot.templatesGroupID)
        }

        var snapshot: RuleSnapshot {
            RuleSnapshot(
                revision: revision, groups: groups, rules: rules, templatesInstalled: templatesInstalled,
                migrationNotice: migrationNotice, templatesVersion: templatesVersion, templatesGroupID: templatesGroupID)
        }
    }

    enum Contents: Sendable { case current(Configuration), migrated(Configuration, encoded: Data, fromSchema: Int) }
    private struct SchemaProbe: Decodable { var schemaVersion: Int }
    private struct LegacyConfiguration: Decodable {
        var schemaVersion: Int
        var revision: UInt64
        var rules: [LegacyRule]
        var assets: [ManagedAsset]
    }

    static func read(_ data: Data, limits: RulesLimits) throws -> Contents {
        let decoder = JSONDecoder()
        guard let probe = try? decoder.decode(SchemaProbe.self, from: data) else { throw RuleConfigurationProblem.corrupt }
        if probe.schemaVersion == currentSchema {
            guard let cfg = try? decoder.decode(Configuration.self, from: data) else { throw RuleConfigurationProblem.unsupportedSchema }
            try check(cfg, limits: limits)
            return .current(cfg)
        }
        guard legacySchemas.contains(probe.schemaVersion) else { throw RuleConfigurationProblem.unsupportedSchema }
        guard let legacy = try? decoder.decode(LegacyConfiguration.self, from: data) else { throw RuleConfigurationProblem.corrupt }
        return try migrate(legacy, limits: limits)
    }

    static func encode(_ configuration: Configuration) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return try enc.encode(configuration)
    }

    static func referencedAssets(_ rules: [Rule]) -> Set<UUID> {
        Set(rules.flatMap(\.actions).compactMap { if case .returnFile(let f) = $0.kind { f.assetID } else { nil } })
    }

    private static func check(_ cfg: Configuration, limits: RulesLimits) throws {
        guard cfg.revision < UInt64.max, cfg.rules.allSatisfy({ (try? $0.validate(limits: limits)) != nil }),
            (try? cfg.snapshot.validateStructure(limits: limits, enforcingRuleCount: false)) != nil,
            referencedAssets(cfg.rules).isSubset(of: Set(cfg.assets.map(\.id))),
            assetsAreSound(cfg.assets, limits: limits), (cfg.migrationNotice?.omittedPairCount ?? 0) >= 0
        else { throw RuleConfigurationProblem.corrupt }
    }

    private static func assetsAreSound(_ assets: [ManagedAsset], limits: RulesLimits) -> Bool {
        assets.allSatisfy { $0.size >= 0 && $0.displayName.utf8.count <= limits.fieldBytes } && Set(assets.map(\.id)).count == assets.count
    }

    private static func migrate(_ legacy: LegacyConfiguration, limits: RulesLimits) throws -> Contents {
        let mapped = Set(legacy.rules.compactMap { if case .mapLocal(let l) = $0.action { l.assetID } else { nil } })
        guard legacy.revision < UInt64.max - 1, legacy.rules.allSatisfy({ (try? $0.validate(limits: limits)) != nil }),
            assetsAreSound(legacy.assets, limits: limits), mapped.isSubset(of: Set(legacy.assets.map(\.id)))
        else { throw RuleConfigurationProblem.corrupt }
        let ordered = legacy.rules.enumerated().sorted { ($0.element.order, $0.offset) < ($1.element.order, $1.offset) }.map(\.element)
        var sel = NoticePairSelection(limit: limits.migrationNoticePairs)
        MigrationAnalyzer.forEachPair(in: ordered) { sel.add($0) }
        let rules = ordered.enumerated().map { pos, rule -> Rule in
            var m = Rule(migrating: rule)
            m.order = pos
            return m
        }
        var cfg = Configuration(snapshot: RuleSnapshot(revision: legacy.revision + 1, rules: rules), assets: legacy.assets)
        try check(cfg, limits: limits)
        let encoded = try fit(&cfg, selection: sel, fromSchema: legacy.schemaVersion, limits: limits)
        try verifyReadBack(encoded, limits: limits)
        return .migrated(cfg, encoded: encoded, fromSchema: legacy.schemaVersion)
    }

    static func verifyReadBack(_ encoded: Data, limits: RulesLimits) throws {
        guard let decoded = try? JSONDecoder().decode(Configuration.self, from: encoded), (try? check(decoded, limits: limits)) != nil else {
            log.error("the migrated rules did not read back; nothing was written")
            throw RuleConfigurationProblem.migrationFailed
        }
    }

    private static func fit(_ cfg: inout Configuration, selection: NoticePairSelection, fromSchema: Int, limits: RulesLimits) throws -> Data {
        var sel = selection
        while true {
            cfg.migrationNotice = sel.total == 0 ? nil : MigrationNotice(report: MigrationReport(pairs: sel.listed), migratedFromSchema: fromSchema, acknowledged: false, omittedPairCount: sel.omitted)
            guard let data = try? encode(cfg) else { throw RuleConfigurationProblem.corrupt }
            if data.count <= limits.configBytes { return data }
            let listed = sel.listed
            guard let sample = listed.first else { throw RuleConfigurationProblem.tooLarge }
            let perPair = (try? JSONEncoder().encode(sample).count + 1) ?? 1
            sel = sel.keeping(atMost: max(0, listed.count - max(1, (data.count - limits.configBytes + perPair - 1) / perPair)))
        }
    }
}

struct NoticePairSelection {
    private struct Named: Hashable {
        var lowerRuleID: UUID
        var changeClass: MigrationChangeClass
    }
    let limit: Int
    private(set) var total = 0
    private var firsts: [(Int, MigrationPair)] = [], others: [(Int, MigrationPair)] = [], named = Set<Named>()

    init(limit: Int) { self.limit = max(0, limit) }

    mutating func add(_ pair: MigrationPair) {
        let seq = total
        total += 1
        if named.insert(Named(lowerRuleID: pair.lowerRuleID, changeClass: pair.changeClass)).inserted {
            guard firsts.count < limit else { return }
            firsts.append((seq, pair))
            if firsts.count + others.count > limit { others.removeLast() }
        } else if firsts.count + others.count < limit { others.append((seq, pair)) }
    }

    var listed: [MigrationPair] { (firsts + others).sorted { $0.0 < $1.0 }.map(\.1) }
    var omitted: Int { total - firsts.count - others.count }

    func keeping(atMost smaller: Int) -> NoticePairSelection {
        var narrower = NoticePairSelection(limit: min(limit, smaller))
        for p in listed { narrower.add(p) }
        narrower.total = total
        return narrower
    }
}

public enum RuleConfigurationProblem: String, Error, Sendable, Equatable {
    case corrupt, unsupportedSchema, tooLarge, unreadable, migrationFailed
    public var allowsReset: Bool { self == .corrupt || self == .tooLarge || self == .unreadable }
}

public enum RuleRepositoryError: Error, Sendable, Equatable {
    case conflict(current: RuleSnapshot), unavailable(RuleConfigurationProblem), notLoaded
    case invalidRule(index: Int, RuleValidationError), unknownAsset(UUID), configurationTooLarge
    case revisionExhausted, storage(OwnedFileError), configurationReadable, backupFailed(OwnedFileError)
}

public struct RuleConfigurationReset: Sendable, Equatable {
    public var snapshot: RuleSnapshot
    public var backupName: String?
    public init(snapshot: RuleSnapshot, backupName: String?) { (self.snapshot, self.backupName) = (snapshot, backupName) }
}

public actor RuleRepository {
    package enum Stage: Sendable, Equatable { case write, sync, rename, backup }
    static let fileName = "rules.json"
    private static let tempPrefix = ".rules-", backupPrefix = "rules.corrupt-"
    private static let log = Logger(subsystem: "ProxyWoman", category: "RulesEngine")

    public nonisolated let provider: RuleSnapshotProvider
    private let directory: URL, assets: ManagedAssetStore, limits: RulesLimits, runner: OwnedFileRunner, fault: @Sendable (Stage) throws -> Void
    private var current: RuleSnapshot, storedAssets: [ManagedAsset] = [], problem: RuleConfigurationProblem?
    private var loaded = false, busy = false, waiters: [CheckedContinuation<Void, Never>] = []

    public init(directory: URL, assets: ManagedAssetStore, limits: RulesLimits) {
        self.init(directory: directory, assets: assets, limits: limits, fault: { _ in })
    }

    package init(directory: URL, assets: ManagedAssetStore, limits: RulesLimits, fault: @escaping @Sendable (Stage) throws -> Void) {
        let initial = RuleSnapshot(revision: 0, rules: [])
        (self.directory, self.assets, self.limits, self.fault, self.current) = (directory, assets, limits, fault, initial)
        self.runner = OwnedFileRunners.serialQueue(label: "proxywoman.rule-repository")
        self.provider = RuleSnapshotProvider(initial)
    }

    public func load() async throws -> RuleSnapshot {
        await enter()
        defer { leave() }
        let directory = self.directory, limits = self.limits
        let found: (contents: RuleStorage.Contents, identity: RegularFileIdentity)?
        do {
            found = try await OwnedFiles.run(on: runner) {
                guard let file = try Self.readConfiguration(in: directory, limit: limits.configBytes) else { return nil }
                return (try RuleStorage.read(file.data, limits: limits), file.identity)
            }
        } catch let p as RuleConfigurationProblem {
            self.problem = p
            throw RuleRepositoryError.unavailable(p)
        }
        guard let found else { return await adopt(RuleStorage.Configuration(snapshot: RuleSnapshot(revision: 0, rules: []), assets: [])) }
        switch found.contents {
        case .current(let cfg): return await adopt(cfg)
        case .migrated(let cfg, let encoded, let fromSchema):
            do {
                let name = "rules.v\(fromSchema)-backup-\(Self.backupStamp(Date()))-\(UUID().uuidString).json"
                let dir = self.directory, fault = self.fault, budgets = assets.bodyBudgets, chunk = limits.ioChunkBytes
                guard try await OwnedFiles.run(on: runner, {
                    try Self.backUpConfiguration(in: dir, as: name, chunkBytes: chunk, budgets: budgets, expected: found.identity, fault: fault)
                }) else { throw OwnedFileError(.sourceChanged) }
                try await write(encoded)
            } catch {
                Self.log.error("rule migration from schema \(fromSchema) failed: \(Self.migrationFailureKind(error), privacy: .public)")
                problem = .migrationFailed
                throw RuleRepositoryError.unavailable(.migrationFailed)
            }
            return await adopt(cfg)
        }
    }

    package static func migrationFailureKind(_ error: any Error) -> String {
        func desc(_ e: OwnedFileError) -> String { e.errno.map { "\(e.code.rawValue) errno=\($0)" } ?? e.code.rawValue }
        switch error {
        case let e as OwnedFileError: return desc(e)
        case RuleRepositoryError.storage(let e): return "storage " + desc(e)
        default: return String(describing: type(of: error))
        }
    }

    public func save(groups: [RuleGroup], rules: [Rule], expectedRevision: UInt64) async throws -> RuleSnapshot {
        await enter()
        defer { leave() }
        try checkSaveable(expectedRevision: expectedRevision)
        return try await commit(groups: groups, rules: rules)
    }

    public func installDefaultTemplates(_ set: DefaultTemplateSet, legacy: LegacyTemplateTexts? = nil, expectedRevision: UInt64) async throws -> RuleSnapshot {
        await enter()
        defer { leave() }
        try checkSaveable(expectedRevision: expectedRevision)
        if let stored = current.templatesVersion, stored >= set.version { return current }
        let replaced = legacy.map { Set(RuleTemplateCatalog.untouchedLegacyGroupIDs(groups: current.groups, rules: current.rules, texts: $0)) } ?? []
        let keptGroups = current.groups.filter { !replaced.contains($0.id) }
        let keptRules = current.rules.filter { $0.groupID.map { !replaced.contains($0) } ?? true }
        let rootOrders = keptGroups.filter { $0.parentID == nil }.map(\.order) + keptRules.filter { $0.groupID == nil }.map(\.order)
        let rootOrder = current.groups.filter { replaced.contains($0.id) }.map(\.order).min() ?? ((rootOrders.max() ?? -1) + 1)

        var importedIDs: [UUID: UUID] = [:]
        for asset in set.assets {
            let data = asset.data
            if let imported = try? await assets.importStream(expectedSize: Int64(data.count), displayName: asset.displayName, read: { off, maxBytes in
                data.subdata(in: Int(off)..<min(data.count, Int(off) + maxBytes))
            }) { importedIDs[asset.placeholderID] = imported.id }
        }
        let placeholders = Set(set.assets.map(\.placeholderID))
        let addedRules: [Rule] = set.rules.compactMap { original in
            var rule = original
            for i in rule.actions.indices {
                if case .returnFile(var file) = rule.actions[i].kind, placeholders.contains(file.assetID) {
                    guard let id = importedIDs[file.assetID] else { return nil }
                    file.assetID = id
                    rule.actions[i].kind = .returnFile(file)
                }
            }
            return rule
        }
        var addedGroups = set.groups
        for i in addedGroups.indices where addedGroups[i].id == set.rootGroupID { (addedGroups[i].parentID, addedGroups[i].order) = (nil, rootOrder) }
        let candidate = RuleSnapshot(revision: current.revision, groups: keptGroups + addedGroups, rules: keptRules + addedRules)
        let fits = keptRules.count + addedRules.count <= max(limits.ruleCount, current.rules.count)
            && addedRules.allSatisfy { (try? $0.validate(limits: limits)) != nil }
            && (try? candidate.validateStructure(limits: limits, enforcingRuleCount: false)) != nil
        let imports = Set(importedIDs.values)
        if fits {
            do { return try await commit(groups: candidate.groups, rules: candidate.rules, templates: (set.version, set.rootGroupID)) }
            catch RuleRepositoryError.configurationTooLarge {}
            catch {
                await assets.discardImports(imports)
                throw error
            }
        }
        await assets.discardImports(imports)
        return try await commit(groups: current.groups, rules: current.rules, templates: (set.version, nil))
    }

    public func acknowledgeMigrationNotice() async throws -> RuleSnapshot {
        await enter()
        defer { leave() }
        if let problem { throw RuleRepositoryError.unavailable(problem) }
        guard loaded else { throw RuleRepositoryError.notLoaded }
        guard var notice = current.migrationNotice, !notice.acknowledged else { return current }
        notice.acknowledged = true
        var next = current
        next.migrationNotice = notice
        let data = try RuleStorage.encode(RuleStorage.Configuration(snapshot: next, assets: storedAssets))
        guard data.count <= limits.configBytes else { throw RuleRepositoryError.configurationTooLarge }
        try await write(data)
        current = next
        provider.publish(next)
        return next
    }

    public func resetUnreadableConfiguration() async throws -> RuleConfigurationReset {
        await enter()
        defer { leave() }
        guard let problem else { throw loaded ? RuleRepositoryError.configurationReadable : .notLoaded }
        guard problem.allowsReset else { throw RuleRepositoryError.unavailable(problem) }
        guard current.revision < UInt64.max - 1 else { throw RuleRepositoryError.revisionExhausted }
        let backupName = Self.backupPrefix + Self.backupStamp(Date()) + "-" + UUID().uuidString + ".json"
        let directory = self.directory, fault = self.fault, budgets = assets.bodyBudgets, chunk = limits.ioChunkBytes
        let backedUp: Bool
        do {
            backedUp = try await OwnedFiles.run(on: runner) {
                try Self.backUpConfiguration(in: directory, as: backupName, chunkBytes: chunk, budgets: budgets, expected: nil, fault: fault)
            }
        } catch let error as OwnedFileError { throw RuleRepositoryError.backupFailed(error) }
        let next = RuleSnapshot(revision: current.revision + 1, rules: [])
        try await write(try RuleStorage.encode(RuleStorage.Configuration(snapshot: next, assets: [])))
        await assets.restorePersisted([])
        (self.problem, loaded, current, storedAssets) = (nil, true, next, [])
        provider.publish(next)
        return RuleConfigurationReset(snapshot: next, backupName: backedUp ? backupName : nil)
    }

    private func adopt(_ cfg: RuleStorage.Configuration) async -> RuleSnapshot {
        await assets.restorePersisted(cfg.assets)
        await assets.sweepOrphans()
        let dir = self.directory
        _ = try? await OwnedFiles.run(on: runner) { OwnedFiles.sweep(dir) { OwnedFiles.isUUIDName($0, prefix: Self.tempPrefix) } }
        (problem, loaded, current, storedAssets) = (nil, true, cfg.snapshot, cfg.assets)
        provider.publish(current)
        return current
    }

    private func checkSaveable(expectedRevision: UInt64) throws {
        if let problem { throw RuleRepositoryError.unavailable(problem) }
        guard loaded else { throw RuleRepositoryError.notLoaded }
        guard expectedRevision == current.revision else { throw RuleRepositoryError.conflict(current: current) }
        guard current.revision < UInt64.max - 1 else { throw RuleRepositoryError.revisionExhausted }
    }

    private func commit(groups: [RuleGroup], rules: [Rule], templates: (version: Int, groupID: UUID?)? = nil) async throws -> RuleSnapshot {
        for (i, rule) in rules.enumerated() {
            do { try rule.validate(limits: limits) } catch let err as RuleValidationError { throw RuleRepositoryError.invalidRule(index: i, err) }
        }
        let next = RuleSnapshot(
            revision: current.revision + 1, groups: groups, rules: rules,
            templatesInstalled: current.templatesInstalled || templates != nil, migrationNotice: current.migrationNotice,
            templatesVersion: templates?.version ?? current.templatesVersion, templatesGroupID: templates.map(\.groupID) ?? current.templatesGroupID)
        let cap = max(limits.ruleCount, current.rules.count)
        do { try next.validateStructure(limits: limits, enforcingRuleCount: rules.count > cap) }
        catch let err as RuleValidationError { throw RuleRepositoryError.invalidRule(index: err.code == .tooManyRules ? cap : 0, err) }
        let referenced = RuleStorage.referencedAssets(rules), sortedIDs = referenced.sorted { $0.uuidString < $1.uuidString }
        let token: UUID
        do { token = try await assets.prepareReferences(referenced) } catch {
            for id in sortedIDs where await assets.asset(id) == nil { throw RuleRepositoryError.unknownAsset(id) }
            throw error
        }
        do {
            var records: [ManagedAsset] = []
            for id in sortedIDs {
                guard let asset = await assets.asset(id) else { throw RuleRepositoryError.unknownAsset(id) }
                records.append(asset)
            }
            let data = try RuleStorage.encode(RuleStorage.Configuration(snapshot: next, assets: records))
            guard data.count <= limits.configBytes else { throw RuleRepositoryError.configurationTooLarge }
            try await write(data)
            (current, storedAssets) = (next, records)
            provider.publish(next)
            await assets.commitReferences(token)
            return next
        } catch {
            await assets.rollbackReferences(token)
            throw error
        }
    }

    private func write(_ data: Data) async throws {
        let dir = self.directory, fault = self.fault, temp = Self.tempPrefix + UUID().uuidString
        do {
            try await OwnedFiles.run(on: runner) {
                try OwnedFiles.atomicWrite(
                    tempName: temp, finalName: Self.fileName, in: dir,
                    body: { fd in
                        try fault(.write)
                        try data.withUnsafeBytes { try OwnedFiles.writeAll(fd, $0) }
                    },
                    beforeSync: { try fault(.sync) }, beforeRename: { try fault(.rename) })
            }
        } catch let error as OwnedFileError { throw RuleRepositoryError.storage(error) }
    }

    private static func readConfiguration(in directory: URL, limit: Int) throws -> (data: Data, identity: RegularFileIdentity)? {
        let opened: (descriptor: Int32, identity: RegularFileIdentity)
        do { opened = try OwnedFiles.openOwned(fileName, in: directory) }
        catch let err as OwnedFileError where err.errno == ENOENT { return nil }
        catch { throw RuleConfigurationProblem.unreadable }
        defer { close(opened.descriptor) }
        guard opened.identity.size <= Int64(limit) else { throw RuleConfigurationProblem.tooLarge }
        var data = Data(count: Int(opened.identity.size))
        do { try data.withUnsafeMutableBytes { try OwnedFiles.preadExact(opened.descriptor, into: $0, offset: 0) } }
        catch { throw RuleConfigurationProblem.unreadable }
        return (data, opened.identity)
    }

    private static func backUpConfiguration(
        in directory: URL, as name: String, chunkBytes: Int, budgets: OwnedFileBudgets,
        expected: RegularFileIdentity?, fault: @Sendable (Stage) throws -> Void
    ) throws -> Bool {
        let source: (descriptor: Int32, identity: RegularFileIdentity)
        do { source = try OwnedFiles.openOwned(fileName, in: directory) }
        catch let err as OwnedFileError where err.errno == ENOENT { return false }
        defer { close(source.descriptor) }
        if let expected, source.identity != expected { throw OwnedFileError(.sourceChanged) }
        var info = stat()
        guard fstat(source.descriptor, &info) == 0 else { throw OwnedFileError(.ioFailure, errno: errno) }
        guard info.st_uid == getuid() else { throw OwnedFileError(.notRegularFile) }
        let out = try OwnedFiles.createExclusive(name, in: directory)
        var kept = false
        defer {
            close(out)
            if !kept { OwnedFiles.unlinkOwned(name, in: directory) }
        }
        try OwnedFiles.copyContents(from: source.descriptor, expected: source.identity, to: out, in: directory, chunkBytes: chunkBytes, budgets: budgets)
        try fault(.backup)
        try OwnedFiles.sync(out, full: true)
        kept = true
        try? OwnedFiles.syncDirectory(directory, full: true)
        return true
    }

    private static func backupStamp(_ date: Date) -> String {
        let f = DateFormatter()
        (f.locale, f.timeZone, f.dateFormat) = (Locale(identifier: "en_US_POSIX"), TimeZone(identifier: "UTC"), "yyyyMMdd'T'HHmmss'Z'")
        return f.string(from: date)
    }

    private func enter() async {
        guard busy else {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }
    private func leave() { if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() } }
}
