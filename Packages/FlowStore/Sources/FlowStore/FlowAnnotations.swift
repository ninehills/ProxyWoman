import Foundation

public struct FlowMark: Sendable, Equatable, Hashable {
    public enum Source: Sendable, Equatable, Hashable {
        case rule(id: UUID, name: String), manual, execute(runID: UUID, ruleID: UUID, ruleName: String)
    }
    public static let maxTextBytes = 256
    public var background: String
    public var foreground, text: String?
    public var source: Source

    public init?(background: String, foreground: String? = nil, text: String? = nil, source: Source) {
        guard let background = Self.normalizedHex(background) else { return nil }
        var normalizedForeground: String?
        if let foreground {
            guard let value = Self.normalizedHex(foreground) else { return nil }
            normalizedForeground = value
        }
        self.background = background
        self.foreground = normalizedForeground
        self.text = Self.truncated(text, maxBytes: Self.maxTextBytes).flatMap { $0.isEmpty ? nil : $0 }
        self.source = source
    }

    public static func normalizedHex(_ raw: String) -> String? {
        let digits = raw.hasPrefix("#") ? String(raw.dropFirst()) : raw
        guard digits.utf8.count == 6 || digits.utf8.count == 8,
              digits.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x41...0x46).contains($0) || (0x61...0x66).contains($0) })
        else { return nil }
        return "#" + digits.uppercased()
    }

    public static func reset(_ mark: FlowMark?, background: Bool, foreground: Bool) -> FlowMark? {
        guard var mark, !background else { return nil }
        if foreground { mark.foreground = nil }
        return mark
    }

    static func truncated(_ text: String?, maxBytes: Int) -> String? {
        guard let text else { return nil }
        guard text.utf8.count > maxBytes else { return text }
        var result = "", used = 0
        for character in text {
            let size = String(character).utf8.count
            if used + size > maxBytes { break }
            result.append(character)
            used += size
        }
        return result
    }
}

extension Flow {
    public static let maxCommentBytes = 4096
    public var displayMark: FlowMark? { manualMark ?? ruleMark }
    public static func limitedComment(_ text: String?) -> String? {
        guard let text, !text.allSatisfy(\.isWhitespace) else { return nil }
        return FlowMark.truncated(text, maxBytes: maxCommentBytes)
    }
}

public struct RuleOutcomeCode: Sendable, Equatable, Hashable, Codable, RawRepresentable {
    public let rawValue: String
    public init?(rawValue: String) {
        guard let first = rawValue.unicodeScalars.first, rawValue.unicodeScalars.count <= 64,
              first.isASCII, CharacterSet.letters.contains(first),
              rawValue.unicodeScalars.allSatisfy({ $0.isASCII && CharacterSet.alphanumerics.contains($0) })
        else { return nil }
        self.rawValue = rawValue
    }
    private init(unchecked value: String) { rawValue = value }
    public static let breakpointLengthCorrected = RuleOutcomeCode(unchecked: "breakpointLengthCorrected")
    public static let breakpointTrailersDropped = RuleOutcomeCode(unchecked: "breakpointTrailersDropped")
    public static let breakpointBodyIgnored = RuleOutcomeCode(unchecked: "breakpointBodyIgnored")
    public static let applied = RuleOutcomeCode(unchecked: "applied")
    public static let rejected = RuleOutcomeCode(unchecked: "rejected")
    public static let unsupportedUpgradeAction = RuleOutcomeCode(unchecked: "unsupportedUpgradeAction")
    public static let skippedByTool = RuleOutcomeCode(unchecked: "skippedByTool")
    public static let delayCapped = RuleOutcomeCode(unchecked: "delayCapped")
    public static let editNoMatch = RuleOutcomeCode(unchecked: "editNoMatch")
}

public struct RuleOutcome: Sendable, Equatable, Hashable, Codable {
    public var ruleID: UUID
    public var code: RuleOutcomeCode
    public var actionIndex: Int?
    public init(ruleID: UUID, code: RuleOutcomeCode, actionIndex: Int? = nil) {
        self.ruleID = ruleID
        self.code = code
        self.actionIndex = actionIndex
    }
}

public struct RuleMatchSummary: Sendable, Equatable, Hashable, Codable {
    public static let maxRecords = 256
    public var revision: UInt64
    public var ruleIDs: [UUID]
    public var total, omitted: Int
    public var outcomes: [RuleOutcome]
    public var hasRecords: Bool { total > 0 || !outcomes.isEmpty }
    public init(revision: UInt64, ruleIDs: [UUID], total: Int, omitted: Int = 0, outcomes: [RuleOutcome] = []) {
        self.revision = revision
        self.ruleIDs = Array(ruleIDs.prefix(Self.maxRecords))
        self.total = max(0, total)
        self.omitted = max(0, omitted) + max(0, max(ruleIDs.count, outcomes.count) - Self.maxRecords)
        self.outcomes = Array(outcomes.prefix(Self.maxRecords))
    }
}

public struct GeneratedResponseSource: Sendable, Equatable, Hashable, Codable {
    public var assetID: UUID?
    public var size: UInt64?
    public init(assetID: UUID? = nil, size: UInt64? = nil) {
        self.assetID = assetID
        self.size = size
    }
}

public struct RepeatRunTag: Sendable, Equatable, Hashable, Codable {
    public var runID: UUID
    public var index, total: Int
    public init(runID: UUID, index: Int, total: Int) {
        self.runID = runID
        self.index = index
        self.total = total
    }
}

public struct TrafficToolsProvenance: Sendable, Equatable, Hashable, Codable {
    public var blockedByEntry: UUID?
    public var noCaching: Bool
    public var networkCondition: String?
    public var repeatRun: RepeatRunTag?
    public var isEmpty: Bool { blockedByEntry == nil && !noCaching && networkCondition == nil && repeatRun == nil }
    public init(blockedByEntry: UUID? = nil, noCaching: Bool = false, networkCondition: String? = nil, repeatRun: RepeatRunTag? = nil) {
        self.blockedByEntry = blockedByEntry
        self.noCaching = noCaching
        self.networkCondition = networkCondition
        self.repeatRun = repeatRun
    }
    public func merging(_ newer: TrafficToolsProvenance) -> TrafficToolsProvenance {
        TrafficToolsProvenance(
            blockedByEntry: newer.blockedByEntry ?? blockedByEntry, noCaching: newer.noCaching || noCaching,
            networkCondition: newer.networkCondition ?? networkCondition, repeatRun: newer.repeatRun ?? repeatRun)
    }
}

public struct FlowProvenance: Sendable, Equatable {
    public enum Source: Sendable, Equatable {
        case passive, compose(sendID: UUID, sourceFlowID: Int?, sourceBoundary: HTTPMessageBoundary?)
    }
    public var source: Source
    public var isKnown, rulesDisabled, rulesModified: Bool
    public var ruleMatches: RuleMatchSummary?
    public var generatedResponse: GeneratedResponseSource?
    public var tools: TrafficToolsProvenance
    public static let unknown = FlowProvenance(isKnown: false)
    public static let passive = FlowProvenance()
    public var isCompose: Bool { if case .compose = source { true } else { false } }
    public var isRepeat: Bool { tools.repeatRun != nil }
    public init(
        source: Source = .passive, isKnown: Bool = true, ruleMatches: RuleMatchSummary? = nil,
        generatedResponse: GeneratedResponseSource? = nil, rulesDisabled: Bool = false,
        tools: TrafficToolsProvenance = .init(), rulesModified: Bool = false
    ) {
        self.source = source
        self.isKnown = isKnown
        self.ruleMatches = ruleMatches
        self.generatedResponse = generatedResponse
        self.rulesDisabled = rulesDisabled
        self.tools = tools
        self.rulesModified = rulesModified
    }
}

public enum HTTPWireVersion: String, Sendable, Equatable, Codable { case http1_0 = "HTTP/1.0", http1_1 = "HTTP/1.1", http2 = "HTTP/2" }

public struct HTTPTransportMetadata: Sendable, Equatable {
    public var downstreamRequest, downstreamResponse, upstreamRequest, upstreamResponse: HTTPWireVersion?
    public var downstreamStreamID, upstreamStreamID: Int?
    public var downstreamTLSVersion, upstreamTLSVersion: String?
    public init(
        downstreamRequest: HTTPWireVersion? = nil, downstreamResponse: HTTPWireVersion? = nil,
        upstreamRequest: HTTPWireVersion? = nil, upstreamResponse: HTTPWireVersion? = nil,
        downstreamStreamID: Int? = nil, upstreamStreamID: Int? = nil,
        downstreamTLSVersion: String? = nil, upstreamTLSVersion: String? = nil
    ) {
        self.downstreamRequest = downstreamRequest
        self.downstreamResponse = downstreamResponse
        self.upstreamRequest = upstreamRequest
        self.upstreamResponse = upstreamResponse
        self.downstreamStreamID = downstreamStreamID
        self.upstreamStreamID = upstreamStreamID
        self.downstreamTLSVersion = downstreamTLSVersion
        self.upstreamTLSVersion = upstreamTLSVersion
    }
}

public enum HTTPMessageBoundary: String, Sendable, Codable, CaseIterable, Hashable {
    case downstreamRequest, upstreamRequest, upstreamResponse, downstreamResponse, generatedResponse, composeSubmitted, composeDelivered
    public var isReceived: Bool { self == .downstreamRequest || self == .upstreamResponse }
}

public enum HTTPMessageDirection: String, Sendable, Equatable, Hashable, Codable { case request, response }
public enum HTTPBodyState: String, Sendable, Codable, Equatable { case pending, complete, truncated, incomplete, unavailable }
public enum HTTPTransferState: String, Sendable, Codable, Equatable { case observed, acceptedByWriter, partiallySent, finished, failed }

public struct HTTPMessageTarget: Sendable, Equatable, Hashable, Codable {
    public var scheme, host, method, pathAndQuery: String
    public var port: Int
    public init(scheme: String, host: String, port: Int, method: String, pathAndQuery: String) {
        self.scheme = scheme
        self.host = host
        self.port = port
        self.method = method
        self.pathAndQuery = pathAndQuery
    }
    public var url: String {
        let isDefaultPort = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
        return "\(scheme)://\(host)\(isDefaultPort ? "" : ":\(port)")\(pathAndQuery)"
    }
}

public enum HTTPMessageHead: Sendable, Equatable {
    case request(HTTPMessageTarget, headers: [HeaderField]), response(status: Int, reason: String?, headers: [HeaderField])
    public var headers: [HeaderField] { switch self { case .request(_, let h), .response(_, _, let h): h } }
}

public struct HTTPBodySlice: Sendable, Equatable {
    public let ref: BodyRef
    public let offset, count: Int
    public init(ref: BodyRef, offset: Int, count: Int) {
        self.ref = ref
        self.offset = max(0, offset)
        self.count = max(0, count)
    }
    public func load(maxBytes: Int) throws -> (data: Data, isTruncated: Bool) {
        let available = max(0, min(count, ref.size - offset))
        let limit = max(0, min(maxBytes, available))
        return (try ref.load(offset: offset, maxBytes: limit), available > limit)
    }
    public func load() throws -> Data { try load(maxBytes: count).data }
    public func openReadLease() throws -> (lease: HTTPBodyReadLease, offset: Int, count: Int) {
        let lease = try ref.openReadLease()
        let clampedOffset = min(max(0, offset), lease.size)
        return (lease, clampedOffset, min(max(0, count), lease.size - clampedOffset))
    }
}

public struct HTTPMessageSnapshot: Sendable, Equatable {
    public var boundary: HTTPMessageBoundary
    public var head: HTTPMessageHead
    public var trailers: [HeaderField]
    public var wireVersion: HTTPWireVersion?
    public var streamID: Int?
    public var body: HTTPBodySlice?
    public var bodyState: HTTPBodyState
    public var observedBytes: UInt64
    public var transferState: HTTPTransferState
    public init(
        boundary: HTTPMessageBoundary, head: HTTPMessageHead, trailers: [HeaderField] = [],
        wireVersion: HTTPWireVersion? = nil, streamID: Int? = nil, body: HTTPBodySlice? = nil,
        bodyState: HTTPBodyState = .pending, observedBytes: UInt64 = 0, transferState: HTTPTransferState = .observed
    ) {
        self.boundary = boundary
        self.head = head
        self.trailers = trailers
        self.wireVersion = wireVersion
        self.streamID = streamID
        self.body = body
        self.bodyState = bodyState
        self.observedBytes = observedBytes
        self.transferState = transferState
    }
    public var headers: [HeaderField] { head.headers }
    public var target: HTTPMessageTarget? { if case .request(let target, _) = head { target } else { nil } }
    public var status: Int? { if case .response(let status, _, _) = head { status } else { nil } }
    public var reason: String? { if case .response(_, let reason, _) = head { reason } else { nil } }
}
