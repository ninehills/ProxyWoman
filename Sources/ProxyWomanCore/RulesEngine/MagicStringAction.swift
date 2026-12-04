import Foundation

private let msCors = "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, POST, PUT, PATCH, DELETE, HEAD, OPTIONS\r\nAccess-Control-Allow-Headers: *\r\nAccess-Control-Max-Age: 86400\r\nContent-Length: 0\r\n\r\n"
private let msPresets: [(String, PresetResponse.Preset)] = [
  ("200_SimpleHTML", .emptyHTML200), ("200_FiddlerGif", .gif200), ("200_TransPixel", .transparentPixel200),
  ("204_NoContent", .noContent204), ("302_Redirect", .found302), ("303_RedirectWithGet", .seeOther303),
  ("304_NotModified", .notModified304), ("307_RedirectWithMethod", .temporaryRedirect307),
  ("401_AuthBasic", .unauthorized401), ("401_AuthDigest", .digestAuth401), ("403_AuthDeny", .forbidden403),
  ("404_Plain", .notFound404), ("407_ProxyAuthBasic", .proxyAuthRequired407), ("502_Unreachable", .unreachable502),
]
private let msNoOp: AKind = .comment(MagicStringAction.noOpComment)
private let msExact: [String: AKind] = [
  "*drop": .closeConnection(.graceful), "*reset": .closeConnection(.reset),
  "*bpu": .breakpoint(direction: .request, mode: .headers), "*bpafter": .breakpoint(direction: .response, mode: .headers),
  "*corspreflightallow": .returnHandwritten(.init(text: msCors)), "*replywithtunnel": .returnConnectTunnel, "*exit": msNoOp,
]
enum MagicStringError: Error, Equatable { case empty, unrecognized, badArg, localFilePath }
public enum MagicStringAction {
  static let defaultRedirectLocation = "http://www.example.com/"
  static let noOpComment = CommentAction(mode: .findReplace, text: "", replacement: "", caseSensitive: false)
  static func isInert(_ c: CommentAction) -> Bool { c == noOpComment }
  static func isExit(_ t: String) -> Bool { t.trimAll.lo == "*exit" }
  static func effectiveKind(_ t: String) -> AKind { if case .success(let k) = resolve(t) { k } else { msNoOp } }
  static func resolve(_ written: String) -> Result<AKind, MagicStringError> {
    let t = written.trimAll
    guard !t.isEmpty else { return .failure(.empty) }
    let lo = t.lo
    if let k = msExact[lo] { return .success(k) }
    if lo.hasPrefix("*delay:") { return wholeNum(String(t.dropFirst(7))).map { .success(.delay(milliseconds: $0)) } ?? .failure(.badArg) }
    if lo.hasPrefix("*redir:") {
      let p = PresetResponse(preset: .temporaryRedirect307, location: String(t.dropFirst(7)))
      return (try? p.build().get()) != nil ? .success(.returnPreset(p)) : .failure(.badArg)
    }
    if lo.hasPrefix("*header:") {
      let arg = t.dropFirst(8)
      guard let eq = arg.firstIndex(of: "="), eq != arg.startIndex else { return .failure(.badArg) }
      let n = String(arg[..<eq]), v = String(arg[arg.index(after: eq)...])
      guard MutVal.okVal(v), !n.contains(where: { $0 == " " || $0 == ":" }) else { return .failure(.badArg) }
      return .success(.editHeaders(direction: .request, operations: [.set(name: n, value: v)]))
    }
    if lo.hasPrefix("http://") || lo.hasPrefix("https://") {
      guard let c = URLComponents(string: t), let sch = c.scheme?.lo, sch == "http" || sch == "https", let raw = c.host, !raw.isEmpty else { return .failure(.badArg) }
      let port = c.port ?? (sch == "https" ? 443 : 80)
      guard (1...65_535).contains(port) else { return .failure(.badArg) }
      let path = (c.percentEncodedPath.isEmpty ? "/" : c.percentEncodedPath) + (c.percentEncodedQuery.map { "?\($0)" } ?? "")
      return .success(.mapRemote(.init(targetScheme: sch, targetHost: raw.unbracket, targetPort: port, path: .replace(path))))
    }
    let bare = lo.hasPrefix("*") ? String(lo.dropFirst()) : lo
    if bare.hasSuffix(".dat"), let m = msPresets.first(where: { $0.0.lo + ".dat" == bare }) {
      return .success(.returnPreset(.init(preset: m.1, location: PresetResponse(preset: m.1).requiresLocation ? defaultRedirectLocation : nil)))
    }
    if lo.hasPrefix("*") { return .failure(.unrecognized) }
    let b = Array(t.utf8), drv = b.count > 2 && b[1] == 58 && (b[2] == 92 || b[2] == 47) && isAlpha(b[0])
    return (t.hasPrefix("/") || t.hasPrefix("~") || drv) ? .failure(.localFilePath) : .failure(.unrecognized)
  }
}
extension REAct {
  func expanded() -> REAct {
    guard case .magicString(let t) = kind else { return self }
    return .init(MagicStringAction.effectiveKind(t), isFinal: isFinal || MagicStringAction.isExit(t))
  }
}
extension Rule {
  func expandingMagicStrings() -> Rule {
    guard actions.contains(where: { if case .magicString = $0.kind { true } else { false } }) else { return self }
    var c = self
    c.actions = actions.map { $0.expanded() }
    return c
  }
}
