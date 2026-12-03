import FlowStore
import Foundation

/// Detailed assessment of whether and how a message body is needed at a rule evaluation point.
public struct BodyNeedAssessment: Sendable, Equatable {
    public var needsBody: Bool
    /// True when any possibly-matching body rule has a non-annotation action (routing, headers, status,
    /// body rewrite, breakpoint, delay, close) OR `.hide` at the request point (needs publication hold).
    /// False when all possibly-matching body rules are pure observation (mark, comment, or completion-only).
    public var requiresPreForwardHold: Bool
    /// True when a possibly-matching earlier rule could rewrite this direction's body before a later
    /// body condition reads it (Spec 5.5.5).
    public var needsMaterializedText: Bool
    /// True when all possibly-matching body rules can settle early as soon as their predicates decide
    /// (e.g., no `endsWith` / `notContains` / `rewriteBody` / `breakpoint`).
    public var allowsEarlyDecision: Bool

    public init(
        needsBody: Bool = false,
        requiresPreForwardHold: Bool = false,
        needsMaterializedText: Bool = false,
        allowsEarlyDecision: Bool = false
    ) {
        self.needsBody = needsBody
        self.requiresPreForwardHold = requiresPreForwardHold
        self.needsMaterializedText = needsMaterializedText
        self.allowsEarlyDecision = allowsEarlyDecision
    }

    public static let none = BodyNeedAssessment()
}

extension RuleEvaluator {
    /// The request-body pre-pass (D12, T11 review I1): whether any rule that reads the request body
    /// could match this request, judged on its head alone.
    public static func requestMayNeedBody(
        _ original: HTTPMessageHead, snapshot: RuleSnapshot, facts: ExchangeFacts, cache: PatternCache = .shared
    ) -> Bool {
        assessRequestBodyNeed(original, snapshot: snapshot, facts: facts, cache: cache).needsBody
    }

    /// Detailed head-only assessment of request-body requirements, distinguishing pre-forward holds,
    /// Spec 5.5.5 text materialization, and early-decision eligibility.
    public static func assessRequestBodyNeed(
        _ original: HTTPMessageHead, snapshot: RuleSnapshot, facts: ExchangeFacts, cache: PatternCache = .shared
    ) -> BodyNeedAssessment {
        guard case .request(let target, let headers) = original else { return .none }
        let input = ConditionInput(target: target, requestHeaders: headers, facts: facts)
        let rules = snapshot.evaluationOrder

        var needsBody = false
        var requiresPreForwardHold = false
        var needsMaterializedText = false
        var allowsEarlyDecision = true

        var changed = false
        var sawPossibleRequestRewrite = false
        var sawAnyPossibleRequestRewrite = false
        var sawLaterPointBodyReader = false

        for (position, rule) in rules.enumerated() {
            if rule.isConnectOnlyRule { continue }
            let readsRequestBody = rule.conditions.rows.contains { $0.field == .requestBody }
            let possible = changed || ConditionEvaluator.mayMatch(rule.conditions, input, cache: cache)
            guard possible else { continue }

            if readsRequestBody {
                needsBody = true
                if sawPossibleRequestRewrite {
                    needsMaterializedText = true
                }
                if rule.conditions.judgmentPoint >= .response {
                    sawLaterPointBodyReader = true
                }
                if ruleRequiresRequestPreForwardHold(rule, at: position, in: rules) {
                    requiresPreForwardHold = true
                }
                if ruleDisallowsEarlyDecision(rule, direction: .request) {
                    allowsEarlyDecision = false
                }
            }

            if rule.conditions.judgmentPoint < .response, rewritesBody(rule, direction: .request) {
                sawPossibleRequestRewrite = true
                sawAnyPossibleRequestRewrite = true
            }

            if !changed, changesRequestReads(rule) || modifiesMessage(rule) {
                changed = true
            }
        }

        guard needsBody else { return .none }
        if sawLaterPointBodyReader && sawAnyPossibleRequestRewrite {
            needsMaterializedText = true
        }
        if needsMaterializedText {
            allowsEarlyDecision = false
        }
        return BodyNeedAssessment(
            needsBody: true,
            requiresPreForwardHold: requiresPreForwardHold,
            needsMaterializedText: needsMaterializedText,
            allowsEarlyDecision: allowsEarlyDecision
        )
    }

    /// The response-body pre-pass (T12): whether any rule that reads the response body could match
    /// this response, judged on its head, the request as the request point left it and `facts`.
    public static func responseMayNeedBody(
        _ original: HTTPMessageHead, after request: RequestRuleDecision, snapshot: RuleSnapshot, facts: ExchangeFacts,
        cache: PatternCache = .shared
    ) -> Bool {
        assessResponseBodyNeed(original, after: request, snapshot: snapshot, facts: facts, cache: cache).needsBody
    }

    /// Detailed head-only assessment of response-body requirements, distinguishing pre-forward holds,
    /// Spec 5.5.5 text materialization, and early-decision eligibility.
    public static func assessResponseBodyNeed(
        _ original: HTTPMessageHead, after request: RequestRuleDecision, snapshot: RuleSnapshot, facts: ExchangeFacts,
        cache: PatternCache = .shared
    ) -> BodyNeedAssessment {
        guard case .response(let status, _, let headers) = original else { return .none }
        let rules = snapshot.evaluationOrder
        guard let carry = carry(of: request, revision: snapshot.revision, rules: rules) else { return .none }

        var facts = facts
        facts.rulesModified = facts.rulesModified || request.rulesModified
        let input = ConditionInput(
            target: carry.target, requestHeaders: carry.requestHeaders, response: (status, headers), facts: facts,
            requestBody: carry.requestBody)
        var pendingByPosition: [Int: RuleCarry.PendingRule] = [:]
        for entry in carry.pending where pendingByPosition[entry.position] == nil {
            pendingByPosition[entry.position] = entry
        }

        var needsBody = false
        var requiresPreForwardHold = false
        var needsMaterializedText = false
        var allowsEarlyDecision = true

        var changed = false
        var sawPossibleResponseRewrite = false
        var sawAnyPossibleResponseRewrite = false
        var sawCompletionBodyReader = false

        for (position, rule) in rules.enumerated() {
            if rule.isConnectOnlyRule { continue }
            let pendingEntry = pendingByPosition[position]
            let readsResponseBody = rule.conditions.rows.contains { $0.field == .responseBody }

            if let pendingEntry {
                let rewritesPending = pendingEntry.actionIndices.contains { idx in
                    if case .rewriteBody(let dir, _) = rule.actions[idx].kind, dir == .response { return true }
                    return false
                }
                if rewritesPending {
                    sawPossibleResponseRewrite = true
                    sawAnyPossibleResponseRewrite = true
                }
                if !changed { changed = true }
                continue
            }

            let possible = changed || ConditionEvaluator.mayMatch(rule.conditions, input, cache: cache, through: .response)
            guard possible else { continue }

            if readsResponseBody {
                needsBody = true
                if sawPossibleResponseRewrite {
                    needsMaterializedText = true
                }
                if rule.conditions.judgmentPoint == .completion {
                    sawCompletionBodyReader = true
                }
                if ruleRequiresResponsePreForwardHold(rule, at: position, in: rules) {
                    requiresPreForwardHold = true
                }
                if ruleDisallowsEarlyDecision(rule, direction: .response) {
                    allowsEarlyDecision = false
                }
            }

            if rule.conditions.judgmentPoint == .response, rewritesBody(rule, direction: .response) {
                sawPossibleResponseRewrite = true
                sawAnyPossibleResponseRewrite = true
            }

            if !changed, (changesResponseReads(rule) || modifiesMessage(rule)) {
                changed = true
            }
        }

        guard needsBody else { return .none }
        if sawCompletionBodyReader && sawAnyPossibleResponseRewrite {
            needsMaterializedText = true
        }
        if needsMaterializedText {
            allowsEarlyDecision = false
        }
        return BodyNeedAssessment(
            needsBody: true,
            requiresPreForwardHold: requiresPreForwardHold,
            needsMaterializedText: needsMaterializedText,
            allowsEarlyDecision: allowsEarlyDecision
        )
    }

    // MARK: - Helpers

    private static func ruleRequiresRequestPreForwardHold(_ rule: Rule, at position: Int, in rules: [Rule]) -> Bool {
        let point = rule.conditions.judgmentPoint
        if point == .completion { return false }

        var writesComment = false
        var hasFinalAction = false
        for action in rule.actions {
            if action.kind.isConnectOnly { continue }
            switch action.kind {
            case .mark:
                if action.isFinalEffective { hasFinalAction = true }
            case .comment:
                writesComment = true
                if action.isFinalEffective { hasFinalAction = true }
            case .hide:
                // At the request point, `.hide` needs publication to hold; at response/completion it is observation-only unless cutting later rules.
                if point < .response { return true }
                hasFinalAction = true
            default:
                // Any non-annotation action (including response-modifying actions on a rule reading requestBody) requires pre-forward hold.
                return true
            }
        }

        if hasFinalAction, position + 1 < rules.count {
            return true
        }
        if writesComment, rules[(position + 1)...].contains(where: { r in
            r.conditions.rows.contains { $0.field == .comment }
        }) {
            return true
        }
        return false
    }

    private static func ruleRequiresResponsePreForwardHold(_ rule: Rule, at position: Int, in rules: [Rule]) -> Bool {
        let point = rule.conditions.judgmentPoint
        if point == .completion { return false }

        var writesComment = false
        var hasFinalAction = false
        for action in rule.actions {
            if action.kind.isConnectOnly { continue }
            switch action.kind {
            case .mark:
                if action.isFinalEffective { hasFinalAction = true }
            case .comment:
                writesComment = true
                if action.isFinalEffective { hasFinalAction = true }
            case .hide:
                hasFinalAction = true
            default:
                return true
            }
        }

        if hasFinalAction, rules[(position + 1)...].contains(where: { r in
            !r.isConnectOnlyRule && r.conditions.judgmentPoint == .response
                && r.actions.contains(where: { !$0.kind.isAnnotation && !$0.kind.isConnectOnly })
        }) {
            return true
        }
        if writesComment, rules[(position + 1)...].contains(where: { r in
            !r.isConnectOnlyRule && r.conditions.judgmentPoint == .response
                && r.conditions.rows.contains { $0.field == .comment }
        }) {
            return true
        }
        return false
    }

    private static func ruleDisallowsEarlyDecision(_ rule: Rule, direction: HTTPMessageDirection) -> Bool {
        let field: ConditionField = (direction == .request) ? .requestBody : .responseBody
        for row in rule.conditions.rows where row.field == field {
            if row.op == .endsWith || row.op == .notContains {
                return true
            }
        }
        for action in rule.actions {
            switch action.kind {
            case .rewriteBody(let dir, _) where dir == direction:
                return true
            case .breakpoint(let dir, _) where dir == direction:
                return true
            default:
                break
            }
        }
        return false
    }

    private static func rewritesBody(_ rule: Rule, direction: HTTPMessageDirection) -> Bool {
        rule.actions.contains { action in
            if case .rewriteBody(let dir, _) = action.kind, dir == direction { return true }
            return false
        }
    }

    /// Actions that change what a later row reads, whatever the rule's judgment point (the change carries to
    /// every later point): those that set the "rules modified" fact when applied (`PointRun.perform`: header
    /// edits of either direction, the routing actions and a status rewrite) and a comment, which a later
    /// `comment` row reads. A rule above that may match makes every body rule below it possible.
    private static func modifiesMessage(_ rule: Rule) -> Bool {
        rule.actions.contains { action in
            switch action.kind {
            case .editHeaders, .returnFile, .returnDirectory, .mapRemote, .rewriteStatus, .comment: true
            default: false
            }
        }
    }

    /// A request-point rule whose actions change what later request rows read.
    private static func changesRequestReads(_ rule: Rule) -> Bool {
        guard rule.conditions.judgmentPoint < .response else { return false }
        return rule.actions.contains { action in
            switch action.kind {
            case .editHeaders(let direction, _): direction == .request
            case .mapRemote, .returnFile, .returnDirectory, .comment: true
            default: false
            }
        }
    }

    /// A response-point rule whose actions change what later response rows read.
    private static func changesResponseReads(_ rule: Rule) -> Bool {
        guard rule.conditions.judgmentPoint == .response else { return false }
        return rule.actions.contains { action in
            switch action.kind {
            case .editHeaders(let direction, _): direction == .response
            case .rewriteStatus, .comment: true
            default: false
            }
        }
    }
}
