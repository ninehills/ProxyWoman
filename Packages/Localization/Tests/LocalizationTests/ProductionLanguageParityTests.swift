import Foundation
@testable import Localization
import Testing

@Suite(.productionChinese) struct ProductionLanguageParityTests {
    private func resource(_ lang: String, _ ext: String) throws -> URL {
        try #require(L10n.bundle.url(forResource: "Localizable", withExtension: ext, subdirectory: nil, localization: lang))
    }
    private func strings(_ lang: String) throws -> [String: String] { try #require(NSDictionary(contentsOf: try resource(lang, "strings")) as? [String: String]) }
    private func pluralsDict() throws -> [String: [String: Any]] { try #require(NSDictionary(contentsOf: try resource("en", "stringsdict")) as? [String: [String: Any]]) }

    private func specifiers(_ format: String) -> [String] {
        let re = try! NSRegularExpression(pattern: #"%(?:([0-9]+)\$)?[-+ #0-9.]*(?:hh|h|ll|l|q|L|z|j|t)?([@dDuUxXoOfeEgGcCsSp])"#)
        let text = format.replacingOccurrences(of: "%%", with: "")
        return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).enumerated().map { idx, m in
            let pos = Range(m.range(at: 1), in: text).map { String(text[$0]) } ?? String(idx + 1)
            let kind = Range(m.range(at: 2), in: text).map { String(text[$0]) } ?? ""
            return pos + ":" + (kind == "D" ? "d" : kind)
        }.sorted()
    }

    private func pluralArgs(_ entry: [String: Any]) throws -> [String] {
        let fmt = try #require(entry["NSStringLocalizedFormatKey"] as? String)
        var out = specifiers(fmt.replacingOccurrences(of: #"%(?:[0-9]+\$)?#@[A-Za-z0-9_]+@"#, with: "", options: .regularExpression))
        let re = try! NSRegularExpression(pattern: #"%(?:([0-9]+)\$)?#@([A-Za-z0-9_]+)@"#)
        var next = 1
        for m in re.matches(in: fmt, range: NSRange(fmt.startIndex..., in: fmt)) {
            let pos = Range(m.range(at: 1), in: fmt).map { String(fmt[$0]) } ?? String(next)
            next += 1
            let name = String(fmt[try #require(Range(m.range(at: 2), in: fmt))])
            let v = try #require(entry[name] as? [String: Any], "variable \(name)")
            #expect(v["NSStringFormatSpecTypeKey"] as? String == "NSStringPluralRuleType" && v["other"] is String)
            let t = try #require(v["NSStringFormatValueTypeKey"] as? String)
            out.append(pos + ":" + (t == "ld" || t == "lld" || t == "d" ? "d" : t))
        }
        return out
    }

    @Test func keySpecifierParityPlutilLintAndEnglishQuality() throws {
        let zh = try strings("zh-Hans"), en = try strings("en"), plurals = try pluralsDict()
        #expect(Set(zh.keys) == Set(en.keys) && zh.count > 1000)
        for (k, v) in zh { if let ev = en[k] { #expect(specifiers(v) == specifiers(ev), "\(k)") } }
        for url in [try resource("en", "strings"), try resource("zh-Hans", "strings"), try resource("en", "stringsdict")] {
            let p = Process()
            (p.executableURL, p.arguments, p.standardOutput, p.standardError) = (URL(fileURLWithPath: "/usr/bin/plutil"), ["-lint", url.path], Pipe(), Pipe())
            try p.run()
            p.waitUntilExit()
            #expect(p.terminationStatus == 0, "\(url.path)")
        }
        let pluralValues = plurals.values.flatMap { $0.values.flatMap { v -> [String] in (v as? String).map { [$0] } ?? (v as? [String: Any])?.values.compactMap { $0 as? String } ?? [] } }
        let brands = ["Fiddler", "Progress Software", "Progress Telerik", "Telerik", "Proxyman", "Charles"]
        let banned = ["terminating action", "stop action", "Recording is", "recording is", "recording limit", "traffic list", "Traffic List", "main list", "SHA1", "SHA256", "Response Size", "Server IP", "Digest Auth ", "From time", "To time"]
        let minor: Set<String> = ["a", "an", "and", "as", "at", "by", "for", "in", "of", "on", "or", "the", "to", "with"]
        for (k, v) in en {
            #expect(!v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && v.range(of: #"\p{Han}"#, options: .regularExpression) == nil && !v.contains("'") && !v.contains("\""), "\(k): \(v)")
            for b in brands { #expect(!v.localizedCaseInsensitiveContains(b), "\(k) mentions \(b)") }
            if ["rules.condition.op.", "rules.condition.field.", "rules.condition.certField.", "rules.condition.certificate.", "rules.editor3.operator.", "rules.condition.fieldGroup."].contains(where: k.hasPrefix) {
                for (i, w) in v.split(separator: " ").enumerated() {
                    let bare = String(w).trimmingCharacters(in: CharacterSet(charactersIn: "()“”"))
                    if let c = bare.first, c.isLetter, !(i > 0 && minor.contains(bare)) { #expect(c.isUppercase, "\(k): \(v)") }
                }
            }
        }
        for t in Array(en.values) + pluralValues {
            #expect(!t.contains("'") && !t.contains("\"") && !t.hasSuffix("Digest Auth"), Comment(rawValue: t))
            for b in banned { #expect(!t.contains(b), "“\(b)” in: \(t)") }
        }
        let kw = try #require(en["settings.page.general.keywords"]).lowercased()
        for w in ["language", "english", "chinese", "restart", "interface"] { #expect(kw.contains(w)) }
        #expect(en["rules.builder.matchedAt.request"] == "Matches when the request arrives." && en["rules.builder.matchedAt.response"] == "Matches when the response arrives." && en["rules.builder.matchedAt.either"] == "Matches on the request or the response.")
    }

    @Test func pluralsMatchChineseContractAndFormatCleanly() throws {
        let zh = try strings("zh-Hans"), plurals = try pluralsDict()
        let en = Localizer(bundle: L10n.bundle, preferredLanguages: ["en"]), cn = Localizer(bundle: L10n.bundle, preferredLanguages: ["zh-Hans"])
        #expect(plurals.count >= 13)
        for (key, entry) in plurals {
            let chinese = try #require(zh[key], "\(key) missing zh-Hans"), args = try pluralArgs(entry)
            let grouped = Dictionary(grouping: args) { String($0.split(separator: ":")[0]) }
            for spec in specifiers(chinese) { #expect(grouped[String(spec.split(separator: ":")[0])]?.contains(spec) == true, "\(key): \(spec)") }
            for (_, kinds) in grouped { #expect(Set(kinds).count == 1, "\(key)") }
            for count in [0, 1, 2, 1_000_000] {
                let values: [CVarArg] = args.sorted { Int($0.split(separator: ":")[0])! < Int($1.split(separator: ":")[0])! }.map { $0.hasSuffix(":@") ? "sample" : count as CVarArg }
                let text = en.format(key, arguments: values)
                #expect(!text.isEmpty && !text.contains("%") && !text.contains("#@"), "\(key) \(count): \(text)")
            }
        }
        #expect(en.format("statusBar.selectedRows", arguments: [1, 1]) == "1 of 1 row selected" && en.format("statusBar.selectedRows", arguments: [3, 12]) == "3 of 12 rows selected")
        #expect(en.format("rawMessage.binaryBody", arguments: [1]) == "<Binary body, 1 byte>" && en.format("rawMessage.binaryBody", arguments: [2048]) == "<Binary body, 2,048 bytes>")
        #expect(en.format("imagePreview.pixelDimensions", arguments: [1, 1]) == "1 × 1 pixel" && en.format("imagePreview.pixelDimensions", arguments: [640, 480]) == "640 × 480 pixels")
        #expect(en.format("webSocket.export.complete", arguments: ["1", "0", "2", 1]) == "JSONL export complete: 1 message exported, 0 omitted at cutoff, 2 missing.")
        #expect(en.format("webSocket.fragments", arguments: ["3", "2", 3, 2]) == "3 fragments in total; 2 fragment descriptions retained.")
        #expect(en.format("compose.failure.timeout", arguments: ["1", 1]) == "The Compose request didn’t finish within 1 second and was cancelled as timed out.")
        #expect(en.format("rules.editor3.groupMatchCount", arguments: [1]) == "1 match in this tab" && en.format("rules.editor3.groupMatchCount", arguments: [4]) == "4 matches in this tab")
        #expect(cn.format("statusBar.selectedRows", arguments: [3, 12]) == "已选 3 / 12 行" && cn.format("webSocket.byteCount", arguments: ["1,024", 1_024]) == "1,024 字节")
    }
}
