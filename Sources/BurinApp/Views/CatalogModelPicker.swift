//
//  CatalogModelPicker.swift
//  BurinApp
//
//  Shared catalog-driven model picker for every IDE surface.
//

import SwiftUI
import BurinCore

struct CatalogModelPickerButton: View {
    @ObservedObject var modelRegistry: ModelRegistry
    /// Its `.env` can hold the key a turn would use.
    let projectRoot: String?

    let accessibilityIdentifier: String
    let isProviderConfigured: (LLMProviderType) -> Bool
    /// Wrap a long model name onto more lines instead of keeping it on one, for narrow panels.
    let wraps: Bool
    let onSelection: ((LLMModel) -> Void)?

    @State private var isPresented = false

    init(
        modelRegistry: ModelRegistry,
        projectRoot: String?,
        accessibilityIdentifier: String,
        isProviderConfigured: @escaping (LLMProviderType) -> Bool,
        wraps: Bool = false,
        onSelection: ((LLMModel) -> Void)? = nil
    ) {
        self.modelRegistry = modelRegistry
        self.projectRoot = projectRoot
        self.accessibilityIdentifier = accessibilityIdentifier
        self.isProviderConfigured = isProviderConfigured
        self.wraps = wraps
        self.onSelection = onSelection
    }

    var body: some View {
        let _: Void = BodyCounts.note(Self.self)
        let route = modelRegistry.selectedRoute(in: projectRoot)
        Button(action: { isPresented.toggle() }, label: {
            HStack(spacing: 4) {
                // While loading there is no model yet, so no route to name.
                Text(modelRegistry.isAwaitingAutomaticModel
                     ? modelRegistry.selectedModelStatusName
                     : "\(modelRegistry.selectedModelStatusName) (\(route.shortLabel))")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                    .lineLimit(wraps ? nil : 1)
                    .fixedSize(horizontal: false, vertical: wraps)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
        })
        .buttonStyle(.plain)
        .plainButtonHover()
        .fixedSize(horizontal: !wraps, vertical: true)
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            CatalogModelPickerContent(
                modelRegistry: modelRegistry,
                projectRoot: projectRoot,
                isProviderConfigured: isProviderConfigured,
                onSelection: { model in
                    onSelection?(model)
                    isPresented = false
                }
            )
            .frame(width: 590, height: 540)
        }
        .accessibilityIdentifier(accessibilityIdentifier)
        .accessibilityLabel("Model picker")
        .accessibilityValue(
            "\(modelRegistry.selectedProvider.rawValue), \(modelRegistry.selectedModelDisplayName), "
                + "\(route.displayLabel), \(modelRegistry.selectionOriginLabel)"
        )
    }
}

struct CatalogModelPickerContent: View {
    @ObservedObject var modelRegistry: ModelRegistry
    /// Its `.env` can hold the key a turn would use.
    let projectRoot: String?

    /// Extra credential knowledge the embedding surface already has. Every
    /// read ORs this with `ModelProviderStatus.isConfigured`, so the default
    /// contributes nothing rather than asserting a key exists. It used to
    /// default to `{ _ in true }`, which made the settings pane — the one
    /// caller that passes nothing — label every row as configured whether or
    /// not a key was saved.
    let isProviderConfigured: (LLMProviderType) -> Bool
    let onSelection: ((LLMModel) -> Void)?
    let scrollsContent: Bool

    @State private var showsCatalog = false
    @State private var searchText = ""
    @State private var expandedProviders: Set<String> = []
    @State private var didSeedExpansion = false
    @State private var showsLegacy = false

    init(
        modelRegistry: ModelRegistry,
        projectRoot: String? = nil,
        showsCatalog: Bool = false,
        scrollsContent: Bool = true,
        isProviderConfigured: @escaping (LLMProviderType) -> Bool = { _ in false },
        onSelection: ((LLMModel) -> Void)? = nil
    ) {
        self.modelRegistry = modelRegistry
        self.projectRoot = projectRoot
        self.isProviderConfigured = isProviderConfigured
        self.onSelection = onSelection
        self.scrollsContent = scrollsContent
        self._showsCatalog = State(initialValue: showsCatalog)
    }

    /// The one reader of "what is selected". Both the Automatic card and every
    /// model row ask this, so they cannot disagree.
    private var selection: ModelPickerSelection {
        ModelPickerSelection(registry: modelRegistry)
    }

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            pickerHeader
            searchField
            if let refusal = modelRegistry.selectionRefusal {
                Label(refusal.message, systemImage: "exclamationmark.triangle.fill")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.warning)
                    .accessibilityIdentifier("model-selection-refusal")
            }
            Divider()

            if scrollsContent {
                ScrollView { pickerBody }
            } else {
                pickerBody
            }
        }
        .padding(16)
    }

    private var pickerBody: some View {
        // Projecting 300 catalog rows is the expensive part of this view, and
        // the browse and legacy sections need the same projection, so build it
        // once per render rather than once per section.
        let rows = allRows()
        return VStack(alignment: .leading, spacing: 16) {
            if isSearching {
                searchResults(rows)
            } else {
                presetSection

                Button(action: { showsCatalog.toggle() }, label: {
                    Label(
                        showsCatalog ? "Hide all models" : "Browse all models",
                        systemImage: showsCatalog ? "chevron.up" : "square.grid.2x2"
                    )
                    .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                })
                .buttonStyle(.plain)
                .plainButtonHover()
                .accessibilityIdentifier("catalog-model-browse-toggle")

                if showsCatalog {
                    familySections
                    browseByProvider(rows)
                    legacyDrawer(rows)
                }
            }
        }
        .padding(.trailing, 8)
    }

    private var pickerHeader: some View {
        let route = modelRegistry.selectedRoute(in: projectRoot)
        let current = selection
        return HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Choose a model")
                    .font(.burin(BurinFontSize.headline, weight: .semibold))
                Text(current.effectiveLabel(modelDisplayName: modelRegistry.selectedModelDisplayName))
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                    .accessibilityIdentifier("catalog-model-effective-selection")
                Text(modelRegistry.selectionFallbackReason ?? route.explanation)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(modelRegistry.selectionFallbackReason == nil ? .secondary : .orange)
            }
            Spacer()
            Text("\(modelRegistry.selectionOriginLabel), \(route.displayLabel)")
                .font(.burin(BurinFontSize.caption, weight: .medium))
                .foregroundColor(.secondary)
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField(
                "Search by name, provider, or what it needs…", text: $searchText,
                prompt: Text("Search by name, provider, or what it needs…").foregroundStyle(.secondary)
            )
                .textFieldStyle(.plain)
                .labelsHidden()
                .font(.burin(BurinFontSize.body))
                .accessibilityIdentifier("catalog-model-picker-search")
            if !searchText.isEmpty {
                Button("Clear") { searchText = "" }
                    .buttonStyle(.plain)
                    .font(.burin(BurinFontSize.label))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(BurinColors.surfaceSubtle)
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    // MARK: - Recommended cluster

    @ViewBuilder
    private var presetSection: some View {
        let presets = ProviderRegistry.shared.modelFamilyPresets()
        VStack(alignment: .leading, spacing: 8) {
            Text("Recommended")
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))

            ViewThatFits(in: .horizontal) {
                presetRows(presets, columns: presets.count + 1)
                presetRows(presets, columns: (presets.count + 2) / 2)
                presetRows(presets, columns: 1)
            }
        }
    }

    /// Cards in one row share the tallest card's height, so tops and bottoms line up.
    private func presetRows(
        _ presets: [ProviderRegistry.ResolvedModelFamilyPreset], columns: Int
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(stride(from: 0, through: presets.count, by: columns)), id: \.self) { start in
                HStack(alignment: .top, spacing: 8) {
                    ForEach(start..<(start + columns), id: \.self) { card in
                        if card == 0 {
                            automaticButton
                        } else if card <= presets.count {
                            presetButton(presets[card - 1])
                        } else {
                            Color.clear.frame(minWidth: 118, maxWidth: .infinity, maxHeight: 0)
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var automaticButton: some View {
        let selected = selection.isAutomatic
        return Button(action: {
            Task { @MainActor in
                if await modelRegistry.selectAutomatic() {
                    onSelection?(modelRegistry.selectedModel)
                }
            }
        }, label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Automatic")
                        .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                    Spacer()
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(BurinColors.accent)
                    }
                }
                Text("Let Burin pick the model and thinking time for each turn.")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(9)
            .frame(
                minWidth: 118, idealWidth: 118, maxWidth: .infinity,
                minHeight: 94, maxHeight: .infinity, alignment: .topLeading
            )
            .background(selected ? BurinColors.accentWash : BurinColors.surfaceSubtle)
            .continuousCornerRadius(BurinCornerRadius.sm)
        })
        .buttonStyle(.plain)
        .accessibilityIdentifier("catalog-model-automatic")
        .accessibilityLabel("Automatic")
        .accessibilityValue(selected ? String(localized: "Selected") : String(localized: "Not selected"))
        .help(selected
            ? String(localized: "Burin is choosing for you. Picking any model below replaces this.")
            : String(localized: "Hand the choice back to Burin, clearing your saved model and thinking time."))
    }

    private func presetButton(_ preset: ProviderRegistry.ResolvedModelFamilyPreset) -> some View {
        let model = modelRegistry.model(for: preset.selection)
        let usable = model.map { isReady($0.provider) } ?? false
        let selected = selection.isSelectedFamilySelection(preset.selection)
        return Button(action: {
            guard let model else { return }
            guard modelRegistry.selectCatalogSelection(preset.selection) else { return }
            onSelection?(model)
        }, label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                Text(CatalogCopyL10n.text(preset.label))
                        .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                    Spacer()
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(BurinColors.accent)
                    } else if !usable {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundColor(.secondary)
                    }
                }
                Text(CatalogCopyL10n.text(preset.plainBlurb))
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !usable, let model {
                    Text(needsKeyLine(for: model.provider))
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(9)
            .frame(
                minWidth: 118, idealWidth: 118, maxWidth: .infinity,
                minHeight: 94, maxHeight: .infinity, alignment: .topLeading
            )
            .background(selected ? BurinColors.accentWash : BurinColors.surfaceSubtle)
            .continuousCornerRadius(BurinCornerRadius.sm)
        })
        .buttonStyle(.plain)
        .disabled(model == nil)
        .opacity(usable ? 1 : 0.7)
        .accessibilityLabel("\(CatalogCopyL10n.text(preset.label)), \(CatalogCopyL10n.text(preset.plainBlurb))")
        .accessibilityValue(selected ? String(localized: "Selected") : (usable ? String(localized: "Not selected") : String(localized: "Needs setup")))
        .help(model.map {
            String(localized: "\($0.name) (\($0.id)), \($0.provider.rawValue), \($0.contextWindow.formatted()) token context")
        } ?? String(localized: "Model unavailable"))
    }

    /// One readiness answer for every control in the picker: a saved key or
    /// a running local runtime.
    private func isReady(_ provider: LLMProviderType) -> Bool {
        ModelPickerAvailability.isUsable(
            provider: provider,
            isDirectlyConfigured: isProviderConfigured(provider)
                || ModelProviderStatus.isConfigured(provider)
        )
    }

    private func needsKeyLine(for provider: LLMProviderType) -> String {
        ModelPickerAvailability.requirementText(provider: provider, availability: .unavailable)
            ?? String(localized: "Needs setup.")
    }

    // MARK: - Families

    @ViewBuilder
    private var familySections: some View {
        let families = ProviderRegistry.shared.modelFamilies()
        if !families.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(families, id: \.id) { family in
                    CatalogModelFamilySection(
                        family: family,
                        modelRegistry: modelRegistry,
                        selection: selection,
                        isProviderConfigured: isProviderConfigured,
                        onSelection: onSelection
                    )
                }
            }
        }
    }

    // MARK: - Browse

    private func allRows() -> [ModelPickerBrowseRow] {
        ModelPickerBrowseBuilder.rows(
            from: modelRegistry.allModels,
            isDirectlyConfigured: { provider in
                isProviderConfigured(provider) || ModelProviderStatus.isConfigured(provider)
            }
        )
    }

    private func searchResults(_ allRows: [ModelPickerBrowseRow]) -> some View {
        let rows = allRows.filter { ModelPickerBrowseBuilder.matches($0, query: searchText) }
        return VStack(alignment: .leading, spacing: 6) {
            Text("Search results")
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
            if rows.isEmpty {
                Text("No models match that search.")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            } else {
                ForEach(rows) { row in
                    catalogRow(row)
                }
            }
        }
    }

    /// One collapsed section per provider, so 29 providers and 300 models read
    /// as a short list of choices instead of one unbounded scroll. A provider
    /// opens automatically when it holds the current selection.
    private func browseByProvider(_ allRows: [ModelPickerBrowseRow]) -> some View {
        let groups = providerGroups(from: allRows.filter { $0.curation != .legacy })
        return VStack(alignment: .leading, spacing: 8) {
            Text("All models")
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
            ForEach(groups, id: \.provider) { group in
                providerDisclosure(group)
            }
        }
        .onAppear { seedExpansion(for: groups) }
    }

    /// Open the provider holding the current selection the first time the list
    /// is shown, then leave expansion entirely to the user. Deriving "expanded"
    /// from the selection on every render instead would make the header a
    /// control that cannot close, which is the dead click this pane was fixing.
    private func seedExpansion(for groups: [ProviderGroup]) {
        guard !didSeedExpansion else { return }
        didSeedExpansion = true
        let holder = groups.first { group in
            group.rows.contains {
                selection.isSelectedModel(provider: $0.model.provider, modelID: $0.model.id)
            }
        }
        if let holder {
            expandedProviders.insert(holder.provider.rawValue)
        }
    }

    private func legacyDrawer(_ allRows: [ModelPickerBrowseRow]) -> some View {
        let legacy = allRows.filter { $0.curation == .legacy }
        return Group {
            if !legacy.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Button(action: { showsLegacy.toggle() }, label: {
                        Label(
                            showsLegacy
                                ? "Hide older models"
                                : "Older models (\(legacy.count))",
                            systemImage: showsLegacy ? "chevron.down" : "chevron.right"
                        )
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                        .foregroundColor(.secondary)
                    })
                    .buttonStyle(.plain)
                    .plainButtonHover()
                    .accessibilityIdentifier("catalog-model-legacy-toggle")

                    if showsLegacy {
                        Text(SettingsL10n.Model.retiredModelsHint)
                            .font(.burin(BurinFontSize.caption))
                            .foregroundColor(.secondary)
                        ForEach(legacy) { row in
                            catalogRow(row)
                        }
                    }
                }
            }
        }
    }

    private struct ProviderGroup {
        let provider: LLMProviderType
        let rows: [ModelPickerBrowseRow]
        let readyCount: Int
    }

    private func providerGroups(from rows: [ModelPickerBrowseRow]) -> [ProviderGroup] {
        var order: [LLMProviderType] = []
        var buckets: [LLMProviderType: [ModelPickerBrowseRow]] = [:]
        for row in rows {
            if buckets[row.model.provider] == nil {
                order.append(row.model.provider)
            }
            buckets[row.model.provider, default: []].append(row)
        }
        return order.map { provider in
            let providerRows = buckets[provider] ?? []
            return ProviderGroup(
                provider: provider,
                rows: providerRows,
                readyCount: providerRows.filter(\.isReady).count
            )
        }
    }

    private func providerDisclosure(_ group: ProviderGroup) -> some View {
        let expanded = expandedProviders.contains(group.provider.rawValue)
        return VStack(alignment: .leading, spacing: 6) {
            Button(action: {
                if expandedProviders.contains(group.provider.rawValue) {
                    expandedProviders.remove(group.provider.rawValue)
                } else {
                    expandedProviders.insert(group.provider.rawValue)
                }
            }, label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                    Image(systemName: group.provider.iconName)
                        .foregroundStyle(.secondary)
                    Text(group.provider.rawValue)
                        .font(.burin(BurinFontSize.body, weight: .semibold))
                    Text(providerSubtitle(group))
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .contentShape(Rectangle())
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .accessibilityIdentifier("catalog-provider-section-\(group.provider.harnName)")
            .accessibilityValue(expanded ? String(localized: "Expanded") : String(localized: "Collapsed"))

            if expanded {
                ForEach(group.rows) { row in
                    catalogRow(row)
                }
                .padding(.leading, 14)
            }
        }
    }

    private func providerSubtitle(_ group: ProviderGroup) -> String {
        let total = group.rows.count
        if group.readyCount == 0 {
            return String(localized: "Models: \(total); needs a key")
        }
        if group.readyCount == total {
            return String(localized: "Models: \(total); ready")
        }
        return String(localized: "Models: \(total); ready: \(group.readyCount)")
    }

    /// A model row. Rows whose provider has no usable key stay selectable —
    /// pinning a model before pasting its key is a legitimate order of
    /// operations — but they say what is missing and where to fix it.
    private func catalogRow(_ row: ModelPickerBrowseRow) -> some View {
        let selected = selection.isSelectedModel(
            provider: row.model.provider,
            modelID: row.model.id
        )
        return Button(action: {
            guard modelRegistry.selectModel(row.model) else { return }
            onSelection?(row.model)
        }, label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(selected ? BurinColors.accent : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(row.displayLabel)
                            .font(.burin(BurinFontSize.body))
                        Text(row.availability.badgeLabel)
                            .font(.burin(BurinFontSize.caption, weight: .medium))
                            .foregroundColor(row.isReady ? .secondary : .orange)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(BurinColors.surfaceSubtle)
                            .continuousCornerRadius(BurinCornerRadius.xs)
                            .help(row.availability.helpText(provider: row.model.provider))
                    }
                    if let requirement = row.requirement {
                        Text(requirement)
                            .font(.burin(BurinFontSize.caption))
                            .foregroundColor(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let supersededBy = row.supersededBy {
                        Text(supersededBy)
                            .font(.burin(BurinFontSize.caption))
                            .foregroundColor(.secondary)
                    }
                    Text(detailLine(for: row))
                        .font(.burin(BurinFontSize.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        })
        .buttonStyle(.plain)
        .opacity(row.isReady ? 1 : 0.8)
        .accessibilityLabel("\(row.displayLabel), \(row.model.provider.rawValue), \(row.availability.badgeLabel)")
        .accessibilityValue(selected ? String(localized: "Selected") : (row.requirement ?? row.model.id))
        .accessibilityIdentifier("catalog-model-row-\(row.id)")
        .help(row.availability.helpText(provider: row.model.provider))
    }

    private func detailLine(for row: ModelPickerBrowseRow) -> String {
        var parts = [
            row.model.id,
            String(localized: "\(row.model.contextWindow.formatted()) token context")
        ]
        if let reasoning = row.reasoningLabel {
            parts.append(reasoning)
        }
        if let logical = row.logicalModel, !logical.isEmpty {
            parts.append(String(localized: "logical \(logical)"))
            parts.append(String(localized: "served \(row.servedRoute)"))
        }
        return parts.metadataJoined()
    }
}

/// A model family whose members differ along one or two axes. The grid is the
/// honest control for a genuinely 2D choice, but rendering eighteen cells
/// inline made one family dwarf every other model in the pane, so it stays
/// behind a disclosure that opens on demand or when the family holds the
/// current selection.
private struct CatalogModelFamilySection: View {
    let family: ProviderRegistry.ModelFamily
    @ObservedObject var modelRegistry: ModelRegistry
    let selection: ModelPickerSelection
    let isProviderConfigured: (LLMProviderType) -> Bool
    let onSelection: ((LLMModel) -> Void)?

    @State private var isExpanded = false
    @State private var didSeedExpansion = false

    private var holdsSelection: Bool {
        ProviderRegistry.shared.modelFamilyCells(familyID: family.id).contains { cell in
            cell.selection.map(selection.isSelectedFamilySelection) ?? false
        }
    }

    var body: some View {
        let expanded = isExpanded
        return VStack(alignment: .leading, spacing: 8) {
            Button(action: { isExpanded.toggle() }, label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(family.label)
                            .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                        Text(expanded ? CatalogCopyL10n.text(family.plainDescription) : collapsedSummary)
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            })
            .buttonStyle(.plain)
            .plainButtonHover()
            .accessibilityIdentifier("model-family-disclosure-\(family.id)")
            .accessibilityValue(expanded ? String(localized: "Expanded") : String(localized: "Collapsed"))

            if expanded {
                switch family.dimensions.count {
                case 1:
                    oneDimensionalGrid(family.dimensions[0])
                case 2:
                    twoDimensionalGrid(columns: family.dimensions[0], rows: family.dimensions[1])
                default:
                    flexibleGrid
                }
            }
        }
        .padding(10)
        .background(BurinColors.surfaceSubtle)
        .continuousCornerRadius(BurinCornerRadius.md)
        .onAppear {
            // Open on first show when this family already holds the selection,
            // then let the user close it and have it stay closed.
            guard !didSeedExpansion else { return }
            didSeedExpansion = true
            if holdsSelection { isExpanded = true }
        }
    }

    private var collapsedSummary: String {
        let axes = family.dimensions.map { dimension in
            String(localized: "\(CatalogCopyL10n.text(dimension.label)): \(dimension.orderedValues.count)")
        }
        return axes.isEmpty ? CatalogCopyL10n.text(family.plainDescription) : axes.metadataJoined()
    }

    private func oneDimensionalGrid(_ dimension: ProviderRegistry.ModelFamilyDimension) -> some View {
        HStack(spacing: 6) {
            ForEach(dimension.orderedValues, id: \.value) { value in
                cellButton(coordinates: [dimension.key: value.value], label: CatalogCopyL10n.valueLabel(value, kind: dimension.kind))
            }
        }
    }

    private func twoDimensionalGrid(
        columns: ProviderRegistry.ModelFamilyDimension,
        rows: ProviderRegistry.ModelFamilyDimension
    ) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 6, verticalSpacing: 6) {
            GridRow {
                Text(CatalogCopyL10n.text(rows.label))
                    .font(.burin(BurinFontSize.caption, weight: .medium))
                    .foregroundColor(.secondary)
                ForEach(columns.orderedValues, id: \.value) { value in
                    Text(CatalogCopyL10n.valueLabel(value, kind: columns.kind))
                        .font(.burin(BurinFontSize.caption, weight: .medium))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity)
                }
            }
            ForEach(rows.orderedValues, id: \.value) { row in
                GridRow {
                    Text(CatalogCopyL10n.valueLabel(row, kind: rows.kind))
                        .font(.burin(BurinFontSize.caption, weight: .medium))
                        .foregroundColor(.secondary)
                    ForEach(columns.orderedValues, id: \.value) { column in
                        cellButton(
                            coordinates: [columns.key: column.value, rows.key: row.value],
                            label: "\(CatalogCopyL10n.valueLabel(column, kind: columns.kind)), \(CatalogCopyL10n.valueLabel(row, kind: rows.kind))"
                        )
                    }
                }
            }
        }
    }

    private var flexibleGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 90), spacing: 6)], spacing: 6) {
            ForEach(ProviderRegistry.shared.modelFamilyCells(familyID: family.id), id: \.coordinates) { cell in
                cellButton(coordinates: cell.coordinates, label: coordinateLabel(cell.coordinates))
            }
        }
    }

    private func cellButton(coordinates: [String: String], label: String) -> some View {
        let cellSelection = ProviderRegistry.shared.modelFamilySelection(
            familyID: family.id,
            coordinates: coordinates
        )
        let model = cellSelection.flatMap(modelRegistry.model(for:))
        let usable = model.map {
            ModelProviderStatus.isUsable($0.provider)
                || isProviderConfigured($0.provider)
        } ?? false
        let selected = cellSelection.map(selection.isSelectedFamilySelection) ?? false
        let hints = coordinateHints(coordinates)
        return Button(action: {
            guard let cellSelection, let model else { return }
            guard modelRegistry.selectCatalogSelection(cellSelection) else { return }
            onSelection?(model)
        }, label: {
            VStack(spacing: 2) {
                Text(label)
                    .font(.burin(BurinFontSize.caption, weight: .medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                HStack(spacing: 3) {
                    Image(systemName: "hare")
                    Text("\(hints.speed)")
                    Image(systemName: "dollarsign")
                    Text("\(hints.cost)")
                }
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 42)
            .padding(.horizontal, 4)
            .background(cellColor(cost: hints.cost, selected: selected))
            .overlay {
                RoundedRectangle(cornerRadius: BurinCornerRadius.xs)
                    .stroke(selected ? BurinColors.accent : Color.clear, lineWidth: 1.5)
            }
            .continuousCornerRadius(BurinCornerRadius.xs)
        })
        .buttonStyle(.plain)
        .disabled(model == nil)
        .opacity(model == nil ? 0.35 : (usable ? 1 : 0.7))
        .accessibilityLabel("\(family.label), \(label)")
        .accessibilityValue(
            String(localized: "Speed \(hints.speed) of 5, cost \(hints.cost) of 5, \(selected ? String(localized: "Selected") : String(localized: "Not selected"))")
        )
        .help(cellHelp(model: model, usable: usable))
        .accessibilityIdentifier(cellAccessibilityIdentifier(coordinates))
    }

    private func cellHelp(model: LLMModel?, usable: Bool) -> String {
        guard let model else { return String(localized: "This combination is unavailable") }
        if usable { return "\(model.name) (\(model.id))" }
        let requirement = ModelPickerAvailability.requirementText(
            provider: model.provider,
            availability: .unavailable
        ) ?? String(localized: "Needs setup.")
        return String(localized: "\(model.name) (\(model.id)) — \(requirement)")
    }

    private func coordinateHints(_ coordinates: [String: String]) -> (cost: Int, speed: Int) {
        let values = family.dimensions.compactMap { dimension in
            dimension.orderedValues.first { $0.value == coordinates[dimension.key] }
        }
        return (
            cost: values.map(\.relativeCostHint).max() ?? 1,
            speed: values.map(\.relativeSpeedHint).min() ?? 1
        )
    }

    private func coordinateLabel(_ coordinates: [String: String]) -> String {
        family.dimensions.compactMap { dimension in
            dimension.orderedValues.first { $0.value == coordinates[dimension.key] }
                .map { CatalogCopyL10n.valueLabel($0, kind: dimension.kind) }
        }.metadataJoined()
    }

    private func cellAccessibilityIdentifier(_ coordinates: [String: String]) -> String {
        let coordinateID = coordinates.keys.sorted().map { key in
            "\(key)-\(coordinates[key] ?? "")"
        }.joined(separator: "-")
        return "model-grid-cell-\(family.id)-\(coordinateID)"
    }

    private func cellColor(cost: Int, selected: Bool) -> Color {
        if selected { return BurinColors.accentWash }
        return BurinColors.accent.opacity(0.04 + (Double(cost) * 0.025))
    }
}
