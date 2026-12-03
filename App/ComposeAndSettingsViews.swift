import AppCore
import AppKit
import CertKit
import CoreImage
import Darwin
import FlowStore
import Localization
import MCPKit
import ProxyCore
import RulesEngine
import SwiftUI
import SystemProxy
import UniformTypeIdentifiers
import Viewers

func formatDate(_ date: Date, format: String, posix: Bool = false) -> String {
    let f = DateFormatter()
    f.locale = posix ? Locale(identifier: "en_US_POSIX") : L10n.locale
    if posix { f.dateFormat = format } else { f.setLocalizedDateFormatFromTemplate(format) }
    return f.string(from: date)
}
private func cString(_ buf: [CChar]) -> String { String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) }
private func parseLines(_ text: String) -> [String] { text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }

extension View {
    func labeled(_ label: String, help: String? = nil) -> some View { self.help(help ?? label).accessibilityLabel(label) }
    func hairline(_ edge: Alignment, color: Color = ShellStyle.color(.separator)) -> some View {
        let v = edge == .leading || edge == .trailing
        return overlay(alignment: edge) { Rectangle().fill(color).frame(width: v ? 1 : nil, height: v ? nil : 1) }
    }
    func surface(_ fill: Color = ShellStyle.color(.content), border: Color = ShellStyle.color(.separator), radius: CGFloat = ShellStyle.cornerRadius, lineWidth: CGFloat = 1) -> some View {
        background(RoundedRectangle(cornerRadius: radius).fill(fill)).overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(border, lineWidth: lineWidth))
    }
    func borderedBox(minHeight: CGFloat? = nil, height: CGFloat? = nil, hPad: CGFloat = 8, vPad: CGFloat = 0, isInvalid: Bool = false) -> some View {
        padding(.horizontal, hPad).padding(.vertical, vPad).frame(minHeight: minHeight, alignment: .topLeading).frame(height: height)
            .surface(border: isInvalid ? Palette.failureColor : ShellStyle.color(.separator))
    }
    func builderBordered() -> some View { borderedBox(height: BuilderDropdownLabel<EmptyView>.height) }
    func iconMenuStyle() -> some View { menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize() }
    func placeholderText() -> some View { foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) }
    func clearListConfirmation(isPresented: Binding<Bool>, clear: @escaping () -> Void) -> some View {
        confirmationDialog(L("toolWindow.bar.clearAllTitle"), isPresented: isPresented) {
            Button(L("toolWindow.bar.clearAllConfirm"), role: .destructive, action: clear)
            Button(L("common.cancel"), role: .cancel) {}
        } message: { Text(L("toolWindow.bar.clearAllMessage")) }
    }
}

@MainActor func helpCaption(_ text: String, font: Font = .caption, tint: Color = .secondary) -> some View {
    Text(text).font(font).foregroundStyle(tint).fixedSize(horizontal: false, vertical: true)
}
@MainActor func statusLabel(_ text: String, symbol: String, tint: Color, font: Font? = nil) -> some View {
    Label(text, systemImage: symbol).font(font).foregroundStyle(tint).fixedSize(horizontal: false, vertical: true)
}
@MainActor func choicePicker<T: Hashable>(_ label: String, selection: Binding<T>, options: [(T, String)]) -> some View {
    Picker(label, selection: selection) { ForEach(Array(options.enumerated()), id: \.offset) { Text($1.1).tag($1.0) } }
}
@MainActor func segmentedPicker<T: Hashable>(_ label: String, selection: Binding<T>, options: [(T, String)]) -> some View {
    choicePicker(label, selection: selection, options: options).pickerStyle(.segmented).labelsHidden()
}
@MainActor func vScroll<C: View>(spacing: CGFloat = 8, @ViewBuilder content: () -> C) -> some View {
    ScrollView { VStack(alignment: .leading, spacing: spacing) { content() }.frame(maxWidth: .infinity, alignment: .leading) }
}
@MainActor func outlineBtn(_ title: String, icon: String? = nil, height: CGFloat = 28, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        if let icon { Label(title, systemImage: icon) } else { Text(title) }
    }.buttonStyle(OutlineButtonStyle(minHeight: height))
}
@MainActor func squareBtn(_ symbol: String, label: String, help: String? = nil, side: CGFloat = ShellStyle.iconButtonSide,
                          tint: Color? = nil, delete: Bool = false, action: @escaping () -> Void) -> some View {
    Button(action: action) { Image(systemName: symbol).foregroundStyle(tint ?? (delete ? ShellStyle.color(.failure) : ShellStyle.color(.textPrimary))) }
        .buttonStyle(delete ? DeleteSquareButtonStyle() : IconSquareButtonStyle(side: side)).labeled(label, help: help)
}
@MainActor func squareMenu<C: View>(_ symbol: String, label: String, side: CGFloat = 28, @ViewBuilder content: () -> C) -> some View {
    Menu(content: content) { Image(systemName: symbol) }
        .menuStyle(.button).buttonStyle(IconSquareButtonStyle(side: side)).menuIndicator(.hidden).fixedSize().labeled(label)
}
@MainActor func iconMenu<C: View>(_ symbol: String, label: String, help: String? = nil, @ViewBuilder content: () -> C) -> some View {
    Menu(content: content) { Image(systemName: symbol) }.iconMenuStyle().labeled(label, help: help)
}
@MainActor @ViewBuilder func settingsBox<C: View>(_ title: String? = nil, spacing: CGFloat = 8, @ViewBuilder content: () -> C) -> some View {
    let inner = VStack(alignment: .leading, spacing: spacing) { content() }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
    if let title { GroupBox(title) { inner } } else { GroupBox { inner } }
}
@MainActor func sheetBox<B: View, A: View>(_ title: String, font: Font = .headline, width: CGFloat? = nil, padding: CGFloat = 20, spacing: CGFloat = 12,
                                           @ViewBuilder content: () -> B, @ViewBuilder actions: () -> A) -> some View {
    VStack(alignment: .leading, spacing: spacing) {
        Text(title).font(font)
        content()
        HStack {
            Spacer()
            actions()
        }
    }.padding(padding).frame(width: width)
}
@MainActor func linesReportSheet(title: String, summary: String? = nil, lines: [String], closeTitle: String, width: CGFloat? = 440,
                                 maxScrollHeight: CGFloat? = 220, secondaryLines: Bool = true, cancelShortcut: Bool = false, close: @escaping () -> Void) -> some View {
    sheetBox(title, width: width, padding: width == nil ? 16 : 20) {
        if let summary { Text(summary) }
        if !lines.isEmpty {
            vScroll(spacing: secondaryLines ? 4 : 3) {
                ForEach(Array(lines.enumerated()), id: \.offset) { Text($1).foregroundStyle(secondaryLines ? .secondary : .primary) }
            }.textSelection(.enabled).frame(maxHeight: maxScrollHeight)
        }
    } actions: { Button(closeTitle, action: close).keyboardShortcut(cancelShortcut ? .cancelAction : .defaultAction) }
}
@MainActor func keyValueRow(nameLabel: String, valueLabel: String, removeLabel: String, name: Binding<String>, value: Binding<String>,
                            valuePrompt: String? = nil, nameMaxWidth: CGFloat = 220, rounded: Bool = false, accessible: Bool = false, remove: @escaping () -> Void) -> some View {
    @ViewBuilder func field(_ label: String, _ text: Binding<String>, _ prompt: String?) -> some View {
        let base = TextField(label, text: text, prompt: prompt.map(Text.init)).labelsHidden()
        let styled = Group { if rounded { base.textFieldStyle(.roundedBorder) } else { base } }
        if accessible { styled.accessibilityLabel(label) } else { styled }
    }
    return HStack(spacing: 6) {
        field(nameLabel, name, nil).frame(maxWidth: nameMaxWidth)
        field(valueLabel, value, valuePrompt)
        Button(removeLabel, systemImage: "minus.circle", action: remove).labelStyle(.iconOnly).buttonStyle(.borderless)
    }
}
@MainActor func codeBox(_ text: Binding<String>, font: Font = .system(size: 12, design: .monospaced), minHeight: CGFloat = 120,
                        maxHeight: CGFloat? = nil, placeholder: String? = nil, isInvalid: Bool = false, a11y: String? = nil) -> some View {
    TextEditor(text: text).font(font).scrollContentBackground(.hidden).autocorrectionDisabled()
        .frame(minHeight: minHeight, maxHeight: maxHeight).padding(.horizontal, -3)
        .overlay(alignment: .topLeading) {
            if let placeholder, text.wrappedValue.isEmpty {
                Text(placeholder).foregroundStyle(ShellStyle.color(.textSecondary)).padding(.horizontal, 5).padding(.vertical, 8).allowsHitTesting(false)
            }
        }
        .borderedBox(minHeight: minHeight, vPad: 4, isInvalid: isInvalid).accessibilityLabel(a11y ?? "")
}
@MainActor func popoverRow<L: View>(_ title: String, selected: Bool, dimmed: Bool = false, height: CGFloat = 26, trailing: String? = nil,
                                    action: @escaping () -> Void, @ViewBuilder leading: () -> L) -> some View {
    Button(action: action) {
        HStack(spacing: 8) {
            leading()
            Text(title).font(.system(size: 13)).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 8)
            if let trailing { Image(systemName: trailing).font(.caption).foregroundStyle(.secondary) }
            if selected { Image(systemName: "checkmark").font(.system(size: 11)) }
        }
        .foregroundStyle(ShellStyle.color(dimmed ? .textSecondary : .textPrimary)).padding(.horizontal, 6).frame(height: height)
        .background(RoundedRectangle(cornerRadius: ShellStyle.cornerRadius).fill(selected ? ShellStyle.color(.selection) : .clear)).contentShape(Rectangle())
    }.buttonStyle(.plain)
}
@MainActor func appBanner<C: View>(symbol: String, tint: Color, background: Color? = nil, @ViewBuilder content: () -> C) -> some View {
    VStack(spacing: 0) {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(tint)
            content()
        }.padding(.horizontal, 12).padding(.vertical, 8).background(background ?? tint.opacity(0.12))
        Divider()
    }
}
@MainActor func dismissibleBanner(symbol: String, tint: Color, background: Color? = nil, message: String, dismiss: @escaping () -> Void) -> some View {
    appBanner(symbol: symbol, tint: tint, background: background) {
        Text(message).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        Button(L("common.close"), systemImage: "xmark", action: dismiss).labelStyle(.iconOnly).buttonStyle(.borderless)
    }
}
@MainActor func clearButton(_ action: @escaping () -> Void) -> some View {
    Button(action: action) { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)) }
        .buttonStyle(.plain).foregroundStyle(ShellStyle.color(.textSecondary)).labeled(L("rules.builder.clearValue"))
}
@MainActor func caseToggle(_ isOn: Bool, helpKey: String, toggle: @escaping () -> Void) -> some View {
    Button(action: toggle) { Text(verbatim: "Aa").font(.system(size: 11, weight: .medium)).foregroundStyle(isOn ? ShellStyle.color(.accent) : ShellStyle.color(.textSecondary)) }
        .buttonStyle(.plain).labeled(L(helpKey)).accessibilityAddTraits(isOn ? .isSelected : [])
}
@MainActor func toolEmptyState(_ message: String, hint: Bool = true) -> some View {
    VStack(spacing: 6) {
        Text(message)
        if hint { Text(L("toolWindow.empty.hint")) }
    }.multilineTextAlignment(.center).foregroundStyle(.secondary).padding(24).allowsHitTesting(false)
}

struct ShellButtonStyle: ButtonStyle {
    enum Kind { case outline, primary, iconSquare, deleteSquare }
    @Environment(\.isEnabled) private var isEnabled
    let kind: Kind
    var size: CGFloat = ShellStyle.iconButtonSide
    func makeBody(configuration: Configuration) -> some View {
        let primary = kind == .primary, delete = kind == .deleteSquare, square = kind == .iconSquare || delete
        let fill: Color = switch kind {
        case .primary: ShellStyle.color(.accent).opacity(configuration.isPressed ? 0.8 : 1)
        case .deleteSquare: ShellStyle.color(configuration.isPressed ? .failureSoftPressed : .failureSoft)
        case .outline, .iconSquare: ShellStyle.color(configuration.isPressed ? .selection : .content)
        }
        return configuration.label
            .font(.system(size: delete ? 13 : 12, weight: primary ? .medium : .regular))
            .foregroundStyle(primary ? Color.white : ShellStyle.color(delete ? .failure : .textPrimary))
            .padding(.horizontal, square ? 0 : (primary ? 10 : 8))
            .frame(width: square ? size : nil, height: square ? size : nil).frame(minHeight: square ? nil : size)
            .surface(fill, border: primary ? .clear : ShellStyle.color(delete ? .failureBorder : .separator))
            .opacity(isEnabled ? 1 : 0.5).contentShape(RoundedRectangle(cornerRadius: ShellStyle.cornerRadius))
    }
}
func OutlineButtonStyle(minHeight: CGFloat = ShellStyle.iconButtonSide) -> ShellButtonStyle { .init(kind: .outline, size: minHeight) }
func PrimaryButtonStyle(minHeight: CGFloat = ShellStyle.iconButtonSide) -> ShellButtonStyle { .init(kind: .primary, size: minHeight) }
func IconSquareButtonStyle(side: CGFloat = ShellStyle.iconButtonSide) -> ShellButtonStyle { .init(kind: .iconSquare, size: side) }
func DeleteSquareButtonStyle() -> ShellButtonStyle { .init(kind: .deleteSquare, size: BuilderDropdownLabel<EmptyView>.height) }

struct CapsuleSwitchStyle: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule().fill(configuration.isOn ? ShellStyle.color(.accent) : ShellStyle.color(.separator))
                Circle().fill(Color.white).padding(2)
            }.frame(width: 28, height: 16).animation(.easeOut(duration: 0.12), value: configuration.isOn)
        }.buttonStyle(.plain).opacity(isEnabled ? 1 : 0.5).accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

struct ShellTabStrip<Tab: Hashable & Identifiable>: View {
    let tabs: [Tab]
    @Binding var selection: Tab
    let title: (Tab) -> String
    let icon: (Tab) -> String?
    var accessory: (Tab) -> AnyView? = { _ in nil }
    var iconOnlyWhenUnselected = false
    var maxTitleWidth: CGFloat? = nil
    var afterTabs: AnyView? = nil
    var trailing: AnyView? = nil
    var body: some View {
        HStack(spacing: 0) {
            ForEach(tabs) { tab in
                let selected = tab == selection, extra = accessory(tab), symbol = icon(tab)
                let iconOnly = iconOnlyWhenUnselected && symbol != nil && !InspectorTabStripPolicy.showsTitle(selected: selected)
                HStack(spacing: 0) {
                    Button { selection = tab } label: {
                        HStack(spacing: 4) {
                            if let symbol { Image(systemName: symbol).imageScale(.small).accessibilityHidden(true) }
                            if !iconOnly { Text(title(tab)).lineLimit(1).frame(maxWidth: maxTitleWidth, alignment: .leading) }
                        }
                        .padding(.leading, iconOnly ? 0 : 10).padding(.trailing, iconOnly ? 0 : (extra == nil ? 10 : 4))
                        .frame(width: iconOnly ? CGFloat(InspectorTabStripPolicy.iconTabWidth) : nil, height: 30)
                        .contentShape(Rectangle()).accessibilityLabel(title(tab))
                    }.help(title(tab)).buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                    if let extra { extra.padding(.trailing, 8) }
                }
                .font(.system(size: 12, weight: selected ? .medium : .regular))
                .foregroundStyle(selected ? ShellStyle.color(.textPrimary) : ShellStyle.color(.textSecondary))
                .background(selected ? ShellStyle.color(.content) : .clear)
                .overlay(alignment: .bottom) { if selected { Rectangle().fill(ShellStyle.color(.accent)).frame(height: ShellStyle.tabUnderline) } }
            }
            if let afterTabs { afterTabs }
            Spacer(minLength: 0)
            if let trailing { trailing.padding(.trailing, 6) }
        }.background(ShellStyle.color(.toolbar)).hairline(.bottom)
    }
}

struct BuilderDropdownLabel<Leading: View>: View {
    nonisolated static var height: CGFloat { 28 }
    let title: String
    var tag: String? = nil
    @ViewBuilder let leading: Leading
    var body: some View {
        HStack(spacing: 6) {
            leading
            Text(title).font(.system(size: 13)).foregroundStyle(ShellStyle.color(.textPrimary)).lineLimit(1).truncationMode(.tail).help(title)
            if let tag {
                Text(tag).font(.system(size: 10)).padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(Palette.neutralBadgeFillColor)).foregroundStyle(ShellStyle.color(.textSecondary)).lineLimit(1).fixedSize()
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.down").font(.system(size: 11, weight: .medium)).foregroundStyle(ShellStyle.color(.textSecondary)).accessibilityHidden(true)
        }.frame(maxWidth: .infinity, alignment: .leading).builderBordered().contentShape(RoundedRectangle(cornerRadius: ShellStyle.cornerRadius))
    }
}
extension BuilderDropdownLabel where Leading == EmptyView {
    init(title: String, tag: String? = nil) { self.init(title: title, tag: tag) { EmptyView() } }
}

struct BuilderDropdown<Value: Hashable>: View {
    struct Option: Identifiable {
        var value: Value
        var title: String
        var id: Value { value }
    }
    let label: String
    let options: [Option]
    @Binding var selection: Value
    var body: some View {
        let current = options.first { $0.value == selection }?.title ?? ""
        Menu { Picker(label, selection: $selection) { ForEach(options) { Text($0.title).tag($0.value) } }.pickerStyle(.inline).labelsHidden() } label: {
            BuilderDropdownLabel(title: current)
        }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).accessibilityLabel(label).accessibilityValue(current)
    }
}

struct BuilderMenuItem: Identifiable {
    var id, title: String
    var isSelected: Bool
    var isLegacy = false
}

struct BuilderMenuDropdown: View {
    let label, title: String
    var tag: String? = nil
    let groups: [[BuilderMenuItem]]
    let onSelect: (String) -> Void
    var body: some View {
        Menu {
            ForEach(Array(groups.enumerated()), id: \.offset) { idx, group in
                if idx > 0 { Divider() }
                ForEach(group) { item in
                    Toggle(isOn: bind({ item.isSelected }, { _ in onSelect(item.id) })) { Text(item.isLegacy ? Lf("rules.editor3.legacyOption", item.title) : item.title) }
                }
            }
        } label: { BuilderDropdownLabel(title: title, tag: tag) }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).accessibilityLabel(label).accessibilityValue(title)
    }
}

struct ConditionDateBox: View {
    let value, placeholder: String
    let setDate: (Date) -> Void
    let clear: () -> Void
    var body: some View {
        HStack(spacing: 6) {
            if let date = ConditionDate.date(from: value) {
                DatePicker(L("rules.editor2.row.value"), selection: bind({ date }, { if $0 != date { setDate($0) } }), displayedComponents: .date)
                    .labelsHidden().datePickerStyle(.field).environment(\.locale, Locale(identifier: "en_US")).accessibilityLabel(L("rules.editor2.row.value"))
                Spacer(minLength: 0)
            } else {
                Button { setDate(Date()) } label: {
                    HStack {
                        Text(value.isEmpty ? placeholder : value).font(.system(size: 13)).foregroundStyle(ShellStyle.color(.textSecondary))
                        Spacer(minLength: 0)
                        Image(systemName: "calendar").foregroundStyle(ShellStyle.color(.textSecondary))
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).labeled(L("rules.editor3.date.choose"))
            }
            if !value.isEmpty { clearButton(clear) }
        }.builderBordered()
    }
}

extension ToolKeyPress {
    init(_ event: NSEvent) { self.init(keyCode: event.keyCode, characters: event.charactersIgnoringModifiers ?? "", modifiers: event.modifierFlags, isRepeat: event.isARepeat) }
}
@MainActor enum ToolTableFocus {
    static func isTableFocused(_ responder: NSResponder?, anchor: NSView) -> Bool {
        guard let table = responder as? NSTableView, table.window != nil, anchor.window === table.window else { return false }
        let host = table.enclosingScrollView ?? table
        return host.convert(host.bounds, to: nil).insetBy(dx: -1, dy: -1).contains(anchor.convert(NSPoint(x: anchor.bounds.midX, y: anchor.bounds.midY), to: nil))
    }
}
struct ToolTableKeyMonitor: NSViewRepresentable {
    let actions: ToolTableActions
    func makeNSView(context: Context) -> ToolTableKeyMonitorView {
        let v = ToolTableKeyMonitorView()
        v.actions = actions
        return v
    }
    func updateNSView(_ view: ToolTableKeyMonitorView, context: Context) { view.actions = actions }
    static func dismantleNSView(_ view: ToolTableKeyMonitorView, coordinator: ()) { view.removeMonitor() }
}
final class ToolTableKeyMonitorView: NSView {
    var actions = ToolTableActions()
    private var monitor: Any?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeMonitor()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.consumes(event) ?? false } ? nil : event
        }
    }
    func removeMonitor() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
    func consumes(_ event: NSEvent) -> Bool { route(ToolKeyPress(event), from: event.window) }
    func route(_ press: ToolKeyPress, from eventWindow: NSWindow?) -> Bool {
        guard let window, eventWindow === window, ToolTableFocus.isTableFocused(window.firstResponder, anchor: self) else { return false }
        return actions.handle(press)
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var acceptsFirstResponder: Bool { false }
}
enum ToolBarSymbol {
    static let target: CGFloat = 24
    static func image(_ name: String) -> some View { Image(systemName: name).frame(width: target, height: target).contentShape(Rectangle()) }
}
struct ToolBarAddButton: View {
    let label: String
    let action: () -> Void
    var body: some View { Button(action: action) { ToolBarSymbol.image("plus") }.labeled(label) }
}
struct ToolWindowSkeleton<Top: View, Content: View, Bottom: View>: View {
    let enableTitle: String
    @Binding var isEnabled: Bool
    let description, order: String
    let legend: [ToolTableCommand]
    let actions: ToolTableActions
    @ViewBuilder let top: Top
    @ViewBuilder let content: Content
    @ViewBuilder let bottom: Bottom
    var body: some View {
        let legendText = ToolShortcutLegend.text(for: legend)
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Toggle(enableTitle, isOn: $isEnabled).toggleStyle(.checkbox)
                Text(description).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                helpCaption(order, font: .callout)
            }.frame(maxWidth: .infinity, alignment: .leading)
            top
            content.background(ToolTableKeyMonitor(actions: actions))
            Text(legendText).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail).help(legendText)
            bottom
        }.padding(12)
    }
}
struct ToolWindowBottomBar<Add: View, More: View>: View {
    let removeLabel: String
    let canRemove: Bool
    let remove: () -> Void
    let helpParagraphs: [String]
    @Binding var filter: ToolListFilter
    var showsMore = true
    @ViewBuilder let add: Add
    @ViewBuilder let more: More
    @State private var showsFilter = false
    @State private var showsHelp = false
    @FocusState private var filterFocused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if showsFilter {
                TextField(L("toolWindow.bar.filter"), text: $filter.query, prompt: Text(L("toolWindow.bar.filterPrompt")))
                    .textFieldStyle(.roundedBorder).labelsHidden().focused($filterFocused).accessibilityLabel(L("toolWindow.bar.filter"))
            }
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    add
                    Button(action: remove) { ToolBarSymbol.image("minus") }.labeled(removeLabel).disabled(!canRemove)
                    Button { showsHelp.toggle() } label: { ToolBarSymbol.image("questionmark.circle") }.labeled(L("toolWindow.bar.help"))
                        .popover(isPresented: $showsHelp, arrowEdge: .top) {
                            VStack(alignment: .leading, spacing: 8) { ForEach(helpParagraphs, id: \.self) { Text($0).fixedSize(horizontal: false, vertical: true) } }
                                .frame(width: 320, alignment: .leading).padding(14)
                        }
                }.buttonStyle(.borderless)
                Spacer(minLength: 8)
                Toggle(L("toolWindow.bar.onlyEnabled"), isOn: $filter.onlyEnabled).toggleStyle(.checkbox)
                Toggle(isOn: $showsFilter) { Label(L("toolWindow.bar.filter"), systemImage: "line.3.horizontal.decrease.circle") }
                    .toggleStyle(.button).controlSize(.small).accessibilityLabel(L("toolWindow.bar.filter"))
                if showsMore { Menu { more } label: { Text(L("toolWindow.bar.more")) }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel(L("toolWindow.bar.more")) }
            }
        }
        .fixedSize(horizontal: false, vertical: true).layoutPriority(1)
        .onChange(of: showsFilter) { _, shown in if shown { filterFocused = true } else { filter.query = "" } }
    }
}

struct BreakpointFieldRow: View {
    let title: String
    @Binding var text: String
    var monospaced = false, isEditable = true
    var body: some View {
        LabeledContent {
            TextField(title, text: $text).labelsHidden().textFieldStyle(.roundedBorder)
                .font(monospaced ? .body.monospaced() : .body).disabled(!isEditable).accessibilityLabel(title)
        } label: { Text(title).accessibilityHidden(true) }
    }
}
struct BreakpointHeaderEditRow: View {
    @Binding var row: HeaderFieldRow
    let remove: () -> Void
    var body: some View {
        keyValueRow(nameLabel: L("breakpoints.editor.headerName"), valueLabel: L("breakpoints.editor.headerValue"),
                    removeLabel: L("breakpoints.editor.removeHeader"), name: $row.name, value: $row.value,
                    nameMaxWidth: 200, rounded: true, accessible: true, remove: remove)
    }
}

struct BreakpointInspector: View {
    let queue: BreakpointQueueModel
    @Bindable var editor: BreakpointEditorModel
    let flowList: FlowListModel
    let rules: RulesEditorModel
    var body: some View {
        let isReq = editor.ticket.direction == .request, isActive = queue.selectedID == editor.id
        VStack(spacing: 0) {
            if let notice = queue.notice {
                appBanner(symbol: "exclamationmark.circle.fill", tint: Palette.pendingColor) {
                    Text(L(notice.localizationKey)).frame(maxWidth: .infinity, alignment: .leading)
                    Button(L("breakpoints.notice.dismiss")) { queue.dismissNotice() }
                }
            }
            HStack(spacing: 10) {
                Image(systemName: "pause.circle.fill").foregroundStyle(Palette.pendingColor).accessibilityHidden(true)
                Text(L(isReq ? "breakpoints.inspector.paused.request" : "breakpoints.inspector.paused.response")).fontWeight(.semibold)
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    let secs = BreakpointCountdown.remainingSeconds(until: editor.ticket.deadline, now: ctx.date)
                    Text(Lf("breakpoints.list.remaining", secs)).monospacedDigit().font(.callout)
                        .foregroundStyle(BreakpointCountdown.isWarning(remainingSeconds: secs) ? Palette.failureColor : Palette.neutralColor)
                }
                Spacer()
                if queue.isPerforming { ProgressView().controlSize(.small) }
                if editor.canCollectBody { Button(L("breakpoints.action.collectBody")) { Task { await queue.collectBodySelected() } }.disabled(queue.isPerforming || !isActive) }
                Button(L("breakpoints.action.abort"), role: .destructive) { Task { await queue.cancelSelected() } }.disabled(queue.isPerforming || !isActive)
                Button(L("breakpoints.action.continue")) { Task { await queue.continueSelected() } }
                    .keyboardShortcut(.return, modifiers: .command).disabled(queue.isPerforming || editor.isImportingFile || !isActive)
            }.padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            Form {
                Section(L(isReq ? "breakpoints.list.request" : "breakpoints.list.response")) {
                    if isReq {
                        fieldRow("breakpoints.editor.method", $editor.method, .method, editable: editor.canEditTarget)
                        fieldRow("breakpoints.editor.url", $editor.url, .url, mono: true, editable: editor.canEditTarget)
                        if editor.ticket.isLocalRoute { helpCaption(L("breakpoints.editor.localRoute")) }
                    } else {
                        if let url = editor.ticket.requestTarget.map(BreakpointURL.display) ?? editor.ticket.flowID.flatMap({ flowList.collection.flow(id: $0)?.url }) {
                            LabeledContent(L("breakpoints.editor.url")) { Text(verbatim: url).textSelection(.enabled).lineLimit(1).truncationMode(.middle) }
                        }
                        fieldRow("breakpoints.editor.status", $editor.status, .status)
                        fieldRow("breakpoints.editor.reason", $editor.reason, .reason)
                    }
                    if editor.ticket.flowID == nil { helpCaption(L("breakpoints.editor.unrecorded")) }
                    helpCaption(matchedRules)
                }
                Section(L("breakpoints.editor.headers")) {
                    ForEach($editor.headers) { $row in
                        let id = row.id
                        BreakpointHeaderEditRow(row: $row) { editor.headers.removeAll { $0.id == id } }
                        issue(.header(id))
                    }
                    Button(L("breakpoints.editor.addHeader"), systemImage: "plus") { editor.headers.append(HeaderFieldRow(name: "", value: "")) }
                    issue(.headers)
                }
                Section(L("breakpoints.editor.body")) { bodySection }
            }.formStyle(.grouped).disabled(queue.isPerforming)
            Divider()
            HStack(spacing: 10) {
                issue(.message)
                Spacer()
                if queue.isPerforming { ProgressView().controlSize(.small) }
                Button(L("breakpoints.action.revert")) { editor.revert() }.disabled(!editor.isDirty || queue.isPerforming)
            }.padding(.horizontal, 16).padding(.vertical, 10)
        }
    }
    @ViewBuilder private var bodySection: some View {
        if editor.isEncoded {
            choicePicker(L("breakpoints.body.boundary"), selection: $editor.boundary, options: HTTPBoundarySelection.allCases.map { ($0, L($0.localizationKey)) }).pickerStyle(.segmented)
            if editor.canEditBody { helpCaption(L("breakpoints.body.decodedNotice")) }
        }
        let content = editor.displayedBody
        switch content {
        case .text where editor.canEditBody: TextEditor(text: $editor.bodyText).font(.body.monospaced()).frame(minHeight: 160)
        case .readOnlyText(let truncated): RawTextView(text: editor.bodyText, isTruncated: truncated).frame(minHeight: 160)
        case .hex(let data, _): HexView(data: data, style: ViewerStyle()).frame(minHeight: 160)
        default: EmptyView()
        }
        if editor.replacementFile == nil, let message = bodyMessage(for: content) { helpCaption(message) }
        if editor.hasHiddenDecodedEdit { helpCaption(L("breakpoints.body.hiddenDecodedEdit")) }
        if let file = editor.replacementFile { helpCaption(Lf("breakpoints.body.replacementFile", file.fileName, Formatting.size(Int(clamping: file.size)))) }
        if editor.isImportingFile {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                helpCaption(L("breakpoints.body.importing"))
            }
        }
        if editor.canReplaceBodyFromFile {
            Button(L("breakpoints.action.replaceFromFile")) { Task { if let url = await AppPanel.openAsync() { await editor.replaceBody(from: url) } } }
                .disabled(queue.isPerforming || editor.isImportingFile)
        }
        issue(.body)
    }
    @ViewBuilder private func fieldRow(_ key: String, _ text: Binding<String>, _ field: BreakpointEditorField, mono: Bool = false, editable: Bool = true) -> some View {
        BreakpointFieldRow(title: L(key), text: text, monospaced: mono, isEditable: editable)
        issue(field)
    }
    @ViewBuilder private func issue(_ field: BreakpointEditorField) -> some View {
        if let err = editor.fieldErrors[field] { helpCaption(L(err.localizationKey), tint: Palette.failureColor) }
    }
    private var matchedRules: String {
        let names = editor.ticket.matchedRuleIDs.compactMap { id in rules.rules.first { $0.id == id }.map { RulePresentation.displayName($0.name) } }
        return names.isEmpty ? Lf("breakpoints.editor.matchedRuleCount", editor.ticket.matchedRuleCount) : Lf("breakpoints.editor.matchedRules", names.joined(separator: L("breakpoints.editor.nameSeparator")))
    }
    private func bodyMessage(for content: BreakpointBodyContent) -> String? {
        guard let key = content.messageKey else { return nil }
        let lim = editor.limits
        return switch content {
        case .tooLargeToCollect: Lf(key, Formatting.size(lim.breakpointBodyBytes))
        case .readOnlyText: Lf(key, Formatting.size(Int(clamping: editor.ticket.bodyLength ?? 0)), Formatting.size(lim.editorBodyBytes))
        case .budgetExhausted: Lf(key, Formatting.size(lim.editorMemoryBytes))
        default: L(key)
        }
    }
}

struct ComposePage: View {
    private struct TabRef: Hashable, Identifiable { let id: UUID }
    let appModel: AppModel
    let flowList: FlowListModel
    @State private var closeText = ""
    var body: some View {
        let ws = appModel.composeWorkspace
        let closeMsg = ws.pendingClose.flatMap { id in ws.tabs.first { $0.id == id }?.closeAssessment.messageText }
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Text(L("compose.page.drafts")).font(.system(size: 12, weight: .semibold)).foregroundStyle(ShellStyle.color(.textSecondary)).padding(.horizontal, 10).frame(height: 30)
                if ws.parked.isEmpty { helpCaption(L("compose.page.drafts.empty"), tint: ShellStyle.color(.textSecondary)).padding(.horizontal, 10).padding(.vertical, 4) }
                else {
                    vScroll(spacing: 0) {
                        ForEach(ws.parked) { entry in
                            let title = ComposeWorkspaceModel.title(of: entry.model)
                            HStack(spacing: 4) {
                                Button { ws.reopen(entry.id) } label: {
                                    Text(title).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading).frame(height: ShellStyle.rowHeight).contentShape(Rectangle())
                                }.buttonStyle(.plain).accessibilityLabel(title)
                                Button { Task { await ws.discardParked(entry.id) } } label: {
                                    Image(systemName: "trash").imageScale(.small).frame(width: ShellStyle.iconButtonSide, height: ShellStyle.iconButtonSide).contentShape(Rectangle())
                                }.buttonStyle(.plain).foregroundStyle(ShellStyle.color(.textSecondary)).labeled(L("compose.page.deleteDraft"))
                            }.font(.system(size: 12)).padding(.leading, 10).padding(.trailing, 4)
                        }
                    }
                }
                Spacer(minLength: 0)
            }.frame(width: ShellStyle.sourceBarWidth + 30).background(ShellStyle.color(.sidebar))
            Divider()
            VStack(spacing: 0) {
                let addBtn = Button { ws.newBlankTab() } label: { Image(systemName: "plus").frame(width: 30, height: 30).contentShape(Rectangle()) }
                    .buttonStyle(.plain).foregroundStyle(ShellStyle.color(.textSecondary)).labeled(L("compose.page.newTab"))
                ShellTabStrip(
                    tabs: ws.tabs.map { TabRef(id: $0.id) }, selection: bind({ TabRef(id: ws.selectedID ?? UUID()) }, { ws.selectedID = $0.id }),
                    title: { ref in ws.tabs.first { $0.id == ref.id }.map { ComposeWorkspaceModel.title(of: $0) } ?? "" }, icon: { _ in nil },
                    accessory: { ref in
                        AnyView(Button { Task { await ws.requestClose(ref.id) } } label: {
                            Image(systemName: "xmark").imageScale(.small).frame(width: 18, height: 18).contentShape(Rectangle())
                        }.buttonStyle(.plain).labeled(L("compose.page.closeTab")))
                    },
                    maxTitleWidth: 220, afterTabs: AnyView(addBtn))
                if let model = ws.selected { ComposeContent(model: model, appModel: appModel, flowList: flowList).id(model.id) }
                else {
                    VStack(spacing: 12) {
                        Image(systemName: "paperplane").font(.system(size: 28)).foregroundStyle(ShellStyle.color(.textSecondary)).accessibilityHidden(true)
                        Text(L("compose.page.empty")).foregroundStyle(ShellStyle.color(.textSecondary))
                        Button(L("compose.page.newTab")) { ws.newBlankTab() }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.background(ShellStyle.color(.content))
        }
        .frame(minWidth: 820).onDisappear { ws.cancelPendingClose() }
        .onChange(of: closeMsg, initial: true) { _, text in if let text { closeText = text } }
        .alert(ComposeCloseAssessment.titleText, isPresented: bindPresent({ ws.pendingClose != nil })) {
            Button(L("compose.close.saveDraft")) { Task { await ws.resolveClose(.saveDraft) } }
            Button(L("compose.close.discard"), role: .destructive) { Task { await ws.resolveClose(.discard) } }
            Button(L("common.cancel"), role: .cancel) { Task { await ws.resolveClose(.cancel) } }
        } message: { Text(closeText) }
    }
}

private struct ComposeContent: View {
    private enum Tab: Int { case query, headers, body, options }
    private static let methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]
    @Bindable var model: ComposeViewModel
    let appModel: AppModel
    let flowList: FlowListModel
    @Environment(\.openWindow) private var openWindow
    @State private var tab = Tab.query
    @State private var respHeaders = false
    @State private var isChoosingFile = false

    var body: some View {
        VSplitView {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    HStack(spacing: 0) {
                        TextField(L("compose.method"), text: $model.draft.method).labelsHidden().font(.body.monospaced()).frame(width: 92)
                        Menu { ForEach(Self.methods, id: \.self) { m in Button(m) { model.draft.method = m } } } label: { Image(systemName: "chevron.down") }
                            .menuStyle(.borderlessButton).fixedSize().labeled(L("compose.method.menu"))
                    }
                    TextField(L("compose.url"), text: bind({ model.draft.url }, { model.setURL($0) }), prompt: Text(L("compose.url.placeholder"))).labelsHidden().font(.body.monospaced())
                    if model.isSending {
                        ProgressView().controlSize(.small)
                        Button(L("compose.cancel"), role: .cancel) { model.cancel() }.keyboardShortcut(.cancelAction)
                    } else {
                        Button(L("compose.send")) { Task { await model.send() } }.keyboardShortcut(.return, modifiers: .command).buttonStyle(.borderedProminent).disabled(!model.isSendEnabled)
                    }
                }.padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 6)
                if let notice = model.notice { statusLabel(notice, symbol: "info.circle.fill", tint: Palette.pendingColor).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.bottom, 4) }
                issueList(model.shownIssues)
                segmentedPicker(L("compose.sections.accessibility"), selection: $tab, options: [
                    (.query, L("compose.tab.query")), (.headers, L("compose.tab.headers")), (.body, L("compose.tab.body")), (.options, L("compose.tab.options")),
                ]).padding(.horizontal, 12).padding(.vertical, 8)
                Divider()
                Group {
                    switch tab {
                    case .query: queryEditor
                    case .headers: headerEditor
                    case .body: bodyEditor
                    case .options:
                        Form {
                            Section {
                                Toggle(L("compose.options.applyRules"), isOn: $model.draft.policy.applyRules)
                                helpCaption(L("compose.options.applyRules.help"))
                            }
                            Section {
                                TextField(L("compose.options.timeout"), value: $model.draft.policy.timeoutSeconds, format: .number).frame(maxWidth: 260)
                                helpCaption(L("compose.options.timeout.help"))
                                choicePicker(L("compose.options.httpVersion"), selection: $model.draft.policy.http1Only,
                                             options: [(false, L("compose.options.httpVersion.automatic")), (true, L("compose.options.httpVersion.http1"))])
                            }
                            Section { helpCaption(L("compose.options.notice")) }
                        }.formStyle(.grouped)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }.frame(minHeight: 260)
            responsePane.frame(minHeight: 200)
        }
    }
    @ViewBuilder private func issueList(_ issues: [ComposeDraftIssue]) -> some View {
        if !issues.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(issues.enumerated()), id: \.offset) { _, i in
                    statusLabel(i.localizedDescription, symbol: i.severity == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill",
                                tint: i.severity == .error ? Palette.failureColor : Palette.pendingColor, font: .caption)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.bottom, 4)
        }
    }
    private func listForm<C: View>(isEmpty: Bool, emptyKey: String, addKey: String, footerKey: String, add: @escaping () -> Void, @ViewBuilder rows: () -> C) -> some View {
        Form {
            Section {
                if isEmpty { helpCaption(L(emptyKey)) }
                rows()
                Button(L(addKey), systemImage: "plus", action: add)
            } footer: { helpCaption(L(footerKey)) }
        }.formStyle(.grouped)
    }
    private var queryEditor: some View {
        listForm(isEmpty: model.draft.query.rows.isEmpty, emptyKey: "compose.query.empty", addKey: "compose.query.add", footerKey: "compose.query.help",
                 add: { model.draft.appendQueryRow(name: "", value: "") }) {
            ForEach(model.draft.query.rows) { row in
                keyValueRow(
                    nameLabel: L("compose.query.name"), valueLabel: L("compose.query.value"), removeLabel: L("compose.query.remove"),
                    name: bind({ model.draft.query.rows.first { $0.id == row.id }?.name ?? "" },
                               { if $0 != model.draft.query.rows.first(where: { $0.id == row.id })?.name { model.draft.setQueryName(row.id, $0) } }),
                    value: bind({ model.draft.query.rows.first { $0.id == row.id }?.value ?? "" }, {
                        let cur = model.draft.query.rows.first { $0.id == row.id }?.value, val: String? = cur == nil && $0.isEmpty ? nil : $0
                        if val != cur { model.draft.setQueryValue(row.id, val) }
                    }),
                    valuePrompt: row.value == nil ? L("compose.query.noEquals") : nil
                ) { model.draft.removeQueryRow(row.id) }.font(.body.monospaced())
            }
        }
    }
    private var headerEditor: some View {
        let issues = model.issues
        return listForm(isEmpty: model.draft.headers.isEmpty, emptyKey: "compose.headers.empty", addKey: "compose.headers.add", footerKey: "compose.headers.framingHelp",
                        add: { model.draft.headers.append(HeaderFieldRow(name: "", value: "")) }) {
            ForEach($model.draft.headers) { $row in
                keyValueRow(nameLabel: L("compose.headers.name"), valueLabel: L("compose.headers.value"), removeLabel: L("compose.headers.remove"),
                            name: $row.name, value: $row.value) { model.draft.headers.removeAll { $0.id == row.id } }.font(.body.monospaced())
                issueList(issues.filter { $0.field == .header(row.id) })
            }
        }
    }
    private var bodyEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(L("compose.body.mode"), selection: bind({ model.draft.body.mode }, { mode in
                guard let mode else { return }
                if mode == .file { if model.draft.body.mode != .file { isChoosingFile = true } } else { model.draft.switchBody(to: mode) }
            })) {
                ForEach(ComposeBodyMode.allCases) { mode in
                    Text(L(mode.localizationKey)).tag(Optional(mode)).selectionDisabled(mode != .file && !model.draft.canSwitchBody(to: mode))
                }
            }.pickerStyle(.segmented).fixedSize()
            if let reason = model.draft.body.omissionReason { statusLabel(Lf("compose.body.omitted", reason), symbol: "exclamationmark.triangle.fill", tint: Palette.pendingColor) }
            if let error = model.fileError { statusLabel(error, symbol: "xmark.octagon.fill", tint: Palette.failureColor) }
            switch model.draft.body {
            case .text, .hex:
                let isHex = if case .hex = model.draft.body { true } else { false }
                TextEditor(text: bind({ switch model.draft.body { case .text(let s), .hex(let s): s default: "" } },
                                      { model.draft.body = isHex ? .hex($0) : .text($0) })).font(.body.monospaced())
                if isHex {
                    helpCaption(L("compose.body.hexHelp"))
                    if !model.draft.canSwitchBody(to: .text) { helpCaption(L("compose.body.textUnavailable")) }
                }
            case .file(let file):
                HStack(spacing: 8) {
                    Image(systemName: "doc")
                    Text(file.summary).font(.body.monospaced()).textSelection(.enabled)
                    Spacer()
                    if model.isImportingFile { ProgressView().controlSize(.small) }
                    Button(L("compose.body.file.replace")) { isChoosingFile = true }.disabled(model.isImportingFile)
                    Button(L("compose.body.file.remove"), role: .destructive) { Task { await model.removeFile() } }
                }
                helpCaption(L("compose.body.file.hint"))
                Spacer()
            case .pending:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(model.importProgressText ?? "").font(.body.monospaced())
                    Spacer()
                    Button(L("compose.body.importCancel")) { model.cancelImport() }
                }
                Spacer()
            case .none, .omitted:
                Button(L("compose.body.file.choose")) { isChoosingFile = true }.disabled(model.isImportingFile)
                helpCaption(L("compose.body.file.hint"))
                Spacer()
            }
        }
        .padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .fileImporter(isPresented: $isChoosingFile, allowedContentTypes: [.data], allowsMultipleSelection: false) { res in
            if case .success(let urls) = res, let url = urls.first { Task { await model.attachFile(url) } }
        }
    }
    private var responsePane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(L("compose.response.title")).font(.headline)
                if model.isSending {
                    ProgressView().controlSize(.small)
                    Text(L("compose.state.sending")).foregroundStyle(.secondary)
                }
                Spacer()
                if let flowID = model.result?.flowID {
                    if flowList.shownFlow(id: flowID) != nil {
                        Button(L("compose.flowLink")) {
                            (appModel.shell.page, flowList.autoSelectsLatest) = (.traffic, false)
                            if !flowList.visible.contains(where: { $0.id == flowID }) { flowList.filter = FlowFilter() }
                            flowList.selectedID = flowID
                            MainWindowLocator.bringToFront(openWindow: openWindow)
                        }.buttonStyle(.link)
                    } else { Text(L("compose.flowLink.cleared")).foregroundStyle(.secondary) }
                }
            }.padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            if let result = model.result {
                VStack(alignment: .leading, spacing: 6) {
                    if let r = result.response {
                        let secs = result.elapsed.map { Double($0.components.seconds) + Double($0.components.attoseconds) / 1e18 }
                        HStack(spacing: 10) {
                            Text(verbatim: "\(r.status) \(r.reason)").font(.body.monospaced().weight(.semibold)).foregroundStyle(r.status < 400 ? Palette.successColor : Palette.failureColor)
                            Text(Lf("compose.response.summary", Formatting.duration(secs), Formatting.size(Int(clamping: r.bodyBytes)))).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                    if let msg = result.partialNotice { statusLabel(msg, symbol: "exclamationmark.triangle.fill", tint: Palette.pendingColor) }
                    if let msg = result.failureMessage { statusLabel(msg, symbol: "xmark.octagon.fill", tint: Palette.failureColor) }
                    if let msg = result.deliveryNotice { statusLabel(msg, symbol: "questionmark.circle.fill", tint: Palette.pendingColor) }
                }.padding(.horizontal, 12).padding(.vertical, 8)
                if let r = result.response {
                    segmentedPicker(L("compose.response.title"), selection: $respHeaders, options: [(true, L("compose.response.headers")), (false, L("compose.response.body"))])
                        .fixedSize().padding(.horizontal, 12).padding(.bottom, 6)
                    Divider()
                    let style = appModel.settings.preferences.viewerStyle
                    if respHeaders { NameValueTable(rows: (r.headers + r.trailers).map { NameValue(name: $0.name, value: $0.value) }, style: style) }
                    else {
                        VStack(alignment: .leading, spacing: 0) {
                            if r.truncated {
                                Text(Lf("compose.response.truncated", Formatting.size(r.body.count), Formatting.size(Int(clamping: r.bodyBytes))))
                                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.vertical, 4)
                            }
                            BodyView(data: r.body, contentType: r.headers.value(for: "Content-Type"), contentEncoding: r.headers.value(for: "Content-Encoding"),
                                     isCaptureTruncated: r.truncated || result.isPartial, style: style).equatable().id(result.id)
                        }
                    }
                }
            } else { Text(L("compose.response.placeholder")).placeholderText() }
        }.background(Color(nsColor: .textBackgroundColor))
    }
}

struct RepeatSheet: View {
    @Bindable var model: RepeatRunModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        let isReady = model.phase == .ready
        sheetBox(L("repeat.sheet.title"), font: .title2.bold(), width: 520, padding: 24, spacing: 14) {
            Text("\(model.draft.method) \(model.draft.url)").font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                fieldRows("repeat.sheet.count", .count, value: \.count)
                fieldRows("repeat.sheet.concurrency", .concurrency, value: \.concurrency)
                fieldRows("repeat.sheet.interval", .interval, value: \.intervalMilliseconds, step: 100)
                GridRow {
                    Color.clear.frame(width: 0, height: 0)
                    Toggle(L("repeat.sheet.applyRules"), isOn: bind({ model.options.applyRules }, { model.options.applyRules = $0 }))
                }
            }.disabled(!isReady)
            if model.requiresConfirmation { Toggle(Lf("repeat.safety.confirm", model.options.count), isOn: $model.confirmedUnsafe).disabled(!isReady) }
            if !isReady {
                let p = model.progress
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: Double(p.finished), total: Double(max(p.total, 1)))
                    Text(Lf("repeat.sheet.progress", p.started, p.total, p.succeeded, p.failed, p.cancelled)).font(.callout.monospacedDigit())
                }
            }
            if !model.failures.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(Lf("repeat.sheet.failures", RepeatRunModel.failureLimit)).font(.headline)
                    vScroll(spacing: 3) {
                        ForEach(Array(model.failures.enumerated()), id: \.offset) { _, f in
                            helpCaption(f.index > 0 ? Lf("repeat.sheet.failureRow", f.index, f.message, f.code) : Lf("repeat.sheet.failureRunRow", f.message, f.code), tint: Palette.failureColor).textSelection(.enabled)
                        }
                    }.frame(maxHeight: 120)
                }
            }
            helpCaption(L("repeat.sheet.resultsHint"))
        } actions: {
            Button(L("repeat.sheet.close")) { dismiss() }.keyboardShortcut(.cancelAction)
            Button(L("repeat.sheet.cancel")) { model.cancel() }.disabled(model.phase != .running)
            Button(L("repeat.sheet.start")) { Task { await model.start() } }.keyboardShortcut(.defaultAction).disabled(!model.canStart)
        }.onDisappear { model.cancel() }
    }
    @ViewBuilder private func fieldRows(_ key: String, _ field: RepeatField, value: KeyPath<RepeatOptions, Int>, step: Int = 1) -> some View {
        GridRow {
            Text(L(key))
            HStack(spacing: 6) {
                TextField(L(key), text: bind({ model.text(of: field) }, { model.setText($0, of: field) })).textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 80).labelsHidden()
                Stepper(L(key), value: bind({ min(max(model.options[keyPath: value], field.range.lowerBound), field.range.upperBound) },
                                            { model.setText(String($0), of: field) }), in: field.range, step: step).labelsHidden()
            }
        }
        if let msg = model.message(of: field) {
            GridRow {
                Color.clear.frame(width: 0, height: 0)
                helpCaption(msg, tint: Palette.failureColor)
            }
        }
    }
}

private enum GlobalChoice: Hashable {
    case none, preset(NetworkPreset), custom
    init(_ selection: NetworkSelection?) {
        switch selection { case nil: self = .none case .preset(let p): self = .preset(p) case .custom: self = .custom }
    }
}
private func parseTrafficPort(_ text: String, list: TrafficPolicyError.List) -> Result<Int?, TrafficPolicyError> {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.isEmpty { return .success(nil) }
    return Int(t).map(Result.success) ?? .failure(TrafficPolicyError(list: list, index: nil, code: .invalidPort))
}
private func trafficPort(_ port: Int?) -> String { port.map(String.init) ?? L("traffic.field.any") }
private func methodWarning(_ text: String) -> String? {
    let m = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return m.contains(where: \.isLowercase) ? RuleDraftWarning.methodCase(m).message() : nil
}
private func colWidth(_ min: CGFloat, _ key: String) -> CGFloat { TableHeaderMetrics.columnWidth(minimum: min, title: L(key)) }
@MainActor private func entryToggle(_ isOn: Binding<Bool>) -> some View { Toggle(L("traffic.field.enabled"), isOn: isOn).labelsHidden().toggleStyle(.checkbox) }
@MainActor private func trafficToolList<Item: Identifiable, Top: View, TableBody: View, Bottom: View>(
    enableTitle: String, isEnabled: Binding<Bool>, hint: String, order: String, emptyMessage: String,
    entries: [Item], visible: [Item], itemEnabled: (Item) -> Bool,
    selection: Binding<Set<Item.ID>>, filter: Binding<ToolListFilter>, confirmsClear: Binding<Bool>,
    focusNew: @escaping @MainActor () -> Void, removeIDs: @escaping @MainActor (Set<Item.ID>) -> Void,
    setEnabled: @escaping @MainActor (Set<Item.ID>, Bool) -> Void, clearAll: @escaping @MainActor () -> Void,
    @ViewBuilder top: () -> Top, @ViewBuilder table: () -> TableBody, @ViewBuilder addBar: () -> Bottom
) -> some View where Item.ID == UUID {
    let chosen = selection.wrappedValue.intersection(visible.map(\.id)), hasChosen = !chosen.isEmpty
    let toggleTarget = ToolSelectionToggle.targetEnabled(for: entries.filter { chosen.contains($0.id) }.map(itemEnabled))
    let remove: @MainActor () -> Void = {
        removeIDs(chosen)
        selection.wrappedValue = []
    }
    let toggle: @MainActor () -> Void = { if let toggleTarget { setEnabled(chosen, toggleTarget) } }
    var actions = ToolTableActions(new: focusNew)
    if hasChosen { (actions.delete, actions.toggleEnabled) = (remove, toggle) }
    return ToolWindowSkeleton(
        enableTitle: enableTitle, isEnabled: isEnabled, description: hint, order: order, legend: [.new, .delete, .toggleEnabled], actions: actions,
        top: top,
        content: {
            table().alternatingRowBackgrounds(.enabled).onDeleteCommand { if hasChosen { remove() } }
                .overlay {
                    if entries.isEmpty { toolEmptyState(emptyMessage) }
                    else if visible.isEmpty { toolEmptyState(L("toolWindow.noMatches"), hint: false) }
                }
        },
        bottom: {
            ToolWindowBottomBar(removeLabel: L("traffic.action.remove"), canRemove: hasChosen, remove: remove, helpParagraphs: [hint, order], filter: filter,
                                add: { ToolBarAddButton(label: L("traffic.action.add"), action: focusNew) },
                                more: { Button(L("toolWindow.bar.clearAll"), role: .destructive) { confirmsClear.wrappedValue = true }.disabled(entries.isEmpty) })
                .clearListConfirmation(isPresented: confirmsClear) {
                    clearAll()
                    selection.wrappedValue = []
                }
            addBar()
        })
}

private struct TrafficFilterListTab: View {
    private struct UIState {
        var selection: Set<UUID> = []
        var host = "", port = "", method = "", pathPrefix = ""
        var syntax = PatternSyntax.literal
        var error: String?
        var filter = ToolListFilter()
        var confirmsClear = false
    }
    let model: TrafficToolsModel
    let health: PatternHealthMonitor
    let list: TrafficPolicyError.List
    @State private var ui = UIState()
    @FocusState private var hostFocused: Bool
    private var isAllow: Bool { list == .allow }

    var body: some View {
        let entries = isAllow ? model.policy.allowEntries : model.policy.blockEntries
        let visible = entries.filter { e in ui.filter.includes(enabled: e.enabled, fields: [TrafficPresentation.hostTitle(of: e.matcher), trafficPort(e.matcher.port), e.matcher.method ?? "", TrafficPresentation.pathTitle(of: e.matcher.path)]) }
        trafficToolList(
            enableTitle: L(isAllow ? "traffic.allow.title" : "traffic.block.title"),
            isEnabled: bind({ isAllow ? model.policy.allowEnabled : model.policy.blockEnabled }, { if isAllow { model.setAllowEnabled($0) } else { model.setBlockEnabled($0) } }),
            hint: L(isAllow ? "traffic.allow.hint" : "traffic.block.hint"), order: L(isAllow ? "traffic.allow.order" : "traffic.block.order"),
            emptyMessage: L(isAllow ? "traffic.allow.empty" : "traffic.block.empty"),
            entries: entries, visible: visible, itemEnabled: \.enabled, selection: $ui.selection, filter: $ui.filter, confirmsClear: $ui.confirmsClear,
            focusNew: { hostFocused = true }, removeIDs: { model.removeEntries($0) }, setEnabled: { model.setEntriesEnabled($0, enabled: $1) }, clearAll: { model.clearEntries(in: list) },
            top: {
                if isAllow {
                    if model.allowListIsInertHint { helpCaption(L("traffic.allow.inertHint"), font: .callout, tint: Palette.pendingColor).frame(maxWidth: .infinity, alignment: .leading) }
                } else {
                    choicePicker(L("traffic.block.mode"), selection: bind({ model.policy.blockMode }, { model.setBlockMode($0) }),
                                 options: [(.show, L("traffic.block.modeShow")), (.hide, L("traffic.block.modeHide"))]).pickerStyle(.radioGroup).horizontalRadioGroupLayout()
                }
            },
            table: {
                Group {
                    if isAllow { Table(visible, selection: $ui.selection) { baseColumns } }
                    else {
                        Table(visible, selection: $ui.selection) {
                            baseColumns
                            TableColumn(L("traffic.field.method")) { e in
                                let w = e.matcher.method.flatMap(methodWarning)
                                Text(e.matcher.method ?? L("traffic.field.any")).foregroundStyle(w == nil ? Color.primary : Palette.pendingColor).help(w ?? "")
                            }.width(colWidth(80, "traffic.field.method"))
                            TableColumn(L("traffic.field.pathPrefix")) { Text(TrafficPresentation.pathTitle(of: $0.matcher.path)).font(.body.monospaced()) }
                        }
                    }
                }
            },
            addBar: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    TextField(L("traffic.field.host"), text: $ui.host, prompt: Text(ui.syntax.hint() ?? L("traffic.field.hostPrompt"))).focused($hostFocused).onSubmit(addEntry)
                    choicePicker(L("traffic.field.syntax"), selection: $ui.syntax, options: PatternSyntax.allCases.map { ($0, $0.title()) }).pickerStyle(.menu).fixedSize().help(L("traffic.field.syntax"))
                    TextField(L("traffic.field.port"), text: $ui.port, prompt: Text(L("traffic.field.any"))).frame(width: isAllow ? 90 : 70).onSubmit(addEntry)
                    if !isAllow {
                        TextField(L("traffic.field.method"), text: $ui.method, prompt: Text(L("traffic.field.any"))).frame(width: 90).onSubmit(addEntry)
                        TextField(L("traffic.field.pathPrefix"), text: $ui.pathPrefix, prompt: Text(verbatim: "/api")).onSubmit(addEntry)
                    }
                    Button(L("traffic.action.add"), action: addEntry)
                }
                if !isAllow, let warn = methodWarning(ui.method) { statusLabel(warn, symbol: "exclamationmark.triangle", tint: Palette.pendingColor, font: .caption) }
                if let error = ui.error { statusLabel(error, symbol: "exclamationmark.triangle.fill", tint: Palette.failureColor, font: .caption) }
                if !isAllow { helpCaption(L("traffic.block.pathHint"), font: .callout).frame(maxWidth: .infinity, alignment: .leading) }
            })
    }
    @TableColumnBuilder<TrafficFilterEntry, Never> private var baseColumns: some TableColumnContent<TrafficFilterEntry, Never> {
        TableColumn(L("traffic.field.enabled")) { e in entryToggle(bind({ e.enabled }, { model.setEntryEnabled(e.id, enabled: $0) })) }.width(colWidth(52, "traffic.field.enabled"))
        TableColumn(L("traffic.field.host")) { entry in
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(TrafficPresentation.hostTitle(of: entry.matcher)).font(.body.monospaced())
                    iconMenu("chevron.up.chevron.down", label: L("traffic.field.syntax")) {
                        ForEach(PatternSyntax.allCases, id: \.self) { s in
                            Button { ui.error = model.setEntrySyntax(entry.id, list: list, to: s).map(TrafficPresentation.message) } label: {
                                if s == entry.matcher.hostSyntax { Label(s.title(), systemImage: "checkmark") } else { Text(s.title()) }
                            }
                        }
                    }.accessibilityValue(entry.matcher.hostSyntax.title())
                }
                if entry.enabled && health.isDisabled(entry.matcher) {
                    Label(L("pattern.disabled.badge"), systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(Palette.pendingColor).help(L("pattern.disabled.help.entry"))
                }
            }
        }
        TableColumn(L("traffic.field.port")) { Text(trafficPort($0.matcher.port)) }.width(colWidth(isAllow ? 80 : 70, "traffic.field.port"))
    }
    private func addEntry() {
        let res = parseTrafficPort(ui.port, list: list).flatMap { p -> Result<Void, TrafficPolicyError> in
            isAllow ? model.addAllow(host: ui.host, port: p, syntax: ui.syntax).map { _ in () }
                : model.addBlock(host: ui.host, port: p, scheme: nil, method: ui.method, pathPrefix: ui.pathPrefix, syntax: ui.syntax).map { _ in () }
        }
        switch res {
        case .success: (ui.host, ui.port, ui.method, ui.pathPrefix, ui.error) = ("", "", "", "", nil)
        case .failure(let f): ui.error = TrafficPresentation.message(for: f)
        }
    }
}

private struct ConditionsTab: View {
    private struct UIState {
        var customDraft = NetworkProfileDraft(NetworkPreset.medium.profile)
        var selection: Set<UUID> = []
        var host = "", port = ""
        var preset: NetworkPreset = .threeG
        var error: String?
        var filter = ToolListFilter()
        var confirmsClear = false
    }
    let model: TrafficToolsModel
    @State private var ui = UIState()
    @FocusState private var hostFocused: Bool

    var body: some View {
        let cond = model.policy.conditions
        let visible = cond.hostRules.filter { r in ui.filter.includes(enabled: r.enabled, fields: [r.hostPattern, trafficPort(r.port), TrafficPresentation.label(of: r.selection)]) }
        trafficToolList(
            enableTitle: L("traffic.conditions.enable"), isEnabled: bind({ cond.enabled }, { model.setConditionsEnabled($0) }),
            hint: L("traffic.conditions.hint"), order: L("traffic.conditions.order"), emptyMessage: L("traffic.conditions.hostRulesEmpty"),
            entries: cond.hostRules, visible: visible, itemEnabled: \.enabled, selection: $ui.selection, filter: $ui.filter, confirmsClear: $ui.confirmsClear,
            focusNew: { hostFocused = true }, removeIDs: { model.removeHostConditions($0) }, setEnabled: { model.setHostConditions($0, enabled: $1) }, clearAll: { model.clearHostConditions() },
            top: {
                let choice = GlobalChoice(cond.global)
                Picker(L("traffic.conditions.global"), selection: bind({ choice }, { selectGlobal($0) })) {
                    Text(L("traffic.conditions.globalNone")).tag(GlobalChoice.none)
                    ForEach(NetworkPreset.allCases, id: \.self) { Text(TrafficPresentation.title(of: $0)).tag(GlobalChoice.preset($0)) }
                    Divider()
                    Text(L("traffic.conditions.custom")).tag(GlobalChoice.custom)
                }.frame(maxWidth: 420)
                if let g = cond.global { Text(TrafficPresentation.summary(of: g.profile)).font(.callout.monospacedDigit()).foregroundStyle(.secondary) }
                if choice == .custom {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        profileField("traffic.field.download", $ui.customDraft.downloadText, true)
                        profileField("traffic.field.upload", $ui.customDraft.uploadText, true)
                        profileField("traffic.field.latency", $ui.customDraft.latencyText, false)
                        profileField("traffic.field.loss", $ui.customDraft.lossText, false)
                        Button(L("traffic.action.apply"), action: applyCustom).disabled(ui.customDraft.profile.map { NetworkSelection.custom($0) == cond.global } ?? true)
                    }
                }
                Divider()
                Text(L("traffic.conditions.hostRules")).font(.headline)
            },
            table: {
                Table(visible, selection: $ui.selection) {
                    TableColumn(L("traffic.field.enabled")) { r in entryToggle(bind({ r.enabled }, { model.setHostCondition(r.id, enabled: $0) })) }.width(colWidth(52, "traffic.field.enabled"))
                    TableColumn(L("traffic.field.host")) { Text($0.hostPattern).font(.body.monospaced()) }
                    TableColumn(L("traffic.field.port")) { Text(trafficPort($0.port)) }.width(colWidth(70, "traffic.field.port"))
                    TableColumn(L("traffic.field.selection")) { Text(TrafficPresentation.label(of: $0.selection)).lineLimit(1) }
                }.frame(minHeight: 90)
            },
            addBar: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    TextField(L("traffic.field.host"), text: $ui.host, prompt: Text(L("traffic.field.hostPrompt"))).focused($hostFocused).onSubmit(addRule)
                    TextField(L("traffic.field.port"), text: $ui.port, prompt: Text(L("traffic.field.any"))).frame(width: 70).onSubmit(addRule)
                    choicePicker(L("traffic.field.selection"), selection: $ui.preset, options: NetworkPreset.allCases.map { ($0, TrafficPresentation.title(of: $0)) }).labelsHidden().fixedSize()
                    Button(L("traffic.action.add"), action: addRule)
                }
                if let error = ui.error { statusLabel(error, symbol: "exclamationmark.triangle.fill", tint: Palette.failureColor, font: .caption) }
            }).onAppear { if case .custom(let p) = cond.global { ui.customDraft = NetworkProfileDraft(p) } }
    }
    private func profileField(_ key: String, _ text: Binding<String>, _ unlimited: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(L(key)).font(.caption).foregroundStyle(.secondary)
            TextField(L(key), text: text, prompt: unlimited ? Text(L("traffic.conditions.unlimited")) : nil).labelsHidden().multilineTextAlignment(.trailing).frame(width: 100).onSubmit(applyCustom)
        }
    }
    private func selectGlobal(_ choice: GlobalChoice) {
        switch choice {
        case .none: model.setGlobalCondition(nil)
        case .preset(let p): model.setGlobalCondition(.preset(p))
        case .custom:
            if case .custom(let p) = model.policy.conditions.global { ui.customDraft = NetworkProfileDraft(p) }
            if let p = ui.customDraft.profile { model.setGlobalCondition(.custom(p)) }
        }
    }
    private func applyCustom() {
        guard let p = ui.customDraft.profile else { return }
        ui.customDraft = ui.customDraft.clamped
        model.setGlobalCondition(.custom(p))
    }
    private func addRule() {
        switch parseTrafficPort(ui.port, list: .hostRules).flatMap({ model.addHostCondition(host: ui.host, port: $0, selection: .preset(ui.preset)).map { _ in () } }) {
        case .success: (ui.host, ui.port, ui.error) = ("", "", nil)
        case .failure(let f): ui.error = TrafficPresentation.message(for: f)
        }
    }
}

private let settingsTitleWidth = SettingsMetrics.titleColumnWidth()
@MainActor private func settingsRow<C: View>(_ title: String, @ViewBuilder content: () -> C) -> some View {
    HStack(alignment: .top, spacing: 16) {
        Text(title.isEmpty ? " " : title).foregroundStyle(.secondary).frame(width: settingsTitleWidth, alignment: .trailing).padding(.top, 3)
        VStack(alignment: .leading, spacing: 6) { content() }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SettingsWindow: View {
    private static let sidebarWidth = SettingsMetrics.sidebarWidth()
    @Bindable var appModel: AppModel
    @State private var search = ""
    @State private var history: [SettingsPage] = [.general]
    @State private var historyIndex = 0
    @State private var isTraversing = false
    @State private var copiedTerminal = false

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                TextField(L("settingsWindow.searchSettings"), text: $search)
                    .textFieldStyle(.roundedBorder).padding([.horizontal, .top], 12).accessibilityLabel(L("settingsWindow.searchSettingsHelp"))
                List(selection: $appModel.settingsPage) {
                    Section(L("sidebarView.apps")) { pageRows([.general, .appearance, .privacy, .trafficControl, .https]) }
                    Section(L("settingsWindow.integration")) { pageRows([.tools, .mcp]) }
                    Section(L("settingsWindow.advanced")) { pageRows([.advanced]) }
                }.listStyle(.sidebar)
            }.frame(width: Self.sidebarWidth).background(.regularMaterial)
            Divider()
            content
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button { navigate(-1) } label: { Image(systemName: "chevron.left") }.disabled(historyIndex == 0).labeled(L("settingsWindow.back")).accessibilityIdentifier("settings.back")
                Button { navigate(1) } label: { Image(systemName: "chevron.right") }.disabled(historyIndex + 1 >= history.count).labeled(L("settingsWindow.forward")).accessibilityIdentifier("settings.forward")
            }
            ToolbarItem(placement: .principal) { Text(appModel.settingsPage.title).font(.headline) }
        }
        .frame(minWidth: 830, idealWidth: 980, minHeight: 660, idealHeight: 760)
        .onAppear { if history[historyIndex] != appModel.settingsPage { (history, historyIndex) = ([appModel.settingsPage], 0) } }
        .onChange(of: appModel.settingsPage) { _, page in
            if isTraversing {
                isTraversing = false
                return
            }
            guard history[historyIndex] != page else { return }
            history = Array(history.prefix(historyIndex + 1)) + [page]
            historyIndex = history.count - 1
        }
        .sheet(isPresented: $appModel.showsAdvancedProxySettings) { AdvancedProxySheet(appModel: appModel) }
    }
    @ViewBuilder private var content: some View {
        switch appModel.settingsPage {
        case .trafficControl:
            @Bindable var nav = appModel.trafficToolsNavigation
            VStack(spacing: 0) {
                segmentedPicker(L("traffic.window.title"), selection: $nav.tab, options: TrafficToolsTab.allCases.map { ($0, $0.title) }).padding(12)
                Divider()
                switch nav.tab {
                case .allow: TrafficFilterListTab(model: appModel.trafficTools, health: appModel.patternHealth, list: .allow)
                case .block: TrafficFilterListTab(model: appModel.trafficTools, health: appModel.patternHealth, list: .block)
                case .conditions: ConditionsTab(model: appModel.trafficTools)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        case .https:
            VStack(alignment: .leading, spacing: 0) {
                SSLProxyingListView(appModel: appModel)
                helpCaption(L("settings.https.undecryptedHint")).padding([.horizontal, .bottom], 20)
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        default:
            ScrollViewReader { reader in
                ScrollView {
                    Group {
                        switch appModel.settingsPage {
                        case .general: GeneralPane(appModel: appModel)
                        case .appearance: appearancePane
                        case .privacy:
                            settingsRow(L("privacyPane.dataCollectionLabel")) {
                                Text(L("privacyPane.noDataCollection")).font(.headline)
                                helpCaption(Lf("privacyPane.privacyExplanation", AppInfo.name), font: .body)
                                if let url = AppInfo.repositoryURL { Link(L("privacyPane.sourceCode"), destination: url) }
                            }
                        case .tools:
                            @Bindable var s = appModel.settings
                            settingsBox(L("messagePane.copy"), spacing: 14) {
                                settingsRow(L("toolsPane.copyFormatLabel")) { choicePicker(L("toolsPane.copyFormat"), selection: $s.preferences.copyFormat, options: [(.curl, "cURL")]).labelsHidden().frame(width: 110) }
                                Toggle(Lf("toolsPane.copyProxy", AppInfo.name), isOn: $s.preferences.copyAddsProxy)
                                Toggle(L("toolsPane.preserveHeaders"), isOn: $s.preferences.copyPreservesOriginalHeaders)
                                helpCaption(L("toolsPane.preserveHeadersHelp"))
                            }
                        case .mcp: MCPPane(settings: appModel.settings, mcp: appModel.mcp)
                        case .advanced: advancedPane
                        case .trafficControl, .https: EmptyView()
                        }
                    }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: appModel.certificateHighlightID) {
                    search = ""
                    withAnimation { reader.scrollTo("certificate", anchor: .center) }
                }
                .onAppear { if appModel.certificateHighlightID != nil { reader.scrollTo("certificate", anchor: .center) } }
            }
        }
    }
    private var appearancePane: some View {
        @Bindable var s = appModel.settings
        let themes: [(ThemeMode, String)] = [(.system, "appearancePane.systemTheme"), (.light, "appearancePane.lightTheme"), (.dark, "appearancePane.darkTheme")]
        return VStack(alignment: .leading, spacing: 18) {
            settingsBox(L("appearancePane.interface"), spacing: 12) {
                settingsRow(L("appearancePane.fontSizeLabel")) { choicePicker(L("appearancePane.fontSize"), selection: $s.preferences.fontSize, options: Preferences.fontSizeRange.map { ($0, String($0)) }).labelsHidden().frame(width: 90) }
                settingsRow("") {
                    Toggle(L("appearancePane.monospaced"), isOn: $s.preferences.monospaced)
                    helpCaption(L("appearancePane.fontHelp"))
                }
                settingsRow(L("appearancePane.bodyTabsLabel")) {
                    Toggle(L("appearancePane.wordWrap"), isOn: $s.preferences.wordWrap)
                    Toggle(L("appearancePane.showInvisibles"), isOn: $s.preferences.showInvisibles)
                }
                settingsRow(L("appearancePane.otherLabel")) {
                    Toggle(L("appearancePane.zebraRows"), isOn: $s.preferences.zebraRows)
                    Toggle(L("appearancePane.showResourceUsage"), isOn: $s.preferences.showResourceUsage)
                    helpCaption(L("appearancePane.resourceUsageHelp"))
                }
            }
            settingsBox(L("appearancePane.timeFormat"), spacing: 10) {
                Toggle(L("appearancePane.use24Hour"), isOn: $s.preferences.use24HourTime)
                Toggle(L("appearancePane.fullTime"), isOn: $s.preferences.fullTimeFormat)
                helpCaption(L("appearancePane.fullTimeHelp"))
            }
            GroupBox(L("appearancePane.theme")) {
                HStack(spacing: 12) {
                    ForEach(themes, id: \.0) { theme, key in
                        let active = s.preferences.theme == theme, name = L(key)
                        Button { s.preferences.theme = theme } label: {
                            VStack(spacing: 8) {
                                ZStack {
                                    HStack(spacing: 0) {
                                        Rectangle().fill(theme == .dark ? Color(nsColor: .darkGray) : Color(nsColor: .white))
                                        Rectangle().fill(theme == .light ? Color(nsColor: .white) : Color(nsColor: .darkGray))
                                    }
                                    HStack(spacing: 5) {
                                        RoundedRectangle(cornerRadius: 3).fill(Color.accentColor.opacity(0.4)).frame(width: 24)
                                        VStack(spacing: 5) { ForEach(0..<4, id: \.self) { _ in Capsule().fill(Color.accentColor.opacity(0.5)).frame(height: 3) } }
                                    }.padding(10)
                                }.frame(height: 62).clipShape(RoundedRectangle(cornerRadius: 5))
                                HStack {
                                    Text(name)
                                    Spacer(minLength: 0)
                                    if active { Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor) }
                                }.font(.callout)
                            }.padding(8).surface(active ? Color.accentColor.opacity(0.1) : .clear, border: active ? Color.accentColor : Color.secondary.opacity(0.3), radius: 8)
                        }.buttonStyle(.plain).accessibilityLabel(name).accessibilityAddTraits(active ? .isSelected : [])
                    }
                }.padding(10)
            }
            Button(L("advancedProxySheet.resetDefaults")) {
                let d = Preferences()
                (s.preferences.theme, s.preferences.fontSize) = (d.theme, d.fontSize)
                for kp: WritableKeyPath<Preferences, Bool> in [\.monospaced, \.wordWrap, \.showInvisibles, \.zebraRows, \.showResourceUsage, \.use24HourTime, \.fullTimeFormat] {
                    s.preferences[keyPath: kp] = d[keyPath: kp]
                }
            }
        }
    }
    private var advancedPane: some View {
        let cur = appModel.settings.preferences.conditionBodyLimitMiB
        let options = Preferences.conditionBodyLimitMiBPresets.contains(cur) ? Preferences.conditionBodyLimitMiBPresets : (Preferences.conditionBodyLimitMiBPresets + [cur]).sorted()
        let cmd = TerminalProxyCommand.exportLine(host: appModel.listenHost, port: appModel.listeningPort ?? appModel.settings.port)
        return VStack(alignment: .leading, spacing: 20) {
            settingsBox(L("appCommands.systemProxy"), spacing: 12) {
                settingsRow(L("advancedPane.setupLabel")) {
                    Text(L("advancedPane.setupHelp"))
                    Text(appModel.isSystemProxyEnabled ? Lf("advancedPane.proxyOwned", AppInfo.name) : L("advancedPane.proxyUnowned"))
                    helpCaption(Lf("advancedPane.originalProxy", appModel.upstreamProxyDescription)).textSelection(.enabled)
                }
                Toggle(L("advancedPane.restoreProxy"), isOn: .constant(true)).disabled(true)
                helpCaption(L("advancedPane.restoreProxyExplanation"))
            }
            Divider()
            settingsRow(L("advancedPane.recordingLabel")) {
                Toggle(L("advancedPane.deleteOldFlows"), isOn: .constant(true)).disabled(true)
                helpCaption(Formatting.deletionLimits(maxFlows: FlowStore.defaultMaxFlows, maxSpilledBytes: FlowStore.defaultMaxSpilledBytes))
                helpCaption(L("advancedPane.deletionLimitsHelp"))
                Button(L("advancedPane.editAction")) {}.disabled(true)
            }
            settingsRow(L("advancedPane.ruleBodyLimitLabel")) {
                HStack(spacing: 8) {
                    Text(L("advancedPane.conditionBodyLimit"))
                    choicePicker(L("advancedPane.conditionBodyLimit"), selection: bind({ cur }, { appModel.setConditionBodyLimitMiB($0) }),
                                 options: options.map { ($0, Lf("advancedPane.conditionBodyLimitOption", $0)) }).labelsHidden().fixedSize()
                }
                helpCaption(L("advancedPane.conditionBodyLimitHelp"))
            }
            settingsRow(L("advancedPane.terminalLabel")) {
                Button(L(copiedTerminal ? "advancedPane.copied" : "advancedPane.copyTerminalProxy")) {
                    copyToPasteboard(cmd)
                    copiedTerminal = true
                }
                Text(cmd).font(.caption.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                helpCaption(L("advancedPane.terminalProxyHelp"))
            }
        }.onChange(of: cmd) { copiedTerminal = false }
    }
    private func pageRows(_ pages: [SettingsPage]) -> some View { ForEach(pages.filter { $0.matches(search) }) { Label($0.title, systemImage: $0.icon).tag($0) } }
    private func navigate(_ delta: Int) {
        let next = historyIndex + delta
        guard history.indices.contains(next) else { return }
        (isTraversing, historyIndex, appModel.settingsPage) = (true, next, history[next])
    }
}

private struct GeneralPane: View {
    let appModel: AppModel
    @State private var languageChoice = LanguagePreference.standard.choice
    @State private var showsLanguageRestart = false
    var body: some View {
        @Bindable var settings = appModel.settings
        VStack(alignment: .leading, spacing: 16) {
            settingsRow(L("generalPane.contentLayoutLabel")) {
                choicePicker(L("generalPane.contentLayout"), selection: $settings.preferences.contentLayout,
                             options: [(.vertical, L("generalPane.vertical")), (.horizontal, L("generalPane.horizontal"))]).pickerStyle(.radioGroup).labelsHidden()
                helpCaption(L("generalPane.contentLayoutHelp"))
            }
            settingsRow(L("generalPane.menuBarLabel")) { Toggle(Lf("generalPane.menuBarIcon", AppInfo.name), isOn: $settings.preferences.showMenuBarIcon) }
            settingsRow(L("generalPane.truncationLabel")) {
                choicePicker(L("generalPane.truncation"), selection: $settings.preferences.truncation,
                             options: [(.head, L("generalPane.head")), (.middle, L("generalPane.middle")), (.tail, L("generalPane.tail"))]).labelsHidden().frame(width: 120)
            }
            Divider()
            settingsRow(L("advancedProxySheet.portLabel")) { ProxyPortEditor(appModel: appModel) }
            settingsRow("") {
                VStack(alignment: .leading, spacing: 9) {
                    Toggle(L("generalPane.autoSystemProxy"), isOn: $settings.preferences.autoOverrideSystemProxyAtLaunch)
                    helpCaption(Lf("generalPane.autoSystemProxyHelp", AppInfo.name))
                    Toggle(L("generalPane.autoRecording"), isOn: $settings.preferences.autoStartRecordingAtLaunch)
                    helpCaption(L("generalPane.autoRecordingHelp"))
                    Label(L("httpTransport.capabilityTitle"), systemImage: "network")
                    helpCaption(HTTPTransportPresentation.capabilityDescription())
                    Button(L("appCommands.advancedProxyAction")) { appModel.showsAdvancedProxySettings = true }
                }
            }
            Divider()
            settingsRow(L("generalPane.behaviorLabel")) { Toggle(L("generalPane.alertOnQuit"), isOn: $settings.preferences.alertOnQuit) }
            settingsRow(L("generalPane.languageLabel")) {
                choicePicker(L("generalPane.language"), selection: $languageChoice,
                             options: LanguageChoice.allCases.map { ($0, $0.nativeName ?? L("generalPane.languageChoice.system")) })
                    .labelsHidden().fixedSize().onChange(of: languageChoice) { _, choice in
                        LanguagePreference.standard.choice = choice
                        showsLanguageRestart = choice.changesLanguage(from: L10n.localizer.languageCode, systemLanguages: LanguagePreference.systemLanguages, bundle: L10n.bundle)
                    }
            }
            Divider()
            CertificateBlock(appModel: appModel).id("certificate")
        }.alert(L("generalPane.languageRestart.title"), isPresented: $showsLanguageRestart) {
            Button(L("generalPane.languageRestart.restartNow")) { appModel.restart(using: .system) { NSApplication.shared.terminate(nil) } }
            Button(L("generalPane.languageRestart.later"), role: .cancel) {}
        } message: { Text(Lf("generalPane.languageRestart.message", AppInfo.name)) }
    }
}

private struct ProxyPortEditor: View {
    let appModel: AppModel
    @State private var text = ""
    @State private var isApplying = false
    private var port: Int? { Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) }
    private var valid: Bool { port.map { (1...65535).contains($0) } ?? false }
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                TextField(L("generalPane.port"), text: $text).frame(width: 80).onSubmit(apply)
                Button(L("common.apply"), action: apply).disabled(!valid || isApplying)
                if isApplying { ProgressView().controlSize(.small) }
            }
            if !text.isEmpty && !valid { helpCaption(L("appModel.invalidPort"), tint: .red) }
            helpCaption(appModel.listeningPort.map { Lf("generalPane.currentListener", appModel.listenHost, String($0)) }
                ?? L(appModel.isRetryingPortBind ? "mainToolbar.starting" : "mainToolbar.proxyStopped"))
            if let error = appModel.portError { helpCaption(error, tint: appModel.isRetryingPortBind ? Palette.pendingColor : .red) }
        }
        .onAppear { text = String(appModel.settings.port) }
        .onChange(of: appModel.settings.port) { text = String(appModel.settings.port) }
    }
    private func apply() {
        guard valid, !isApplying, let port else { return }
        isApplying = true
        Task {
            await appModel.setPort(port)
            isApplying = false
        }
    }
}

private struct CertificateBlock: View {
    let appModel: AppModel
    private static let localHostname: String = {
        var buf = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
        let name = gethostname(&buf, buf.count) == 0 ? cString(buf) : ""
        return name.isEmpty ? L("certificateBlock.localMachine") : name
    }()
    @State private var isInstalling = false
    @State private var confirmsRegenerate = false
    @State private var highlighted = false
    var body: some View {
        let meta = try? CertificateMetadata(pemEncoded: appModel.ca.rootCertificatePEM)
        let certName = meta.map { Lf("certificateBlock.name", $0.commonName, Self.localHostname, $0.serialNumberPrefix) }
            ?? Lf("certificateBlock.fallbackName", AppInfo.name, Self.localHostname)
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "person.text.rectangle.fill").font(.system(size: 44)).foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 7) {
                Text(certName).font(.callout.weight(.medium)).textSelection(.enabled)
                if let meta {
                    Text(Lf("certificateBlock.validFrom", Formatting.certificateDate(meta.validFrom)))
                    Text(Lf("certificateBlock.validUntil", Formatting.certificateDate(meta.validUntil)))
                } else { Text(L("certificateBlock.metadataFailed")).foregroundStyle(.red) }
                Label(L(appModel.isCATrusted ? "certificateBlock.trusted" : "certificateBlock.untrusted"),
                      systemImage: appModel.isCATrusted ? "checkmark.seal.fill" : "exclamationmark.triangle.fill").foregroundStyle(appModel.isCATrusted ? .green : .orange)
                HStack {
                    Button(L("certificateBlock.installAndTrust"), action: install).buttonStyle(.borderedProminent).disabled(isInstalling || appModel.isCATrusted)
                    if isInstalling { ProgressView().controlSize(.small) }
                    Button(L("certificateBlock.regenerate")) { confirmsRegenerate = true }.disabled(appModel.isCATrusted)
                    Menu(L("sslProxyingList.more")) {
                        Button(L("certificateBlock.installOnMac"), action: install).disabled(isInstalling || appModel.isCATrusted)
                        Button(L("appCommands.showInFinder"), action: appModel.revealCertificate)
                        Button(L("certificateBlock.copyPath"), action: appModel.copyCertificatePath)
                        Button(L("certificateBlock.exportAction"), action: appModel.exportCertificate)
                        Divider()
                        Button(L("appCommands.removeTrustAction"), action: appModel.confirmAndRemoveCertificateTrust).disabled(!appModel.isCATrusted)
                    }.fixedSize()
                }
                Text(L(appModel.isCATrusted ? "certificateBlock.regenerateTrustedHelp" : "certificateBlock.installHelp")).foregroundStyle(.secondary)
                if let error = appModel.lastError { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            }.font(.caption).frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14).surface(highlighted ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor),
                             border: highlighted ? Color.accentColor : Color.secondary.opacity(0.2), radius: 8, lineWidth: highlighted ? 2 : 1)
        .onAppear { appModel.refreshTrust() }
        .task(id: appModel.certificateHighlightID) {
            guard appModel.certificateHighlightID != nil else { return }
            highlighted = true
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            withAnimation { highlighted = false }
        }
        .alert(L("certificateBlock.regenerateTitle"), isPresented: $confirmsRegenerate) {
            Button(L("certificateBlock.regenerateConfirm"), role: .destructive) { appModel.regenerateCertificateAndRestart(using: .system) { NSApplication.shared.terminate(nil) } }
            Button(L("certificateBlock.cancel"), role: .cancel) {}
        } message: { Text(Lf("certificateBlock.regenerateMessage", AppInfo.name)) }
    }
    private func install() {
        guard !isInstalling else { return }
        isInstalling = true
        Task {
            await appModel.installCertificate()
            isInstalling = false
        }
    }
}

private struct SSLProxyingListView: View {
    private struct UIState {
        var automatic = false, showsAdd = false, showsBypass = false, showsHelp = false, confirmsClear = false
        var filter = "", newPattern = "", bypassText = ""
        var selection, patternError: String?
    }
    let appModel: AppModel
    @State private var ui = UIState()
    @FocusState private var filterFocused: Bool
    private var policy: DecryptionPolicy { appModel.settings.decryption }
    private var hosts: [String] { (ui.automatic ? appModel.settings.passthroughHosts.sorted() : policy.excludedHosts).filter { ui.filter.isEmpty || $0.localizedCaseInsensitiveContains(ui.filter) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(L("flowDetailView.enableDecryption"), isOn: bind({ policy.enabled }, { v in updatePolicy { $0.enabled = v } }))
            helpCaption(L("sslProxyingList.sslListHelp"))
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    segmentedPicker(L("sslProxyingList.list"), selection: $ui.automatic,
                                    options: [(false, L("sslProxyingList.exclusions")), (true, L("sslProxyingList.automaticPassthrough"))])
                    helpCaption(L(ui.automatic ? "sslProxyingList.automaticPassthroughHelp" : "sslProxyingList.exclusionsHelp"))
                    TextField(L("sslProxyingList.filterShortcut"), text: $ui.filter).textFieldStyle(.roundedBorder).focused($filterFocused)
                    Text(L("sslProxyingList.name")).font(.caption.bold()).foregroundStyle(.secondary)
                    List(selection: $ui.selection) {
                        ForEach(hosts, id: \.self) { host in
                            Toggle(host, isOn: bind({ ui.automatic || !policy.disabledExcludedHosts.contains { same($0, host) } }, { setEnabled($0, host: host) })).font(.body.monospaced()).tag(host)
                        }
                    }.listStyle(.inset).frame(minHeight: 210).overlay { if hosts.isEmpty { Text(L("sslProxyingList.noHosts")).foregroundStyle(.secondary).allowsHitTesting(false) } }
                    HStack {
                        Button { ui.showsAdd = true } label: { Image(systemName: "plus") }.labeled(L("sslProxyingList.addExclusion")).disabled(ui.automatic)
                        Button { if let s = ui.selection { remove(s) } } label: { Image(systemName: "minus") }.disabled(ui.selection == nil || !hosts.contains(ui.selection ?? "")).labeled(L("sslProxyingList.removeSelection"))
                        Spacer()
                        Menu(L("sslProxyingList.more")) {
                            Button(L("sslProxyingList.clearAllAction"), role: .destructive) { ui.confirmsClear = true }
                                .disabled(ui.automatic ? appModel.settings.passthroughHosts.isEmpty : policy.excludedHosts.isEmpty)
                        }.fixedSize()
                    }
                }.padding(6)
            }
            HStack {
                Button(L("sslProxyingList.bypassSettings")) {
                    ui.bypassText = appModel.settings.preferences.systemBypassDomains.joined(separator: "\n")
                    ui.showsBypass = true
                }
                Spacer()
                Button { ui.showsHelp = true } label: { Image(systemName: "questionmark.circle") }.buttonStyle(.borderless).labeled(L("sslProxyingList.sslHelp"))
            }
        }
        .padding(20).frame(minWidth: 500, minHeight: 480).onChange(of: ui.automatic) { ui.selection = nil }
        .background { Button(L("appCommands.filter")) { filterFocused = true }.keyboardShortcut("f").hidden() }
        .sheet(isPresented: $ui.showsAdd) {
            sheetBox(L("sslProxyingList.addExclusion"), width: 400, padding: 24, spacing: 14) {
                TextField(L("sslProxyingList.patternPlaceholder"), text: $ui.newPattern).onSubmit(add)
                if let err = ui.patternError { helpCaption(err, tint: .red) }
            } actions: {
                Button(L("common.cancel")) { ui.showsAdd = false }
                Button(L("sslProxyingList.add"), action: add).keyboardShortcut(.defaultAction)
            }
        }
        .sheet(isPresented: $ui.showsBypass) {
            sheetBox(L("bypass.title"), font: .title2.bold(), width: 480, padding: 24) {
                helpCaption(L("bypass.intro"), font: .body)
                codeBox($ui.bypassText, font: .system(.callout, design: .monospaced), minHeight: 160, maxHeight: 160)
                helpCaption(L("bypass.syntax"))
                if appModel.isSystemProxyEnabled { helpCaption(L("bypass.reapply"), tint: .orange) }
            } actions: {
                Button(L("certificateBlock.cancel"), role: .cancel) { ui.showsBypass = false }.keyboardShortcut(.cancelAction)
                Button(L("upstream.apply")) {
                    appModel.settings.preferences.systemBypassDomains = parseLines(ui.bypassText)
                    ui.showsBypass = false
                }.keyboardShortcut(.defaultAction)
            }
        }
        .alert(L("sslProxyingList.clearListQuestion"), isPresented: $ui.confirmsClear) {
            Button(L("common.cancel"), role: .cancel) {}
            Button(L("sslProxyingList.clearAll"), role: .destructive, action: clear)
        } message: { Text(L("sslProxyingList.clearListHelp")) }
        .alert(L("sslProxyingList.sslHelp"), isPresented: $ui.showsHelp) { Button(L("advancedProxySheet.ok"), role: .cancel) {} } message: { Text(L("sslProxyingList.sslHelpMessage")) }
    }
    private func same(_ a: String, _ b: String) -> Bool { HostPattern.normalizedUserPattern(a) == HostPattern.normalizedUserPattern(b) }
    private func updatePolicy(_ mutate: (inout DecryptionPolicy) -> Void) {
        var u = policy
        mutate(&u)
        appModel.setDecryptionPolicy(u)
    }
    private func setEnabled(_ enabled: Bool, host: String) {
        if ui.automatic {
            if !enabled { appModel.passthrough.remove(host) }
            return
        }
        updatePolicy { u in
            u.disabledExcludedHosts.removeAll { same($0, host) }
            if !enabled { u.disabledExcludedHosts.append(host) }
        }
    }
    private func add() {
        guard let host = HostPattern.normalizedUserPattern(ui.newPattern) else {
            ui.patternError = L("sslProxyingList.invalidPattern")
            return
        }
        updatePolicy { if !$0.excludedHosts.contains(where: { HostPattern.normalizedUserPattern($0) == host }) { $0.excludedHosts.append(host) } }
        (ui.newPattern, ui.patternError, ui.showsAdd, ui.selection) = ("", nil, false, host)
    }
    private func remove(_ host: String) {
        if ui.automatic { appModel.passthrough.remove(host) }
        else {
            updatePolicy { u in
                u.excludedHosts.removeAll { $0 == host }
                u.disabledExcludedHosts.removeAll { same($0, host) }
            }
        }
        ui.selection = nil
    }
    private func clear() {
        if ui.automatic { appModel.passthrough.hosts.forEach { appModel.passthrough.remove($0) } }
        else { updatePolicy { ($0.excludedHosts, $0.disabledExcludedHosts) = ([], []) } }
        ui.selection = nil
    }
}

struct MCPPane: View {
    @Bindable var settings: AppSettings
    var mcp: MCPController
    @State private var client: MCPConfigSnippets.Client = .claudeDesktop
    @State private var extraNamesText = ""
    @State private var copied = false
    @FocusState private var editingNames: Bool
    static func extraNames(from text: String) -> [String] {
        MCPRedactionSettings(extraNames: text.split(whereSeparator: { $0 == "," || $0 == "，" }).map(String.init)).normalizedExtraNames()
    }
    var body: some View {
        let snippet = MCPConfigSnippets.snippet(for: client, helperPath: mcp.helperPath, handshakePath: mcp.handshakePath)
        let status: (String, Color) = switch mcp.status {
        case .off: (L("mcpPane.status.off"), .secondary)
        case .listening: (L("mcpPane.status.listening"), .green)
        case .unavailableInThisBuild: (L("mcpPane.status.unavailable"), .red)
        case .failed(let f): (MCPPresentation.failureText(f, appName: AppInfo.name), .red)
        }
        let clients: [(MCPConfigSnippets.Client, String, String)] = [
            (.claudeDesktop, "mcpPane.client.claudeDesktop", "mcpPane.connect.hint.claudeDesktop"),
            (.claudeCode, "mcpPane.client.claudeCode", "mcpPane.connect.hint.claudeCode"),
            (.cursor, "mcpPane.client.cursor", "mcpPane.connect.hint.cursor"),
        ]
        let writes: [(String, MCPWriteTool)] = [
            ("mcpPane.write.createRule", .createRule), ("mcpPane.write.updateRule", .updateRule),
            ("mcpPane.write.setRuleEnabled", .setRuleEnabled), ("mcpPane.write.setRecording", .setRecording),
        ]
        VStack(alignment: .leading, spacing: 16) {
            settingsBox {
                Toggle(L("mcpPane.enable"), isOn: binding(\.enabled)).accessibilityIdentifier("mcp.enable")
                helpCaption(L("mcpPane.enableHelp"))
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(L("mcpPane.status.label")).foregroundStyle(.secondary)
                    Text(status.0).foregroundStyle(status.1).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("mcp.status")
                }
            }
            settingsBox(L("mcpPane.connect.title")) {
                segmentedPicker(L("mcpPane.connect.clientPicker"), selection: $client, options: clients.map { ($0.0, L($0.1)) }).accessibilityLabel(L("mcpPane.connect.clientPicker"))
                helpCaption(L(clients.first { $0.0 == client }!.2))
                Text(snippet).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityLabel(L("mcpPane.connect.snippetLabel")).accessibilityIdentifier("mcp.snippet")
                HStack {
                    Button(L(copied ? "mcpPane.connect.copied" : "mcpPane.connect.copy")) {
                        copyToPasteboard(snippet)
                        copied = true
                    }.accessibilityIdentifier("mcp.copy")
                    helpCaption(Lf("mcpPane.connect.requiresRunning", AppInfo.name))
                }
            }.onChange(of: client) { copied = false }
            settingsBox(L("mcpPane.write.title")) {
                helpCaption(L("mcpPane.write.intro"))
                ForEach(writes, id: \.1) { key, tool in Toggle(L(key), isOn: writeBinding(tool)) }
                Divider()
                Toggle(L("mcpPane.write.allowEnabling"), isOn: binding(\.allowEnablingRules))
                statusLabel(L("mcpPane.write.allowEnablingWarning"), symbol: "exclamationmark.triangle", tint: .orange, font: .caption)
            }
            settingsBox(L("mcpPane.privacy.title")) {
                Toggle(L("mcpPane.privacy.redact"), isOn: binding(\.redaction.enabled))
                if settings.mcp.redaction.enabled { helpCaption(L("mcpPane.privacy.redactOnHelp")) }
                else { statusLabel(L("mcpPane.privacy.redactOffWarning"), symbol: "exclamationmark.triangle", tint: .orange, font: .caption) }
                HStack {
                    Text(L("mcpPane.privacy.extraNames")).foregroundStyle(.secondary)
                    TextField(L("mcpPane.privacy.extraNamesPlaceholder"), text: $extraNamesText)
                        .textFieldStyle(.roundedBorder).focused($editingNames).onSubmit(saveExtraNames)
                        .onChange(of: editingNames) { _, editing in if !editing { saveExtraNames() } }.accessibilityLabel(L("mcpPane.privacy.extraNames"))
                }
                helpCaption(L("mcpPane.privacy.extraNamesHelp"))
            }
            settingsBox {
                HStack {
                    Text(L("mcpPane.activity.title")).font(.headline)
                    Spacer()
                    Button(L("mcpPane.activity.clear")) { mcp.activity.clear() }.disabled(mcp.activity.entries.isEmpty).accessibilityIdentifier("mcp.clearActivity")
                }
                if mcp.activity.entries.isEmpty { helpCaption(L("mcpPane.activity.empty")) }
                else {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                        GridRow {
                            ForEach(["mcpPane.activity.column.time", "mcpPane.activity.column.client", "mcpPane.activity.column.tool",
                                     "mcpPane.activity.column.result", "mcpPane.activity.column.duration"], id: \.self) { Text(L($0)) }
                        }.font(.caption).foregroundStyle(.secondary)
                        Divider().gridCellColumns(5)
                        ForEach(mcp.activity.entries) { e in
                            GridRow {
                                Text(e.at, style: .time)
                                Text(e.client ?? L("mcpPane.activity.unknownClient")).lineLimit(1)
                                Text(e.tool).lineLimit(1).font(.system(.body, design: .monospaced))
                                Text(MCPPresentation.outcomeText(e.outcome)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                                Text(Lf("mcpPane.activity.milliseconds", e.durationMs)).monospacedDigit().foregroundStyle(.secondary)
                            }.font(.callout)
                        }
                    }
                }
            }
        }
        .onAppear { extraNamesText = settings.mcp.redaction.extraNames.joined(separator: ", ") }
        .onDisappear { saveExtraNames() }
        .task { await mcp.activity.start() }
    }
    private func saveExtraNames() {
        let normalized = Self.extraNames(from: extraNamesText)
        update { $0.redaction.extraNames = normalized }
        extraNamesText = normalized.joined(separator: ", ")
    }
    private func update(_ change: (inout MCPSettings) -> Void) {
        var next = settings.mcp
        change(&next)
        guard next != settings.mcp else { return }
        settings.mcp = next
        mcp.apply(next)
    }
    private func binding(_ kp: WritableKeyPath<MCPSettings, Bool>) -> Binding<Bool> { bind({ settings.mcp[keyPath: kp] }, { v in update { $0[keyPath: kp] = v } }) }
    private func writeBinding(_ tool: MCPWriteTool) -> Binding<Bool> {
        bind({ settings.mcp.writeTools.contains(tool) }, { on in update { if on { $0.writeTools.insert(tool) } else { $0.writeTools.remove(tool) } } })
    }
}

private struct AdvancedProxySheet: View {
    let appModel: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @State private var showsUpstream = false
    @State private var localIP = L("advancedProxySheet.noIPv4")
    var body: some View {
        @Bindable var settings = appModel.settings
        let statusRows: [(String, String)] = [
            (L("advancedProxySheet.localIP"), localIP),
            (L("advancedProxySheet.proxyPort"), appModel.listeningPort.map(String.init) ?? L("advancedProxySheet.notRunning")),
            (L("advancedProxySheet.recording"), L(appModel.isRecording ? "advancedProxySheet.on" : "advancedProxySheet.off")),
            (L("httpTransport.capabilityTitle"), HTTPTransportPresentation.capabilityDescription()),
            (L("advancedProxySheet.upstreamProxy"), appModel.upstreamProxyDescription),
        ]
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(L("advancedProxySheet.advancedProxy")).font(.title2.bold())
                    settingsRow(L("advancedProxySheet.runningStatus")) {
                        settingsBox(spacing: 10) {
                            Label(L(appModel.isSystemProxyEnabled ? "advancedProxySheet.proxyEnabled" : "advancedProxySheet.proxyDisabled"),
                                  systemImage: appModel.isSystemProxyEnabled ? "checkmark.circle.fill" : "circle").foregroundStyle(appModel.isSystemProxyEnabled ? .green : .secondary)
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(statusRows, id: \.0) { title, val in
                                    HStack(alignment: .firstTextBaseline, spacing: 20) {
                                        Text(title).foregroundStyle(.secondary).frame(width: 150, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                                        Text(val).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                            }.font(.callout).textSelection(.enabled)
                        }
                        Button(L(appModel.isSystemProxyEnabled ? "advancedProxySheet.disableProxy" : "advancedProxySheet.enableProxy")) {
                            if appModel.requestSystemProxy(!appModel.isSystemProxyEnabled) {
                                dismiss()
                                MainWindowLocator.bringToFront(openWindow: openWindow)
                            }
                        }.disabled(appModel.listeningPort == nil && !appModel.isSystemProxyEnabled)
                    }
                    Divider()
                    settingsRow(L("advancedProxySheet.portLabel")) { ProxyPortEditor(appModel: appModel) }
                    settingsRow("") {
                        Toggle(L("advancedProxySheet.autoPort"), isOn: $settings.preferences.autoSelectAvailablePort)
                        helpCaption(L("advancedProxySheet.autoPortHelp"))
                    }
                    Divider()
                    settingsRow(L("advancedProxySheet.advancedLabel")) {
                        Toggle(L("advancedProxySheet.lanDevices"), isOn: bind({ settings.preferences.allowLANDevices }, { on in Task { await appModel.setAllowsLANDevices(on) } }))
                            .disabled(appModel.isolatedRoot != nil)
                        helpCaption(L(settings.preferences.allowLANDevices ? "advancedProxySheet.lanHelp" : "advancedProxySheet.localOnlyHelp"))
                        if settings.preferences.allowLANDevices { deviceSetupBox(address: Self.firstLocalIPv4(), port: appModel.listeningPort ?? settings.port) }
                        HStack {
                            Button(L("advancedProxySheet.resetDefaults")) {
                                settings.preferences.autoSelectAvailablePort = false
                                Task {
                                    await appModel.setAllowsLANDevices(false)
                                    await appModel.setPort(AppInfo.defaultPort)
                                }
                            }
                            Button(L("advancedProxySheet.upstreamSettings")) { showsUpstream = true }
                        }
                    }
                }.padding(24).fixedSize(horizontal: false, vertical: true)
            }.frame(maxHeight: 560)
            Divider()
            HStack {
                Spacer()
                Button(L("advancedProxySheet.done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }.padding(.horizontal, 24).padding(.vertical, 14)
        }
        .frame(width: 600).onAppear { localIP = Self.firstLocalIPv4() ?? L("advancedProxySheet.noIPv4") }
        .sheet(isPresented: $showsUpstream) { UpstreamProxySheet(appModel: appModel) }
    }
    private func deviceSetupBox(address: String?, port: Int) -> some View {
        GroupBox {
            if let address {
                let link = "http://\(address):\(port)\(CertificateDownload.path)"
                HStack(alignment: .top, spacing: 14) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("advancedProxySheet.deviceSetupTitle")).font(.headline)
                        Text(Lf("advancedProxySheet.deviceStep1", address, String(port)))
                        HStack(alignment: .firstTextBaseline) {
                            Text(Lf("advancedProxySheet.deviceStep2", link))
                            Button(L("advancedProxySheet.copyAddress")) { copyToPasteboard(link) }.controlSize(.small)
                        }
                        Text(L("advancedProxySheet.deviceStep3")).foregroundStyle(.secondary)
                    }.font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if let img = Self.qrImage(for: link) { Image(nsImage: img).interpolation(.none).resizable().frame(width: 120, height: 120).accessibilityLabel(link) }
                }.padding(6)
            } else { Text(L("advancedProxySheet.deviceNoNetwork")).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading) }
        }
    }
    private static func qrImage(for text: String) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let out = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: out), img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }
    static func firstLocalIPv4() -> String? {
        var ifaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaces) == 0 else { return nil }
        defer { freeifaddrs(ifaces) }
        var cur = ifaces
        while let item = cur {
            let iface = item.pointee
            cur = iface.ifa_next
            guard let addr = iface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  iface.ifa_flags & UInt32(IFF_LOOPBACK) == 0, iface.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 { return cString(buf) }
        }
        return nil
    }
}

private struct UpstreamProxySheet: View {
    let appModel: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var mode: UpstreamMode = .automatic
    @State private var host = ""
    @State private var portText = ""
    @State private var bypassText = ""
    private var manual: ManualUpstream {
        ManualUpstream(host: host.trimmingCharacters(in: .whitespaces), port: Int(portText.trimmingCharacters(in: .whitespaces)) ?? 0, bypass: parseLines(bypassText))
    }
    var body: some View {
        sheetBox(L("upstream.title"), font: .title2.bold(), width: 520, padding: 24, spacing: 14) {
            Text(L("upstream.intro")).foregroundStyle(.secondary)
            choicePicker("", selection: $mode, options: [(.automatic, L("upstream.mode.automatic")), (.manual, L("upstream.mode.manual")), (.direct, L("upstream.mode.direct"))])
                .pickerStyle(.radioGroup).labelsHidden()
            if mode == .automatic { helpCaption(L("upstream.mode.automaticHelp")) }
            if mode == .manual {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                    GridRow {
                        Text(L("upstream.host"))
                        TextField("127.0.0.1", text: $host).textFieldStyle(.roundedBorder).frame(width: 260)
                    }
                    GridRow {
                        Text(L("upstream.port"))
                        TextField("7890", text: $portText).textFieldStyle(.roundedBorder).frame(width: 90)
                    }
                    GridRow(alignment: .top) {
                        Text(L("upstream.bypass"))
                        VStack(alignment: .leading, spacing: 4) {
                            codeBox($bypassText, font: .system(.callout, design: .monospaced), minHeight: 70, maxHeight: 70).frame(width: 260)
                            helpCaption(L("upstream.bypassHelp")).frame(width: 260, alignment: .leading)
                        }
                    }
                }
            }
            helpCaption(L("upstream.limitations"))
            Text(Lf("upstream.current", appModel.upstreamProxyDescription)).font(.caption).textSelection(.enabled)
        } actions: {
            Button(L("certificateBlock.cancel"), role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            Button(L("upstream.apply")) {
                appModel.settings.preferences.upstreamMode = mode
                if mode == .manual { appModel.settings.preferences.manualUpstream = manual }
                appModel.applyUpstreamPreferences()
                dismiss()
            }.keyboardShortcut(.defaultAction).disabled(mode == .manual && !manual.isUsable)
        }.onAppear {
            let p = appModel.settings.preferences
            (mode, host, portText, bypassText) = (p.upstreamMode, p.manualUpstream.host, String(p.manualUpstream.port), p.manualUpstream.bypass.joined(separator: "\n"))
        }
    }
}
