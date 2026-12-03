import Foundation
@testable import Localization
import Testing

struct ZhTrait: SuiteTrait, TestTrait, TestScoping {
  var isRecursive: Bool { true }
  func provideScope(for test: Test, testCase: Test.Case?, performing f: @Sendable () async throws -> Void) async throws {
    L10n.pinLanguageForTesting("zh-Hans")
    try await f()
  }
}
extension Trait where Self == ZhTrait { static var productionChinese: Self { Self() } }
var fm: FileManager { .default }
extension URL { func p(_ s: String) -> URL { appending(path: s) } }
extension Localizer { func f(_ k: String, _ a: [CVarArg]) -> String { format(k, arguments: a) } }
func isHan(_ s: String) -> Bool { s.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) } }
func loc(_ p: [String], _ b: Bundle = L10n.bundle) -> Localizer { .init(bundle: b, preferredLanguages: p) }
func resURL(_ l: String, _ e: String = "strings") -> URL { L10n.bundle.url(forResource: "Localizable", withExtension: e, subdirectory: nil, localization: l)! }
func loadStrings(_ l: String) -> [String: String] { NSDictionary(contentsOf: resURL(l)) as! [String: String] }
func runProc(_ exe: String, _ args: [String], _ env: [String: String] = [:]) throws -> (Int32, String) {
  let pr = Process(), p = Pipe()
  (pr.executableURL, pr.arguments, pr.standardOutput, pr.standardError) = (URL(fileURLWithPath: exe), args, p, p)
  if !env.isEmpty { pr.environment = ProcessInfo.processInfo.environment.merging(env) { _, n in n } }
  try pr.run()
  let d = p.fileHandleForReading.readDataToEndOfFile()
  pr.waitUntilExit()
  return (pr.terminationStatus, String(decoding: d, as: UTF8.self))
}

@Suite(.productionChinese) struct LocalizerAndPreferenceTests {
  @Test func localizerBundleAndPreferences() throws {
    let b = try #require(Bundle.module.url(forResource: "Translations", withExtension: "bundle", subdirectory: "Fixtures").flatMap(Bundle.init(url:))), lb = L10n.bundle
    for (p, c, hi) in [(["fr-CA"], "fr", "Bonjour"), (["de-DE"], "zh-Hans", "你好"), (["en-US"], "en", "Hello")] {
      let l = loc(p, b)
      #expect(l.languageCode == c && l.supportedLanguageCodes == ["en", "fr", "zh-Hans"] && l.string("greeting") == hi)
    }
    let fr = loc(["fr"], b), en = loc(["en-US"], b)
    #expect(fr.string("chinese.only") == "仅有中文" && fr.string("missing") == "missing" && fr.f("reordered", ["中文", "🦊"]) == "🦊 / 中文")
    #expect(en.f("flow.count", [1]) == "1 flow" && en.f("flow.count", [2]) == "2 flows" && en.f("item.pair", [1, 2]) == "1 of 2 items")
    let d = fm.temporaryDirectory.p(UUID().uuidString), app = d.p("F.app"), pkg = app.p("Contents/Resources/Localization.bundle")
    defer { try? fm.removeItem(at: d) }
    try fm.createDirectory(at: pkg, withIntermediateDirectories: true)
    #expect(L10n.resolveBundle(appBundle: try #require(Bundle(url: app))) { b }.bundleURL.standardizedFileURL == pkg.standardizedFileURL && loc(["en-US"]).string("common.cancel") == "Cancel")
    let s = "pw.\(UUID().uuidString)", ud = try #require(UserDefaults(suiteName: s)), pr = LanguagePreference(defaults: ud, domainName: s), sys = LanguageChoice.system, k = LanguagePreference.key
    defer { ud.removePersistentDomain(forName: s) }
    #expect(LanguageChoice.allCases.map(\.nativeName) == [nil, "简体中文", "English"])
    for (c, exp): (LanguageChoice, [String]?) in [(.simplifiedChinese, ["zh-Hans"]), (.english, ["en"]), (.system, nil)] {
      pr.choice = c
      #expect(ud.persistentDomain(forName: s)?[k] as? [String] == exp && pr.choice == c)
    }
    ud.set(["zh-Hans-CN", "en"], forKey: k)
    #expect(pr.choice == .simplifiedChinese && sys.resolvedLanguageCode(systemLanguages: ["en-US"], bundle: lb) == "en")
    #expect(!sys.changesLanguage(from: "en", systemLanguages: ["en-US"], bundle: lb) && sys.changesLanguage(from: "zh-Hans", systemLanguages: nil, bundle: lb))
  }
}

@Suite(.productionChinese) struct ProductionLanguageParityTests {
  @Test func parityLintQualityAndPlurals() throws {
    let sRe = /%(?:([0-9]+)\$)?[-+ #0-9.]*(?:hh|h|ll|l|q|L|z|j|t)?([@dDuUxXoOfeEgGcCsSp])/, pRe = /%(?:([0-9]+)\$)?#@([A-Za-z0-9_]+)@/
    func sp(_ f: String) -> [String] {
      f.replacingOccurrences(of: "%%", with: "").matches(of: sRe).enumerated()
        .map { "\($1.output.1.map(String.init) ?? "\($0 + 1)"):\($1.output.2 == "D" ? "d" : String($1.output.2))" }.sorted()
    }
    let zh = loadStrings("zh-Hans"), en = loadStrings("en"), sdU = resURL("en", "stringsdict"), pl = NSDictionary(contentsOf: sdU) as! [String: [String: Any]]
    #expect(try Set(zh.keys) == Set(en.keys) && zh.count > 1000 && pl.count >= 13 && runProc("/usr/bin/plutil", ["-lint", resURL("en").path, resURL("zh-Hans").path, sdU.path]).0 == 0)
    for (k, v) in zh { if let ev = en[k] { #expect(sp(v) == sp(ev)) } }
    for (_, v) in en { #expect(!v.allSatisfy(\.isWhitespace) && !isHan(v) && !v.contains("'") && !v.contains("\"") && !["Fiddler", "Telerik", "Proxyman", "Charles"].contains { v.localizedCaseInsensitiveContains($0) }) }
    let lEn = loc(["en"]), lZh = loc(["zh-Hans"])
    for (k, e) in pl {
      let fmt = e["NSStringLocalizedFormatKey"] as! String
      var args = sp(fmt.replacing(pRe, with: "")), next = 1
      for m in fmt.matches(of: pRe) {
        let pos = m.output.1.map(String.init) ?? "\(next)", v = e[String(m.output.2)] as! [String: Any], t = v["NSStringFormatValueTypeKey"] as! String
        next += 1
        #expect(v["NSStringFormatSpecTypeKey"] as? String == "NSStringPluralRuleType" && v["other"] is String)
        args.append("\(pos):\(["ld", "lld", "d"].contains(t) ? "d" : t)")
      }
      #expect(sp(zh[k]!).allSatisfy(args.contains))
      let ord = args.sorted { Int($0.split(separator: ":")[0])! < Int($1.split(separator: ":")[0])! }
      for n in [0, 1, 2] { #expect(!lEn.f(k, ord.map { $0.hasSuffix(":@") ? "x" : n as CVarArg }).contains("%")) }
    }
    #expect(lEn.f("statusBar.selectedRows", [1, 1]) == "1 of 1 row selected" && lEn.f("rawMessage.binaryBody", [2048]) == "<Binary body, 2,048 bytes>" && lZh.f("statusBar.selectedRows", [3, 12]) == "已选 3 / 12 行")
  }
}
