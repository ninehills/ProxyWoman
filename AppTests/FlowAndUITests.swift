import AppCore
import AppKit
import FlowStore
import Foundation
import Localization
import SwiftUI
import Testing
@testable import ProxyWoman

@MainActor private func allViews<T: NSView>(_ type: T.Type, in v: NSView) -> [T] {
    ((v as? T).map { [$0] } ?? []) + v.subviews.flatMap { allViews(type, in: $0) }
}

@MainActor private func hostView<V: View>(_ v: V, width: CGFloat = 640, height: CGFloat = 120) -> (NSHostingView<some View>, NSWindow) {
    let host = NSHostingView(rootView: v.frame(width: width, height: height))
    let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled], backing: .buffered, defer: true)
    win.contentView = host
    host.layoutSubtreeIfNeeded()
    return (host, win)
}

@MainActor @Suite(.productionChinese) struct FlowListModelTests {
    @Test func hiddenPausedRuleMatchesAndSourceBar() {
        func flow(_ id: Int, method: String = "GET", hidden: Bool = false) -> Flow {
            var f = Flow(id: id, scheme: "https", method: method, host: "example.com", port: 443, path: method == "CONNECT" ? "" : "/\(id)")
            f.isHidden = hidden
            return f
        }
        func make(_ ids: [Int] = []) -> FlowListModel {
            let m = FlowListModel(store: FlowStore(bodyDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
            if !ids.isEmpty { m.apply(FlowChange(cleared: false, upserted: ids.map { flow($0) })) }
            return m
        }
        let m = make()
        m.apply(FlowChange(cleared: false, upserted: [flow(1), flow(2, hidden: true), flow(3)]))
        #expect(m.visible.map(\.id) == [1, 3] && m.shownFlow(id: 2) == nil && m.hiddenCount == 1)
        m.selectedID = 1
        m.apply(FlowChange(cleared: false, upserted: [flow(1, hidden: true)]))
        #expect(m.selectedID == nil)
        m.filter.source = .hidden
        m.selectedID = 2
        m.apply(FlowChange(cleared: false, upserted: [flow(4)]))
        #expect(m.selectedID == 2)
        m.filter.source = .any
        m.apply(FlowChange(cleared: false, upserted: [flow(5)]))
        #expect(m.selectedID == nil)
        let auto = make()
        auto.autoSelectsLatest = true
        auto.apply(FlowChange(cleared: false, upserted: [flow(1), flow(2), flow(3, hidden: true)]))
        var prefs = Preferences()
        let hs = FlowTableStyle(prefs)
        prefs.showCommentColumn = true
        #expect(auto.selectedID == 2 && hs != FlowTableStyle(prefs) && FlowTableStyle(prefs).showsCommentColumn)

        let p = make(Array(1...24))
        p.pausedFlowIDs = [4, 2]
        let rev = p.revision
        p.pausedFlowIDs = [4, 2]
        #expect(p.displayed.prefix(3).map(\.id) == [4, 2, 1] && p.displayedRow(ofID: 4) == 0 && p.revision == rev)
        p.selectedID = 5
        p.pausedFlowIDs = [9]
        #expect(p.selectedID == 5 && p.displayed.first?.id == 9)
        var seed: UInt64 = 0x2545F4914F6CDD1D
        for _ in 0..<25 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            p.pausedFlowIDs = (0..<(Int(seed >> 33) % 9)).map { _ in seed = seed &* 6364136223846793005 &+ 1442695040888963407
                return 1 + Int(seed >> 33) % 30 }
            let rows = p.displayed.map(\.id)
            for id in 0...31 { #expect(p.displayedRow(ofID: id) == rows.firstIndex(of: id)) }
        }
        p.selectEarliestPaused(of: [7, 9])
        p.selectEarliestPaused(of: [])
        #expect(p.selectedID == 7)

        let rm = make([1, 2, 3, 4])
        rm.showRuleMatches(ids: [1, 4, 4, 99])
        rm.apply(FlowChange(cleared: false, upserted: [flow(5)]))
        #expect(rm.visible.map(\.id) == [1, 4])
        rm.clearRuleMatches()
        #expect(rm.filter.ids == nil && rm.visible.count == 5)
        let sb = make(), c = flow(2, method: "CONNECT"), h = flow(3, hidden: true), pl = flow(1)
        sb.apply(FlowChange(cleared: false, upserted: [pl, c, h]))
        #expect(sb.sourceTally == SourceBarTally.recount([pl, c, h]) && sb.sourceTally.undecryptedCount == 1 && sb.sourceTally.hiddenCount == 1)
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)), .productionChinese) struct FlowTableAndUITests {
    @Test func columnsRowsWidgetsFocusAndBottomBar() throws {
        let zh = Localizer(bundle: L10n.bundle, preferredLanguages: ["zh-Hans"]), en = Localizer(bundle: L10n.bundle, preferredLanguages: ["en"])
        for col in FlowTableView.Column.allCases {
            #expect(col.headerWidth(in: zh) == col.width && col.makeTableColumn().width == col.width)
            #expect(col.widthFollowsTitle ? col.headerWidth(in: en) >= col.width && TextMeasure.width(col.title(in: en), size: 12) + 24 <= col.headerWidth(in: en) : col.headerWidth(in: en) == col.width)
        }
        var marked = Flow(id: 1, scheme: "https", method: "GET", host: "example.com", port: 443, path: "/")
        let row = MarkedRowView()
        row.apply(marked)
        #expect(row.markFill == nil && row.toolTip == nil)
        marked.comment = "c"
        marked.manualMark = FlowMark(background: "#FF3B30", source: .manual)
        row.apply(marked)
        #expect(row.markFill != nil && row.toolTip == FlowAnnotationPresentation.tooltip(for: marked))
        row.apply(nil)
        #expect(row.markFill == nil && row.toolTip == nil)

        var clears = 0
        let own = ColorPanelOwnership { clears += 1 }, a = own.claim(), b = own.claim()
        #expect(!own.release(a) && own.release(b) && clears == 1 && !own.release(b))
        #expect(MainWindowLocator.isMainWindowIdentifier("main") && MainWindowLocator.isMainWindowIdentifier("main-AppWindow-1") && !MainWindowLocator.isMainWindowIdentifier("mainx"))
        #expect(MainWindowLocator.isReusable(isVisible: true, isMiniaturized: false) && !MainWindowLocator.isReusable(isVisible: false, isMiniaturized: false))
        #expect(ToolBarMenuAnchor.popUpLocation(in: NSRect(x: 5, y: 7, width: 24, height: 20), isFlipped: true) == NSPoint(x: 5, y: 27))
        #expect(ToolBarMenuAnchor.popUpLocation(in: NSRect(x: 5, y: 7, width: 24, height: 20), isFlipped: false) == NSPoint(x: 5, y: 7))

        let res = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App/Resources", isDirectory: true)
        func bundle(_ names: [String]) throws -> Bundle {
            let d = FileManager.default.temporaryDirectory.appendingPathComponent("mbi-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            for n in names { try FileManager.default.copyItem(at: res.appendingPathComponent(n), to: d.appendingPathComponent(n)) }
            guard let b = Bundle(path: d.path) else { throw FixtureTimeout(what: "bundle") }
            return b
        }
        #expect(MenuBarIconImage.templateImage(bundle: try bundle([])) == nil)
        let img = try #require(MenuBarIconImage.templateImage(bundle: try bundle(["menubar-diamond.png", "menubar-diamond@2x.png"])))
        #expect(img.isTemplate && img.representations.map(\.pixelsWide).sorted() == [18, 36])

        final class Box { var text = "https://a.test/" }
        let box = Box(), (h1, w1) = hostView(BreakpointFieldRow(title: "URL", text: Binding(get: { box.text }, set: { box.text = $0 }), monospaced: true), width: 520, height: 120)
        let f1 = try #require(allViews(NSTextField.self, in: h1).filter(\.isEditable).first)
        #expect(f1.isEnabled && f1.isBezeled && w1.makeFirstResponder(f1))
        let ed = try #require(f1.currentEditor())
        ed.selectedRange = NSRange(location: ed.string.count, length: 0)
        ed.insertText("x")
        #expect(box.text == "https://a.test/x" && allViews(NSTextField.self, in: hostView(BreakpointFieldRow(title: "M", text: .constant("m"), isEditable: false)).0).first { $0.stringValue == "m" }?.isEnabled == false)
        struct HdrHarness: View { @State var row = HeaderFieldRow(name: "X-A", value: "1")
            var body: some View { BreakpointHeaderEditRow(row: $row) {} } }
        #expect(allViews(NSTextField.self, in: hostView(HdrHarness()).0).filter(\.isEditable).map(\.stringValue) == ["X-A", "1"])

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        let content = NSView(frame: win.frame), tbl = NSTableView(), other = NSTableView(), fld = NSTextField(string: "a"), anchor = ToolTableKeyMonitorView()
        win.contentView = content
        let s1 = NSScrollView(frame: NSRect(x: 0, y: 40, width: 280, height: 250)), s2 = NSScrollView(frame: NSRect(x: 300, y: 40, width: 280, height: 250))
        for (sc, tv) in [(s1, tbl), (s2, other)] { tv.addTableColumn(NSTableColumn(identifier: .init("c")))
            sc.documentView = tv
            content.addSubview(sc) }
        fld.frame = NSRect(x: 10, y: 5, width: 200, height: 24)
        content.addSubview(fld)
        anchor.frame = s1.frame
        content.addSubview(anchor, positioned: .below, relativeTo: s1)
        var log: [String] = []
        anchor.actions = ToolTableActions(new: { log.append("n") }, edit: { log.append("e") }, delete: { log.append("d") }, duplicate: { log.append("dup") }, toggleEnabled: { log.append("t") })
        func kp(_ c: UInt16, _ ch: String, _ m: NSEvent.ModifierFlags) -> ToolKeyPress {
            ToolKeyPress(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: m, timestamp: 0, windowNumber: 0, context: nil, characters: ch, charactersIgnoringModifiers: ch, isARepeat: false, keyCode: c)!)
        }
        #expect(win.makeFirstResponder(tbl) && [kp(45, "n", .command), kp(36, "\r", .command), kp(51, "\u{7f}", .command), kp(2, "d", .command), kp(49, " ", [])].allSatisfy { anchor.route($0, from: win) } && log == ["n", "e", "d", "dup", "t"])
        #expect(win.makeFirstResponder(fld) && !anchor.route(kp(45, "n", .command), from: win) && win.makeFirstResponder(other) && !anchor.route(kp(45, "n", .command), from: win))

        struct SkelBar: View {
            @State var enabled: Bool
            @State var filter: ToolListFilter
            let canRemove: Bool, showsMore: Bool
            var body: some View {
                ToolWindowSkeleton(enableTitle: "E", isEnabled: $enabled, description: "d", order: "o", legend: [.new], actions: ToolTableActions(new: {}), top: { EmptyView() }, content: { List { Text("r") } },
                                   bottom: { ToolWindowBottomBar(removeLabel: "R", canRemove: canRemove, remove: {}, helpParagraphs: ["a"], filter: $filter, showsMore: showsMore, add: { ToolBarAddButton(label: "A", action: {}) }, more: { Button("C") {} }) })
            }
        }
        for (e, o) in [(false, false), (true, true)] {
            let h = hostView(SkelBar(enabled: e, filter: ToolListFilter(onlyEnabled: o), canRemove: e, showsMore: e), width: 700, height: 360).0
            let btns = allViews(NSButton.self, in: h).sorted { $0.convert($0.bounds, to: h).minX < $1.convert($1.bounds, to: h).minX }
            let boxes = btns.filter { $0.frame.width <= 20 && $0.frame.height <= 20 && abs($0.frame.width - ToolBarSymbol.target) > 1 }.sorted { $0.convert($0.bounds, to: h).minY < $1.convert($1.bounds, to: h).minY }
            let syms = btns.filter { !($0 is NSPopUpButton) && $0.frame.width <= 40 && $0.frame.height >= 20 }
            #expect(boxes.count == 2 && boxes[0].state == (e ? .on : .off) && boxes[1].state == (o ? .on : .off) && syms.count == 3 && syms.map(\.isEnabled) == [true, e, true])
            if e {
                let more = try #require(btns.compactMap { $0 as? NSPopUpButton }.first)
                let symR = syms.map { $0.convert($0.bounds, to: h).maxX }.max() ?? 0, moreL = more.convert(more.bounds, to: h).minX
                let others = btns.filter { !($0 is NSPopUpButton) && !syms.contains($0) && !boxes.prefix(1).contains($0) }
                let hasFilter = others.count == 2 || (others.count == 1 && allViews(NSView.self, in: h).contains { v in !(v is NSButton) && v.frame.width >= 20 && v.frame.height >= 16 && v.convert(v.bounds, to: h).minX > symR && v.convert(v.bounds, to: h).maxX < moreL })
                #expect(more.title == L10n.string("toolWindow.bar.more") && more.isEnabled && hasFilter)
            } else { #expect(btns.allSatisfy { !($0 is NSPopUpButton) }) }
        }
        var ran: [String] = []
        let menu = ToolBarMenu.make([ToolBarMenuItem(title: "M", systemImage: "doc") { ran.append("m") }, ToolBarMenuItem(title: "B", systemImage: nil) { ran.append("b") }])
        menu.performActionForItem(at: 1)
        menu.performActionForItem(at: 0)
        #expect(menu.items.map { $0.image != nil } == [true, false] && ran == ["b", "m"])
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)), .productionChinese) struct RuleEditorWindowTests {
    @MainActor private final class Log { var discards = 0, saves = 0, prompts: [RuleEditorWindowPresentation.ClosePrompt] = [], gate: CheckedContinuation<Void, Never>? }
    @MainActor private final class Orig: NSObject, NSWindowDelegate { var moved = 0
        func windowDidMove(_ n: Notification) { moved += 1 }
        func windowShouldClose(_ s: NSWindow) -> Bool { false } }
    private static func win(defer d: Bool = false) -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: d)
        w.isReleasedWhenClosed = false
        return w
    }
    @Test func closeGuardAndWindowChrome() async throws {
        func install(_ d: RuleEditorSession.CloseDecision, ans: RuleEditorCloseGuard.Answer?, log: Log, w: NSWindow = Self.win(), hold: Bool = false) -> (NSWindow, RuleEditorCloseGuard) {
            (w, RuleEditorCloseGuard.install(on: w, decide: { d }, discard: { log.discards += 1 },
                                             requestSave: { log.saves += 1
                                                 if hold { await withCheckedContinuation { log.gate = $0 } } },
                                             ask: { p, _, reply in log.prompts.append(p)
                                                 if let ans { reply(ans) } }, requiresVisibleWindow: false)!)
        }
        let l1 = Log(), (_, g1) = install(.closeNow, ans: nil, log: l1)
        g1.requestClose()
        #expect(l1.discards == 1 && !g1.isActive)
        let l2 = Log(), (_, g2) = install(.askSave(name: "x"), ans: .save, log: l2, hold: true)
        g2.requestClose()
        while l2.gate == nil { await Task.yield() }
        g2.requestClose()
        #expect(l2.saves == 1 && l2.prompts.count == 1 && g2.asking)
        l2.gate?.resume()
        while g2.asking { await Task.yield() }

        let orig = Orig(), w4 = Self.win(), btn = try #require(w4.standardWindowButton(.closeButton)), (ot, oa) = (btn.target, btn.action), l4 = Log()
        w4.delegate = orig
        let (_, g4) = install(.askSave(name: "x"), ans: .cancel, log: l4, w: w4)
        NotificationCenter.default.post(name: NSWindow.didMoveNotification, object: w4)
        btn.performClick(nil)
        w4.performClose(nil)
        let kw = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: w4.windowNumber, context: nil, characters: "w", charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13)!
        #expect(w4.delegate === orig && g4.handleKeyDown(kw) == nil && orig.moved == 1 && l4.prompts.count == 3)
        w4.close()
        #expect(btn.target === ot && btn.action == oa && RuleEditorCloseGuard.installed(on: w4) == nil && RuleEditorCloseGuard.install(on: Self.win(), decide: { .closeNow }, discard: {}, requestSave: {}) == nil)
        let before = RuleEditorCloseGuard.activeMonitorCount
        autoreleasepool { _ = install(.closeNow, ans: nil, log: Log(), w: Self.win(defer: true)) }
        let (a1, ans1) = RuleEditorCloseGuard.makeAlert(RuleEditorWindowPresentation.closePrompt(.askSave(name: "x"))!)
        let (a2, ans2) = RuleEditorCloseGuard.makeAlert(RuleEditorWindowPresentation.closePrompt(.askDiscardOnly)!)
        #expect(RuleEditorCloseGuard.activeMonitorCount == before && ans1 == [.save, .dontSave, .cancel] && a1.buttons[1].keyEquivalent == "d" && ans2 == [.dontSave, .cancel] && a2.buttons[0].keyEquivalent == "\r")

        let wc = Self.win(defer: true)
        #expect(RuleEditorWindowChrome.apply(to: wc) && !RuleEditorWindowChrome.apply(to: wc) && RuleEditorWindowChrome.isIntact(wc))
        final class Clock { var now: TimeInterval = 0 }
        let clk = Clock(), w3 = Self.win(defer: true)
        var logs: [String] = []
        let k3 = RuleEditorWindowChrome.ChromeKeeper(window: w3, log: { logs.append($0) }, now: { clk.now }), cached = w3.toolbar
        for n in RuleEditorWindowChrome.ChromeKeeper.notificationNames {
            w3.titleVisibility = .visible
            w3.toolbar = nil
            NotificationCenter.default.post(name: n, object: w3)
            #expect(RuleEditorWindowChrome.isIntact(w3) && w3.toolbar === cached)
            clk.now += 3
            try await Task.sleep(for: .milliseconds(15))
        }
        let w4c = Self.win(defer: true), k4 = RuleEditorWindowChrome.ChromeKeeper(window: w4c, log: { logs.append($0) })
        for _ in 0..<5 { w4c.titleVisibility = .visible
            NotificationCenter.default.post(name: NSWindow.didUpdateNotification, object: w4c)
            try await Task.sleep(for: .milliseconds(15)) }
        #expect(k4.repairCount == 3 && k4.gaveUp && logs.contains { $0.contains("giving up") })
        withExtendedLifetime((orig, k3, k4)) {}
    }
}
