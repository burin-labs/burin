//
//  SettingsView+Telemetry.swift
//  BurinApp
//
//  "Telemetry" pane: OpenTelemetry export and local crash-reporting controls.
//
//  OTel values use `BurinOTelSettings` and reach Harn through its process
//  environment.
//

import SwiftUI
import AppKit
import BurinCore

extension SettingsView {
    var telemetrySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(SettingsL10n.Telemetry.title)
                .font(.system(.headline))
                .foregroundColor(BurinColors.accent)

            Text(SettingsL10n.Telemetry.help)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.gray)

            SettingsToggle(
                SettingsRegistry.otelEnabled,
                title: SettingsL10n.Telemetry.enableExport,
                subtitle: SettingsL10n.Telemetry.enableExportHelp,
                isOn: Binding(
                    get: { otelEnabled },
                    set: { newValue in
                        otelEnabled = newValue
                        persistOtelSettings()
                    }
                )
            )

            HStack(alignment: .center, spacing: 8) {
                Text(SettingsL10n.Telemetry.endpointLabel)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    .frame(width: 130, alignment: .trailing)

                TextField(
                    SettingsL10n.Telemetry.endpointPlaceholder,
                    text: Binding(
                        get: { otelEndpoint },
                        set: { newValue in
                            otelEndpoint = newValue
                            persistOtelSettings()
                        }
                    )
                )
                .textFieldStyle(.burin)
                .disabled(!otelEnabled)
            }
            .settingsSearchAnchor(SettingsRegistry.otelEndpoint)

            HStack(alignment: .center, spacing: 8) {
                Text(SettingsL10n.Telemetry.serviceNameLabel)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    .frame(width: 130, alignment: .trailing)

                TextField(
                    BurinOTelSettings.defaultServiceName,
                    text: Binding(
                        get: { otelServiceName },
                        set: { newValue in
                            otelServiceName = newValue
                            persistOtelSettings()
                        }
                    )
                )
                .textFieldStyle(.burin)
                .disabled(!otelEnabled)
            }
            .settingsSearchAnchor(SettingsRegistry.otelServiceName)

            // Inline pointer to the OTLP collector docs so the
            // operator knows what URL shape goes in the endpoint
            // field. Keep it terse — the settings copy is the wrong
            // place for a tutorial.
            Text(SettingsL10n.Telemetry.docsHint)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.gray)

            Divider()

            SettingsToggle(
                SettingsRegistry.crashReporting,
                title: SettingsL10n.Telemetry.crashReporting,
                subtitle: SettingsL10n.Telemetry.crashReportingHelp,
                isOn: Binding(
                    get: { UserDefaults.standard.bool(forKey: CrashConsent.userDefaultsKey) },
                    set: { newValue in
                        UserDefaults.standard.set(newValue, forKey: CrashConsent.userDefaultsKey)
                        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
                        CrashReporting.bootstrap(host: "BurinApp", appVersion: appVersion)
                    }
                )
            )

            HStack {
                Spacer()
                Button(SettingsL10n.Telemetry.viewCrashLogs) {
                    let url = LocalCrashReporter.defaultCrashesDirectory()
                    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                .controlSize(.small)
            }
        }
        .settingsSectionCard()
    }

    private func persistOtelSettings() {
        BurinOTelSettings.save(
            enabled: otelEnabled,
            endpoint: otelEndpoint,
            serviceName: otelServiceName
        )
    }
}
