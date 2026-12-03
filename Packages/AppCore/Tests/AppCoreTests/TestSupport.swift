@testable import ProxyWomanCore
import Foundation
import Localization
import os
import Testing

struct ProductionChineseTrait: SuiteTrait, TestTrait, TestScoping {
  var isRecursive: Bool { true }
  func provideScope(for test: Test, testCase: Test.Case?, performing f: @Sendable () async throws -> Void) async throws {
    L10n.pinLanguageForTesting("zh-Hans")
    try await f()
  }
}
extension Trait where Self == ProductionChineseTrait { static var productionChinese: Self { Self() } }

func fail(_ m: String) { Issue.record(Comment(rawValue: m)) }
func utf(_ s: String) -> Data { Data(s.utf8) }
func hdr(_ n: String, _ v: String) -> HdrField { .init(name: n, value: v) }
func ts(_ s: Double) -> Date { Date(timeIntervalSince1970: s) }
func fURL(_ p: String) -> URL { URL(fileURLWithPath: p) }
func tmpURL(_ p: String) -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("pw-\(p)-\(UUID().uuidString)") }
let okAccess = ScopedFileAccess(start: { _ in true }, stop: { _ in })

func makeFlow(
  id: Int = 1, method: String = "GET", host: String = "a.test", path: String = "/v1?a=1",
  headers: [HdrField] = [], body: Data? = nil, status: Int? = 200,
  resHeaders: [HdrField] = [], resBody: Data? = nil, state: FlowState = .completed
) -> Flow {
  var f = Flow(id: id, startedAt: ts(1_700_000_000), scheme: "https", method: method, host: host, port: 443, path: path, requestHeaders: headers)
  (f.state, f.statusCode, f.statusReason) = (state, status, status == nil ? nil : "OK")
  (f.requestBody, f.responseHeaders, f.responseBody) = (body.map(BodyRef.memory), resHeaders, resBody.map(BodyRef.memory))
  (f.bytesSent, f.bytesReceived) = (body?.count ?? 0, resBody?.count ?? 0)
  let t = MsgTarget(scheme: "https", host: host, port: 443, method: method, pathAndQuery: path)
  let sl: (Data?) -> HTTPBodySlice? = { $0.map { .init(ref: .memory($0), offset: 0, count: $0.count) } }
  f.messages[.downstreamRequest] = .init(boundary: .downstreamRequest, head: .request(t, headers: headers), body: sl(body), bodyState: .complete, observedBytes: UInt64(f.bytesSent), transferState: .finished)
  if let status {
    f.messages[.upstreamResponse] = .init(boundary: .upstreamResponse, head: .response(status: status, reason: "OK", headers: resHeaders), body: sl(resBody), bodyState: .complete, observedBytes: UInt64(f.bytesReceived), transferState: .finished)
  }
  return f
}
func makeRule(_ name: String = "R", on: Bool = true, order: Int = 0, group: UUID? = nil, action: ActKind = .mark(.init(background: "#FFEC1A4D"))) -> Rule {
  var r = Rule(id: UUID(), name: name, enabled: on, order: order, matcher: .init(hostPattern: "a.test"), annotation: .hide)
  (r.groupID, r.actions) = (group, [RAct(action)])
  return r
}
func makeGroup(_ name: String, parent: UUID? = nil, order: Int = 0) -> RuleGroup { .init(name: name, enabled: true, parentID: parent, order: order) }

final class MockRuleStore: Sendable {
  struct State: Sendable { var snap: RuleSnapshot, loadErr: (any Error)? = nil, conflicts = 0, assets: [UUID: ManagedAsset] = [:] }
  let st: OSAllocatedUnfairLock<State>
  init(groups: [RuleGroup] = [], rules: [Rule] = [], rev: UInt64 = 1, notice: MigrationNotice? = nil) {
    st = .init(initialState: .init(snap: .init(revision: rev, groups: groups, rules: rules, migrationNotice: notice)))
  }
  func client() -> RulesRepositoryClient {
    let st = self.st
    @Sendable func rec(_ n: String, _ sz: Int64) -> ManagedAsset {
      let a = ManagedAsset(id: UUID(), size: sz, displayName: n, importedAt: ts(1000))
      st.withLock { $0.assets[a.id] = a }
      return a
    }
    return .init(
      load: { try st.withLock { if let e = $0.loadErr { throw e } else { return $0.snap } } },
      save: { g, r, exp in
        try st.withLock {
          guard exp == $0.snap.revision else { throw RuleRepositoryError.conflict(current: $0.snap) }
          $0.snap = .init(revision: exp + 1, groups: g, rules: r, migrationNotice: $0.snap.migrationNotice, templatesVersion: $0.snap.templatesVersion)
          return $0.snap
        }
      },
      reset: {
        st.withLock {
          $0.snap = .init(revision: $0.snap.revision + 1, groups: [], rules: [])
          return .init(snapshot: $0.snap, backupName: "rules.bak")
        }
      },
      importFile: { _, n in rec(n, 16) }, discardImports: { _ in }, asset: { id in st.withLock { $0.assets[id] } },
      importStream: { sz, n, _ in rec(n, sz) }, published: { st.withLock(\.snap) },
      acknowledgeNotice: {
        st.withLock {
          $0.snap.migrationNotice?.acknowledged = true
          return $0.snap
        }
      },
      installTemplates: { set, _, exp in
        try st.withLock {
          if $0.conflicts > 0 {
            $0.conflicts -= 1
            $0.snap.revision += 1
            throw RuleRepositoryError.conflict(current: $0.snap)
          }
          guard exp == $0.snap.revision else { throw RuleRepositoryError.conflict(current: $0.snap) }
          $0.snap = .init(revision: exp + 1, groups: set.groups + $0.snap.groups, rules: set.rules + $0.snap.rules, migrationNotice: $0.snap.migrationNotice, templatesVersion: set.version)
          return $0.snap
        }
      })
  }
}
@MainActor func makeModel(_ s: MockRuleStore = .init(), bp: Bool = false) -> RulesEditorModel {
  .init(client: s.client(), limits: .init(), liveBreakpoints: bp, fileAccess: okAccess, directoryBookmarking: .init(make: { _ in Data([1]) }))
}
func makeStore() -> FlowStore { FlowStore(bodyDirectory: tmpURL("fs")) }
func makeAssets(_ lim: RLim = .init()) -> ManagedAssetStore { ManagedAssetStore(directory: tmpURL("as"), limits: lim, budgets: .init(limits: lim)) }
