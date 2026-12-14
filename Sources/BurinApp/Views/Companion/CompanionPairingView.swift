import SwiftUI
import BurinCore

@MainActor
enum CompanionWindow {
    static let id = LaunchSurfaceWindow.ipadCompanion.rawValue
    private(set) static var window: NSWindow?

    @discardableResult
    static func open(flags: FeatureFlags = .shared) -> Bool {
        guard flags.isVisible(.ipadCompanion) else { return false }
        if window == nil {
            let created = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 460, height: 520),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false
            )
            created.identifier = NSUserInterfaceItemIdentifier(id)
            created.title = "iPad companion"
            created.isReleasedWhenClosed = false
            created.contentView = NSHostingView(rootView: CompanionPairingView().toggleStyle(.burinCheckbox))
            created.center()
            window = created
        }
        window?.makeKeyAndOrderFront(nil)
        return true
    }
}

/// Menu button that opens the iPad pairing window.
struct CompanionMenuButton: View {
    var body: some View {
        Button("Pair iPad…") {
            guard CompanionWindow.open() else { return }
            CompanionBridge.shared.beginPairing()
        }
    }
}

/// Shows the pairing code and the paired iPads.
struct CompanionPairingView: View {
    @ObservedObject private var bridge = CompanionBridge.shared

    /// "123456" → "123 456", easier to compare across two screens.
    static func grouped(_ code: String) -> String {
        guard code.count == 6 else { return code }
        return "\(code.prefix(3)) \(code.suffix(3))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Image(systemName: "ipad.landscape").font(.largeTitle)
                VStack(alignment: .leading) {
                    Text("iPad companion").font(.title2.weight(.semibold))
                    Text("Draw on the iPad and send it to this Mac's agent.").foregroundStyle(.secondary)
                }
            }
            Toggle("Allow iPads on this network to connect", isOn: Binding(
                get: { bridge.isEnabled },
                set: { $0 ? bridge.enable() : bridge.disable() }
            ))
            Text(bridge.listenerState).font(.caption).foregroundStyle(.secondary)

            GroupBox("Pair a new iPad") {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(bridge.pairingRequests) { request in
                        VStack(alignment: .leading, spacing: 8) {
                            Text("“\(request.deviceName)” wants to pair. Check that it shows this code:")
                            Text(Self.grouped(request.code))
                                .font(.system(size: 40, weight: .semibold, design: .monospaced))
                            HStack {
                                Button("Don’t Pair", role: .cancel) { bridge.denyPairing(request) }
                                Button("Pair") { bridge.approvePairing(request) }
                                    .keyboardShortcut(.defaultAction)
                            }
                        }
                    }
                    if bridge.pairingRequests.isEmpty {
                        if let until = bridge.pairingOpenUntil, until > Date() {
                            Text("Open Burin on the iPad and choose this Mac. Both screens will show the same code.")
                            Text("Pairing closes \(until, style: .relative).").font(.caption).foregroundStyle(.secondary)
                        } else {
                            Button("Allow a New iPad to Pair") { bridge.beginPairing() }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            }

            GroupBox("Paired iPads") {
                VStack(alignment: .leading, spacing: 8) {
                    if bridge.pairedDevices.isEmpty {
                        Text("None yet.").foregroundStyle(.secondary)
                    }
                    ForEach(bridge.pairedDevices) { device in
                        HStack {
                            Image(systemName: bridge.connectedDeviceIDs.contains(device.id) ? "circle.fill" : "circle")
                                .foregroundStyle(bridge.connectedDeviceIDs.contains(device.id) ? .green : .secondary)
                                .font(.caption)
                            Text(device.name)
                            Spacer()
                            Button("Forget") { bridge.forget(deviceID: device.id) }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            }
            Spacer()
        }
        .padding(24)
        .frame(minWidth: 420, minHeight: 460)
    }
}
