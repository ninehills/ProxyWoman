import AppKit
import Foundation
import SwiftUI

enum TextMeasure {
  static func width(_ t: String, size s: CGFloat, weight w: NSFont.Weight = .regular) -> CGFloat { ceil((t as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: s, weight: w)]).width) }
  static func widest(_ ts: [String], size s: CGFloat, weight w: NSFont.Weight = .regular) -> CGFloat { ts.map { width($0, size: s, weight: w) }.max() ?? 0 }
}
enum RuleBuilderMetrics {
  static let iconWidth: CGFloat = 20
  static func dropdownWidth(minimum lo: CGFloat, titles ts: [String], leading l: CGFloat = 0, maximum hi: CGFloat = .infinity) -> CGFloat { max(lo, min(TextMeasure.widest(ts, size: 13) + 44 + l, hi)) }
  static func fields() -> [String] { ConditionFieldCatalog.menuFields.map(ConditionPresentation.fieldTitle) }
  static func actions() -> [String] { ActType.allCases.map { tr($0.titleKey) } }
  static func marks() -> [String] { MarkColorCatalog.choices().map(MarkColorCatalog.title(of:)) }
  static func fieldColumnWidth() -> CGFloat { dropdownWidth(minimum: 170, titles: fields(), leading: iconWidth, maximum: 230) }
  static func operatorColumnWidth() -> CGFloat {
    let rs = ConditionFieldCatalog.menuFields.map { ConditionRowDescriptor(field: $0) } + CertificateField.allCases.map { ConditionRowDescriptor(field: .certificate, name: $0.rawValue) }
    let ts = rs.flatMap { r -> [String] in switch r.operatorControl { case .none: [] case .fixed(let t): [t] case .menu: r.operatorControl.items.filter { !$0.isLegacy }.map(\.title) } }
    return dropdownWidth(minimum: 150, titles: ts, maximum: 210)
  }
  static func conditionRowExtraWidth() -> CGFloat { (fieldColumnWidth() - 170) + (operatorColumnWidth() - 150) }
  static func actionTypeIdealWidth() -> CGFloat { dropdownWidth(minimum: 190, titles: actions(), leading: iconWidth, maximum: 240) }
  static func actionTypePickerWidth() -> CGFloat { max(280, TextMeasure.widest(actions(), size: 13) + 112) }
  static func fieldListWidth() -> CGFloat { max(220, TextMeasure.widest(fields(), size: 13) + 84) }
  static func modeDropdownWidth(_ d: ActionEditorDescriptor) -> CGFloat { dropdownWidth(minimum: 170, titles: d.modes.map(\.title), maximum: 260) }
  static func languageDropdownWidth(_ d: ActionEditorDescriptor) -> CGFloat { dropdownWidth(minimum: 190, titles: d.languages.map(\.title), maximum: 260) }
  static func presetDropdownWidth(_ d: ActionEditorDescriptor, current c: String) -> CGFloat { dropdownWidth(minimum: 280, titles: d.presetGroups.flatMap { $0.map(\.title) } + [c], maximum: 380) }
  static func fixedChoiceWidth(minimum lo: CGFloat, titles ts: [String]) -> CGFloat { dropdownWidth(minimum: lo, titles: ts, maximum: 320) }
  static func markDropdownWidth() -> CGFloat { dropdownWidth(minimum: 140, titles: marks(), leading: 22, maximum: 240) }
  static func markListWidth() -> CGFloat { max(210, TextMeasure.widest(marks(), size: 13) + 84) }
}
enum SettingsMetrics {
  static let rowTitleKeys = [
    ("advancedProxySheet", ["runningStatus", "portLabel", "advancedLabel"]),
    ("appearancePane", ["fontSizeLabel", "bodyTabsLabel", "otherLabel"]),
    ("generalPane", ["contentLayoutLabel", "menuBarLabel", "truncationLabel", "behaviorLabel", "languageLabel"]),
    ("privacyPane", ["dataCollectionLabel"]),
    ("advancedPane", ["setupLabel", "recordingLabel", "ruleBodyLimitLabel", "terminalLabel"]),
    ("toolsPane", ["copyFormatLabel"]),
  ].flatMap { p, ks in ks.map { "\(p).\($0)" } }
  static func titleColumnWidth() -> CGFloat { max(95, TextMeasure.widest(rowTitleKeys.map(tr), size: 13) + 2) }
  static func sidebarWidth() -> CGFloat { max(180, ceil(TextMeasure.widest(SettingsPage.allCases.map(\.title), size: 13) + 70)) }
}
enum TableHeaderMetrics {
  static func columnWidth(minimum lo: CGFloat, title t: String) -> CGFloat { t.isEmpty ? lo : max(lo, TextMeasure.width(t, size: 12) + 26) }
}
enum ShellStyle {
  enum Token: CaseIterable {
    case content, sidebar, toolbar, separator, accent, accentSoft, selection, textPrimary, textSecondary
    case success, failure, request, response, paused, failureSoft, failureSoftPressed, failureBorder
  }
  static let pairs: [Token: (UInt32, UInt32)] = [
    .content: (0xFFFFFF, 0x1E1F22), .sidebar: (0xF6F7F9, 0x26272B), .toolbar: (0xFBFBFC, 0x2A2B2F),
    .separator: (0xE4E6EB, 0x3A3C42), .accent: (0x2F6FED, 0x2F6FED), .request: (0x2F6FED, 0x2F6FED),
    .accentSoft: (0xE8EFFD, 0x22324F), .selection: (0xE3E6EB, 0x34363C), .textPrimary: (0x1F2328, 0xE6E7EA),
    .textSecondary: (0x6B7280, 0x9CA3AF), .success: (0x16A34A, 0x22C55E), .failure: (0xDC2626, 0xF87171),
    .response: (0xE8871E, 0xF59E0B), .paused: (0xFFF4D6, 0x3D3423), .failureSoft: (0xFDF2F2, 0x2B2427),
    .failureSoftPressed: (0xF9DCDC, 0x412C2F), .failureBorder: (0xF1A8A8, 0x754042),
  ]
  static func hex(_ t: Token, dark: Bool) -> UInt32 { pairs[t].map { dark ? $0.1 : $0.0 } ?? 0 }
  static func nsColor(_ t: Token) -> NSColor {
    NSColor(name: nil) {
      let v = hex(t, dark: $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
      return NSColor(srgbRed: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
    }
  }
  static func color(_ t: Token) -> Color { Color(nsColor: nsColor(t)) }
  static let railWidth: CGFloat = 44, sourceBarWidth: CGFloat = 170, inspectorDefaultWidth: CGFloat = 430
  static let inspectorWidthRange: ClosedRange<CGFloat> = 320...760, rowHeight: CGFloat = 24, cornerRadius: CGFloat = 6, iconButtonSide: CGFloat = 24, tabUnderline: CGFloat = 2
}
enum BadgeTone { case neutral, success, pending, failure }
struct StatusBadge: Equatable {
  var text: String, tone: BadgeTone
  static func of(_ f: Flow) -> Self {
    if let c = f.statusCode { return .init(text: String(c), tone: (200..<400).contains(c) ? .success : (400..<600).contains(c) ? .failure : .neutral) }
    return switch f.state {
    case .inProgress: .init(text: tr("statusBadge.inProgress"), tone: .pending) case .failed: .init(text: tr("statusBadge.failed"), tone: .failure)
    case .tunnel: .init(text: tr("common.tunnel"), tone: .neutral) case .completed: .init(text: "–", tone: .neutral)
    }
  }
}
extension StatusClass {
  func title() -> String {
    switch self { case .informational: "1xx" case .success: "2xx" case .redirect: "3xx" case .clientError: "4xx" case .serverError: "5xx" case .failed: tr("statusBadge.failed") }
  }
}
enum Palette {
  static var success: NSColor { .systemGreen }
  static var pending: NSColor { .systemOrange }
  static var failure: NSColor { .systemRed }
  static var neutral: NSColor { .secondaryLabelColor }
  static func text(for t: BadgeTone) -> NSColor { t == .success ? success : t == .pending ? pending : t == .failure ? failure : neutral }
  static func badgeFill(for t: BadgeTone) -> NSColor { t == .neutral ? .quaternaryLabelColor : text(for: t).withAlphaComponent(0.15) }
  static var successColor: Color { Color(nsColor: success) }
  static var pendingColor: Color { Color(nsColor: pending) }
  static var failureColor: Color { Color(nsColor: failure) }
  static var neutralColor: Color { Color(nsColor: neutral) }
  static var neutralBadgeFillColor: Color { Color(nsColor: .quaternaryLabelColor) }
  static func textColor(for t: BadgeTone) -> Color { Color(nsColor: text(for: t)) }
  static func badgeFillColor(for t: BadgeTone) -> Color { Color(nsColor: badgeFill(for: t)) }
}
enum MarkColorName: String, CaseIterable { case red, orange, yellow, green, cyan, blue, purple, gray }
struct MarkPreset: Equatable, Identifiable {
  let name: MarkColorName, lightHex, darkHex: String
  var id: String { name.rawValue }
  var localizationKey: String { "mark.color.\(name.rawValue)" }
}
enum MarkPalette {
  static let presets: [MarkPreset] = zip(MarkColorName.allCases, [
    ("#FF3B30", "#FF453A"), ("#FF9500", "#FF9F0A"), ("#FFCC00", "#FFD60A"), ("#34C759", "#30D158"),
    ("#30B0C7", "#40C8E0"), ("#007AFF", "#0A84FF"), ("#AF52DE", "#BF5AF2"), ("#8E8E93", "#98989D"),
  ]).map { .init(name: $0, lightHex: $1.0, darkHex: $1.1) }
  static func opacity(ofHex h: String) -> Double { h.count == 9 && h.first == "#" ? Int(h.suffix(2), radix: 16).map { Double($0) / 255 } ?? 1 : 1 }
  static func preset(forHex h: String) -> MarkPreset? { presets.first { $0.lightHex == h.uppercased() || $0.darkHex == h.uppercased() } }
  static func darkHex(forLightHex hex: String) -> String {
    let up = String(hex.uppercased().prefix(7))
    if let p = presets.first(where: { $0.lightHex == up }) { return p.darkHex }
    guard let c = channels(hex) else { return hex }
    let (r, g, b) = (Double(c.0) / 255, Double(c.1) / 255, Double(c.2) / 255), (mx, d) = (max(r, g, b), max(r, g, b) - min(r, g, b))
    var h = d == 0 ? 0.0 : (mx == r ? (g - b) / d : (mx == g ? (b - r) / d + 2 : (r - g) / d + 4))
    if h < 0 { h += 6 }
    let v = mx * 0.80, ch = v * (mx == 0 ? 0 : d / mx) * 0.85, lo = v - ch, x = ch * (1 - abs(h.truncatingRemainder(dividingBy: 2) - 1))
    let rgb: (Double, Double, Double) = [(ch, x, 0), (x, ch, 0), (0, ch, x), (0, x, ch), (x, 0, ch), (ch, 0, x)][min(max(Int(h), 0), 5)]
    let u: (Double) -> Int = { min(255, max(0, Int((($0 + lo) * 255).rounded()))) }
    return String(format: "#%02X%02X%02X", u(rgb.0), u(rgb.1), u(rgb.2))
  }
  static func hex(from c: NSColor) -> String? {
    guard let rgb = c.usingColorSpace(.sRGB) else { return nil }
    let u: (CGFloat) -> Int = { min(255, max(0, Int(($0 * 255).rounded()))) }
    return String(format: "#%02X%02X%02X", u(rgb.redComponent), u(rgb.greenComponent), u(rgb.blueComponent))
  }
  static func rowBackground(for m: FlowMark) -> NSColor { dynamic(m.background, alpha: m.background.count == 9 ? 0.35 * opacity(ofHex: m.background) : 0.15) }
  static func foreground(for m: FlowMark) -> NSColor? { m.foreground.map { dynamic($0, alpha: max(0.5, opacity(ofHex: $0))) } }
  static func swatch(forHex h: String) -> NSColor { dynamic(h, alpha: 1) }
  static func dynamic(_ light: String, alpha: Double) -> NSColor {
    let dark = darkHex(forLightHex: light)
    return NSColor(name: nil) {
      guard let c = channels($0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light) else { return .clear }
      return NSColor(srgbRed: CGFloat(c.0) / 255, green: CGFloat(c.1) / 255, blue: CGFloat(c.2) / 255, alpha: CGFloat(alpha))
    }
  }
  static func channels(_ h: String) -> (Int, Int, Int)? {
    guard (h.count == 7 || h.count == 9), h.first == "#", let v = Int(h.dropFirst().prefix(6), radix: 16) else { return nil }
    return ((v >> 16) & 255, (v >> 8) & 255, v & 255)
  }
}
