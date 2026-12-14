import SwiftUI

/// Finds Burin Code on the local network and pairs by comparing a code shown
/// on both screens. One centered column, so the title, the steps, and every
/// row share a single leading edge at any window width.
struct PairingView: View {
    @Environment(CompanionSession.self) private var session

    private static let columnWidth: CGFloat = 480

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    header
                    if case .failed(let reason) = session.link {
                        failure(reason)
                    }
                    if case .confirmCode(let host, let code) = session.link {
                        confirmation(host: host, code: code)
                    } else if session.hosts.isEmpty {
                        steps
                    } else {
                        hostList
                    }
                }
                .frame(maxWidth: Self.columnWidth, alignment: .leading)
                .padding(.horizontal, Theme.gutter * 2)
                .padding(.vertical, 40)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
        }
        .background(Color(.systemGroupedBackground))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: "laptopcomputer.and.ipad")
                .font(.system(size: 40, weight: .regular))
                .foregroundStyle(Theme.accent)
                .padding(.bottom, 4)
                .accessibilityHidden(true)
            Text(L10n.Pairing.title)
                .font(.largeTitle.weight(.bold))
                .accessibilityAddTraits(.isHeader)
            Text(L10n.Pairing.subtitle)
                .font(Theme.controlFont)
                .foregroundStyle(.secondary)
        }
    }

    /// The empty state while no Mac has answered yet.
    private var steps: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(Array(L10n.Pairing.steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("\(index + 1)")
                        .font(Theme.titleFont.monospacedDigit())
                        .foregroundStyle(Theme.accent)
                        .frame(width: 28, height: 28)
                        .background(Theme.accent.opacity(0.14), in: Circle())
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
                    Text(step)
                        .font(Theme.controlFont)
                }
                .accessibilityElement(children: .combine)
            }
            if session.link == .browsing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.Pairing.searching)
                        .font(Theme.captionFont)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 8)
            }
        }
    }

    private var hostList: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader(L10n.Pairing.hostsHeader)
            VStack(spacing: 0) {
                ForEach(session.hosts) { host in
                    if host.id != session.hosts.first?.id { Divider().padding(.leading, 48) }
                    Button {
                        session.connect(to: host)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "laptopcomputer")
                                .font(Theme.iconFont)
                                .foregroundStyle(Theme.accent)
                                .frame(width: 24)
                            Text(host.name)
                                .font(Theme.controlFont)
                                .foregroundStyle(Color.primary)
                            Spacer(minLength: 8)
                            if case .connecting(host.name) = session.link {
                                ProgressView()
                            } else {
                                Image(systemName: "chevron.right")
                                    .font(Theme.captionFont.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.horizontal, Theme.gutter)
                        .frame(minHeight: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .card()
        }
    }

    private func confirmation(host: String, code: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader(L10n.Pairing.confirmOn(host))
            Text("\(code.prefix(3)) \(code.suffix(3))")
                .font(.largeTitle.monospacedDigit().weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
                .card()
                .accessibilityLabel(L10n.Pairing.codeAccessibility(code.map(String.init).joined(separator: " ")))
            Text(L10n.Pairing.confirmFooter(host))
                .font(Theme.captionFont)
                .foregroundStyle(.secondary)
        }
    }

    private func failure(_ reason: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(reason, systemImage: "exclamationmark.triangle")
                .font(Theme.controlFont)
                .foregroundStyle(.secondary)
            Button(L10n.Pairing.searchAgain) {
                session.link = .browsing
                session.startBrowsing()
            }
            .font(Theme.controlFont)
            .buttonStyle(.bordered)
        }
        .padding(Theme.gutter)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(Theme.captionFont.weight(.semibold))
            .foregroundStyle(.secondary)
    }
}

private extension View {
    /// A grouped-background card on the pairing column.
    func card() -> some View {
        background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: Theme.fieldRadius))
    }
}
