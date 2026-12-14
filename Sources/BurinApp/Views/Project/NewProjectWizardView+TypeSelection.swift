//
//  NewProjectWizardView+TypeSelection.swift
//  burin
//
//  Type selection grid (Step 1) for the new project wizard.
//

import SwiftUI
import BurinCore

extension NewProjectWizardView {

    // MARK: - Type Selection (Step 1)

    var typeSelectionView: some View {
        VStack(spacing: 0) {
            // Search + category filters
            VStack(spacing: 10) {
                searchBar
                categoryPills
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 10)

            // Skill grid
            ScrollView {
                LazyVGrid(columns: gridColumns, spacing: 12) {
                    ForEach(filteredSkills, id: \.id) { skill in
                        skillCard(skill: skill)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
            }
        }
    }

    // MARK: - Search

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(colors.editorLineNumber)
            TextField("Search templates...", text: $searchText)
                .textFieldStyle(.plain)
                .font(.burin(BurinFontSize.subheadline))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(BurinColors.accentOverlay, lineWidth: 1)
        )
        .continuousCornerRadius(BurinCornerRadius.md)
    }

    // MARK: - Category Pills

    private var categoryPills: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                categoryPill(label: String(localized: "All"), category: nil)
                ForEach(SkillCategory.allCases.sorted(by: { $0.displayOrder < $1.displayOrder }), id: \.self) { cat in
                    categoryPill(label: cat.rawValue, category: cat)
                }
            }
        }
    }

    private func categoryPill(label: String, category: SkillCategory?) -> some View {
        let isSelected = selectedCategory == category
        return Button {
            selectedCategory = category
        } label: {
            Text(label)
                .font(.burin(BurinFontSize.body, weight: isSelected ? .semibold : .regular))
                .foregroundColor(isSelected ? .white : colors.panelForeground)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(isSelected ? BurinColors.accent : Color(nsColor: .controlBackgroundColor).opacity(0.5))
                .continuousCornerRadius(BurinCornerRadius.xl)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(isSelected ? Color.clear : BurinColors.border, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .plainButtonHover()
    }

    // MARK: - Grid

    private var gridColumns: [GridItem] {
        [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
    }

    private var filteredSkills: [BurinSkill] {
        var skills = SkillCatalog.shared.projectSkills()

        if let cat = selectedCategory {
            skills = skills.filter { $0.category == cat }
        }

        let query = searchText.lowercased().trimmingCharacters(in: .whitespaces)
        if !query.isEmpty {
            skills = skills.filter {
                $0.name.lowercased().contains(query) ||
                $0.description.lowercased().contains(query) ||
                $0.tags.contains(where: { $0.lowercased().contains(query) })
            }
        }

        return skills
    }

    // MARK: - Skill Card

    func skillCard(skill: BurinSkill) -> some View {
        let isSelected = selectedSkill?.id == skill.id
        return Button {
            selectedSkill = skill
            if projectName.isEmpty {
                projectName = skill.name.lowercased()
                    .replacingOccurrences(of: " ", with: "-")
                    .replacingOccurrences(of: ".", with: "")
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: skill.icon)
                    .font(.system(size: 20))
                    .foregroundColor(isSelected ? .white : BurinColors.accent)
                    .frame(width: 36, height: 36)
                    .background(isSelected ? BurinColors.accent : BurinColors.accentMuted)
                    .continuousCornerRadius(BurinCornerRadius.lg)

                VStack(alignment: .leading, spacing: 3) {
                    Text(skill.name)
                        .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                        .foregroundColor(isSelected ? .white : colors.panelForeground)
                        .lineLimit(1)
                    Text(skill.description)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(isSelected ? .white.opacity(0.8) : colors.editorLineNumber)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 2) {
                    Text(skill.category.rawValue)
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(isSelected ? .white.opacity(0.7) : colors.editorLineNumber.opacity(0.6))
                    Text("~\(skill.estimatedMinutes) min")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(isSelected ? .white.opacity(0.7) : colors.editorLineNumber.opacity(0.6))
                }
            }
            .padding(12)
            .background(isSelected ? BurinColors.accent : colors.panelBackground.opacity(0.5))
            .continuousCornerRadius(BurinCornerRadius.lg)
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(isSelected ? BurinColors.accent : BurinColors.surfaceSubtle, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .plainButtonHover()
    }
}
