import AppCore
import AppKit
import CertKit
import Darwin
import FlowStore
import Foundation
import Localization
import MCPKit
import MCPWire
import Observation
import os
import ProxyCore
import RulesEngine
import SwiftUI
import SystemProxy
import UniformTypeIdentifiers

enum AppInfo {
    static let name = "ProxyWoman", bundleID = "dev.pwapp.mac", defaultPort = 9090
    static let repositoryURL = URL(string: "https://github.com/gzldc/ProxyWoman")
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
}

func L(_ key: String) -> String { L10n.string(key) }
func Lf(_ key: String, _ args: CVarArg...) -> String { L10n.localizer.format(key, arguments: args) }
@MainActor func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}
@MainActor func bind<T>(_ get: @escaping @MainActor () -> T, _ set: @escaping @MainActor (T) -> Void) -> Binding<T> { Binding(get: get, set: set) }
@MainActor func bindPresent(_ isPresent: @escaping @MainActor () -> Bool, dismiss: @escaping @MainActor () -> Void = {}) -> Binding<Bool> {
    Binding(get: isPresent, set: { if !$0 { dismiss() } })
}
@MainActor func bindMember<T: Hashable & Sendable>(_ item: T, in set: Binding<Set<T>>) -> Binding<Bool> {
    Binding(get: { set.wrappedValue.contains(item) }, set: { if $0 { set.wrappedValue.insert(item) } else { set.wrappedValue.remove(item) } })
}

@main
struct ProxyWomanApp: App {
    nonisolated static let mainWindowID = "main"
    static let ruleEditorWindowID = "rule-editor"
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    var body: some Scene {
        let m = delegate.model
        Window(AppInfo.name, id: Self.mainWindowID) { MainWindow(appModel: m, flowList: delegate.flowList) }
            .commands { AppCommands(appModel: m, flowList: delegate.flowList) }
            .defaultSize(width: 1440, height: 820).windowToolbarStyle(.unified(showsTitle: false))
        Window(L("rules.editor2.title.edit"), id: Self.ruleEditorWindowID) {
            RuleEditorWindow(session: m.ruleEditorSession, store: m.store, flowList: delegate.flowList, limits: { m.currentRulesLimits })
        }.defaultSize(width: 1350, height: 750)
        MenuBarExtra(isInserted: bind({ m.settings.preferences.showMenuBarIcon }, { if m.settings.preferences.showMenuBarIcon != $0 { m.settings.preferences.showMenuBarIcon = $0 } })) {
            MenuBarContent(model: m)
        } label: { MenuBarIconLabel() }
        Settings { SettingsWindow(appModel: m) }.windowResizability(.contentMinSize)
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    let model: AppModel
    let flowList: FlowListModel
    init(model: AppModel, flowList: FlowListModel) {
        (self.model, self.flowList) = (model, flowList)
        super.init()
    }
    override convenience init() {
        ProcessFileDescriptorLimit.raiseIfNeeded()
        switch AppRuntime.startupForThisProcess() {
        case .run(let runtime):
            let model = AppModel(runtime: runtime)
            self.init(model: model, flowList: FlowListModel(store: model.store, breakpoints: model.breakpointClient))
        case .refuse(let refusal):
            FileHandle.standardError.write(Data((refusal.message + "\n").utf8))
            exit(refusal.exitCode)
        }
    }
    func applicationWillFinishLaunching(_ notification: Notification) { model.followThemePreference() }
    func applicationDidFinishLaunching(_ notification: Notification) { Task { await model.launch() } }
    func applicationDidBecomeActive(_ notification: Notification) { model.refreshTrust() }
    func applicationWillTerminate(_ notification: Notification) { model.shutdown() }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.takeRestartForTermination() || !model.settings.preferences.alertOnQuit || !model.isSystemProxyEnabled { return .terminateNow }
        let res = AppPanel.alert(title: L("proxyWomanApp.quitRestoresProxy"), message: Lf("app.quit.confirmation", AppInfo.name),
                                 style: .informational, buttons: [L("proxyWomanApp.quit"), L("common.cancel")])
        return res == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }
}

struct TrustOperations: Sendable {
    var isTrusted: @Sendable (CertificateAuthority) -> Bool
    var install, remove: @Sendable ([UInt8]) throws -> Void
    static let system = Self(isTrusted: { TrustManager.isTrusted(ca: $0) },
                             install: { try TrustManager.installAndTrust(rootDER: $0) }, remove: { try TrustManager.removeTrust(rootDER: $0) })
}

protocol SettingsStorage: AnyObject {
    func integer(forKey defaultName: String) -> Int
    func bool(forKey defaultName: String) -> Bool
    func data(forKey defaultName: String) -> Data?
    func stringArray(forKey defaultName: String) -> [String]?
    func set(_ value: Any?, forKey defaultName: String)
}
extension UserDefaults: SettingsStorage {}

final class InMemorySettingsStorage: SettingsStorage {
    private var values: [String: Any] = [:]
    func integer(forKey defaultName: String) -> Int { values[defaultName] as? Int ?? 0 }
    func bool(forKey defaultName: String) -> Bool { values[defaultName] as? Bool ?? false }
    func data(forKey defaultName: String) -> Data? { values[defaultName] as? Data }
    func stringArray(forKey defaultName: String) -> [String]? { values[defaultName] as? [String] }
    func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
}

struct LaunchRefusal: Error, Equatable {
    let rejection: IsolatedLaunch.Rejection
    var exitCode: Int32 { IsolatedLaunch.refusalExitCode }
    var message: String { Lf("isolatedMode.rejected", rejection.rawValue) }
}

@MainActor struct AppRuntime {
    enum Startup { case run(AppRuntime), refuse(LaunchRefusal) }
    let layout: AppStorageLayout
    let settingsStorage: any SettingsStorage
    let systemProxyRunner: (any CommandRunner)?
    let trust: TrustOperations?
    let isolated: IsolatedLaunch?
    var listenPort: Int? { isolated?.port }
    static func resolve(
        arguments: [String], environment: [String: String], bundleIdentifier: String?, temporaryDirectories: [URL], home: URL,
        standardLayout: () -> AppStorageLayout = { .standard(appName: AppInfo.name) }, standardDefaults: UserDefaults = .standard,
        commandRunner: any CommandRunner = ProcessCommandRunner(), trust: TrustOperations = .system
    ) throws -> AppRuntime {
        let ctx = IsolatedLaunch.Context(arguments: arguments, environment: environment, bundleIdentifier: bundleIdentifier,
                                         officialBundleIdentifier: AppInfo.bundleID, temporaryDirectories: temporaryDirectories, home: home)
        if let isolated = try IsolatedLaunch.parse(ctx) {
            return Self(layout: .isolated(root: isolated.root, appName: AppInfo.name), settingsStorage: InMemorySettingsStorage(),
                        systemProxyRunner: nil, trust: nil, isolated: isolated)
        }
        return Self(layout: standardLayout(), settingsStorage: standardDefaults, systemProxyRunner: commandRunner, trust: trust, isolated: nil)
    }
    static func startup(
        arguments: [String], environment: [String: String], bundleIdentifier: String?, temporaryDirectories: [URL], home: URL,
        standardLayout: () -> AppStorageLayout = { .standard(appName: AppInfo.name) }, standardDefaults: UserDefaults = .standard,
        commandRunner: any CommandRunner = ProcessCommandRunner(), trust: TrustOperations = .system
    ) -> Startup {
        do {
            return .run(try resolve(arguments: arguments, environment: environment, bundleIdentifier: bundleIdentifier, temporaryDirectories: temporaryDirectories,
                                    home: home, standardLayout: standardLayout, standardDefaults: standardDefaults, commandRunner: commandRunner, trust: trust))
        } catch let rejection as IsolatedLaunch.Rejection { return .refuse(LaunchRefusal(rejection: rejection)) }
        catch { preconditionFailure("resolve throws only IsolatedLaunch.Rejection: \(error)") }
    }
    static func startupForThisProcess() -> Startup {
        startup(arguments: CommandLine.arguments, environment: ProcessInfo.processInfo.environment, bundleIdentifier: Bundle.main.bundleIdentifier,
                temporaryDirectories: [FileManager.default.temporaryDirectory, URL(fileURLWithPath: "/private/tmp", isDirectory: true)],
                home: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true))
    }
}

@MainActor @Observable final class AppSettings {
    nonisolated static let restartResumeWindow: TimeInterval = 120
    @ObservationIgnored private let defaults: any SettingsStorage
    @ObservationIgnored private var keepsNewerTrafficPolicy = false
    var port: Int { didSet { defaults.set(port, forKey: "port") } }
    var decryption: DecryptionPolicy { didSet { saveJSON(decryption, "decryption") } }
    var passthroughHosts: Set<String> { didSet { defaults.set(passthroughHosts.sorted(), forKey: "passthroughHosts") } }
    var preferences: Preferences { didSet { saveJSON(preferences, "preferences") } }
    var mcp: MCPSettings { didSet { saveJSON(mcp, "mcp") } }
    var rulesUpgradeBannerDismissed: Bool { didSet { defaults.set(rulesUpgradeBannerDismissed, forKey: "rulesUpgradeBannerDismissed") } }
    var trafficPolicy: TrafficPolicy {
        didSet {
            let encoded = TrafficPolicyStorage.encode(trafficPolicy)
            if let data = encoded.legacy { defaults.set(data, forKey: "trafficPolicy") }
            if !keepsNewerTrafficPolicy { defaults.set(encoded.extended, forKey: "trafficPolicy.extended") }
        }
    }
    init(defaults: any SettingsStorage = UserDefaults.standard) {
        self.defaults = defaults
        let storedPort = defaults.integer(forKey: "port")
        port = (1...65535).contains(storedPort) ? storedPort : AppInfo.defaultPort
        decryption = Self.loadJSON(defaults, "decryption") ?? DecryptionPolicy()
        passthroughHosts = Set(defaults.stringArray(forKey: "passthroughHosts") ?? [])
        preferences = Self.loadJSON(defaults, "preferences") ?? Preferences()
        let stored = TrafficPolicyStorage.load(legacy: defaults.data(forKey: "trafficPolicy"), extended: defaults.data(forKey: "trafficPolicy.extended"))
        (keepsNewerTrafficPolicy, trafficPolicy) = (stored.keepsExtended, stored.policy)
        mcp = Self.loadJSON(defaults, "mcp") ?? MCPSettings()
        rulesUpgradeBannerDismissed = defaults.bool(forKey: "rulesUpgradeBannerDismissed")
    }
    func markResumeSystemProxyAfterRestart(_ on: Bool, now: Date = Date()) { defaults.set(on ? Int(now.timeIntervalSince1970) : nil, forKey: "resumeSystemProxyAfterRestart") }
    func takeResumeSystemProxyAfterRestart(now: Date = Date()) -> Bool {
        let started = defaults.integer(forKey: "resumeSystemProxyAfterRestart")
        guard started != 0 else { return false }
        defaults.set(nil, forKey: "resumeSystemProxyAfterRestart")
        let age = now.timeIntervalSince1970 - TimeInterval(started)
        return age >= -5 && age <= Self.restartResumeWindow
    }
    private func saveJSON<T: Encodable>(_ value: T, _ key: String) { if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) } }
    private static func loadJSON<T: Decodable>(_ defaults: any SettingsStorage, _ key: String) -> T? { defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) } }
}

struct AppRelauncher {
    enum Failure: Error {
        case notAnAppBundle(path: String), helperFailed(detail: String)
        var reason: String {
            switch self {
            case .notAnAppBundle(let path): Lf("appModel.restartFailed.notBundle", path)
            case .helperFailed(let detail): Lf("appModel.restartFailed.helper", detail)
            }
        }
    }
    var launch: () throws -> () -> Void
    static let maximumWait: TimeInterval = 600, pollInterval: TimeInterval = 0.2, forwardedEnvironment = ["CFFIXED_USER_HOME"]
    static let script = """
        n=0
        while kill -0 "$1" 2>/dev/null; do
            n=$((n+1))
            [ "$n" -gt \(Int(maximumWait / pollInterval)) ] && exit 0
            sleep \(pollInterval)
        done
        shift
        exec /usr/bin/open "$@"
        """
    static func openArguments(bundlePath: String, environment: [String: String], launchArguments: [String]) -> [String] {
        var args = ["-n"]
        for name in forwardedEnvironment { if let v = environment[name] { args += ["--env", "\(name)=\(v)"] } }
        return args + [bundlePath] + (launchArguments.isEmpty ? [] : ["--args"] + launchArguments)
    }
    static func helperArguments(pid: Int32, openArguments: [String]) -> [String] { ["-c", script, "sh", String(pid)] + openArguments }
    static var system: AppRelauncher {
        AppRelauncher {
            let bundlePath = Bundle.main.bundlePath
            guard bundlePath.hasSuffix(".app") else { throw Failure.notAnAppBundle(path: bundlePath) }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = helperArguments(pid: ProcessInfo.processInfo.processIdentifier,
                                          openArguments: openArguments(bundlePath: bundlePath, environment: ProcessInfo.processInfo.environment, launchArguments: Array(CommandLine.arguments.dropFirst())))
            (p.standardInput, p.standardOutput, p.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice, FileHandle.nullDevice)
            do { try p.run() } catch { throw Failure.helperFailed(detail: error.localizedDescription) }
            return { if p.isRunning { p.terminate() } }
        }
    }
}

@MainActor enum AppPanel {
    static func openModal(types: [UTType] = [], files: Bool = true, dirs: Bool = false) -> URL? { runModal(makeOpen(nil, types, files, dirs, true)) }
    static func openAsync(title: String? = nil, types: [UTType] = [], files: Bool = true, dirs: Bool = false, aliases: Bool = false) async -> URL? {
        await runAsync(makeOpen(title, types, files, dirs, aliases))
    }
    static func saveModal(types: [UTType], name: String) -> URL? { runModal(makeSave(nil, types, name)) }
    static func saveAsync(title: String? = nil, types: [UTType], name: String) async -> URL? { await runAsync(makeSave(title, types, name)) }
    @discardableResult static func alert(title: String, message: String, style: NSAlert.Style = .warning, buttons: [String]) -> NSApplication.ModalResponse {
        let a = NSAlert()
        (a.alertStyle, a.messageText, a.informativeText) = (style, title, message)
        buttons.forEach { a.addButton(withTitle: $0) }
        return a.runModal()
    }
    private static func runModal(_ p: NSSavePanel) -> URL? { p.runModal() == .OK ? p.url : nil }
    private static func runAsync(_ p: NSSavePanel) async -> URL? { await withCheckedContinuation { c in p.begin { c.resume(returning: $0 == .OK ? p.url : nil) } } }
    private static func makeOpen(_ title: String?, _ types: [UTType], _ files: Bool, _ dirs: Bool, _ aliases: Bool) -> NSOpenPanel {
        let p = NSOpenPanel()
        if let title { p.title = title }
        if !types.isEmpty { p.allowedContentTypes = types }
        (p.canChooseFiles, p.canChooseDirectories, p.canCreateDirectories, p.allowsMultipleSelection, p.resolvesAliases) = (files, dirs, false, false, aliases)
        return p
    }
    private static func makeSave(_ title: String?, _ types: [UTType], _ name: String) -> NSSavePanel {
        let p = NSSavePanel()
        if let title { p.title = title }
        if !types.isEmpty { p.allowedContentTypes = types }
        (p.canCreateDirectories, p.nameFieldStringValue) = (true, name)
        return p
    }
}

@MainActor @Observable final class AppIconCache {
    static let shared = AppIconCache(), didLoadIcon = Notification.Name("AppIconCache.didLoadIcon")
    private var icons: [String: NSImage] = [:]
    @ObservationIgnored private var bundles: [String: String?] = [:]
    @ObservationIgnored private var loading: Set<String> = []
    @ObservationIgnored let genericIcon = NSWorkspace.shared.icon(for: .unixExecutable)
    private nonisolated static let pointSize = NSSize(width: 32, height: 32)
    func icon(forExecutable path: String?) -> NSImage {
        guard let path else { return genericIcon }
        let bundle = bundles[path] ?? {
            let found = AppBundlePath.outermostApp(ofExecutable: path)
            bundles[path] = found
            return found
        }()
        guard let bundle else { return genericIcon }
        if let icon = icons[bundle] { return icon }
        if loading.insert(bundle).inserted {
            Task {
                let size = Self.pointSize
                let image = await Task.detached(priority: .utility) {
                    var rect = CGRect(origin: .zero, size: CGSize(width: size.width * 2, height: size.height * 2))
                    return NSWorkspace.shared.icon(forFile: bundle).cgImage(forProposedRect: &rect, context: nil, hints: nil)
                }.value
                loading.remove(bundle)
                icons[bundle] = image.map { NSImage(cgImage: $0, size: Self.pointSize) } ?? genericIcon
                NotificationCenter.default.post(name: Self.didLoadIcon, object: self)
            }
        }
        return genericIcon
    }
}

@MainActor @Observable final class ResourceMonitor {
    private(set) var residentBytes: Int?
    private(set) var rate = ThroughputMeter.Rate.zero
    @ObservationIgnored private var meter = ThroughputMeter()
    func run(trafficTotals: () -> TrafficTotals) async {
        meter = ThroughputMeter()
        while !Task.isCancelled {
            let t = trafficTotals()
            rate = meter.sample(up: t.bytesUp, down: t.bytesDown, at: ProcessInfo.processInfo.systemUptime)
            var info = mach_task_basic_info()
            var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
            let ok = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) }
            }
            residentBytes = ok == KERN_SUCCESS ? Int(info.resident_size) : nil
            try? await Task.sleep(for: .seconds(1))
        }
    }
}

@MainActor enum MenuBarIconImage {
    static let resourceName = "menubar-diamond", pointSize = NSSize(width: 18, height: 18), shared: NSImage? = templateImage()
    static func templateImage(bundle: Bundle = .main) -> NSImage? {
        func rep(_ name: String) -> NSBitmapImageRep? {
            bundle.url(forResource: name, withExtension: "png").flatMap { try? Data(contentsOf: $0) }.flatMap(NSBitmapImageRep.init(data:))
        }
        guard let base = rep(resourceName) else { return nil }
        let image = NSImage(size: pointSize)
        for r in [base, rep("\(resourceName)@2x")].compactMap({ $0 }) {
            r.size = pointSize
            image.addRepresentation(r)
        }
        image.isTemplate = true
        return image
    }
}

struct MenuBarIconLabel: View {
    var body: some View {
        if let image = MenuBarIconImage.shared { Image(nsImage: image).accessibilityLabel(AppInfo.name) }
        else { Label(AppInfo.name, systemImage: "network") }
    }
}

@MainActor final class ColorPanelOwnership {
    static let shared = ColorPanelOwnership {
        NSColorPanel.shared.setTarget(nil)
        NSColorPanel.shared.setAction(nil)
    }
    private var current = 0
    private let clear: () -> Void
    init(clear: @escaping () -> Void) { self.clear = clear }
    func claim() -> Int {
        current += 1
        return current
    }
    @discardableResult func release(_ token: Int) -> Bool {
        guard token == current else { return false }
        current += 1
        clear()
        return true
    }
}

enum CommentPrompt {
    enum Result: Equatable { case save(String), clear, cancel }
    @MainActor static func run(current: String?) -> Result {
        let alert = NSAlert(), field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        (alert.messageText, alert.informativeText, field.stringValue) = (L("comment.prompt.title"), L("comment.prompt.message"), current ?? "")
        field.setAccessibilityLabel(L("comment.prompt.title"))
        for key in ["comment.prompt.save", "common.cancel"] + (current != nil ? ["comment.prompt.clear"] : []) { alert.addButton(withTitle: L(key)) }
        (alert.accessoryView, alert.window.initialFirstResponder) = (field, field)
        return switch alert.runModal() {
        case .alertFirstButtonReturn: .save(field.stringValue)
        case .alertThirdButtonReturn where current != nil: .clear
        default: .cancel
        }
    }
}

@MainActor enum MainWindowLocator {
    nonisolated static func isMainWindowIdentifier(_ raw: String?) -> Bool {
        raw.map { $0 == ProxyWomanApp.mainWindowID || $0.hasPrefix("\(ProxyWomanApp.mainWindowID)-") } ?? false
    }
    nonisolated static func isReusable(isVisible: Bool, isMiniaturized: Bool) -> Bool { isVisible || isMiniaturized }
    static func bringToFront(openWindow: OpenWindowAction) {
        if let w = NSApp.windows.first(where: { isMainWindowIdentifier($0.identifier?.rawValue) }), isReusable(isVisible: w.isVisible, isMiniaturized: w.isMiniaturized) {
            if w.isMiniaturized { w.deminiaturize(nil) }
            w.makeKeyAndOrderFront(nil)
        } else { openWindow(id: ProxyWomanApp.mainWindowID) }
        NSApp.activate()
    }
}

struct ToolBarMenuItem: Identifiable {
    let id = UUID()
    let title: String
    var systemImage: String?
    var image: NSImage?
    var isEnabled = true, isSeparator = false, isNote = false
    var state: NSControl.StateValue = .off
    var toolTip: String?
    var children: [ToolBarMenuItem] = []
    var action: () -> Void = {}
    static var separator: Self { Self(title: "", isSeparator: true) }
    static func note(_ title: String) -> Self { Self(title: title, isNote: true) }
}

@MainActor enum ToolBarMenu {
    private final class Target: NSObject {
        let action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        @objc func fire() { action() }
    }
    @discardableResult static func make(_ items: [ToolBarMenuItem], into existing: NSMenu? = nil) -> NSMenu {
        let menu = existing ?? NSMenu()
        menu.removeAllItems()
        menu.autoenablesItems = false
        for item in items {
            if item.isSeparator {
                menu.addItem(.separator())
                continue
            }
            let entry = NSMenuItem(title: item.title, action: nil, keyEquivalent: "")
            if item.isNote {
                (entry.isEnabled, entry.indentationLevel) = (false, 1)
                entry.attributedTitle = NSAttributedString(string: item.title, attributes: [.font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.secondaryLabelColor])
            } else {
                if !item.children.isEmpty { entry.submenu = make(item.children) }
                else {
                    let target = Target(item.action)
                    (entry.action, entry.target, entry.representedObject) = (#selector(Target.fire), target, target)
                }
                (entry.isEnabled, entry.state, entry.toolTip) = (item.isEnabled, item.state, item.toolTip)
                entry.image = item.image ?? item.systemImage.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
            }
            menu.addItem(entry)
        }
        return menu
    }
}

enum ToolBarMenuAnchor {
    static func popUpLocation(in bounds: NSRect, isFlipped: Bool) -> NSPoint { NSPoint(x: bounds.minX, y: isFlipped ? bounds.maxY : bounds.minY) }
}

struct RepeatSheetRequest: Identifiable {
    let id = UUID()
    let model: RepeatRunModel
}

@MainActor @Observable final class AppModel {
    static let breakpointsAreLive = true
    enum RetryableStartFailure: Equatable { case portUnavailable, spoolBusy }
    enum SystemProxyConfirmation { case installCertificate, enableAnyway, cancel }
    private struct RuntimeState {
        let server: ProxyServer
        let conditionBodyBytesLock: OSAllocatedUnfairLock<Int>
        let systemProxy: SystemProxyCoordinator?
        let trust: TrustOperations?
        let portBindRetryPolicy: PortBindRetryPolicy
        let isCATemporary: Bool
        var lastOriginalProxySettings: [ServiceProxySnapshot]?
        var ownPorts: ClosedRange<Int>
        var configuredPort: Int
        var portRetryTask, serverWork: Task<Void, Never>?
        var portRetryGeneration: UInt64 = 0
        var pendingSystemProxyAfterRetry = false, hasLaunched = false, isSwitchingSystemProxy = false
        var desiredSystemProxy: Bool?
        var signalSources: [DispatchSourceSignal] = []
        var cancelRelaunch: (() -> Void)?
    }

    let webSocketHub: WebSocketInvalidationHub
    let store: FlowStore
    let flowAnnotations: FlowAnnotationCommands
    let rulesLimits: RulesLimits
    let managedAssets: ManagedAssetStore
    let rulesRepository: RuleRepository
    let ruleHits: RuleHitsModel
    let rulesEditor: RulesEditorModel
    let rulePackClient: RulePackClient
    let rulePackImporter: RulePackImporter
    let ruleEditorSession: RuleEditorSession
    let shell: MainShellModel
    let rulesTab = RulesTabState()
    let rulesSwitch: GlobalRulesSwitch
    let breakpointQueue: BreakpointQueueModel
    let breakpointClient: ProxyBreakpointClient
    let composeClient: ProxyComposeClient
    let composeFiles: ManagedComposeFiles
    let composeWorkspace: ComposeWorkspaceModel
    let trafficTools: TrafficToolsModel
    let patternHealth = PatternHealthMonitor()
    let executeRunner: ExecuteRunner
    let trafficToolsNavigation = TrafficToolsNavigation()
    let mcp: MCPController
    let ca: CertificateAuthority
    let caStore: CAStore
    let passthrough: PassthroughRegistry
    let listenHost: String
    let isolatedRoot: URL?

    var settings: AppSettings
    var pendingRepeat: RepeatSheetRequest?
    var isConfirmingSystemProxy = false
    var showsAdvancedProxySettings = false
    var settingsPage: SettingsPage = .general
    var certificateHighlightID: UUID?
    private(set) var listeningPort: Int?
    private(set) var isStarting = true
    private(set) var isRetryingPortBind = false
    private(set) var isSystemProxyEnabled = false
    private(set) var isCATrusted = false
    private(set) var isRestarting = false
    private(set) var isRecording: Bool
    private(set) var portError: String?
    private(set) var lastError: String?
    private(set) var lastNotice: String?
    private(set) var upstreamProxyDescription = L("appModel.upstreamUnread")
    @ObservationIgnored private var rt: RuntimeState

    private var portFallbackCount: Int { isolatedRoot == nil && settings.preferences.autoSelectAvailablePort ? 9 : 0 }
    var showsRulesUpgradeBanner: Bool { rulesEditor.hasUnreadUpgradeNotice && !settings.rulesUpgradeBannerDismissed }
    var acquireBody: @Sendable (BodyRef) throws -> HTTPBodyReadLease { { [store] in try store.acquireBody($0) } }
    var currentRulesLimits: RulesLimits {
        var l = rulesLimits
        l.conditionBodyBytes = settings.preferences.conditionBodyBytes
        return l
    }

    init(runtime: AppRuntime, portBindRetryPolicy: PortBindRetryPolicy = .standard) {
        let settings = AppSettings(defaults: runtime.settingsStorage), layout = runtime.layout
        (self.settings, isolatedRoot) = (settings, runtime.isolated?.root)
        var limits = RulesLimits()
        limits.conditionBodyBytes = settings.preferences.conditionBodyBytes
        rulesLimits = limits
        let bodyBytesLock = OSAllocatedUnfairLock(initialState: limits.conditionBodyBytes)
        let assets = ManagedAssetStore(directory: layout.ruleAssets, limits: limits, budgets: OwnedFileBudgets(limits: limits))
        managedAssets = assets
        rulesRepository = RuleRepository(directory: layout.rules, assets: assets, limits: limits)
        let hits = rulesRepository.provider.hits
        ruleHits = RuleHitsModel(count: { hits.count($0) }, reset: { hits.reset($0) })
        rulesEditor = RulesEditorModel(repository: rulesRepository, assets: assets, limits: limits, liveBreakpoints: Self.breakpointsAreLive, directoryBookmarking: .live)
        ruleEditorSession = RuleEditorSession(model: rulesEditor)
        shell = MainShellModel(inspector: settings.preferences.inspector) { settings.preferences.inspector = $0 }
        rulePackClient = .live(assets: assets, limits: limits, appVersion: AppInfo.version)
        rulePackImporter = RulePackImporter(model: rulesEditor, client: rulePackClient)
        rulesSwitch = GlobalRulesSwitch(provider: rulesRepository.provider, initial: settings.preferences.rulesEnabled) { settings.preferences.rulesEnabled = $0 }
        let breakpoints = BreakpointCoordinator(limits: limits)
        breakpointClient = ProxyBreakpointClient(coordinator: breakpoints)
        breakpointQueue = BreakpointQueueModel(client: breakpointClient, limits: limits)
        try? FileManager.default.removeItem(at: layout.bodies)
        let store = FlowStore(bodyDirectory: layout.bodies)
        (self.store, flowAnnotations, webSocketHub) = (store, FlowAnnotationCommands(store: store), WebSocketInvalidationHub(store: store))
        let mcpBridge = MCPAppBridge(editor: rulesEditor, rulesSwitch: rulesSwitch)
        let mcpDir = runtime.isolated.map { MCPPaths.isolatedDirectory(root: $0.root) }
            ?? MCPPaths.standardDirectory(applicationSupport: layout.applicationSupport.deletingLastPathComponent(), appName: AppInfo.name)
        mcp = MCPController(directory: mcpDir, createsDirectory: runtime.isolated == nil, app: MCPAppInfo(name: AppInfo.name, version: AppInfo.version), store: store,
                            rules: MCPRulesAdapter(editor: rulesEditor, globalSwitchOn: { [rulesSwitch] in rulesSwitch.isOn }), recording: mcpBridge, statusSource: mcpBridge)
        caStore = CAStore(directory: layout.certificateAuthority)
        var startupError: String?
        let isCATemporary: Bool
        do {
            (ca, isCATemporary) = (try CertificateAuthority.loadOrCreate(store: caStore), false)
        } catch {
            startupError = Lf("appModel.rootReadFailed", caStore.directory.path, String(describing: error))
            do { ca = try CertificateAuthority.generate() } catch { fatalError(Lf("appModel.temporaryRootFailed", String(describing: error))) }
            isCATemporary = true
        }
        passthrough = PassthroughRegistry(hosts: settings.passthroughHosts)
        var config = ProxyConfiguration()
        (config.productName, config.port, config.portFallbackCount) = (AppInfo.name, runtime.isolated?.port ?? settings.port, runtime.isolated == nil && settings.preferences.autoSelectAvailablePort ? 9 : 0)
        (config.decryption, config.recordingEnabled, config.rootCertificatePEM, config.acceptsLANConnections) =
            (settings.decryption, settings.preferences.autoStartRecordingAtLaunch, ca.rootCertificatePEM, runtime.isolated == nil && settings.preferences.allowLANDevices)
        if runtime.isolated != nil { config.listenHost = "127.0.0.1" }
        (isRecording, listenHost) = (config.recordingEnabled, config.listenHost)
        let trafficProvider = TrafficPolicyProvider()
        trafficTools = TrafficToolsModel(provider: trafficProvider, initial: settings.trafficPolicy) { settings.trafficPolicy = $0 }
        let server = ProxyServer(configuration: config, certificateAuthority: ca, store: store, passthrough: passthrough, rules: rulesRepository.provider,
                                 assets: assets, breakpoints: breakpoints, breakpointSpoolDirectory: layout.breakpointSpool, traffic: trafficProvider)
        server.updateConditionBodyBytes(limits.conditionBodyBytes)
        let composeClient = ProxyComposeClient(service: server.compose), composeFiles = ManagedComposeFiles(store: assets)
        (self.composeClient, self.composeFiles) = (composeClient, composeFiles)
        composeWorkspace = ComposeWorkspaceModel { ComposeViewModel(draft: $0, client: composeClient, files: composeFiles, acquireBody: { try store.acquireBody($0) }) }
        let provider = rulesRepository.provider
        executeRunner = ExecuteRunner(store: store, snapshot: { provider.current() }) { [store, assets, limits, bodyBytesLock] in
            var cur = limits
            cur.conditionBodyBytes = bodyBytesLock.withLock { $0 }
            return ExecuteEnvironment(assets: assets, limits: cur, cache: PatternCache(), makeBody: { store.makeManagedBody($0) })
        }
        let sysProxy = runtime.systemProxyRunner.map { SystemProxyCoordinator(controller: SystemProxyController(runner: $0, backupURL: layout.proxyBackup)) }
        rt = RuntimeState(server: server, conditionBodyBytesLock: bodyBytesLock, systemProxy: sysProxy, trust: runtime.trust,
                          portBindRetryPolicy: portBindRetryPolicy, isCATemporary: isCATemporary,
                          ownPorts: Self.ownPorts(from: config.port, fallbackCount: config.portFallbackCount), configuredPort: config.port)
        lastError = startupError ?? runtime.isolated.map { Lf("isolatedMode.active", $0.root.path) }
        breakpointQueue.start()
        passthrough.onChange { [weak self] _ in Task { @MainActor in if let self { self.settings.passthroughHosts = self.passthrough.hosts } } }
        mcpBridge.model = self
    }

    func launch() async {
        guard !rt.hasLaunched else { return }
        rt.hasLaunched = true
        let resumesProxy = settings.takeResumeSystemProxyAfterRestart()
        if let systemProxy = rt.systemProxy {
            rt.signalSources = Self.makeSignalSources(systemProxy: systemProxy, mcp: mcp)
            do { try await systemProxy.run { try $0.recoverIfNeeded() } } catch { lastError = Lf("appModel.restoreFailed", Self.message(for: error)) }
            isSystemProxyEnabled = systemProxy.isEnabledByUs
        }
        refreshTrust()
        await rulesEditor.load()
        await enqueueServerWork { await $0.startServer(chainingThrough: await $0.originalProxySettings()) }
        isStarting = false
        let auto = settings.preferences.autoOverrideSystemProxyAtLaunch
        if Self.shouldEnableSystemProxyAtLaunch(autoOverride: auto, resumeAfterRestart: resumesProxy, isListening: listeningPort != nil, isEnabled: isSystemProxyEnabled) {
            requestSystemProxy(true)
        } else if isRetryingPortBind, Self.shouldEnableSystemProxyAtLaunch(autoOverride: auto, resumeAfterRestart: resumesProxy, isListening: true, isEnabled: isSystemProxyEnabled) {
            rt.pendingSystemProxyAfterRetry = true
        }
        mcp.apply(settings.mcp)
        await rulesEditor.installTemplatesIfNeeded()
        let others = ["en", "zh-Hans"].filter { $0 != L10n.localizer.languageCode }
        await rulesEditor.relocalizeTemplates(others: others.map { DefaultTemplatePresentation(localizer: Localizer(bundle: L10n.bundle, preferredLanguages: [$0])) })
    }

    nonisolated static func shouldEnableSystemProxyAtLaunch(autoOverride: Bool, resumeAfterRestart: Bool, isListening: Bool, isEnabled: Bool) -> Bool {
        (autoOverride || resumeAfterRestart) && isListening && !isEnabled
    }
    func takeRestartForTermination() -> Bool {
        guard isRestarting else { return false }
        (isRestarting, rt.cancelRelaunch) = (false, nil)
        return true
    }
    func restart(using relauncher: AppRelauncher, terminate: () -> Void) {
        guard !isRestarting else { return }
        settings.markResumeSystemProxyAfterRestart(isSystemProxyEnabled)
        do { rt.cancelRelaunch = try relauncher.launch() } catch {
            settings.markResumeSystemProxyAfterRestart(false)
            lastError = Lf("appModel.restartFailed", (error as? AppRelauncher.Failure)?.reason ?? Self.message(for: error))
            return
        }
        isRestarting = true
        terminate()
        if isRestarting {
            let cancel = rt.cancelRelaunch
            (rt.cancelRelaunch, isRestarting) = (nil, false)
            cancel?()
            settings.markResumeSystemProxyAfterRestart(false)
        }
    }
    func setRecording(_ on: Bool) {
        guard on != isRecording else { return }
        isRecording = on
        rt.server.updateConfiguration { $0.recordingEnabled = on }
    }
    func trafficTotals() -> TrafficTotals { rt.server.trafficTotals() }
    func followThemePreference() {
        withObservationTracking {
            let appearance: NSAppearance? = switch settings.preferences.theme {
            case .system: nil case .light: NSAppearance(named: .aqua) case .dark: NSAppearance(named: .darkAqua)
            }
            if NSApp.appearance?.name != appearance?.name { NSApp.appearance = appearance }
        } onChange: { [weak self] in Task { @MainActor in self?.followThemePreference() } }
    }
    func setPort(_ port: Int) async {
        guard (1...65535).contains(port) else {
            (portError, lastError) = (L("appModel.invalidPort"), L("appModel.invalidPort"))
            return
        }
        await enqueueServerWork { await $0.restartServer(on: port) }
    }
    func setDecryptionPolicy(_ policy: DecryptionPolicy) {
        guard policy != settings.decryption else { return }
        settings.decryption = policy
        rt.server.updateConfiguration { [policy] in $0.decryption = policy }
    }
    func setConditionBodyLimitMiB(_ mib: Int) {
        let clamped = Preferences.clampConditionBodyLimitMiB(mib)
        if settings.preferences.conditionBodyLimitMiB != clamped { settings.preferences.conditionBodyLimitMiB = clamped }
        let bytes = settings.preferences.conditionBodyBytes
        if rt.conditionBodyBytesLock.withLock({ cur in
            guard cur != bytes else { return false }
            cur = bytes
            return true
        }) { rt.server.updateConditionBodyBytes(bytes) }
    }
    func setAllowsLANDevices(_ on: Bool) async {
        guard isolatedRoot == nil, settings.preferences.allowLANDevices != on else { return }
        settings.preferences.allowLANDevices = on
        rt.server.updateConfiguration { $0.acceptsLANConnections = on }
        let port = settings.port
        await enqueueServerWork { await $0.restartServer(on: port) }
    }
    func applyUpstreamPreferences() { setUpstream(from: rt.lastOriginalProxySettings, ownPorts: listeningPort.map { $0...$0 } ?? rt.ownPorts) }
    func executeNow(rules: Set<UUID>, selectedIDs: [Int], visibleIDs: [Int], scope: ExecuteFlowScope) {
        let req = ExecuteRequest(rules: rules.isEmpty ? .allEnabled : .items(rules), selectedIDs: selectedIDs, filteredIDs: visibleIDs)
        if executeRunner.runNow(req, scope: scope) == nil,
           let reason = ExecuteNotStartedReason.of(phase: executeRunner.phase, ruleCount: executeRunner.ruleCount, flowCount: executeRunner.flowCount(for: scope))
        { showNotice(reason.text()) }
    }
    func dismissRulesUpgradeBanner() { settings.rulesUpgradeBannerDismissed = true }
    func prepareHTTPSSettings() { settingsPage = .https }
    func showError(_ message: String) { lastError = message }
    func dismissError() { lastError = nil }
    func showNotice(_ message: String) { lastNotice = message }
    func dismissNotice() { lastNotice = nil }
    func prepareCertificateSettings() { (showsAdvancedProxySettings, settingsPage, certificateHighlightID) = (false, .general, UUID()) }
    func prepareAdvancedProxySettings() { (settingsPage, showsAdvancedProxySettings) = (.general, true) }
    func prepareTrafficControl(_ tab: TrafficToolsTab) { (trafficToolsNavigation.tab, settingsPage) = (tab, .trafficControl) }

    nonisolated static func retryableStartFailure(_ error: any Error) -> RetryableStartFailure? {
        if (error as? ProxyServerError) == .portUnavailable { return .portUnavailable }
        if let o = error as? OwnedFileError, o.code == .ioFailure, o.errno == EWOULDBLOCK || o.errno == EAGAIN { return .spoolBusy }
        return nil
    }
    static func startFailureMessage(_ failure: RetryableStartFailure, ports: ClosedRange<Int>, retryingIn delay: Duration?, timedOut: Bool) -> String {
        switch failure {
        case .portUnavailable:
            let single = ports.lowerBound == ports.upperBound, lo = String(ports.lowerBound), hi = String(ports.upperBound)
            if let delay {
                let sec = String(PortBindRetryPolicy.displaySeconds(for: delay))
                return single ? Lf("appModel.portOccupiedRetrying", lo, sec) : Lf("appModel.portsOccupiedRetrying", lo, hi, sec)
            }
            if timedOut { return single ? Lf("appModel.portOccupiedTimedOut", lo) : Lf("appModel.portsOccupiedTimedOut", lo, hi) }
            return single ? Lf("appModel.portOccupied", lo) : Lf("appModel.portsOccupied", lo, hi)
        case .spoolBusy:
            if let delay { return Lf("appModel.spoolBusyRetrying", String(PortBindRetryPolicy.displaySeconds(for: delay))) }
            return L(timedOut ? "appModel.spoolBusyTimedOut" : "appModel.spoolBusy")
        }
    }

    private func enqueueServerWork(_ work: @escaping @MainActor (AppModel) async -> Void) async {
        let prev = rt.serverWork
        let task = Task { @MainActor [weak self] in
            await prev?.value
            if let self { await work(self) }
        }
        rt.serverWork = task
        await task.value
    }
    private func restartServer(on port: Int) async {
        cancelPortRetry()
        let stale = portError
        (rt.pendingSystemProxyAfterRetry, portError, settings.port, rt.configuredPort, listeningPort) = (false, nil, port, port, nil)
        syncPortConfig()
        let original = await originalProxySettings()
        do { try await rt.server.stop() } catch { reportPortError(Lf("appModel.stopFailed", Self.message(for: error))) }
        await startServer(chainingThrough: original)
        let host = listenHost, newPort = listeningPort
        var restored = false
        if let systemProxy = rt.systemProxy {
            do {
                restored = try await systemProxy.run { c in
                    guard c.isEnabledByUs else { return false }
                    if let newPort {
                        try c.enable(host: host, port: newPort)
                        return false
                    }
                    try c.disable()
                    return true
                }
            } catch is SystemProxyCoordinator.Terminating { return }
            catch { reportPortError(Lf("appModel.updateProxyFailed", Self.message(for: error))) }
            isSystemProxyEnabled = systemProxy.isEnabledByUs
        }
        if restored { reportPortError(portError.map { Lf("appModel.errorAndProxyRestored", $0) } ?? L("appModel.proxyRestored")) }
        else if newPort != nil, portError == nil, let stale, lastError == stale { lastError = nil }
    }
    private func syncPortConfig() {
        let fallback = portFallbackCount, port = rt.configuredPort
        rt.ownPorts = Self.ownPorts(from: port, fallbackCount: fallback)
        rt.server.updateConfiguration { ($0.port, $0.portFallbackCount) = (port, fallback) }
    }
    private func startServer(chainingThrough original: [ServiceProxySnapshot]?) async {
        cancelPortRetry()
        let startedAt = ContinuousClock.now
        guard let firstDelay = await tryStart(original: original, failures: 1, elapsed: .zero, isRetry: false) else { return }
        rt.portRetryGeneration &+= 1
        let gen = rt.portRetryGeneration
        isRetryingPortBind = true
        rt.portRetryTask = Task { @MainActor [weak self] in
            var failures = 1, nextDelay: Duration? = firstDelay
            while let delay = nextDelay {
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, !Task.isCancelled, self.rt.portRetryGeneration == gen else { return }
                self.syncPortConfig()
                failures += 1
                nextDelay = await self.tryStart(original: original, failures: failures, elapsed: ContinuousClock.now - startedAt, isRetry: true, gen: gen)
            }
        }
    }
    private func tryStart(original: [ServiceProxySnapshot]?, failures: Int, elapsed: Duration, isRetry: Bool, gen: UInt64? = nil) async -> Duration? {
        setUpstream(from: original, ownPorts: rt.ownPorts)
        do {
            try await rt.server.start()
            if let gen, Task.isCancelled || rt.portRetryGeneration != gen { return nil }
            let stale = portError
            listeningPort = rt.server.boundPort
            if isRetry {
                (isRetryingPortBind, rt.portRetryTask, portError) = (false, nil, nil)
                if let stale, lastError == stale { lastError = nil }
            }
            if let bound = listeningPort { setUpstream(from: original, ownPorts: bound...bound) }
            if isRetry, rt.pendingSystemProxyAfterRetry {
                rt.pendingSystemProxyAfterRetry = false
                if listeningPort != nil, !isSystemProxyEnabled { requestSystemProxy(true) }
            }
            return nil
        } catch {
            if let gen, Task.isCancelled || rt.portRetryGeneration != gen { return nil }
            func finish(_ err: String) -> Duration? {
                if isRetry { (isRetryingPortBind, rt.portRetryTask, rt.pendingSystemProxyAfterRetry) = (false, nil, false) }
                reportPortError(err)
                return nil
            }
            guard let retryable = Self.retryableStartFailure(error) else { return finish(Lf("appModel.startFailed", Self.message(for: error))) }
            guard let delay = rt.portBindRetryPolicy.nextDelay(afterFailures: failures, elapsed: elapsed) else {
                return finish(Self.startFailureMessage(retryable, ports: rt.ownPorts, retryingIn: nil, timedOut: isRetry))
            }
            let msg = Self.startFailureMessage(retryable, ports: rt.ownPorts, retryingIn: delay, timedOut: false)
            if isRetry {
                let prev = portError
                portError = msg
                if let prev, lastError == prev { lastError = msg }
            } else { reportPortError(msg) }
            return delay
        }
    }
    private func reportPortError(_ msg: String) { (portError, lastError) = (msg, msg) }
    private func cancelPortRetry() {
        rt.portRetryGeneration &+= 1
        rt.portRetryTask?.cancel()
        (rt.portRetryTask, isRetryingPortBind) = (nil, false)
    }

    @discardableResult func requestSystemProxy(_ on: Bool) -> Bool {
        guard rt.systemProxy != nil else {
            if on { lastError = L("isolatedMode.systemProxyUnavailable") }
            return false
        }
        if on, !isSystemProxyEnabled, settings.decryption.enabled {
            refreshTrust()
            if !isCATrusted {
                isConfirmingSystemProxy = true
                return true
            }
        }
        Task { await setSystemProxy(on) }
        return false
    }
    func confirmSystemProxy(_ choice: SystemProxyConfirmation) {
        isConfirmingSystemProxy = false
        switch choice {
        case .installCertificate: prepareCertificateSettings()
        case .enableAnyway: Task { await setSystemProxy(true) }
        case .cancel: break
        }
    }
    private func setSystemProxy(_ on: Bool) async {
        (rt.pendingSystemProxyAfterRetry, rt.desiredSystemProxy) = (false, on)
        guard !rt.isSwitchingSystemProxy else { return }
        rt.isSwitchingSystemProxy = true
        defer { (rt.isSwitchingSystemProxy, rt.desiredSystemProxy) = (false, nil) }
        while let desired = rt.desiredSystemProxy, desired != isSystemProxyEnabled {
            if !(await applySystemProxy(desired)), rt.desiredSystemProxy == desired { break }
        }
    }
    private func applySystemProxy(_ on: Bool) async -> Bool {
        guard let systemProxy = rt.systemProxy else { return false }
        var ok = false
        do {
            if on {
                guard let port = listeningPort else {
                    lastError = L("appModel.proxyNotRunning")
                    return false
                }
                let host = listenHost, server = rt.server, prefs = settings.preferences
                let (up, orig) = try await systemProxy.run { c in
                    let orig = try c.originalSettings(), up = Self.upstreamProxy(for: prefs, original: orig, ownPorts: port...port)
                    server.updateConfiguration { $0.upstreamProxy = up }
                    try c.enable(host: host, port: port, bypass: prefs.systemBypassDomains)
                    return (up, orig)
                }
                (rt.lastOriginalProxySettings, upstreamProxyDescription) = (orig, Self.upstreamDescription(up, preferences: prefs, originalKnown: true))
            } else { try await systemProxy.run { try $0.disable() } }
            ok = true
        } catch is SystemProxyCoordinator.Terminating { return false }
        catch { lastError = Lf(on ? "appModel.enableProxyFailed" : "appModel.disableProxyFailed", Self.message(for: error)) }
        isSystemProxyEnabled = systemProxy.isEnabledByUs
        return ok
    }

    func refreshTrust() {
        let trusted = rt.trust?.isTrusted(ca) ?? false
        if isCATrusted != trusted { isCATrusted = trusted }
        rt.server.updateConfiguration { $0.autoPassthroughOnHandshakeFailure = trusted }
    }
    func installCertificate() async { await runTrustOp(requirePersistent: true, errorKey: "appModel.installFailed") { $0.install } }
    func removeCertificateTrust() async { await runTrustOp(requirePersistent: false, errorKey: "appModel.removeTrustFailed") { $0.remove } }
    private func runTrustOp(requirePersistent: Bool, errorKey: String, op: (TrustOperations) -> @Sendable ([UInt8]) throws -> Void) async {
        guard let trust = rt.trust else {
            lastError = L("isolatedMode.trustUnavailable")
            return
        }
        if requirePersistent, rt.isCATemporary {
            lastError = Lf("appModel.rootUnavailable", caStore.directory.path)
            return
        }
        let der = ca.rootCertificateDER, work = op(trust)
        do { try await runBlocking(on: .global(qos: .userInitiated)) { try work(der) } } catch { lastError = Lf(errorKey, Self.message(for: error)) }
        refreshTrust()
    }
    func regenerateCertificateAndRestart(using relauncher: AppRelauncher, terminate: () -> Void) {
        guard !isCATrusted, !rt.isCATemporary else { return }
        do { try caStore.remove() } catch {
            lastError = Lf("certificateBlock.regenerateFailed", String(describing: error))
            return
        }
        restart(using: relauncher, terminate: terminate)
    }
    func revealCertificate() { NSWorkspace.shared.activateFileViewerSelecting([caStore.certificateURL]) }
    func copyCertificatePath() { copyToPasteboard(caStore.certificateURL.path) }
    func exportCertificate() {
        guard let url = AppPanel.saveModal(types: [UTType(filenameExtension: "pem") ?? .data], name: "root-ca.pem") else { return }
        do { try ca.rootCertificatePEM.write(to: url, atomically: true, encoding: .utf8) }
        catch { showError(Lf("certificateActions.exportCertificateFailed", error.localizedDescription)) }
    }
    func installCertificateOnSimulators() {
        dismissNotice()
        let cert = caStore.certificateURL
        Task {
            do {
                let outcome = try await Task.detached(priority: .userInitiated) { try SimulatorCertificateInstaller().install(certificate: cert) }.value
                switch outcome {
                case .noBootedSimulator: showError(L("simulator.noneBooted"))
                case .installed(let devices):
                    let names = devices.map { "\($0.name) (\($0.runtime))" }.joined(separator: L("simulator.listSeparator"))
                    showNotice(Lf(isSystemProxyEnabled ? "simulator.installed" : "simulator.installedTurnOnProxy", names))
                }
            } catch { showError(Lf("simulator.failed", error.localizedDescription)) }
        }
    }
    func confirmAndRemoveCertificateTrust() {
        if AppPanel.alert(title: L("certificateActions.removeTrustQuestion"), message: L("certificateActions.removeTrustExplanation"),
                          buttons: [L("common.cancel"), L("certificateActions.removeTrust")]) == .alertSecondButtonReturn {
            Task { await removeCertificateTrust() }
        }
    }
    func importHAR() {
        guard let url = AppPanel.openModal(types: [UTType(filenameExtension: "har") ?? .json, .json]) else { return }
        dismissNotice()
        let store = store
        Task {
            do {
                let count = try await Task.detached(priority: .userInitiated) { HARImporter.add(try HARImporter.parse(try Data(contentsOf: url)), to: store) }.value
                showNotice(Lf("harImport.done", count, url.lastPathComponent))
            } catch { showError(Lf("harImport.failed", url.lastPathComponent, error.localizedDescription)) }
        }
    }
    func setDecryption(excluded: Bool, for host: String) {
        var policy = settings.decryption
        let norm = HostPattern.normalize(host)
        policy.excludedHosts.removeAll { HostPattern.normalize($0) == norm }
        policy.disabledExcludedHosts.removeAll { HostPattern.normalize($0) == norm }
        if excluded { policy.excludedHosts.append(host) }
        setDecryptionPolicy(policy)
    }

    func beginRepeat(flow: Flow) { if ComposeEntry.replay(flow) == nil { pendingRepeat = RepeatSheetRequest(model: RepeatRunModel(draft: ComposeDraft(from: flow), client: composeClient)) } }
    func canRepeat(flow: Flow?) -> Bool { flow.map { ComposeEntry.replay($0) == nil } ?? false }
    func canSaveResponseAsMock(flow: Flow?) -> Bool { flow.map { rulesEditor.canMutate && responseMockBlockReason(flow: $0) == nil } ?? false }
    func responseMockBlockReason(flow: Flow) -> String? {
        if case .failure(let reason) = ResponseMockExtractor.extract(from: flow, limits: rulesEditor.limits) { return reason.localizedDescription }
        return nil
    }
    func saveResponseAsMock(flow: Flow, openRules: @escaping @MainActor () -> Void, openEditor: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            guard rulesEditor.canMutate else { return }
            if let reason = responseMockBlockReason(flow: flow) {
                showError(reason)
                return
            }
            openRules()
            if let reason = await rulesEditor.beginMockDraft(from: flow, acquireBody: acquireBody, deliver: { [ruleEditorSession] in
                ruleEditorSession.openSeed($0)
                openEditor()
            }) { showError(reason.localizedDescription) }
        }
    }
    func composeDraft(flow: Flow, variant: ComposeRequestVariant) -> ComposeDraft? {
        ComposeEntry.edit(flow, variant: variant) == nil ? ComposeDraft(from: flow, variant: variant) : nil
    }
    @discardableResult func openCompose(_ draft: ComposeDraft, isReplay: Bool) -> ComposeViewModel {
        let model = composeWorkspace.open(draft)
        shell.page = .compose
        Task { @MainActor in
            if isReplay { await model.replayOnOpen() }
            await model.importCapturedBody()
        }
        return model
    }
    func shutdown() {
        cancelPortRetry()
        rt.pendingSystemProxyAfterRetry = false
        let server = rt.server
        Self.runShutdownSequence(
            restoreSystemProxy: { rt.systemProxy?.restoreForTermination() }, stopMCP: { mcp.shutdown() }, stopWebSockets: { webSocketHub.stop() },
            stopServer: {
                let sem = DispatchSemaphore(value: 0)
                Task.detached {
                    try? await server.stop()
                    sem.signal()
                }
                _ = sem.wait(timeout: .now() + 2)
            })
    }
    nonisolated static func runShutdownSequence(restoreSystemProxy: () -> Void, stopMCP: () -> Void, stopWebSockets: () -> Void, stopServer: () -> Void) {
        restoreSystemProxy()
        stopMCP()
        stopWebSockets()
        stopServer()
    }
    nonisolated static func runTerminationSequence(stopMCP: () -> Void, restoreSystemProxy: () -> Void, exit: () -> Void) {
        restoreSystemProxy()
        stopMCP()
        exit()
    }
    private func originalProxySettings() async -> [ServiceProxySnapshot]? {
        guard let systemProxy = rt.systemProxy else { return [] }
        return try? await systemProxy.run { try $0.originalSettings() }
    }
    private func setUpstream(from original: [ServiceProxySnapshot]?, ownPorts: ClosedRange<Int>) {
        if let original { rt.lastOriginalProxySettings = original }
        let up = Self.upstreamProxy(for: settings.preferences, original: original, ownPorts: ownPorts)
        upstreamProxyDescription = Self.upstreamDescription(up, preferences: settings.preferences, originalKnown: original != nil)
        rt.server.updateConfiguration { $0.upstreamProxy = up }
    }
    private static func ownPorts(from port: Int, fallbackCount: Int) -> ClosedRange<Int> { port...min(65535, port + fallbackCount) }
    nonisolated static func upstreamProxy(for preferences: Preferences, original: [ServiceProxySnapshot]?, ownPorts: ClosedRange<Int>) -> UpstreamProxy? {
        switch preferences.upstreamMode {
        case .automatic: original.flatMap { SystemProxyController.upstream(from: $0, ownPorts: ownPorts) }.map { UpstreamProxy(host: $0.host, port: $0.port, bypass: $0.bypass) }
        case .manual: preferences.manualUpstream.isUsable ? UpstreamProxy(host: preferences.manualUpstream.host.trimmingCharacters(in: .whitespaces), port: preferences.manualUpstream.port, bypass: preferences.manualUpstream.bypass) : nil
        case .direct: nil
        }
    }
    static func upstreamDescription(_ upstream: UpstreamProxy?, preferences: Preferences, originalKnown: Bool) -> String {
        switch preferences.upstreamMode {
        case .automatic: upstream.map { Lf("appModel.followingUpstream", String(describing: $0.host), String(describing: $0.port)) } ?? L(originalKnown ? "appModel.direct" : "appModel.upstreamUnknown")
        case .manual: upstream.map { Lf("appModel.manualUpstream", String(describing: $0.host), String(describing: $0.port)) } ?? L("appModel.manualUpstreamIncomplete")
        case .direct: L("appModel.direct")
        }
    }
    private static func message(for error: any Error) -> String {
        switch error {
        case CommandError.needsAuthorization: L("appModel.authorizationRequired")
        case CommandError.userCancelled: L("appModel.authorizationCancelled")
        case CommandError.launchFailed(let exe, let reason): Lf("appModel.commandLaunchFailed", exe, reason)
        case CommandError.failed(let text): text
        case SystemProxyError.invalidBackup: L("appModel.invalidBackup")
        case SystemProxyError.invalidPort(let port): Lf("appModel.invalidProxyPort", port)
        case let t as TrustError:
            switch t {
            case .keychainAdd(let s): t.systemDetail.map { Lf("appModel.trust.keychainAddDetail", Int(s), $0) } ?? Lf("appModel.trust.keychainAdd", Int(s))
            case .trustSettings(let s): t.systemDetail.map { Lf("appModel.trust.settingsDetail", Int(s), $0) } ?? Lf("appModel.trust.settings", Int(s))
            case .invalidCertificate: L("appModel.trust.invalidCertificate")
            }
        default: String(describing: error)
        }
    }
    private nonisolated static func makeSignalSources(systemProxy: SystemProxyCoordinator, mcp: MCPController) -> [DispatchSourceSignal] {
        [SIGTERM, SIGINT, SIGHUP].map { sig in
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            s.setEventHandler { runTerminationSequence(stopMCP: { mcp.beginStopForTermination() }, restoreSystemProxy: { systemProxy.restoreForTermination() }, exit: { exit(0) }) }
            s.resume()
            return s
        }
    }
}

private final class SystemProxyCoordinator: Sendable {
    struct Terminating: Error {}
    private let controller: SystemProxyController
    private let queue = DispatchQueue(label: "dev.pwapp.mac.system-proxy")
    private let terminating = OSAllocatedUnfairLock(initialState: false)
    init(controller: SystemProxyController) { self.controller = controller }
    var isEnabledByUs: Bool { controller.isEnabledByUs }
    @discardableResult func run<T: Sendable>(_ work: @escaping @Sendable (SystemProxyController) throws -> T) async throws -> T {
        try await runBlocking(on: queue) { [controller, terminating] in
            if terminating.withLock({ $0 }) { throw Terminating() }
            return try work(controller)
        }
    }
    func restoreForTermination() {
        terminating.withLock { $0 = true }
        queue.sync { if controller.isEnabledByUs { _ = try? controller.disable() } }
    }
}
private func runBlocking<T: Sendable>(on queue: DispatchQueue, _ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { cont in queue.async { cont.resume(with: Result { try work() }) } }
}

@MainActor @Observable final class MCPController {
    enum Status: Equatable { case off, listening, failed(MCPSocketServer.StartFailure), unavailableInThisBuild }
    private(set) var status: Status = .off
    let audit = MCPAuditLog(), policy = MCPPolicyProvider()
    let activity: MCPActivityModel
    let helperPath: String
    let handshakePath: String?
    @ObservationIgnored private let server: MCPSocketServer
    @ObservationIgnored private let beforeStart: (@MainActor (MCPSettings) -> Void)?
    @ObservationIgnored private var hasStarted = false
    init(directory: URL, createsDirectory: Bool, app: MCPAppInfo, store: FlowStore, rules: MCPRulesAdapter, recording: any MCPRecordingControl,
         statusSource: any MCPStatusSource, executableURL: URL? = Bundle.main.executableURL, beforeStart: (@MainActor (MCPSettings) -> Void)? = nil) {
        (self.beforeStart, activity) = (beforeStart, MCPActivityModel(log: audit))
        helperPath = MCPConfigSnippets.helperURL(executableURL: executableURL).path
        handshakePath = createsDirectory ? nil : MCPPaths.handshakeURL(in: directory).path
        let runner = MCPToolRunner(tools: MCPToolSet.make(app: app, store: store, status: statusSource, rules: rules, recording: recording), policy: policy, audit: audit)
        server = MCPSocketServer(configuration: .init(directory: directory, createsDirectory: createsDirectory), makeSession: { MCPSession(runner: runner, app: app) })
    }
    func apply(_ settings: MCPSettings) {
        policy.update(settings)
        guard settings.enabled else {
            shutdown()
            return
        }
        guard !server.isRunning else {
            status = .listening
            return
        }
        beforeStart?(policy.current)
        do {
            try server.start()
            (hasStarted, status) = (true, .listening)
        } catch let failure as MCPSocketServer.StartFailure { status = .failed(failure) }
        catch { status = .unavailableInThisBuild }
    }
    func shutdown() {
        if hasStarted {
            hasStarted = false
            server.beginStop()
            let server = self.server
            DispatchQueue.global(qos: .utility).async { server.waitUntilStopped() }
        }
        status = .off
    }
    nonisolated func beginStopForTermination() { server.beginStop() }
    func waitUntilStopped() async {
        let server = self.server
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                server.waitUntilStopped()
                cont.resume()
            }
        }
    }
}

@MainActor final class MCPAppBridge: MCPStatusSource, MCPRecordingControl {
    private let editor: RulesEditorModel
    private let rulesSwitch: GlobalRulesSwitch
    weak var model: AppModel?
    init(editor: RulesEditorModel, rulesSwitch: GlobalRulesSwitch) { (self.editor, self.rulesSwitch) = (editor, rulesSwitch) }
    func status() async -> MCPAppStatus {
        await editor.loadIfNeeded()
        return MCPAppStatus(recording: model?.isRecording ?? false, listeningPort: model?.listeningPort,
                            rulesCount: editor.rules.count, enabledRulesCount: editor.rules.filter(\.enabled).count, globalRulesSwitchOn: rulesSwitch.isOn)
    }
    func setRecording(_ on: Bool) async -> Bool {
        guard let model else { return false }
        model.setRecording(on)
        return model.isRecording
    }
}

final class ProxyBreakpointClient: BreakpointClient {
    private let coordinator: BreakpointCoordinator
    private let clock: any BreakpointClock
    private let imports = OSAllocatedUnfairLock<[UUID: (handle: UUID, source: ExactBodySource)]>(initialState: [:])
    init(coordinator: BreakpointCoordinator, clock: any BreakpointClock = SystemBreakpointClock()) { (self.coordinator, self.clock) = (coordinator, clock) }
    func tickets() async -> [BreakpointTicketSnapshot] {
        let now = clock.now.uptimeNanoseconds, wall = Date(), tickets = coordinator.snapshot(), live = Set(tickets.map(\.token.ticketID.raw))
        imports.withLock { $0 = $0.filter { live.contains($0.key) } }
        return tickets.map { t in
            let date: (UInt64) -> Date = { wall.addingTimeInterval(($0 >= now ? Double($0 - now) : -Double(now - $0)) / 1e9) }
            let phase: BreakpointTicketPhase = switch t.state {
            case .pausedHeaders: .pausedHeaders case .collectingBody: .collectingBody case .pausedBody: .pausedBody case .forwarding: .forwarding case .cancelled, .expired, .failed: .ended
            }
            return BreakpointTicketSnapshot(
                token: .init(id: t.token.ticketID.raw, generation: t.token.generation, revision: t.token.revision),
                flowID: t.flowID, direction: t.direction, originalHead: t.originalHead, effectiveHead: t.effectiveHead,
                isLocalRoute: t.routeKind == .local, isCompose: { if case .compose = t.source { true } else { false } }(), mode: t.mode, phase: phase,
                matchedAt: date(t.matchedAt.uptimeNanoseconds), deadline: date(t.deadline.uptimeNanoseconds),
                matchedRuleIDs: t.matches.ruleIDs, matchedRuleCount: t.matches.total, bodyLength: t.bodyLength, bodyTooLargeToCollect: t.bodyUnavailable == .knownLengthTooLarge)
        }
    }
    func changes() -> AsyncStream<UInt64> { coordinator.changes() }
    func loadBody(_ token: BreakpointTicketToken, maxBytes: Int) async throws -> BreakpointBodyPreview {
        guard let total = coordinator.snapshot().first(where: { $0.token.ticketID.raw == token.id })?.bodyLength else { throw CancellationError() }
        let core = Self.coreToken(token), limit = Int(min(Int64(max(0, maxBytes)), total))
        var data = Data()
        data.reserveCapacity(limit)
        while data.count < limit {
            try Task.checkCancellation()
            let chunk = try await coordinator.bodyPreview(token: core, offset: Int64(data.count), maxBytes: limit - data.count)
            guard !chunk.isEmpty else { break }
            data.append(chunk.prefix(limit - data.count))
        }
        return BreakpointBodyPreview(data: data, totalLength: total)
    }
    func perform(_ command: BreakpointClientCommand) async -> BreakpointClientResult {
        let res: BreakpointCommandResult
        switch command {
        case .continue(let token, let edit):
            let body: BreakpointBodyEdit
            switch edit.body {
            case .unchanged: body = .unchanged
            case .replace(let data): body = .replace(data)
            case .file(let file):
                guard let src = imports.withLock({ $0[token.id]?.handle == file.id ? $0[token.id]?.source : nil }) else { return .invalid }
                body = .replaceSource(src)
            }
            res = await coordinator.perform(.continue(token: Self.coreToken(token), edit: .init(head: edit.head, body: body, bodyEncodingChoice: edit.encodingChoice)))
        case .cancel(let token): res = await coordinator.perform(.cancel(token: Self.coreToken(token)))
        case .collectBody(let token): res = await coordinator.perform(.collectBody(token: Self.coreToken(token)))
        }
        return switch res { case .accepted: .accepted case .expired: .expired case .invalid: .invalid case .unsupported: .unsupported }
    }
    func replaceBodyFromFile(_ token: BreakpointTicketToken, url: URL) async throws -> BreakpointImportedBody {
        let source = try await coordinator.replaceBodyFromFile(token: Self.coreToken(token), url: url), handle = UUID()
        imports.withLock { $0[token.id] = (handle, source) }
        return BreakpointImportedBody(id: handle, size: source.size, fileName: url.lastPathComponent)
    }
    func setAdmission(enabled: Bool, cancelExisting: Bool) async { coordinator.setAdmissionEnabled(enabled, existing: cancelExisting ? .cancel : .keep) }
    func cancelTickets(forFlows flowIDs: Set<Int>) async { coordinator.revoke(flowIDs: flowIDs, reason: .cancelled) }
    private static func coreToken(_ t: BreakpointTicketToken) -> BreakpointCommandToken { .init(ticketID: .init(raw: t.id), generation: t.generation, revision: t.revision) }
}

final class ProxyComposeClient: ComposeClient {
    private let service: ComposeService
    init(service: ComposeService) { self.service = service }
    func send(_ req: ComposeOutgoingRequest) async -> ComposeOutcome {
        guard let url = URL(string: req.url, encodingInvalidCharacters: false) else {
            return ComposeOutcome(flowID: nil, failure: .init(code: ComposeFailureCode.invalidRequest.rawValue, message: L("compose.issue.invalidURL")), delivery: .notSent)
        }
        let res = await service.send(ComposeRequest(
            id: req.id, method: req.method, url: url, headers: req.headers, body: Self.body(of: req), sourceFlowID: req.sourceFlowID,
            policy: ComposePolicy(applyRules: req.applyRules, timeout: .seconds(req.timeoutSeconds), httpVersion: req.http1Only ? .http1Only : .automatic), repeatTag: req.repeatTag))
        let snap: (ComposeResponse) -> ComposeResponseSnapshot = { .init(status: $0.status, reason: $0.reason, headers: $0.headers, body: $0.body, bodyBytes: $0.bodyBytes, truncated: $0.truncated, trailers: $0.trailers) }
        let delivery: ComposeDeliveryState = switch res.delivery { case .notSent: .notSent case .unknown: .unknown case .answered: .answered }
        return ComposeOutcome(flowID: res.flowID, response: res.response.map(snap),
                              failure: res.failure.map { .init(code: $0.code, message: $0.message, isCancellation: $0.code == ComposeFailureCode.cancelled.rawValue) },
                              partialResponse: res.partialResponse.map(snap), delivery: delivery)
    }
    static func body(of req: ComposeOutgoingRequest) -> ComposeBody { req.bodyAsset.map { .asset($0.assetID) } ?? (req.body.isEmpty ? .none : .bytes(req.body)) }
    func cancel(_ id: UUID) { service.cancel(id) }
}

struct ManagedComposeFiles: ComposeBodyFiles {
    let store: ManagedAssetStore
    func importFile(_ url: URL, displayName: String) async throws -> ComposeBodyFile {
        let a = try await store.importFile(url, displayName: displayName)
        return .init(assetID: a.id, displayName: a.displayName, size: a.size)
    }
    func importStream(expectedSize: Int64, displayName: String, read: @escaping @Sendable (Int64, Int) async throws -> Data) async throws -> ComposeBodyFile {
        let a = try await store.importStream(expectedSize: expectedSize, displayName: displayName, read: read)
        return .init(assetID: a.id, displayName: a.displayName, size: a.size)
    }
    func discard(_ ids: Set<UUID>) async { await store.discardImports(ids) }
}
