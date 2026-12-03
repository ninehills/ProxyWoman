import Foundation
@testable import Localization
import Testing

private let repoRoot = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { u, _ in u.deletingLastPathComponent() }

@Suite(.productionChinese) struct SourceLocalizationScanTests {
  private func strip(_ s: String) -> String {
    let ch = Array(s)
    var out = "", i = 0, d = 0, q = false
    while i < ch.count {
      let c = ch[i], n: Character? = i + 1 < ch.count ? ch[i + 1] : nil
      if d > 0 { (d, i) = c == "/" && n == "*" ? (d + 1, i + 2) : (c == "*" && n == "/" ? (d - 1, i + 2) : (d, i + 1)) }
      else if q {
        out.append(c)
        if c == "\\", let n { out.append(n) } else if c == "\"" { q = false }
        i += c == "\\" && n != nil ? 2 : 1
      } else if c == "/", n == "/" { while i < ch.count && !ch[i].isNewline { i += 1 } }
      else if c == "/", n == "*" { (d, i) = (1, i + 2) }
      else {
        q = q || c == "\""
        out.append(c)
        i += 1
      }
    }
    return out
  }
  @Test func hanScannerAndDirectL10nKeys() throws {
    let pkgs = repoRoot.p("Packages"), keyRe = /L10n\.(?:string|format)\(\s*"([^"\\]+)"/, strRe = /"""[\s\S]*?"""|"(?:\\.|[^"\\\n])*"/
    let hits: (String) -> [String] = { strip($0).matches(of: strRe).map { String($0.output) }.filter(isHan) }
    #expect(hits("// \"中文\"\n/* /* \"块\" */ */\n\"ok\" \"中文\"") == ["\"中文\""])
    let dirs = [repoRoot.p("Sources/ProxyWomanCore"), repoRoot.p("App")] + (try fm.contentsOfDirectory(atPath: pkgs.path)).map { pkgs.p("\($0)/Sources") }
    let ok = [("Sources/ProxyWomanCore/FlowStore/", "\"未知\""), ("Packages/Localization/Sources/", "\"简体中文\"")]
    var bad: [String] = [], used = Set<String>()
    for d in dirs {
      for rel in (fm.enumerator(atPath: d.path)?.compactMap { $0 as? String } ?? []) where rel.hasSuffix(".swift") {
        let u = d.p(rel), f = String(u.path.dropFirst(repoRoot.path.count + 1)), t = try String(contentsOf: u, encoding: .utf8)
        for h in hits(t) where !ok.contains(where: { f.hasPrefix($0.0) && $0.1 == h }) { bad.append("\(f):\(h)") }
        for m in t.matches(of: keyRe) { used.insert(String(m.output.1)) }
      }
    }
    #expect(bad.isEmpty && !used.isEmpty && used.subtracting(loadStrings("zh-Hans").keys).isEmpty && used.subtracting(loadStrings("en").keys).isEmpty)
  }
}

@Suite(.serialized, .productionChinese) struct PackagingTests {
  private func run(_ langs: String = "zh-Hans en", rel: Bool = false, hlp: Bool = true, pl: Bool = false, args: [String] = [], env: [String: String] = [:], post: String = "") throws -> (Int32, String, URL, URL) {
    let dir = fm.temporaryDirectory.p(UUID().uuidString), out = dir.p("build/ProxyWoman.app")
    let cmd = """
    set -e
    D=$1 R=$2 REL=$3 HLP=$4 PL=$5 LANGS=$6 POST=$7 B=ProxyWoman_Localization.bundle S=Localizable.strings
    RES=$1/Packages/Localization/Sources/Localization/Resources; RR=$D/bld/$B; [[ $REL == 1 ]] && RR=$RR/Contents/Resources
    mkdir -p "$D/bin" "$D/bld" "$RES" "$RR/zh-hans.lproj" "$D/scripts" "$D/App/Resources" "$D/build/ProxyWoman.app"
    cp "$R/scripts/build-app.sh" "$D/scripts/"; cp "$R/App/Resources/"{AppIcon.icns,menubar-diamond*.png} "$D/App/Resources/"
    [[ $REL == 1 ]] && printf '<plist version="1.0"><dict><key>CFBundleDevelopmentRegion</key><string>zh-Hans</string></dict></plist>' > "$D/bld/$B/Contents/Info.plist"
    printf '"common.cancel"="取消";' > "$RR/zh-hans.lproj/$S"; printf e > "$D/bld/ProxyWoman"; [[ $HLP == 1 ]] && printf h > "$D/bld/proxywoman-mcp"
    for l in $LANGS; do
      mkdir -p "$RES/$l.lproj"; printf '"common.cancel"="fx";' > "$RES/$l.lproj/$S"
      [[ $PL == 1 && $l == en ]] && printf '<plist version="1.0"><dict/></plist>' > "$RES/$l.lproj/${S}dict"
      [[ $l != zh-Hans ]] && cp -R "$RES/$l.lproj" "$RR/$l.lproj"
    done
    eval "$POST"
    if [[ $REL == 1 ]]; then for a in arm64 x86_64; do
      mkdir -p "$D/bld/$a"; printf 'e %s\\n' "$a" > "$D/bld/$a/ProxyWoman"
      [[ $HLP == 1 ]] && printf 'h %s\\n' "$a" > "$D/bld/$a/proxywoman-mcp"; cp -R "$D/bld/$B" "$D/bld/$a/"
    done; fi
    printf '#!/bin/bash\\nprintf "%%s\\\\n" "$@" >> "$FB/a"\\na="" p=""\\nfor x in "$@"; do [[ $p == --arch ]] && a=$x; p=$x; done\\n' > "$D/bin/swift"
    printf '[[ " $* " == *" --show-bin-path "* ]] && echo "$FB${a:+/$a}" || true\\n' >> "$D/bin/swift"
    printf '#!/bin/bash\\n' > "$D/bin/codesign"; printf '#!/bin/bash\\n[[ $1 == -create ]] && cat "$2" "$3" > "$5" || [[ $2 == -verify_arch ]] || exit 64\\n' > "$D/bin/lipo"
    chmod +x "$D/bin/"*; printf ok > "$D/build/ProxyWoman.app/ex"; export PATH="$D/bin:/usr/bin:/bin:/usr/sbin:/sbin" FB="$D/bld"; shift 7; exec bash "$D/scripts/build-app.sh" "$@"
    """
    let (st, s) = try runProc("/bin/bash", ["-c", cmd, "_", dir.path, repoRoot.path, rel ? "1" : "0", hlp ? "1" : "0", pl ? "1" : "0", langs, post] + args, env)
    return (st, s, dir, out)
  }
  @Test func debugUniversalAndFailures() throws {
    func rd(_ u: URL, _ p: String) -> String? { try? String(contentsOf: u.p(p), encoding: .utf8) }
    func locs(_ u: URL) throws -> [String]? { (try PropertyListSerialization.propertyList(from: Data(contentsOf: u.p("Contents/Info.plist")), format: nil) as? [String: Any])?["CFBundleLocalizations"] as? [String] }
    let (s1, _, d1, o1) = try run(pl: true, args: ["debug", "--jobs", "2"])
    defer { try? fm.removeItem(at: d1) }
    #expect(try s1 == 0 && rd(d1, "bld/a")?.contains("--jobs\n2\n") == true && fm.fileExists(atPath: o1.p("Contents/MacOS/proxywoman-mcp").path) && locs(o1) == ["en", "zh-Hans"])
    let (s2, _, d2, o2) = try run("zh-Hans en Zh-Hant", rel: true, env: ["LC_ALL": "en_US.UTF-8"])
    defer { try? fm.removeItem(at: d2) }
    let b2 = try #require(Bundle(url: o2.p("Contents/Resources/Localization.bundle")))
    #expect(try s2 == 0 && locs(o2) == ["Zh-Hant", "en", "zh-Hans"] && rd(o2, "Contents/MacOS/ProxyWoman") == "e arm64\ne x86_64\n" && loc(["de"], b2).string("common.cancel") == "取消")
    for (hlp, pl, msg, post) in [(false, false, "Missing helper executable", ""), (true, true, "Invalid localization plural rules for en in", #"printf '<bad' > "$RR/en.lproj/${S}dict""#)] {
      let (st, o, d, out) = try run(hlp: hlp, pl: pl, args: ["debug"], post: post)
      defer { try? fm.removeItem(at: d) }
      #expect(st != 0 && o.contains(msg) && rd(out, "ex") == "ok")
    }
  }
}
