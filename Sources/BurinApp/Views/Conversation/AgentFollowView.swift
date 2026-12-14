//
//  AgentFollowView.swift
//  burin
//
//  Compact file-tracking menu for the agent pane.
//

import SwiftUI

struct AgentFollowView: View {
    @ObservedObject var state: AgentFollowState
    var isActionable: Bool = true

    var body: some View {
        Group {
            if isActionable {
                trackingMenu
            }
        }
    }

    private var trackingMenu: some View {
        Menu {
            Toggle(isOn: $state.isFollowing) {
                Label(L10n.AgentFollow.followLabel, systemImage: "scope")
            }
            .help(L10n.AgentFollow.followHelp)
            .accessibilityLabel(L10n.AgentFollow.followLabel)
            .accessibilityHint(L10n.AgentFollow.followAccessibilityHint)

            if state.isFollowing {
                Toggle(isOn: $state.autoOpen) {
                    Label(L10n.AgentFollow.openInEditorLabel, systemImage: "arrow.up.right.square")
                }
                .help(L10n.AgentFollow.openInEditorHelp)
                .accessibilityLabel(L10n.AgentFollow.openInEditorLabel)
                .accessibilityHint(L10n.AgentFollow.openInEditorAccessibilityHint)
            }

            if !state.breadcrumbs.isEmpty {
                Section("Latest file") {
                    if let observation = state.currentObservation {
                        Button {
                            state.open(observation)
                        } label: {
                            Label(observation.locationLabel, systemImage: "scope")
                        }
                        .help("Open \(observation.filePath)")
                    }
                }
                if state.breadcrumbs.count > 1 {
                    Section("Recent files") {
                        ForEach(state.breadcrumbs.dropFirst().prefix(4)) { observation in
                            Button {
                                state.open(observation)
                            } label: {
                                Label(observation.locationLabel, systemImage: "doc.text")
                            }
                            .help("Open \(observation.filePath)")
                        }
                    }
                }
            } else if state.isFollowing {
                Text(L10n.AgentFollow.waitingForActivity)
            }
        } label: {
            Image(systemName: "scope")
                .chromeIcon(tint: state.isFollowing ? BurinColors.accent : nil)
        }
        .chromeIconMenu()
        .help(L10n.AgentFollow.followHelp)
        .accessibilityLabel(L10n.AgentFollow.followLabel)
        .accessibilityValue(state.isFollowing ? "On" : "Off")
        .accessibilityIdentifier("agent-follow-controls")
    }
}
