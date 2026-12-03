import FlowStore
import Foundation
import Testing

@testable import RulesEngine

@Suite struct PatternsAndConditionsTests {
    @Test func hostWildcardRegexComplexityAndCache() throws {
        // HostPattern: exact, wildcard, IPv6, invalid
        #expect(HostPattern.matches("*.example.com", host: "a.b.example.com"))
        #expect(!HostPattern.matches("*.example.com", host: "example.com"))
        #expect(HostPattern.matches("[::1]", host: "::1"))
        #expect(HostPattern.normalizedUserPattern("") == nil)

        // WildcardPattern: ?, *, escapes, step count
        #expect(try WildcardPattern("a*c?e").matches("abbbcXe"))
        #expect(try WildcardPattern("a\\*b").matches("a*b") && !WildcardPattern("a\\*b").matches("axb"))
        let linear = try WildcardPattern(String(repeating: "*a", count: 10) + "b")
        let res = linear.matchWithSteps(String(repeating: "a", count: 200))
        #expect(!res.matched && res.steps < 5_000)

        // RegexComplexity & RegexPattern whole/find/replace/breaker/allowance
        #expect(RegexComplexity.isRisky("(a+)+$"))
        #expect(RegexComplexity.isRisky("([a-z]*)+b"))
        #expect(!RegexComplexity.isRisky("^[a-z0-9_-]+$"))

        let clock = StepClock()
        let budget = RegexBudget(maxDuration: .milliseconds(2), maxStrikes: 2, clock: { clock.now() })
        let cache = PatternCache(budget: budget, capacity: 2)
        let p = try cache.regex("^foo(\\d+)$", mode: .whole, caseInsensitive: true)
        #expect(p.matches("FOO42", allowance: RegexAllowance(total: .seconds(1), clock: { clock.now() })) == .matched)
        #expect(p.matches("bar", allowance: RegexAllowance(total: .seconds(1), clock: { clock.now() })) == .noMatch)
        #expect(p.matches("foo1", allowance: RegexAllowance(total: .zero, clock: { clock.now() })) == .timedOut)

        // LRU eviction in PatternCache (capacity 2)
        _ = try cache.regex("a", mode: .find, caseInsensitive: false)
        _ = try cache.regex("b", mode: .find, caseInsensitive: false)
        #expect(cache.count == 2)

        // RegexPattern.replacingMatches & BodySearchPattern
        let finder = try RegexPattern("(\\w+)=(\\d+)", mode: .find, caseInsensitive: false, budget: RegexBudget(maxDuration: .seconds(1)))
        #expect(finder.replacingMatches(in: "a=1 b=2", template: "$2:$1", allowance: RegexAllowance(total: .seconds(1))) == .replaced("1:a 2:b"))
        #expect(finder.replacingMatches(in: "ab", template: "----", allowance: RegexAllowance(total: .seconds(1)), outputLimit: 10) == .noMatch)
        let star = try RegexPattern("x*", mode: .find, caseInsensitive: false, budget: RegexBudget(maxDuration: .seconds(1)))
        #expect(star.replacingMatches(in: "ab", template: "-", allowance: RegexAllowance(total: .seconds(1)), outputLimit: 4) == .inputTooLong)
        #expect(star.replacingMatches(in: "ab", template: "-", allowance: RegexAllowance(total: .seconds(1)), outputLimit: 5) == .replaced("-a-b-"))

        let bp = try cache.bodyPattern(BodyRewriteAction(find: "foo", replacement: "X", syntax: .text, caseSensitive: false))
        #expect(bp.replace(in: "FOO bar foo", with: "X", scope: .first) == .replaced("X bar foo", count: 1))
        #expect(bp.replace(in: "FOO bar foo", with: "X", scope: .all) == .replaced("X bar X", count: 2))
    }

    @Test func conditionEvaluatorCoversAllFieldsAndOperators() {
        let cert = CertificateSummary(
            subject: "CN=api.example.com, O=Example", issuer: "CN=Root CA",
            serialNumber: "01AB", sha256Fingerprint: "DEADBEEF",
            notBefore: Date(timeIntervalSince1970: 1_600_000_000), notAfter: Date(timeIntervalSince1970: 1_900_000_000),
            subjectCommonName: "api.example.com", subjectOrganization: "Example",
            subjectAlternativeNames: ["api.example.com", "*.example.com"],
            publicKey: "RSA 2048 3082", signature: "SHA256-RSA 3045", isTrusted: true)
        let app = ClientApp(pid: 4242, name: "curl", executablePath: "/usr/bin/curl")
        let facts = ExchangeFacts(
            clientIP: "127.0.0.1", remoteIP: "93.184.216.34",
            clientHTTPVersion: .http2, upstreamHTTPVersion: .http1_1,
            clientTLSVersion: "TLSv1.3", upstreamTLSVersion: "TLSv1.2",
            certificate: cert, app: .known(app),
            requestStartedAt: Date(timeIntervalSince1970: 1_700_000_000), timeZone: TimeZone(secondsFromGMT: 0)!,
            comment: "debug tag", rulesModified: true, isPausedAtBreakpoint: false)
        let input = ConditionInput(
            target: TestSupport.target(path: "/api/v1?page=2&tag=a&tag=b"),
            requestHeaders: [
                HeaderField(name: "X-Token", value: "secret"),
                HeaderField(name: "Cookie", value: "sid=abc; theme=dark"),
                HeaderField(name: "Accept", value: "text/event-stream"),
                HeaderField(name: "Content-Length", value: "12"),
            ],
            response: (201, [
                HeaderField(name: "Content-Type", value: "text/event-stream; charset=utf-8"),
                HeaderField(name: "Set-Cookie", value: "sid=xyz; Path=/"),
            ]),
            facts: facts,
            completion: CompletionFacts(state: .completed, durationMilliseconds: 350, responseWireBytes: 4096),
            requestBody: .text("hello world"),
            responseBody: .text("{\"ok\":true}")
        )

        let cases: [(ConditionRow, RuleMatchResult)] = [
            (ConditionRow(field: .allSessions, op: .equals, value: ""), .matched),
            (ConditionRow(field: .url, op: .contains, value: "/api/v1"), .matched),
            (ConditionRow(field: .host, op: .equals, value: "API.EXAMPLE.COM", caseSensitive: false), .matched),
            (ConditionRow(field: .path, op: .startsWith, value: "/api"), .matched),
            (ConditionRow(field: .queryString, op: .contains, value: "page=2"), .matched),
            (ConditionRow(field: .queryParam, name: "page", op: .equals, value: "2"), .matched),
            (ConditionRow(field: .scheme, op: .equals, value: "https"), .matched),
            (ConditionRow(field: .port, op: .equals, value: "443"), .matched),
            (ConditionRow(field: .method, op: .equals, value: "GET"), .matched),
            (ConditionRow(field: .requestHeader, name: "x-token", op: .equals, value: "secret", nameCaseSensitive: false), .matched),
            (ConditionRow(field: .requestHeader, name: "x-token", op: .exists, value: "", nameCaseSensitive: true), .noMatch),
            (ConditionRow(field: .requestCookie, name: "theme", op: .equals, value: "dark"), .matched),
            (ConditionRow(field: .requestBodySize, op: .inRange, value: "10-20"), .matched),
            (ConditionRow(field: .requestBody, op: .contains, value: "world"), .matched),
            (ConditionRow(field: .statusCode, op: .inRange, value: "200-299"), .matched),
            (ConditionRow(field: .responseHeader, name: "content-type", op: .startsWith, value: "text/event-stream"), .matched),
            (ConditionRow(field: .responseCookie, name: "sid", op: .equals, value: "xyz"), .matched),
            (ConditionRow(field: .responseBody, op: .regex, value: #""ok"\s*:\s*true"#), .matched),
            (ConditionRow(field: .appProtocol, op: .equals, value: "sse"), .matched),
            (ConditionRow(field: .clientIP, op: .equals, value: "127.0.0.1"), .matched),
            (ConditionRow(field: .remoteIP, op: .startsWith, value: "93.184"), .matched),
            (ConditionRow(field: .clientHTTPVersion, op: .equals, value: "HTTP/2"), .matched),
            (ConditionRow(field: .clientTLSVersion, op: .equals, value: "TLSv1.3"), .matched),
            (ConditionRow(field: .certificate, name: "subjectCommonName", op: .equals, value: "api.example.com"), .matched),
            (ConditionRow(field: .certificate, name: "subjectAlternativeName", op: .contains, value: "*.example.com"), .matched),
            (ConditionRow(field: .clientApp, name: "name", op: .equals, value: "curl"), .matched),
            (ConditionRow(field: .clientApp, name: "pid", op: .equals, value: "4242"), .matched),
            (ConditionRow(field: .comment, op: .contains, value: "debug"), .matched),
            (ConditionRow(field: .rulesModified, op: .equals, value: "true"), .matched),
            (ConditionRow(field: .durationMs, op: .greaterThan, value: "200"), .matched),
            (ConditionRow(field: .responseBodySize, op: .equals, value: "4096"), .matched),
            (ConditionRow(field: .sessionState, op: .equals, value: "closed"), .matched),
        ]
        let cache = PatternCache()
        for (row, expected) in cases {
            let v = ConditionEvaluator.evaluate(ConditionGroup(rows: [row]), input, allowance: RegexAllowance(), cache: cache)
            #expect(v.result == expected, "row \(row.field) \(row.op) \(row.value)")
        }

        // Mode .any and .none, plus .appUnknown note
        let noneGroup = ConditionGroup(mode: .none, rows: [ConditionRow(field: .method, op: .equals, value: "DELETE")])
        #expect(ConditionEvaluator.evaluate(noneGroup, input, allowance: RegexAllowance(), cache: cache).result == .matched)
        var unknownApp = input
        unknownApp.facts.app = .unknown
        let unkVerdict = ConditionEvaluator.evaluate(ConditionGroup(rows: [ConditionRow(field: .clientApp, op: .equals, value: "curl")]), unknownApp, allowance: RegexAllowance(), cache: cache)
        #expect(unkVerdict.result == .noMatch && unkVerdict.notes.contains(.appUnknown))
    }

    @Test func magicStringConditionAndAction() throws {
        // MagicStringCondition parsing
        #expect(MagicStringCondition.parse("EXACT:https://api.example.com/a")?.test == .exact("https://api.example.com/a"))
        #expect(MagicStringCondition.parse("NOT:admin")?.test == .notContains("admin"))
        #expect(MagicStringCondition.parse("REGEX:^https://.*\\.example\\.com")?.usesRegex == true)
        #expect(MagicStringCondition.parse("METHOD:POST HEADER:X-A=1") == MagicStringCondition(method: "POST", test: .header(name: "X-A", value: "1")))

        // MagicStringAction resolution & expansion
        #expect(try MagicStringAction.resolve("*reset").get() == .closeConnection(.reset))
        #expect(try MagicStringAction.resolve("*bpu").get() == .breakpoint(direction: .request, mode: .headers))
        #expect(try MagicStringAction.resolve("*delay:250").get() == .delay(milliseconds: 250))
        #expect(try MagicStringAction.resolve("200_FiddlerGif.dat").get() == .returnPreset(PresetResponse(preset: .gif200)))
        #expect(try MagicStringAction.resolve("*redir:https://b.test/x").get() == .returnPreset(PresetResponse(preset: .temporaryRedirect307, location: "https://b.test/x")))
        if case .success(.mapRemote(let remote)) = MagicStringAction.resolve("https://staging.example.com:8443/v2") {
            #expect(remote.targetHost == "staging.example.com" && remote.targetPort == 8443)
        } else { Issue.record("expected mapRemote") }
        #expect(MagicStringAction.resolve("*unknownCmd") == .failure(.unrecognized))

        let rule = TestSupport.makeRule(actions: [.init(.magicString("*delay:100"))])
        let expanded = rule.expandingMagicStrings()
        #expect(expanded.actions.count == 1 && expanded.actions[0].kind == .delay(milliseconds: 100))
    }
}
