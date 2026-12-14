import SwiftUI

@main
struct BurinCompanionApp: App {
    @State private var session: CompanionSession
    @State private var library: SketchLibrary
    @State private var dictation = Dictation()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let library = CompanionPreview.makeLibrary()
        _library = State(initialValue: library)
        _session = State(initialValue: CompanionSession(library: library))
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(session)
                .environment(library)
                .environment(dictation)
                // Microphone access may have changed in Settings.
                .onChange(of: scenePhase, initial: true) { _, phase in
                    if phase == .active { dictation.refreshAvailability() } else { Task { try? await library.flush() } }
                }
        }
    }
}

struct RootView: View {
    @Environment(CompanionSession.self) private var session

    var body: some View {
        Group {
            if session.link.keepsWorkbench || CompanionPreview.isEnabled {
                WorkbenchView()
            } else {
                PairingView()
            }
        }
        #if DEBUG
        .demoWidth()
        #endif
    }

}

#if DEBUG
private extension View {
    /// `BURIN_COMPANION_DEMO_WIDTH=<points>` pins the app to a Split View or
    /// Stage Manager width at the leading edge, so narrow layouts can be
    /// screenshotted on a full-screen simulator.
    @ViewBuilder
    func demoWidth() -> some View {
        if let width = ProcessInfo.processInfo.environment["BURIN_COMPANION_DEMO_WIDTH"].flatMap(Double.init) {
            HStack(spacing: 0) {
                self.frame(width: width)
                    .environment(\.horizontalSizeClass, width < 600 ? .compact : .regular)
                Color.black.ignoresSafeArea()
            }
        } else {
            self
        }
    }
}
#endif
