import FlowStore
import Foundation
import Testing

@testable import RulesEngine

@Suite struct TemplatesAndTrafficPolicyTests {
    @Test func defaultAndLegacyTemplateCatalogsValidateAndRoundTrip() throws {
        let limits = RulesLimits()
        let set = DefaultTemplateCatalog.build(groupName: { "G\($0.rawValue)" }, ruleName: { "R\($0.rawValue)" })
        #expect(set.groups.count == 9 && set.rules.count == 28)
        #expect(set.rootGroupID == UUID(uuidString: "E5D57F79-22A5-43CF-810D-B25D57CA71A6"))
        #expect(set.assets.count == 1 && set.assets[0].displayName == "example.dat")

        // Every default template rule validates, round-trips JSON, and keeps clean neutral content
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        for rule in set.rules {
            try rule.validate(limits: limits)
            #expect(try JSONDecoder().decode(Rule.self, from: enc.encode(rule)) == rule)
        }
        try RuleSnapshot(revision: 1, groups: set.groups, rules: set.rules).validateStructure(limits: limits)

        // Manual example response parses cleanly with 0 warnings
        guard case .success(let parsed) = DefaultTemplateRules.exampleResponse.parse() else {
            Issue.record("exampleResponse failed to parse")
            return
        }
        #expect(parsed.response.status == 200 && parsed.warnings.isEmpty)
        #expect(DefaultTemplateRules.logoDataURI.hasPrefix("data:image/svg+xml,"))

        // Legacy template catalog validates all templates
        #expect(RuleTemplate.allCases.count == 15)
        for t in RuleTemplate.allCases {
            try RuleTemplateCatalog.rule(t, name: t.rawValue, note: "").validate(limits: limits)
        }
    }

    @Test func trafficPolicyAdmissionStorageNetworkPresetsAndShaper() throws {
        var policy = TrafficPolicy()
        let blockEntry = TrafficFilterEntry(matcher: RuleMatcher(hostPattern: "ads.example.com"))
        policy.blockEnabled = true
        policy.blockEntries = [blockEntry]
        policy.blockMode = .hide
        policy.allowEnabled = true
        policy.allowEntries = [TrafficFilterEntry(matcher: RuleMatcher(hostPattern: "*.example.com"))]
        try policy.validate()

        let blocked = policy.admission(request: TestSupport.target(host: "ads.example.com"), explicitSend: false)
        #expect(blocked == TrafficAdmission(action: .block(entryID: blockEntry.id), records: false, appliesRules: false, appliesNoCaching: false))
        #expect(policy.admission(request: TestSupport.target(host: "api.example.com"), explicitSend: false).records)
        #expect(!policy.admission(request: TestSupport.target(host: "other.org"), explicitSend: false).records)
        #expect(policy.admission(request: TestSupport.target(host: "other.org"), explicitSend: true).records)
        #expect(policy.admission(connectHost: "ads.example.com", port: 443).action == .block(entryID: blockEntry.id))

        // Storage encode, reload, and provider publish
        let encoded = TrafficPolicyStorage.encode(policy)
        let loaded = TrafficPolicyStorage.load(legacy: encoded.legacy, extended: encoded.extended)
        #expect(loaded.policy == policy && !loaded.keepsExtended)
        let provider = TrafficPolicyProvider(loaded.policy)
        #expect(provider.current() == policy)

        // All 9 NetworkPresets resolve valid NetworkProfiles; host override beats global
        for preset in NetworkPreset.allCases {
            #expect(preset.profile.problem == nil)
        }
        var net = NetworkConditions()
        net.enabled = true
        net.global = .preset(.threeG)
        net.hostRules = [HostNetworkRule(hostPattern: "*.slow.test", port: 443, selection: .preset(.edge))]
        #expect(net.resolve(host: "a.slow.test", port: 443)?.selection == .preset(.edge))
        #expect(net.resolve(host: "other.test", port: 443)?.selection == .preset(.threeG))

        // TrafficShaper delay calculation & packet loss penalty
        var shaper = TrafficShaper(.init(bytesPerSecond: 1000, latency: .milliseconds(10), lossPercent: 0))
        #expect(shaper.delay(forChunkOf: 100, at: .zero, lossDraw: 0.5) == .milliseconds(110))
        var lossy = TrafficShaper(.init(bytesPerSecond: nil, latency: .milliseconds(10), lossPercent: 100))
        #expect(lossy.delay(forChunkOf: 100, at: .zero, lossDraw: 0.0) >= .milliseconds(210))
    }
}
