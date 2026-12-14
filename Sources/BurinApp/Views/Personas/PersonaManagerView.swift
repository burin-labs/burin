//
//  PersonaManagerView.swift
//  BurinApp
//
//  Top-level persona manager surface: a sidebar with bundled / repo /
//  workspace sections on the left, the selected persona's detail + actions
//  on the right. Opened from the AgentMode header and from the app menu.
//

import SwiftUI
import BurinCore

struct PersonaManagerView: View {
    @StateObject var store: PersonaManagerStore
    /// Resolves the project root for persona supervision sub-sheets so
    /// they invoke Harn against the right state directory.
    var projectRootProvider: () -> String? = { nil }

    @State private var showInstallSheet: Bool = false
    @State private var showFixtureSheet: Bool = false
    @State private var fixtureToRun: PersonaFixture?
    @State private var showMergeCaptainSupervision: Bool = false

    var body: some View {
        HSplitView {
            sidebar
                .frame(minWidth: 240, idealWidth: 260, maxWidth: 320)

            detail
                .frame(minWidth: 380)
        }
        .frame(minWidth: 720, minHeight: 520)
        .task {
            await store.reload()
        }
        .sheet(isPresented: $showInstallSheet) {
            if let manifest = store.selectedManifest {
                PersonaInstallSheet(manifest: manifest, store: store) {
                    showInstallSheet = false
                }
            }
        }
        .sheet(isPresented: $showFixtureSheet) {
            if let manifest = store.selectedManifest, let fixture = fixtureToRun {
                PersonaFixtureRunSheet(
                    manifest: manifest,
                    fixture: fixture,
                    store: store
                ) {
                    showFixtureSheet = false
                }
            }
        }
        .sheet(isPresented: $showMergeCaptainSupervision) {
            MergeCaptainSupervisionView(
                store: MergeCaptainSupervisionStore(
                    projectRoot: projectRootProvider
                ),
                onClose: { showMergeCaptainSupervision = false }
            )
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "person.crop.square.badge.gearshape")
                    .foregroundColor(BurinColors.accent)
                Text("Personas")
                    .font(.burin(BurinFontSize.subheadline, weight: .semibold))
                Spacer()
                if store.isLoading {
                    ProgressView().scaleEffect(0.6)
                }
                Button(action: { Task { await store.reload() } }, label: {
                    Image(systemName: "arrow.clockwise")
                })
                .buttonStyle(.plain)
                .help("Reload personas")
            }
            .padding(12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    sectionList(title: String(localized: "Repository"), source: .repo)
                    sectionList(title: String(localized: "Workspace"), source: .workspace)
                    sectionList(title: String(localized: "Bundled"), source: .package)
                }
                .padding(12)
            }
        }
        .background(BurinColors.surfaceSubtle.opacity(0.4))
    }

    private func sectionList(title: String, source: PersonaSource) -> some View {
        let items = store.snapshot.bySource(source)
        return Group {
            if !items.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(title)
                        .font(.burin(BurinFontSize.label, weight: .semibold))
                        .foregroundColor(.secondary)
                    ForEach(items) { manifest in
                        sidebarRow(manifest)
                    }
                }
            }
        }
    }

    private func sidebarRow(_ manifest: PersonaManifest) -> some View {
        let selected = store.selectedManifestId == manifest.id
        return Button(action: { store.select(manifest) }, label: {
            HStack(spacing: 8) {
                Image(systemName: manifest.iconName)
                    .foregroundColor(BurinColors.accent)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(manifest.name)
                        .font(.burin(BurinFontSize.body, weight: .medium))
                        .foregroundColor(.primary)
                    Text("v\(manifest.version), \(manifest.autonomy.displayName)")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                }
                Spacer()
                if manifest.requiresReview {
                    Circle().fill(Color.orange).frame(width: 6, height: 6)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(selected ? BurinColors.accentSubtle : Color.clear)
            .continuousCornerRadius(BurinCornerRadius.sm)
        })
        .buttonStyle(.plain)
        .plainButtonHover()
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        if let manifest = store.selectedManifest {
            PersonaDetailView(
                manifest: manifest,
                onInstall: { showInstallSheet = true },
                onUninstall: { scope in store.uninstall(id: manifest.id, scope: scope) },
                onRunFixture: { fixture in
                    fixtureToRun = fixture
                    showFixtureSheet = true
                },
                onOpenSupervision: manifest.name == "merge_captain"
                    ? { showMergeCaptainSupervision = true }
                    : nil
            )
        } else {
            VStack(spacing: 8) {
                Image(systemName: "person.crop.square.badge.gearshape")
                    .font(.system(size: 36))
                    .foregroundColor(BurinColors.accent.opacity(0.3))
                Text("No personas available")
                    .font(.burin(BurinFontSize.subheadline, weight: .semibold))
                    .foregroundColor(.secondary)
                Text("Persona packages are discovered locally. Reload to fetch them from disk.")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
