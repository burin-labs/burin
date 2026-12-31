import SwiftUI

struct SessionInputsButton: View {
    @ObservedObject var controller: SessionInputsController
    @State private var isPresented = false

    var body: some View {
        Button { isPresented = true } label: {
            // The words appear once there is something to count; until then the
            // icon keeps its name in the tooltip and for VoiceOver.
            Group {
                if controller.entries.isEmpty {
                    Image(systemName: "lock.shield")
                } else {
                    Label(L10n.SessionInputs.buttonTitle(controller.entries.count), systemImage: "lock.shield")
                }
            }
            .burinQuietChip()
        }
        .buttonStyle(.plain)
        .background(SessionInputWindowBinding(controller: controller).allowsHitTesting(false))
        .help(L10n.SessionInputs.help)
        .accessibilityLabel(L10n.SessionInputs.title)
        .accessibilityValue(L10n.SessionInputs.activeCount(controller.entries.count))
        .accessibilityIdentifier("session-inputs-open")
        .onAppear { controller.refresh() }
        .onChange(of: controller.requestedName) { _, name in
            if name != nil { isPresented = true }
        }
        .sheet(isPresented: $isPresented) {
            SessionInputsSheet(controller: controller)
        }
    }
}

private struct SessionInputWindowBinding: NSViewRepresentable {
    let controller: SessionInputsController

    func makeNSView(context: Context) -> BindingView { BindingView(controller: controller) }
    func updateNSView(_ view: BindingView, context: Context) {
        view.controller = controller
        if let window = view.window { controller.bind(to: window) }
    }

    final class BindingView: NSView {
        weak var controller: SessionInputsController?
        init(controller: SessionInputsController) {
            self.controller = controller
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { controller?.bind(to: window) }
        }
    }
}
