//
//  WelcomeScreenView.swift
//  burin
//
//  Project entry points and recent projects.
//

import SwiftUI

struct WelcomeScreenView: View {
    let colors: ThemeColors
    @ObservedObject var recentProjects: RecentProjectsManager
    let onOpenFolder: () -> Void
    let onOpenProject: (String) -> Void
    var onNewProject: (() -> Void)?
    var onShowOnboarding: (() -> Void)?
    /// Height of the pane the page is centered in. The terminal shares the
    /// column, so at the default window size the page gets about 300pt.
    var availableHeight: CGFloat = .infinity

    private struct Metrics {
        let sectionSpacing: CGFloat
        let iconSize: CGFloat
        let verticalPadding: CGFloat
    }

    private var metrics: Metrics {
        availableHeight < 480
            ? Metrics(sectionSpacing: BurinSpacing.md, iconSize: 40, verticalPadding: BurinSpacing.xsm)
            : Metrics(sectionSpacing: BurinSpacing.xl, iconSize: 64, verticalPadding: BurinSpacing.xl)
    }

    var body: some View {
        VStack(spacing: metrics.sectionSpacing) {
            VStack(spacing: BurinSpacing.xsm) {
                if let appIcon = NSImage(named: "AppIcon") {
                    Image(nsImage: appIcon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: metrics.iconSize, height: metrics.iconSize)
                        .clipShape(RoundedRectangle(cornerRadius: BurinCornerRadius.xl, style: .continuous))
                }
                Text(L10n.Welcome.appName)
                    .font(.burin(BurinFontSize.title, weight: .semibold))
                    .foregroundColor(colors.editorForeground)
                    .accessibilityAddTraits(.isHeader)
            }

            // Action buttons
            HStack(spacing: BurinSpacing.md) {
                BurinActionButton(
                    title: L10n.Welcome.openFolder,
                    systemImage: "folder.badge.plus",
                    isProminent: true,
                    action: onOpenFolder
                )

                if let onNewProject {
                    BurinActionButton(
                        title: L10n.Welcome.newProject,
                        systemImage: "plus.rectangle.on.folder",
                        isProminent: false,
                        action: onNewProject
                    )
                }
            }

            // Recent Projects
            if !recentProjects.recentProjects.isEmpty {
                recentProjectsList
            }

            // Rotating tips
            if UserDefaults.standard.bool(forKey: "burin_showWelcomeTips") != false {
                RotatingTipView(colors: colors)
            }

            HStack(spacing: 16) {
                if let onShowOnboarding {
                    Button(action: onShowOnboarding) {
                        HStack(spacing: 6) {
                            Image(systemName: "slider.horizontal.3")
                            Text(L10n.Welcome.customizeBurin)
                        }
                        .font(.burin(BurinFontSize.bodyLarge))
                        .foregroundColor(BurinColors.accent.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                    .plainButtonHover()
                    .help(L10n.Welcome.customizeHelp)
                }

                Text(L10n.Welcome.keyboardHintOpen)
                    .font(.burin(BurinFontSize.bodyLarge))
                    .foregroundColor(colors.editorLineNumber.opacity(0.6))
            }
        }
        .padding(.vertical, metrics.verticalPadding)
    }

    private var recentProjectsList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.Welcome.recentProjects)
                .font(.burin(BurinFontSize.subheadline, weight: .semibold))
                .foregroundColor(colors.editorLineNumber)
                .padding(.leading, 4)

            VStack(spacing: 0) {
                ForEach(recentProjects.recentProjects) { project in
                    WelcomeRecentProjectRow(
                        project: project,
                        colors: colors,
                        onOpenProject: onOpenProject,
                        onRemoveProject: { path in recentProjects.removeProject(path: path) }
                    )
                    if project.id != recentProjects.recentProjects.last?.id {
                        Divider().opacity(0.3)
                    }
                }
            }
            .background(colors.panelBackground.opacity(0.5))
            .continuousCornerRadius(BurinCornerRadius.lg)
            .overlay(
                RoundedRectangle(cornerRadius: BurinCornerRadius.lg, style: .continuous)
                    .stroke(BurinColors.surfaceSubtle, lineWidth: 1)
            )
        }
        .frame(maxWidth: 420)
    }

}

private struct WelcomeRecentProjectRow: View {
    let project: RecentProjectsManager.RecentProject
    let colors: ThemeColors
    let onOpenProject: (String) -> Void
    let onRemoveProject: (String) -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "folder.fill")
                .font(.burin(BurinFontSize.headline))
                .foregroundColor(BurinColors.accent.opacity(0.7))
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                Text(project.name)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .medium))
                    .foregroundColor(colors.panelForeground)
                    .lineLimit(1)

                Text(RecentProjectsManager.displayPath(project.path))
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(colors.editorLineNumber)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(project.path)
            }

            Spacer()

            Text(RecentProjectsManager.relativeTime(from: project.lastOpened))
                .font(.burin(BurinFontSize.label))
                .foregroundColor(colors.editorLineNumber.opacity(0.6))

            BurinIconButton(title: L10n.Welcome.removeFromRecent, systemImage: "xmark",
                            help: "Remove this folder from Recent projects. Its files stay on disk.") {
                onRemoveProject(project.path)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                .fill(isHovered ? BurinColors.surfaceSubtle.opacity(0.7) : .clear)
        )
        .continuousCornerRadius(BurinCornerRadius.md)
        .shadow(
            color: isHovered ? BurinColors.accent.opacity(0.12) : .clear,
            radius: 10,
            y: 4
        )
        .shadow(
            color: isHovered ? .black.opacity(0.08) : .clear,
            radius: 5,
            y: 2
        )
        .animation(.easeOut(duration: 0.14), value: isHovered)
        .contentShape(Rectangle())
        .onTapGesture {
            onOpenProject(project.path)
        }
        .onHover { hovering in
            isHovered = hovering
            if hovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
            }
        }
    }
}
