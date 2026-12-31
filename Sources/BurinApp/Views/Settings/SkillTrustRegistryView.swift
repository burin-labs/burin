//
//  SkillTrustRegistryView.swift
//  burin
//
//  Settings screen for browsing resolved Harn skills, their provenance
//  state, and the local trusted signer registry at ~/.harn/trusted-signers.
//

import BurinCore
import SwiftUI

struct SkillTrustRegistryView: View {
    let projectRoot: String

    @StateObject private var store = SkillTrustRegistryStore()
    @State private var showAddSignerSheet = false
    @State private var selectedSkill: SkillTrustRegistrySkillRecord?

    var body: some View {
        SkillTrustRegistryContent(
            snapshot: SkillTrustRegistrySnapshot(
                trustedSigners: store.trustedSigners,
                skills: store.skills,
                loadError: store.loadError,
                isRefreshing: store.isRefreshing
            ),
            onRefresh: { store.refresh(projectRoot: projectRoot) },
            onAddSigner: { showAddSignerSheet = true },
            onRemoveSigner: { fingerprint in
                Task {
                    await store.removeSigner(fingerprint: fingerprint, projectRoot: projectRoot)
                }
            },
            onSelectSkill: { skill in selectedSkill = skill }
        )
        .onAppear { store.refresh(projectRoot: projectRoot) }
        .sheet(isPresented: $showAddSignerSheet) {
            AddSignerSheet(projectRoot: projectRoot, store: store)
        }
        .sheet(item: $selectedSkill) { skill in
            SkillTrustDetailSheet(skill: skill)
        }
    }
}

private struct SkillTrustRegistryContent: View {
    let snapshot: SkillTrustRegistrySnapshot
    let onRefresh: () -> Void
    let onAddSigner: () -> Void
    let onRemoveSigner: (String) -> Void
    let onSelectSkill: (SkillTrustRegistrySkillRecord) -> Void

    private let signerColumns: [CGFloat] = [240, 160, 150, 32]
    private let skillColumns: [CGFloat] = [180, 70, 90, 150, 200]
    // Fixed natural widths of each table (column sums + 12pt inter-column
    // spacing + 12pt row insets). The tables scroll horizontally within these
    // widths so they never force the settings pane (and sidebar) off-screen.
    private let signerTableWidth: CGFloat = 642
    private let skillTableWidth: CGFloat = 762

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            if let loadError = snapshot.loadError {
                errorBanner(loadError)
            }
            trustedSignersSection
            discoveredSkillsSection
        }
        .settingsSectionCard()
        .settingsSearchAnchor(SettingsRow.skillTrust)
    }

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                Text(SettingsRow.skillTrust.title)
                    .font(.burin(BurinFontSize.title, weight: .semibold))
                Text(SettingsRow.skillTrust.help)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.textMuted)
            }
            Spacer()
            if snapshot.isRefreshing {
                ProgressView()
                    .controlSize(.small)
            }
            Button(SettingsL10n.Skills.refresh, action: onRefresh)
                .font(.burin(BurinFontSize.label))
        }
    }

    private func errorBanner(_ message: String) -> some View {
        Text(message)
            .font(.burin(BurinFontSize.caption))
            .foregroundColor(BurinColors.danger.opacity(0.9))
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(BurinColors.danger.opacity(0.08))
            .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private var trustedSignersSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(SettingsL10n.SkillTrust.trustedSigners)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                Spacer()
                Button(SettingsL10n.SkillTrust.addSigner, action: onAddSigner)
                    .font(.burin(BurinFontSize.label, weight: .medium))
            }
            tableCard(width: signerTableWidth) {
                tableHeader(
                    columns: signerColumns,
                    titles: [
                        SettingsL10n.SkillTrust.fingerprint,
                        SettingsL10n.SkillTrust.label,
                        SettingsL10n.SkillTrust.added,
                        ""
                    ]
                )
                if snapshot.trustedSigners.isEmpty {
                    emptyRow(SettingsL10n.SkillTrust.noTrustedSigners)
                } else {
                    ForEach(snapshot.trustedSigners) { signer in
                        signerRow(signer)
                    }
                }
            }
        }
    }

    private func signerRow(_ signer: SkillTrustRegistryTrustedSigner) -> some View {
        HStack(spacing: 12) {
            Text(signer.fingerprint)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: signerColumns[0], alignment: .leading)
            Text(signer.label?.isEmpty == false ? signer.label ?? "" : "—")
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(signer.label?.isEmpty == false ? .primary : BurinColors.textMuted)
                .lineLimit(1)
                .frame(width: signerColumns[1], alignment: .leading)
            Text(signer.formattedAddedAt)
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(BurinColors.textMuted)
                .frame(width: signerColumns[2], alignment: .leading)
            Button(action: { onRemoveSigner(signer.fingerprint) }, label: {
                Image(systemName: "trash")
                    .foregroundColor(BurinColors.danger.opacity(0.85))
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .help(SettingsL10n.SkillTrust.removeSigner)
            .frame(width: signerColumns[3], alignment: .center)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.primary.opacity(0.02))
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private var discoveredSkillsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(SettingsL10n.SkillTrust.discoveredSkills)
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
            tableCard(width: skillTableWidth) {
                tableHeader(
                    columns: skillColumns,
                    titles: [
                        SettingsL10n.SkillTrust.skillName,
                        SettingsL10n.SkillTrust.version,
                        SettingsL10n.SkillTrust.sourceLayer,
                        SettingsL10n.SkillTrust.provenance,
                        SettingsL10n.SkillTrust.signerFingerprint
                    ]
                )
                if snapshot.skills.isEmpty {
                    emptyRow(SettingsL10n.SkillTrust.noResolvedSkills)
                } else {
                    ForEach(snapshot.skills) { skill in
                        Button(action: { onSelectSkill(skill) }, label: {
                            skillRow(skill)
                        })
                        .buttonStyle(.plain)
                        .plainButtonHover()
                    }
                }
            }
        }
    }

    private func skillRow(_ skill: SkillTrustRegistrySkillRecord) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(skill.name)
                    .font(.burin(BurinFontSize.body, weight: .semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                if !skill.description.isEmpty {
                    Text(skill.description)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(BurinColors.textMuted)
                        .lineLimit(1)
                }
            }
            .frame(width: skillColumns[0], alignment: .leading)
            Text(skill.versionDisplay)
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(skill.version == nil ? BurinColors.textMuted : .primary)
                .frame(width: skillColumns[1], alignment: .leading)
            Text(skill.sourceLayer)
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(BurinColors.textMuted)
                .frame(width: skillColumns[2], alignment: .leading)
            provenanceBadge(skill.provenance)
                .frame(width: skillColumns[3], alignment: .leading)
            Text(skill.signerFingerprint ?? "—")
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(skill.signerFingerprint == nil ? BurinColors.textMuted : .primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: skillColumns[4], alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.02))
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func provenanceBadge(_ provenance: SkillTrustRegistryProvenance) -> some View {
        Text(provenance.label)
            .font(.burin(BurinFontSize.caption, weight: .semibold))
            .foregroundColor(provenance.foregroundColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(provenance.backgroundColor)
            .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func tableCard<Content: View>(
        width: CGFloat,
        @ViewBuilder content: () -> Content
    ) -> some View {
        // The card fills the pane; its fixed-width table scrolls horizontally
        // inside it rather than imposing a min width on the whole settings view.
        ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 8) {
                content()
            }
            .frame(width: width, alignment: .leading)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BurinColors.surfaceSubtle)
        .continuousCornerRadius(BurinCornerRadius.md)
    }

    private func tableHeader(columns: [CGFloat], titles: [String]) -> some View {
        HStack(spacing: 12) {
            ForEach(Array(titles.enumerated()), id: \.offset) { index, title in
                Text(title)
                    .font(.burin(BurinFontSize.caption, weight: .semibold))
                    .foregroundColor(BurinColors.textMuted)
                    .frame(width: columns[index], alignment: .leading)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
    }

    private func emptyRow(_ message: String) -> some View {
        Text(message)
            .font(.burin(BurinFontSize.body))
            .foregroundColor(BurinColors.textMuted)
            .padding(.horizontal, 12)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.02))
            .continuousCornerRadius(BurinCornerRadius.sm)
    }
}

private struct AddSignerSheet: View {
    let projectRoot: String
    @ObservedObject var store: SkillTrustRegistryStore
    @Environment(\.dismiss) private var dismiss

    @State private var sourceInput: String = ""
    @State private var labelInput: String = ""
    @State private var submitError: String?
    @State private var isSubmitting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(SettingsL10n.SkillTrust.addTrustedSigner)
                .font(.burin(BurinFontSize.title, weight: .semibold))
            Text(SettingsL10n.SkillTrust.addTrustedSignerHelp)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(BurinColors.textMuted)
            TextField(SettingsL10n.SkillTrust.signerSourcePlaceholder, text: $sourceInput)
                .textFieldStyle(.burin)
            TextField(SettingsL10n.SkillTrust.optionalLabel, text: $labelInput)
                .textFieldStyle(.burin)
            if let submitError {
                Text(submitError)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.danger.opacity(0.9))
            }
            Spacer()
            HStack {
                Spacer()
                Button(L10n.Common.cancel) { dismiss() }
                    .buttonStyle(.burinStandard)
                Button(isSubmitting ? SettingsL10n.SkillTrust.adding : SettingsL10n.SkillTrust.addSignerButton) {
                    addSigner()
                }
                .buttonStyle(.burinPrimary)
                .disabled(sourceInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSubmitting)
            }
        }
        .padding(20)
        .frame(width: 520, height: 220)
    }

    private func addSigner() {
        isSubmitting = true
        submitError = nil
        Task {
            do {
                try await store.importSigner(
                    source: sourceInput,
                    label: labelInput,
                    projectRoot: projectRoot
                )
                dismiss()
            } catch {
                submitError = error.localizedDescription
            }
            isSubmitting = false
        }
    }
}

private struct SkillTrustDetailSheet: View {
    let skill: SkillTrustRegistrySkillRecord
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(skill.name)
                        .font(.burin(BurinFontSize.title, weight: .semibold))
                    Text(skill.origin)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(BurinColors.textMuted)
                        .textSelection(.enabled)
                }
                Spacer()
                Text(skill.provenance.label)
                    .font(.burin(BurinFontSize.caption, weight: .semibold))
                    .foregroundColor(skill.provenance.foregroundColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(skill.provenance.backgroundColor)
                    .continuousCornerRadius(BurinCornerRadius.sm)
                Button(action: { dismiss() }, label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.burin(BurinFontSize.title))
                        .foregroundColor(BurinColors.textMuted)
                })
                .buttonStyle(.plain)
                .plainButtonHover()
            }
            Divider()
            Text(SettingsL10n.SkillTrust.skillPreview)
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
            ScrollView {
                ChatMarkdownView(text: skill.markdownBody, isStreaming: false)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .padding(12)
            .background(BurinColors.surfaceSubtle)
            .continuousCornerRadius(BurinCornerRadius.sm)
            Text(SettingsL10n.SkillTrust.rawFrontmatterJSON)
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
            ScrollView {
                Text(skill.manifestJSON)
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .padding(12)
            .background(BurinColors.surfaceSubtle)
            .continuousCornerRadius(BurinCornerRadius.sm)
        }
        .padding(20)
        .frame(width: 860, height: 680)
    }
}

@MainActor
final class SkillTrustRegistryStore: ObservableObject {
    @Published var trustedSigners: [SkillTrustRegistryTrustedSigner] = []
    @Published var skills: [SkillTrustRegistrySkillRecord] = []
    @Published var loadError: String?
    @Published var isRefreshing = false

    private let service: SkillTrustRegistryService

    init(service: SkillTrustRegistryService = SkillTrustRegistryService()) {
        self.service = service
    }

    func refresh(projectRoot: String) {
        isRefreshing = true
        Task.detached(priority: .userInitiated) { [service] in
            let result: Result<SkillTrustRegistrySnapshot, Error>
            do {
                result = .success(try service.loadSnapshot(projectRoot: projectRoot))
            } catch {
                result = .failure(error)
            }
            await MainActor.run {
                switch result {
                case .success(let snapshot):
                    self.trustedSigners = snapshot.trustedSigners
                    self.skills = snapshot.skills
                    self.loadError = snapshot.loadError
                case .failure(let error):
                    self.trustedSigners = []
                    self.skills = []
                    self.loadError = error.localizedDescription
                }
                self.isRefreshing = false
            }
        }
    }

    func importSigner(source: String, label: String, projectRoot: String) async throws {
        try await Task.detached(priority: .userInitiated) { [service] in
            try service.importSigner(source: source, label: label, projectRoot: projectRoot)
        }.value
        refresh(projectRoot: projectRoot)
    }

    func removeSigner(fingerprint: String, projectRoot: String) async {
        do {
            try await Task.detached(priority: .userInitiated) { [service] in
                try service.removeSigner(fingerprint: fingerprint)
            }.value
            refresh(projectRoot: projectRoot)
        } catch {
            loadError = error.localizedDescription
        }
    }
}

struct SkillTrustRegistrySnapshot: Equatable {
    let trustedSigners: [SkillTrustRegistryTrustedSigner]
    let skills: [SkillTrustRegistrySkillRecord]
    let loadError: String?
    let isRefreshing: Bool
}

struct SkillTrustRegistryTrustedSigner: Identifiable, Equatable {
    let fingerprint: String
    let label: String?
    let addedAt: Date?
    let hasPublicKey: Bool

    var id: String { fingerprint }

    var formattedAddedAt: String {
        guard let addedAt else { return "—" }
        return Self.formatter.string(from: addedAt)
    }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
}

struct SkillTrustRegistrySkillRecord: Identifiable, Equatable {
    let id: String
    let name: String
    let description: String
    let version: String?
    let sourceLayer: String
    let provenance: SkillTrustRegistryProvenance
    let signerFingerprint: String?
    let origin: String
    let markdownBody: String
    let manifestJSON: String

    var versionDisplay: String { version?.isEmpty == false ? version ?? "" : "—" }
}

enum SkillTrustRegistryProvenance: Equatable {
    case trusted
    case signedUnknownSigner
    case unsigned

    static func resolve(
        signature: SkillTrustRegistrySignatureEnvelope?,
        verification: HarnSkillVerification?
    ) -> SkillTrustRegistryProvenance {
        guard signature != nil else { return .unsigned }
        guard verification?.isVerified == true else { return .signedUnknownSigner }
        return .trusted
    }

    var label: String {
        switch self {
        case .trusted:
            return String(localized: "trusted")
        case .signedUnknownSigner:
            return String(localized: "signed (unknown signer)")
        case .unsigned:
            return String(localized: "unsigned")
        }
    }

    var foregroundColor: Color {
        switch self {
        case .trusted:
            return BurinColors.success
        case .signedUnknownSigner:
            return BurinColors.warning
        case .unsigned:
            return BurinColors.textMuted
        }
    }

    var backgroundColor: Color {
        switch self {
        case .trusted:
            return BurinColors.success.opacity(0.14)
        case .signedUnknownSigner:
            return BurinColors.warning.opacity(0.14)
        case .unsigned:
            return BurinColors.textMuted.opacity(0.14)
        }
    }
}

struct SkillTrustRegistryService: Sendable {
    var homeURL: @Sendable () -> URL = { URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true) }
    var importSignerCommand: @Sendable (_ source: String, _ homeURL: URL) throws -> HarnTrustedSignerImportResult = { source, homeURL in
        try HarnSkillsCLI.shared.trustAdd(from: source, homeDirectory: homeURL.path)
    }

    func loadSnapshot(projectRoot: String) throws -> SkillTrustRegistrySnapshot {
        SkillTrustRegistrySnapshot(
            trustedSigners: try loadTrustedSigners(),
            skills: try loadSkills(projectRoot: projectRoot),
            loadError: nil,
            isRefreshing: false
        )
    }

    func loadTrustedSigners() throws -> [SkillTrustRegistryTrustedSigner] {
        let registryURL = trustedSignerDirectory()
        guard FileManager.default.fileExists(atPath: registryURL.path) else { return [] }
        let entries = try FileManager.default.contentsOfDirectory(
            at: registryURL,
            includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]
        )
        let pubURLs = entries.filter { $0.pathExtension == "pub" }
        let metaURLs = entries.filter { $0.pathExtension == "meta" }
        let fingerprints = Set(pubURLs.map { $0.deletingPathExtension().lastPathComponent })
            .union(metaURLs.map { $0.deletingPathExtension().lastPathComponent })
        return try fingerprints.sorted().map { fingerprint in
            let meta = try loadMetadata(fingerprint: fingerprint, registryURL: registryURL)
            let pubURL = registryURL.appendingPathComponent("\(fingerprint).pub")
            let hasPublicKey = FileManager.default.fileExists(atPath: pubURL.path)
            let creationDate = (try? pubURL.resourceValues(forKeys: [.creationDateKey]).creationDate)
                ?? (try? registryURL
                    .appendingPathComponent("\(fingerprint).meta")
                    .resourceValues(forKeys: [.creationDateKey]).creationDate)
            return SkillTrustRegistryTrustedSigner(
                fingerprint: fingerprint,
                label: meta?.label,
                addedAt: meta?.addedAt ?? creationDate,
                hasPublicKey: hasPublicKey
            )
        }
    }

    func loadSkills(projectRoot: String) throws -> [SkillTrustRegistrySkillRecord] {
        let normalizedProjectRoot = projectRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundledSkillsDir = BurinCoreResources.bundle.url(forResource: "skills", withExtension: nil)?.path
        let entries = try HarnSkillsCLI.shared.resolved(
            projectRoot: normalizedProjectRoot.isEmpty ? nil : normalizedProjectRoot,
            bundledSkillsDir: bundledSkillsDir,
            includeShadowed: true
        )
        return entries
            .filter { !$0.shadowed }
            .sorted { $0.skillID.localizedCaseInsensitiveCompare($1.skillID) == .orderedAscending }
            .map { entry in
                buildSkillRecord(
                    entry: entry,
                    projectRoot: normalizedProjectRoot.isEmpty ? nil : normalizedProjectRoot,
                    bundledSkillsDir: bundledSkillsDir
                )
            }
    }

    func importSigner(source: String, label: String, projectRoot: String) throws {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SkillTrustRegistryError("Signer source cannot be empty.")
        }
        let registryHome = homeURL()
        let registryURL = trustedSignerDirectory()
        try FileManager.default.createDirectory(at: registryURL, withIntermediateDirectories: true)
        if looksLikeHexSignerID(trimmed) {
            try writeMetadata(
                TrustedSignerMetadata(
                    label: normalizedLabel.isEmpty ? nil : normalizedLabel,
                    addedAt: Date()
                ),
                fingerprint: trimmed.lowercased()
            )
            return
        }
        let resolvedSource = resolveSignerSource(trimmed, projectRoot: projectRoot)
        let imported = try importSignerCommand(resolvedSource, registryHome)
        try setPermissions(atPath: imported.path, mode: 0o644)
        try writeMetadata(
            TrustedSignerMetadata(
                label: normalizedLabel.isEmpty ? nil : normalizedLabel,
                addedAt: Date()
            ),
            fingerprint: imported.fingerprint
        )
    }

    func removeSigner(fingerprint: String) throws {
        let registryURL = trustedSignerDirectory()
        let pubURL = registryURL.appendingPathComponent("\(fingerprint).pub")
        let metaURL = registryURL.appendingPathComponent("\(fingerprint).meta")
        if FileManager.default.fileExists(atPath: pubURL.path) {
            try FileManager.default.removeItem(at: pubURL)
        }
        if FileManager.default.fileExists(atPath: metaURL.path) {
            try FileManager.default.removeItem(at: metaURL)
        }
    }

    func trustedSignerDirectory(homeURL overrideHomeURL: URL? = nil) -> URL {
        (overrideHomeURL ?? homeURL())
            .appendingPathComponent(".harn", isDirectory: true)
            .appendingPathComponent("trusted-signers", isDirectory: true)
    }

    private func buildSkillRecord(
        entry: HarnSkillInfo,
        projectRoot: String?,
        bundledSkillsDir: String?
    ) -> SkillTrustRegistrySkillRecord {
        let inspection = try? HarnSkillsCLI.shared.inspect(
            skillID: entry.skillID,
            projectRoot: projectRoot,
            bundledSkillsDir: bundledSkillsDir
        )
        let signature = inspection?.skillPath.flatMap(SkillTrustRegistrySignatureEnvelope.load)
        let verification = inspection?.skillPath.flatMap {
            try? HarnSkillsCLI.shared.verify(skillPath: $0, homeDirectory: homeURL().path)
        }
        return SkillTrustRegistrySkillRecord(
            id: "\(entry.skillID)|\(entry.origin)",
            name: inspection?.name.isEmpty == false ? inspection?.name ?? entry.skillID : entry.skillID,
            description: inspection?.description.isEmpty == false ? inspection?.description ?? "" : entry.description,
            version: inspection?.version,
            sourceLayer: sourceLayer(for: entry, bundledSkillsDir: bundledSkillsDir, projectRoot: projectRoot),
            provenance: SkillTrustRegistryProvenance.resolve(signature: signature, verification: verification),
            signerFingerprint: signature?.signerFingerprint,
            origin: entry.origin,
            markdownBody: inspection?.body ?? "",
            manifestJSON: inspection?.frontmatterJSON ?? "{}"
        )
    }

    private func sourceLayer(
        for entry: HarnSkillInfo,
        bundledSkillsDir: String?,
        projectRoot: String?
    ) -> String {
        let origin = entry.origin
        if origin.contains("/.harn/skills-cache/") || origin.contains("/.harn/packages/") {
            return "plugin"
        }
        if let bundledSkillsDir, origin.hasPrefix(bundledSkillsDir) {
            return "bundled"
        }
        let homePath = homeURL().path
        if origin.hasPrefix(homePath) {
            return "user"
        }
        if let projectRoot, !projectRoot.isEmpty, origin.hasPrefix(projectRoot) {
            return "project"
        }
        if entry.layer == "package" {
            return "plugin"
        }
        return "bundled"
    }

    private func resolveSignerSource(_ input: String, projectRoot: String) -> String {
        if input.contains("://") {
            return input
        }
        let expanded = (input as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return expanded
        }
        let normalizedProjectRoot = projectRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedProjectRoot.isEmpty else { return expanded }
        return URL(fileURLWithPath: normalizedProjectRoot)
            .appendingPathComponent(expanded)
            .standardizedFileURL
            .path
    }

    private func loadMetadata(
        fingerprint: String,
        registryURL: URL
    ) throws -> TrustedSignerMetadata? {
        let metaURL = registryURL.appendingPathComponent("\(fingerprint).meta")
        guard FileManager.default.fileExists(atPath: metaURL.path) else { return nil }
        let data = try Data(contentsOf: metaURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(TrustedSignerMetadata.self, from: data)
    }

    private func writeMetadata(_ metadata: TrustedSignerMetadata, fingerprint: String) throws {
        let registryURL = trustedSignerDirectory()
        try FileManager.default.createDirectory(at: registryURL, withIntermediateDirectories: true)
        let metaURL = registryURL.appendingPathComponent("\(fingerprint).meta")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(metadata)
        try data.write(to: metaURL, options: .atomic)
        try setPermissions(atPath: metaURL.path, mode: 0o600)
    }

    private func setPermissions(atPath path: String, mode: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
    }

    private func looksLikeHexSignerID(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 16 else { return false }
        return trimmed.unicodeScalars.allSatisfy { scalar in
            CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains(scalar)
        }
    }
}

private struct TrustedSignerMetadata: Codable, Equatable {
    let label: String?
    let addedAt: Date?

    private enum CodingKeys: String, SnakeCaseCodingKey { case label, addedAt }
}

struct SkillTrustRegistrySignatureEnvelope: Decodable, Equatable {
    let schema: String
    let signerFingerprint: String

    private enum CodingKeys: String, SnakeCaseCodingKey { case schema, signerFingerprint }

    static func load(skillPath: String) -> SkillTrustRegistrySignatureEnvelope? {
        let signaturePath = skillPath + ".sig"
        guard FileManager.default.fileExists(atPath: signaturePath),
              let data = FileManager.default.contents(atPath: signaturePath) else {
            return nil
        }
        return try? JSONDecoder().decode(SkillTrustRegistrySignatureEnvelope.self, from: data)
    }
}

private struct SkillTrustRegistryError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

#Preview("Skill trust registry") {
    SkillTrustRegistryContent(
        snapshot: SkillTrustRegistrySnapshot(
            trustedSigners: [
                SkillTrustRegistryTrustedSigner(
                    fingerprint: "02488db042c9242ac7cd3554f8bc47099a3e1ff3f0d696906b57678f976f6064",
                    label: "Release signer",
                    addedAt: Date(timeIntervalSince1970: 1_712_000_000),
                    hasPublicKey: true
                ),
                SkillTrustRegistryTrustedSigner(
                    fingerprint: "4d85be174d4ba52c8174ef59a4df12c421ecb6bf97e1bb3db4bd77adf1e5d770",
                    label: "Partner registry",
                    addedAt: Date(timeIntervalSince1970: 1_713_000_000),
                    hasPublicKey: true
                )
            ],
            skills: [
                SkillTrustRegistrySkillRecord(
                    id: "deploy|trusted",
                    name: "deploy",
                    description: "Ship the current service to production.",
                    version: "1.2.0",
                    sourceLayer: "project",
                    provenance: .trusted,
                    signerFingerprint: "02488db042c9242ac7cd3554f8bc47099a3e1ff3f0d696906b57678f976f6064",
                    origin: "/workspace/.harn/skills/deploy/SKILL.md",
                    markdownBody: "# Deploy\n\nFollow the release checklist.",
                    manifestJSON: "{\n  \"name\" : \"deploy\",\n  \"version\" : \"1.2.0\"\n}"
                ),
                SkillTrustRegistrySkillRecord(
                    id: "review|signed",
                    name: "review",
                    description: "Audit a code change with the full checklist.",
                    version: nil,
                    sourceLayer: "plugin",
                    provenance: .signedUnknownSigner,
                    signerFingerprint: "4d85be174d4ba52c8174ef59a4df12c421ecb6bf97e1bb3db4bd77adf1e5d770",
                    origin: "/workspace/.harn/skills-cache/review/SKILL.md",
                    markdownBody: "# Review\n\nInspect diffs for regressions.",
                    manifestJSON: "{\n  \"name\" : \"review\"\n}"
                ),
                SkillTrustRegistrySkillRecord(
                    id: "notes|unsigned",
                    name: "notes",
                    description: "Capture meeting notes.",
                    version: "0.3.0",
                    sourceLayer: "bundled",
                    provenance: .unsigned,
                    signerFingerprint: nil,
                    origin: "/Applications/Burin.app/Contents/Resources/skills/notes/SKILL.md",
                    markdownBody: "# Notes\n\nSummarize the discussion.",
                    manifestJSON: "{\n  \"name\" : \"notes\",\n  \"version\" : \"0.3.0\"\n}"
                )
            ],
            loadError: nil,
            isRefreshing: false
        ),
        onRefresh: {},
        onAddSigner: {},
        onRemoveSigner: { _ in },
        onSelectSkill: { _ in }
    )
    .padding()
    .frame(width: 1_220, height: 760)
}
