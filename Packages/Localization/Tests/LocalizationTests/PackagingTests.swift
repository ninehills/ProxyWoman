import Foundation
@testable import Localization
import Testing

@Suite(.serialized, .productionChinese) struct PackagingTests {
    private static let malformedPlist = "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>a</key></plist>"

    private struct BuildFixture: Sendable {
        let directory, output, resources, builtResources, resourceRoot: URL
        let nested, buildsHelper: Bool
        private static let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

        init(languages: [String] = ["zh-Hans"], nested: Bool = false, buildsHelper: Bool = true, pluralLanguages: [String] = [], builtPluralLanguages: [String]? = nil) throws {
            (self.nested, self.buildsHelper) = (nested, buildsHelper)
            let fm = FileManager.default
            directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            (output, resources) = (directory.appendingPathComponent("build/ProxyWoman.app"), directory.appendingPathComponent("Packages/Localization/Sources/Localization/Resources"))
            let bins = directory.appendingPathComponent("fixture-bin"), build = directory.appendingPathComponent("fixture-build")
            builtResources = build.appendingPathComponent("ProxyWoman_Localization.bundle")
            resourceRoot = nested ? builtResources.appendingPathComponent("Contents/Resources") : builtResources
            for d in [bins, build, resources, resourceRoot, directory.appendingPathComponent("scripts"), directory.appendingPathComponent("App/Resources")] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
            for rel in ["scripts/build-app.sh", "App/Resources/AppIcon.icns", "App/Resources/menubar-diamond.png", "App/Resources/menubar-diamond@2x.png"] {
                try fm.copyItem(at: Self.repo.appendingPathComponent(rel), to: directory.appendingPathComponent(rel))
            }
            if nested {
                try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "dev.pwapp.release-fixture", "CFBundlePackageType": "BNDL", "CFBundleDevelopmentRegion": "zh-Hans"], format: .xml, options: 0).write(to: builtResources.appendingPathComponent("Contents/Info.plist"))
                try Data("whole bundle".utf8).write(to: builtResources.appendingPathComponent("Contents/fixture-marker"))
            }
            let builtZh = resourceRoot.appendingPathComponent("zh-hans.lproj")
            try fm.createDirectory(at: builtZh, withIntermediateDirectories: true)
            try Data("\"common.cancel\" = \"取消\";".utf8).write(to: builtZh.appendingPathComponent("Localizable.strings"))
            try Data("fixture executable".utf8).write(to: build.appendingPathComponent("ProxyWoman"))
            if buildsHelper { try Data("fixture helper".utf8).write(to: build.appendingPathComponent("proxywoman-mcp")) }
            for lang in languages {
                let src = resources.appendingPathComponent("\(lang).lproj")
                try fm.createDirectory(at: src, withIntermediateDirectories: true)
                try Data("\"common.cancel\" = \"fixture\";".utf8).write(to: src.appendingPathComponent("Localizable.strings"))
                if pluralLanguages.contains(lang) { try Data("<plist version=\"1.0\"><dict/></plist>".utf8).write(to: src.appendingPathComponent("Localizable.stringsdict")) }
                if lang != "zh-Hans" {
                    let dst = resourceRoot.appendingPathComponent("\(lang).lproj")
                    try fm.copyItem(at: src, to: dst)
                    if !(builtPluralLanguages ?? pluralLanguages).contains(lang) { try? fm.removeItem(at: dst.appendingPathComponent("Localizable.stringsdict")) }
                }
            }
            let swift = "#!/bin/bash\nprintf '%s\\n' \"$@\" >> \"$FIXTURE_BUILD/args\"\nprintf '%s\\n' '---' >> \"$FIXTURE_BUILD/args\"\narch=\"\" prev=\"\"\nfor a in \"$@\"; do [[ \"$prev\" == --arch ]] && arch=\"$a\"; prev=\"$a\"; done\n[[ -n \"$arch\" && \"$arch\" == \"${FAIL_ARCH:-}\" ]] && exit 42\nif [[ \" $* \" == *\" --show-bin-path \"* ]]; then [[ -n \"$arch\" ]] && echo \"$FIXTURE_BUILD/$arch\" || echo \"$FIXTURE_BUILD\"; fi\n"
            let lipo = "#!/bin/bash\nprintf '%s\\n' \"$@\" >> \"$FIXTURE_BUILD/lipo\"\nprintf '%s\\n' '---' >> \"$FIXTURE_BUILD/lipo\"\nif [[ \"$1\" == -create ]]; then [[ \"${MERGE_FAIL:-0}\" == 1 ]] && exit 43; cat \"$2\" \"$3\" > \"$5\"\nelif [[ \"$2\" == -verify_arch && -f \"$1\" ]]; then shift 2; for a in \"$@\"; do case \"$a\" in arm64|x86_64) ;; *) exit 64 ;; esac; done\nelse exit 64; fi\n"
            for (name, body) in [("swift", swift), ("codesign", "#!/bin/bash\nexit 0\n"), ("lipo", lipo)] {
                let url = bins.appendingPathComponent(name)
                try Data(body.utf8).write(to: url)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            }
        }

        func run(arguments: [String] = [], useDefault: Bool = false, failure: String? = nil, env extra: [String: String] = [:]) async throws -> (status: Int32, output: String) {
            let fm = FileManager.default, build = directory.appendingPathComponent("fixture-build")
            for arch in ["arm64", "x86_64"] {
                let thin = build.appendingPathComponent(arch)
                try fm.createDirectory(at: thin, withIntermediateDirectories: true)
                try Data("fixture executable \(arch)\n".utf8).write(to: thin.appendingPathComponent("ProxyWoman"))
                if buildsHelper { try Data("fixture helper \(arch)\n".utf8).write(to: thin.appendingPathComponent("proxywoman-mcp")) }
                if fm.fileExists(atPath: builtResources.path) { try fm.copyItem(at: builtResources, to: thin.appendingPathComponent("ProxyWoman_Localization.bundle")) }
            }
            let p = Process(), pipe = Pipe()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = [directory.appendingPathComponent("scripts/build-app.sh").path] + (useDefault ? [] : [nested ? "release" : "debug"]) + arguments
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = directory.appendingPathComponent("fixture-bin").path + ":/usr/bin:/bin:/usr/sbin:/sbin"
            (env["FIXTURE_BUILD"], env["FAIL_ARCH"], env["MERGE_FAIL"]) = (build.path, failure == "second-arch" ? "x86_64" : "", failure == "merge" ? "1" : "0")
            env.merge(extra) { _, n in n }
            (p.environment, p.standardOutput, p.standardError) = (env, pipe, pipe)
            return try await withCheckedThrowingContinuation { cont in
                DispatchQueue.global().async {
                    do {
                        try p.run()
                        let data = pipe.fileHandleForReading.readDataToEndOfFile()
                        p.waitUntilExit()
                        cont.resume(returning: (p.terminationStatus, String(decoding: data, as: UTF8.self)))
                    } catch { cont.resume(throwing: error) }
                }
            }
        }

        func info() throws -> [String: Any] {
            try #require(PropertyListSerialization.propertyList(from: try Data(contentsOf: output.appendingPathComponent("Contents/Info.plist")), format: nil) as? [String: Any])
        }
        func packagedRoot() -> URL {
            let b = output.appendingPathComponent("Contents/Resources/Localization.bundle")
            return nested ? b.appendingPathComponent("Contents/Resources") : b
        }
        func cleanUp() { try? FileManager.default.removeItem(at: directory) }
    }

    private func assertReject(
        languages: [String] = ["zh-Hans"], nested: Bool = false, buildsHelper: Bool = true, plurals: [String] = [],
        builtPlurals: [String]? = nil, failure: String? = nil, expecting msg: String = "", mutate: (BuildFixture) throws -> Void = { _ in }
    ) async throws {
        let f = try BuildFixture(languages: languages, nested: nested, buildsHelper: buildsHelper, pluralLanguages: plurals, builtPluralLanguages: builtPlurals)
        defer { f.cleanUp() }
        try mutate(f)
        try FileManager.default.createDirectory(at: f.output, withIntermediateDirectories: true)
        let sentinel = f.output.appendingPathComponent("existing-candidate")
        try Data("preserved".utf8).write(to: sentinel)
        let r = try await f.run(failure: failure)
        #expect(r.status != 0 && (msg.isEmpty || r.output.contains(msg)), "\(r.output)")
        #expect(try String(contentsOf: sentinel, encoding: .utf8) == "preserved" && !FileManager.default.fileExists(atPath: f.output.appendingPathComponent("Contents/Info.plist").path))
    }

    @Test(arguments: [false, true]) func forwardsOptionsShipsHelperAndPackagesBothLanguages(nested: Bool) async throws {
        let f = try BuildFixture(languages: ["zh-Hans", "en"], nested: nested, pluralLanguages: ["en"])
        defer { f.cleanUp() }
        let extra = ["--jobs", "2", "-Xswiftc", "value with spaces"], r = try await f.run(arguments: extra)
        #expect(r.status == 0, "\(r.output)")
        let args = try String(contentsOf: f.directory.appendingPathComponent("fixture-build/args"), encoding: .utf8)
        func base(_ prod: String) -> [[String]] {
            nested ? ["arm64", "x86_64"].map { ["-c", "release", "--build-system", "native", "--arch", $0, "--product", prod] } : [["--product", prod]]
        }
        let calls: [String] = zip(base("ProxyWoman"), base("proxywoman-mcp")).flatMap { a, h in
            [["build"], a, extra, ["---", "build"], h, extra, ["---", "build"], a, extra, ["--show-bin-path", "---"]].flatMap { $0 }
        }
        #expect(args == calls.joined(separator: "\n") + "\n")
        let info = try f.info()
        #expect(FileManager.default.fileExists(atPath: f.output.appendingPathComponent("Contents/MacOS/proxywoman-mcp").path))
        #expect(info["CFBundleLocalizations"] as? [String] == ["en", "zh-Hans"] && info["CFBundleDevelopmentRegion"] as? String == "zh-Hans")
        #expect(FileManager.default.fileExists(atPath: f.packagedRoot().appendingPathComponent("en.lproj/Localizable.stringsdict").path))
    }

    @Test func defaultReleaseMergesUniversalAndRespectsCLocaleOrder() async throws {
        let f = try BuildFixture(languages: ["zh-Hans", "en", "Zh-Hant"], nested: true)
        defer { f.cleanUp() }
        let r = try await f.run(useDefault: true, env: ["LC_ALL": "en_US.UTF-8", "LC_COLLATE": "en_US.UTF-8"])
        #expect(r.status == 0, "\(r.output)")
        #expect(try f.info()["CFBundleLocalizations"] as? [String] == ["Zh-Hant", "en", "zh-Hans"])
        #expect(try String(contentsOf: f.output.appendingPathComponent("Contents/MacOS/ProxyWoman"), encoding: .utf8) == "fixture executable arm64\nfixture executable x86_64\n")
        #expect(try String(contentsOf: f.output.appendingPathComponent("Contents/MacOS/proxywoman-mcp"), encoding: .utf8) == "fixture helper arm64\nfixture helper x86_64\n")
        let lipo = try String(contentsOf: f.directory.appendingPathComponent("fixture-build/lipo"), encoding: .utf8)
        for tok in ["fixture-build/arm64/ProxyWoman", "fixture-build/x86_64/ProxyWoman", "fixture-build/arm64/proxywoman-mcp", "fixture-build/x86_64/proxywoman-mcp", "-verify_arch\narm64\n", "-verify_arch\nx86_64\n"] {
            #expect(lipo.contains(tok), Comment(rawValue: tok))
        }
        let bundleURL = f.output.appendingPathComponent("Contents/Resources/Localization.bundle")
        #expect(try String(contentsOf: bundleURL.appendingPathComponent("Contents/fixture-marker"), encoding: .utf8) == "whole bundle")
        let bundle = try #require(Bundle(url: bundleURL))
        #expect(Localizer(bundle: bundle, preferredLanguages: ["de"]).string("common.cancel") == "取消" && Localizer(bundle: bundle, preferredLanguages: ["en"]).string("common.cancel") == "fixture")
    }

    @Test func failureCasesPreserveExistingCandidate() async throws {
        for nested in [false, true] {
            try await assertReject(nested: nested, buildsHelper: false, expecting: "Missing helper executable")
            try await assertReject(languages: ["zh-Hans", "en"], nested: nested, expecting: "Missing localization strings for en") { try FileManager.default.removeItem(at: $0.resourceRoot.appendingPathComponent("en.lproj")) }
            try await assertReject(nested: nested) { try FileManager.default.removeItem(at: $0.resourceRoot.appendingPathComponent("zh-hans.lproj")) }
        }
        for failure in ["second-arch", "merge"] { try await assertReject(nested: true, failure: failure) }
        try await assertReject { try FileManager.default.removeItem(at: $0.builtResources) }
        try await assertReject(languages: [])
        try await assertReject(languages: ["zh-Hans", "en"]) { try Data().write(to: $0.resources.appendingPathComponent("en.lproj/Localizable.strings")) }
        try await assertReject(languages: ["zh-Hans", "en"], plurals: ["en"], builtPlurals: [], expecting: "Missing localization plural rules for en")
        for (data, msg) in [("", "Empty localization plural rules for en"), (Self.malformedPlist, "Invalid localization plural rules for en")] {
            try await assertReject(languages: ["zh-Hans", "en"], plurals: ["en"], expecting: msg) { try Data(data.utf8).write(to: $0.resources.appendingPathComponent("en.lproj/Localizable.stringsdict")) }
        }
        for data in ["", Self.malformedPlist] {
            try await assertReject(languages: ["zh-Hans", "en"], plurals: ["en"], expecting: "Invalid localization plural rules for en in") {
                try Data(data.utf8).write(to: $0.resourceRoot.appendingPathComponent("en.lproj/Localizable.stringsdict"))
            }
        }
    }
}
