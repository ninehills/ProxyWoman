import Foundation
import os

public enum L10n {
  public static let bundle: Bundle = resolveBundle(appBundle: .main) { .module }
  private static let sys = Localizer(bundle: bundle, preferredLanguages: Locale.preferredLanguages), ov = OSAllocatedUnfairLock<Localizer?>(initialState: nil)
  public static var localizer: Localizer { ov.withLock { $0 } ?? sys }
  public static var locale: Locale { localizer.locale }
  package static func pinLanguageForTesting(_ code: String) { ov.withLock { $0 = Localizer(bundle: bundle, preferredLanguages: [code]) } }
  public static func string(_ key: String) -> String { localizer.string(key) }
  public static func format(_ key: String, _ args: CVarArg...) -> String { localizer.format(key, arguments: args) }
  static func resolveBundle(appBundle: Bundle, developmentBundle: () -> Bundle) -> Bundle { appBundle.resourceURL.flatMap { Bundle(url: $0.appendingPathComponent("Localization.bundle")) } ?? developmentBundle() }
}

private func canon(_ s: String) -> String { Locale.canonicalLanguageIdentifier(from: s) }

public struct Localizer: Sendable {
  private let langB, fbB: Bundle?
  public let languageCode: String, locale: Locale, supportedLanguageCodes: [String]
  public init(bundle: Bundle, preferredLanguages: [String], fallbackLanguage: String = "zh-Hans") {
    let res = bundle.localizations.filter { $0 != "Base" }, fb = canon(fallbackLanguage)
    supportedLanguageCodes = Array(Set(res.map(canon))).sorted()
    languageCode = Bundle.preferredLocalizations(from: supportedLanguageCodes, forPreferences: Array(preferredLanguages.prefix(1)) + [fb]).first ?? fb
    locale = Locale(identifier: languageCode)
    func lp(_ c: String) -> Bundle? { res.first { canon($0) == c }.flatMap { bundle.url(forResource: $0, withExtension: "lproj") }.flatMap(Bundle.init(url:)) }
    (langB, fbB) = (lp(languageCode), lp(fb))
  }
  public func string(_ key: String) -> String {
    let m = "\u{0}missing-localization\u{0}"
    if let v = langB?.localizedString(forKey: key, value: m, table: "Localizable"), v != m { return v }
    return fbB?.localizedString(forKey: key, value: key, table: "Localizable") ?? key
  }
  public func format(_ key: String, arguments: [CVarArg]) -> String { String(format: string(key), locale: locale, arguments: arguments) }
}

public enum LanguageChoice: String, CaseIterable, Sendable {
  case system, simplifiedChinese = "zh-Hans", english = "en"
  var ov: [String]? { self == .system ? nil : [rawValue] }
  public var nativeName: String? { switch self { case .system: nil case .simplifiedChinese: "简体中文" case .english: "English" } }
  public func resolvedLanguageCode(systemLanguages: [String], bundle: Bundle) -> String { Localizer(bundle: bundle, preferredLanguages: ov ?? systemLanguages).languageCode }
  public func changesLanguage(from currentLanguageCode: String, systemLanguages: [String]?, bundle: Bundle) -> Bool {
    ov == nil && systemLanguages == nil ? true : resolvedLanguageCode(systemLanguages: systemLanguages ?? [], bundle: bundle) != currentLanguageCode
  }
}

public struct LanguagePreference {
  public static let key = "AppleLanguages"
  private let defaults: UserDefaults, domain: String
  public init(defaults: UserDefaults, domainName: String) { (self.defaults, domain) = (defaults, domainName) }
  public static var standard: LanguagePreference { LanguagePreference(defaults: .standard, domainName: Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName) }
  public static var systemLanguages: [String]? { UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?[key] as? [String] }
  public var choice: LanguageChoice {
    get {
      switch (defaults.persistentDomain(forName: domain)?[Self.key] as? [String])?.first.map({ Locale(identifier: $0).language.languageCode?.identifier ?? $0 }) {
      case "zh": .simplifiedChinese
      case "en": .english
      default: .system
      }
    }
    nonmutating set { if let v = newValue.ov { defaults.set(v, forKey: Self.key) } else { defaults.removeObject(forKey: Self.key) } }
  }
}
