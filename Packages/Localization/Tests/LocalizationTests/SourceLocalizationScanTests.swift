import Foundation
@testable import Localization
import Testing

private let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func productionSwiftFiles() throws -> [String] {
    let pkgs = repoRoot.appendingPathComponent("Packages")
    let roots = [repoRoot.appendingPathComponent("Sources/ProxyWomanCore"), repoRoot.appendingPathComponent("App")]
        + (try FileManager.default.contentsOfDirectory(atPath: pkgs.path)).map { pkgs.appendingPathComponent($0).appendingPathComponent("Sources") }
    return roots.flatMap { dir -> [String] in
        guard let e = FileManager.default.enumerator(atPath: dir.path) else { return [] }
        return e.compactMap { ($0 as? String).flatMap { $0.hasSuffix(".swift") ? String(dir.appendingPathComponent($0).path.dropFirst(repoRoot.path.count + 1)) : nil } }
    }.sorted()
}

private func isHan(_ s: Unicode.Scalar) -> Bool { (0x4E00...0x9FFF).contains(s.value) || (0x3400...0x4DBF).contains(s.value) }

private func hanStringLiterals(in source: String) -> [(line: Int, literal: String)] {
    enum State { case code, lineComment, blockComment, string, multiline }
    let chars = Array(source.unicodeScalars)
    var found: [(Int, String)] = [], state = State.code, depth = 0, line = 1, start = 0, litLine = 1, i = 0
    while i < chars.count {
        let c = chars[i], n: Unicode.Scalar? = i + 1 < chars.count ? chars[i + 1] : nil, t: Unicode.Scalar? = i + 2 < chars.count ? chars[i + 2] : nil
        if c == "\n" { line += 1 }
        switch state {
        case .code:
            if c == "/", n == "/" { (state, i) = (.lineComment, i + 1) }
            else if c == "/", n == "*" { (state, depth, i) = (.blockComment, 1, i + 1) }
            else if c == "\"", n == "\"", t == "\"" { (state, start, litLine, i) = (.multiline, i, line, i + 2) }
            else if c == "\"" { (state, start, litLine) = (.string, i, line) }
        case .lineComment where c == "\n": state = .code
        case .blockComment:
            if c == "/", n == "*" { (depth, i) = (depth + 1, i + 1) }
            else if c == "*", n == "/" { (depth, i, state) = (depth - 1, i + 1, depth == 1 ? .code : .blockComment) }
        case .string:
            if c == "\\", n == "(" {
                var p = 1
                i += 2
                while i < chars.count, p > 0 {
                    if chars[i] == "\n" { line += 1 }
                    p += chars[i] == "(" ? 1 : (chars[i] == ")" ? -1 : 0)
                    i += 1
                }
                i -= 1
            } else if c == "\\" { i += 1 }
            else if c == "\"" {
                if chars[start..<(i + 1)].contains(where: isHan) { found.append((litLine, String(String.UnicodeScalarView(chars[start..<(i + 1)])))) }
                state = .code
            }
        case .multiline:
            if c == "\\" { i += 1 }
            else if c == "\"", n == "\"", t == "\"" {
                if chars[start..<(i + 3)].contains(where: isHan) { found.append((litLine, String(String.UnicodeScalarView(chars[start..<(i + 3)])))) }
                (state, i) = (.code, i + 2)
            }
        default: break
        }
        i += 1
    }
    return found
}

@Suite(.productionChinese) struct SourceLocalizationScanTests {
    @Test func hanScannerAndProductionHanAllowlist() throws {
        let sample = "// 注释 \"中文\"\n/* 块 /* 嵌套 */ 注释 */\nlet a = \"plain\"\nlet b = \"中文 \\(n) 字\"\nlet c = \"\"\"\n多行\n\"\"\"\n"
        #expect(hanStringLiterals(in: sample).map(\.line) == [4, 5])
        let allowed = [("Sources/ProxyWomanCore/FlowStore/", "\"未知\""), ("Packages/Localization/Sources/", "\"简体中文\"")]
        let files = try productionSwiftFiles()
        #expect(!files.isEmpty)
        var offenders: [String] = []
        for file in files {
            let text = try String(contentsOf: repoRoot.appendingPathComponent(file), encoding: .utf8)
            for hit in hanStringLiterals(in: text) where !allowed.contains(where: { file.hasPrefix($0.0) && $0.1 == hit.literal }) {
                offenders.append("\(file):\(hit.line) \(hit.literal)")
            }
        }
        #expect(offenders == [])
    }

    @Test func directL10nLiteralsExistInBothProductionTables() throws {
        func table(_ lang: String) throws -> Set<String> {
            let url = try #require(L10n.bundle.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: lang))
            return Set((try #require(NSDictionary(contentsOf: url) as? [String: String])).keys)
        }
        let re = try NSRegularExpression(pattern: #"L10n\.(?:string|format)\(\s*"([^"\\]+)""#)
        var used = Set<String>()
        for file in try productionSwiftFiles() {
            let text = try String(contentsOf: repoRoot.appendingPathComponent(file), encoding: .utf8)
            for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) { used.insert((text as NSString).substring(with: m.range(at: 1))) }
        }
        let zhKeys = try table("zh-Hans"), enKeys = try table("en")
        #expect(!used.isEmpty && used.subtracting(zhKeys).isEmpty && used.subtracting(enKeys).isEmpty)
    }
}
