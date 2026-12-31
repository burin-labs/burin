//
//  ProtectedProfileEditorView.swift
//  BurinApp
//
//  Native entry and review surface for encrypted action-only personal details.
//

import AppKit
import BurinCore
import SwiftUI

struct ProtectedProfileEditorView: View {
    @StateObject private var model = ProtectedProfileEditorModel()
    @State private var confirmDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            status
            if model.isEditing {
                fields
                actionButtons
            }
            if let message = model.message {
                Text(message)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundStyle(model.hasError ? BurinColors.danger : Color.secondary)
                    .accessibilityLabel(message)
            }
        }
        .settingsSectionCard()
        .task { model.refreshStatus() }
        .onDisappear { model.clearDraft() }
        .confirmationDialog(
            "Delete protected personal details?",
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) { Task { await model.delete() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the encrypted profile and its encryption key from this Mac.")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Protected personal details")
                .font(.system(.headline))
                .foregroundColor(BurinColors.accent)
            Text("Burin keeps these details encrypted on this Mac. They are not assistant memory. A service receives only the exact field classes approved for one action.")
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(BurinColors.textMuted)
        }
    }

    private var status: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Label(model.statusText, systemImage: model.exists ? "lock.fill" : "lock.open")
                .font(.burin(BurinFontSize.body))
            Spacer()
            if model.exists {
                Button("Review details") { Task { await model.review() } }
                Button("Export…") { Task { await model.export() } }
                Button("Delete…", role: .destructive) { confirmDelete = true }
            } else if !model.isEditing {
                Button("Add details") { model.beginNew() }
            }
        }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 12) {
            GroupBox("Legal identity and birth date") {
                formRows([
                    ("Given name", $model.givenName),
                    ("Middle names", $model.middleNames),
                    ("Family name", $model.familyName),
                    ("Title", $model.title),
                    ("Birth date (YYYY-MM-DD)", $model.birthDate)
                ])
            }
            GroupBox("Contact details") {
                formRows([
                    ("Email", $model.email), ("Phone", $model.phone),
                    ("Address line 1", $model.addressLine1), ("Address line 2", $model.addressLine2),
                    ("City", $model.city), ("Region", $model.region),
                    ("Postal code", $model.postalCode), ("Country code", $model.countryCode)
                ])
            }
            GroupBox("Optional lists") {
                VStack(alignment: .leading, spacing: 8) {
                    multiline(String(localized: "Accessibility needs"), hint: String(localized: "One per line: kind | details"), text: $model.accessibilityNeeds)
                    multiline(String(localized: "Loyalty accounts"), hint: String(localized: "One per line: program | member number"), text: $model.loyaltyAccounts)
                    multiline(String(localized: "Travel documents"), hint: String(localized: "One per line: passport | country | number | expiry | nationality"), text: $model.travelDocuments)
                }
                .padding(.top, 4)
            }
            Text("A plaintext export is sensitive. Burin asks where to save it, refuses to overwrite a file, and applies owner-only file permissions.")
                .font(.burin(BurinFontSize.caption))
                .foregroundStyle(.secondary)
        }
    }

    private var actionButtons: some View {
        HStack {
            Button("Cancel") { model.clearDraft() }
                .buttonStyle(.burinStandard)
            Spacer()
            Button("Save encrypted details") { Task { await model.save() } }
                .buttonStyle(.burinPrimary)
                .keyboardShortcut(.defaultAction)
        }
    }

    private func formRows(_ rows: [(String, Binding<String>)]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 7) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    Text(row.0).font(.burin(BurinFontSize.label))
                    TextField(row.0, text: row.1)
                        .textFieldStyle(.burin)
                }
            }
        }
        .padding(.top, 4)
    }

    private func multiline(_ title: String, hint: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.burin(BurinFontSize.label, weight: .medium))
            Text(hint).font(.burin(BurinFontSize.caption)).foregroundStyle(.secondary)
            TextEditor(text: text).font(.body.monospaced()).frame(minHeight: 52)
                .overlay(RoundedRectangle(cornerRadius: BurinCornerRadius.base).stroke(Color.secondary.opacity(0.25)))
        }
    }
}

@MainActor
private final class ProtectedProfileEditorModel: ObservableObject {
    @Published var exists = false
    @Published var availableClasses: [ProtectedFieldClass] = []
    @Published var isEditing = false
    @Published var message: String?
    @Published var hasError = false
    @Published var givenName = ""; @Published var middleNames = ""; @Published var familyName = ""; @Published var title = ""
    @Published var birthDate = ""; @Published var email = ""; @Published var phone = ""
    @Published var addressLine1 = ""; @Published var addressLine2 = ""; @Published var city = ""; @Published var region = ""
    @Published var postalCode = ""; @Published var countryCode = ""
    @Published var accessibilityNeeds = ""; @Published var loyaltyAccounts = ""; @Published var travelDocuments = ""

    private let manager = ProtectedProfileManager()

    var statusText: String {
        guard exists else { return String(localized: "No protected details saved") }
        return String(localized: "Encrypted on this Mac. Field classes: \(availableClasses.count)")
    }

    func refreshStatus() {
        do {
            let status = try manager.status()
            exists = status.exists; availableClasses = status.availableClasses
        } catch { fail(error) }
    }

    func beginNew() { clearFields(); isEditing = true; message = nil }

    func review() async {
        guard await authenticate("Review your protected personal details in Burin.") else {
            return failMessage("Authentication was not available or was cancelled.")
        }
        do {
            populate(try manager.export()); isEditing = true; message = nil
        } catch { fail(error) }
    }

    func save() async {
        guard await authenticate("Save your protected personal details in Burin.") else {
            return failMessage("Authentication was not available or was cancelled.")
        }
        do {
            try manager.save(try makeProfile())
            clearFields(); isEditing = false; refreshStatus()
            succeed("Protected details were encrypted and saved on this Mac.")
        } catch { fail(error) }
    }

    func export() async {
        guard await authenticate("Export your protected personal details as plaintext.") else {
            return failMessage("Authentication was not available or was cancelled.")
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "burin-protected-profile.json"
        panel.message = "This export contains plaintext personal details. Store it securely."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try manager.export(to: url); succeed("Protected details were exported with owner-only permissions.")
        } catch { fail(error) }
    }

    func delete() async {
        guard await authenticate("Delete your protected personal details from Burin.") else {
            return failMessage("Authentication was not available or was cancelled.")
        }
        do {
            _ = try manager.delete(); clearDraft(); refreshStatus()
            succeed("Protected details and their encryption key were deleted.")
        } catch { fail(error) }
    }

    func clearDraft() { clearFields(); isEditing = false }

    private func authenticate(_ reason: String) async -> Bool {
        await ProtectedProfileReauthenticator.authenticate(reason: reason)
    }

    private func makeProfile() throws -> ProtectedProfile {
        let identity: ProtectedLegalIdentity? = givenName.isEmpty && familyName.isEmpty ? nil : .init(
            givenName: givenName, familyName: familyName,
            middleNames: middleNames.split(separator: " ").map(String.init), title: optional(title)
        )
        let address: ProtectedPostalAddress? = addressLine1.isEmpty && city.isEmpty && postalCode.isEmpty && countryCode.isEmpty ? nil : .init(
            line1: addressLine1, line2: optional(addressLine2), city: city,
            region: optional(region), postalCode: postalCode, countryCode: countryCode.uppercased()
        )
        let contact: ProtectedContactDetails? = email.isEmpty && phone.isEmpty && address == nil ? nil : .init(email: email, phone: phone, address: address)
        return try ProtectedProfile(
            legalIdentity: identity, birthDate: optional(birthDate), contactDetails: contact,
            accessibilityNeeds: try lines(accessibilityNeeds, parts: 2).map { .init(kind: $0[0], details: optional($0[1])) },
            loyaltyAccounts: try lines(loyaltyAccounts, parts: 2).map { .init(program: $0[0], memberNumber: $0[1]) },
            travelDocuments: try lines(travelDocuments, parts: 5).map {
                guard let type = ProtectedTravelDocumentType(rawValue: $0[0]) else { throw ProtectedProfileError.invalidProfile }
                return .init(documentType: type, issuingCountry: $0[1].uppercased(), number: $0[2], expiryDate: $0[3], nationality: optional($0[4])?.uppercased())
            }
        ).validated()
    }

    private func populate(_ profile: ProtectedProfile) {
        givenName = profile.legalIdentity?.givenName ?? ""; familyName = profile.legalIdentity?.familyName ?? ""
        middleNames = profile.legalIdentity?.middleNames.joined(separator: " ") ?? ""; title = profile.legalIdentity?.title ?? ""
        birthDate = profile.birthDate ?? ""; email = profile.contactDetails?.email ?? ""; phone = profile.contactDetails?.phone ?? ""
        addressLine1 = profile.contactDetails?.address?.line1 ?? ""; addressLine2 = profile.contactDetails?.address?.line2 ?? ""
        city = profile.contactDetails?.address?.city ?? ""; region = profile.contactDetails?.address?.region ?? ""
        postalCode = profile.contactDetails?.address?.postalCode ?? ""; countryCode = profile.contactDetails?.address?.countryCode ?? ""
        accessibilityNeeds = profile.accessibilityNeeds.map { [$0.kind, $0.details ?? ""].joined(separator: " | ") }.joined(separator: "\n")
        loyaltyAccounts = profile.loyaltyAccounts.map { [$0.program, $0.memberNumber].joined(separator: " | ") }.joined(separator: "\n")
        travelDocuments = profile.travelDocuments.map { [$0.documentType.rawValue, $0.issuingCountry, $0.number, $0.expiryDate, $0.nationality ?? ""].joined(separator: " | ") }.joined(separator: "\n")
    }

    private func lines(_ value: String, parts: Int) throws -> [[String]] {
        try value.split(whereSeparator: \.isNewline).map { line in
            let fields = line.split(separator: "|", maxSplits: parts - 1, omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard fields.count == parts else { throw ProtectedProfileError.invalidProfile }
            return fields
        }
    }

    private func optional(_ value: String) -> String? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private func clearFields() {
        givenName = ""; middleNames = ""; familyName = ""; title = ""; birthDate = ""; email = ""; phone = ""
        addressLine1 = ""; addressLine2 = ""; city = ""; region = ""; postalCode = ""; countryCode = ""
        accessibilityNeeds = ""; loyaltyAccounts = ""; travelDocuments = ""
    }

    private func succeed(_ text: String) { message = text; hasError = false }
    private func fail(_ error: Error) { failMessage(error.localizedDescription) }
    private func failMessage(_ text: String) { message = text; hasError = true }
}
