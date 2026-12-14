//
//  DashboardWidgetCardView.swift
//  burin
//

import SwiftUI
import BurinCore

struct DashboardWidgetCardView: View {
    @StateObject var controller: DashboardWidgetController
    @State private var showsSource = false

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            header
            Divider()
            content
            if !controller.blockedEvents.isEmpty {
                blockedEventsList
            }
            inspectionFooter
        }
        .padding(BurinSpacing.md)
        .background(Color(NSColor.controlBackgroundColor))
        .overlay(
            RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                .stroke(BurinColors.border, lineWidth: 1)
        )
        .continuousCornerRadius(BurinCornerRadius.md)
        .onAppear {
            controller.requestActivation()
        }
        .onDisappear {
            controller.snapshotForBackground()
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: BurinSpacing.sm) {
            Image(systemName: stateIcon)
                .foregroundColor(stateColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(controller.manifest.title)
                    .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                Text("\(controller.manifest.summary)")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                    .lineLimit(3)
            }
            Spacer()
            stateBadge
        }
    }

    @ViewBuilder
    private var content: some View {
        if controller.state == .failed {
            failureView
        } else if controller.isWebViewMounted {
            webContent
        } else {
            lifecyclePlaceholder
        }
    }

    private var webContent: some View {
        ZStack(alignment: .topLeading) {
            DashboardWidgetWebView(controller: controller)
                .frame(minHeight: 220)
            if controller.state == .unloaded || controller.state == .loading {
                HStack(spacing: BurinSpacing.sm) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading widget...")
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                }
                .padding(BurinSpacing.sm)
            }
        }
    }

    private var failureView: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            HStack(spacing: BurinSpacing.sm) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                Text(controller.lastBridgeError?.message ?? "Widget failed to render.")
                    .font(.burin(BurinFontSize.body, weight: .medium))
            }
            Text("Fallback")
                .font(.burin(BurinFontSize.label, weight: .semibold))
                .foregroundColor(.secondary)
            Text(controller.manifest.fallback.plainText)
                .font(.burin(BurinFontSize.body))
                .textSelection(.enabled)
            HStack(spacing: BurinSpacing.sm) {
                Button(action: { controller.retry() }, label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                })
                .buttonStyle(.burinStandard)
                Button(action: { showsSource = true }, label: {
                    Label("Source", systemImage: "doc.text.magnifyingglass")
                })
                .buttonStyle(.burinStandard)
            }
        }
        .padding(BurinSpacing.md)
        .background(BurinColors.surfaceSubtle)
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private var lifecyclePlaceholder: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            HStack(spacing: BurinSpacing.sm) {
                Image(systemName: stateIcon)
                    .foregroundColor(stateColor)
                Text(placeholderTitle)
                    .font(.burin(BurinFontSize.body, weight: .medium))
            }
            Text(controller.manifest.fallback.plainText)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)
                .lineLimit(4)
                .textSelection(.enabled)
            if controller.state == .suspended || controller.state == .unloaded {
                Button(action: { controller.retry() }, label: {
                    Label("Activate", systemImage: "play.circle")
                })
                .buttonStyle(.burinStandard)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 160, alignment: .topLeading)
        .padding(BurinSpacing.md)
        .background(BurinColors.surfaceSubtle)
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private var blockedEventsList: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Blocked events")
                .font(.burin(BurinFontSize.label, weight: .semibold))
                .foregroundColor(.orange)
            ForEach(Array(controller.blockedEvents.enumerated()), id: \.offset) { _, event in
                HStack(spacing: 6) {
                    Image(systemName: "shield.slash")
                        .foregroundColor(.orange)
                    Text(event.summary)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.primary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(BurinSpacing.sm)
        .background(Color.orange.opacity(0.08))
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private var inspectionFooter: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: BurinSpacing.sm) {
                Label("v\(controller.manifest.version)", systemImage: "tag")
                Label(sourceLabel, systemImage: "doc.text")
                Label(controller.manifest.contentHash.prefix(12), systemImage: "number")
                Spacer()
                Button {
                    showsSource.toggle()
                } label: {
                    Label(showsSource ? "Hide source" : "Show source", systemImage: showsSource ? "eye.slash" : "eye")
                        .font(.burin(BurinFontSize.label))
                }
                .buttonStyle(.plain)
                .plainButtonHover()
            }
            .font(.burin(BurinFontSize.label))
            .foregroundColor(.secondary)
            if showsSource, case .inlineHTML(let html) = controller.manifest.source {
                ScrollView {
                    Text(html)
                        .font(.burin(BurinFontSize.label, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(BurinSpacing.sm)
                }
                .frame(maxHeight: 180)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
                .continuousCornerRadius(BurinCornerRadius.sm)
            }
        }
    }

    private var sourceLabel: String {
        switch controller.manifest.source {
        case .inlineHTML: return "Inline HTML"
        case .bundle(let entry): return entry
        }
    }

    private var stateIcon: String {
        switch controller.state {
        case .unloaded, .snapshot, .loading: return "circle.dotted"
        case .active: return "checkmark.circle.fill"
        case .suspended: return "pause.circle"
        case .failed: return "xmark.octagon.fill"
        }
    }

    private var stateColor: Color {
        switch controller.state {
        case .unloaded, .loading: return .secondary
        case .snapshot: return BurinColors.info
        case .active: return .green
        case .suspended: return .orange
        case .failed: return .red
        }
    }

    private var placeholderTitle: String {
        switch controller.state {
        case .unloaded:
            return "Widget unloaded"
        case .snapshot:
            return "Widget snapshot"
        case .loading:
            return "Widget loading"
        case .active:
            return "Widget active"
        case .suspended:
            return "Widget suspended by runtime budget"
        case .failed:
            return "Widget failed"
        }
    }

    private var stateBadge: some View {
        Text(controller.state.rawValue)
            .font(.burin(BurinFontSize.micro, weight: .bold))
            .foregroundColor(stateColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(stateColor.opacity(0.12))
            .continuousCornerRadius(BurinCornerRadius.sm)
    }
}
