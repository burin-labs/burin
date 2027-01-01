import SwiftUI
import BurinCore
import UniformTypeIdentifiers
import BurinHostCoreBindings

struct SessionInputsSheet: View {
    @ObservedObject var controller: SessionInputsController
    @Environment(\.dismiss) private var dismiss
    @State private var tab = Tab.secrets
    @State private var isAdding = false
    @State private var name = ""
    @State private var value = ""
    @State private var retention = Retention.session
    /// As text: a number format takes 1.25 for 125 in some regions.
    @State private var minutes = "60"
    @State private var restrictWebsites = false
    @State private var websites = ""
    @State private var eraseClipboard = true
    @State private var useAsDefault = false
    @State private var replacing = false
    @State private var originalLifetime: InputLifetime?
    @State private var pasteReceipt: SecretClipboardReceipt?
    @State private var error: String?
    @State private var saved: [InputDescription] = []
    @State private var draftID = UUID()
    @FocusState private var focusedField: Field?

    private enum Tab: String, CaseIterable { case secrets, variables, saved }
    private enum Retention: String { case session, duration, saved }
    private enum Field { case name, value }

    private var kind: InputKind { tab == .variables ? .variable : .secret }
    private var visibleEntries: [InputDescription] {
        controller.entries.filter { $0.spec.kind == kind }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "lock.shield")
                    .foregroundStyle(BurinColors.accent)
                Text(L10n.SessionInputs.title)
                    .font(.burin(BurinFontSize.title, weight: .semibold))
                Spacer()
                Button(L10n.SessionInputs.done) { dismiss() }
                    .buttonStyle(.burinStandard)
                    .keyboardShortcut(.cancelAction)
            }
            Picker(L10n.SessionInputs.title, selection: $tab) {
                Text(L10n.SessionInputs.secrets).tag(Tab.secrets)
                Text(L10n.SessionInputs.variables).tag(Tab.variables)
                Text(L10n.SessionInputs.saved).tag(Tab.saved)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(controller.isSaving)

            if let notice = controller.notice {
                Text(notice).font(.callout).foregroundStyle(.secondary)
            }
            if tab == .saved {
                savedList
            } else {
                Text(tab == .secrets ? L10n.SessionInputs.secretHint : L10n.SessionInputs.variableHint)
                    .font(.callout).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        inputList
                        if isAdding { inputForm }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !isAdding {
                    Button(tab == .secrets ? L10n.SessionInputs.addSecret : L10n.SessionInputs.addVariable) {
                        beginAdd()
                    }
                    .buttonStyle(.burinPrimary)
                    .accessibilityIdentifier("session-inputs-add")
                }
            }
            if let error {
                Text(error).font(.callout).foregroundStyle(BurinColors.danger)
                    .accessibilityIdentifier("session-inputs-error")
            }
        }
        .padding(24)
        .frame(minWidth: 500, idealWidth: 580, minHeight: 420, idealHeight: 600)
        .task {
            loadPreferences()
            controller.refresh()
            showRequestedInputIfReady()
        }
        .onChange(of: tab) { _, next in
            clearDraft()
            error = nil
            if next == .saved {
                Task { await loadSaved() }
            } else {
                showRequestedInputIfReady()
            }
        }
        .onChange(of: controller.requestedName) { _, _ in showRequestedInputIfReady() }
        .onChange(of: isAdding) { _, adding in
            if !adding { showRequestedInputIfReady() }
        }
        .onChange(of: ObjectIdentifier(controller.storage)) { _, _ in clearDraft() }
        .onDisappear { clearDraft() }
    }

    private var inputList: some View {
        VStack(alignment: .leading, spacing: 8) {
            if visibleEntries.isEmpty && !isAdding {
                ContentUnavailableView(
                    tab == .secrets ? L10n.SessionInputs.emptySecrets : L10n.SessionInputs.emptyVariables,
                    systemImage: tab == .secrets ? "lock" : "slider.horizontal.3"
                )
            }
            ForEach(visibleEntries, id: \.spec.name) { input in
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: input.spec.kind == .secret ? "key" : "slider.horizontal.3")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(input.spec.name).font(.system(.body, design: .monospaced).weight(.medium))
                        Text(lifetimeLabel(input.spec.lifetime)).font(.caption).foregroundStyle(.secondary)
                        if let value = input.value {
                            Text(value).font(.system(.callout, design: .monospaced)).lineLimit(3)
                        }
                        if case .websites(let origins) = input.spec.usage {
                            Text(origins.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Menu {
                        Button(L10n.SessionInputs.replace) { beginAdd(replacing: input) }
                        Button(L10n.SessionInputs.remove, role: .destructive) {
                            let storage = controller.storage
                            Task { await controller.remove(input.spec.name, from: storage) }
                        }
                    } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityLabel(input.spec.name)
                }
                .padding(12)
                .background(BurinColors.surfaceSubtle, in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private var inputForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider()
            Text(replacing ? L10n.SessionInputs.replace : (tab == .secrets ? L10n.SessionInputs.addSecret : L10n.SessionInputs.addVariable))
                .font(.headline)
            LabeledContent(L10n.SessionInputs.name) {
                TextField(text: $name) {
                    Text(verbatim: tab == .secrets ? "SERVICE_KEY" : "REGION")
                }
                    .textFieldStyle(.burin)
                    .focused($focusedField, equals: .name)
                    .disabled(replacing)
                    .accessibilityIdentifier("session-inputs-name")
            }
            LabeledContent(L10n.SessionInputs.value) {
                if tab == .secrets {
                    HStack {
                        SecureField(L10n.SessionInputs.value, text: $value)
                            .textFieldStyle(.burin)
                            .focused($focusedField, equals: .value)
                            .accessibilityIdentifier("session-inputs-private-value")
                            .onPasteCommand(of: [.utf8PlainText]) { _ in pasteSecret() }
                        Button(L10n.SessionInputs.paste, action: pasteSecret)
                            .buttonStyle(.burinStandard)
                            .help(L10n.SessionInputs.pasteHelp)
                    }
                } else {
                    TextField(L10n.SessionInputs.value, text: $value, axis: .vertical)
                        .textFieldStyle(.burin)
                        .focused($focusedField, equals: .value)
                        .accessibilityIdentifier("session-inputs-variable-value")
                }
            }
            DisclosureGroup(L10n.SessionInputs.options) {
                VStack(alignment: .leading, spacing: 12) {
                    Picker(L10n.SessionInputs.keepFor, selection: Binding(get: { retention }, set: { retention = $0; originalLifetime = nil })) {
                        Text(L10n.SessionInputs.thisSession).tag(Retention.session)
                        Text(L10n.SessionInputs.duration).tag(Retention.duration)
                        Text(L10n.SessionInputs.saveSecurely).tag(Retention.saved)
                    }
                    if retention == .duration {
                        LabeledContent(L10n.SessionInputs.minutes) {
                            TextField(L10n.SessionInputs.minutes, text: Binding(get: { minutes }, set: { minutes = $0; originalLifetime = nil }))
                                .textFieldStyle(.burin).frame(width: 90)
                        }
                    }
                    Text(retention == .saved ? L10n.SessionInputs.savedHint : L10n.SessionInputs.sessionHint)
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle(L10n.SessionInputs.defaultRetention, isOn: $useAsDefault)
                        .toggleStyle(.burinCheckbox)
                    if tab == .secrets {
                        Toggle(L10n.SessionInputs.restrictWebsites, isOn: $restrictWebsites)
                            .toggleStyle(.burinCheckbox)
                        if restrictWebsites {
                            TextField("api.example.com, api.other.example", text: $websites)
                                .textFieldStyle(.burin)
                                .accessibilityLabel(L10n.SessionInputs.websites)
                            Text(L10n.SessionInputs.websitesHint).font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text(L10n.SessionInputs.commandsHint).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.top, 8)
            }
            if tab == .secrets {
                Toggle(L10n.SessionInputs.eraseClipboard, isOn: $eraseClipboard)
                    .toggleStyle(.burinCheckbox)
                    .help(L10n.SessionInputs.clipboardHint)
                    .accessibilityIdentifier("session-inputs-erase-clipboard")
            }
            HStack {
                Spacer()
                Button(L10n.SessionInputs.cancel) { clearDraft() }
                    .buttonStyle(.burinStandard)
                Button(controller.isSaving ? L10n.SessionInputs.adding : (replacing ? L10n.SessionInputs.replace : L10n.SessionInputs.add)) {
                    let storage = controller.storage
                    Task { await add(in: storage) }
                }
                .buttonStyle(.burinPrimary)
                .disabled(controller.isSaving || name.isEmpty || (tab == .secrets && value.isEmpty) || chosenRetention == nil)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("session-inputs-save")
            }
        }
        .disabled(controller.isSaving)
    }

    private var savedList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if saved.isEmpty { ContentUnavailableView(L10n.SessionInputs.emptySaved, systemImage: "lock.rectangle.stack") }
                ForEach(saved, id: \.spec.name) { input in
                    HStack {
                        Text(input.spec.name).font(.system(.body, design: .monospaced))
                        Spacer()
                        Button(L10n.SessionInputs.useSaved) {
                            let storage = controller.storage
                            Task {
                                do { try await controller.useSaved(input.spec.name, in: storage) } catch {
                                    self.error = sessionInputErrorDescription(error)
                                }
                            }
                        }
                        .buttonStyle(.burinStandard)
                        .disabled(controller.entries.contains { $0.spec.name == input.spec.name })
                        Button(role: .destructive) {
                            Task {
                                do {
                                    let storage = controller.storage
                                    try await Task.detached { try storage.deleteSaved(name: input.spec.name) }.value
                                    await loadSaved()
                                } catch { self.error = sessionInputErrorDescription(error) }
                            }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.burinDestructive)
                        .help(L10n.SessionInputs.deleteSaved)
                        .accessibilityLabel(L10n.SessionInputs.deleteSaved)
                    }
                    .padding(12)
                }
            }
        }
    }

    private func showRequestedInputIfReady() {
        guard let requestedName = controller.requestedName, !isAdding else { return }
        guard tab == .secrets else {
            tab = .secrets
            return
        }
        beginAdd()
        name = requestedName
        focusedField = .value
        controller.requestedName = nil
    }

    private func beginAdd(replacing input: InputDescription? = nil) {
        clearDraft()
        loadPreferences()
        replacing = input != nil
        name = input?.spec.name ?? ""
        if let input {
            originalLifetime = input.spec.lifetime
            switch input.spec.lifetime {
            case .session: retention = .session
            case .saved: retention = .saved
            case .until(let deadline):
                retention = .duration
                minutes = "\(max(1, UInt32(clamping: (deadline > SessionInputsController.now ? deadline - SessionInputsController.now : 0) / 60_000)))"
            }
            if case .websites(let origins) = input.spec.usage {
                restrictWebsites = true
                websites = origins.joined(separator: ", ")
            }
        }
        isAdding = true
        focusedField = replacing ? .value : .name
    }

    private func clearDraft() {
        draftID = UUID()
        value = ""
        name = ""
        pasteReceipt = nil
        replacing = false
        originalLifetime = nil
        isAdding = false
        restrictWebsites = false
        websites = ""
        useAsDefault = false
    }

    private func pasteSecret() {
        let clipboard = NSPasteboard.general
        guard let pasted = clipboard.string(forType: .string) else { return }
        pasteReceipt = SecretClipboardReceipt(changeCount: clipboard.changeCount, pastedValue: pasted)
        value = pasted
        focusedField = .value
    }

    /// Nil when the minutes are no whole number.
    private var chosenRetention: InputRetention? {
        switch retention {
        case .session: .session
        case .duration: UInt32(minutes).map { .duration(minutes: $0) }
        case .saved: .saved
        }
    }

    private func add(in storage: HostSessionInputs) async {
        guard let submittedRetention = chosenRetention else { return }
        error = nil
        let submissionID = draftID
        let submittedValue = value
        let submittedReceipt = pasteReceipt
        let shouldErase = tab == .secrets && eraseClipboard
        let submittedDefault = useAsDefault
        let submittedErasePreference = eraseClipboard
        do {
            let sites = restrictWebsites ? websites.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init) : []
            if restrictWebsites && sites.isEmpty {
                error = L10n.SessionInputs.websitesHint
                return
            }
            let draft = try storage.draft(name: name, kind: kind, retention: submittedRetention,
                                                    websites: sites, nowMs: SessionInputsController.now)
            let spec = InputSpec(name: draft.name, kind: draft.kind, lifetime: originalLifetime ?? draft.lifetime, usage: draft.usage)
            try await controller.add(to: storage, spec: spec, value: submittedValue, replace: replacing)
            if shouldErase { _ = submittedReceipt?.eraseIfUnchanged(addedValue: submittedValue) }
            do {
                let defaultRetention = try submittedDefault ? submittedRetention : storage.preferences().defaultRetention
                try storage.savePreferences(preferences: InputPreferences(
                    defaultRetention: defaultRetention,
                    eraseClipboardAfterAdding: submittedErasePreference
                ))
            } catch {
                controller.notice = sessionInputErrorDescription(error)
            }
            if draftID == submissionID { clearDraft() }
        } catch {
            if draftID == submissionID { self.error = sessionInputErrorDescription(error) }
        }
    }

    private func loadPreferences() {
        do {
            let preferences = try controller.storage.preferences()
            eraseClipboard = preferences.eraseClipboardAfterAdding
            switch preferences.defaultRetention {
            case .session: retention = .session
            case .saved: retention = .saved
            case .duration(let count): retention = .duration; minutes = "\(count)"
            }
        } catch { self.error = sessionInputErrorDescription(error) }
    }

    private func loadSaved() async {
        do {
            let storage = controller.storage
            let now = SessionInputsController.now
            saved = try await Task.detached { try storage.saved(nowMs: now) }.value
        } catch { self.error = sessionInputErrorDescription(error) }
    }

    private func lifetimeLabel(_ lifetime: InputLifetime) -> String {
        switch lifetime {
        case .session: L10n.SessionInputs.thisSession
        case .saved: L10n.SessionInputs.saveSecurely
        case .until(let milliseconds): L10n.SessionInputs.expires(Date(timeIntervalSince1970: Double(milliseconds) / 1_000))
        }
    }
}
