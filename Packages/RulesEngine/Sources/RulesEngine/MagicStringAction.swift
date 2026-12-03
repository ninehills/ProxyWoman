import FlowStore
import Foundation

public enum MagicStringError: Error, Sendable, Equatable { case empty, unrecognized, invalidArgument, localFilePath }

public enum MagicStringAction {
    public static let defaultRedirectLocation = "http://www.example.com/"
    public static let corsPreflightResponse =
        "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, POST, PUT, PATCH, DELETE, HEAD, OPTIONS\r\nAccess-Control-Allow-Headers: *\r\nAccess-Control-Max-Age: 86400\r\nContent-Length: 0\r\n\r\n"

    static let classicGifFileName = "200_FiddlerGif"
    private static let presets: [(String, PresetResponse.Preset)] = [
        ("200_SimpleHTML", .emptyHTML200), (classicGifFileName, .gif200), ("200_TransPixel", .transparentPixel200),
        ("204_NoContent", .noContent204), ("302_Redirect", .found302), ("303_RedirectWithGet", .seeOther303),
        ("304_NotModified", .notModified304), ("307_RedirectWithMethod", .temporaryRedirect307),
        ("401_AuthBasic", .unauthorized401), ("401_AuthDigest", .digestAuth401), ("403_AuthDeny", .forbidden403),
        ("404_Plain", .notFound404), ("407_ProxyAuthBasic", .proxyAuthRequired407), ("502_Unreachable", .unreachable502),
    ]
    private static let exactCommands: [String: ActionKind] = [
        "*drop": .closeConnection(.graceful), "*reset": .closeConnection(.reset),
        "*bpu": .breakpoint(direction: .request, mode: .headers), "*bpafter": .breakpoint(direction: .response, mode: .headers),
        "*corspreflightallow": .returnHandwritten(HandwrittenResponse(text: corsPreflightResponse)),
        "*replywithtunnel": .returnConnectTunnel, "*exit": noOp,
    ]

    static let noOpComment = CommentAction(mode: .findReplace, text: "", replacement: "", caseSensitive: false)
    static let noOp: ActionKind = .comment(noOpComment)
    static func isInert(_ comment: CommentAction) -> Bool { comment == noOpComment }
    public static func isExit(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "*exit" }
    static func effectiveKind(_ text: String) -> ActionKind { if case .success(let k) = resolve(text) { k } else { noOp } }

    public static func resolve(_ written: String) -> Result<ActionKind, MagicStringError> {
        let text = written.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .failure(.empty) }
        let lo = text.lowercased()
        if let exact = exactCommands[lo] { return .success(exact) }
        if lo.hasPrefix("*delay:") { return ConditionValues.wholeNumber(String(text.dropFirst(7))).map { .success(.delay(milliseconds: $0)) } ?? .failure(.invalidArgument) }
        if lo.hasPrefix("*redir:") {
            let preset = PresetResponse(preset: .temporaryRedirect307, location: String(text.dropFirst(7)))
            if case .success = preset.build() { return .success(.returnPreset(preset)) }
            return .failure(.invalidArgument)
        }
        if lo.hasPrefix("*header:") {
            let arg = text.dropFirst(8)
            guard let eq = arg.firstIndex(of: "="), eq != arg.startIndex else { return .failure(.invalidArgument) }
            let name = String(arg[..<eq]), value = String(arg[arg.index(after: eq)...])
            guard HTTPMutationValidator.isValidValue(value), !name.contains(where: { $0 == " " || $0 == ":" }) else { return .failure(.invalidArgument) }
            return .success(.editHeaders(direction: .request, operations: [.set(name: name, value: value)]))
        }
        if lo.hasPrefix("http://") || lo.hasPrefix("https://") { return mapRemote(text).map { .mapRemote($0) } }
        let bare = lo.hasPrefix("*") ? String(lo.dropFirst()) : lo
        if bare.hasSuffix(".dat"), let match = presets.first(where: { $0.0.lowercased() + ".dat" == bare }) {
            let loc = PresetResponse(preset: match.1).requiresLocation ? defaultRedirectLocation : nil
            return .success(.returnPreset(PresetResponse(preset: match.1, location: loc)))
        }
        if lo.hasPrefix("*") { return .failure(.unrecognized) }
        let b = Array(text.utf8)
        let isDrive = b.count > 2 && b[1] == 0x3A && (b[2] == 0x5C || b[2] == 0x2F) && ((0x41...0x5A).contains(b[0]) || (0x61...0x7A).contains(b[0]))
        return (text.hasPrefix("/") || text.hasPrefix("~") || isDrive) ? .failure(.localFilePath) : .failure(.unrecognized)
    }

    private static func mapRemote(_ text: String) -> Result<MapRemoteAction, MagicStringError> {
        guard let c = URLComponents(string: text), let scheme = c.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let rawHost = c.host, !rawHost.isEmpty else { return .failure(.invalidArgument) }
        let host = rawHost.hasPrefix("[") && rawHost.hasSuffix("]") ? String(rawHost.dropFirst().dropLast()) : rawHost
        let port = c.port ?? (scheme == "https" ? 443 : 80)
        guard (1...65_535).contains(port) else { return .failure(.invalidArgument) }
        var path = c.percentEncodedPath.isEmpty ? "/" : c.percentEncodedPath
        if let q = c.percentEncodedQuery { path += "?" + q }
        return .success(MapRemoteAction(targetScheme: scheme, targetHost: host, targetPort: port, path: .replace(path)))
    }
}

extension RuleAction {
    func expandingMagicString() -> RuleAction {
        guard case .magicString(let text) = kind else { return self }
        return RuleAction(MagicStringAction.effectiveKind(text), isFinal: isFinal || MagicStringAction.isExit(text))
    }
}

extension Rule {
    func expandingMagicStrings() -> Rule {
        guard actions.contains(where: { if case .magicString = $0.kind { true } else { false } }) else { return self }
        var copy = self
        copy.actions = actions.map { $0.expandingMagicString() }
        return copy
    }
}
