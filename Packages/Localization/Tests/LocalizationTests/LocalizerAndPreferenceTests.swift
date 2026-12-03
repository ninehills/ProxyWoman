import Foundation
@testable import Localization
import Testing

struct ProductionChineseTrait: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }
    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        L10n.pinLanguageForTesting("zh-Hans")
        try await function()
    }
}
extension Trait where Self == ProductionChineseTrait { static var productionChinese: Self { Self() } }

@Suite(.productionChinese) struct LocalizerAndPreferenceTests {
    private func translations() throws -> Bundle {
        try #require(Bundle.module.url(forResource: "Translations", withExtension: "bundle", subdirectory: "Fixtures").flatMap(Bundle.init(url:)))
    }

    @Test(arguments: [(["fr-CA"], "fr", "Bonjour"), (["de-DE"], "zh-Hans", "你好"), (["en-US"], "en", "Hello")])
    func selectionFallbackPluralsAndReordering(preferred: [String], code: String, greeting: String) throws {
        let loc = Localizer(bundle: try translations(), preferredLanguages: preferred)
        #expect(loc.languageCode == code && loc.locale.identifier == code && loc.supportedLanguageCodes == ["en", "fr", "zh-Hans"] && loc.string("greeting") == greeting)
        let fr = Localizer(bundle: try translations(), preferredLanguages: ["fr"])
        #expect(fr.string("chinese.only") == "仅有中文" && fr.string("missing.everywhere") == "missing.everywhere")
        #expect(fr.format("reordered", arguments: ["中文 50% \"引用\"", "café 🦊 %2$@"]) == "café 🦊 %2$@ / 中文 50% \"引用\"")
        let en = Localizer(bundle: try translations(), preferredLanguages: ["en-US"])
        #expect(en.format("flow.count", arguments: [1]) == "1 flow" && en.format("flow.count", arguments: [2]) == "2 flows")
        #expect(en.format("item.pair", arguments: [1, 1]) == "1 of 1 item" && en.format("item.pair", arguments: [1, 2]) == "1 of 2 items")
    }

    @Test func resolveBundleAndProductionLanguages() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let appURL = dir.appendingPathComponent("Fixture.app"), res = appURL.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: res, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "dev.pwapp.pkg-test", "CFBundlePackageType": "APPL"], format: .xml, options: 0).write(to: appURL.appendingPathComponent("Contents/Info.plist"))
        let packaged = res.appendingPathComponent("Localization.bundle")
        try FileManager.default.copyItem(at: L10n.bundle.bundleURL, to: packaged)
        let app = try #require(Bundle(url: appURL)), dev = try translations()
        var usedFallback = false
        let resolved = L10n.resolveBundle(appBundle: app) {
            usedFallback = true
            return dev
        }
        #expect(!usedFallback && resolved.bundleURL.standardizedFileURL == packaged.standardizedFileURL)
        #expect(Localizer(bundle: resolved, preferredLanguages: ["zh-Hans"]).string("common.cancel") == "取消")
        #expect(Localizer(bundle: L10n.resolveBundle(appBundle: dev) { dev }, preferredLanguages: ["fr"]).string("greeting") == "Bonjour")

        let en = Localizer(bundle: L10n.bundle, preferredLanguages: ["en-US"]), zh = Localizer(bundle: L10n.bundle, preferredLanguages: ["zh-Hans"]), fr = Localizer(bundle: L10n.bundle, preferredLanguages: ["fr", "en"])
        #expect(en.supportedLanguageCodes == ["en", "zh-Hans"] && en.languageCode == "en" && en.string("common.cancel") == "Cancel" && en.format("app.quit.confirmation", arguments: ["Fixture 50% 🦊"]).contains("Fixture 50% 🦊"))
        #expect(zh.languageCode == "zh-Hans" && zh.string("common.cancel") == "取消" && zh.format("app.quit.confirmation", arguments: ["Fixture 50% 🦊"]) == "是否退出 Fixture 50% 🦊？")
        #expect(fr.languageCode == "zh-Hans" && fr.string("common.cancel") == "取消")
    }

    @Test func preferencePersistenceFirstLanguageRuleAndChangeDetection() throws {
        #expect(LanguageChoice.allCases == [.system, .simplifiedChinese, .english] && LanguageChoice.simplifiedChinese.nativeName == "简体中文" && LanguageChoice.english.nativeName == "English" && LanguageChoice.system.nativeName == nil)
        let suite = "dev.pwapp.lang-pref-test.\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pref = LanguagePreference(defaults: defaults, domainName: suite)
        #expect(pref.choice == .system)
        pref.choice = .simplifiedChinese
        #expect(defaults.persistentDomain(forName: suite)?["AppleLanguages"] as? [String] == ["zh-Hans"] && pref.choice == .simplifiedChinese)
        pref.choice = .english
        #expect(defaults.persistentDomain(forName: suite)?["AppleLanguages"] as? [String] == ["en"] && pref.choice == .english)
        pref.choice = .system
        #expect(defaults.persistentDomain(forName: suite)?["AppleLanguages"] == nil && pref.choice == .system)
        for (stored, exp) in [(["zh-Hans-CN", "en"], LanguageChoice.simplifiedChinese), (["en-US", "zh-Hans"], .english), (["fr"], .system), ([], .system)] {
            defaults.set(stored, forKey: LanguagePreference.key)
            #expect(pref.choice == exp)
        }
        let b = L10n.bundle
        for (choice, sys, exp) in [(LanguageChoice.system, ["en-US"], "en"), (.system, ["zh-Hant-TW", "en"], "zh-Hans"), (.system, ["fr", "en"], "zh-Hans"), (.system, [], "zh-Hans"), (.simplifiedChinese, ["en"], "zh-Hans"), (.english, ["fr"], "en")] {
            #expect(choice.resolvedLanguageCode(systemLanguages: sys, bundle: b) == exp)
        }
        #expect(!LanguageChoice.system.changesLanguage(from: "en", systemLanguages: ["en-US"], bundle: b) && LanguageChoice.simplifiedChinese.changesLanguage(from: "en", systemLanguages: ["en-US"], bundle: b))
        #expect(LanguageChoice.system.changesLanguage(from: "zh-Hans", systemLanguages: ["en-US"], bundle: b) && !LanguageChoice.system.changesLanguage(from: "zh-Hans", systemLanguages: ["fr", "en"], bundle: b))
        #expect(LanguageChoice.system.changesLanguage(from: "zh-Hans", systemLanguages: nil, bundle: b) && !LanguageChoice.simplifiedChinese.changesLanguage(from: "zh-Hans", systemLanguages: nil, bundle: b))
    }
}
