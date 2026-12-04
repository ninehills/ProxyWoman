import AppKit
import Darwin
import Localization
import MCPWire
import Observation
import os
import SwiftUI
import UniformTypeIdentifiers
let appName = "ProxyWoman", appBundleID = "dev.pwapp.mac", defaultPort = 9090
let appRepoURL = URL(string: "https://github.com/gzldc/ProxyWoman")
let appVer = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
let nc = NotificationCenter.default, l10n = L10n.localizer, pInfo = ProcessInfo.processInfo, bH: CG = 28, icSide = SS.iconButtonSide
enum Sym {
  static let warn = "exclamationmark.triangle.fill", warnOut = "exclamationmark.triangle", err = "xmark.octagon.fill", ok = "checkmark.circle.fill"
  static let sync = "arrow.triangle.2.circlepath", down = "chevron.down", right = "chevron.right", info = "info.circle"
}
typealias CG = CGFloat
typealias NSTV = NSTableView
typealias NSWin = NSWindow
typealias Fmt = Formatting
typealias Pal = Palette
typealias SS = ShellStyle
typealias UIID = NSUserInterfaceItemIdentifier
typealias UILock<T> = OSAllocatedUnfairLock<T>
typealias Act = () -> Void
typealias MAct = @MainActor () -> Void
typealias Bind<T> = Binding<T>
typealias FLM = FlowListModel
typealias Snap = ServiceProxySnapshot
typealias AM = AppModel
var cancelled: Bool { Task.isCancelled }
func L(_ k: String) -> String { L10n.string(k) }
func Lf(_ k: String, _ a: CVarArg...) -> String { l10n.format(k, arguments: a) }
private func bgDet<T: Sendable, E: Error>(_ w: @escaping @Sendable () throws(E) -> T) -> Task<Result<T, E>, Never> {
  Task.detached(priority: .userInitiated) { do throws(E) { return .success(try w()) } catch { return .failure(error) } } }
func bgTask<T: Sendable, E: Error>(_ w: @escaping @Sendable () throws(E) -> T) async throws(E) -> T { try await bgDet(w).value.get() }
func bgCancel<T: Sendable, E: Error>(_ w: @escaping @Sendable () throws(E) -> T) async throws(E) -> T { let t = bgDet(w)
  return try await withTaskCancellationHandler { await t.value } onCancel: { t.cancel() }.get() }
func ut(_ e: String, _ fb: UTType = .data) -> UTType { UTType(filenameExtension: e) ?? fb }
func nsSym(_ n: String, _ d: String? = nil) -> NSImage? { NSImage(systemSymbolName: n, accessibilityDescription: d) }
extension Error {
  var msg: String { localizedDescription }
  var appMsg: String {
    switch self as any Error {
    case CommandError.needsAuthorization: L("appModel.authorizationRequired")
    case CommandError.userCancelled: L("appModel.authorizationCancelled")
    case CommandError.launchFailed(let e, let r): Lf("appModel.commandLaunchFailed", e, r)
    case CommandError.failed(let t): t
    case SystemProxyError.invalidBackup: L("appModel.invalidBackup")
    case SystemProxyError.invalidPort(let p): Lf("appModel.invalidProxyPort", p)
    case let t as TrustError:
      switch t {
      case .keychainAdd(let s): t.systemDetail.map { Lf("appModel.trust.keychainAddDetail", Int(s), $0) } ?? Lf("appModel.trust.keychainAdd", Int(s))
      case .trustSettings(let s): t.systemDetail.map { Lf("appModel.trust.settingsDetail", Int(s), $0) } ?? Lf("appModel.trust.settings", Int(s))
      case .invalidCertificate: L("appModel.trust.invalidCertificate") }
    default: "\(self)" } }
}
extension Set { mutating func toggle(_ x: Element) { if contains(x) { remove(x) } else { insert(x) } } }
extension String {
  var trm: String { trimmingCharacters(in: .whitespaces) }
  var trmL: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
extension Sequence where Element == String { func join(_ s: String = "") -> String { joined(separator: s) } }
extension Array where Element: Identifiable {
  func item(_ id: Element.ID) -> Element? { first { $0.id == id } }
  func pos(_ id: Element.ID) -> Int? { firstIndex { $0.id == id } }
  mutating func rm(_ id: Element.ID) { removeAll { $0.id == id } }
}
extension Color {
  static var pend: Color { Pal.pendingColor }
  static var fail: Color { Pal.failureColor }
  static var ok: Color { Pal.successColor }
  static var ctrlBg: Color { Color(nsColor: .controlBackgroundColor) }
}
@MainActor var div: some View { Divider() }
@MainActor func sc(_ t: SS.Token) -> Color { SS.color(t) }
@MainActor func lBtn(_ k: String, _ a: @escaping Act) -> some View { Button(L(k), action: a) }
@MainActor func lBtn(_ k: String, _ r: ButtonRole, _ a: @escaping Act) -> some View { Button(L(k), role: r, action: a) }
@MainActor func pBtn(_ a: @escaping Act, @ViewBuilder _ l: () -> some View) -> some View { Button(action: a, label: l).buttonStyle(.plain) }
@MainActor func rr(_ r: CG = SS.cornerRadius) -> RoundedRectangle { RoundedRectangle(cornerRadius: r) }
@MainActor func forEach<T: Hashable>(_ xs: [T], @ViewBuilder _ c: @escaping (T) -> some View) -> some View { ForEach(xs, id: \.self, content: c) }
@MainActor func toMain(_ o: OpenWindowAction) { MainWindowLocator.bringToFront(openWindow: o) }
@MainActor func pbCopy(_ s: String) { NSPasteboard.general.clearContents()
  NSPasteboard.general.setString(s, forType: .string) }
@MainActor func bind<T>(_ g: @escaping @MainActor () -> T, _ s: @escaping @MainActor (T) -> Void) -> Bind<T> { Bind(get: { g() }, set: { s($0) }) }
@MainActor func bindOn(_ p: @escaping @MainActor () -> Bool, dismiss: @escaping MAct = {}) -> Bind<Bool> { Bind(get: { p() }, set: { if !$0 { dismiss() } }) }
@MainActor func bTog(_ k: String, _ g: @escaping @MainActor () -> Bool, _ s: @escaping @MainActor (Bool) -> Void) -> some View { Toggle(L(k), isOn: bind(g, s)) }
@MainActor @ViewBuilder func pick<T: Hashable>(_ k: String, _ sel: Bind<T>, _ opts: [(T, String)], hide: Bool = false) -> some View {
  let l = k.isEmpty ? "" : L(k), p = Picker(l, selection: sel) { ForEach(Array(opts.enumerated()), id: \.offset) { Text($1.1).tag($1.0) } }
  if hide { p.noLbl.a11y(l) } else { p } }
@MainActor func pickK<T: Hashable>(_ k: String, _ sel: Bind<T>, _ opts: [(T, String)], hide: Bool = false) -> some View { pick(k, sel, opts.map { ($0.0, L($0.1)) }, hide: hide) }
@MainActor func layoutPick(_ sel: Bind<ContentLayout>) -> some View { pickK("appCommands.detailLayout", sel, [(.vertical, "appCommands.verticalLayout"), (.horizontal, "appCommands.horizontalLayout")]) }
extension View {
  func swatchCol(_ hex: String) -> Color { Color(nsColor: MarkPalette.swatch(forHex: hex)) }
  func lTxt(_ k: String, _ a: CVarArg...) -> Text { Text(a.isEmpty ? L(k) : l10n.format(k, arguments: a)) }
  func aBtn(_ k: String, _ r: ButtonRole? = nil, _ a: @escaping () async -> Void) -> some View { Button(L(k), role: r) { Task { await a() } } }
  var cancelBtn: some View { lBtn("common.cancel", .cancel) {} }
  func lTog(_ k: String, _ on: Bind<Bool>) -> some View { Toggle(L(k), isOn: on) }
  func lLbl(_ k: String, _ ic: String) -> some View { Label(L(k), systemImage: ic) }
  func sf(_ n: String) -> Image { Image(systemName: n) }
  var sp: some View { Spacer() }
  func sp(_ m: CG) -> some View { Spacer(minLength: m) }
  func vCol(_ s: CG = 8, @ViewBuilder _ c: () -> some View) -> some View { VStack(alignment: .leading, spacing: s, content: c) }
  func vBox(_ s: CG = 0, @ViewBuilder _ c: () -> some View) -> some View { VStack(spacing: s, content: c) }
  func hBox(_ s: CG = 8, _ a: VerticalAlignment = .center, @ViewBuilder _ c: () -> some View) -> some View { HStack(alignment: a, spacing: s, content: c) }
  func hTop(_ s: CG = 8, @ViewBuilder _ c: () -> some View) -> some View { hBox(s, .top, c) }
  func hBase(_ s: CG = 8, @ViewBuilder _ c: () -> some View) -> some View { hBox(s, .firstTextBaseline, c) }
  var wrap: some View { fixedSize(horizontal: false, vertical: true) }
  var aMix: some View { accessibilityElement(children: .combine) }
  var aBox: some View { accessibilityElement(children: .contain) }
  var noA11y: some View { accessibilityHidden(true) }
  func a11y(_ l: String) -> some View { accessibilityLabel(l) }
  func aL(_ k: String) -> some View { accessibilityLabel(L(k)) }
  func aID(_ s: String) -> some View { accessibilityIdentifier(s) }
  func aVal(_ s: String) -> some View { accessibilityValue(s) }
  func aSel(_ on: Bool) -> some View { accessibilityAddTraits(on ? .isSelected : []) }
  var fnt: some View { font(.system(size: 13)) }
  func fnt(_ sz: CG, _ w: Font.Weight = .regular, mono: Bool = false) -> some View { font(.system(size: sz, weight: w, design: mono ? .monospaced : .default)) }
  var mono: some View { font(.body.monospaced()) }
  func mono(_ f: Font) -> some View { font(f.monospaced()) }
  var fCap: some View { font(.caption) }
  var fCall: some View { font(.callout) }
  var fHead: some View { font(.headline) }
  var semi: some View { fontWeight(.semibold) }
  var wide: some View { frame(maxWidth: .infinity, alignment: .leading) }
  var fill: some View { frame(maxWidth: .infinity, maxHeight: .infinity) }
  func w(_ v: CG, _ a: Alignment = .center) -> some View { frame(width: v, alignment: a) }
  func h(_ v: CG) -> some View { frame(height: v) }
  func sz(_ w: CG, _ h: CG) -> some View { frame(width: w, height: h) }
  func sq(_ s: CG) -> some View { frame(width: s, height: s) }
  func minH(_ v: CG) -> some View { frame(minHeight: v) }
  func maxW(_ v: CG) -> some View { frame(maxWidth: v) }
  func flexW(_ min: CG) -> some View { frame(minWidth: min, maxWidth: .infinity) }
  func pad(_ v: CG) -> some View { padding(v) }
  func pad(_ h: CG, _ v: CG) -> some View { padding(.horizontal, h).padding(.vertical, v) }
  func pad(_ e: Edge.Set, _ v: CG) -> some View { padding(e, v) }
  func padH(_ v: CG) -> some View { padding(.horizontal, v) }
  var sec: some View { foregroundStyle(.secondary) }
  func fg(_ t: SS.Token) -> some View { foregroundStyle(sc(t)) }
  var muted: some View { fg(.textSecondary) }
  func col(_ c: Color) -> some View { foregroundStyle(c) }
  func bg(_ t: SS.Token) -> some View { background(sc(t)) }
  func bg(_ c: Color) -> some View { background(c) }
  func bgRR<S: ShapeStyle>(_ c: S, _ r: CG = SS.cornerRadius) -> some View { background(c, in: rr(r)) }
  func pill(_ f: Color) -> some View { background(Capsule().fill(f)) }
  func rim(_ c: Color, _ lw: CG = 1, _ r: CG = SS.cornerRadius) -> some View { overlay(rr(r).strokeBorder(c, lineWidth: lw)) }
  func off(_ b: Bool) -> some View { disabled(b) }
  var chk: some View { toggleStyle(.checkbox) }
  var sm: some View { controlSize(.small) }
  var icoSm: some View { imageScale(.small) }
  var mDig: some View { monospacedDigit() }
  func align(_ a: TextAlignment) -> some View { multilineTextAlignment(a) }
  var copy: some View { textSelection(.enabled) }
  func lbl(_ l: String, help: String? = nil) -> some View { self.help(help ?? l).a11y(l) }
  func lblK(_ k: String) -> some View { lbl(L(k)) }
  var line1: some View { lineLimit(1).truncationMode(.tail) }
  func line1(_ m: Text.TruncationMode) -> some View { lineLimit(1).truncationMode(m) }
  var hit: some View { contentShape(Rectangle()) }
  var noHit: some View { allowsHitTesting(false) }
  var fix: some View { fixedSize() }
  var noLbl: some View { labelsHidden() }
  var pSeg: some View { pickerStyle(.segmented) }
  func key(_ k: KeyEquivalent, _ m: EventModifiers = .command) -> some View { keyboardShortcut(k, modifiers: m) }
  var defKey: some View { keyboardShortcut(.defaultAction) }
  var escKey: some View { keyboardShortcut(.cancelAction) }
  var rnd: some View { textFieldStyle(.roundedBorder) }
  var flat: some View { textFieldStyle(.plain) }
  var bLess: some View { buttonStyle(.borderless) }
  var mLess: some View { menuStyle(.borderlessButton).fix }
  var capSw: some View { toggleStyle(CapSwitch()).noLbl }
  func pop(_ on: Bind<Bool>, edge: Edge = .bottom, @ViewBuilder _ c: @escaping () -> some View) -> some View { popover(isPresented: on, arrowEdge: edge, content: c) }
  func sheet(_ on: Bind<Bool>, @ViewBuilder _ c: @escaping () -> some View) -> some View { sheet(isPresented: on, content: c) }
  func onCh<V: Equatable>(_ v: V, _ a: @escaping Act) -> some View { onChange(of: v, a) }
  func onCh<V: Equatable>(_ v: V, _ a: @escaping (V) -> Void) -> some View { onChange(of: v) { _, x in a(x) } }
  func lAlert(_ k: String, _ on: Bind<Bool>, _ mk: String, _ a: CVarArg..., @ViewBuilder btns: () -> some View) -> some View {
    alert(L(k), isPresented: on, actions: btns) { Text(a.isEmpty ? L(mk) : l10n.format(mk, arguments: a)) } }
}
public struct ProxyWomanApp: App {
  nonisolated static let mainWindowID = "main"
  static let ruleWinID = "rule-editor"
  @NSApplicationDelegateAdaptor var delegate: AppDelegate
  public init() {}
  public var body: some Scene { let m = delegate.model
    Window(appName, id: Self.mainWindowID) { MainWindow(app: m, flows: delegate.flowList) }
      .commands { AppCommands(app: m, flows: delegate.flowList) }.defaultSize(width: 1440, height: 820).windowToolbarStyle(.unified(showsTitle: false))
    Window(L("rules.editor2.title.edit"), id: Self.ruleWinID) { RuleEditorWindow(s: m.rSes, store: m.store, flows: delegate.flowList, limits: { m.currentRulesLimits }) }.defaultSize(width: 1350, height: 750)
    MenuBarExtra(isInserted: bind({ m.prefs.showMenuBarIcon }, { if m.prefs.showMenuBarIcon != $0 { m.prefs.showMenuBarIcon = $0 } })) { MenuBarContent(app: m) } label: {
      if let i = MenuBarIconImage.shared { Image(nsImage: i).a11y(appName) } else { Label(appName, systemImage: "network") } }
    Settings { SettingsWindow(app: m) }.windowResizability(.contentMinSize) }
}
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
  let model: AM, flowList: FLM
  init(model: AM, flowList: FLM) { (self.model, self.flowList) = (model, flowList)
    super.init() }
  override convenience init() { ProcessFileDescriptorLimit.raiseIfNeeded()
    switch AppRuntime.startupForThisProcess() {
    case .run(let rt): let m = AM(runtime: rt)
      self.init(model: m, flowList: FLM(store: m.store, breakpoints: m.breakpointClient))
    case .refuse(let r): FileHandle.standardError.write(Data((r.message + "\n").utf8))
      exit(r.exitCode) } }
  func applicationWillFinishLaunching(_ n: Notification) { model.followTheme() }
  func applicationDidFinishLaunching(_ n: Notification) { Task { await model.launch() } }
  func applicationDidBecomeActive(_ n: Notification) { model.chkTrust() }
  func applicationWillTerminate(_ n: Notification) { model.shutdown() }
  func applicationShouldTerminate(_ s: NSApplication) -> NSApplication.TerminateReply {
    let ok = model.takeRestartForTermination() || !model.prefs.alertOnQuit || !model.proxyOn
    return ok || Panel.alert(L("proxyWomanApp.quitRestoresProxy"), Lf("app.quit.confirmation", appName), .informational, [L("proxyWomanApp.quit"), L("common.cancel")]) == .alertFirstButtonReturn ? .terminateNow : .terminateCancel }
}
struct TrustOperations: Sendable {
  var isTrusted: @Sendable (CertificateAuthority) -> Bool, install, remove: @Sendable ([UInt8]) throws -> Void
  static let system = Self(isTrusted: { TrustManager.isTrusted(ca: $0) }, install: { try TrustManager.installAndTrust(rootDER: $0) }, remove: { try TrustManager.removeTrust(rootDER: $0) })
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
  var v: [String: Any] = [:]
  func integer(forKey k: String) -> Int { v[k] as? Int ?? 0 }
  func bool(forKey k: String) -> Bool { v[k] as? Bool ?? false }
  func data(forKey k: String) -> Data? { v[k] as? Data }
  func stringArray(forKey k: String) -> [String]? { v[k] as? [String] }
  func set(_ val: Any?, forKey k: String) { v[k] = val }
}
struct LaunchRefusal: Error, Equatable {
  let rejection: IsolatedLaunch.Rejection
  var exitCode: Int32 { IsolatedLaunch.refusalExitCode }
  var message: String { Lf("isolatedMode.rejected", rejection.rawValue) }
}
@MainActor struct AppRuntime {
  enum Startup { case run(AppRuntime), refuse(LaunchRefusal) }
  let layout: AppStorageLayout, settingsStorage: any SettingsStorage, systemProxyRunner: (any CommandRunner)?, trust: TrustOperations?, isolated: IsolatedLaunch?
  var listenPort: Int? { isolated?.port }
  static func resolve(arguments a: [String], environment e: [String: String], bundleIdentifier b: String?, temporaryDirectories t: [URL], home h: URL,
    standardLayout sl: () -> AppStorageLayout = { .standard(appName: appName) }, standardDefaults sd: UserDefaults = .standard,
    commandRunner cr: any CommandRunner = ProcessCommandRunner(), trust tr: TrustOperations = .system) throws -> AppRuntime {
    if let iso = try IsolatedLaunch.parse(.init(arguments: a, environment: e, bundleIdentifier: b, officialBundleIdentifier: appBundleID, temporaryDirectories: t, home: h)) {
      return Self(layout: .isolated(root: iso.root, appName: appName), settingsStorage: InMemorySettingsStorage(), systemProxyRunner: nil, trust: nil, isolated: iso) }
    return Self(layout: sl(), settingsStorage: sd, systemProxyRunner: cr, trust: tr, isolated: nil) }
  static func startup(arguments a: [String], environment e: [String: String], bundleIdentifier b: String?, temporaryDirectories t: [URL], home h: URL,
    commandRunner cr: any CommandRunner = ProcessCommandRunner(), trust tr: TrustOperations = .system) -> Startup {
    do { return .run(try resolve(arguments: a, environment: e, bundleIdentifier: b, temporaryDirectories: t, home: h, commandRunner: cr, trust: tr)) }
    catch let r as IsolatedLaunch.Rejection { return .refuse(LaunchRefusal(rejection: r)) }
    catch { preconditionFailure("\(error)") } }
  static func startupForThisProcess() -> Startup {
    startup(arguments: CommandLine.arguments, environment: pInfo.environment, bundleIdentifier: Bundle.main.bundleIdentifier,
      temporaryDirectories: [FileManager.default.temporaryDirectory, URL(fileURLWithPath: "/private/tmp", isDirectory: true)], home: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) }
}
private let rk = "resumeSystemProxyAfterRestart", dk = "decryption", hk = "passthroughHosts", fk = "preferences", uk = "rulesUpgradeBannerDismissed", tk = "trafficPolicy", ek = "trafficPolicy.extended"
@MainActor @Observable final class AppSettings {
  nonisolated static let restartResumeWindow: TimeInterval = 120
  let d: any SettingsStorage
  @ObservationIgnored var keepExt = false
  var port: Int { didSet { d.set(port, forKey: "port") } }
  var decryption: DecryptionPolicy { didSet { put(decryption, dk) } }
  var passthrough: Set<String> { didSet { d.set(passthrough.sorted(), forKey: hk) } }
  var preferences: Preferences { didSet { put(preferences, fk) } }
  var mcp: MCPSettings { didSet { put(mcp, "mcp") } }
  var rulesUpgradeBannerDismissed: Bool { didSet { d.set(rulesUpgradeBannerDismissed, forKey: uk) } }
  var trafficPolicy: TrafficPolicy { didSet { let e = TrafficPolicyStorage.encode(trafficPolicy)
    if let l = e.legacy { d.set(l, forKey: tk) }
    if !keepExt { d.set(e.extended, forKey: ek) } } }
  init(defaults: any SettingsStorage = UserDefaults.standard) { d = defaults
    let p = d.integer(forKey: "port"), st = TrafficPolicyStorage.load(legacy: d.data(forKey: tk), extended: d.data(forKey: ek))
    (port, keepExt, trafficPolicy) = ((1...65535).contains(p) ? p : defaultPort, st.keepsExtended, st.policy)
    (decryption, passthrough, preferences) = (Self.get(d, dk) ?? .init(), Set(d.stringArray(forKey: hk) ?? []), Self.get(d, fk) ?? .init())
    (mcp, rulesUpgradeBannerDismissed) = (Self.get(d, "mcp") ?? .init(), d.bool(forKey: uk)) }
  func markResumeSystemProxyAfterRestart(_ on: Bool, now: Date = Date()) { d.set(on ? Int(now.timeIntervalSince1970) : nil, forKey: rk) }
  func takeResumeSystemProxyAfterRestart(now: Date = Date()) -> Bool { let s = d.integer(forKey: rk)
    guard s != 0 else { return false }
    d.set(nil, forKey: rk)
    return (-5...Self.restartResumeWindow).contains(now.timeIntervalSince1970 - TimeInterval(s)) }
  func put<T: Encodable>(_ v: T, _ k: String) { if let b = try? JSONEncoder().encode(v) { d.set(b, forKey: k) } }
  static func get<T: Decodable>(_ d: any SettingsStorage, _ k: String) -> T? { d.data(forKey: k).flatMap { try? JSONDecoder().decode(T.self, from: $0) } }
}
struct AppRelauncher {
  enum Failure: Error {
    case notAnAppBundle(path: String), helperFailed(detail: String)
    var reason: String { switch self { case .notAnAppBundle(let p): Lf("appModel.restartFailed.notBundle", p) case .helperFailed(let d): Lf("appModel.restartFailed.helper", d) } }
  }
  var launch: () throws -> Act
  static let maximumWait: TimeInterval = 600, pollInterval: TimeInterval = 0.2, forwardedEnvironment = ["CFFIXED_USER_HOME"]
  static let script = "n=0\nwhile kill -0 \"$1\" 2>/dev/null; do\n  n=$((n+1))\n  [ \"$n\" -gt \(Int(maximumWait / pollInterval)) ] && exit 0\n  sleep \(pollInterval)\ndone\nshift\nexec /usr/bin/open \"$@\""
  static func openArguments(bundlePath bp: String, environment env: [String: String], launchArguments args: [String]) -> [String] {
    ["-n"] + forwardedEnvironment.compactMap { k in env[k].map { ["--env", "\(k)=\($0)"] } }.joined() + [bp] + (args.isEmpty ? [] : ["--args"] + args) }
  static func helperArguments(pid: Int32, openArguments oa: [String]) -> [String] { ["-c", script, "sh", "\(pid)"] + oa }
  static var system: Self { Self { let path = Bundle.main.bundlePath
    guard path.hasSuffix(".app") else { throw Failure.notAnAppBundle(path: path) }
    let p = Process(), dev = FileHandle.nullDevice
    (p.executableURL, p.standardInput, p.standardOutput, p.standardError) = (URL(fileURLWithPath: "/bin/sh"), dev, dev, dev)
    p.arguments = helperArguments(pid: pInfo.processIdentifier, openArguments: openArguments(bundlePath: path, environment: pInfo.environment, launchArguments: Array(CommandLine.arguments.dropFirst())))
    do { try p.run() } catch { throw Failure.helperFailed(detail: error.msg) }
    return { if p.isRunning { p.terminate() } } } }
}
@MainActor enum Panel {
  static func open(_ t: String? = nil, _ ts: [UTType] = [], files: Bool = true, dirs: Bool = false, aliases: Bool = false) -> NSOpenPanel { let p = NSOpenPanel()
    if let t { p.title = t }
    if !ts.isEmpty { p.allowedContentTypes = ts }
    (p.canChooseFiles, p.canChooseDirectories, p.canCreateDirectories, p.allowsMultipleSelection, p.resolvesAliases) = (files, dirs, false, false, aliases)
    return p }
  static func save(_ ts: [UTType], _ n: String, _ t: String? = nil) -> NSSavePanel { let p = NSSavePanel()
    if let t { p.title = t }
    if !ts.isEmpty { p.allowedContentTypes = ts }
    (p.canCreateDirectories, p.nameFieldStringValue) = (true, n)
    return p }
  static func modal(_ p: NSSavePanel) -> URL? { p.runModal() == .OK ? p.url : nil }
  static func run(_ p: NSSavePanel) async -> URL? { await withCheckedContinuation { c in p.begin { c.resume(returning: $0 == .OK ? p.url : nil) } } }
  @discardableResult static func alert(_ t: String, _ m: String, _ st: NSAlert.Style = .warning, _ bs: [String]) -> NSApplication.ModalResponse { let a = NSAlert()
    (a.alertStyle, a.messageText, a.informativeText) = (st, t, m)
    bs.forEach { a.addButton(withTitle: $0) }
    return a.runModal() }
}
@MainActor @Observable final class IconCache {
  static let shared = IconCache(), didLoad = Notification.Name("AppIconCache.didLoadIcon")
  var icons: [String: NSImage] = [:]
  @ObservationIgnored var st = (b: [String: String?](), load: Set<String>())
  let generic = NSWorkspace.shared.icon(for: .unixExecutable)
  func icon(for path: String?) -> NSImage { guard let path else { return generic }
    let b = st.b[path] ?? { let f = AppBundlePath.outermostApp(ofExecutable: path)
      st.b[path] = f
      return f }()
    guard let b else { return generic }
    if let img = icons[b] { return img }
    if st.load.insert(b).inserted { Task { let cg = await Task.detached(priority: .utility) { var r = CGRect(x: 0, y: 0, width: 64, height: 64)
        return NSWorkspace.shared.icon(forFile: b).cgImage(forProposedRect: &r, context: nil, hints: nil) }.value
      st.load.remove(b)
      icons[b] = cg.map { NSImage(cgImage: $0, size: NSSize(width: 32, height: 32)) } ?? generic
      nc.post(name: Self.didLoad, object: self) } }
    return generic }
}
@MainActor @Observable final class ResourceMonitor {
  var residentBytes: Int?
  var rate = ThroughputMeter.Rate.zero
  @ObservationIgnored var meter = ThroughputMeter()
  func run(_ totals: () -> TrafficTotals) async { meter = ThroughputMeter()
    while !cancelled { let t = totals()
      rate = meter.sample(up: t.bytesUp, down: t.bytesDown, at: pInfo.systemUptime)
      var info = mach_task_basic_info(), n = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
      let ok = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &n) } }
      residentBytes = ok == KERN_SUCCESS ? Int(info.resident_size) : nil
      try? await Task.sleep(for: .seconds(1)) } }
}
@MainActor enum MenuBarIconImage {
  static let resourceName = "menubar-diamond", pointSize = NSSize(width: 18, height: 18), shared: NSImage? = templateImage()
  static func templateImage(bundle: Bundle = .main) -> NSImage? {
    func rep(_ n: String) -> NSBitmapImageRep? { bundle.url(forResource: n, withExtension: "png").flatMap { try? Data(contentsOf: $0) }.flatMap(NSBitmapImageRep.init(data:)) }
    guard let base = rep(resourceName) else { return nil }
    let img = NSImage(size: pointSize)
    [base, rep("\(resourceName)@2x")].compactMap { $0 }.forEach { $0.size = pointSize
      img.addRepresentation($0) }
    img.isTemplate = true
    return img }
}
@MainActor final class ColorPanelOwnership {
  static let shared = ColorPanelOwnership { NSColorPanel.shared.setTarget(nil)
    NSColorPanel.shared.setAction(nil) }
  var cur = 0
  let clear: Act
  init(clear: @escaping Act) { self.clear = clear }
  func claim() -> Int { cur += 1
    return cur }
  @discardableResult func release(_ t: Int) -> Bool { guard t == cur else { return false }
    cur += 1
    clear()
    return true }
}
@MainActor enum MainWindowLocator {
  nonisolated static func isMainWindowIdentifier(_ raw: String?) -> Bool { raw.map { $0 == ProxyWomanApp.mainWindowID || $0.hasPrefix("\(ProxyWomanApp.mainWindowID)-") } ?? false }
  nonisolated static func isReusable(isVisible: Bool, isMiniaturized: Bool) -> Bool { isVisible || isMiniaturized }
  static func bringToFront(openWindow: OpenWindowAction) {
    if let w = NSApp.windows.first(where: { isMainWindowIdentifier($0.identifier?.rawValue) }), isReusable(isVisible: w.isVisible, isMiniaturized: w.isMiniaturized) {
      if w.isMiniaturized { w.deminiaturize(nil) }
      w.makeKeyAndOrderFront(nil)
    } else { openWindow(id: ProxyWomanApp.mainWindowID) }
    NSApp.activate() }
}
struct ToolBarMenuItem {
  let title: String
  var systemImage: String? = nil, image: NSImage? = nil, isEnabled = true, isSeparator = false, isNote = false, state: NSControl.StateValue = .off, toolTip: String? = nil, children: [ToolBarMenuItem] = [], action: Act = {}
  static var separator: Self { Self(title: "", isSeparator: true) }
  static func note(_ t: String) -> Self { Self(title: t, isNote: true) }
}
@MainActor enum ToolBarMenu {
  final class T: NSObject {
    let fn: Act
    init(_ f: @escaping Act) { fn = f }
    @objc func fire() { fn() }
  }
  @discardableResult static func make(_ items: [ToolBarMenuItem], into existing: NSMenu? = nil) -> NSMenu { let m = existing ?? NSMenu()
    m.removeAllItems()
    m.autoenablesItems = false
    for it in items { if it.isSeparator { m.addItem(.separator())
        continue }
      let e = NSMenuItem(title: it.title, action: nil, keyEquivalent: "")
      if it.isNote {
        (e.isEnabled, e.indentationLevel, e.attributedTitle) = (false, 1, NSAttributedString(string: it.title, attributes: [.font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.secondaryLabelColor])) }
      else { if !it.children.isEmpty { e.submenu = make(it.children) } else { let t = T(it.action)
          (e.action, e.target, e.representedObject) = (#selector(T.fire), t, t) }
        (e.isEnabled, e.state, e.toolTip, e.image) = (it.isEnabled, it.state, it.toolTip, it.image ?? it.systemImage.flatMap { nsSym($0) }) }
      m.addItem(e) }
    return m }
}
enum ToolBarMenuAnchor { static func popUpLocation(in b: NSRect, isFlipped: Bool) -> NSPoint { NSPoint(x: b.minX, y: isFlipped ? b.maxY : b.minY) } }
struct RepeatReq: Identifiable {
  let id = UUID()
  let model: RepeatRunModel
}
struct AppRT {
  let srv: ProxyServer, lock: UILock<Int>, sys: SysProxy?, trust: TrustOperations?, pol: PortBindRetryPolicy, tempCA: Bool
  var orig: [Snap]? = nil, ports: ClosedRange<Int>, cfgPort: Int, retry: Task<Void, Never>? = nil, work: Task<Void, Never>? = nil, gen: UInt64 = 0
  var pending = false, up = false, busy = false, want: Bool? = nil, sigs: [DispatchSourceSignal] = [], cancelRe: Act? = nil
}
@MainActor @Observable final class AppModel {
  static let breakpointsAreLive = true
  enum RetryableStartFailure: Equatable { case portUnavailable, spoolBusy }
  let wsHub: WebSocketInvalidationHub, store: FlowStore, ann: FlowAnnotationCommands, managedAssets: ManagedAssetStore, rulesRepository: RuleRepository
  let rHits: RuleHitsModel, rulesEditor: RulesEditorModel, pCli: RulePackClient, pImp: RulePackImporter, rSes: RuleEditorSession, shell: MainShellModel
  let rTab = RulesTabState(), rSw: GlobalRulesSwitch, bpQ: BreakpointQueueModel, breakpointClient: ProxyBreakpointClient, cmpCli: ProxyComposeClient
  let compose: ComposeWorkspaceModel, traffic: TrafficToolsModel, health = PatternHealthMonitor(), executeRunner: ExecuteRunner, tNav = TrafficToolsNavigation()
  let mcp: MCPController, ca: CertificateAuthority, caStore: CAStore, pt: PassthroughRegistry, listenHost: String, iso: URL?
  var settings: AppSettings
  var pendingRepeat: RepeatReq?
  var askProxy = false
  var advProxy = false
  var page = SettingsPage.general
  var certHi: UUID?
  var lastError: String?
  var notice: String?
  var listeningPort: Int?
  var starting = true
  var isRetryingPortBind = false
  var proxyOn = false
  var isCATrusted = false
  var isRestarting = false
  var recording: Bool
  var portError: String?
  var upstreamProxyDescription = L("appModel.upstreamUnread")
  @ObservationIgnored var rt: AppRT
  var prefs: Preferences { get { settings.preferences } set { settings.preferences = newValue } }
  var showsRulesUpgradeBanner: Bool { rulesEditor.hasUnreadUpgradeNotice && !settings.rulesUpgradeBannerDismissed }
  var currentRulesLimits: RulesLimits { Self.mkLimits(prefs) }
  static func mkLimits(_ p: Preferences) -> RulesLimits { var l = RulesLimits()
    l.conditionBodyBytes = p.conditionBodyBytes
    return l }
  func ruleName(_ id: UUID) -> String? { rulesEditor.rules.item(id)?.name }
  func cardIdx(_ r: UUID, _ s: Int, _ c: RuleOutcomeCode) -> Int? { rulesEditor.outcomeCardIndex(rule: r, stored: s, code: c) }
  init(runtime r: AppRuntime, portBindRetryPolicy pol: PortBindRetryPolicy = .standard) { let s = AppSettings(defaults: r.settingsStorage), lay = r.layout, iso = r.isolated, p = s.preferences, lim = Self.mkLimits(p)
    (settings, self.iso) = (s, iso?.root)
    let lk = UILock(initialState: lim.conditionBodyBytes), ast = ManagedAssetStore(directory: lay.ruleAssets, limits: lim, budgets: .init(limits: lim))
    let repo = RuleRepository(directory: lay.rules, assets: ast, limits: lim), prov = repo.provider, bp = BreakpointCoordinator(limits: lim), bc = ProxyBreakpointClient(coordinator: bp)
    let ed = RulesEditorModel(repository: repo, assets: ast, limits: lim, liveBreakpoints: Self.breakpointsAreLive, directoryBookmarking: .live)
    let sw = GlobalRulesSwitch(provider: prov, initial: p.rulesEnabled) { s.preferences.rulesEnabled = $0 }, pc: RulePackClient = .live(assets: ast, limits: lim, appVersion: appVer)
    (managedAssets, rulesRepository, rulesEditor, rSw, pCli, pImp) = (ast, repo, ed, sw, pc, .init(model: ed, client: pc))
    (rHits, rSes, shell) = (.init(count: { prov.hits.count($0) }, reset: { prov.hits.reset($0) }), .init(model: ed), .init(inspector: p.inspector) { s.preferences.inspector = $0 })
    (breakpointClient, bpQ) = (bc, .init(client: bc, limits: lim))
    try? FileManager.default.removeItem(at: lay.bodies)
    let st = FlowStore(bodyDirectory: lay.bodies), br = MCPAppBridge(editor: ed, rulesSwitch: sw)
    (store, ann, wsHub) = (st, .init(store: st), .init(store: st))
    let mcpDir = iso.map { MCPPaths.isolatedDirectory(root: $0.root) } ?? MCPPaths.standardDirectory(applicationSupport: lay.applicationSupport.deletingLastPathComponent(), appName: appName)
    mcp = .init(directory: mcpDir, createsDirectory: iso == nil, app: .init(name: appName, version: appVer), store: st, rules: .init(editor: ed, globalSwitchOn: { [sw] in sw.isOn }), recording: br, statusSource: br)
    caStore = CAStore(directory: lay.certificateAuthority)
    var sErr: String?
    let temp: Bool
    do { (ca, temp) = (try CertificateAuthority.loadOrCreate(store: caStore), false) } catch { sErr = Lf("appModel.rootReadFailed", caStore.directory.path, "\(error)")
      do { ca = try CertificateAuthority.generate() } catch { fatalError(Lf("appModel.temporaryRootFailed", "\(error)")) }
      temp = true }
    pt = PassthroughRegistry(hosts: s.passthrough)
    var cfg = ProxyConfiguration()
    (cfg.productName, cfg.port, cfg.portFallbackCount) = (appName, iso?.port ?? s.port, iso == nil && p.autoSelectAvailablePort ? 9 : 0)
    (cfg.decryption, cfg.recordingEnabled, cfg.rootCertificatePEM, cfg.acceptsLANConnections) = (s.decryption, p.autoStartRecordingAtLaunch, ca.rootCertificatePEM, iso == nil && p.allowLANDevices)
    if iso != nil { cfg.listenHost = "127.0.0.1" }
    (recording, listenHost) = (cfg.recordingEnabled, cfg.listenHost)
    let tp = TrafficPolicyProvider(), srv = ProxyServer(configuration: cfg, certificateAuthority: ca, store: st, passthrough: pt, rules: prov, assets: ast, breakpoints: bp, breakpointSpoolDirectory: lay.breakpointSpool, traffic: tp)
    traffic = .init(provider: tp, initial: s.trafficPolicy) { s.trafficPolicy = $0 }
    srv.updateConditionBodyBytes(lim.conditionBodyBytes)
    let cc = ProxyComposeClient(service: srv.compose), cf = ManagedComposeFiles(store: ast)
    (cmpCli, compose) = (cc, .init { .init(draft: $0, client: cc, files: cf, acquireBody: { try st.acquireBody($0) }) })
    executeRunner = .init(store: st, snapshot: { prov.current() }) { [st, ast, lim, lk] in var c = lim
      c.conditionBodyBytes = lk.withLock { $0 }
      return .init(assets: ast, limits: c, cache: PatternCache(), makeBody: { st.makeManagedBody($0) }) }
    let sys = r.systemProxyRunner.map { SysProxy(.init(runner: $0, backupURL: lay.proxyBackup)) }
    rt = AppRT(srv: srv, lock: lk, sys: sys, trust: r.trust, pol: pol, tempCA: temp, ports: cfg.port...min(65535, cfg.port + cfg.portFallbackCount), cfgPort: cfg.port)
    lastError = sErr ?? iso.map { Lf("isolatedMode.active", $0.root.path) }
    bpQ.start()
    pt.onChange { [weak self] _ in Task { @MainActor in if let s = self { s.settings.passthrough = s.pt.hosts } } }
    br.model = self }
  func launch() async { guard !rt.up else { return }
    rt.up = true
    let res = settings.takeResumeSystemProxyAfterRestart()
    if let sys = rt.sys { rt.sigs = Self.makeSignals(sys, mcp)
      do { try await sys.run { try $0.recoverIfNeeded() } } catch { lastError = Lf("appModel.restoreFailed", error.appMsg) }
      proxyOn = sys.isEnabledByUs }
    chkTrust()
    await rulesEditor.load()
    await enqueue { await $0.startSrv(await $0.origProxy()) }
    starting = false
    if Self.shouldEnableSystemProxyAtLaunch(autoOverride: prefs.autoOverrideSystemProxyAtLaunch, resumeAfterRestart: res, isListening: true, isEnabled: proxyOn) {
      if listeningPort != nil { requestSystemProxy(true) } else if isRetryingPortBind { rt.pending = true } }
    mcp.apply(settings.mcp)
    await rulesEditor.installTemplatesIfNeeded()
    await rulesEditor.relocalizeTemplates(others: ["en", "zh-Hans"].filter { $0 != l10n.languageCode }.map { .init(localizer: .init(bundle: L10n.bundle, preferredLanguages: [$0])) }) }
  nonisolated static func shouldEnableSystemProxyAtLaunch(autoOverride a: Bool, resumeAfterRestart r: Bool, isListening l: Bool, isEnabled e: Bool) -> Bool { (a || r) && l && !e }
  func takeRestartForTermination() -> Bool { guard isRestarting else { return false }
    (isRestarting, rt.cancelRe) = (false, nil)
    return true }
  func restart(using rel: AppRelauncher, terminate term: Act) { guard !isRestarting else { return }
    settings.markResumeSystemProxyAfterRestart(proxyOn)
    do { rt.cancelRe = try rel.launch() } catch { settings.markResumeSystemProxyAfterRestart(false)
      lastError = Lf("appModel.restartFailed", (error as? AppRelauncher.Failure)?.reason ?? error.appMsg)
      return }
    isRestarting = true
    term()
    if isRestarting { let c = rt.cancelRe
      (rt.cancelRe, isRestarting) = (nil, false)
      c?()
      settings.markResumeSystemProxyAfterRestart(false) } }
  func setRecording(_ on: Bool) { guard on != recording else { return }
    recording = on
    updCfg { $0.recordingEnabled = on } }
  func followTheme() { withObservationTracking { let a: NSAppearance? = switch prefs.theme { case .system: nil case .light: .init(named: .aqua) case .dark: .init(named: .darkAqua) }
      if NSApp.appearance?.name != a?.name { NSApp.appearance = a }
    } onChange: { [weak self] in Task { @MainActor in self?.followTheme() } } }
  func setPort(_ port: Int) async { guard (1...65535).contains(port) else { portErr(L("appModel.invalidPort"))
      return }
    await enqueue { await $0.restartSrv(port) } }
  func setDec(_ p: DecryptionPolicy) { guard p != settings.decryption else { return }
    settings.decryption = p
    updCfg { [p] in $0.decryption = p } }
  func setConditionBodyLimitMiB(_ mib: Int) { let cl = Preferences.clampConditionBodyLimitMiB(mib)
    if prefs.conditionBodyLimitMiB != cl { prefs.conditionBodyLimitMiB = cl }
    let b = prefs.conditionBodyBytes
    if rt.lock.withLock({ cur in guard cur != b else { return false }
      cur = b
      return true }) { rt.srv.updateConditionBodyBytes(b) } }
  func setAllowLAN(_ on: Bool) async { guard iso == nil, prefs.allowLANDevices != on else { return }
    prefs.allowLANDevices = on
    updCfg { $0.acceptsLANConnections = on }
    let p = settings.port
    await enqueue { await $0.restartSrv(p) } }
  func applyUpstream() { setUpstream(rt.orig, listeningPort.map { $0...$0 } ?? rt.ports) }
  func executeNow(_ rules: Set<UUID>, _ sel: [Int], _ vis: [Int], _ scope: ExecuteFlowScope) {
    if executeRunner.runNow(.init(rules: rules.isEmpty ? .allEnabled : .items(rules), selectedIDs: sel, filteredIDs: vis), scope: scope) == nil,
      let r = ExecuteNotStartedReason.of(phase: executeRunner.phase, ruleCount: executeRunner.ruleCount, flowCount: executeRunner.flowCount(for: scope)) { notice = r.text() } }
  func dismissRulesUpgradeBanner() { settings.rulesUpgradeBannerDismissed = true }
  func openCert() { (advProxy, page, certHi) = (false, .general, UUID()) }
  func goTraf(_ tab: TrafficToolsTab) { (tNav.tab, page) = (tab, .trafficControl) }
  nonisolated static func retryableStartFailure(_ error: any Error) -> RetryableStartFailure? {
    if (error as? ProxyServerError) == .portUnavailable { return .portUnavailable }
    return (error as? OwnedFileError).flatMap { $0.code == .ioFailure && ($0.errno == EWOULDBLOCK || $0.errno == EAGAIN) ? .spoolBusy : nil } }
  static func startFailureMessage(_ f: RetryableStartFailure, ports ps: ClosedRange<Int>, retryingIn d: Duration?, timedOut t: Bool) -> String {
    switch f {
    case .portUnavailable: let s = ps.lowerBound == ps.upperBound, lo = "\(ps.lowerBound)", hi = "\(ps.upperBound)"
      if let d { let sec = "\(PortBindRetryPolicy.displaySeconds(for: d))"
        return s ? Lf("appModel.portOccupiedRetrying", lo, sec) : Lf("appModel.portsOccupiedRetrying", lo, hi, sec) }
      if t { return s ? Lf("appModel.portOccupiedTimedOut", lo) : Lf("appModel.portsOccupiedTimedOut", lo, hi) }
      return s ? Lf("appModel.portOccupied", lo) : Lf("appModel.portsOccupied", lo, hi)
    case .spoolBusy: return d.map { Lf("appModel.spoolBusyRetrying", "\(PortBindRetryPolicy.displaySeconds(for: $0))") } ?? L(t ? "appModel.spoolBusyTimedOut" : "appModel.spoolBusy") } }
  func updCfg(_ f: @escaping @Sendable (inout ProxyConfiguration) -> Void) { rt.srv.updateConfiguration(f) }
  func enqueue(_ w: @escaping (AM) async -> Void) async { let prev = rt.work, t = Task { [weak self] in await prev?.value
      if let self { await w(self) } }
    rt.work = t
    await t.value }
  func clearStale(_ s: String?) { if let s, lastError == s { lastError = nil } }
  func restartSrv(_ port: Int) async { cancelRetry()
    let stale = portError
    (rt.pending, portError, settings.port, rt.cfgPort, listeningPort) = (false, nil, port, port, nil)
    syncPorts()
    let orig = await origProxy()
    do { try await rt.srv.stop() } catch { portErr(Lf("appModel.stopFailed", error.appMsg)) }
    await startSrv(orig)
    let host = listenHost, np = listeningPort
    var restored = false
    if let sys = rt.sys {
      do { restored = try await sys.run { c in guard c.isEnabledByUs else { return false }
        if let np { try c.enable(host: host, port: np)
          return false }
        try c.disable()
        return true }
      } catch is SysProxy.Stop { return } catch { portErr(Lf("appModel.updateProxyFailed", error.appMsg)) }
      proxyOn = sys.isEnabledByUs }
    if restored { portErr(portError.map { Lf("appModel.errorAndProxyRestored", $0) } ?? L("appModel.proxyRestored")) }
    else if np != nil, portError == nil { clearStale(stale) } }
  func syncPorts() { let fb = iso == nil && prefs.autoSelectAvailablePort ? 9 : 0, p = rt.cfgPort
    rt.ports = p...min(65535, p + fb)
    updCfg { ($0.port, $0.portFallbackCount) = (p, fb) } }
  func startSrv(_ orig: [Snap]?) async { cancelRetry()
    let t0 = ContinuousClock.now
    guard let first = await tryStart(orig, 1, .zero, false) else { return }
    rt.gen &+= 1
    let g = rt.gen
    isRetryingPortBind = true
    rt.retry = Task { [weak self] in var fails = 1, next: Duration? = first
      while let d = next { do { try await Task.sleep(for: d) } catch { return }
        guard let self, !cancelled, rt.gen == g else { return }
        syncPorts()
        fails += 1
        next = await tryStart(orig, fails, ContinuousClock.now - t0, true, g) } } }
  func tryStart(_ orig: [Snap]?, _ fails: Int, _ el: Duration, _ retry: Bool, _ g: UInt64? = nil) async -> Duration? { setUpstream(orig, rt.ports)
    do { try await rt.srv.start()
      if let g, cancelled || rt.gen != g { return nil }
      let stale = portError
      listeningPort = rt.srv.boundPort
      if retry { (isRetryingPortBind, rt.retry, portError) = (false, nil, nil)
        clearStale(stale) }
      if let b = listeningPort { setUpstream(orig, b...b) }
      if retry, rt.pending { rt.pending = false
        if listeningPort != nil, !proxyOn { requestSystemProxy(true) } }
      return nil
    } catch { if let g, cancelled || rt.gen != g { return nil }
      func stop(_ e: String) -> Duration? { if retry { (isRetryingPortBind, rt.retry, rt.pending) = (false, nil, false) }
        portErr(e)
        return nil }
      guard let r = Self.retryableStartFailure(error) else { return stop(Lf("appModel.startFailed", error.appMsg)) }
      guard let d = rt.pol.nextDelay(afterFailures: fails, elapsed: el) else { return stop(Self.startFailureMessage(r, ports: rt.ports, retryingIn: nil, timedOut: retry)) }
      let m = Self.startFailureMessage(r, ports: rt.ports, retryingIn: d, timedOut: false)
      if retry { let prev = portError
        portError = m
        if let prev, lastError == prev { lastError = m } } else { portErr(m) }
      return d } }
  func portErr(_ m: String) { (portError, lastError) = (m, m) }
  func cancelRetry() { rt.gen &+= 1
    rt.retry?.cancel()
    (rt.retry, isRetryingPortBind) = (nil, false) }
  @discardableResult func requestSystemProxy(_ on: Bool) -> Bool { guard rt.sys != nil else { if on { lastError = L("isolatedMode.systemProxyUnavailable") }
      return false }
    if on, !proxyOn, settings.decryption.enabled { chkTrust()
      if !isCATrusted { askProxy = true
        return true } }
    Task { await setSysProxy(on) }
    return false }
  func setSysProxy(_ on: Bool) async { (rt.pending, rt.want) = (false, on)
    guard !rt.busy else { return }
    rt.busy = true
    defer { (rt.busy, rt.want) = (false, nil) }
    while let d = rt.want, d != proxyOn { if !(await applySysProxy(d)), rt.want == d { break } } }
  func applySysProxy(_ on: Bool) async -> Bool { guard let sys = rt.sys else { return false }
    var ok = false
    do { if on { guard let port = listeningPort else { lastError = L("appModel.proxyNotRunning")
          return false }
        let host = listenHost, srv = rt.srv, p = prefs
        let (up, orig) = try await sys.run { c in let o = try c.originalSettings(), u = Self.upstreamProxy(for: p, original: o, ownPorts: port...port)
          srv.updateConfiguration { $0.upstreamProxy = u }
          try c.enable(host: host, port: port, bypass: p.systemBypassDomains)
          return (u, o) }
        (rt.orig, upstreamProxyDescription) = (orig, Self.upstreamDescription(up, preferences: p, originalKnown: true))
      } else { try await sys.run { try $0.disable() } }
      ok = true
    } catch is SysProxy.Stop { return false } catch { lastError = Lf(on ? "appModel.enableProxyFailed" : "appModel.disableProxyFailed", error.appMsg) }
    proxyOn = sys.isEnabledByUs
    return ok }
  func chkTrust() { let t = rt.trust?.isTrusted(ca) ?? false
    if isCATrusted != t { isCATrusted = t }
    updCfg { $0.autoPassthroughOnHandshakeFailure = t } }
  func installCertificate() async { await runTrust(true, "appModel.installFailed") { $0.install } }
  func runTrust(_ persist: Bool, _ errK: String, _ op: (TrustOperations) -> @Sendable ([UInt8]) throws -> Void) async {
    guard let trust = rt.trust else { lastError = L("isolatedMode.trustUnavailable")
      return }
    if persist, rt.tempCA { lastError = Lf("appModel.rootUnavailable", caStore.directory.path)
      return }
    let der = ca.rootCertificateDER, w = op(trust)
    do { try await bgTask { try w(der) } } catch { lastError = Lf(errK, error.appMsg) }
    chkTrust() }
  func regenCert(_ r: AppRelauncher, _ term: Act) { guard !isCATrusted, !rt.tempCA else { return }
    do { try caStore.remove() } catch { lastError = Lf("certificateBlock.regenerateFailed", "\(error)")
      return }
    restart(using: r, terminate: term) }
  func expCert() { guard let u = Panel.modal(Panel.save([ut("pem")], "root-ca.pem")) else { return }
    do { try ca.rootCertificatePEM.write(to: u, atomically: true, encoding: .utf8) } catch { lastError = Lf("certificateActions.exportCertificateFailed", error.msg) } }
  func simCert() { notice = nil
    let cert = caStore.certificateURL
    Task { do { switch try await bgTask({ try SimulatorCertificateInstaller().install(certificate: cert) }) {
      case .noBootedSimulator: lastError = L("simulator.noneBooted")
      case .installed(let devs): notice = Lf(proxyOn ? "simulator.installed" : "simulator.installedTurnOnProxy", devs.map { "\($0.name) (\($0.runtime))" }.join(L("simulator.listSeparator"))) }
    } catch { lastError = Lf("simulator.failed", error.msg) } } }
  func rmTrust() {
    if Panel.alert(L("certificateActions.removeTrustQuestion"), L("certificateActions.removeTrustExplanation"), .warning, [L("common.cancel"), L("certificateActions.removeTrust")]) == .alertSecondButtonReturn {
      Task { await runTrust(false, "appModel.removeTrustFailed") { $0.remove } } } }
  func importHAR() { guard let u = Panel.modal(Panel.open(nil, [ut("har", .json), .json], aliases: true)) else { return }
    notice = nil
    let st = store
    Task { do { notice = Lf("harImport.done", try await bgTask { HARImporter.add(try HARImporter.parse(try Data(contentsOf: u)), to: st) }, u.lastPathComponent) }
      catch { lastError = Lf("harImport.failed", u.lastPathComponent, error.msg) } } }
  func setDec(_ ex: Bool, _ host: String) { var p = settings.decryption
    let n = HostPattern.normalize(host)
    p.excludedHosts.removeAll { HostPattern.normalize($0) == n }
    p.disabledExcludedHosts.removeAll { HostPattern.normalize($0) == n }
    if ex { p.excludedHosts.append(host) }
    setDec(p) }
  func beginRepeat(flow: Flow) { if ComposeEntry.replay(flow) == nil { pendingRepeat = RepeatReq(model: .init(draft: ComposeDraft(from: flow), client: cmpCli)) } }
  func canRepeat(flow: Flow?) -> Bool { flow.map { ComposeEntry.replay($0) == nil } ?? false }
  func canSaveResponseAsMock(flow: Flow?) -> Bool { flow.map { rulesEditor.canMutate && responseMockBlockReason(flow: $0) == nil } ?? false }
  func responseMockBlockReason(flow: Flow) -> String? { if case .failure(let r) = ResponseMockExtractor.extract(from: flow, limits: rulesEditor.limits) { return r.msg }
    return nil }
  func saveMock(_ f: Flow, _ or: @escaping Act, _ oe: @escaping Act) { let st = store
    Task { guard rulesEditor.canMutate else { return }
      if let r = responseMockBlockReason(flow: f) { lastError = r
        return }
      or()
      if let r = await rulesEditor.beginMockDraft(from: f, acquireBody: { try st.acquireBody($0) }, deliver: { [rSes] in rSes.openSeed($0)
        oe() }) { lastError = r.msg } } }
  @discardableResult func openCompose(_ d: ComposeDraft, _ rep: Bool) -> ComposeViewModel { let m = compose.open(d)
    shell.page = .compose
    Task { if rep { await m.replayOnOpen() }
      await m.importCapturedBody() }
    return m }
  func shutdown() { cancelRetry()
    rt.pending = false
    let srv = rt.srv
    Self.runShutdownSequence(restoreSystemProxy: { rt.sys?.restoreTerm() }, stopMCP: { mcp.shutdown() }, stopWebSockets: { wsHub.stop() }, stopServer: { let sem = DispatchSemaphore(value: 0)
      Task.detached { try? await srv.stop()
        sem.signal() }
      _ = sem.wait(timeout: .now() + 2) }) }
  nonisolated static func runShutdownSequence(restoreSystemProxy p: Act, stopMCP m: Act, stopWebSockets w: Act, stopServer s: Act) { p()
    m()
    w()
    s() }
  nonisolated static func runTerminationSequence(stopMCP m: Act, restoreSystemProxy p: Act, exit e: Act) { p()
    m()
    e() }
  func origProxy() async -> [Snap]? { guard let sys = rt.sys else { return [] }
    return try? await sys.run { try $0.originalSettings() } }
  func setUpstream(_ orig: [Snap]?, _ own: ClosedRange<Int>) { if let orig { rt.orig = orig }
    let up = Self.upstreamProxy(for: prefs, original: orig, ownPorts: own)
    upstreamProxyDescription = Self.upstreamDescription(up, preferences: prefs, originalKnown: orig != nil)
    updCfg { $0.upstreamProxy = up } }
  nonisolated static func upstreamProxy(for p: Preferences, original o: [Snap]?, ownPorts own: ClosedRange<Int>) -> UpstreamProxy? {
    switch p.upstreamMode {
    case .automatic: o.flatMap { SystemProxyController.upstream(from: $0, ownPorts: own) }.map { .init(host: $0.host, port: $0.port, bypass: $0.bypass) }
    case .manual: p.manualUpstream.isUsable ? .init(host: p.manualUpstream.host.trm, port: p.manualUpstream.port, bypass: p.manualUpstream.bypass) : nil
    case .direct: nil } }
  static func upstreamDescription(_ up: UpstreamProxy?, preferences p: Preferences, originalKnown ok: Bool) -> String {
    switch p.upstreamMode {
    case .automatic: up.map { Lf("appModel.followingUpstream", "\($0.host)", "\($0.port)") } ?? L(ok ? "appModel.direct" : "appModel.upstreamUnknown")
    case .manual: up.map { Lf("appModel.manualUpstream", "\($0.host)", "\($0.port)") } ?? L("appModel.manualUpstreamIncomplete")
    case .direct: L("appModel.direct") } }
  nonisolated static func makeSignals(_ sys: SysProxy, _ mcp: MCPController) -> [DispatchSourceSignal] {
    [SIGTERM, SIGINT, SIGHUP].map { sig in signal(sig, SIG_IGN)
      let s = DispatchSource.makeSignalSource(signal: sig, queue: .global())
      s.setEventHandler { runTerminationSequence(stopMCP: { mcp.beginStopForTermination() }, restoreSystemProxy: { sys.restoreTerm() }, exit: { exit(0) }) }
      s.resume()
      return s } }
}
final class SysProxy: Sendable {
  struct Stop: Error {}
  let ctrl: SystemProxyController, q = DispatchQueue(label: "dev.pwapp.mac.system-proxy"), term = UILock(initialState: false)
  init(_ c: SystemProxyController) { ctrl = c }
  var isEnabledByUs: Bool { ctrl.isEnabledByUs }
  @discardableResult func run<T: Sendable>(_ w: @escaping @Sendable (SystemProxyController) throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { c in q.async { [ctrl, term] in c.resume(with: Result { if term.withLock({ $0 }) { throw Stop() }
        return try w(ctrl) }) } } }
  func restoreTerm() { term.withLock { $0 = true }
    q.sync { if ctrl.isEnabledByUs { _ = try? ctrl.disable() } } }
}
@MainActor @Observable final class MCPController {
  enum Status: Equatable { case off, listening, failed(MCPSocketServer.StartFailure), unavailableInThisBuild }
  var status = Status.off
  let audit = MCPAuditLog(), policy = MCPPolicyProvider(), activity: MCPActivityModel, helperPath: String, handshakePath: String?, server: MCPSocketServer, beforeStart: ((MCPSettings) -> Void)?
  @ObservationIgnored var started = false
  init(directory dir: URL, createsDirectory mk: Bool, app: MCPAppInfo, store: FlowStore, rules: MCPRulesAdapter, recording: any MCPRecordingControl,
    statusSource ss: any MCPStatusSource, executableURL ex: URL? = Bundle.main.executableURL, beforeStart bs: ((MCPSettings) -> Void)? = nil) {
    (beforeStart, activity, helperPath, handshakePath) = (bs, .init(log: audit), MCPConfigSnippets.helperURL(executableURL: ex).path, mk ? nil : MCPPaths.handshakeURL(in: dir).path)
    let runner = MCPToolRunner(tools: MCPToolSet.make(app: app, store: store, status: ss, rules: rules, recording: recording), policy: policy, audit: audit)
    server = .init(configuration: .init(directory: dir, createsDirectory: mk), makeSession: { MCPSession(runner: runner, app: app) }) }
  func apply(_ s: MCPSettings) { policy.update(s)
    guard s.enabled else { shutdown()
      return }
    guard !server.isRunning else { status = .listening
      return }
    beforeStart?(policy.current)
    do { try server.start()
      (started, status) = (true, .listening) }
    catch let f as MCPSocketServer.StartFailure { status = .failed(f) } catch { status = .unavailableInThisBuild } }
  func shutdown() { if started { started = false
      server.beginStop()
      let s = server
      DispatchQueue.global(qos: .utility).async { s.waitUntilStopped() } }
    status = .off }
  nonisolated func beginStopForTermination() { server.beginStop() }
  func waitUntilStopped() async { let s = server
    await withCheckedContinuation { c in DispatchQueue.global(qos: .utility).async { s.waitUntilStopped()
      c.resume() } } }
}
@MainActor final class MCPAppBridge: MCPStatusSource, MCPRecordingControl {
  let editor: RulesEditorModel, sw: GlobalRulesSwitch
  weak var model: AM?
  init(editor: RulesEditorModel, rulesSwitch: GlobalRulesSwitch) { (self.editor, sw) = (editor, rulesSwitch) }
  func status() async -> MCPAppStatus { await editor.loadIfNeeded()
    return .init(recording: model?.recording ?? false, listeningPort: model?.listeningPort, rulesCount: editor.rules.count, enabledRulesCount: editor.rules.filter(\.enabled).count, globalRulesSwitchOn: sw.isOn) }
  func setRecording(_ on: Bool) async -> Bool { guard let m = model else { return false }
    m.setRecording(on)
    return m.recording }
}
final class ProxyBreakpointClient: BreakpointClient {
  typealias Tok = BreakpointTicketToken
  let coord: BreakpointCoordinator, clock: any BreakpointClock, imports = UILock<[UUID: (h: UUID, s: ExactBodySource)]>(initialState: [:])
  init(coordinator c: BreakpointCoordinator, clock cl: any BreakpointClock = SystemBreakpointClock()) { (coord, clock) = (c, cl) }
  func tickets() async -> [BreakpointTicketSnapshot] { let now = clock.now.uptimeNanoseconds, wall = Date(), list = coord.snapshot(), live = Set(list.map(\.token.ticketID.raw))
    imports.withLock { $0 = $0.filter { live.contains($0.key) } }
    return list.map { t in let tk = t.token, dt: (UInt64) -> Date = { wall.addingTimeInterval(($0 >= now ? Double($0 - now) : -Double(now - $0)) / 1e9) }
      let ph: BreakpointTicketPhase = switch t.state { case .pausedHeaders: .pausedHeaders case .collectingBody: .collectingBody case .pausedBody: .pausedBody case .forwarding: .forwarding case .cancelled, .expired, .failed: .ended }
      return .init(token: .init(id: tk.ticketID.raw, generation: tk.generation, revision: tk.revision), flowID: t.flowID, direction: t.direction,
        originalHead: t.originalHead, effectiveHead: t.effectiveHead, isLocalRoute: t.routeKind == .local, isCompose: { if case .compose = t.source { true } else { false } }(),
        mode: t.mode, phase: ph, matchedAt: dt(t.matchedAt.uptimeNanoseconds), deadline: dt(t.deadline.uptimeNanoseconds),
        matchedRuleIDs: t.matches.ruleIDs, matchedRuleCount: t.matches.total, bodyLength: t.bodyLength, bodyTooLargeToCollect: t.bodyUnavailable == .knownLengthTooLarge) } }
  func changes() -> AsyncStream<UInt64> { coord.changes() }
  func loadBody(_ tok: Tok, maxBytes: Int) async throws -> BreakpointBodyPreview {
    guard let tot = coord.snapshot().first(where: { $0.token.ticketID.raw == tok.id })?.bodyLength else { throw CancellationError() }
    let core = Self.tok(tok), lim = Int(min(Int64(max(0, maxBytes)), tot))
    var data = Data(capacity: lim)
    while data.count < lim { try Task.checkCancellation()
      let c = try await coord.bodyPreview(token: core, offset: Int64(data.count), maxBytes: lim - data.count)
      guard !c.isEmpty else { break }
      data.append(c.prefix(lim - data.count)) }
    return .init(data: data, totalLength: tot) }
  func perform(_ cmd: BreakpointClientCommand) async -> BreakpointClientResult { let c: BreakpointCommand
    switch cmd {
    case .continue(let t, let e): let b: BreakpointBodyEdit
      switch e.body {
      case .unchanged: b = .unchanged
      case .replace(let d): b = .replace(d)
      case .file(let f): guard let s = imports.withLock({ $0[t.id]?.h == f.id ? $0[t.id]?.s : nil }) else { return .invalid }
        b = .replaceSource(s) }
      c = .continue(token: Self.tok(t), edit: .init(head: e.head, body: b, bodyEncodingChoice: e.encodingChoice))
    case .cancel(let t): c = .cancel(token: Self.tok(t))
    case .collectBody(let t): c = .collectBody(token: Self.tok(t)) }
    return switch await coord.perform(c) { case .accepted: .accepted case .expired: .expired case .invalid: .invalid case .unsupported: .unsupported } }
  func replaceBodyFromFile(_ tok: Tok, url: URL) async throws -> BreakpointImportedBody { let s = try await coord.replaceBodyFromFile(token: Self.tok(tok), url: url), h = UUID()
    imports.withLock { $0[tok.id] = (h, s) }
    return .init(id: h, size: s.size, fileName: url.lastPathComponent) }
  func setAdmission(enabled en: Bool, cancelExisting ce: Bool) async { coord.setAdmissionEnabled(en, existing: ce ? .cancel : .keep) }
  func cancelTickets(forFlows ids: Set<Int>) async { coord.revoke(flowIDs: ids, reason: .cancelled) }
  static func tok(_ t: Tok) -> BreakpointCommandToken { .init(ticketID: .init(raw: t.id), generation: t.generation, revision: t.revision) }
}
final class ProxyComposeClient: ComposeClient {
  let svc: ComposeService
  init(service: ComposeService) { svc = service }
  func send(_ r: ComposeOutgoingRequest) async -> ComposeOutcome {
    guard let url = URL(string: r.url, encodingInvalidCharacters: false) else {
      return .init(flowID: nil, failure: .init(code: ComposeFailureCode.invalidRequest.rawValue, message: L("compose.issue.invalidURL")), delivery: .notSent) }
    let res = await svc.send(.init(id: r.id, method: r.method, url: url, headers: r.headers, body: r.bodyAsset.map { .asset($0.assetID) } ?? (r.body.isEmpty ? .none : .bytes(r.body)),
      sourceFlowID: r.sourceFlowID, policy: .init(applyRules: r.applyRules, timeout: .seconds(r.timeoutSeconds), httpVersion: r.http1Only ? .http1Only : .automatic), repeatTag: r.repeatTag))
    let snap: (ComposeResponse) -> ComposeResponseSnapshot = { .init(status: $0.status, reason: $0.reason, headers: $0.headers, body: $0.body, bodyBytes: $0.bodyBytes, truncated: $0.truncated, trailers: $0.trailers) }
    let del: ComposeDeliveryState = switch res.delivery { case .notSent: .notSent case .unknown: .unknown case .answered: .answered }
    return .init(flowID: res.flowID, response: res.response.map(snap), failure: res.failure.map { .init(code: $0.code, message: $0.message, isCancellation: $0.code == ComposeFailureCode.cancelled.rawValue) },
      partialResponse: res.partialResponse.map(snap), delivery: del) }
  func cancel(_ id: UUID) { svc.cancel(id) }
}
struct ManagedComposeFiles: ComposeBodyFiles {
  let store: ManagedAssetStore
  func wrap(_ a: ManagedAsset) -> ComposeBodyFile { .init(assetID: a.id, displayName: a.displayName, size: a.size) }
  func importFile(_ url: URL, displayName: String) async throws -> ComposeBodyFile { wrap(try await store.importFile(url, displayName: displayName)) }
  func importStream(expectedSize: Int64, displayName: String, read: @escaping @Sendable (Int64, Int) async throws -> Data) async throws -> ComposeBodyFile {
    wrap(try await store.importStream(expectedSize: expectedSize, displayName: displayName, read: read)) }
  func discard(_ ids: Set<UUID>) async { await store.discardImports(ids) }
}
