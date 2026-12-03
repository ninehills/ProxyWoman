import Darwin
import FlowStore
import Foundation
import Testing

@testable import RulesEngine

@Suite struct StorageAssetsAndPackTests {
    @Test func ownedFilesBudgetsManagedAssetsAndDirectoryResolver() async throws {
        let root = try TestSupport.makeTempDir("owned")
        defer { TestSupport.removeTree(root) }
        let limits = RulesLimits(ioChunkBytes: 64, assetFileBytes: 1024, assetStoreBytes: 2048)
        let budgets = TestSupport.ampleBudgets(limits: limits)

        // Budgets reserve / extend / release / cap
        let r1 = try budgets.reserve(category: .io, bytes: 100)
        try r1.extend(by: 50)
        #expect(r1.bytes == 150)
        r1.release()
        #expect(budgets.snapshot().reservedBytes == 0)

        // ManagedAssetStore importFile, importStream, lease, commit/rollback, orphan sweep
        let storeDir = root.appendingPathComponent("assets")
        let store = ManagedAssetStore(directory: storeDir, limits: limits, budgets: budgets)
        let src = root.appendingPathComponent("sample.txt")
        let payload = Data(String(repeating: "abcdef", count: 30).utf8)
        try TestSupport.writeFile(payload, to: src)

        let a1 = try await store.importFile(src, displayName: "sample.txt")
        let lease = try await store.lease(a1.id)
        #expect(try await lease.read(offset: 0, maxBytes: 12) == Data("abcdefabcdef".utf8))
        lease.cancel()

        let a2 = try await store.importStream(expectedSize: 10, displayName: "stream.bin") { off, maxB in
            Data(repeating: UInt8(ascii: "z"), count: min(maxB, Int(10 - off)))
        }
        let tok = try await store.prepareReferences([a1.id])
        await store.commitReferences(tok)
        await store.discardImports([a2.id])
        let kept = await store.asset(a1.id)
        let dropped = await store.asset(a2.id)
        #expect(kept != nil && dropped == nil)

        // DirectorySubpath & MappedDirectoryResolver (regular file, index.html, dotfile/symlink/method rejection)
        #expect(DirectorySubpath.resolve(pathAndQuery: "/static/a/b.js?v=1", prefix: "/static") == .safe(["a", "b.js"]))
        #expect(DirectorySubpath.resolve(pathAndQuery: "/static/%2e%2e/secret", prefix: "/static") == .unsafe)
        #expect(DirectorySubpath.resolve(pathAndQuery: "/static/.env", prefix: "/static") == .unsafe)

        let site = root.appendingPathComponent("site")
        try TestSupport.writeFile(Data("<h1>ok</h1>".utf8), to: site.appendingPathComponent("index.html"))
        try FileManager.default.createSymbolicLink(at: site.appendingPathComponent("link.txt"), withDestinationURL: src)
        let resolver = store.directoryResolver()
        if case .file(let l, let ct) = await resolver.resolve(root: site, subpath: .safe([]), method: "GET", servesIndex: true) {
            #expect(ct == "text/html; charset=utf-8" && l.size == 11)
            l.cancel()
        } else { Issue.record("expected index.html") }
        if case .notFound = await resolver.resolve(root: site, subpath: .safe(["link.txt"]), method: "GET", servesIndex: false) {}
        else { Issue.record("expected symlink rejected as notFound") }
        if case .methodNotAllowed = await resolver.resolve(root: site, subpath: .safe(["index.html"]), method: "POST", servesIndex: false) {}
        else { Issue.record("expected POST rejected") }
    }

    @Test func ruleRepositorySaveConflictMigrationFaultsAndTemplates() async throws {
        let root = try TestSupport.makeTempDir("repo")
        defer { TestSupport.removeTree(root) }
        let limits = RulesLimits()
        let assets = ManagedAssetStore(directory: root.appendingPathComponent("assets"), limits: limits, budgets: TestSupport.ampleBudgets(limits: limits))
        let repo = RuleRepository(directory: root, assets: assets, limits: limits)

        let empty = try await repo.load()
        #expect(empty.revision == 0 && empty.rules.isEmpty)

        // Save, conflict check, and default templates install
        let rule = TestSupport.makeRule(name: "r1", actions: [.init(.hide)])
        let s1 = try await repo.save(groups: [], rules: [rule], expectedRevision: 0)
        #expect(s1.revision == 1 && s1.rules.count == 1)
        do {
            _ = try await repo.save(groups: [], rules: [], expectedRevision: 0)
            Issue.record("expected revision conflict")
        } catch let err as RuleRepositoryError {
            if case .conflict(let cur) = err { #expect(cur.revision == 1) } else { Issue.record("unexpected \(err)") }
        }

        let tplSet = DefaultTemplateCatalog.build(groupName: { "G\($0.rawValue)" }, ruleName: { "R\($0.rawValue)" })
        let s2 = try await repo.installDefaultTemplates(tplSet, expectedRevision: 1)
        #expect(s2.groups.count == 9 && s2.rules.count == 29)

        // Corrupt file -> unavailable -> resetUnreadableConfiguration backs up and resets
        let badDir = root.appendingPathComponent("corrupt")
        try FileManager.default.createDirectory(at: badDir, withIntermediateDirectories: true)
        try TestSupport.writeFile(Data("{not-json".utf8), to: badDir.appendingPathComponent("rules.json"))
        let badAssets = ManagedAssetStore(directory: badDir.appendingPathComponent("assets"), limits: limits, budgets: TestSupport.ampleBudgets(limits: limits))
        let badRepo = RuleRepository(directory: badDir, assets: badAssets, limits: limits)
        do {
            _ = try await badRepo.load()
            Issue.record("expected unavailable error")
        } catch let err as RuleRepositoryError {
            if case .unavailable(.corrupt) = err {} else { Issue.record("unexpected \(err)") }
        }
        let reset = try await badRepo.resetUnreadableConfiguration()
        #expect(reset.backupName != nil && reset.snapshot.rules.isEmpty)

        // V1 migration notice + acknowledge
        let migDir = root.appendingPathComponent("mig")
        try FileManager.default.createDirectory(at: migDir, withIntermediateDirectories: true)
        let id1 = UUID(), id2 = UUID(), aid = UUID()
        let v1 = """
        {"schemaVersion":1,"revision":1,"rules":[
          {"id":"\(id1)","name":"one","enabled":true,"order":0,"matcher":{"hostPattern":"*.example.com","path":{"any":{}}},"action":{"mapLocal":{"_0":{"assetID":"\(aid)","status":200,"headers":[]}}}},
          {"id":"\(id2)","name":"two","enabled":true,"order":1,"matcher":{"hostPattern":"api.example.com","path":{"any":{}}},"action":{"editHeaders":{"direction":"request","operations":[{"set":{"name":"X-A","value":"1"}}]}}}
        ],"assets":[{"id":"\(aid)","size":0,"displayName":"a.bin","importedAt":0}]}
        """
        try TestSupport.writeFile(Data(v1.utf8), to: migDir.appendingPathComponent("rules.json"))
        let migAssets = ManagedAssetStore(directory: migDir.appendingPathComponent("assets"), limits: limits, budgets: TestSupport.ampleBudgets(limits: limits))
        let migRepo = RuleRepository(directory: migDir, assets: migAssets, limits: limits)
        let migSnap = try await migRepo.load()
        #expect(migSnap.migrationNotice != nil && migSnap.rules.count == 2)
        let acked = try await migRepo.acknowledgeMigrationNotice()
        #expect(acked.migrationNotice?.acknowledged == true)
    }

    @Test func zipHostileCorpusAndRulePackRoundTrip() async throws {
        // Valid ZipWriter -> ZipArchive round-trip
        let zipData = try ZipWriter.write([
            ZipEntryInput(name: "a.txt", data: Data("hello".utf8)),
            ZipEntryInput(name: "dir/b.txt", data: Data("world".utf8)),
        ])
        let arch = try ZipArchive.open(zipData, limits: RulesLimits()) { _ in 64_000 }
        #expect(try arch.contents(of: "a.txt") == Data("hello".utf8))
        #expect(try arch.contents(of: "dir/b.txt") == Data("world".utf8))

        // Hostile ZIP corpus: traversal, duplicate, CRC mismatch, symlink, encrypted, deflate bomb/ratio, trailing garbage
        var badCRC = ZipBuilder.Entry("badcrc", Data("abc".utf8))
        badCRC.crc = 0x12345678
        var sym = ZipBuilder.Entry("sym", Data("t".utf8))
        (sym.madeBy, sym.extAttr) = (3 << 8, 0o120777 << 16)
        var enc = ZipBuilder.Entry("enc", Data("x".utf8))
        enc.flags = 1
        let hostileCases: [ZipBuilder] = [
            ZipBuilder(entries: [.init("../evil", Data("x".utf8))]),
            ZipBuilder(entries: [.init("dup", Data("1".utf8)), .init("dup", Data("2".utf8))]),
            ZipBuilder(entries: [badCRC]),
            ZipBuilder(entries: [sym]),
            ZipBuilder(entries: [enc]),
            ZipBuilder(entries: [.init("bomb", Data(repeating: 0, count: 200_000), method: 8)]),
            ZipBuilder(entries: [.init("a", Data("x".utf8))], trailing: Data("extra".utf8)),
        ]
        let smallLimits = RulesLimits(packFileBytes: 1_000_000, packExpandedBytes: 64_000, packAssetBytes: 32_000, packEntries: 10)
        for builder in hostileCases {
            do {
                let z = try ZipArchive.open(builder.build(), limits: smallLimits) { _ in 32_000 }
                for e in z.entries { _ = try z.contents(of: e.name) }
                Issue.record("Expected hostile ZIP rejection")
            } catch is ZipError {}
        }

        // RulePackExporter -> RulePackReader -> RulePackTransform round-trip
        let root = try TestSupport.makeTempDir("pack")
        defer { TestSupport.removeTree(root) }
        let limits = RulesLimits()
        let assets = ManagedAssetStore(directory: root.appendingPathComponent("assets"), limits: limits, budgets: TestSupport.ampleBudgets(limits: limits))
        let asset = try await assets.importStream(expectedSize: 4, displayName: "hi.txt") { _, _ in Data("test".utf8) }
        let g = RuleGroup(name: "Team", enabled: true, order: 0)
        let rFile = TestSupport.makeRule(name: "file", groupID: g.id, order: 0, actions: [.init(.returnFile(MapLocalAction(assetID: asset.id, headers: [])))])
        let rBP = TestSupport.makeRule(name: "bp", groupID: g.id, order: 1, actions: [.init(.breakpoint(direction: .request, mode: .headers))])
        let rDir = TestSupport.makeRule(name: "dir", groupID: g.id, order: 2, actions: [.init(.returnDirectory(MapLocalDirectoryAction(bookmark: Data([1]), displayName: "site"), pathPrefix: "/s"))])
        let snap = RuleSnapshot(revision: 1, groups: [g], rules: [rFile, rBP, rDir])

        let exp = try await RulePackExporter.export(
            groups: snap.groups, rules: snap.rules, selection: [g.id], assets: assets,
            limits: limits, appVersion: "1.0", now: Date(timeIntervalSince1970: 1_700_000_000))
        #expect(exp.ruleCount == 2 && exp.groupCount == 1 && exp.skipped.count == 1 && exp.skipped[0].reason == SkippedRule.Reason.directoryMapping)

        let preview = try RulePackReader.inspect(exp.data, limits: limits)
        #expect(preview.rules.count == 2 && preview.assets.count == 1)
        #expect(try preview.assetData(preview.assets[0]) == Data("test".utf8))

        let plan = try RulePackTransform.plan(preview, into: RuleSnapshot(revision: 0, rules: []), wrapperName: "Imported", limits: limits, breakpointsLive: false)
        #expect(plan.importedRuleCount == 2 && plan.breakpointRuleCount == 1)
        #expect(plan.rules.first(where: { $0.name == "bp" })?.enabled == false)
    }
}
