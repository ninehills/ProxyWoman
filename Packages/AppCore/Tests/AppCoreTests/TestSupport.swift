import FlowStore
import Foundation
import Localization
import RulesEngine
import Testing
@testable import AppCore

struct ProductionChineseTrait: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }
    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        L10n.pinLanguageForTesting("zh-Hans")
        try await function()
    }
}

extension Trait where Self == ProductionChineseTrait {
    static var productionChinese: Self { Self() }
}

func makeFlow(
    id: Int = 1, scheme: String = "https", method: String = "GET", host: String = "api.example.com",
    port: Int = 443, path: String = "/v1/items?a=1", headers: [HeaderField] = [],
    body: Data? = nil, status: Int? = 200, responseHeaders: [HeaderField] = [],
    responseBody: Data? = nil, state: FlowState = .completed
) -> Flow {
    var flow = Flow(id: id, startedAt: Date(timeIntervalSince1970: 1_700_000_000), scheme: scheme, method: method, host: host, port: port, path: path, requestHeaders: headers)
    flow.state = state
    flow.statusCode = status
    flow.statusReason = status == nil ? nil : "OK"
    flow.requestBody = body.map(BodyRef.memory)
    flow.responseHeaders = responseHeaders
    flow.responseBody = responseBody.map(BodyRef.memory)
    flow.bytesSent = body?.count ?? 0
    flow.bytesReceived = responseBody?.count ?? 0
    let target = HTTPMessageTarget(scheme: scheme, host: host, port: port, method: method, pathAndQuery: path)
    flow.messages[.downstreamRequest] = HTTPMessageSnapshot(
        boundary: .downstreamRequest, head: .request(target, headers: headers),
        body: body.map { HTTPBodySlice(ref: .memory($0), offset: 0, count: $0.count) },
        bodyState: .complete, observedBytes: UInt64(body?.count ?? 0), transferState: .finished)
    if let status {
        let respBody = responseBody.map { HTTPBodySlice(ref: .memory($0), offset: 0, count: $0.count) }
        let respHead = HTTPMessageHead.response(status: status, reason: "OK", headers: responseHeaders)
        flow.messages[.upstreamResponse] = HTTPMessageSnapshot(
            boundary: .upstreamResponse, head: respHead, body: respBody,
            bodyState: .complete, observedBytes: UInt64(responseBody?.count ?? 0), transferState: .finished)
        flow.messages[.downstreamResponse] = HTTPMessageSnapshot(
            boundary: .downstreamResponse, head: respHead, body: respBody,
            bodyState: .complete, observedBytes: UInt64(responseBody?.count ?? 0), transferState: .finished)
    }
    return flow
}

func makeRule(
    id: UUID = UUID(), name: String = "Rule", enabled: Bool = true, order: Int = 0,
    groupID: UUID? = nil, host: String? = "a.test", path: PathMatch = .any,
    action: ActionKind = .mark(MarkAction(background: "#FFEC1A4D")), isFinal: Bool = false, note: String? = nil
) -> Rule {
    var matcher = RuleMatcher()
    matcher.hostPattern = host
    matcher.path = path
    var rule = Rule(id: id, name: name, enabled: enabled, order: order, matcher: matcher, annotation: .hide)
    rule.groupID = groupID
    rule.actions = [RuleAction(action, isFinal: isFinal)]
    rule.note = note
    return rule
}

func makeAsset(id: UUID = UUID(), name: String = "mock.json", size: Int64 = 12) -> ManagedAsset {
    ManagedAsset(id: id, size: size, displayName: name, importedAt: Date(timeIntervalSince1970: 1000))
}

actor MockRuleStore {
    var snapshot: RuleSnapshot
    var loadError: (any Error)?
    var saveError: (any Error)?
    var ackError: (any Error)?
    var loadCalls = 0
    var saveCalls = 0
    var discarded: [Set<UUID>] = []
    var assets: [UUID: ManagedAsset] = [:]
    var installConflictsRemaining = 0
    private let publishedBox: PublishedBox

    init(groups: [RuleGroup] = [], rules: [Rule] = [], revision: UInt64 = 1, notice: MigrationNotice? = nil, templatesVersion: Int? = nil) {
        let initial = RuleSnapshot(revision: revision, groups: groups, rules: rules, migrationNotice: notice, templatesVersion: templatesVersion)
        snapshot = initial
        publishedBox = PublishedBox(initial)
    }

    func setLoadError(_ error: (any Error)?) { loadError = error }
    func setSaveError(_ error: (any Error)?) { saveError = error }
    func setInstallConflicts(_ n: Int) { installConflictsRemaining = n }
    func putAsset(_ asset: ManagedAsset) { assets[asset.id] = asset }
    func setSnapshot(_ snap: RuleSnapshot) {
        snapshot = snap
        publishedBox.set(snap)
    }

    private func doLoad() throws -> RuleSnapshot {
        loadCalls += 1
        if let err = loadError { throw err }
        publishedBox.set(snapshot)
        return snapshot
    }

    private func doSave(_ groups: [RuleGroup], _ rules: [Rule], _ expected: UInt64) throws -> RuleSnapshot {
        saveCalls += 1
        if let err = saveError { throw err }
        if expected != snapshot.revision {
            publishedBox.set(snapshot)
            throw RuleRepositoryError.conflict(current: snapshot)
        }
        snapshot = RuleSnapshot(revision: snapshot.revision + 1, groups: groups, rules: rules, migrationNotice: snapshot.migrationNotice, templatesVersion: snapshot.templatesVersion)
        publishedBox.set(snapshot)
        return snapshot
    }

    private func doReset() -> RuleConfigurationReset {
        snapshot = RuleSnapshot(revision: snapshot.revision + 1, groups: [], rules: [])
        publishedBox.set(snapshot)
        return RuleConfigurationReset(snapshot: snapshot, backupName: "rules.bak")
    }

    private func doImportFile(_ name: String) -> ManagedAsset {
        let a = makeAsset(name: name, size: 16)
        assets[a.id] = a
        return a
    }

    private func doDiscard(_ ids: Set<UUID>) { discarded.append(ids) }
    private func doAsset(_ id: UUID) -> ManagedAsset? { assets[id] }
    private func doRecordAsset(_ name: String, _ size: Int64) -> ManagedAsset {
        let a = makeAsset(name: name, size: size)
        assets[a.id] = a
        return a
    }

    private func doAck() throws -> RuleSnapshot {
        if let err = ackError { throw err }
        var next = snapshot
        if var notice = next.migrationNotice {
            notice.acknowledged = true
            next.migrationNotice = notice
        }
        snapshot = next
        publishedBox.set(next)
        return next
    }

    private func doInstall(_ set: DefaultTemplateSet, _ expected: UInt64) throws -> RuleSnapshot {
        if installConflictsRemaining > 0 {
            installConflictsRemaining -= 1
            snapshot = RuleSnapshot(revision: snapshot.revision + 1, groups: snapshot.groups, rules: snapshot.rules, templatesVersion: snapshot.templatesVersion)
            publishedBox.set(snapshot)
            throw RuleRepositoryError.conflict(current: snapshot)
        }
        if expected != snapshot.revision {
            publishedBox.set(snapshot)
            throw RuleRepositoryError.conflict(current: snapshot)
        }
        snapshot = RuleSnapshot(revision: snapshot.revision + 1, groups: set.groups + snapshot.groups, rules: set.rules + snapshot.rules, templatesVersion: set.version)
        publishedBox.set(snapshot)
        return snapshot
    }

    func client() -> RulesRepositoryClient {
        let box = publishedBox
        return RulesRepositoryClient(
            load: { try await self.doLoad() },
            save: { try await self.doSave($0, $1, $2) },
            reset: { await self.doReset() },
            importFile: { _, name in await self.doImportFile(name) },
            discardImports: { await self.doDiscard($0) },
            asset: { await self.doAsset($0) },
            importStream: { size, name, read in
                var total = 0
                var offset: Int64 = 0
                while offset < size {
                    let chunk = try await read(offset, 64 * 1024)
                    if chunk.isEmpty { break }
                    total += chunk.count
                    offset += Int64(chunk.count)
                }
                return await self.doRecordAsset(name, Int64(total))
            },
            published: { box.get() },
            acknowledgeNotice: { try await self.doAck() },
            installTemplates: { set, _, expected in try await self.doInstall(set, expected) })
    }
}

final class PublishedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: RuleSnapshot
    init(_ initial: RuleSnapshot) { value = initial }
    func get() -> RuleSnapshot { lock.withLock { value } }
    func set(_ next: RuleSnapshot) { lock.withLock { value = next } }
}

private let sharedLeaseStore = makeStore()

func makeMemoryLease(_ data: Data) -> HTTPBodyReadLease {
    try! sharedLeaseStore.acquireBody(.memory(data))
}

func makeStore() -> FlowStore {
    FlowStore(bodyDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("pw-store-\(UUID().uuidString)"))
}

func enLocalizer() -> Localizer { Localizer(bundle: L10n.bundle, preferredLanguages: ["en"]) }
