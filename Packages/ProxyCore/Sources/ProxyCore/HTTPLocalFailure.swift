import Localization

enum HTTPLocalFailureCode: String, Sendable, CaseIterable {
    case breakpointBodyTooLarge = "breakpoint.bodyTooLarge", breakpointBodyUnavailable = "breakpoint.bodyUnavailable"
    case breakpointCapacity = "breakpoint.capacity", breakpointTimeout = "breakpoint.timeout", breakpointCancelled = "breakpoint.cancelled"
    case upstreamUnreachable = "upstream.unreachable", upstreamTLSFailed = "upstream.tlsFailed"
    case pendingBytesExceeded = "request.pendingBytesExceeded", requestUntranslatable = "request.untranslatable"
    case responseUntranslatable = "response.untranslatable", serviceUnavailable = "proxy.serviceUnavailable", gatewayTimeout = "proxy.gatewayTimeout"
    case ruleRejected = "rule.rejected", ruleSelfTarget = "rule.selfTarget", ruleActionUnsupported = "rule.actionUnsupported"
    case ruleLocalAssetUnavailable = "rule.localAssetUnavailable", ruleClosed = "rule.closed", blockedByList = "traffic.blocked"
    case rewriteBodyTooLarge = "rewrite.bodyTooLarge", rewriteBodyTimeout = "rewrite.bodyTimeout", rewriteBodyUnavailable = "rewrite.bodyUnavailable"
    case peekBodyTimeout = "peek.bodyTimeout", peekBodyUnavailable = "peek.bodyUnavailable"
    case peekResponseBodyTimeout = "peek.responseBodyTimeout", peekResponseBodyUnavailable = "peek.responseBodyUnavailable"
}

enum HTTPLocalFailureText {
    private static func key(_ code: HTTPLocalFailureCode, prefix: String) -> String {
        let parts = code.rawValue.split(separator: ".", maxSplits: 1)
        precondition(parts.count == 2 && parts[0] == prefix, "unexpected local failure code")
        let tail = parts[1]
        return "proxyLocalFailure.\(prefix)\(tail.prefix(1).uppercased())\(tail.dropFirst())"
    }
    static func breakpoint(_ code: HTTPLocalFailureCode, localizer: Localizer = L10n.localizer) -> String { localizer.string(key(code, prefix: "breakpoint")) }
    static func rewrite(_ code: HTTPLocalFailureCode, limitMiB: Int, localizer: Localizer = L10n.localizer) -> String {
        let k = key(code, prefix: "rewrite")
        return code == .rewriteBodyTooLarge ? localizer.format(k, arguments: [limitMiB]) : localizer.string(k)
    }
    static func peek(_ code: HTTPLocalFailureCode, localizer: Localizer = L10n.localizer) -> String { localizer.string(key(code, prefix: "peek")) }
    static func page(productName: String, message: String, localizer: Localizer = L10n.localizer) -> String { localizer.format("proxyLocalFailure.page", arguments: [productName, message]) }
    static func unreachable(authority: String, reason: String, localizer: Localizer = L10n.localizer) -> String { localizer.format("proxyLocalFailure.unreachable", arguments: [authority, reason]) }
    static func serviceUnavailable(reason: String, localizer: Localizer = L10n.localizer) -> String { localizer.format("proxyLocalFailure.serviceUnavailable", arguments: [reason]) }
    static func gatewayTimeout(reason: String, localizer: Localizer = L10n.localizer) -> String { localizer.format("proxyLocalFailure.gatewayTimeout", arguments: [reason]) }
    static func ruleRejected(code: String, localizer: Localizer = L10n.localizer) -> String { localizer.format("proxyLocalFailure.ruleRejected", arguments: [code]) }
    static func ruleSelfTarget(authority: String, localizer: Localizer = L10n.localizer) -> String { localizer.format("proxyLocalFailure.ruleSelfTarget", arguments: [authority]) }
    static func localAssetUnavailable(localizer: Localizer = L10n.localizer) -> String { localizer.string("proxyLocalFailure.localAssetUnavailable") }
    static func blocked(authority: String, localizer: Localizer = L10n.localizer) -> String { localizer.format("proxyLocalFailure.blocked", arguments: [authority]) }
    static func ruleActionUnsupported(action: String, localizer: Localizer = L10n.localizer) -> String { localizer.format("proxyLocalFailure.ruleActionUnsupported", arguments: [action]) }
    static func ruleClosed(ruleName: String, localizer: Localizer = L10n.localizer) -> String { localizer.format("proxyLocalFailure.ruleClosed", arguments: [ruleName]) }
}

enum HTTPTransportError: String, Error {
    case cancelled, closed, acquisitionTimedOut, capacityExceeded, pendingBytesExceeded
    func description(localizer: Localizer = L10n.localizer) -> String { localizer.format("proxyTransport.\(rawValue)", arguments: []) }
}

enum HTTP2TransportError: Error {
    case unsupportedALPN(String), invalidAuthority, headerLimitExceeded, draining
    func description(localizer: Localizer = L10n.localizer) -> String {
        switch self {
        case .unsupportedALPN(let token): localizer.format("proxyHTTP2.unsupportedALPN", arguments: [token])
        case .invalidAuthority: localizer.format("proxyHTTP2.invalidAuthority", arguments: [])
        case .headerLimitExceeded: localizer.format("proxyHTTP2.headerLimitExceeded", arguments: [])
        case .draining: localizer.format("proxyHTTP2.draining", arguments: [])
        }
    }
}

enum HTTPTranslationError: String, Error {
    case invalidHeader, invalidContentLength, unsupportedTransferCoding, requestLengthRequired, invalidFraming
    func description(localizer: Localizer = L10n.localizer) -> String { localizer.format("httpTranslation.\(rawValue)", arguments: []) }
}
