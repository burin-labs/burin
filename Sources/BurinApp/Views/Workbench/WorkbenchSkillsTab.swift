//
//  WorkbenchSkillsTab.swift
//  BurinApp
//
//  Unified Skills view backed by `BurinCore.SkillCatalogService`.
//  Same source taxonomy as the TUI `/skill-catalog` slash command —
//  Burin builtins, Claude Code skills in the project and user home,
//  user-authored Burin skills in both locations.
//

import SwiftUI
import BurinCore

public struct WorkbenchSkillsTab: View {
    @State private var entries: [SkillCatalogEntry] = []
    @State private var selection: SkillCatalogEntry.ID?
    @State private var filter: String = ""

    public init() {}

    public var body: some View {
        HSplitView {
            list
            detail
        }
        .onAppear(perform: reload)
    }

    @ViewBuilder
    private var list: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Skills").font(.headline)
                Spacer()
                Button(action: reload) {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Refresh")
                .accessibilityLabel("Refresh skill catalog")
                .keyboardShortcut("r", modifiers: [.command])
                .buttonStyle(.borderless)
            }
            .padding([.horizontal, .top], 12)

            TextField("Filter", text: $filter)
                .textFieldStyle(.burin)
                .padding(.horizontal, 12)

            List(selection: $selection) {
                ForEach(grouped, id: \.0) { (source, items) in
                    Section(header: Text(source.rawValue)) {
                        ForEach(items) { entry in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.name).font(.body)
                                Text(entry.summary)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                                if let metadataLine = metadataLine(for: entry) {
                                    Text(metadataLine)
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .tag(entry.id)
                        }
                    }
                }
            }
        }
        .frame(minWidth: 240)
    }

    @ViewBuilder
    private var detail: some View {
        if let selected = selectedEntry {
            VStack(alignment: .leading, spacing: 8) {
                Text(selected.name).font(.title3)
                Text("Source: \(selected.source.rawValue)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text(selected.absolutePath.path)
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
                if let license = selected.license {
                    Text("License: \(license)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if !selected.compatibility.isEmpty {
                    Text("Compatibility: \(selected.compatibility.joined(separator: ", "))")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if !selected.metadata.isEmpty {
                    Text("Metadata: \(selected.metadata.keys.sorted().joined(separator: ", "))")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Divider()
                Text(selected.summary)
                    .font(.callout)
                Spacer()
                HStack {
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([selected.absolutePath])
                    }
                    Button("Open in editor") {
                        NSWorkspace.shared.open(selected.absolutePath)
                    }
                }
            }
            .padding(16)
        } else {
            Text("Select a skill")
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var selectedEntry: SkillCatalogEntry? {
        entries.first { $0.id == selection }
    }

    private var filtered: [SkillCatalogEntry] {
        if filter.isEmpty {
            return entries
        }
        let needle = filter.lowercased()
        return entries.filter { $0.name.lowercased().contains(needle) || $0.summary.lowercased().contains(needle) }
    }

    private var grouped: [(SkillSource, [SkillCatalogEntry])] {
        let sorted = filtered.sorted { lhs, rhs in
            if lhs.source != rhs.source {
                return lhs.source.rawValue < rhs.source.rawValue
            }
            return lhs.name < rhs.name
        }
        var out: [(SkillSource, [SkillCatalogEntry])] = []
        for entry in sorted {
            if let last = out.last, last.0 == entry.source {
                out[out.count - 1].1.append(entry)
            } else {
                out.append((entry.source, [entry]))
            }
        }
        return out
    }

    private func reload() {
        entries = SkillCatalogService.shared.enumerate()
    }

    private func metadataLine(for entry: SkillCatalogEntry) -> String? {
        var parts: [String] = []
        if !entry.compatibility.isEmpty {
            parts.append("compat: \(entry.compatibility.joined(separator: "/"))")
        }
        if let license = entry.license {
            parts.append("license: \(license)")
        }
        if !entry.metadata.isEmpty {
            parts.append("metadata: \(entry.metadata.count)")
        }
        return parts.isEmpty ? nil : parts.metadataJoined()
    }
}

extension SkillCatalogEntry: Identifiable {}
