import Foundation
import os

public enum L10n {
    public static let bundle: Bundle = resolveBundle(appBundle: .main) { .module }
    private static let systemLocalizer = Localizer(bundle: bundle, preferredLanguages: Locale.preferredLanguages)
    private static let testOverride = OSAllocatedUnfairLock<Localizer?>(initialState: nil)
    public static var localizer: Localizer { testOverride.withLock { $0 } ?? systemLocalizer }
    public static var locale: Locale { localizer.locale }
    package static func pinLanguageForTesting(_ languageCode: String) {
        let override = Localizer(bundle: bundle, preferredLanguages: [languageCode])
        testOverride.withLock { $0 = override }
    }
    public static func string(_ key: String) -> String { localizer.string(key) }
    public static func format(_ key: String, _ arguments: CVarArg...) -> String { localizer.format(key, arguments: arguments) }
    static func resolveBundle(appBundle: Bundle, developmentBundle: () -> Bundle) -> Bundle {
        appBundle.resourceURL.flatMap { Bundle(url: $0.appendingPathComponent("Localization.bundle")) } ?? developmentBundle()
    }
}

public struct Localizer: Sendable {
    private let languageBundle, fallbackBundle: Bundle?
    public let languageCode: String, locale: Locale, supportedLanguageCodes: [String]

    public init(bundle: Bundle, preferredLanguages: [String], fallbackLanguage: String = "zh-Hans") {
        let resLangs = bundle.localizations.filter { $0 != "Base" }
        supportedLanguageCodes = Array(Set(resLangs.map(Locale.canonicalLanguageIdentifier(from:)))).sorted()
        let fallback = Locale.canonicalLanguageIdentifier(from: fallbackLanguage)
        languageCode = Bundle.preferredLocalizations(from: supportedLanguageCodes, forPreferences: Array(preferredLanguages.prefix(1)) + [fallback]).first ?? fallback
        locale = Locale(identifier: languageCode)
        func lproj(_ code: String) -> Bundle? {
            resLangs.first { Locale.canonicalLanguageIdentifier(from: $0) == code }.flatMap { bundle.url(forResource: $0, withExtension: "lproj") }.flatMap(Bundle.init(url:))
        }
        (languageBundle, fallbackBundle) = (lproj(languageCode), lproj(fallback))
    }

    public func string(_ key: String) -> String {
        let missing = "\u{0}missing-localization\u{0}"
        if let v = languageBundle?.localizedString(forKey: key, value: missing, table: "Localizable"), v != missing { return v }
        return fallbackBundle?.localizedString(forKey: key, value: key, table: "Localizable") ?? key
    }

    public func format(_ key: String, arguments: [CVarArg]) -> String { String(format: string(key), locale: locale, arguments: arguments) }
}

public enum LanguageChoice: String, CaseIterable, Sendable {
    case system, simplifiedChinese = "zh-Hans", english = "en"
    var overrideValue: [String]? { self == .system ? nil : [rawValue] }
    public var nativeName: String? { switch self { case .system: nil case .simplifiedChinese: "简体中文" case .english: "English" } }
    public func resolvedLanguageCode(systemLanguages: [String], bundle: Bundle) -> String {
        Localizer(bundle: bundle, preferredLanguages: overrideValue ?? systemLanguages).languageCode
    }
    public func changesLanguage(from currentLanguageCode: String, systemLanguages: [String]?, bundle: Bundle) -> Bool {
        overrideValue == nil && systemLanguages == nil ? true : resolvedLanguageCode(systemLanguages: systemLanguages ?? [], bundle: bundle) != currentLanguageCode
    }
}

public struct LanguagePreference {
    public static let key = "AppleLanguages"
    private let defaults: UserDefaults, domainName: String
    public init(defaults: UserDefaults, domainName: String) { (self.defaults, self.domainName) = (defaults, domainName) }
    public static var standard: LanguagePreference { LanguagePreference(defaults: .standard, domainName: Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName) }
    public static var systemLanguages: [String]? { UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?[key] as? [String] }
    public var choice: LanguageChoice {
        get {
            let stored = defaults.persistentDomain(forName: domainName)?[Self.key] as? [String]
            return switch stored?.first.map({ Locale(identifier: $0).language.languageCode?.identifier ?? $0 }) {
            case "zh": .simplifiedChinese
            case "en": .english
            default: .system
            }
        }
        nonmutating set {
            if let v = newValue.overrideValue { defaults.set(v, forKey: Self.key) } else { defaults.removeObject(forKey: Self.key) }
        }
    }
}
