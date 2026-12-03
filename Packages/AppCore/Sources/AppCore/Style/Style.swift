import AppKit
import FlowStore
import Foundation
import Localization
import RulesEngine
import SwiftUI

public enum TextMeasure {
    public static func width(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight)]).width)
    }
    public static func widest(_ texts: [String], size: CGFloat, weight: NSFont.Weight = .regular) -> CGFloat {
        texts.map { width($0, size: size, weight: weight) }.max() ?? 0
    }
}

public enum RuleBuilderMetrics {
    public static let iconWidth: CGFloat = 20
    public static let dropdownChrome: CGFloat = 44
    public static let fieldColumnMinimum: CGFloat = 170
    public static let operatorColumnMinimum: CGFloat = 150
    public static let swatchWidth: CGFloat = 16
    public static func dropdownWidth(minimum: CGFloat, titles: [String], leading: CGFloat = 0, maximum: CGFloat = .infinity) -> CGFloat {
        max(minimum, min(TextMeasure.widest(titles, size: 13) + dropdownChrome + leading, maximum))
    }
    public static func menuFieldTitles(localizer: Localizer = L10n.localizer) -> [String] {
        ConditionFieldCatalog.menuFields.map { ConditionPresentation.fieldTitle($0, localizer: localizer) }
    }
    public static func fieldColumnWidth(localizer: Localizer = L10n.localizer) -> CGFloat {
        dropdownWidth(minimum: fieldColumnMinimum, titles: menuFieldTitles(localizer: localizer), leading: iconWidth, maximum: 230)
    }
    public static func operatorTitles(localizer: Localizer = L10n.localizer) -> [String] {
        let rows = ConditionFieldCatalog.menuFields.map { ConditionRowDescriptor(field: $0, localizer: localizer) }
            + CertificateField.allCases.map { ConditionRowDescriptor(field: .certificate, name: $0.rawValue, localizer: localizer) }
        return rows.flatMap { row -> [String] in
            switch row.operatorControl {
            case .none: []
            case .fixed(let text): [text]
            case .menu: row.operatorControl.items.filter { !$0.isLegacy }.map(\.title)
            }
        }
    }
    public static func operatorColumnWidth(localizer: Localizer = L10n.localizer) -> CGFloat { dropdownWidth(minimum: operatorColumnMinimum, titles: operatorTitles(localizer: localizer), maximum: 210) }
    public static func conditionRowExtraWidth(localizer: Localizer = L10n.localizer) -> CGFloat {
        (fieldColumnWidth(localizer: localizer) - fieldColumnMinimum) + (operatorColumnWidth(localizer: localizer) - operatorColumnMinimum)
    }
    public static func actionTypeTitles(localizer: Localizer = L10n.localizer) -> [String] { ActionType.allCases.map { localizer.string($0.titleKey) } }
    public static func actionTypeIdealWidth(localizer: Localizer = L10n.localizer) -> CGFloat { dropdownWidth(minimum: 190, titles: actionTypeTitles(localizer: localizer), leading: iconWidth, maximum: 240) }
    public static func actionTypePickerWidth(localizer: Localizer = L10n.localizer) -> CGFloat { max(280, TextMeasure.widest(actionTypeTitles(localizer: localizer), size: 13) + 112) }
    public static func fieldListWidth(localizer: Localizer = L10n.localizer) -> CGFloat { max(220, TextMeasure.widest(menuFieldTitles(localizer: localizer), size: 13) + 84) }
    public static func modeDropdownWidth(_ descriptor: ActionEditorDescriptor) -> CGFloat { dropdownWidth(minimum: 170, titles: descriptor.modes.map(\.title), maximum: 260) }
    public static func languageDropdownWidth(_ descriptor: ActionEditorDescriptor) -> CGFloat { dropdownWidth(minimum: 190, titles: descriptor.languages.map(\.title), maximum: 260) }
    public static func presetDropdownWidth(_ descriptor: ActionEditorDescriptor, current: String) -> CGFloat { dropdownWidth(minimum: 280, titles: descriptor.presetGroups.flatMap { $0.map(\.title) } + [current], maximum: 380) }
    public static func fixedChoiceWidth(minimum: CGFloat, titles: [String]) -> CGFloat { dropdownWidth(minimum: minimum, titles: titles, maximum: 320) }
    public static func markColorTitles(localizer: Localizer = L10n.localizer) -> [String] { MarkColorCatalog.choices().map { MarkColorCatalog.title(of: $0, localizer: localizer) } }
    public static func markDropdownWidth(localizer: Localizer = L10n.localizer) -> CGFloat { dropdownWidth(minimum: 140, titles: markColorTitles(localizer: localizer), leading: swatchWidth + 6, maximum: 240) }
    public static func markListWidth(localizer: Localizer = L10n.localizer) -> CGFloat { max(210, TextMeasure.widest(markColorTitles(localizer: localizer), size: 13) + 84) }
}

public enum SettingsMetrics {
    public static let titleColumnMinimum: CGFloat = 95
    public static let sidebarMinimum: CGFloat = 180
    public static let rowTitleKeys = [
        "advancedProxySheet.runningStatus", "advancedProxySheet.portLabel", "advancedProxySheet.advancedLabel",
        "appearancePane.fontSizeLabel", "appearancePane.bodyTabsLabel", "appearancePane.otherLabel",
        "generalPane.contentLayoutLabel", "generalPane.menuBarLabel", "generalPane.truncationLabel",
        "generalPane.behaviorLabel", "generalPane.languageLabel", "privacyPane.dataCollectionLabel",
        "advancedPane.setupLabel", "advancedPane.recordingLabel", "advancedPane.ruleBodyLimitLabel",
        "advancedPane.terminalLabel", "toolsPane.copyFormatLabel",
    ]
    public static let pageTitleKeys = SettingsPage.allCases.map { "settings.page.\($0.rawValue).title" }
    public static func titleColumnWidth(localizer: Localizer = L10n.localizer) -> CGFloat { max(95, TextMeasure.widest(rowTitleKeys.map { localizer.string($0) }, size: 13) + 2) }
    public static func sidebarWidth(localizer: Localizer = L10n.localizer) -> CGFloat { max(180, ceil(TextMeasure.widest(pageTitleKeys.map { localizer.string($0) }, size: 13) + 70)) }
}

public enum TableHeaderMetrics {
    public static func columnWidth(minimum: CGFloat, title: String) -> CGFloat { title.isEmpty ? minimum : max(minimum, TextMeasure.width(title, size: 12) + 26) }
}

public enum ShellStyle {
    public enum Token: CaseIterable, Sendable {
        case content, sidebar, toolbar, separator, accent, accentSoft, selection
        case textPrimary, textSecondary, success, failure, request, response, paused
        case failureSoft, failureSoftPressed, failureBorder
    }
    public static func hex(_ token: Token, dark: Bool) -> UInt32 {
        switch token {
        case .content: dark ? 0x1E1F22 : 0xFFFFFF
        case .sidebar: dark ? 0x26272B : 0xF6F7F9
        case .toolbar: dark ? 0x2A2B2F : 0xFBFBFC
        case .separator: dark ? 0x3A3C42 : 0xE4E6EB
        case .accent, .request: 0x2F6FED
        case .accentSoft: dark ? 0x22324F : 0xE8EFFD
        case .selection: dark ? 0x34363C : 0xE3E6EB
        case .textPrimary: dark ? 0xE6E7EA : 0x1F2328
        case .textSecondary: dark ? 0x9CA3AF : 0x6B7280
        case .success: dark ? 0x22C55E : 0x16A34A
        case .failure: dark ? 0xF87171 : 0xDC2626
        case .response: dark ? 0xF59E0B : 0xE8871E
        case .paused: dark ? 0x3D3423 : 0xFFF4D6
        case .failureSoft: dark ? 0x2B2427 : 0xFDF2F2
        case .failureSoftPressed: dark ? 0x412C2F : 0xF9DCDC
        case .failureBorder: dark ? 0x754042 : 0xF1A8A8
        }
    }
    public static func nsColor(_ token: Token) -> NSColor {
        NSColor(name: nil) { appearance in
            let v = hex(token, dark: appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
            return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        }
    }
    public static func color(_ token: Token) -> Color { Color(nsColor: nsColor(token)) }
    public static let railWidth: CGFloat = 44
    public static let sourceBarWidth: CGFloat = 170
    public static let inspectorDefaultWidth: CGFloat = 430
    public static let inspectorWidthRange: ClosedRange<CGFloat> = 320...760
    public static let rowHeight: CGFloat = 24
    public static let cornerRadius: CGFloat = 6
    public static let iconButtonSide: CGFloat = 24
    public static let tabUnderline: CGFloat = 2
}

public enum BadgeTone: Sendable { case neutral, success, pending, failure }

public struct StatusBadge: Equatable, Sendable {
    public var text: String
    public var tone: BadgeTone
    public static func of(_ flow: Flow) -> StatusBadge {
        if let code = flow.statusCode {
            return StatusBadge(text: String(code), tone: (200..<400).contains(code) ? .success : ((400..<600).contains(code) ? .failure : .neutral))
        }
        return switch flow.state {
        case .inProgress: StatusBadge(text: L10n.string("statusBadge.inProgress"), tone: .pending)
        case .failed: StatusBadge(text: L10n.string("statusBadge.failed"), tone: .failure)
        case .tunnel: StatusBadge(text: L10n.string("common.tunnel"), tone: .neutral)
        case .completed: StatusBadge(text: "–", tone: .neutral)
        }
    }
}

extension StatusClass {
    public func title(localizer: Localizer = L10n.localizer) -> String {
        switch self {
        case .informational: "1xx"
        case .success: "2xx"
        case .redirect: "3xx"
        case .clientError: "4xx"
        case .serverError: "5xx"
        case .failed: localizer.string("statusBadge.failed")
        }
    }
}

public enum Palette {
    public static var success: NSColor { .systemGreen }
    public static var pending: NSColor { .systemOrange }
    public static var failure: NSColor { .systemRed }
    public static var neutral: NSColor { .secondaryLabelColor }
    public static func text(for tone: BadgeTone) -> NSColor {
        switch tone {
        case .neutral: neutral
        case .success: success
        case .pending: pending
        case .failure: failure
        }
    }
    public static func badgeFill(for tone: BadgeTone) -> NSColor { tone == .neutral ? .quaternaryLabelColor : text(for: tone).withAlphaComponent(0.15) }
    public static var successColor: Color { Color(nsColor: success) }
    public static var pendingColor: Color { Color(nsColor: pending) }
    public static var failureColor: Color { Color(nsColor: failure) }
    public static var neutralColor: Color { Color(nsColor: neutral) }
    public static var neutralBadgeFillColor: Color { Color(nsColor: .quaternaryLabelColor) }
    public static func textColor(for tone: BadgeTone) -> Color { Color(nsColor: text(for: tone)) }
    public static func badgeFillColor(for tone: BadgeTone) -> Color { Color(nsColor: badgeFill(for: tone)) }
}

public enum MarkColorName: String, CaseIterable, Sendable { case red, orange, yellow, green, cyan, blue, purple, gray }

public struct MarkPreset: Sendable, Equatable, Identifiable {
    public let name: MarkColorName
    public let lightHex: String
    public let darkHex: String
    public var id: String { name.rawValue }
    public var localizationKey: String { "mark.color.\(name.rawValue)" }
}

public enum MarkPalette {
    public static let rowFillAlpha: Double = 0.15
    public static let solidRowFillAlpha: Double = 0.35
    public static let minimumTextOpacity: Double = 0.5
    public static let presets: [MarkPreset] = [
        .init(name: .red, lightHex: "#FF3B30", darkHex: "#FF453A"),
        .init(name: .orange, lightHex: "#FF9500", darkHex: "#FF9F0A"),
        .init(name: .yellow, lightHex: "#FFCC00", darkHex: "#FFD60A"),
        .init(name: .green, lightHex: "#34C759", darkHex: "#30D158"),
        .init(name: .cyan, lightHex: "#30B0C7", darkHex: "#40C8E0"),
        .init(name: .blue, lightHex: "#007AFF", darkHex: "#0A84FF"),
        .init(name: .purple, lightHex: "#AF52DE", darkHex: "#BF5AF2"),
        .init(name: .gray, lightHex: "#8E8E93", darkHex: "#98989D"),
    ]
    public static func opacity(ofHex hex: String) -> Double {
        guard hex.count == 9, hex.first == "#", let v = Int(hex.suffix(2), radix: 16) else { return 1 }
        return Double(v) / 255
    }
    public static func rowFillAlpha(forHex hex: String) -> Double { hex.count == 9 ? solidRowFillAlpha * opacity(ofHex: hex) : rowFillAlpha }
    public static func preset(forHex hex: String) -> MarkPreset? {
        let upper = hex.uppercased()
        return presets.first { $0.lightHex == upper || $0.darkHex == upper }
    }
    public static func darkHex(forLightHex hex: String) -> String {
        let upper = hex.count == 9 ? String(hex.uppercased().prefix(7)) : hex.uppercased()
        return presets.first(where: { $0.lightHex == upper })?.darkHex ?? adaptedForDark(hex)
    }
    public static func adaptedForDark(_ hex: String) -> String {
        guard let c = channels(of: hex) else { return hex }
        let (r, g, b) = (Double(c.0) / 255, Double(c.1) / 255, Double(c.2) / 255)
        let (maxV, delta) = (max(r, g, b), max(r, g, b) - min(r, g, b))
        var hue = delta == 0 ? 0.0 : (maxV == r ? (g - b) / delta : (maxV == g ? (b - r) / delta + 2 : (r - g) / delta + 4))
        if hue < 0 { hue += 6 }
        let value = maxV * 0.80
        let chroma = value * (maxV == 0 ? 0 : delta / maxV) * 0.85
        let (low, x) = (value - chroma, chroma * (1 - abs(hue.truncatingRemainder(dividingBy: 2) - 1)))
        let rgb: (Double, Double, Double) = switch Int(hue) {
        case 0: (chroma, x, 0)
        case 1: (x, chroma, 0)
        case 2: (0, chroma, x)
        case 3: (0, x, chroma)
        case 4: (x, 0, chroma)
        default: (chroma, 0, x)
        }
        func byte(_ v: Double) -> Int { min(255, max(0, Int(((v + low) * 255).rounded()))) }
        return String(format: "#%02X%02X%02X", byte(rgb.0), byte(rgb.1), byte(rgb.2))
    }
    public static func hex(from color: NSColor) -> String? {
        guard let rgb = color.usingColorSpace(.sRGB) else { return nil }
        func byte(_ v: CGFloat) -> Int { min(255, max(0, Int((v * 255).rounded()))) }
        return String(format: "#%02X%02X%02X", byte(rgb.redComponent), byte(rgb.greenComponent), byte(rgb.blueComponent))
    }
    public static func rowBackground(for mark: FlowMark) -> NSColor { dynamicColor(lightHex: mark.background, alpha: rowFillAlpha(forHex: mark.background)) }
    public static func foreground(for mark: FlowMark) -> NSColor? { mark.foreground.map { dynamicColor(lightHex: $0, alpha: max(minimumTextOpacity, opacity(ofHex: $0))) } }
    public static func swatch(forHex hex: String) -> NSColor { dynamicColor(lightHex: hex, alpha: 1) }
    private static func dynamicColor(lightHex: String, alpha: Double) -> NSColor {
        let dark = darkHex(forLightHex: lightHex)
        return NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : lightHex
            guard let c = channels(of: hex) else { return .clear }
            return NSColor(srgbRed: CGFloat(c.0) / 255, green: CGFloat(c.1) / 255, blue: CGFloat(c.2) / 255, alpha: CGFloat(alpha))
        }
    }
    private static func channels(of hex: String) -> (Int, Int, Int)? {
        guard hex.count == 7 || hex.count == 9, hex.first == "#", let v = Int(hex.dropFirst().prefix(6), radix: 16) else { return nil }
        return ((v >> 16) & 255, (v >> 8) & 255, v & 255)
    }
}
