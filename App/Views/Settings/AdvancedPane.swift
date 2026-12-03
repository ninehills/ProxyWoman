import AppCore
import AppKit
import FlowStore
import Localization
import SwiftUI
import SystemProxy

struct AdvancedPane: View {
    let appModel: AppModel
    @State private var copied = false
    private var command: String {
        TerminalProxyCommand.exportLine(
            host: appModel.listenHost, port: appModel.listeningPort ?? appModel.settings.port)
    }
    private var conditionBodyLimitOptions: [Int] {
        let current = appModel.settings.preferences.conditionBodyLimitMiB
        if Preferences.conditionBodyLimitMiBPresets.contains(current) {
            return Preferences.conditionBodyLimitMiBPresets
        }
        return (Preferences.conditionBodyLimitMiBPresets + [current]).sorted()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            GroupBox(L10n.string("appCommands.systemProxy")) {
                VStack(alignment: .leading, spacing: 12) {
                    SettingsRow(title: L10n.string("advancedPane.setupLabel")) {
                        Text(L10n.string("advancedPane.setupHelp"))
                        Text(
                            appModel.isSystemProxyEnabled
                                ? L10n.format("advancedPane.proxyOwned", AppInfo.name)
                                : L10n.string("advancedPane.proxyUnowned"))
                        Text(L10n.format("advancedPane.originalProxy", appModel.upstreamProxyDescription)).font(
                            .caption
                        ).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Toggle(L10n.string("advancedPane.restoreProxy"), isOn: .constant(true)).disabled(true)
                    Text(L10n.string("advancedPane.restoreProxyExplanation")).font(.caption).foregroundStyle(.secondary)
                }.padding(12)
            }
            Divider()
            SettingsRow(title: L10n.string("advancedPane.recordingLabel")) {
                Toggle(L10n.string("advancedPane.deleteOldFlows"), isOn: .constant(true)).disabled(true)
                Text(
                    Formatting.deletionLimits(
                        maxFlows: FlowStore.defaultMaxFlows, maxSpilledBytes: FlowStore.defaultMaxSpilledBytes)
                )
                .font(.caption).foregroundStyle(.secondary)
                Text(L10n.string("advancedPane.deletionLimitsHelp")).font(.caption).foregroundStyle(.secondary)
                Button(L10n.string("advancedPane.editAction")) {}.disabled(true)
            }
            SettingsRow(title: L10n.string("advancedPane.ruleBodyLimitLabel")) {
                HStack(spacing: 8) {
                    Text(L10n.string("advancedPane.conditionBodyLimit"))
                    Picker(
                        L10n.string("advancedPane.conditionBodyLimit"),
                        selection: Binding(
                            get: { appModel.settings.preferences.conditionBodyLimitMiB },
                            set: { appModel.setConditionBodyLimitMiB($0) }
                        )
                    ) {
                        ForEach(conditionBodyLimitOptions, id: \.self) { mib in
                            Text(L10n.format("advancedPane.conditionBodyLimitOption", mib)).tag(mib)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                Text(L10n.string("advancedPane.conditionBodyLimitHelp"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            SettingsRow(title: L10n.string("advancedPane.terminalLabel")) {
                Button(copied ? L10n.string("advancedPane.copied") : L10n.string("advancedPane.copyTerminalProxy")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                    copied = true
                }
                Text(command).font(.caption.monospaced()).textSelection(.enabled).fixedSize(
                    horizontal: false, vertical: true)
                Text(L10n.string("advancedPane.terminalProxyHelp")).font(.caption).foregroundStyle(.secondary)
            }
        }.onChange(of: command) { copied = false }
    }
}
