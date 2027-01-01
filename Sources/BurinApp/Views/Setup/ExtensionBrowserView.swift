//
//  ExtensionBrowserView.swift
//  burin
//
//  UI for browsing, enabling, and disabling installed extensions. Reads the
//  unified `Contribution` model from `ExtensionRegistry`; this is also the seed
//  surface the marketplace browser (Phase 3) grows from.
//

import SwiftUI
import BurinCore

struct ExtensionBrowserView: View {
    @ObservedObject var extensionRegistry: ExtensionRegistry
    @ObservedObject var themeManager: ThemeManager
    var projectRoot: String?
    @State private var selectedExtension: InstalledExtension?
    @State private var tab: BrowserTab = .installed
    @Environment(\.dismiss) private var dismiss

    enum BrowserTab: String, CaseIterable {
        case installed, marketplace
        var localizedTitle: String {
            switch self {
            case .installed: return L10n.Extensions.tabInstalled
            case .marketplace: return L10n.Extensions.tabMarketplace
            }
        }
    }

    private var colors: ThemeColors { themeManager.colors }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "puzzlepiece.extension")
                    .font(.burin(BurinFontSize.bodyLarge))
                    .foregroundColor(BurinColors.accent)

                Text(L10n.Extensions.title)
                    .font(.burin(BurinFontSize.subheadline, weight: .semibold))
                    .foregroundColor(colors.panelForeground)

                Text(L10n.Extensions.installedCount(extensionRegistry.extensions.count))
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(colors.editorLineNumber)

                Spacer()

                Button(action: { extensionRegistry.scan() }, label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.burin(BurinFontSize.body))
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .help(L10n.Extensions.rescanHelp)

                Button(L10n.Extensions.done) { dismiss() }
                    .buttonStyle(.plain)
                    .plainButtonHover()
                    .foregroundColor(BurinColors.accent)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(colors.panelBackground)

            Picker("Extensions", selection: $tab) {
                ForEach(BrowserTab.allCases, id: \.self) { tab in
                    Text(tab.localizedTitle).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(colors.panelBackground)

            Divider().background(colors.panelBorder)

            switch tab {
            case .marketplace:
                ExtensionMarketplaceView(
                    extensionRegistry: extensionRegistry,
                    themeManager: themeManager,
                    projectRoot: projectRoot
                )
            case .installed:
                if extensionRegistry.extensions.isEmpty {
                    emptyState
                } else {
                    HSplitView {
                        extensionList
                            .frame(minWidth: 250, maxWidth: 350)
                        extensionDetail
                    }
                }
                if !extensionRegistry.loadErrors.isEmpty {
                    Divider().background(colors.panelBorder)
                    errorBar
                }
            }
        }
        .background(colors.editorBackground)
        .frame(minWidth: 700, minHeight: 400)
    }

    // MARK: - Extension List

    private var extensionList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(extensionRegistry.extensions) { ext in
                    extensionRow(ext)
                }
            }
        }
        .background(colors.panelBackground)
    }

    private func extensionRow(_ ext: InstalledExtension) -> some View {
        let isSelected = selectedExtension?.id == ext.id

        return HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "puzzlepiece.extension")
                    .font(.burin(BurinFontSize.headline))
                    .foregroundColor(ext.isEnabled ? colors.panelAccent : BurinColors.textMuted)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(ext.displayName)
                            .font(.burin(BurinFontSize.body, weight: .medium))
                            .foregroundColor(colors.panelForeground)
                        if !ext.isFirstParty {
                            // Third-party packs carry the warning-triangle treatment.
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.burin(BurinFontSize.caption))
                                .foregroundColor(BurinColors.warning)
                                .help(L10n.Extensions.thirdPartyRowHelp)
                        }
                    }

                    HStack(spacing: 4) {
                        if let version = ext.identity?.version {
                            Text(L10n.Extensions.versionLabel(version))
                                .font(.burin(BurinFontSize.caption))
                                .foregroundColor(colors.editorLineNumber)
                        }
                        if let publisher = ext.identity?.publisher {
                            Text(L10n.Extensions.byPublisher(publisher))
                                .font(.burin(BurinFontSize.caption))
                                .foregroundColor(colors.editorLineNumber)
                        }
                    }
                }

                Spacer()
            }
            .padding(.leading, 10)
            .padding(.vertical, 6)
            .rowButton { selectedExtension = ext }
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            Toggle("", isOn: Binding(
                get: { ext.isEnabled },
                set: { extensionRegistry.setEnabled(ext.id, enabled: $0) }
            ))
            .toggleStyle(.burinSwitch)
            .scaleEffect(0.7)
        }
        .padding(.trailing, 10)
        .background(isSelected ? BurinColors.accent.opacity(0.1) : Color.clear)
    }

    // MARK: - Detail

    private var extensionDetail: some View {
        Group {
            if let ext = selectedExtension {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        detailHeader(ext)

                        if let desc = ext.identity?.description {
                            Text(desc)
                                .font(.burin(BurinFontSize.bodyLarge))
                                .foregroundColor(colors.panelForeground.opacity(0.8))
                        }

                        if !ext.isFirstParty, let identity = ext.identity, !identity.permissions.isEmpty {
                            permissionsNotice(identity)
                        }

                        Divider()

                        Text(L10n.Extensions.contributions)
                            .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                            .foregroundColor(colors.panelForeground)

                        themeSection(ext)
                        commandSection(ext)
                        otherContributions(ext)

                        Divider()

                        Text(L10n.Extensions.location)
                            .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                            .foregroundColor(colors.panelForeground)
                        Text(ext.basePath)
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(colors.editorLineNumber)
                            .textSelection(.enabled)
                    }
                    .padding(16)
                }
            } else {
                Text(L10n.Extensions.selectPrompt)
                    .font(.burin(BurinFontSize.bodyLarge))
                    .foregroundColor(colors.editorLineNumber)
                    .fillFrame()
            }
        }
    }

    private func detailHeader(_ ext: InstalledExtension) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(ext.displayName)
                .font(.burin(BurinFontSize.title, weight: .semibold))
                .foregroundColor(colors.panelForeground)

            HStack(spacing: 8) {
                if let version = ext.identity?.version {
                    Text(L10n.Extensions.versionLabel(version))
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(colors.editorLineNumber)
                }
                if let publisher = ext.identity?.publisher {
                    Text(L10n.Extensions.byPublisher(publisher))
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(colors.editorLineNumber)
                }
                if let license = ext.identity?.license {
                    Text(license)
                        .font(.burin(BurinFontSize.label))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(colors.panelBorder.opacity(0.3))
                        .continuousCornerRadius(BurinCornerRadius.xs)
                }
                if ext.isFirstParty {
                    Label(L10n.Extensions.firstPartyBadge, systemImage: "checkmark.seal.fill")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.success)
                }
            }
        }
    }

    private func permissionsNotice(_ identity: ExtensionIdentity) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(L10n.Extensions.requestedPermissions, systemImage: "lock.shield")
                .font(.burin(BurinFontSize.body, weight: .medium))
                .foregroundColor(BurinColors.warning)
            ForEach(identity.permissions, id: \.self) { scope in
                Text(L10n.Extensions.scopeBullet(scope))
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(colors.editorLineNumber)
            }
        }
        .padding(8)
        .background(BurinColors.warning.opacity(0.06))
        .continuousCornerRadius(BurinCornerRadius.xs)
    }

    @ViewBuilder
    private func themeSection(_ ext: InstalledExtension) -> some View {
        let themes = ext.contributions(ofKind: ContributionKind.theme)
        if !themes.isEmpty {
            capabilitySection(L10n.Extensions.themesSection, icon: "paintpalette") {
                ForEach(themes) { theme in
                    let themeId = "\(ext.id).\(theme.id)"
                    let isActive = themeManager.selectedExtensionThemeId == themeId
                    let isDark = theme.config["isDark"]?.boolValue ?? true
                    HStack(spacing: 4) {
                        Circle()
                            .fill(isDark ? BurinColors.textMuted : BurinColors.warning)
                            .frame(width: 8, height: 8)
                        Text(theme.title ?? theme.id)
                            .font(.burin(BurinFontSize.body))
                        Spacer()
                        if isActive {
                            Text(L10n.Extensions.active)
                                .font(.burin(BurinFontSize.caption, weight: .medium))
                                .foregroundColor(BurinColors.success)
                        }
                        Button(isActive ? L10n.Extensions.deactivate : L10n.Extensions.apply) {
                            themeManager.selectExtensionTheme(isActive ? nil : themeId)
                        }
                        .buttonStyle(.plain)
                        .plainButtonHover()
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.accent)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func commandSection(_ ext: InstalledExtension) -> some View {
        let commands = ext.contributions(ofKind: ContributionKind.command)
        if !commands.isEmpty {
            capabilitySection(L10n.Extensions.commandsSection, icon: "terminal") {
                ForEach(commands) { cmd in
                    HStack(spacing: 4) {
                        Text(cmd.title ?? cmd.id)
                            .font(.burin(BurinFontSize.body))
                        if let kb = cmd.config["keybinding"]?.stringValue {
                            Text(kb)
                                .font(.burin(BurinFontSize.caption))
                                .foregroundColor(colors.editorLineNumber)
                                .padding(.horizontal, 4)
                                .background(colors.panelBorder.opacity(0.3))
                                .continuousCornerRadius(BurinCornerRadius.xxs)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func otherContributions(_ ext: InstalledExtension) -> some View {
        // Surface every remaining contribution kind generically so new kinds
        // (preview/language/buildProfile/…) appear without bespoke UI.
        let shown: Set<String> = [ContributionKind.theme, ContributionKind.command]
        let others = ext.contributions.filter { $0.isEnabledForList(shown) }
        if !others.isEmpty {
            capabilitySection(L10n.Extensions.otherSection, icon: "square.grid.2x2") {
                ForEach(others) { contribution in
                    HStack(spacing: 6) {
                        Text(contribution.title ?? contribution.id)
                            .font(.burin(BurinFontSize.body))
                        Text(contribution.kind)
                            .font(.burin(BurinFontSize.caption))
                            .foregroundColor(colors.editorLineNumber)
                            .padding(.horizontal, 4)
                            .background(colors.panelBorder.opacity(0.3))
                            .continuousCornerRadius(BurinCornerRadius.xxs)
                    }
                }
            }
        }
    }

    private func capabilitySection<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.accent)
                Text(title)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .foregroundColor(colors.panelForeground)
            }
            content()
                .padding(.leading, 16)
        }
    }

    // MARK: - States

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "puzzlepiece.extension")
                .font(.burin(BurinFontSize.iconHero))
                .foregroundColor(colors.editorLineNumber)
            Text(L10n.Extensions.emptyTitle)
                .font(.burin(BurinFontSize.subheadline))
                .foregroundColor(colors.editorLineNumber)
            Text(L10n.Extensions.emptyHint)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(colors.editorLineNumber.opacity(0.6))
        }
        .fillFrame()
    }

    private var errorBar: some View {
        HStack {
            Image(systemName: "exclamationmark.triangle")
                .font(.burin(BurinFontSize.label))
                .foregroundColor(BurinColors.warning)
            Text(L10n.Extensions.errorCount(extensionRegistry.loadErrors.count))
                .font(.burin(BurinFontSize.label))
                .foregroundColor(BurinColors.warning)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(BurinColors.warning.opacity(0.05))
    }
}

private extension Contribution {
    /// Helper for the "Other" section: true when this kind isn't already
    /// rendered by a dedicated section.
    func isEnabledForList(_ shownKinds: Set<String>) -> Bool {
        !shownKinds.contains(kind)
    }
}
