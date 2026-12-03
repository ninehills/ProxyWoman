import AppCore
import AppKit
import FlowStore
import Localization
import os
import RulesEngine
import SwiftUI
import UniformTypeIdentifiers

private func dragProvider(_ type: UTType, text: String) -> NSItemProvider {
    let provider = NSItemProvider()
    provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .ownProcess) { done in
        done(Data(text.utf8), nil)
        return nil
    }
    return provider
}
private func loadDrop(_ providers: [NSItemProvider], type: UTType, handle: @escaping @MainActor (String) -> Void) -> Bool {
    guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(type.identifier) }) else { return false }
    provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
        guard let data, let text = String(data: data, encoding: .utf8) else { return }
        Task { @MainActor in handle(text) }
    }
    return true
}

struct RulesTab: View {
    private struct NoteTarget: Identifiable, Equatable {
        let id: UUID
        let name, note: String
    }
    private struct ExportReport: Identifiable {
        let id = UUID()
        let title: String
        var summary: String?
        let lines: [String]
    }
    private struct UIState {
        var exportReport: ExportReport?
        var panelOpen = false, confirmsReset = false
        var undone: Int?
        var noteText = ""
    }
    let appModel: AppModel
    let flowList: FlowListModel
    let openEditor: () -> Void
    @State private var outlineCache = RuleOutlineCache()
    @State private var ui = UIState()

    private var model: RulesEditorModel { appModel.rulesEditor }
    private var state: RulesTabState { appModel.rulesTab }
    private var runBusy: Bool { if case .running = appModel.executeRunner.phase { true } else { false } }
    private var selectionParent: UUID? { RuleOutlineCommands.newItemParent(selection: Array(state.selection), tree: model.tree) }

    var body: some View {
        let tree = model.tree, saved = RuleOutlineCommands.knownSelection(Array(state.selection), tree: tree), expanded = Set(tree.groups.map(\.id))
        let outline = outlineCache.outline(for: .init(revision: model.revision, expanded: expanded, onlyEnabled: state.filter.onlyEnabled, query: state.filter.query)) {
            RuleOutline(tree: tree, expanded: expanded, onlyEnabled: state.filter.onlyEnabled, query: state.filter.query) { RulePresentation.searchFields(of: $0, assetName: assetName) }
        }
        let noteTarget: Binding<NoteTarget?> = bind({
            guard let id = state.noteEditing, let r = model.rules.first(where: { $0.id == id }) else { return nil }
            return NoteTarget(id: id, name: RulePresentation.displayName(r.name), note: r.note ?? "")
        }, { if $0 == nil { state.noteEditing = nil } })

        VStack(spacing: 0) {
            banners
            ViewThatFits(in: .horizontal) {
                toolbarRow(saved: saved, withIcons: true, folded: false)
                toolbarRow(saved: saved, withIcons: false, folded: false)
                toolbarRow(saved: saved, withIcons: false, folded: true)
            }.padding(.horizontal, 8).padding(.vertical, 6).background(ShellStyle.color(.toolbar))
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(ShellStyle.color(.textSecondary)).accessibilityHidden(true)
                TextField(L("toolWindow.bar.filterPrompt"), text: bind({ state.filter.query }, { state.filter.query = $0 }))
                    .textFieldStyle(.plain).font(.system(size: 12)).accessibilityLabel(L("toolWindow.bar.filter"))
                if state.filter.isActive {
                    Button { state.filter = ToolListFilter() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(ShellStyle.color(.textSecondary)) }
                        .buttonStyle(.plain).accessibilityLabel(L("common.close"))
                }
            }.padding(.horizontal, 10).frame(height: 26).background(ShellStyle.color(.content)).hairline(.top)
            Divider()
            RulesOutlineView(
                model: model, outline: outline, health: appModel.patternHealth, state: state,
                hitCounts: appModel.ruleHits.counts, runBusy: runBusy, assetName: assetName,
                onOpen: {
                    appModel.ruleEditorSession.openRule($0)
                    openEditor()
                },
                onEditNote: { state.noteEditing = $0 }, onRun: { runRules([$0]) }, onDelete: { state.pendingDeletion = $0 },
                onNewRule: { newRule(in: selectionParent) }, onNewRuleIn: newRule(in:), onNewGroupIn: newGroup(in:)
            ).overlay { emptyState(filteredOut: outline.rows.isEmpty) }
        }
        .background(ShellStyle.color(.sidebar))
        .focusedSceneValue(\.rulesWindowCommands, RulesWindowCommandTarget(
            canDeleteSelection: !saved.isEmpty && model.canMutate, deleteSelection: { state.pendingDeletion = saved }))
        .task { await model.load() }
        .task {
            while !Task.isCancelled {
                appModel.ruleHits.refresh(ids: model.rules.map(\.id))
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        .onChange(of: model.revision) { _, _ in
            appModel.ruleEditorSession.reconcile()
            state.prune(to: model.tree)
        }
        .sheet(isPresented: bindPresent({ appModel.rulePackImporter.phase != .idle }, dismiss: {
            let imp = appModel.rulePackImporter
            if RulesImportSheet.canCancel(imp.phase) { imp.cancel() } else { imp.dismiss() }
        })) { RulesImportSheet(importer: appModel.rulePackImporter) { state.selection = [$0] } }
        .sheet(item: $ui.exportReport) { rep in
            linesReportSheet(title: rep.title, summary: rep.summary, lines: rep.lines, closeTitle: L("common.close")) { ui.exportReport = nil }
        }
        .sheet(item: noteTarget) { target in
            sheetBox(L("rules.note.title"), width: 380, padding: 16, spacing: 10) {
                Text(target.name).foregroundStyle(ShellStyle.color(.textSecondary)).lineLimit(1)
                codeBox($ui.noteText, font: .system(size: 13), minHeight: 110, placeholder: L("rules.note.placeholder"), a11y: L("rules.note.title"))
            } actions: {
                outlineBtn(L("common.cancel"), height: ShellStyle.iconButtonSide) { state.noteEditing = nil }.keyboardShortcut(.cancelAction)
                Button(L("rules.note.save")) {
                    let text = ui.noteText
                    state.noteEditing = nil
                    Task { await model.setNote(ruleID: target.id, note: text) }
                }.buttonStyle(PrimaryButtonStyle()).keyboardShortcut(.defaultAction)
            }.onAppear { ui.noteText = target.note }
        }
        .alert(state.pendingDeletion.flatMap { RuleOutlinePresentation.deleteQuestion(for: $0, tree: tree) } ?? "",
               isPresented: bindPresent({ state.pendingDeletion != nil }, dismiss: { state.pendingDeletion = nil }),
               presenting: state.pendingDeletion) { ids in
            Button(L("rules.delete.confirm"), role: .destructive) {
                Task {
                    if await model.deleteItems(ids) { state.selection.subtract(ids) }
                    appModel.ruleEditorSession.reconcile()
                }
            }
            Button(L("common.cancel"), role: .cancel) {}
        } message: { _ in Text(L("rules.delete.message")) }
        .alert(ui.undone.map { Lf("rules.execute.undone", $0) } ?? "", isPresented: bindPresent({ ui.undone != nil }, dismiss: { ui.undone = nil })) {
            Button(L("rules.execute.close"), role: .cancel) {}
        }
    }

    @ViewBuilder private var banners: some View {
        if !appModel.rulesSwitch.isOn {
            appBanner(symbol: "bolt.slash", tint: Palette.pendingColor) {
                Text(L("rules.globalSwitch.offNotice")).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                Button(L("rules.globalSwitch.toggle")) { appModel.rulesSwitch.setOn(true) }
            }
        }
        upgradeNotice
        if case .unavailable(let problem) = model.loadState {
            appBanner(symbol: "exclamationmark.octagon.fill", tint: Palette.failureColor) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("rules.corrupt.title")).fontWeight(.semibold)
                    Text(RulesEditorError.unavailable(problem).message()).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if model.offersMigrationRetry { Button(L("rules.error.migrationFailed.retry")) { Task { await model.retryMigration() } }.disabled(model.isBusy) }
                if model.offersReset { Button(L("rules.corrupt.reset")) { ui.confirmsReset = true }.disabled(model.isBusy) }
            }.confirmationDialog(L("rules.corrupt.confirmTitle"), isPresented: $ui.confirmsReset) {
                Button(L("rules.corrupt.confirm"), role: .destructive) { Task { await model.resetUnavailableConfiguration() } }
                Button(L("common.cancel"), role: .cancel) {}
            } message: { Text(L("rules.corrupt.confirmMessage")) }
        }
        if model.conflict != nil {
            appBanner(symbol: "arrow.triangle.2.circlepath", tint: Palette.pendingColor) {
                Text(RulesEditorError.conflict.message()).frame(maxWidth: .infinity, alignment: .leading)
                Button(L("rules.conflict.discard")) { model.discardChanges() }
                Button(L("rules.conflict.rebase")) { model.rebaseOnLatest() }.keyboardShortcut(.defaultAction)
            }
        } else if let error = model.error {
            dismissibleBanner(symbol: "exclamationmark.triangle.fill", tint: Palette.pendingColor, message: error.message()) { model.dismissError() }
        }
        if let text = model.mockImportProgressText {
            appBanner(symbol: "doc.on.doc", tint: .accentColor) {
                Text(text).monospacedDigit().frame(maxWidth: .infinity, alignment: .leading)
                if let p = model.mockImportProgress, p.total > 0 { ProgressView(value: Double(p.done), total: Double(p.total)).frame(width: 120) }
                else { ProgressView().controlSize(.small) }
                Button(L("rules.mock.importCancel")) { model.cancelMockImport() }
            }
        }
        if model.didReset {
            dismissibleBanner(symbol: "checkmark.circle.fill", tint: Palette.successColor,
                              message: model.lastBackupName.map { Lf("rules.reset.done", $0) } ?? L("rules.reset.doneWithoutBackup")) { model.dismissResetNotice() }
        }
    }

    @ViewBuilder private var upgradeNotice: some View {
        if let notice = model.upgradeNotice {
            let existing = Set(model.rules.map(\.id))
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(Color.accentColor)
                        Text(L("rules.upgrade.title")).font(.headline)
                        Spacer(minLength: 8)
                        Button(L("rules.upgrade.acknowledge")) { Task { await model.acknowledgeUpgradeNotice() } }.disabled(!model.canAcknowledgeUpgradeNotice)
                    }
                    vScroll(spacing: 10) {
                        helpCaption(notice.introText(), font: .body)
                        ForEach(notice.sections, id: \.changeClass) { sec in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(L(sec.titleKey)).fontWeight(.semibold)
                                helpCaption(L(sec.bodyKey), font: .body)
                                LazyVStack(alignment: .leading, spacing: 2) {
                                    ForEach(sec.items) { item in
                                        let ok = existing.contains(item.lowerID)
                                        Button { state.selection = [item.lowerID] } label: {
                                            Text(notice.pairText(item)).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                                        }.buttonStyle(.plain).foregroundStyle(ok ? Color.accentColor : Color.secondary).disabled(!ok)
                                    }
                                }
                            }
                        }
                        if let omitted = notice.omittedText() { Text(omitted).fixedSize(horizontal: false, vertical: true) }
                        if notice.showsAdvice { Text(L("rules.upgrade.advice")).fixedSize(horizontal: false, vertical: true) }
                    }.frame(minHeight: 90, idealHeight: 170, maxHeight: 220)
                }.padding(.horizontal, 12).padding(.vertical, 8).background(Color.accentColor.opacity(0.08))
                Divider()
            }
        } else if model.hasUpgradeNotice {
            VStack(spacing: 0) {
                HStack {
                    Spacer(minLength: 0)
                    Button(L("rules.upgrade.reopen")) { model.reopenUpgradeNotice() }.controlSize(.small)
                }.padding(.horizontal, 12).padding(.vertical, 4)
                Divider()
            }
        }
    }

    private func toolbarRow(saved: [UUID], withIcons: Bool, folded: Bool) -> some View {
        let canRun = model.loadState == .loaded && !model.rules.isEmpty && !runBusy
        let canImport = model.canMutate && !ui.panelOpen, canExport = !model.rules.isEmpty && !ui.panelOpen, canDelete = !saved.isEmpty && model.canMutate
        let runTitle = L(saved.isEmpty ? "rules.tab.runAll" : "rules.tab.runSelected")
        func textBtn(_ title: String, _ icon: String?, _ action: @escaping () -> Void) -> some View {
            Button(action: action) {
                HStack(spacing: 4) {
                    if let icon { Image(systemName: icon).imageScale(.small) }
                    Text(title).lineLimit(1)
                }.fixedSize()
            }.buttonStyle(OutlineButtonStyle(minHeight: 28)).disabled(!model.canMutate).help(title)
        }
        return HStack(spacing: 6) {
            textBtn(L("rules.tab.addRule"), withIcons ? "plus" : nil) { newRule(in: selectionParent) }
            textBtn(L("rules.tab.addGroup"), withIcons ? "folder" : nil) { newGroup(in: selectionParent) }
            Spacer(minLength: 4)
            if !folded {
                squareBtn("play", label: runTitle, side: 28, tint: ShellStyle.color(.accent)) { runRules(Set(saved)) }.disabled(!canRun)
                squareBtn("square.and.arrow.down", label: L("rules.tab.import"), side: 28, action: importRules).disabled(!canImport)
                squareMenu("square.and.arrow.up", label: L("rules.tab.export")) {
                    Button(L("rules.export.selected")) { exportRules(Set(saved)) }.disabled(saved.isEmpty)
                    Button(L("rules.export.all")) { exportRules(nil) }
                }.disabled(!canExport)
                squareBtn("trash", label: L("rules.tab.deleteSelected"), side: 28) { state.pendingDeletion = saved }.disabled(!canDelete)
            }
            squareMenu("ellipsis", label: L("rules.row.more")) {
                if folded {
                    Button(runTitle) { runRules(Set(saved)) }.disabled(!canRun)
                    Button(L("rules.tab.import"), action: importRules).disabled(!canImport)
                    Button(L("rules.export.selected")) { exportRules(Set(saved)) }.disabled(saved.isEmpty || !canExport)
                    Button(L("rules.export.all")) { exportRules(nil) }.disabled(!canExport)
                    Button(L("rules.tab.deleteSelected")) { state.pendingDeletion = saved }.disabled(!canDelete)
                    Divider()
                }
                Toggle(L("toolWindow.bar.onlyEnabled"), isOn: bind({ state.filter.onlyEnabled }, { state.filter.onlyEnabled = $0 }))
                Divider()
                Button(L("rules.outline.clearHits")) { appModel.ruleHits.clearAll(ids: model.rules.map(\.id)) }.disabled(model.rules.isEmpty)
                Button(L("rules.outline.showUpgradeNotes")) { model.reopenUpgradeNotice() }.disabled(!model.hasUpgradeNotice || model.showsUpgradeNotice)
                Button(L("rules.execute.undoLast")) { ui.undone = appModel.executeRunner.undoLastRun() }.disabled(!appModel.executeRunner.canUndoLastRun)
            }
        }
    }

    @ViewBuilder private func emptyState(filteredOut: Bool) -> some View {
        if model.loadState == .loading { ProgressView(L("rules.loading")) }
        else if model.loadState == .loaded, model.rules.isEmpty, model.groups.isEmpty {
            VStack(spacing: 10) {
                Text(L("rules.tab.empty")).font(.callout).foregroundStyle(ShellStyle.color(.textSecondary)).multilineTextAlignment(.center)
                Button(L("rules.tab.addRule")) { newRule(in: nil) }.buttonStyle(PrimaryButtonStyle()).disabled(!model.canMutate)
            }.padding(24)
        } else if model.loadState == .loaded, filteredOut { toolEmptyState(L("toolWindow.noMatches"), hint: false) }
    }
    private func assetName(_ id: UUID) -> String? { model.knownAssets[id]?.displayName }
    private func newRule(in parent: UUID?) {
        appModel.ruleEditorSession.openNew(inGroup: parent)
        openEditor()
    }
    private func newGroup(in parent: UUID?) {
        Task {
            if let id = await model.addGroup(name: L("rules.outline.newGroupName"), inParent: parent) {
                state.selection = [id]
                state.renaming = id
            }
        }
    }
    private func runRules(_ items: Set<UUID>) {
        appModel.executeNow(rules: items, selectedIDs: flowList.selectedID.map { [$0] } ?? [], visibleIDs: flowList.visible.map(\.id), scope: .filtered)
    }
    private func importRules() {
        guard !ui.panelOpen else { return }
        ui.panelOpen = true
        Task {
            let url = await AppPanel.openAsync(title: L("rules.import.title"),
                                               types: [UTType(filenameExtension: "pwrules"), UTType(filenameExtension: "farx")].compactMap { $0 }, aliases: true)
            ui.panelOpen = false
            if let url { await appModel.rulePackImporter.begin(file: url) }
        }
    }
    private func exportRules(_ ids: Set<UUID>?) {
        guard !ui.panelOpen else { return }
        ui.panelOpen = true
        Task {
            let url = await AppPanel.saveAsync(title: L("rules.export.panelTitle"), types: [UTType(filenameExtension: "pwrules")].compactMap { $0 },
                                               name: "\(AppInfo.name)-Rules-\(formatDate(.now, format: "yyyyMMdd", posix: true)).pwrules")
            ui.panelOpen = false
            guard let url else { return }
            do {
                let pack = try await model.exportPack(ids: ids, client: appModel.rulePackClient)
                try await appModel.rulePackClient.write(pack.data, url)
                let summary = RulePackPresentation.exported(rules: pack.ruleCount, groups: pack.groupCount), skipped = RulePackPresentation.skippedLines(pack.skipped)
                ui.exportReport = ExportReport(title: pack.skipped.isEmpty ? summary : RulePackPresentation.skippedTitle(count: pack.skipped.count),
                                               summary: pack.skipped.isEmpty ? nil : summary, lines: skipped)
            } catch let error as RulePackError { ui.exportReport = ExportReport(title: RulePackPresentation.message(error), lines: []) }
            catch { ui.exportReport = ExportReport(title: RulePackPresentation.message(.saveFailed), lines: []) }
        }
    }
}

private struct RulesImportSheet: View {
    let importer: RulePackImporter
    let selectWrapper: @MainActor (UUID) -> Void
    static func canCancel(_ phase: RulePackImporter.Phase) -> Bool {
        switch phase { case .reading, .preview: true case .importing(let done, let total): done < total default: false }
    }
    var body: some View {
        let phase = importer.phase
        let isResult = if case .finished = phase { true } else if case .failed = phase { true } else { false }
        sheetBox(L("rules.import.title"), width: 440) {
            switch phase {
            case .idle: EmptyView()
            case .reading(let fileName):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityLabel(L("rules.import.title"))
                    Text(Lf("rules.import.fileName", fileName))
                }
            case .preview(let p):
                Text(Lf("rules.import.fileName", p.fileName)).foregroundStyle(.secondary)
                Text(p.groupName).fontWeight(.semibold)
                VStack(alignment: .leading, spacing: 2) { ForEach(Array(p.lines.enumerated()), id: \.offset) { Text($1) } }
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(p.warnings.enumerated()), id: \.offset) { statusLabel($1, symbol: "exclamationmark.triangle.fill", tint: Palette.pendingColor) }
                }
                helpCaption(p.note, font: .callout)
            case .importing(let done, let total):
                ProgressView(value: Double(done), total: Double(max(total, 1))).accessibilityLabel(L("rules.import.title"))
                Text(Lf("rules.import.working", done, total)).monospacedDigit().foregroundStyle(.secondary)
            case .finished(let rules, let groups, _):
                Label(RulePackPresentation.finished(rules: rules, groups: groups), systemImage: "checkmark.circle.fill").foregroundStyle(Palette.successColor)
            case .failed(let error):
                statusLabel(RulePackPresentation.message(error), symbol: "exclamationmark.octagon.fill", tint: Palette.failureColor).textSelection(.enabled)
            }
        } actions: {
            let cancel = Button(L("rules.import.cancel")) { importer.cancel() }.keyboardShortcut(.cancelAction)
            switch phase {
            case .idle: EmptyView()
            case .reading: cancel
            case .preview:
                cancel
                Button(L("rules.import.confirm")) { Task { await importer.confirm() } }.keyboardShortcut(.defaultAction)
            case .importing: if Self.canCancel(phase) { cancel }
            case .finished(_, _, let wrapperID): closeButton { selectWrapper(wrapperID) }
            case .failed: closeButton {}
            }
        }.interactiveDismissDisabled(!Self.canCancel(phase) && !isResult)
    }
    private func closeButton(then: @escaping () -> Void) -> some View {
        Button(L("rules.import.close")) {
            then()
            importer.dismiss()
        }.keyboardShortcut(.defaultAction)
    }
}

private struct RulesOutlineView: View {
    private static let dragType = UTType(exportedAs: RuleOutlineDrop.pasteboardType, conformingTo: .data)
    private static let menuIcons: [RuleRowMenuItem: String] = [
        .moveUp: "arrow.up", .moveDown: "arrow.down", .addGroup: "folder.badge.plus", .addRule: "plus.rectangle",
        .duplicate: "plus.square.on.square", .rename: "pencil", .editNote: "note.text", .delete: "trash",
    ]
    let model: RulesEditorModel
    let outline: RuleOutline
    let health: PatternHealthMonitor
    let state: RulesTabState
    let hitCounts: [UUID: Int]
    let runBusy: Bool
    let assetName: @MainActor (UUID) -> String?
    let onOpen, onEditNote, onRun: @MainActor (UUID) -> Void
    let onDelete: @MainActor ([UUID]) -> Void
    let onNewRule: @MainActor () -> Void
    let onNewRuleIn, onNewGroupIn: @MainActor (UUID?) -> Void
    @State private var renameText = ""
    @State private var dropTarget: UUID?
    @FocusState private var renameFocused: Bool
    @FocusState private var listFocused: Bool

    var body: some View {
        let rows = visibleRows, hasChildren = Set(outline.rows.compactMap(\.parentID)), disabledGroups = disabledAncestors(rows)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                ForEach(rows, id: \.id) { rowView($0, hasChildren: hasChildren.contains($0.id), insideDisabled: disabledGroups.contains($0.id), allVisible: rows) }
            }.padding(4)
        }
        .focusable().focusEffectDisabled().focused($listFocused)
        .onKeyPress(phases: .down) { handleKey($0) ? .handled : .ignored }
        .accessibilityElement(children: .contain).accessibilityLabel(L("rules.outline.accessibility.table"))
    }
    private var visibleRows: [RuleOutlineRow] {
        guard !outline.isFiltered, !state.collapsed.isEmpty else { return outline.rows }
        var hidden: Set<UUID> = []
        return outline.rows.filter { row in
            if let pid = row.parentID, state.collapsed.contains(pid) || hidden.contains(pid) {
                hidden.insert(row.id)
                return false
            }
            return true
        }
    }
    private func disabledAncestors(_ rows: [RuleOutlineRow]) -> Set<UUID> {
        var disabled: Set<UUID> = [], inside: Set<UUID> = []
        for r in rows {
            if let pid = r.parentID, disabled.contains(pid) || inside.contains(pid) { inside.insert(r.id) }
            if case .group(let g) = r.item, !g.enabled { disabled.insert(r.id) }
        }
        return inside
    }
    private func rowView(_ row: RuleOutlineRow, hasChildren: Bool, insideDisabled: Bool, allVisible: [RuleOutlineRow]) -> some View {
        let isGroup: Bool, name: String, enabled: Bool, title: String, summary: String, help: String?, hitsA11y: String?
        var blocked = !model.canMutate, warning: String?
        switch row.item {
        case .group(let g):
            let p = RuleCardPresentation.group(g, counts: row.counts ?? (0, 0))
            (isGroup, name, enabled, title, summary, help, hitsA11y) = (true, RulePresentation.displayName(g.name), g.enabled, p.title, p.countText, nil, nil)
        case .rule(let r):
            let count = hitCounts[r.id] ?? 0, p = RuleCardPresentation.card(for: r, hits: count, isReadOnly: model.isReadOnly(r.id), assetName: assetName)
            (isGroup, name, enabled, title, summary, help, hitsA11y) = (false, RulePresentation.displayName(r.name), r.enabled, p.title, p.summary, p.helpText, Lf("rules.outline.accessibility.hits", count))
            if r.containsBreakpoint, !model.liveBreakpoints, !r.enabled { blocked = true }
            if r.enabled, health.isDisabled(r) { warning = L("pattern.disabled.help.rule") }
        }
        if warning == nil, enabled, insideDisabled { warning = L("rules.outline.groupOffWarning") }
        let selected = state.selection.contains(row.id), expanded = outline.isFiltered || !state.collapsed.contains(row.id)
        let menuEntries = RuleRowMenu.entries(for: row.id, tree: model.tree, canMutate: model.canMutate, isReadOnly: model.isReadOnly(row.id))
        return HStack(spacing: 6) {
            if isGroup {
                Button { if state.collapsed.contains(row.id) { state.collapsed.remove(row.id) } else { state.collapsed.insert(row.id) } } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(ShellStyle.color(.textSecondary)).frame(width: 16, height: 22).contentShape(Rectangle())
                }.buttonStyle(.plain).opacity(hasChildren ? 1 : 0).disabled(!hasChildren).accessibilityLabel(Lf(expanded ? "rules.row.collapse" : "rules.row.expand", name))
                Image(systemName: "folder").foregroundStyle(ShellStyle.color(.accent)).accessibilityHidden(true)
            }
            if let warning {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(Palette.pendingColor).labeled(L("pattern.disabled.badge"), help: warning)
            }
            if isGroup, state.renaming == row.id {
                TextField("", text: $renameText).textFieldStyle(.plain).font(.system(size: 13, weight: .medium)).focused($renameFocused)
                    .onAppear {
                        renameText = name
                        renameFocused = true
                    }
                    .onSubmit { commitRename(row, original: name) }
                    .onChange(of: renameFocused) { _, focused in if !focused, state.renaming == row.id { commitRename(row, original: name) } }
            } else {
                Text(title).font(.system(size: 13, weight: isGroup ? .medium : .regular))
                    .foregroundStyle(ShellStyle.color(enabled ? .textPrimary : .textSecondary)).lineLimit(1).truncationMode(.tail)
            }
            if !summary.isEmpty {
                Text(summary).font(.system(size: 12)).foregroundStyle(ShellStyle.color(.textSecondary)).lineLimit(1).truncationMode(.tail).accessibilityHint(hitsA11y ?? "")
            }
            Spacer(minLength: 4)
            HStack(spacing: 4) {
                Button { onRun(row.id) } label: { Image(systemName: "play").foregroundStyle(ShellStyle.color(.accent)).frame(width: 22, height: 22) }
                    .buttonStyle(.plain).disabled(runBusy).labeled(L(isGroup ? "rules.outline.run.group" : "rules.row.run"))
                Toggle("", isOn: bind({ enabled }, { setEnabled(state.selection.contains(row.id) ? Array(state.selection) : [row.id], enabled: $0) }))
                    .toggleStyle(CapsuleSwitchStyle()).labelsHidden().disabled(blocked).labeled(Lf(isGroup ? "rules.outline.enableGroup" : "rules.list.enableRule", name))
                Menu { rowMenuItems(menuEntries, id: row.id, selectionAware: false) } label: {
                    Image(systemName: "ellipsis").foregroundStyle(ShellStyle.color(.textSecondary)).frame(width: 22, height: 22)
                }.iconMenuStyle().disabled(menuEntries.isEmpty).labeled(L("rules.row.more"))
            }
        }
        .padding(.horizontal, 6).frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 4).fill(ShellStyle.color(selected ? .selection : .content)))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(dropTarget == row.id ? ShellStyle.color(.accent) : .clear, lineWidth: 1.5))
        .padding(.leading, CGFloat(row.depth) * 16).contentShape(Rectangle()).help(help ?? "")
        .onTapGesture(count: 2) {
            if !isGroup {
                if RuleOutlineCommands.availability(selection: [row.id], tree: model.tree, canMutate: model.canMutate, liveBreakpoints: model.liveBreakpoints).canOpen { onOpen(row.id) }
            } else if model.canMutate { state.renaming = row.id }
        }
        .onTapGesture {
            listFocused = true
            let mods = NSEvent.modifierFlags
            if mods.contains(.command) {
                if state.selection.contains(row.id) { state.selection.remove(row.id) } else { state.selection.insert(row.id) }
            } else if mods.contains(.shift), let anchor = state.selection.first,
                      let a = allVisible.firstIndex(where: { $0.id == anchor }), let b = allVisible.firstIndex(where: { $0.id == row.id }) {
                state.selection = Set(allVisible[min(a, b)...max(a, b)].map(\.id))
            } else { state.selection = [row.id] }
        }
        .contextMenu { rowMenuItems(menuEntries, id: row.id, selectionAware: true) }
        .onDrag { model.canMutate && !outline.isFiltered ? dragProvider(Self.dragType, text: RuleOutlineDrop.pasteboardString(row.id)) : NSItemProvider() }
        .onDrop(of: [Self.dragType], isTargeted: bind({ dropTarget == row.id }, { if $0 { dropTarget = row.id } else if dropTarget == row.id { dropTarget = nil } })) { providers in
            guard model.canMutate, !outline.isFiltered else { return false }
            return loadDrop(providers, type: Self.dragType) { s in
                Task {
                    let moving = RuleOutlineDrop.ids(fromPasteboardStrings: [s]), tree = model.tree
                    guard !moving.isEmpty, let target = RuleOutlineDrop.target(proposedItem: isGroup ? row.id : row.parentID, childIndex: isGroup ? -1 : 0, moving: moving, tree: tree),
                          tree.canMove(moving, toParent: target.parent, at: target.insertionIndex, limits: model.limits) == .allowed else { return }
                    await model.moveItems(moving, toParent: target.parent, at: target.insertionIndex)
                }
            }
        }
    }
    @ViewBuilder private func rowMenuItems(_ entries: [RuleRowMenuEntry], id: UUID, selectionAware: Bool) -> some View {
        ForEach(entries, id: \.item) { e in
            Button {
                let newParent = RuleRowMenu.newItemParent(for: id, tree: model.tree)
                switch e.item {
                case .moveUp: Task { await model.moveItem(id, by: -1) }
                case .moveDown: Task { await model.moveItem(id, by: 1) }
                case .addGroup: onNewGroupIn(newParent)
                case .addRule: onNewRuleIn(newParent)
                case .duplicate: Task { await model.duplicateItem(id) }
                case .rename: state.renaming = id
                case .editNote: onEditNote(id)
                case .delete:
                    let sel = Array(state.selection)
                    onDelete(selectionAware && sel.contains(id) ? sel : [id])
                }
            } label: { Label(L(e.item.titleKey), systemImage: Self.menuIcons[e.item] ?? "circle") }.disabled(!e.isEnabled)
        }
    }
    private func commitRename(_ row: RuleOutlineRow, original: String) {
        state.renaming = nil
        let text = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty, text != original, case .group(let g) = row.item { Task { await model.renameGroup(id: g.id, name: text) } }
    }
    private func setEnabled(_ ids: [UUID], enabled: Bool) {
        let tree = model.tree
        Task {
            for id in ids {
                if let r = tree.rules.first(where: { $0.id == id }), r.enabled != enabled { if await !model.setEnabled(id: id, enabled: enabled) { break } }
                else if let g = tree.groups.first(where: { $0.id == id }), g.enabled != enabled { if await !model.setGroupEnabled(id: id, enabled: enabled) { break } }
            }
        }
    }
    private func handleKey(_ press: KeyPress) -> Bool {
        let ids = Array(state.selection), can = RuleOutlineCommands.availability(selection: ids, tree: model.tree, canMutate: model.canMutate, liveBreakpoints: model.liveBreakpoints)
        var a = ToolTableActions()
        if RuleOutlineCommands.canCreate(canMutate: model.canMutate) { a.new = onNewRule }
        if can.canOpen, let id = ids.first { a.edit = { onOpen(id) } }
        if can.canDelete { a.delete = { onDelete(ids) } }
        if can.canDuplicate, let id = ids.first { a.duplicate = { Task { await model.duplicateItem(id) } } }
        if can.canToggle, !ids.isEmpty { a.toggleEnabled = { setEnabled(ids, enabled: RuleOutlineCommands.toggleTarget(selection: ids, tree: model.tree)) } }
        let pairs: [(EventModifiers, NSEvent.ModifierFlags)] = [(.command, .command), (.shift, .shift), (.option, .option), (.control, .control)]
        var mods = pairs.reduce(into: NSEvent.ModifierFlags()) { if press.modifiers.contains($1.0) { $0.insert($1.1) } }
        let code: UInt16 = press.key == .delete ? 51 : press.key == .deleteForward ? 117 : press.key == .return ? 36 : press.key == .space ? 49 : 0
        if mods.isEmpty, [51, 117].contains(code) { mods = .command }
        return a.handle(ToolKeyPress(keyCode: code, characters: press.characters, modifiers: mods, isRepeat: false))
    }
}

struct RuleEditorWindow: View {
    private enum AfterSave { case stay, close, continueSwitch }
    private struct Confirmation {
        var items: [RuleDocumentConfirmation]
        var after: AfterSave
    }
    private struct UIState {
        var chromeKeeper: RuleEditorWindowChrome.ChromeKeeper?
        var askingPending = false
        var confirmation: Confirmation?
        var message: String?
    }
    @MainActor private final class WeakWindow { weak var value: NSWindow? }
    private static let minimumWidth = 1100 + 2 * RuleBuilderMetrics.conditionRowExtraWidth()

    let session: RuleEditorSession
    let store: FlowStore
    let flowList: FlowListModel
    var limits: @MainActor () -> RulesLimits = { RulesLimits() }
    @Environment(\.openWindow) private var openWindow
    @State private var window = WeakWindow()
    @State private var ui = UIState()
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if session.document != nil {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(L("rules.builder.nameRequiredLabel")).font(.system(size: 13))
                        TextField(RuleEditorWindowPresentation.autoName(), text: bind({ session.document?.name ?? "" }, { v in session.update { $0.name = v } }))
                            .textFieldStyle(.plain).font(.system(size: 13)).focused($nameFocused).builderBordered()
                            .overlay { RoundedRectangle(cornerRadius: ShellStyle.cornerRadius).strokeBorder(ShellStyle.color(.accent), lineWidth: nameFocused ? 1 : 0) }
                            .frame(width: 260).accessibilityLabel(L("rules.builder.nameField.accessibility"))
                    }
                    ruleIssue(session, .name)
                }.padding(.leading, RuleEditorWindowChrome.trafficLightsWidth).padding(.trailing, 12).padding(.top, 6).padding(.bottom, 10).frame(maxWidth: .infinity, alignment: .leading)
                if session.hasExternalChange {
                    appBanner(symbol: "arrow.triangle.2.circlepath", tint: Palette.pendingColor) {
                        Text(L("rules.editor2.external.message")).frame(maxWidth: .infinity, alignment: .leading)
                        Button(L("rules.editor2.external.keepMine")) { session.keepMyVersion() }
                        Button(L("rules.editor2.external.reload")) { session.reloadSaved() }
                    }
                }
                if let count = session.validation?.issues.count, count > 0 {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text(Lf("rules.builder.errorBanner", count)).frame(maxWidth: .infinity, alignment: .leading)
                    }.font(.callout).foregroundStyle(ShellStyle.color(.failure)).padding(.horizontal, 12).padding(.vertical, 8)
                        .background(ShellStyle.color(.failure).opacity(0.12)).accessibilityElement(children: .combine)
                }
                HStack(alignment: .top, spacing: 0) {
                    RuleConditionsColumn(session: session, store: store, limits: limits()) { ids in
                        flowList.showRuleMatches(ids: ids)
                        MainWindowLocator.bringToFront(openWindow: openWindow)
                    }.frame(minWidth: 420, maxWidth: .infinity)
                    RuleActionsColumn(session: session, store: store).frame(minWidth: 420, maxWidth: .infinity)
                }
                Divider()
                HStack(spacing: 8) {
                    Spacer()
                    if let message = ui.message { helpCaption(message, tint: ShellStyle.color(.failure)).textSelection(.enabled) }
                    outlineBtn(L("rules.builder.cancel")) { closeWindow(discarding: true) }.disabled(session.isBusy)
                    Button(L("rules.builder.save")) { Task { await save(then: .stay) } }
                        .buttonStyle(PrimaryButtonStyle(minHeight: 28)).keyboardShortcut("s", modifiers: .command)
                        .disabled(!RuleBuilderPresentation.canSave(hasDocument: session.document != nil, isBusy: session.isBusy, isImporting: session.importState == .importing))
                }.padding(12)
            } else { Text(L("rules.editor2.empty")).placeholderText() }
        }
        .frame(minWidth: Self.minimumWidth, minHeight: 640).background(ShellStyle.color(.content).ignoresSafeArea()).ignoresSafeArea(.container, edges: .top)
        .navigationTitle(RuleEditorWindowPresentation.windowTitle(isNew: session.isNew))
        .background(WindowReader { target in
            guard let target else { return }
            if window.value !== target {
                ui.chromeKeeper = RuleEditorWindowChrome.keep(target)
                window.value = target
            }
            RuleEditorCloseGuard.install(on: target, decide: { [session] in session.closeDecision() },
                                         discard: { [session] in session.discard() }, requestSave: { await save(then: .close) })
        })
        .onAppear { if !session.isNew { nameFocused = true } }
        .onChange(of: session.document?.id) { _, _ in if !session.isNew { nameFocused = true } }
        .onChange(of: session.modelRevision) { _, _ in session.reconcile() }
        .task(id: session.pendingSwitch) { ui.askingPending = session.pendingSwitch != nil }
        .alert(L("rules.editor2.pending.title"), isPresented: $ui.askingPending) {
            Button(L("rules.editor2.pending.save")) { Task { await save(then: .continueSwitch) } }
            Button(L("rules.editor2.pending.discard"), role: .destructive) { Task { await session.resolvePendingSwitch(.discard) } }
            Button(L("rules.editor2.pending.cancel"), role: .cancel) { Task { await session.resolvePendingSwitch(.cancel) } }
        } message: { Text(L("rules.editor2.pending.message")) }
        .confirmationDialog(ui.confirmation?.items.first.map { L($0.titleKey) } ?? "",
                            isPresented: bindPresent({ ui.confirmation != nil }, dismiss: dismissConfirmation),
                            titleVisibility: .visible, presenting: ui.confirmation) { asked in
            Button(L("rules.editor2.pending.save")) {
                ui.confirmation = nil
                Task { await save(then: asked.after, confirmed: true) }
            }
            Button(L("rules.editor2.pending.cancel"), role: .cancel, action: dismissConfirmation)
        } message: { asked in Text(asked.items.first.map { L($0.messageKey) } ?? "") }
    }
    private func dismissConfirmation() {
        guard let asked = ui.confirmation else { return }
        ui.confirmation = nil
        if asked.after == .continueSwitch { Task { await session.resolvePendingSwitch(.cancel) } }
    }
    private func closeWindow(discarding: Bool) {
        guard let target = window.value else { return }
        if discarding { session.discard() }
        ui.message = nil
        target.close()
    }
    private func save(then after: AfterSave, confirmed: Bool = false) async {
        ui.message = nil
        let result = await session.save(confirmed: confirmed)
        switch result {
        case .saved:
            if after == .close { closeWindow(discarding: true) }
            else if after == .continueSwitch { await session.resolvePendingSwitch(.save) }
        case .needsConfirmation(let items): ui.confirmation = Confirmation(items: items, after: after)
        case .invalid, .failed, .busy:
            ui.message = RuleEditorWindowPresentation.failureMessage(result)
            if after == .continueSwitch { await session.resolvePendingSwitch(.cancel) }
        }
    }
}

private struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        Task { @MainActor [weak v] in onWindow(v?.window) }
        return v
    }
    func updateNSView(_ v: NSView, context: Context) { Task { @MainActor [weak v] in onWindow(v?.window) } }
}

@MainActor enum RuleEditorWindowChrome {
    static let trafficLightsWidth: CGFloat = 78, toolbarIdentifier = "rule-editor-chrome"
    static func makeToolbar() -> NSToolbar {
        let tb = NSToolbar(identifier: toolbarIdentifier)
        (tb.allowsUserCustomization, tb.autosavesConfiguration, tb.displayMode) = (false, false, .iconOnly)
        return tb
    }
    private static func ours(_ w: NSWindow) -> Bool { w.toolbar?.identifier == toolbarIdentifier }
    @discardableResult static func apply(to w: NSWindow, toolbar cached: NSToolbar? = nil) -> Bool {
        var changed = false
        func set(_ need: Bool, _ work: () -> Void) {
            if need {
                work()
                changed = true
            }
        }
        set(w.titleVisibility != .hidden) { w.titleVisibility = .hidden }
        set(!w.titlebarAppearsTransparent) { w.titlebarAppearsTransparent = true }
        set(!w.styleMask.contains(.fullSizeContentView)) { w.styleMask.insert(.fullSizeContentView) }
        set(w.toolbar == nil) { w.toolbar = cached ?? makeToolbar() }
        set(ours(w) && w.toolbar?.isVisible != true) { w.toolbar?.isVisible = true }
        set(ours(w) && w.toolbarStyle != .unifiedCompact) { w.toolbarStyle = .unifiedCompact }
        set(w.titlebarSeparatorStyle != .none) { w.titlebarSeparatorStyle = .none }
        return changed
    }
    static func isIntact(_ w: NSWindow) -> Bool {
        w.titleVisibility == .hidden && w.titlebarAppearsTransparent && w.styleMask.contains(.fullSizeContentView)
            && w.toolbar != nil && (!ours(w) || (w.toolbar?.isVisible == true && w.toolbarStyle == .unifiedCompact)) && w.titlebarSeparatorStyle == .none
    }
    static func keep(_ window: NSWindow) -> ChromeKeeper { ChromeKeeper(window: window) }

    @MainActor final class ChromeKeeper: NSObject {
        static let notificationNames: [Notification.Name] = [
            NSWindow.didUpdateNotification, NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
            NSWindow.didResizeNotification, NSWindow.didEndSheetNotification,
        ]
        static let maxRepairsInWindow = 3, maxLifetimeRepairs = 20, repairWindow: TimeInterval = 2
        private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ProxyWoman", category: "RuleEditorChrome")
        private let toolbar = RuleEditorWindowChrome.makeToolbar()
        private let log: @MainActor (String) -> Void
        private let now: @MainActor () -> TimeInterval
        private var repairedThisTurn = false, recentRepairs: [TimeInterval] = []
        private(set) var repairCount = 0, gaveUp = false
        init(window: NSWindow, log: (@MainActor (String) -> Void)? = nil, now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
            (self.now, self.log) = (now, log ?? { Self.logger.notice("\($0, privacy: .public)") })
            super.init()
            RuleEditorWindowChrome.apply(to: window, toolbar: toolbar)
            Self.notificationNames.forEach { NotificationCenter.default.addObserver(self, selector: #selector(windowChanged(_:)), name: $0, object: window) }
        }
        @objc private func windowChanged(_ note: Notification) {
            guard let target = note.object as? NSWindow, !RuleEditorWindowChrome.isIntact(target), !repairedThisTurn, !gaveUp else { return }
            let time = now()
            recentRepairs.removeAll { time - $0 > Self.repairWindow }
            guard recentRepairs.count < Self.maxRepairsInWindow, repairCount < Self.maxLifetimeRepairs else {
                gaveUp = true
                log("rule editor chrome: giving up after \(repairCount) repairs")
                return
            }
            repairedThisTurn = true
            recentRepairs.append(time)
            repairCount += 1
            RuleEditorWindowChrome.apply(to: target, toolbar: toolbar)
            log("rule editor chrome: repair \(repairCount) on \(note.name.rawValue)")
            Task { @MainActor [weak self] in self?.repairedThisTurn = false }
        }
    }
}

private final class MonitorToken: @unchecked Sendable {
    private static let count = OSAllocatedUnfairLock(initialState: 0)
    private let lock = NSLock()
    private var monitor: Any?
    static var activeCount: Int { count.withLock { $0 } }
    init(matching mask: NSEvent.EventTypeMask, handler: @escaping (NSEvent) -> NSEvent?) {
        monitor = NSEvent.addLocalMonitorForEvents(matching: mask, handler: handler)
        if monitor != nil { Self.count.withLock { $0 += 1 } }
    }
    func remove() {
        let taken: Any? = lock.withLock {
            defer { monitor = nil }
            return monitor
        }
        guard let taken else { return }
        NSEvent.removeMonitor(taken)
        Self.count.withLock { $0 -= 1 }
    }
}

@MainActor final class RuleEditorCloseGuard: NSObject {
    enum Answer { case save, dontSave, cancel }
    typealias Ask = @MainActor (RuleEditorWindowPresentation.ClosePrompt, NSWindow, @escaping (Answer) -> Void) -> Void
    private weak var window: NSWindow?
    private weak var button: NSButton?
    private weak var originalTarget: AnyObject?
    private var originalAction: Selector?
    private var monitor: MonitorToken?
    private var decide: (() -> RuleEditorSession.CloseDecision)?
    private var discard: (() -> Void)?
    private var requestSave: (@MainActor () async -> Void)?
    private var ask: Ask?
    private(set) var asking = false, isActive = true

    static var activeMonitorCount: Int { MonitorToken.activeCount }
    private static var associationKey: UnsafeRawPointer { unsafeBitCast(Selector(("proxywomanRuleEditorCloseGuard")), to: UnsafeRawPointer.self) }
    static func installed(on window: NSWindow) -> RuleEditorCloseGuard? { (objc_getAssociatedObject(window, associationKey) as? RuleEditorCloseGuard).flatMap { $0.isActive ? $0 : nil } }
    @discardableResult static func install(
        on window: NSWindow, decide: @escaping () -> RuleEditorSession.CloseDecision, discard: @escaping () -> Void,
        requestSave: @escaping @MainActor () async -> Void, ask: @escaping Ask = RuleEditorCloseGuard.sheet, requiresVisibleWindow: Bool = true
    ) -> RuleEditorCloseGuard? {
        if let existing = installed(on: window) {
            existing.retargetCloseButtonIfChanged()
            return existing
        }
        if requiresVisibleWindow, !window.isVisible { return nil }
        let g = RuleEditorCloseGuard(window: window, decide: decide, discard: discard, requestSave: requestSave, ask: ask)
        objc_setAssociatedObject(window, associationKey, g, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return g
    }
    private init(window: NSWindow, decide: @escaping () -> RuleEditorSession.CloseDecision, discard: @escaping () -> Void,
                 requestSave: @escaping @MainActor () async -> Void, ask: @escaping Ask) {
        (self.window, self.decide, self.discard, self.requestSave, self.ask) = (window, decide, discard, requestSave, ask)
        super.init()
        let box = OSAllocatedUnfairLock<MonitorToken?>(initialState: nil)
        let token = MonitorToken(matching: .keyDown) { [weak self, box] event in
            guard let self else {
                box.withLock { $0 }?.remove()
                return event
            }
            nonisolated(unsafe) let ev = event
            return MainActor.assumeIsolated { self.swallowsKeyDown(ev) } ? nil : event
        }
        box.withLock { $0 = token }
        monitor = token
        retargetCloseButtonIfChanged()
        NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose(_:)), name: NSWindow.willCloseNotification, object: window)
    }
    deinit { monitor?.remove() }
    private func retargetCloseButtonIfChanged() {
        guard let cur = window?.standardWindowButton(.closeButton), cur !== button else { return }
        restoreButton()
        (button, originalTarget, originalAction) = (cur, cur.target, cur.action)
        (cur.target, cur.action) = (self, #selector(closeRequested(_:)))
    }
    private func restoreButton() {
        if let button, button.target === self { (button.target, button.action) = (originalTarget, originalAction) }
        (button, originalTarget, originalAction) = (nil, nil, nil)
    }
    @objc private func closeRequested(_ sender: Any?) { requestClose() }
    @objc private func windowWillClose(_ note: Notification) { tearDown() }
    func handleKeyDown(_ event: NSEvent) -> NSEvent? { swallowsKeyDown(event) ? nil : event }
    fileprivate func swallowsKeyDown(_ event: NSEvent) -> Bool {
        guard isActive, let window, event.window === window,
              Self.isCloseShortcut(characters: event.charactersIgnoringModifiers, modifiers: event.modifierFlags) else { return false }
        requestClose()
        return true
    }
    static func isCloseShortcut(characters: String?, modifiers: NSEvent.ModifierFlags) -> Bool {
        modifiers.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock) == .command && characters?.lowercased() == "w"
    }
    func requestClose() {
        guard isActive, !asking, let window, let decide, let discard, let ask else { return }
        guard let prompt = RuleEditorWindowPresentation.closePrompt(decide()) else {
            discard()
            withExtendedLifetime(self) { window.close() }
            return
        }
        asking = true
        ask(prompt, window) { [weak self] answer in
            guard let self else { return }
            switch answer {
            case .save:
                guard let requestSave else {
                    asking = false
                    return
                }
                Task { @MainActor [weak self] in
                    await requestSave()
                    self?.asking = false
                }
            case .dontSave:
                asking = false
                discard()
                withExtendedLifetime(self) { window.close() }
            case .cancel: asking = false
            }
        }
    }
    func tearDown() {
        guard isActive else { return }
        isActive = false
        restoreButton()
        monitor?.remove()
        monitor = nil
        NotificationCenter.default.removeObserver(self)
        (decide, discard, requestSave, ask, asking) = (nil, nil, nil, nil, false)
        withExtendedLifetime(self) { if let window { objc_setAssociatedObject(window, Self.associationKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) } }
    }
    static func makeAlert(_ prompt: RuleEditorWindowPresentation.ClosePrompt) -> (NSAlert, [Answer]) {
        let alert = NSAlert()
        (alert.alertStyle, alert.messageText, alert.informativeText) = (.warning, prompt.message, prompt.detail)
        var answers: [Answer] = []
        if prompt.canSave {
            alert.addButton(withTitle: prompt.saveTitle)
            answers.append(.save)
        }
        let discard = alert.addButton(withTitle: prompt.discardTitle)
        answers.append(.dontSave)
        if prompt.canSave { (discard.keyEquivalent, discard.keyEquivalentModifierMask) = ("d", .command) }
        else { discard.keyEquivalent = "\r" }
        alert.addButton(withTitle: prompt.cancelTitle).keyEquivalent = "\u{1b}"
        answers.append(.cancel)
        return (alert, answers)
    }
    static func sheet(_ prompt: RuleEditorWindowPresentation.ClosePrompt, window: NSWindow, answer: @escaping (Answer) -> Void) {
        let (alert, answers) = makeAlert(prompt)
        alert.beginSheetModal(for: window) { res in
            let idx = res.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            answer(answers.indices.contains(idx) ? answers[idx] : .cancel)
        }
    }
}

@MainActor private func directionIcon(_ direction: ConditionDirection, dimmed: Bool = false, size: CGFloat = 14) -> some View {
    Image(systemName: direction.symbolName).font(.system(size: size)).foregroundStyle(ShellStyle.color(direction.token)).opacity(dimmed ? 0.45 : 1).accessibilityHidden(true)
}
@MainActor @ViewBuilder private func ruleIssue(_ session: RuleEditorSession, _ field: RuleDocumentField) -> some View {
    if let issue = session.validation?.issues[field] { helpCaption(issue.message(limits: session.limits), tint: Palette.failureColor) }
}
@MainActor private func ruleColumnScroll<C: View>(@ViewBuilder content: () -> C) -> some View {
    let body = content()
    return GeometryReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 0) { body }
                .frame(maxWidth: .infinity, alignment: .leading).surface()
                .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .topLeading)
        }.coordinateSpace(name: SuggestionViewport.space).environment(\.suggestionViewportHeight, proxy.size.height)
    }
}

private struct RuleConditionsColumn: View {
    private struct CountTrigger: Hashable {
        let group: ConditionGroup?
        let conditionBodyBytes: Int
    }
    let session: RuleEditorSession
    let store: FlowStore
    let limits: RulesLimits
    let showMatches: ([Int]) -> Void
    @State private var matchService = LiveMatchService()
    @State private var matchReport: LiveMatchReport?

    var body: some View {
        if let doc = session.document {
            let group = doc.conditions.conditionGroup(limits: session.limits)
            VStack(alignment: .leading, spacing: 6) {
                Text(L("rules.builder.conditions")).font(.headline)
                ruleColumnScroll {
                    header(doc).padding(10)
                    ForEach(Array(doc.conditions.rows.enumerated()), id: \.element.id) { idx, row in
                        Divider()
                        ConditionRowView(session: session, rowID: row.id, store: store,
                                         focusValueOnAppear: session.isNew && row.id == doc.conditions.rows.first?.id).zIndex(Double(doc.conditions.rows.count - idx))
                    }
                    ruleIssue(session, .conditions).padding(.horizontal, 10)
                    if let text = doc.conditions.deprecationText() {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.pendingColor).accessibilityHidden(true)
                            Text(text).font(.system(size: 12)).foregroundStyle(ShellStyle.color(.textPrimary)).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        }.padding(10).surface(ShellStyle.color(.paused), border: Palette.pendingColor.opacity(0.5))
                            .accessibilityElement(children: .combine).padding(.horizontal, 10).padding(.top, 4)
                    }
                    matchCountLine(group).id(doc.id).padding(10)
                }
            }
            .padding(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 8))
            .task(id: CountTrigger(group: group, conditionBodyBytes: limits.conditionBodyBytes)) {
                guard let group else {
                    matchReport = nil
                    return
                }
                for await next in matchService.updates(group, store: store, limits: limits) { matchReport = next }
            }
        }
    }
    private func header(_ doc: RuleDocument) -> some View {
        let occ = session.document?.conditions.occurrence ?? doc.conditions.occurrence, line = doc.conditions.executionLine()
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(L("rules.builder.when")).font(.system(size: 13))
                BuilderDropdown(label: L("rules.editor2.mode.label"),
                                options: [ConditionGroup.Mode.all, .any, .none].map { .init(value: $0, title: RuleEditorWindowPresentation.headerModeTitle($0)) },
                                selection: bind({ session.document?.conditions.mode ?? doc.conditions.mode }, { v in session.update { $0.conditions.mode = v } }))
                Text(L("rules.builder.header.then")).font(.system(size: 13))
                BuilderDropdown(label: L("rules.editor2.occurrence.label"),
                                options: [false, true].map { .init(value: $0, title: ConditionEditorPresentation.title(specific: $0)) },
                                selection: bind({ occ.isSpecific }, { v in session.update { $0.conditions.occurrence.setSpecific(v) } }))
                if doc.conditions.occurrence.isSpecific {
                    TextField(L("rules.editor2.occurrence.count"), text: bind({ occ.countText }, { v in session.update { $0.conditions.occurrence.setCountText(v) } }))
                        .textFieldStyle(.plain).font(.system(size: 13)).builderBordered().frame(minWidth: 60, maxWidth: .infinity)
                        .accessibilityLabel(L("rules.editor2.occurrence.count"))
                        .help(occ.preservedLegacyRange.map { Lf("rules.editor2.occurrence.legacyHelp", $0.lowerBound, $0.upperBound) } ?? "")
                }
            }
            ruleIssue(session, .occurrence)
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    directionIcon(line.direction)
                    Text(line.text)
                    Image(systemName: "info.circle").foregroundStyle(ShellStyle.color(.textSecondary)).labeled(L("rules.builder.matchedAt.help"))
                }.accessibilityElement(children: .combine)
                Spacer(minLength: 8)
                outlineBtn(L("rules.builder.addCondition"), icon: "plus") { session.update { $0.conditions.addRow() } }.keyboardShortcut("n", modifiers: [.command, .shift])
            }.font(.system(size: 13))
        }
    }
    private func matchCountLine(_ group: ConditionGroup?) -> some View {
        let line = ConditionGroupPresentation.matchCountLine(count: matchReport?.matchedIDs.count, groupIsValid: group != nil)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(line?.text ?? L("rules.liveCount.counting")).font(.system(size: 12)).foregroundStyle(ShellStyle.color(line?.tone == .failure ? .failure : .textSecondary))
                if let line, line.showsViewLink, let matchReport {
                    Button(L("rules.liveCount.view")) { showMatches(matchReport.matchedIDs) }.buttonStyle(.link).font(.system(size: 12))
                }
            }.frame(minHeight: 16, alignment: .leading)
            if group != nil, let matchReport, matchReport.skippedLargeBodies > 0 { helpCaption(Lf("rules.liveCount.skippedLargeBodies", matchReport.skippedLargeBodies)) }
        }.accessibilityElement(children: .contain)
    }
}

private struct ConditionRowView: View {
    private static let fieldWidth = RuleBuilderMetrics.fieldColumnWidth(), operatorWidth = RuleBuilderMetrics.operatorColumnWidth(), fieldListWidth = RuleBuilderMetrics.fieldListWidth()
    let session: RuleEditorSession
    let rowID: UUID
    let store: FlowStore
    var focusValueOnAppear = false
    @State private var didFocusOnAppear = false
    @State private var showsFields = false
    private var row: ConditionRowDraft? { session.document?.conditions.rows.first { $0.id == rowID } }

    var body: some View {
        if let row {
            VStack(alignment: .leading, spacing: 8) {
                if ConditionRowPresentation.isReadOnly(row) {
                    HStack(spacing: 6) {
                        Text(ConditionPresentation.rowSummary(row.row)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                        Text(L("rules.editor2.legacyTag")).font(.caption).padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(Palette.neutralBadgeFillColor)).foregroundStyle(.secondary)
                        deleteButton
                    }.accessibilityElement(children: .contain)
                } else { editableRow(row, descriptor: row.descriptor()) }
                ruleIssue(session, .conditionRow(rowID))
            }.padding(12).accessibilityElement(children: .contain).onAppear { didFocusOnAppear = true }
        }
    }
    private func editableRow(_ row: ConditionRowDraft, descriptor d: ConditionRowDescriptor) -> some View {
        let cert = row.field == .certificate
        return VStack(alignment: .leading, spacing: cert ? 8 : 6) {
            HStack(spacing: 8) {
                fieldDropdown(row)
                keyControl(row, d)
                operatorControl(row, d)
                if !cert {
                    if d.showsValue { valueControl(row, d) } else { Spacer(minLength: 0) }
                }
                deleteButton
            }.zIndex(1)
            if cert, d.showsValue {
                HStack(spacing: 8) {
                    Color.clear.frame(width: Self.fieldWidth, height: 1)
                    valueControl(row, d)
                }
            }
            if d.showsValue, let hint = ConditionRowPresentation.hint(field: row.field, name: row.name.isEmpty ? nil : row.name, op: row.op) { helpCaption(hint) }
        }
    }
    private func fieldDropdown(_ row: ConditionRowDraft) -> some View {
        let dir: ConditionDirection = ConditionFieldCatalog.menuFields.contains(row.field) ? ConditionFieldCatalog.direction(of: row.field)
            : row.field.side == .response ? .response : row.field.side == .both ? .both : .request
        let title = ConditionPresentation.fieldTitle(row.field)
        return Button { showsFields.toggle() } label: {
            BuilderDropdownLabel(title: title, tag: row.isLegacyField ? L("rules.editor2.legacyTag") : nil) { directionIcon(dir) }
        }
        .buttonStyle(.plain).labeled(L("rules.editor2.row.field"), help: dir.title())
        .accessibilityValue(Lf("rules.editor3.fieldValue", title, dir.title())).frame(width: Self.fieldWidth)
        .popover(isPresented: $showsFields, arrowEdge: .bottom) {
            ScrollViewReader { proxy in
                vScroll(spacing: 0) {
                    ForEach(Array(ConditionFieldCatalog.menuSections.enumerated()), id: \.offset) { idx, sec in
                        Text(sec.kind.title()).font(.system(size: 11, weight: .medium)).foregroundStyle(ShellStyle.color(.textSecondary))
                            .padding(.horizontal, 6).padding(.top, idx == 0 ? 2 : 10).padding(.bottom, 3).accessibilityAddTraits(.isHeader)
                        ForEach(sec.entries, id: \.field) { entry in
                            let rowTitle = ConditionPresentation.fieldTitle(entry.field)
                            popoverRow(rowTitle, selected: entry.field == row.field, dimmed: entry.isDeprecated, height: 24, action: {
                                showsFields = false
                                edit { $0.setField(entry.field) }
                            }) { directionIcon(entry.direction, dimmed: entry.isDeprecated) }
                                .disabled(entry.isDeprecated)
                                .labeled(entry.isDeprecated ? Lf("rules.editor3.deprecatedLabel", rowTitle) : rowTitle,
                                         help: entry.isDeprecated ? L("rules.editor3.deprecated.tag") : entry.direction.title())
                                .accessibilityValue(entry.direction.title()).id(entry.field)
                        }
                    }
                }.padding(4).onAppear { proxy.scrollTo(row.field, anchor: .center) }
            }.frame(width: Self.fieldListWidth, height: 360)
        }
    }
    @ViewBuilder private func operatorControl(_ row: ConditionRowDraft, _ d: ConditionRowDescriptor) -> some View {
        switch d.operatorControl {
        case .none: EmptyView()
        case .fixed(let text):
            Text(text).font(.system(size: 13)).frame(height: BuilderDropdownLabel<EmptyView>.height).fixedSize()
                .accessibilityLabel(L("rules.editor2.row.operator")).accessibilityValue(text)
        case .menu(let groups):
            let items = groups.enumerated().map { gi, g in
                g.enumerated().map { i, item in BuilderMenuItem(id: "\(gi).\(i)", title: item.title, isSelected: row.isSelected(item), isLegacy: item.isLegacy) }
            }
            BuilderMenuDropdown(label: L("rules.editor2.row.operator"),
                                title: items.joined().first(where: \.isSelected)?.title ?? ConditionPresentation.operatorTitle(row.op), groups: items) { id in
                let p = id.split(separator: ".").compactMap { Int($0) }
                if p.count == 2, groups.indices.contains(p[0]), groups[p[0]].indices.contains(p[1]) { edit { $0.select(groups[p[0]][p[1]]) } }
            }.frame(width: Self.operatorWidth)
        }
    }
    @ViewBuilder private func keyControl(_ row: ConditionRowDraft, _ d: ConditionRowDescriptor) -> some View {
        switch d.keyControl {
        case .none: EmptyView()
        case .autocomplete(let ph, let showsCase):
            keyTextField(row, placeholder: ph, showsCase: showsCase).frame(minWidth: 96, idealWidth: 132, maxWidth: 160)
        case .text(let ph):
            keyTextField(row, placeholder: ph, showsCase: false).frame(minWidth: 80, idealWidth: 120, maxWidth: 140)
        case .choices(let choices):
            choiceDropdown(label: "rules.editor2.row.name", groups: [choices], selected: row.name, fallback: CertificateFieldPresentation.title(key: row.name), foldLegacy: false) { v in edit { $0.setName(v) } }
        case .certificate(let groups, let legacy):
            choiceDropdown(label: "rules.editor2.row.name", groups: groups + (legacy.map { [[$0]] } ?? []), selected: row.name.isEmpty ? CertificateField.default.rawValue : row.name,
                           fallback: CertificateFieldPresentation.title(key: row.name), foldLegacy: false) { v in edit { $0.setName(v) } }
        }
    }
    private func keyTextField(_ row: ConditionRowDraft, placeholder: String, showsCase: Bool) -> some View {
        SuggestionTextField(text: binding(row, \.name) { $0.setName($1) }, placeholder: placeholder, accessibilityLabel: L("rules.editor2.row.name"),
                            source: .forField(row.field, name: nil, store: store)) {
            if showsCase { caseToggle(row.nameCaseSensitive, helpKey: "rules.editor3.key.caseSensitive") { edit { $0.nameCaseSensitive.toggle() } } }
        }
    }
    @ViewBuilder private func valueControl(_ row: ConditionRowDraft, _ d: ConditionRowDescriptor) -> some View {
        switch d.valueControl {
        case .none: EmptyView()
        case .text(let suggests):
            SuggestionTextField(
                text: binding(row, \.value) { $0.value = $1 }, placeholder: d.placeholder ?? "", accessibilityLabel: L("rules.editor2.row.value"),
                source: suggests && row.op != .regex ? .forField(row.field, name: row.name, role: .values, store: store) : nil,
                focusOnAppear: focusValueOnAppear && !didFocusOnAppear
            ) {
                if !row.value.isEmpty { clearButton { edit { $0.value = "" } } }
                if d.showsValueCase { caseToggle(row.caseSensitive, helpKey: "rules.builder.caseSensitive") { edit { $0.caseSensitive.toggle() } } }
            }.frame(minWidth: 80, maxWidth: .infinity).layoutPriority(1)
        case .dropdown(let choices):
            choiceDropdown(label: "rules.editor2.row.value", groups: [choices], selected: row.value, fallback: row.value, foldLegacy: true) { v in edit { $0.value = v } }.layoutPriority(1)
        case .groupedDropdown(let groups):
            choiceDropdown(label: "rules.editor2.row.value", groups: groups, selected: row.value, fallback: row.value, foldLegacy: true) { v in edit { $0.value = v } }.layoutPriority(1)
        case .date:
            ConditionDateBox(value: row.value, placeholder: d.placeholder ?? "", setDate: { date in edit { $0.setDate(date) } }, clear: { edit { $0.value = "" } })
                .frame(minWidth: 120, maxWidth: .infinity).layoutPriority(1)
        }
    }
    private func choiceDropdown(label: String, groups: [[ConditionChoice]], selected: String, fallback: String, foldLegacy: Bool, set: @escaping (String) -> Void) -> some View {
        let legacy = foldLegacy ? groups.flatMap { $0.filter(\.isLegacy) } : []
        let grouped = foldLegacy ? groups.map { $0.filter { !$0.isLegacy } }.filter { !$0.isEmpty } + (legacy.isEmpty ? [] : [legacy]) : groups
        let cur = foldLegacy ? selected.lowercased() : selected
        let items = grouped.map { $0.map { BuilderMenuItem(id: $0.value, title: $0.title, isSelected: (foldLegacy ? $0.value.lowercased() : $0.value) == cur, isLegacy: $0.isLegacy) } }
        return BuilderMenuDropdown(label: L(label), title: items.joined().first(where: \.isSelected)?.title ?? fallback, groups: items, onSelect: set).frame(minWidth: 120, maxWidth: .infinity)
    }
    private var deleteButton: some View {
        squareBtn("trash", label: L("rules.builder.deleteCondition"), delete: true) { session.update { $0.conditions.removeRow(rowID) } }
            .disabled(!(session.document?.conditions.canRemoveRows ?? false))
    }
    private func edit(_ change: (inout ConditionRowDraft) -> Void) {
        session.update { doc in if let idx = doc.conditions.rows.firstIndex(where: { $0.id == rowID }) { change(&doc.conditions.rows[idx]) } }
    }
    private func binding(_ fallback: ConditionRowDraft, _ kp: KeyPath<ConditionRowDraft, String>, set: @escaping @MainActor (inout ConditionRowDraft, String) -> Void) -> Binding<String> {
        bind({ (row ?? fallback)[keyPath: kp] }, { new in edit { set(&$0, new) } })
    }
}

private enum SuggestionViewport { static let space = "suggestionViewport" }
private struct SuggestionViewportHeightKey: EnvironmentKey { static let defaultValue: CGFloat? = nil }
private extension EnvironmentValues {
    var suggestionViewportHeight: CGFloat? { get { self[SuggestionViewportHeightKey.self] } set { self[SuggestionViewportHeightKey.self] = newValue } }
}
private struct SuggestionBoxBottomKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private struct SuggestionSource: Sendable {
    var key: String
    var load: @Sendable () -> [String]
    static func forField(_ field: ConditionField, name: String?, role: ConditionSuggestions.Role = .names, store: FlowStore) -> Self {
        let key = (name?.isEmpty ?? true) ? nil : name
        return Self(key: "\(field)|\(key ?? "")|\(role)") { ConditionSuggestions.values(field: field, name: key, role: role, in: store.recentFlows(limit: 300), limit: 500) }
    }
    static func forAction(_ type: ActionType, name: String?, role: ConditionSuggestions.Role = .names, store: FlowStore) -> Self? {
        let field: ConditionField? = switch type {
        case .modifyURL: .url case .modifyQuery: .queryParam case .editRequestHeaders: .requestHeader
        case .editResponseHeaders: .responseHeader case .editRequestCookies: .requestCookie case .editResponseCookies: .responseCookie
        default: nil
        }
        return field.map { forField($0, name: name, role: role, store: store) }
    }
}

private struct SuggestionTextField<Trailing: View>: View {
    private static var rowHeight: CGFloat { 26 }
    private static var limit: Int { 8 }
    private struct UIState {
        var shown: [String] = []
        var highlighted: Int?
        var filled: String?
        var overList = false
        var boxBottom: CGFloat = 0
    }
    @Binding var text: String
    let placeholder, accessibilityLabel: String
    let source: SuggestionSource?
    var focusOnAppear = false
    let trailing: Trailing
    @FocusState private var focused: Bool
    @State private var ui = UIState()
    @Environment(\.suggestionViewportHeight) private var viewportHeight

    init(text: Binding<String>, placeholder: String, accessibilityLabel: String, source: SuggestionSource?, focusOnAppear: Bool = false, @ViewBuilder trailing: () -> Trailing) {
        (_text, self.placeholder, self.accessibilityLabel, self.source, self.focusOnAppear, self.trailing) = (text, placeholder, accessibilityLabel, source, focusOnAppear, trailing())
    }
    private var opensUpward: Bool {
        guard !ui.shown.isEmpty, let viewportHeight else { return false }
        let below = viewportHeight - ui.boxBottom
        return below < CGFloat(ui.shown.count) * Self.rowHeight + 8 && (ui.boxBottom - BuilderDropdownLabel<EmptyView>.height) > below
    }
    var body: some View {
        HStack(spacing: 6) {
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain).font(.system(size: 13)).focused($focused).accessibilityLabel(accessibilityLabel)
                .onKeyPress { press in
                    switch press.key {
                    case .downArrow:
                        guard let source else { return .ignored }
                        if !ui.shown.isEmpty { ui.highlighted = ui.highlighted.map { min($0 + 1, ui.shown.count - 1) } ?? 0 }
                        else {
                            let cur = text
                            Task { await loadSuggestions(source: source, for: cur) }
                        }
                    case .upArrow:
                        guard !ui.shown.isEmpty else { return .ignored }
                        ui.highlighted = ui.highlighted.map { max($0 - 1, 0) } ?? ui.shown.count - 1
                    case .return:
                        guard let h = ui.highlighted, ui.shown.indices.contains(h) else { return .ignored }
                        fill(ui.shown[h])
                    case .escape:
                        guard !ui.shown.isEmpty else { return .ignored }
                        close()
                    default: return .ignored
                    }
                    return .handled
                }
            trailing
        }
        .builderBordered()
        .overlay { RoundedRectangle(cornerRadius: ShellStyle.cornerRadius).strokeBorder(ShellStyle.color(.accent), lineWidth: focused ? 1 : 0).allowsHitTesting(false) }
        .background { GeometryReader { Color.clear.preference(key: SuggestionBoxBottomKey.self, value: $0.frame(in: .named(SuggestionViewport.space)).maxY) } }
        .onPreferenceChange(SuggestionBoxBottomKey.self) { ui.boxBottom = $0 }
        .overlay(alignment: opensUpward ? .bottomLeading : .topLeading) {
            if !ui.shown.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(ui.shown.enumerated()), id: \.offset) { idx, c in
                        Button { fill(c) } label: {
                            Text(c).font(.system(size: 13)).foregroundStyle(ShellStyle.color(.textPrimary)).lineLimit(1).truncationMode(.middle)
                                .padding(.horizontal, 8).frame(maxWidth: .infinity, minHeight: Self.rowHeight, alignment: .leading)
                                .background(ui.highlighted == idx ? ShellStyle.color(.selection) : .clear).contentShape(Rectangle())
                        }.buttonStyle(.plain).onHover { if $0 { ui.highlighted = idx } }
                    }
                }
                .padding(.vertical, 3).frame(minWidth: 160, alignment: .leading).surface().shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                .accessibilityElement(children: .contain).accessibilityLabel(L("rules.editor2.row.suggestions"))
                .onHover { inside in
                    ui.overList = inside
                    if !inside, !focused { close() }
                }
                .offset(y: (BuilderDropdownLabel<EmptyView>.height + 2) * (opensUpward ? -1 : 1))
            }
        }
        .onAppear { if focusOnAppear { Task { @MainActor in focused = true } } }
        .task(id: text) {
            if text != ui.filled { ui.filled = nil }
            guard let source, focused, ui.filled == nil else {
                close()
                return
            }
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            await loadSuggestions(source: source, for: text)
        }
        .onChange(of: focused) { _, now in if !now, !ui.overList { close() } }
        .onChange(of: source?.key) { _, _ in close() }
    }
    private func loadSuggestions(source: SuggestionSource, for typed: String) async {
        let load = source.load
        let candidates = await Task.detached(priority: .utility) { load() }.value
        guard !Task.isCancelled, typed == text else { return }
        (ui.shown, ui.highlighted) = (ConditionSuggestions.matching(candidates, typed: typed, limit: Self.limit), nil)
    }
    private func close() {
        if !ui.shown.isEmpty { ui.shown = [] }
        (ui.highlighted, ui.overList) = (nil, false)
    }
    private func fill(_ candidate: String) {
        (ui.filled, text) = (candidate, candidate)
        close()
    }
}
private extension SuggestionTextField where Trailing == EmptyView {
    init(text: Binding<String>, placeholder: String, accessibilityLabel: String, source: SuggestionSource?, focusOnAppear: Bool = false) {
        self.init(text: text, placeholder: placeholder, accessibilityLabel: accessibilityLabel, source: source, focusOnAppear: focusOnAppear) { EmptyView() }
    }
}

private func actionFieldLabel(index: Int, _ key: String) -> String { Lf("rules.card.fieldLabel", index + 1, L(key)) }
@MainActor private func actionTextField(_ title: String, text: Binding<String>, mono: Bool = false, multiline: Bool = false) -> some View {
    Group {
        if multiline { TextField(title, text: text, axis: .vertical).lineLimit(1...6).padding(.vertical, 5) }
        else { TextField(title, text: text) }
    }.textFieldStyle(.plain).font(.system(size: 13, design: mono ? .monospaced : .default)).borderedBox(minHeight: BuilderDropdownLabel<EmptyView>.height).accessibilityLabel(title)
}
@MainActor private func actionMultilineField<T: View>(placeholder: String, label: String, text: Binding<String>, @ViewBuilder trailing: () -> T) -> some View {
    HStack(alignment: .top, spacing: 6) {
        TextField(placeholder, text: text, axis: .vertical).lineLimit(3...10).textFieldStyle(.plain)
            .font(.system(size: 12, design: .monospaced)).autocorrectionDisabled().accessibilityLabel(label)
        trailing()
    }.borderedBox(minHeight: BuilderDropdownLabel<EmptyView>.height, vPad: 6)
}

private struct RuleActionsColumn: View {
    private static let dragType = UTType(exportedAs: "com.proxywoman.rules.action-card", conformingTo: .data)
    let session: RuleEditorSession
    let store: FlowStore
    @State private var dragging: UUID?
    @State private var dropTarget: UUID?
    @State private var endTargeted = false

    var body: some View {
        if let doc = session.document {
            let report = doc.liveCardReport(limits: session.limits), analysis = report.analysis
            VStack(alignment: .leading, spacing: 6) {
                Text(L("rules.builder.actions")).font(.headline)
                if let banner = analysis.banner {
                    let err = banner == .errors, tint = err ? Palette.failureColor : Palette.pendingColor
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: err ? "xmark.octagon.fill" : "exclamationmark.triangle.fill").foregroundStyle(tint)
                        Text(L(banner.textKey)).font(.system(size: 13)).foregroundStyle(ShellStyle.color(.textPrimary)).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }.padding(.horizontal, 10).padding(.vertical, 6).surface(tint.opacity(0.12), border: tint.opacity(0.5)).accessibilityElement(children: .combine)
                }
                ruleColumnScroll {
                    HStack {
                        Spacer()
                        outlineBtn(L("rules.builder.addAction"), icon: "plus") { session.update { $0.addAction(ActionMenuPresentation.defaultNewType) } }.keyboardShortcut("a", modifiers: [.command, .shift])
                    }.padding(10)
                    Divider()
                    ForEach(Array(doc.actions.enumerated()), id: \.element.id) { idx, card in
                        cardCell(card, index: idx, count: doc.actions.count,
                                 state: analysis.states.indices.contains(idx) ? analysis.states[idx] : .active,
                                 notices: analysis.notices.indices.contains(idx) ? analysis.notices[idx] : [],
                                 builtWarnings: report.buildWarnings.indices.contains(idx) ? report.buildWarnings[idx] : []).zIndex(Double(doc.actions.count - idx))
                    }
                    Rectangle().fill(.clear).frame(height: 28)
                        .overlay(alignment: .top) { if endTargeted && dragging != nil { Rectangle().fill(ShellStyle.color(.accent)).frame(height: 2).padding(.horizontal, 10) } }
                        .contentShape(Rectangle())
                        .onDrop(of: [Self.dragType], isTargeted: $endTargeted) { takeDrop($0) { src in
                            if let from = session.document?.actions.firstIndex(where: { $0.id == src }) { session.update { $0.moveAction(src, by: doc.actions.count - 1 - from) } }
                        } }.accessibilityHidden(true)
                    if session.validation?.issues[.actions] != nil {
                        Divider()
                        ruleIssue(session, .actions).padding(10)
                    }
                }
            }
            .padding(EdgeInsets(top: 12, leading: 8, bottom: 12, trailing: 12))
            .onDrop(of: [Self.dragType], isTargeted: nil) { _ in
                endDrag()
                return false
            }
        }
    }
    private func cardCell(_ card: ActionDraft, index: Int, count: Int, state: ActionCardState, notices: [ActionCardNotice], builtWarnings: [ActionWarning]) -> some View {
        let id = card.id, isTarget = dropTarget == id && dragging != nil && dragging != id
        let warnings = session.validation?.warnings[id] ?? (session.validation == nil && [.hide, .returnHandwritten].contains(card.type) ? builtWarnings : [])
        var cardIssues: [ActionField: RuleDraftIssue] = [:]
        for (k, v) in session.validation?.issues ?? [:] { if case .action(id, let f) = k { cardIssues[f] = v } }
        return ActionCardView(
            session: session, store: store,
            action: bind({ session.document?.actions.first { $0.id == id } ?? card },
                         { new in session.update { doc in if let i = doc.actions.firstIndex(where: { $0.id == id }) { doc.actions[i] = new } } }),
            index: index, count: count, state: state, notices: notices, warnings: warnings, issues: cardIssues,
            beginDrag: {
                dragging = id
                return dragProvider(Self.dragType, text: id.uuidString)
            }
        )
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: ShellStyle.cornerRadius).strokeBorder(isTarget ? ShellStyle.color(.accent) : ShellStyle.color(.separator), lineWidth: isTarget ? 2 : 1))
        .padding(10)
        .onDrop(of: [Self.dragType], isTargeted: bind({ dropTarget == id }, { if $0 { dropTarget = id } else if dropTarget == id { dropTarget = nil } })) {
            takeDrop($0) { src in
                guard src != id, let from = session.document?.actions.firstIndex(where: { $0.id == src }),
                      let to = session.document?.actions.firstIndex(where: { $0.id == id }) else { return }
                session.update { $0.moveAction(src, by: to - from) }
            }
        }
    }
    private func endDrag() { (dragging, dropTarget, endTargeted) = (nil, nil, false) }
    private func takeDrop(_ providers: [NSItemProvider], move: @escaping @MainActor (UUID) -> Void) -> Bool {
        endDrag()
        return loadDrop(providers, type: Self.dragType) { if let id = UUID(uuidString: $0) { move(id) } }
    }
}

private struct ActionCardView: View {
    private static let indent: CGFloat = 30
    private static let typeDropdownIdealWidth = RuleBuilderMetrics.actionTypeIdealWidth(), typePickerWidth = RuleBuilderMetrics.actionTypePickerWidth(), markDropdownWidth = RuleBuilderMetrics.markDropdownWidth()
    private struct UIState {
        var showsTypes = false, showsNotices = false, showsHint = false, showsStopHint = false
        var converting = false, offersReturnFile = false, showsMoreFile = false
        var explainedType: ActionType.Reason?
        var importTask: Task<Void, Never>?
        var openMarkPicker: Int?
    }
    let session: RuleEditorSession
    let store: FlowStore
    @Binding var action: ActionDraft
    let index, count: Int
    let state: ActionCardState
    let notices: [ActionCardNotice]
    let warnings: [ActionWarning]
    let issues: [ActionField: RuleDraftIssue]
    let beginDrag: () -> NSItemProvider
    @State private var ui = UIState()

    var body: some View {
        let d = ActionEditorDescriptor(draft: action), isBlocked = if case .blocked = state { true } else { false }
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 8) {
                header(d)
                VStack(alignment: .leading, spacing: 8) {
                    if isBlocked, issues[.type] == nil, let key = state.explanationKey { helpCaption(L(key), tint: Palette.failureColor) }
                    issueLine(.type)
                    if action.isOpaque { helpCaption(L("rules.card.opaque")) } else { parameters(d) }
                    hintRow
                    stopRow
                    issueLine(.final)
                }.padding(.leading, Self.indent)
            }
            .overlay { if isBlocked { RoundedRectangle(cornerRadius: 8).stroke(Palette.failureColor, lineWidth: 1.5).padding(-6) } }
            .opacity(state == .unreachable ? 0.5 : 1)
            ForEach(warnings, id: \.self) { statusLabel(L($0.localizationKey), symbol: "exclamationmark.triangle", tint: Palette.pendingColor, font: .caption).padding(.leading, Self.indent) }
        }
        .accessibilityElement(children: .contain).accessibilityLabel(Lf("rules.card.number", index + 1))
        .accessibilityAction(named: Text(L("rules.list.moveUp"))) { move(-1) }
        .accessibilityAction(named: Text(L("rules.list.moveDown"))) { move(1) }
        .contextMenu { moveButtons }
    }
    @ViewBuilder private func issueLine(_ field: ActionField) -> some View {
        if let issue = issues[field] { helpCaption(issue.message(limits: session.limits), tint: Palette.failureColor) }
    }
    @ViewBuilder private func issueLines(_ fields: [ActionField?]) -> some View {
        ForEach(fields.reduce(into: [ActionField]()) { r, f in if let f, !r.contains(f) { r.append(f) } }, id: \.self) { issueLine($0) }
    }
    private func updateCard(_ op: (inout RuleDocument, UUID) -> Void) {
        let id = action.id
        session.update { op(&$0, id) }
    }
    private func header(_ d: ActionEditorDescriptor) -> some View {
        let circle = Text(verbatim: String(index + 1)).font(.caption.weight(.semibold).monospacedDigit())
            .frame(width: 22, height: 22).overlay(Circle().strokeBorder(ShellStyle.color(.separator), lineWidth: 1)).accessibilityLabel(Lf("rules.card.number", index + 1))
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                circle
                typeDropdown
                keyField(d).frame(minWidth: 100, idealWidth: 140, maxWidth: 170)
                Spacer(minLength: 0)
                controls
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    circle
                    typeDropdown
                    Spacer(minLength: 0)
                    controls
                }
                keyField(d).padding(.leading, Self.indent)
            }
        }.zIndex(1)
    }
    private var typeDropdown: some View {
        let title = L(action.type.titleKey)
        return Button { (ui.explainedType, ui.showsTypes) = (nil, true) } label: {
            BuilderDropdownLabel(title: title, tag: action.type.isLegacyOnly ? L("rules.editor2.legacyTag") : nil) { directionIcon(action.type.direction) }
        }
        .buttonStyle(.plain).frame(minWidth: 130, idealWidth: Self.typeDropdownIdealWidth, maxWidth: 240)
        .labeled(actionFieldLabel(index: index, "rules.card.type"), help: action.type.direction.title())
        .accessibilityValue(Lf("rules.editor3.fieldValue", title, action.type.direction.title()))
        .popover(isPresented: $ui.showsTypes, arrowEdge: .bottom) {
            let avail: (ActionType) -> ActionType.Availability = { session.document?.availability(of: $0, replacing: action.id) ?? .available }
            VStack(alignment: .leading, spacing: 0) {
                vScroll(spacing: 0) {
                    ForEach(ActionMenuPresentation.sections(availability: avail)) { sec in
                        if sec.index > 0 { Divider().padding(.vertical, 4) }
                        ForEach(sec.items) { item in
                            let t = L(item.type.titleKey)
                            popoverRow(t, selected: item.type == action.type, dimmed: !item.isAvailable, trailing: item.isAvailable ? nil : "nosign", action: {
                                if let reason = item.reason { ui.explainedType = reason }
                                else {
                                    ui.showsTypes = false
                                    updateCard { $0.changeType(of: $1, to: item.type) }
                                }
                            }) { directionIcon(item.direction, dimmed: !item.isAvailable) }
                                .accessibilityLabel(item.isAvailable ? t : Lf("rules.card.menuItem.unavailable", t)).accessibilityValue(item.direction.title())
                        }
                    }
                }.padding(6)
                if let explained = ui.explainedType {
                    Divider()
                    helpCaption(L(ActionType.explanationKey(explained)), font: .callout, tint: Palette.pendingColor).padding(10)
                }
            }.frame(width: Self.typePickerWidth, height: 440)
        }
    }
    @ViewBuilder private func keyField(_ d: ActionEditorDescriptor) -> some View {
        if !action.isOpaque, case .autocomplete(let ph) = d.keyControl {
            SuggestionTextField(text: $action.keyText, placeholder: ph, accessibilityLabel: actionFieldLabel(index: index, "rules.headers.name"),
                                source: .forAction(action.type, name: nil, store: store)) {
                if d.showsKeyCase {
                    let on = d.keyCaseOn
                    caseToggle(on, helpKey: "rules.editor3.key.caseSensitive") { action.setKeyCase(!on) }
                }
            }
        }
    }
    private var controls: some View {
        let side = BuilderDropdownLabel<EmptyView>.height
        return HStack(spacing: 6) {
            if !notices.isEmpty { noticeBadge }
            Image(systemName: "line.3.horizontal").font(.system(size: 12)).foregroundStyle(ShellStyle.color(.textSecondary))
                .frame(width: 18, height: side).contentShape(Rectangle())
                .onDrag(beginDrag) { Text(Lf("rules.card.dragPreview", index + 1, L(action.type.titleKey))).font(.system(size: 13)).borderedBox(hPad: 10, vPad: 6) }
                .accessibilityElement().labeled(Lf("rules.card.dragHandle", index + 1))
            squareMenu("ellipsis", label: Lf("rules.card.more", index + 1), side: side) { moveButtons }
            squareBtn("plus.square.on.square", label: L("rules.builder.duplicateAction"), side: side) { updateCard { $0.duplicateAction($1) } }
            squareBtn("trash", label: L("rules.builder.deleteAction"), delete: true) { updateCard { $0.removeAction($1) } }
                .disabled(!(session.document?.canRemoveAction ?? false))
        }
    }
    private var noticeBadge: some View {
        let hasErr = notices.contains(where: \.isError), tint = hasErr ? Palette.failureColor : Palette.pendingColor
        return Button { ui.showsNotices = true } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: hasErr ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 15)).foregroundStyle(tint).frame(width: 26, height: BuilderDropdownLabel<EmptyView>.height)
                Text(verbatim: String(notices.count)).font(.system(size: 9, weight: .bold).monospacedDigit())
                    .foregroundStyle(.white).padding(.horizontal, 4).background(Capsule().fill(tint)).offset(x: 2, y: 3)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain).labeled(Lf(hasErr ? "rules.card.errorCount" : "rules.card.noticeCount", index + 1, notices.count), help: notices.map { L($0.textKey) }.joined(separator: "\n"))
        .popover(isPresented: $ui.showsNotices, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(notices.enumerated()), id: \.offset) { _, n in
                    let kind = L(n.isError ? "rules.card.noticeKind.error" : "rules.card.noticeKind.warning")
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: n.isError ? "xmark.octagon.fill" : "exclamationmark.triangle.fill").foregroundStyle(n.isError ? Palette.failureColor : Palette.pendingColor)
                        Text(L(n.textKey)).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }.accessibilityElement(children: .combine).accessibilityLabel(Lf("rules.card.noticeItem", kind, L(n.textKey)))
                }
            }.padding(12).frame(width: 340, alignment: .leading)
        }
    }
    @ViewBuilder private var moveButtons: some View {
        Button(L("rules.list.moveUp")) { move(-1) }.disabled(index == 0)
        Button(L("rules.list.moveDown")) { move(1) }.disabled(index >= count - 1)
    }
    private func move(_ delta: Int) { if index + delta >= 0, index + delta < count { updateCard { $0.moveAction($1, by: delta) } } }
    private var hintRow: some View {
        Button { ui.showsHint.toggle() } label: {
            HStack(alignment: .top, spacing: 4) {
                Image(systemName: ui.showsHint ? "chevron.down" : "chevron.right").font(.caption2).frame(width: 10, height: 14)
                Text(L(action.type.hintKey)).font(.caption).lineLimit(ui.showsHint ? nil : 1).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: ui.showsHint)
                Spacer(minLength: 0)
            }.foregroundStyle(ShellStyle.color(.textSecondary)).padding(.horizontal, 8).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: ShellStyle.cornerRadius).fill(ShellStyle.color(.sidebar))).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(L(action.type.hintKey)).accessibilityValue(L(ui.showsHint ? "rules.card.hint.expanded" : "rules.card.hint.collapsed"))
    }
    private var stopRow: some View {
        let stop = RuleBuilderPresentation.stopProcessing(for: action), hintKey = RuleBuilderPresentation.stopProcessingHintKey(for: action)
        return HStack(spacing: 6) {
            Toggle(L("rules.builder.stop"), isOn: bind({ stop.isOn }, { action.isFinal = $0 })).toggleStyle(.checkbox).font(.system(size: 13)).disabled(stop.isLocked)
            Button { ui.showsStopHint.toggle() } label: { Image(systemName: "info.circle").font(.system(size: 11)).foregroundStyle(ShellStyle.color(.textSecondary)) }
                .buttonStyle(.plain).labeled(L(hintKey))
                .popover(isPresented: $ui.showsStopHint, arrowEdge: .bottom) { Text(L(hintKey)).font(.callout).fixedSize(horizontal: false, vertical: true).padding(12).frame(width: 280, alignment: .leading) }
            Spacer(minLength: 8)
            if let key = state.labelKey {
                Text(L(key)).font(.caption.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Capsule().fill(Palette.pendingColor.opacity(0.2))).foregroundStyle(state == .final ? Palette.pendingColor : .secondary)
            }
        }
    }
    @ViewBuilder private func parameters(_ d: ActionEditorDescriptor) -> some View {
        switch action.type {
        case .modifyURL, .modifyQuery, .editRequestHeaders, .editResponseHeaders, .editRequestCookies, .editResponseCookies,
             .rewriteRequestBody, .rewriteResponseBody, .rewriteStatus, .delay, .comment, .magicString: editForm(d)
        case .mapRemote: mapRemoteForm
        case .requestBreakpoint, .responseBreakpoint:
            if let key = d.legacyNoteKey { helpCaption(L(key)) }
            if !session.liveBreakpoints { statusLabel(L("rules.breakpoint.unavailable"), symbol: "info.circle", tint: .secondary, font: .caption) }
        case .returnFile: returnFileForm
        case .returnDirectory: returnDirectoryForm
        case .returnHandwritten: handwrittenForm
        case .returnPreset: presetForm(d)
        case .mark: markForm(d)
        case .closeConnectionGraceful, .closeConnectionReset, .returnConnectTunnel, .noDecrypt, .hide: EmptyView()
        }
    }
    private func editForm(_ d: ActionEditorDescriptor) -> some View {
        let fields = action.editFields
        return VStack(alignment: .leading, spacing: 8) {
            if !d.modes.isEmpty {
                HStack(spacing: 8) {
                    let items = d.modes.map { BuilderMenuItem(id: $0.id, title: $0.title, isSelected: $0.id == d.selectedMode) }
                    BuilderMenuDropdown(label: actionFieldLabel(index: index, "rules.form.method"),
                                        title: items.first(where: \.isSelected)?.title ?? "", groups: [items]) { action.setMode($0) }.frame(width: RuleBuilderMetrics.modeDropdownWidth(d))
                    if case .singleLine(let suggests) = d.find { findBox(d, suggests: suggests, multiline: false) }
                }
            }
            if d.showsStreamJSONPath {
                SuggestionTextField(text: $action.body.streamJSONPath, placeholder: L("rules.bodyOperation.streamReplace.jsonPathPlaceholder"),
                                    accessibilityLabel: actionFieldLabel(index: index, "rules.bodyOperation.streamReplace.jsonPath"), source: nil) {
                    if !action.body.streamJSONPath.isEmpty { clearButton { action.body.streamJSONPath = "" } }
                }.font(.system(size: 12, design: .monospaced)).autocorrectionDisabled().frame(maxWidth: .infinity)
                issueLine(.bodyStreamJSONPath)
            }
            if d.find == .multiLine { findBox(d, suggests: false, multiline: true) }
            editValueControl(d)
            if d.showsBodyScope {
                let scopes = [BodyReplaceScope.all, .first].map { BuilderDropdown.Option(value: $0, title: L($0 == .all ? "rules.rewriteBody.scope.all" : "rules.rewriteBody.scope.first")) }
                BuilderDropdown(label: L("rules.rewriteBody.scope"), options: scopes, selection: $action.body.scope)
                    .frame(width: RuleBuilderMetrics.fixedChoiceWidth(minimum: 190, titles: scopes.map(\.title)))
            }
            if d.showsIncludeLocalResponses { Toggle(L("rules.rewriteStatus.includeLocal"), isOn: $action.status.includeLocalResponses) }
            if d.showsURLPreserveCredentials { Toggle(L("rules.mapRemote.credentials"), isOn: $action.url.preserveCredentials) }
            issueLines([fields.key, fields.find, fields.value, fields.list])
            if action.type == .delay { helpCaption(L("rules.delay.help")) }
            if action.type == .rewriteResponseBody, action.body.mode == .streamReplace { helpCaption(L("rules.bodyOperation.streamReplace.help")) }
            if action.type == .magicString {
                helpCaption(L("rules.magicString.help"))
                if ui.offersReturnFile {
                    outlineBtn(L("rules.action.convertToReturnFile"), icon: "doc.badge.arrow.up") {
                        let id = action.id
                        ui.converting = true
                        Task { @MainActor in
                            await session.convertMagicStringToReturnFile(forAction: id)
                            ui.converting = false
                        }
                    }.disabled(ui.converting || session.importState == .importing)
                }
            }
        }.task(id: action.type == .magicString ? action.valueText : "") { ui.offersReturnFile = action.type == .magicString && d.offersReturnFile }
    }
    @ViewBuilder private func findBox(_ d: ActionEditorDescriptor, suggests: Bool, multiline: Bool) -> some View {
        let label = actionFieldLabel(index: index, "rules.rewriteBody.find"), ph = L("rules.rewriteBody.find")
        let toggle = caseToggle(action.matchCase, helpKey: "rules.builder.caseSensitive") { action.matchCase.toggle() }
        if multiline {
            actionMultilineField(placeholder: ph, label: label, text: $action.findText) { if d.showsValueCase { toggle } }
        } else {
            SuggestionTextField(text: $action.findText, placeholder: ph, accessibilityLabel: label,
                                source: suggests ? .forAction(action.type, name: action.keyText, role: .values, store: store) : nil) {
                if !action.findText.isEmpty { clearButton { action.findText = "" } }
                if d.showsValueCase { toggle }
            }.frame(minWidth: 80, maxWidth: .infinity)
        }
    }
    @ViewBuilder private func editValueControl(_ d: ActionEditorDescriptor) -> some View {
        switch d.value {
        case .none: EmptyView()
        case .line(let ph):
            let key = action.type == .rewriteStatus ? "rules.rewriteStatus.status" : action.type == .delay ? "rules.delay.milliseconds" : "rules.headers.value"
            SuggestionTextField(text: $action.valueText, placeholder: ph, accessibilityLabel: actionFieldLabel(index: index, key), source: nil) {
                if !action.valueText.isEmpty { clearButton { action.valueText = "" } }
            }.frame(maxWidth: action.type == .delay ? 220 : .infinity)
        case .bigEditor:
            let langs = d.languages.map { BuilderMenuItem(id: $0.id, title: $0.title, isSelected: $0.id == d.selectedLanguage) }
            VStack(alignment: .trailing, spacing: 6) {
                BuilderMenuDropdown(label: actionFieldLabel(index: index, "rules.action.language"),
                                    title: langs.first(where: \.isSelected)?.title ?? "", groups: [langs]) { action.setEditorLanguage($0) }.frame(width: RuleBuilderMetrics.languageDropdownWidth(d))
                codeBox($action.valueText, minHeight: 140, maxHeight: 320, isInvalid: issues[action.editFields.value ?? .bodyReplacement] != nil,
                        a11y: actionFieldLabel(index: index, "rules.headers.value"))
            }
        case .multiLine, .multiLineReplace:
            let ph = if case .multiLineReplace(let p) = d.value { p } else { L("rules.magicString.placeholder") }
            actionMultilineField(placeholder: ph, label: actionFieldLabel(index: index, "rules.headers.value"), text: $action.valueText) {
                if !action.valueText.isEmpty { clearButton { action.valueText = "" } }
            }
        }
    }
    private var mapRemoteForm: some View {
        let r = action.remote
        let pathChoices = [RemotePathChoice.preserve, .replace].map { BuilderDropdown.Option(value: $0, title: L($0 == .preserve ? "rules.mapRemote.preserve" : "rules.mapRemote.replace")) }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                BuilderDropdown(label: L("rules.mapRemote.scheme"), options: [RuleTargetScheme.http, .https].map { .init(value: $0, title: $0.rawValue) },
                                selection: $action.remote.targetScheme).frame(width: 100)
                actionTextField(L("rules.mapRemote.host"), text: $action.remote.targetHost)
                actionTextField(L("rules.mapRemote.port"), text: $action.remote.targetPort).frame(width: 80)
            }
            issueLines([.targetScheme, .targetHost, .targetPort])
            HStack(spacing: 8) {
                BuilderDropdown(label: L("rules.mapRemote.path"), options: pathChoices, selection: $action.remote.pathChoice)
                    .frame(width: RuleBuilderMetrics.fixedChoiceWidth(minimum: 170, titles: pathChoices.map(\.title)))
                if r.pathChoice == .replace { actionTextField(L("rules.mapRemote.replace"), text: $action.remote.replacementPath, mono: true) }
            }
            issueLine(.targetPath)
            if let preview = r.preview {
                LabeledContent(L("rules.mapRemote.preview")) {
                    Text(r.pathChoice == .preserve ? Lf("rules.mapRemote.previewPreserving", preview) : preview).font(.body.monospaced()).textSelection(.enabled)
                }
            }
            Toggle(L("rules.mapRemote.credentials"), isOn: $action.remote.preserveCredentials)
            helpCaption(Lf("rules.mapRemote.credentialsHelp", r.preview ?? r.targetHost))
            helpCaption(L("rules.mapRemote.firstMapWins"))
        }
    }
    @ViewBuilder private func responseHeaderRows(_ rows: Binding<[HeaderFieldRow]>) -> some View {
        Text(L("rules.mapLocal.headers")).font(.subheadline)
        ForEach(rows) { $row in
            let id = row.id, idx = rows.wrappedValue.firstIndex { $0.id == id } ?? 0
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    actionTextField(L("rules.headers.name"), text: $row.name, mono: true)
                    actionTextField(L("rules.headers.value"), text: $row.value, mono: true)
                    HStack(spacing: 2) {
                        Button(L("rules.list.moveUp"), systemImage: "chevron.up") { rows.wrappedValue.swapAt(idx, idx - 1) }.disabled(idx == 0)
                        Button(L("rules.list.moveDown"), systemImage: "chevron.down") { rows.wrappedValue.swapAt(idx, idx + 1) }.disabled(idx >= rows.wrappedValue.count - 1)
                        Button(L("rules.headers.removeRow"), systemImage: "minus.circle") { rows.wrappedValue.removeAll { $0.id == id } }
                    }.labelStyle(.iconOnly).buttonStyle(.borderless)
                }
                issueLine(.headerRow(id))
            }
        }
        outlineBtn(L("rules.mapLocal.addHeader"), icon: "plus") { rows.wrappedValue.append(HeaderFieldRow(name: "", value: "")) }
    }
    private var returnFileForm: some View {
        let hasExtraIssue = issues[.status] != nil || issues.keys.contains { if case .headerRow = $0 { true } else { false } }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if session.importState == .importing, ui.importTask != nil {
                    ProgressView().controlSize(.small).accessibilityLabel(L("rules.mapLocal.importing"))
                    Text(L("rules.mapLocal.importing")).foregroundStyle(.secondary)
                    outlineBtn(L("rules.mapLocal.cancelImport")) { ui.importTask?.cancel() }
                } else {
                    outlineBtn(L("rules.action.browse")) { Task { if let url = await AppPanel.openAsync() { startFileImport(url) } } }.disabled(session.importState == .importing)
                    if let asset = action.file.asset {
                        Image(systemName: "doc").foregroundStyle(ShellStyle.color(.textSecondary)).accessibilityHidden(true)
                        Text(asset.displayName.isEmpty ? L("rules.mapLocal.unknownAsset") : asset.displayName).font(.system(size: 13)).lineLimit(1).truncationMode(.middle)
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(ShellStyle.color(.success)).labeled(L("rules.mapLocal.fileReady"))
                    } else { Text(L("rules.mapLocal.noFile")).font(.system(size: 13)).foregroundStyle(.secondary) }
                    Spacer(minLength: 0)
                }
            }
            issueLine(.file)
            if case .failed(let error) = session.importState { helpCaption(error.message(), tint: Palette.failureColor) }
            DisclosureGroup(isExpanded: bind({ ui.showsMoreFile || hasExtraIssue }, { ui.showsMoreFile = $0 })) {
                VStack(alignment: .leading, spacing: 8) {
                    if let asset = action.file.asset, asset.importedAt != .distantPast {
                        helpCaption(Lf("rules.mapLocal.assetDetails", Formatting.size(Int(asset.size)), formatDate(asset.importedAt, format: "yyyyMMMd HHmm")))
                    }
                    if !session.reusableAssets.isEmpty {
                        Menu(L("rules.mapLocal.reuse")) {
                            ForEach(session.reusableAssets) { asset in
                                Button(asset.displayName.isEmpty ? L("rules.mapLocal.unknownAsset") : asset.displayName) { action.file.asset = asset }
                            }
                        }.fixedSize()
                    }
                    helpCaption(L("rules.mapLocal.copyHelp"))
                    actionTextField(L("rules.mapLocal.status"), text: $action.file.status).frame(maxWidth: 160)
                    issueLine(.status)
                    responseHeaderRows($action.file.headers)
                }.padding(.top, 6)
            } label: { Text(L("rules.action.moreOptions")).font(.system(size: 13)) }
        }.dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first(where: \.isFileURL), session.importState != .importing else { return false }
            startFileImport(url)
            return true
        }
    }
    private func startFileImport(_ url: URL) {
        let id = action.id
        ui.importTask?.cancel()
        ui.importTask = Task { @MainActor in
            guard !Task.isCancelled else { return }
            await session.importFile(url, forAction: id)
            ui.importTask = nil
        }
    }
    @ViewBuilder private var returnDirectoryForm: some View {
        let missingChoices = [MissingFilePolicy.notFound, .network].map { BuilderDropdown.Option(value: $0, title: L($0.titleKey)) }
        LabeledContent(L("rules.mapLocalDirectory.directory")) {
            if action.directory.bookmark != nil { Text(action.directory.displayName).lineLimit(1).truncationMode(.middle) }
            else { Text(L("rules.mapLocalDirectory.noDirectory")).foregroundStyle(.secondary) }
        }
        issueLine(.directory)
        HStack {
            outlineBtn(L("rules.mapLocalDirectory.choose")) {
                let id = action.id
                Task { if let url = await AppPanel.openAsync(files: false, dirs: true) { await session.chooseDirectory(url, forAction: id) } }
            }.disabled(session.importState == .importing)
            if session.importState == .importing { ProgressView().controlSize(.small).accessibilityLabel(L("rules.mapLocal.importing")) }
        }
        if case .failed(let error) = session.importState { helpCaption(error.message(), tint: Palette.failureColor) }
        helpCaption(L("rules.mapLocalDirectory.liveHelp"))
        actionTextField(L("rules.returnDirectory.prefix"), text: $action.directoryPrefix, mono: true)
        issueLine(.directoryPrefix)
        helpCaption(L("rules.mapLocalDirectory.prefixHelp"))
        Toggle(L("rules.mapLocalDirectory.servesIndex"), isOn: $action.directory.servesIndex)
        BuilderDropdown(label: L("rules.mapLocalDirectory.missing"), options: missingChoices, selection: $action.directory.missing)
            .frame(width: RuleBuilderMetrics.fixedChoiceWidth(minimum: 220, titles: missingChoices.map(\.title)))
        responseHeaderRows($action.directory.headers)
    }
    private var handwrittenForm: some View {
        let limit = session.limits.handwrittenResponseBytes
        return VStack(alignment: .leading, spacing: 6) {
            codeBox($action.handwrittenText, minHeight: 120, maxHeight: 280, isInvalid: issues[.handwritten] != nil, a11y: actionFieldLabel(index: index, "rules.handwritten.label"))
            Text(Lf("rules.handwritten.counter", HandwrittenCounter.bytes(action.handwrittenText), limit)).font(.caption.monospacedDigit())
                .foregroundStyle(HandwrittenCounter.isOver(action.handwrittenText, limit: limit) ? Palette.failureColor : .secondary)
            issueLine(.handwritten)
        }
    }
    private func presetForm(_ d: ActionEditorDescriptor) -> some View {
        let groups = d.presetGroups.map { $0.map { BuilderMenuItem(id: $0.id, title: $0.title, isSelected: $0.preset == action.preset) } }, curTitle = L(action.preset.titleKey)
        return VStack(alignment: .leading, spacing: 8) {
            BuilderMenuDropdown(label: actionFieldLabel(index: index, "rules.preset.label"),
                                title: groups.joined().first(where: \.isSelected)?.title ?? curTitle, groups: groups) {
                if let p = PresetResponse.Preset(rawValue: $0) { action.preset = p }
            }.frame(width: RuleBuilderMetrics.presetDropdownWidth(d, current: curTitle))
            if d.showsPresetLocation {
                HStack(spacing: 8) {
                    Text(L("rules.preset.location")).font(.system(size: 13))
                    actionTextField(L("rules.preset.location"), text: $action.presetLocation, mono: true)
                }
                issueLine(.presetLocation)
            }
            if d.showsPresetChallenge { fieldWithIssue("rules.preset.challenge", $action.presetChallenge, .presetChallenge) }
            if d.showsPresetBody { fieldWithIssue("rules.preset.body", $action.presetBody, .presetBody, multiline: true) }
        }
    }
    @ViewBuilder private func fieldWithIssue(_ key: String, _ text: Binding<String>, _ issue: ActionField, multiline: Bool = false) -> some View {
        actionTextField(L(key), text: text, mono: true, multiline: multiline)
        issueLine(issue)
    }
    private func markForm(_ d: ActionEditorDescriptor) -> some View {
        let mark = action.mark
        let bg = markPicker(0, "rules.builder.background", choices: d.backgroundChoices, selected: mark.backgroundChoice) { action.mark.setBackground($0) }
        let fg = markPicker(1, "rules.builder.textColor", choices: d.foregroundChoices, selected: mark.foregroundChoice) { action.mark.setForeground($0) }
        func painted(_ c: MarkColorChoice, _ stored: String?) -> Color? {
            [.unchanged, .themeDefault].contains(c) ? nil : stored.map { Color(nsColor: MarkPalette.swatch(forHex: $0)).opacity(MarkColorCatalog.opacity(of: c)) }
        }
        let sample = Text(mark.text.isEmpty ? L("rules.builder.sampleText") : mark.text)
            .font(.system(size: 13)).lineLimit(1).padding(.horizontal, 8).padding(.vertical, 2)
            .foregroundStyle(painted(mark.foregroundChoice, mark.foreground) ?? ShellStyle.color(.textPrimary))
            .background(RoundedRectangle(cornerRadius: 3).fill(painted(mark.backgroundChoice, mark.background) ?? .clear))
            .accessibilityLabel(L("rules.builder.sampleText"))
        return VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    bg
                    fg
                    Spacer(minLength: 8)
                    sample
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) { bg }
                    HStack(spacing: 8) { fg }
                    sample
                }
            }
            issueLines([.markColor, .markForeground])
            if d.showsMarkText {
                actionTextField(L("rules.mark.text"), text: $action.mark.text)
                issueLine(.markText)
            }
        }
    }
    @ViewBuilder private func markPicker(_ slot: Int, _ key: String, choices: [MarkColorChoice], selected: MarkColorChoice, choose: @escaping (MarkColorChoice) -> Void) -> some View {
        let title = MarkColorCatalog.title(of: selected)
        Text(L(key)).font(.system(size: 13)).fixedSize()
        Button { ui.openMarkPicker = ui.openMarkPicker == slot ? nil : slot } label: { BuilderDropdownLabel(title: title) { markSwatch(selected) } }
            .buttonStyle(.plain).accessibilityLabel(actionFieldLabel(index: index, key)).accessibilityValue(title).frame(width: Self.markDropdownWidth)
            .popover(isPresented: bind({ ui.openMarkPicker == slot }, { if !$0, ui.openMarkPicker == slot { ui.openMarkPicker = nil } }), arrowEdge: .bottom) {
                vScroll(spacing: 0) {
                    ForEach(Array(choices.enumerated()), id: \.offset) { idx, c in
                        if idx == 2 { Divider().padding(.vertical, 3) }
                        let rowTitle = MarkColorCatalog.title(of: c)
                        popoverRow(rowTitle, selected: c == selected, action: {
                            ui.openMarkPicker = nil
                            choose(c)
                        }) { markSwatch(c) }.accessibilityLabel(rowTitle).accessibilityAddTraits(c == selected ? .isSelected : [])
                    }
                }.padding(4).frame(width: RuleBuilderMetrics.markListWidth(), height: 360)
            }
    }
    private func markSwatch(_ choice: MarkColorChoice, side: CGFloat = 16) -> some View {
        Group {
            switch choice {
            case .unchanged:
                ZStack {
                    Rectangle().fill(.white)
                    Path { p in
                        p.move(to: .zero)
                        p.addLine(to: CGPoint(x: 0, y: side))
                        p.addLine(to: CGPoint(x: side, y: side))
                        p.closeSubpath()
                    }.fill(.black)
                }
            case .themeDefault: Image(systemName: "circle.lefthalf.filled").font(.system(size: side - 2)).foregroundStyle(ShellStyle.color(.textSecondary))
            case .entry(let id):
                if let e = MarkColorCatalog.entry(id: id) { Rectangle().fill(Color(nsColor: MarkPalette.swatch(forHex: e.stored)).opacity(e.opacity)) }
                else { Rectangle().fill(.clear) }
            case .custom(let hex): Rectangle().fill(Color(nsColor: MarkPalette.swatch(forHex: hex)))
            }
        }.frame(width: side, height: side).clipShape(RoundedRectangle(cornerRadius: 3))
            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(ShellStyle.color(.separator), lineWidth: 1)).accessibilityHidden(true)
    }
}
