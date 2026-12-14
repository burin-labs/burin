//
//  LoadSkillPickerView.swift
//  burin
//
//  Lightweight picker for loading a SKILL.md into the current conversation.
//

import SwiftUI
import AppKit
import BurinCore

struct LoadSkillPickerView: View {
    @Binding var isPresented: Bool
    let projectRoot: String
    let onSelect: (String) -> Void

    @State private var query = ""
    @State private var skills: [BurinSkill] = []
    @State private var selectedIndex = 0
    @FocusState private var searchFocused: Bool

    private var filteredSkills: [BurinSkill] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return skills }
        return SkillCatalog.shared.search(query: trimmed)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.burin(BurinFontSize.bodyLarge))
                    .foregroundColor(BurinColors.accent)

                TextField(L10n.CommandPalette.loadSkillSearchPlaceholder, text: $query)
                    .textFieldStyle(.plain)
                    .font(.burin(BurinFontSize.headline))
                    .focused($searchFocused)
                    .onSubmit { loadSelectedSkill() }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            if filteredSkills.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 20))
                        .foregroundColor(.gray)
                    Text(L10n.CommandPalette.noMatchingSkills)
                        .font(.burin(BurinFontSize.bodyLarge))
                        .foregroundColor(.gray)
                }
                .fillFrame()
                .padding()
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(filteredSkills.enumerated()), id: \.element.id) { index, skill in
                                skillRow(skill, isSelected: index == selectedIndex)
                                    .id(index)
                                    .onTapGesture {
                                        selectedIndex = index
                                        loadSelectedSkill()
                                    }
                            }
                        }
                    }
                    .onChange(of: selectedIndex) { _, index in
                        withAnimation {
                            proxy.scrollTo(index, anchor: .center)
                        }
                    }
                }
            }
        }
        .frame(width: 560, height: 360)
        .background(.ultraThinMaterial)
        .continuousCornerRadius(BurinCornerRadius.xlg)
        .shadow(color: .black.opacity(0.3), radius: 15, x: 0, y: 5)
        .onAppear {
            SkillCatalog.shared.refresh(projectRoot: projectRoot)
            skills = SkillCatalog.shared.all()
            selectedIndex = 0
            searchFocused = true
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
        .onAppear {
            NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard isPresented else { return event }
                switch event.keyCode {
                case 126:
                    selectedIndex = max(0, selectedIndex - 1)
                    return nil
                case 125:
                    selectedIndex = min(max(0, filteredSkills.count - 1), selectedIndex + 1)
                    return nil
                case 53:
                    isPresented = false
                    return nil
                case 36:
                    loadSelectedSkill()
                    return nil
                default:
                    return event
                }
            }
        }
    }

    private func skillRow(_ skill: BurinSkill, isSelected: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: skill.icon)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(BurinColors.accent)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(skill.name)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                        .foregroundColor(isSelected ? .white : .primary)
                    Text(skill.category.rawValue)
                        .font(.burin(BurinFontSize.caption, weight: .medium))
                        .foregroundColor(isSelected ? .white.opacity(0.8) : .secondary)
                }

                Text(skill.description)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(isSelected ? .white.opacity(0.85) : .secondary)
                    .lineLimit(2)
            }

            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(isSelected ? BurinColors.accent.opacity(0.85) : Color.clear)
        .contentShape(Rectangle())
    }

    private func loadSelectedSkill() {
        guard !filteredSkills.isEmpty, selectedIndex < filteredSkills.count else { return }
        let skill = filteredSkills[selectedIndex]
        isPresented = false
        onSelect(skill.name)
    }
}
