//
//  ExtensionMarketplaceView.swift
//  burin
//
//  Marketplace browse surface over the harn-package-index. Lists registry
//  entries, marks installed + project-recommended ones, and links out to each
//  package's repo/docs. (One-click install of git-source index packages routes
//  through the harn package manager — a follow-up; .harnpack import has its own
//  flow in ExtensionBrowserView.)
//

import SwiftUI
import BurinCore

struct ExtensionMarketplaceView: View {
    @ObservedObject var extensionRegistry: ExtensionRegistry
    @ObservedObject var themeManager: ThemeManager
    let projectRoot: String?

    @State private var entries: [PackageIndexEntry] = []
    @State private var phase: LoadPhase = .idle

    enum LoadPhase: Equatable {
        case idle, loading, loaded, failed(String)
    }

    private var colors: ThemeColors { themeManager.colors }

    private var installedNames: Set<String> {
        Set(extensionRegistry.extensions.map { $0.id })
    }
    private var recommendedNames: Set<String> {
        Set(projectRoot.map { extensionRegistry.recommendedNotInstalled(projectRoot: $0) } ?? [])
    }

    /// An index entry is "installed" when any installed extension id matches the
    /// entry's package id (its `version[].package`) or its scoped name.
    private func isInstalled(_ entry: PackageIndexEntry) -> Bool {
        let installed = installedNames
        if installed.contains(entry.name) { return true }
        if let pkg = entry.version?.last?.package, installed.contains(pkg) { return true }
        return false
    }
    private func isRecommended(_ entry: PackageIndexEntry) -> Bool {
        let recs = recommendedNames
        return recs.contains(entry.name) || (entry.version?.last?.package).map { recs.contains($0) } ?? false
    }

    var body: some View {
        VStack(spacing: 0) {
            switch phase {
            case .idle, .loading:
                ProgressView(L10n.Extensions.marketplaceLoading)
                    .font(.burin(BurinFontSize.body))
                    .fillFrame()
            case .failed(let message):
                failedState(message)
            case .loaded:
                if entries.isEmpty {
                    Text(L10n.Extensions.marketplaceEmpty)
                        .font(.burin(BurinFontSize.bodyLarge))
                        .foregroundColor(colors.editorLineNumber)
                        .fillFrame()
                } else {
                    list
                }
            }
        }
        .task { await load() }
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(entries) { entry in
                    row(entry)
                    Divider().background(colors.panelBorder.opacity(0.3))
                }
            }
        }
        .background(colors.panelBackground)
    }

    private func row(_ entry: PackageIndexEntry) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "shippingbox")
                .font(.burin(BurinFontSize.headline))
                .foregroundColor(BurinColors.accent)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(entry.name)
                        .font(.burin(BurinFontSize.body, weight: .medium))
                        .foregroundColor(colors.panelForeground)
                    if let version = entry.latestVersion {
                        Text(L10n.Extensions.versionLabel(version))
                            .font(.burin(BurinFontSize.caption))
                            .foregroundColor(colors.editorLineNumber)
                    }
                    if entry.connectorContract != nil {
                        badge(L10n.Extensions.connectorBadge)
                    }
                    if isRecommended(entry) {
                        badge(L10n.Extensions.recommendedBadge, color: BurinColors.success)
                    }
                }
                if let description = entry.description {
                    Text(description)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(colors.panelForeground.opacity(0.8))
                }
                HStack(spacing: 10) {
                    if let license = entry.license {
                        Text(license).font(.burin(BurinFontSize.caption))
                            .foregroundColor(colors.editorLineNumber)
                    }
                    if let docs = entry.docsURL ?? entry.repository, let url = URL(string: docs) {
                        Link(L10n.Extensions.details, destination: url)
                            .font(.burin(BurinFontSize.caption))
                            .foregroundColor(BurinColors.accent)
                    }
                }
            }

            Spacer()

            if isInstalled(entry) {
                Label(L10n.Extensions.installedBadge, systemImage: "checkmark.circle.fill")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.success)
            } else if let repo = entry.repository, let url = URL(string: repo) {
                Link(L10n.Extensions.get, destination: url)
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .foregroundColor(BurinColors.accent)
                    .help(L10n.Extensions.getHelp)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    private func badge(_ text: String, color: Color = BurinColors.accent) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.caption))
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(color.opacity(0.15))
            .foregroundColor(color)
            .continuousCornerRadius(BurinCornerRadius.xxs)
    }

    private func failedState(_ message: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "wifi.exclamationmark")
                .font(.burin(BurinFontSize.iconHero))
                .foregroundColor(colors.editorLineNumber)
            Text(L10n.Extensions.marketplaceFailedTitle)
                .font(.burin(BurinFontSize.subheadline))
                .foregroundColor(colors.panelForeground)
            Text(message)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(colors.editorLineNumber)
                .multilineTextAlignment(.center)
            Button(L10n.Extensions.retry) { Task { await load() } }
                .buttonStyle(.plain)
                .plainButtonHover()
                .foregroundColor(BurinColors.accent)
        }
        .padding(24)
        .fillFrame()
    }

    private func load() async {
        phase = .loading
        do {
            let index = try await PackageIndex.fetch()
            entries = index.package.sorted { $0.name < $1.name }
            phase = .loaded
        } catch {
            phase = .failed((error as? LocalizedError)?.errorDescription ?? "\(error)")
        }
    }
}
