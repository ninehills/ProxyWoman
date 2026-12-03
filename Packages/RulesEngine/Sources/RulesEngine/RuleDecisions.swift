import FlowStore
import Foundation

public enum RuleRoute: Sendable, Equatable {
    case original, remote(MapRemoteAction), local(MapLocalAction), localDirectory(DirectoryRoute)
    case generated(GeneratedResponse), close(CloseMode, ruleID: UUID)
}

public struct DirectoryRoute: Sendable, Equatable {
    public var action: MapLocalDirectoryAction
    public var subpath: DirectorySubpath
    public var method: String
    public init(action: MapLocalDirectoryAction, subpath: DirectorySubpath, method: String) {
        (self.action, self.subpath, self.method) = (action, subpath, method)
    }
}

public struct RequestRuleDecision: Sendable, Equatable {
    public var effectiveHead: HTTPMessageHead
    public var route: RuleRoute
    public var breakpoint: BreakpointPauseMode?
    public var matches: RuleMatchSummary
    public var bodyRewrites: [BodyRewriteStep] = []
    public var rulesModified = false
    public var carry: RuleCarry?
    public var annotations: [FlowAnnotation] = []
    public var delayMilliseconds = 0
}

public struct ResponseReplacement: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case file(MapLocalAction), generated(GeneratedResponse), close(CloseMode) }
    public var kind: Kind
    public var ruleID: UUID
    public var actionIndex: Int?
    public init(_ kind: Kind, ruleID: UUID, actionIndex: Int?) { (self.kind, self.ruleID, self.actionIndex) = (kind, ruleID, actionIndex) }

    public var route: RuleRoute? {
        switch kind {
        case .file(let a): .local(a)
        case .generated(let r): .generated(r)
        case .close: nil
        }
    }
}

public struct ResponseRuleDecision: Sendable, Equatable {
    public var effectiveHead: HTTPMessageHead
    public var breakpoint: BreakpointPauseMode?
    public var matches: RuleMatchSummary
    public var bodyRewrites: [BodyRewriteStep] = []
    public var statusRewrite: Int?
    public var statusReason: String?
    public var rulesModified = false
    public var annotations: [FlowAnnotation] = []
    public var recordedRequestActions: [RecordedRequestAction] = []
    public var replacement: ResponseReplacement?
    public var delayMilliseconds = 0
    public var carry: ResponseCarry

    init(
        effectiveHead: HTTPMessageHead, breakpoint: BreakpointPauseMode?, matches: RuleMatchSummary,
        bodyRewrites: [BodyRewriteStep] = [], statusRewrite: Int? = nil, statusReason: String? = nil,
        rulesModified: Bool = false, annotations: [FlowAnnotation] = [], recordedRequestActions: [RecordedRequestAction] = [],
        replacement: ResponseReplacement? = nil, delayMilliseconds: Int = 0, carry: ResponseCarry? = nil
    ) {
        (self.effectiveHead, self.breakpoint, self.matches, self.bodyRewrites, self.statusRewrite, self.statusReason) = (
            effectiveHead, breakpoint, matches, bodyRewrites, statusRewrite, statusReason)
        (self.rulesModified, self.annotations, self.recordedRequestActions, self.replacement, self.delayMilliseconds, self.carry) = (
            rulesModified, annotations, recordedRequestActions, replacement, delayMilliseconds,
            carry ?? ResponseCarry(finalStop: nil, head: effectiveHead))
    }
}

public struct ResponseCarry: Sendable, Equatable {
    public var finalStop: RuleCarry.FinalStop?
    public var status: Int
    public var headers: [HeaderField]
    public var body: BodyPeek

    public init(finalStop: RuleCarry.FinalStop?, status: Int, headers: [HeaderField], body: BodyPeek = .notCollected) {
        (self.finalStop, self.status, self.headers, self.body) = (finalStop, status, headers, body)
    }

    init(finalStop: RuleCarry.FinalStop?, head: HTTPMessageHead) {
        var status = 0
        if case .response(let code, _, _) = head { status = code }
        self.init(finalStop: finalStop, status: status, headers: head.headers)
    }
}

public struct CompletionRuleDecision: Sendable, Equatable {
    public var matches: RuleMatchSummary
    public var annotations: [FlowAnnotation]
    public init(matches: RuleMatchSummary, annotations: [FlowAnnotation] = []) { (self.matches, self.annotations) = (matches, annotations) }
}

public struct RuleEvaluationError: Error, Equatable, Sendable {
    public let mutation: HTTPMutationError
    public let matches: RuleMatchSummary
    public let annotations: [FlowAnnotation]
    public init(mutation: HTTPMutationError, matches: RuleMatchSummary, annotations: [FlowAnnotation] = []) {
        (self.mutation, self.matches, self.annotations) = (mutation, matches, annotations)
    }
}

public enum ConnectToolDecision: Sendable { case decrypt, tunnel }

public struct ConnectRuleDecision: Sendable, Equatable {
    public enum Disposition: Sendable, Equatable { case proceed, noDecrypt, close(CloseMode, ruleID: UUID) }
    public var disposition: Disposition
    public var matches: RuleMatchSummary
    public var annotations: [FlowAnnotation]
    public var finalStop: RuleCarry.FinalStop?
    public init(disposition: Disposition = .proceed, matches: RuleMatchSummary, annotations: [FlowAnnotation] = [], finalStop: RuleCarry.FinalStop? = nil) {
        (self.disposition, self.matches, self.annotations, self.finalStop) = (disposition, matches, annotations, finalStop)
    }
}

public struct ExchangeFacts: Sendable, Equatable {
    public enum AppLookup: Sendable, Equatable { case known(ClientApp), unknown, notApplicable }
    public var clientIP: String?
    public var remoteIP: String?
    public var clientHTTPVersion: HTTPWireVersion?
    public var upstreamHTTPVersion: HTTPWireVersion?
    public var clientTLSVersion: String?
    public var upstreamTLSVersion: String?
    public var certificate: CertificateSummary?
    public var app: AppLookup
    public var requestStartedAt: Date
    public var timeZone: TimeZone
    public var comment: String?
    public var rulesModified: Bool
    public var isPausedAtBreakpoint: Bool

    public init(
        clientIP: String? = nil, remoteIP: String? = nil, clientHTTPVersion: HTTPWireVersion? = nil,
        upstreamHTTPVersion: HTTPWireVersion? = nil, clientTLSVersion: String? = nil, upstreamTLSVersion: String? = nil,
        certificate: CertificateSummary? = nil, app: AppLookup = .notApplicable, requestStartedAt: Date = .now,
        timeZone: TimeZone = .current, comment: String? = nil, rulesModified: Bool = false, isPausedAtBreakpoint: Bool = false
    ) {
        (self.clientIP, self.remoteIP, self.clientHTTPVersion, self.upstreamHTTPVersion, self.clientTLSVersion, self.upstreamTLSVersion) = (
            clientIP, remoteIP, clientHTTPVersion, upstreamHTTPVersion, clientTLSVersion, upstreamTLSVersion)
        (self.certificate, self.app, self.requestStartedAt, self.timeZone, self.comment, self.rulesModified, self.isPausedAtBreakpoint) = (
            certificate, app, requestStartedAt, timeZone, comment, rulesModified, isPausedAtBreakpoint)
    }
}

public struct CompletionFacts: Sendable, Equatable {
    public enum SessionState: String, Sendable { case completed, failed, tunnel }
    public var state: SessionState
    public var durationMilliseconds: Int
    public var responseWireBytes: Int?
    public init(state: SessionState, durationMilliseconds: Int, responseWireBytes: Int?) {
        (self.state, self.durationMilliseconds, self.responseWireBytes) = (state, durationMilliseconds, responseWireBytes)
    }
}

public struct ConditionInput: Sendable {
    public var target: HTTPMessageTarget
    public var requestHeaders: [HeaderField]
    public var response: (status: Int, headers: [HeaderField])?
    public var facts: ExchangeFacts
    public var completion: CompletionFacts?
    public var requestBody: BodyPeek
    public var responseBody: BodyPeek
    public var bodyRegexLimit: Duration?

    public init(
        target: HTTPMessageTarget, requestHeaders: [HeaderField] = [], response: (status: Int, headers: [HeaderField])? = nil,
        facts: ExchangeFacts = ExchangeFacts(), completion: CompletionFacts? = nil,
        requestBody: BodyPeek = .notCollected, responseBody: BodyPeek = .notCollected, bodyRegexLimit: Duration? = nil
    ) {
        (self.target, self.requestHeaders, self.response, self.facts, self.completion, self.requestBody, self.responseBody, self.bodyRegexLimit) = (
            target, requestHeaders, response, facts, completion, requestBody, responseBody, bodyRegexLimit)
    }
}

public struct ConditionVerdict: Sendable, Equatable {
    public var result: RuleMatchResult
    public var notes: [RuleOutcomeCode]
    public init(result: RuleMatchResult, notes: [RuleOutcomeCode] = []) { (self.result, self.notes) = (result, notes) }
}

extension RuleOutcomeCode {
    public static let responseAlreadyLocal = RuleOutcomeCode(rawValue: "responseAlreadyLocal")!
    public static let shadowed = RuleOutcomeCode(rawValue: "shadowed")!
    public static let patternTimedOut = RuleOutcomeCode(rawValue: "patternTimedOut")!
    public static let patternDisabled = RuleOutcomeCode(rawValue: "patternDisabled")!
    public static let unknownSize = RuleOutcomeCode(rawValue: "unknownSize")!
    public static let appUnknown = RuleOutcomeCode(rawValue: "appUnknown")!
}
