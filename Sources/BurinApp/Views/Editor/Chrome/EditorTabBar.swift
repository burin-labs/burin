//
//  EditorTabBar.swift
//  burin
//
//  Tab bar rendering, tab items, context menus, and drag/drop for EditorView.
//

import SwiftUI
import CanvasCore

extension EditorView {
    var tabBar: some View {
        HStack(spacing: 0) {
            Observing(gitService) { gitService in
                if let workspace = fileSystem.workspace,
                   WorktreePickerModel.shouldShowPicker(for: gitService.worktrees) {
                    WorktreeTitleBarPicker(
                        workspaceName: workspace.primary.displayName,
                        currentWorktreeTitle: WorktreePickerModel.currentOption(from: gitService.worktrees)?.title
                            ?? gitService.currentBranch,
                        worktreeOptions: WorktreePickerModel.options(from: gitService.worktrees),
                        onRevealProjectRoot: revealProjectRootInFinder,
                        onAddRoot: handleAddRootCommandSelection,
                        onReanchor: handleReanchorCommandSelection,
                        onSwitchWorktree: switchToWorktree,
                        onCreateWorktree: presentCreateWorktreeFlow,
                        onManageWorktrees: presentManageWorktrees
                    )
                    .padding(.leading, BurinSpacing.sm)

                    Rectangle()
                        .fill(colors.editorLineNumber.opacity(0.3))
                        .frame(width: 1, height: 22)
                        .padding(.horizontal, BurinSpacing.xs)
                }
            }

            GeometryReader { geo in
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: BurinSpacing.xxs) {
                            if isHomeTabOpen {
                                homeTabItem()
                                    .id("burin-home")
                            }
                            // Pinned tabs first (sorted by their position in openTabPaths)
                            ForEach(sortedPinnedTabs, id: \.self) { path in
                                tabItem(for: path)
                                    .id(path)
                            }
                            // Separator between pinned and unpinned
                            if !sortedPinnedTabs.isEmpty && !sortedUnpinnedTabs.isEmpty {
                                Rectangle()
                                    .fill(BurinColors.borderSubtle)
                                    .frame(width: 1, height: 16)
                                    .padding(.horizontal, BurinSpacing.xxs)
                            }
                            // Unpinned tabs
                            ForEach(sortedUnpinnedTabs, id: \.self) { path in
                                tabItem(for: path)
                                    .id(path)
                            }
                            // Multibuffer tabs
                            ForEach(openMultibuffers) { mb in
                                multibufferTabItem(for: mb)
                                    .id(mb.id.uuidString)
                            }
                            // Canvas tabs
                            ForEach(openCanvases) { canvas in
                                canvasTabItem(for: canvas)
                                    .id("canvas-\(canvas.canvasId)")
                            }

                            BurinIconButton(title: L10n.TabBar.createNewFile, systemImage: "plus",
                                            help: L10n.TabBar.createNewFile, action: createNewUntitledFile)
                                .padding(.leading, BurinSpacing.xxs)
                        }
                        .padding(.horizontal, BurinSpacing.xs)
                        .frame(height: geo.size.height)
                        .background(
                            GeometryReader { contentGeo in
                                Color.clear.onAppear {
                                    tabBarOverflows = contentGeo.size.width > geo.size.width + 1
                                }
                                .onChange(of: contentGeo.size.width) { _, newWidth in
                                    tabBarOverflows = newWidth > geo.size.width + 1
                                }
                                .onChange(of: geo.size.width) { _, newOuterWidth in
                                    tabBarOverflows = contentGeo.size.width > newOuterWidth + 1
                                }
                            }
                        )
                        // The strip covers the header, so its empty end needs its own.
                        .frame(minWidth: geo.size.width, alignment: .leading)
                        .background(WindowDragArea())
                    }
                    .horizontalStripScroll()
                    .onFileChange(in: services.selection) { _, newPath in
                        if let path = newPath {
                            withAnimation(BurinMotion.standard) {
                                proxy.scrollTo(path, anchor: .center)
                            }
                        }
                    }
                }
                // Fade effect on right edge when tabs overflow
                .mask {
                    HStack(spacing: 0) {
                        Color.black
                        if tabBarOverflows {
                            LinearGradient(
                                colors: [.black, .clear],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(width: 24)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)

            // Overflow menu for tabs that don't fit
            if tabBarOverflows {
                Menu {
                    ForEach(allTabPaths, id: \.self) { path in
                        Button(action: { openToType(path) }, label: {
                            HStack {
                                Text(URL(fileURLWithPath: path).lastPathComponent)
                                FollowingFile(selection: services.selection) { selected in
                                    if path == selected { Image(systemName: "checkmark") }
                                }
                            }
                        })
                    }
                } label: {
                    Image(systemName: "chevron.right")
                        .chromeIcon(font: .burin(BurinFontSize.caption, weight: .semibold), side: 20)
                        .frame(width: 20, height: WorkbenchHeader.height)
                }
                .chromeIconMenu()
                .accessibilityLabel(L10n.TabBar.overflowTabs)
                .help("Choose an open file tab that is hidden beyond the tab bar")
            }

            HStack(spacing: BurinSpacing.sm) {
                // Settings can switch this off while the window is open.
                Observing(EditorFeatureSettings.shared) { features in
                    if fileSystem.rootPath != nil, features.isEnabled(.runConfigurations) {
                        Observing(worktreeSyncStatusStore) { store in
                            Observing(RunConfigurationManager.shared) { configurations in
                                runMenu(
                                    configurations.configurationToRun(activeFilePath: selectedFilePath),
                                    syncStatus: store.status(for: fileSystem.rootPath)
                                )
                            }
                        }
                    }
                }

                Button(action: {
                    commandPaletteMode = .files
                    showCommandPalette.toggle()
                                }, label: {
                    HStack(spacing: BurinSpacing.xs) {
                        Image(systemName: "magnifyingglass")
                        Text(L10n.shortcut(for: .commandPalette))
                            .fixedSize()
                            .foregroundColor(BurinColors.textMuted)
                    }
                })
                .burinControl(.compact)
                .help(L10n.withShortcut(L10n.Tooltip.quickOpen, for: .commandPalette))
                .accessibilityLabel(L10n.Accessibility.quickOpen)
                .accessibilityHint(L10n.TabBarExt.quickOpenHint)

                BurinIconButton(title: L10n.Tooltip.settings, systemImage: "gear",
                                help: L10n.withShortcut(L10n.TabBarExt.settingsHint, for: .settings)) {
                    NotificationCenter.default.post(name: .openSettings, object: nil)
                }
            }
            .padding(.horizontal, BurinSpacing.md)
        }
        .workbenchHeader()
        .background(colors.panelBackground)
        .accessibilityIdentifier("burin.tabBar")
    }

    private struct RunMenuInputs: Equatable {
        let configuration: RunConfiguration?
        let syncStatus: WorktreeSyncProgress?
    }

    private func runMenu(_ configuration: RunConfiguration?, syncStatus: WorktreeSyncProgress?) -> some View {
        RedrawBoundary(inputs: RunMenuInputs(configuration: configuration, syncStatus: syncStatus)) {
            RunConfigDropdown(
                configManager: RunConfigurationManager.shared,
                runnableConfig: configuration,
                syncStatus: syncStatus,
                onRun: launchRunConfiguration,
                onEditConfigurations: { showRunConfigurationEditor = true }
            )
        }
        .equatable()
    }

    private var allTabPaths: [String] {
        sortedPinnedTabs + sortedUnpinnedTabs
    }

    /// Pinned tabs in their original order within openTabPaths
    var sortedPinnedTabs: [String] {
        openTabPaths.filter { pinnedTabPaths.contains($0) }
    }

    /// Unpinned tabs in their original order within openTabPaths
    var sortedUnpinnedTabs: [String] {
        openTabPaths.filter { !pinnedTabPaths.contains($0) }
    }

    @ViewBuilder
    func tabItem(for path: String) -> some View {
        if let document = openDocuments[path] {
            Observing(document) { tabItem(for: path, hasUnsavedChanges: $0.hasUnsavedChanges) }
        } else {
            tabItem(for: path, hasUnsavedChanges: false)
        }
    }

    /// What a tab draws. On a switch, only the tab left and the tab chosen redraw.
    private struct TabInputs: Equatable {
        let path: String
        let isActive: Bool
        let isPreview: Bool
        let hasUnsavedChanges: Bool
        let pinnedTabPaths: Set<String>
    }

    private func tabItem(for path: String, hasUnsavedChanges: Bool) -> some View {
        FollowingFile(selection: services.selection) { selected in
            let inputs = TabInputs(
                path: path, isActive: selected == path, isPreview: previewTabPath == path,
                hasUnsavedChanges: hasUnsavedChanges, pinnedTabPaths: pinnedTabPaths
            )
            RedrawBoundary(inputs: inputs) { tabItem(inputs) }.equatable()
        }
    }

    private func tabItem(_ inputs: TabInputs) -> some View {
        let path = inputs.path
        return TabItemView(
            path: path,
            isActive: inputs.isActive,
            isPinned: inputs.pinnedTabPaths.contains(path),
            isPreview: inputs.isPreview,
            hasUnsavedChanges: inputs.hasUnsavedChanges,
            onSelect: {
                deactivateHomeDashboard()
                openToType(path)
            },
            onClose: { closeTab(path: path) },
            onDoubleClick: { if previewTabPath == path { promotePreviewTab() } },
            onMiddleClick: { closeTab(path: path) },
            contextMenu: { tabContextMenu(for: path) },
            openTabPaths: $openTabPaths,
            pinnedTabPaths: pinnedTabPaths
        )
    }
}

private struct WorktreeTitleBarPicker: View {
    let workspaceName: String
    let currentWorktreeTitle: String
    let worktreeOptions: [WorktreePickerOption]
    let onRevealProjectRoot: () -> Void
    let onAddRoot: () -> Void
    let onReanchor: () -> Void
    let onSwitchWorktree: (String) -> Void
    let onCreateWorktree: () -> Void
    let onManageWorktrees: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            Menu {
                Button(L10n.Worktrees.revealCurrentRoot) {
                    onRevealProjectRoot()
                }
                Button(L10n.Worktrees.addWorkspaceRoot) {
                    onAddRoot()
                }
                Button(L10n.Worktrees.reanchorWorkspace) {
                    onReanchor()
                }
                Divider()
                Button(L10n.Worktrees.manageWorktrees) {
                    onManageWorktrees()
                }
            } label: {
                pickerLabel(systemImage: "folder", title: workspaceName)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .help(L10n.Worktrees.workspacePickerHelp(workspaceName))
            .accessibilityLabel(L10n.Worktrees.workspacePickerHelp(workspaceName))

            Menu {
                ForEach(worktreeOptions) { option in
                    Button {
                        onSwitchWorktree(option.path)
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(option.title)
                                Text(option.subtitle)
                                    .font(.caption)
                            }
                        } icon: {
                            Image(systemName: option.isCurrent ? "checkmark" : "arrow.triangle.branch")
                        }
                    }
                    .disabled(option.isCurrent)
                }
                Divider()
                Button {
                    onCreateWorktree()
                } label: {
                    Label(L10n.Worktrees.createNewWorktree, systemImage: "plus")
                }
                Button {
                    onManageWorktrees()
                } label: {
                    Label(L10n.Worktrees.manageWorktrees, systemImage: "folder.badge.gearshape")
                }
            } label: {
                pickerLabel(systemImage: "arrow.triangle.branch", title: currentWorktreeTitle)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .help(L10n.Worktrees.worktreePickerHelp(currentWorktreeTitle))
            .accessibilityLabel(L10n.Worktrees.worktreePickerHelp(currentWorktreeTitle))
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func pickerLabel(systemImage: String, title: String) -> some View {
        HStack(spacing: BurinSpacing.xs) {
            Image(systemName: systemImage)
                .font(.burin(BurinFontSize.label, weight: .medium))
            Text(title)
                .font(.burin(BurinFontSize.body, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 140)
            Image(systemName: "chevron.down")
                .font(.burin(BurinFontSize.caption, weight: .semibold))
                .foregroundColor(.secondary)
        }
        .foregroundColor(.primary)
        .padding(.horizontal, BurinSpacing.sm)
        .padding(.vertical, BurinSpacing.xs)
        .background(BurinColors.surfaceChrome)
        .clipShape(RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous))
    }
}

/// Separate view for tab items — enables per-tab @State for hover tracking
/// without causing the entire tab bar to re-render on hover.
private struct TabItemView<MenuContent: View>: View {
    let path: String
    let isActive: Bool
    let isPinned: Bool
    let isPreview: Bool
    let hasUnsavedChanges: Bool
    let onSelect: () -> Void
    let onClose: () -> Void
    let onDoubleClick: () -> Void
    let onMiddleClick: () -> Void
    @ViewBuilder let contextMenu: () -> MenuContent
    @Binding var openTabPaths: [String]
    let pinnedTabPaths: Set<String>

    /// Goes back to false when the press ends or a drag takes it over, which
    /// calls no `onEnded`.
    @GestureState private var hasSelected = false

    var body: some View {
        let fileName = URL(fileURLWithPath: path).lastPathComponent

        EditorTabLabel(
            systemImage: FileIcons.icon(for: fileName),
            iconColor: FileIcons.color(for: fileName),
            title: fileName,
            help: path,
            isActive: isActive,
            isPreview: isPreview,
            isPinned: isPinned,
            hasUnsavedChanges: hasUnsavedChanges,
            closeHelp: L10n.withShortcut(L10n.TabBar.closeTab, for: .closeTab),
            onClose: onClose
        )
        // Fire the tab switch on mouse-down, not mouse-up, so clicks feel
        // instant even when the user is holding down to drag. DragGesture
        // with minimumDistance: 0 delivers onChanged at press-time.
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in if !hasSelected { onSelect() } }
                .updating($hasSelected) { _, hasSelected, _ in hasSelected = true }
        )
        .simultaneousGesture(
            TapGesture(count: 2).onEnded { onDoubleClick() }
        )
        .onMiddleClick { onMiddleClick() }
        .contextMenu { contextMenu() }
        .onDrag {
            NSItemProvider(object: path as NSString)
        }
        .onDrop(of: [.text], delegate: TabDropDelegate(
            targetPath: path,
            openTabPaths: $openTabPaths,
            pinnedTabPaths: pinnedTabPaths
        ))
    }
}

/// One editor tab's face, shared by file, Home, search-results, and canvas
/// tabs: a compact row with a quiet selected fill, and a close button that
/// appears on the selected tab or under the pointer. An unsaved tab shows a dot
/// in the close button's place until the pointer reaches it.
private struct EditorTabLabel: View {
    let systemImage: String
    let iconColor: Color
    let title: String
    var help: String?
    let isActive: Bool
    var isPreview = false
    var isPinned = false
    var hasUnsavedChanges = false
    let closeHelp: String
    let onClose: () -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: BurinSpacing.xsm) {
            Image(systemName: systemImage)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(iconColor)

            Text(title)
                .lineLimit(1)
                .help(help ?? title)

            trailingControl
        }
        .burinTabChrome(isActive: isActive, isHovered: isHovering, isPreview: isPreview)
        .onHover { isHovering = $0 }
    }

    @ViewBuilder private var trailingControl: some View {
        if isPinned {
            Image(systemName: "pin.fill")
                .font(.burin(BurinFontSize.caption))
                .foregroundStyle(BurinColors.textMuted)
                .frame(width: BurinTabChrome.closeSide, height: BurinTabChrome.closeSide)
                .help(L10n.TabBar.pinnedTab)
        } else if hasUnsavedChanges && !isHovering {
            Circle()
                .fill(BurinColors.textMuted)
                .frame(width: 6, height: 6)
                .frame(width: BurinTabChrome.closeSide, height: BurinTabChrome.closeSide)
        } else {
            let isShown = isActive || isHovering
            TabCloseButton(help: closeHelp, action: onClose)
                .opacity(isShown ? 1 : 0)
                .allowsHitTesting(isShown)
        }
    }
}

private struct TabCloseButton: View {
    let help: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.burin(BurinFontSize.caption, weight: .semibold))
                .foregroundStyle(BurinColors.textMuted)
                .frame(width: BurinTabChrome.closeSide, height: BurinTabChrome.closeSide)
                .background(
                    RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
                        .fill(isHovering ? BurinColors.hoverFill : .clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(help)
        .accessibilityLabel(L10n.TabBar.closeTab)
        .accessibilityHint(help)
    }
}

// MARK: - Context menu + other tab types

extension EditorView {

    func homeTabItem() -> some View {
        let isActive = isHomeTabActive

        return EditorTabLabel(
            systemImage: "house.fill",
            iconColor: BurinColors.accent,
            title: "Home",
            isActive: isActive,
            closeHelp: L10n.withShortcut(L10n.TabBar.closeTab, for: .closeTab),
            onClose: closeHomeDashboard
        )
        .onTapGesture {
            activateHomeDashboard()
        }
    }

    @ViewBuilder
    func tabContextMenu(for path: String) -> some View {
        let fileName = URL(fileURLWithPath: path).lastPathComponent

        Button(L10n.Common.save) {
            if openDocuments[path] != nil {
                Task { await saveDocument(at: path) }
            }
        }
        .keyboardShortcut("s", modifiers: .command)

        Divider()

        if pinnedTabPaths.contains(path) {
            Button(L10n.TabBar.unpinTab) {
                pinnedTabPaths.remove(path)
            }
        } else {
            Button(L10n.TabBar.pinTab) {
                // Pinning a preview tab promotes it to permanent
                if previewTabPath == path {
                    previewTabPath = nil
                }
                pinnedTabPaths.insert(path)
            }
        }

        Divider()

        Button(L10n.Common.close) { closeTab(path: path) }
            .keyboardShortcut("w", modifiers: .command)

        Button(L10n.TabBar.closeOthers) { closeOtherTabs(keeping: path) }

        Button(L10n.TabBar.closeToLeft) { closeTabsToLeft(of: path) }

        Button(L10n.TabBar.closeToRight) { closeTabsToRight(of: path) }

        Button(L10n.TabBarExt.closeAll) { closeAllTabs() }

        Divider()

        Button(L10n.Common.copyPath) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(path, forType: .string)
        }

        Button(L10n.Common.copyRelativePath) {
            let relative = relativePath(for: path)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(relative, forType: .string)
        }

        Button(L10n.TabBarExt.copyFileName) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(fileName, forType: .string)
        }

        Divider()

        Button(L10n.Common.revealInFinder) {
            NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "")
        }

        Button(L10n.TabBarExt.openInTerminal) {
            let dirURL = URL(fileURLWithPath: path).deletingLastPathComponent()
            let terminalURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
            NSWorkspace.shared.open([dirURL], withApplicationAt: terminalURL, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    func multibufferTabItem(for document: MultibufferDocument) -> some View {
        let isActive = activeMultibufferId == document.id

        return EditorTabLabel(
            systemImage: "rectangle.split.3x1",
            iconColor: BurinColors.accent,
            title: document.title,
            isActive: isActive,
            hasUnsavedChanges: document.hasDirtyExcerpts,
            closeHelp: "Close this search results tab"
        ) {
            openMultibuffers.removeAll { $0.id == document.id }
            if activeMultibufferId == document.id {
                activeMultibufferId = nil
            }
        }
        .onTapGesture {
            selectedFilePath = nil
            isHomeTabActive = false
            activeMultibufferId = document.id
            saveWorkspaceState()
        }
    }

    func canvasTabItem(for canvas: CanvasViewModel) -> some View {
        Observing(canvas) { canvasTab(for: $0) }
    }

    private func canvasTab(for canvas: CanvasViewModel) -> some View {
        let isActive = activeCanvasId == canvas.canvasId

        return EditorTabLabel(
            systemImage: "rectangle.on.rectangle.angled",
            iconColor: BurinColors.warning,
            title: canvas.title,
            isActive: isActive,
            closeHelp: "Close this canvas tab"
        ) {
            openCanvases.removeAll { $0.canvasId == canvas.canvasId }
            if activeCanvasId == canvas.canvasId {
                activeCanvasId = nil
            }
            saveWorkspaceState()
        }
        .onTapGesture {
            selectedFilePath = nil
            activeMultibufferId = nil
            isHomeTabActive = false
            activeCanvasId = canvas.canvasId
            saveWorkspaceState()
        }
    }

    func bottomPanelTabButton(_ title: String, tab: BottomPanelTab, icon: String, badge: Int = 0, shortcut: String? = nil) -> some View {
        BottomPanelTabButtonView(
            title: title,
            isSelected: bottomPanelTab == tab,
            icon: icon,
            badge: badge,
            shortcut: shortcut,
            action: { bottomPanelTab = tab }
        )
    }
}

/// Bottom panel tab button with hover tracking for smooth highlight feedback.
private struct BottomPanelTabButtonView: View {
    let title: String
    let isSelected: Bool
    let icon: String
    let badge: Int
    let shortcut: String?
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action, label: {
            HStack(spacing: BurinSpacing.xs) {
                Image(systemName: icon)
                    .font(.burin(BurinFontSize.label))
                Text(title)
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .lineLimit(1)
                    .fixedSize()
                if badge > 0 {
                    Text("\(badge)")
                        .font(.burin(BurinFontSize.caption, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, BurinSpacing.xs)
                        .padding(.vertical, 1)
                        .background(BurinColors.diffRemoved)
                        .continuousCornerRadius(BurinCornerRadius.sm)
                }
            }
            .foregroundColor(isSelected ? BurinColors.accent : .secondary)
            .padding(.horizontal, 10)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous)
                    .fill(isSelected ? BurinColors.accentWash
                          : isHovered ? BurinColors.hoverFill
                          : Color.clear)
            )
            .animation(BurinMotion.quick, value: isHovered)
        })
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(shortcut != nil ? "\(title) (\(shortcut!))" : title)
        .accessibilityLabel(title)
        .accessibilityHint(L10n.TabBarExt.bottomPanel(title))
    }
}
